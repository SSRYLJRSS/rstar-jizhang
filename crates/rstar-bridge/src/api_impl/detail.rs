//! `api_impl::detail` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_checked_tx_value_on, with_writable_book_on};
use crate::api::*;
use crate::fx;
use rstar_core::detail_type;
use rstar_core::source;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::CurrencyRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::repo::MemberRepo;
use rstar_storage::seed::BORROW_IN;
use rstar_storage::seed::COLLECT;
use rstar_storage::seed::LEND_OUT;
use rstar_storage::seed::REPAY;
use rstar_storage::seed::RMB_ID;
use rstar_storage::timeutil::billing_month_start_ms;
use rstar_storage::timeutil::civil_from_days;
use rstar_storage::timeutil::next_billing_month_start_ms;
use rstar_storage::timeutil::DAY_MS;
use rstar_storage::StorageError;
use rusqlite::Connection;
use std::collections::HashMap;
use std::collections::HashSet;

/// 币种 id → 代码映射（旧 `currency_note` 提示串生成用；加载失败只影响该兼容字段，不影响数据）。
pub(crate) fn currency_codes(conn: &Connection) -> HashMap<i64, String> {
    let mut map = HashMap::new();
    if let Ok(list) = CurrencyRepo::new(conn).list_all() {
        for c in list {
            map.insert(c.id, c.code);
        }
    }
    map
}

/// `Detail` → 渲染 DTO（名称/方向符号与旧原币提示串在 Rust 侧解析好；只读页按
/// ADR-0083 只渲染主币纯数字与方向）。
///
/// 可空列 → 0/空串（WP-11 约定）；旧原币提示串口径同旧 UI `reload_list`：
/// `($代码 + format_cents(原币分))`，基准币行为空串（保留兼容，只读页不再展示）。
pub(crate) fn detail_dto_of(
    d: &Detail,
    c_repo: &CategoryRepo,
    a_repo: &AccountRepo,
    codes: &HashMap<i64, String>,
    conn: &Connection,
) -> DetailDto {
    let name_of = |id: Option<i64>| -> String {
        id.and_then(|id| a_repo.get(id).ok())
            .map(|a| a.name)
            .unwrap_or_default()
    };
    let currency_amount = d.currency_amount_cents.unwrap_or(0);
    let counterparty = MemberRepo::new(conn)
        .get_detail_counterparty(d.id)
        .ok()
        .flatten();
    DetailDto {
        id: d.id,
        book_id: d.book_id,
        detail_type: i64::from(d.detail_type),
        time_ms: d.time_ms,
        amount_cents: d.amount_cents,
        sign: row_sign(d, c_repo),
        category_name: resolve_category_name(d, c_repo),
        account_name: name_of(d.account_id),
        remark: d.remark.clone().unwrap_or_default(),
        group_id: d.group_id.unwrap_or(0),
        category_id: d.category_id.unwrap_or(0),
        account_id: d.account_id.unwrap_or(0),
        target_account_id: d.target_account_id.unwrap_or(0),
        target_account_name: name_of(d.target_account_id),
        currency_amount_cents: currency_amount,
        currency_id: d.currency_id,
        currency_rate_x1000: d.currency_rate_x1000,
        currency_note: match currency_amount {
            0 => String::new(),
            orig => format!(
                "({}{})",
                codes.get(&d.currency_id).cloned().unwrap_or_default(),
                format_cents(orig)
            ),
        },
        from_src: i64::from(d.from_src),
        bx_state: i64::from(d.bx_state),
        counterparty_member_id: counterparty.as_ref().map(|cp| cp.member_id).unwrap_or(0),
        counterparty_member_name: counterparty
            .as_ref()
            .map(|cp| cp.member_name.clone())
            .unwrap_or_default(),
        counterparty_member_deleted: counterparty.as_ref().map(|cp| cp.deleted).unwrap_or(false),
        // 优惠/手续费（ADR-0045）：只记录与展示，不减余额/统计。
        preferential_cents: d.preferential_cents,
        refund_cents: d.refund_amount_cents.unwrap_or(0),
        combo_group_id: d.combo_group_id.unwrap_or(0),
        combo_name: d.combo_name.clone().unwrap_or_default(),
        split_parent_id: d.split_parent_id.unwrap_or(0),
        merged_into_id: d.merged_into_id.unwrap_or(0),
        import_batch_id: d.import_batch_id.unwrap_or(0),
        fee_cents: d.fee_cents,
        include_in_budget: !d.not_include,
        budget_exclude: d.budget_exclude,
        counts_in_regular_stats: d.counts_in_regular_stats(),
        paid: d.paid.unwrap_or(true),
        due_date_ms: d.due_date_ms.unwrap_or(0),
        photo_count: photo_count_of(d.img_json.as_deref()),
        address: d.address.clone().unwrap_or_default(),
        link_id: d.link_id.unwrap_or(0),
        checked: d.checked,
        img_json: d.img_json.clone().unwrap_or_default(),
    }
}

/// 解析 `img_json`（旧 App `DetailPhotoModel` = `{"s":["path", ...]}`）里的图片张数。
///
/// 轻量扫描：从第一个 `[` 起统计字符串字面量对数（跳过转义），到数组闭合为止；
/// 非法 JSON / 无数组 → 0。避免为一个展示字段引入 JSON 依赖。
pub(crate) fn photo_count_of(img_json: Option<&str>) -> i64 {
    let Some(text) = img_json else {
        return 0;
    };
    let Some(open) = text.find('[') else {
        return 0;
    };
    let mut in_string = false;
    let mut escaped = false;
    let mut depth = 0i64;
    let mut quotes = 0i64;
    for &b in text.as_bytes().iter().skip(open) {
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
                quotes += 1;
            }
            continue;
        }
        match b {
            b'"' => {
                in_string = true;
                quotes += 1;
            }
            b'[' => depth += 1,
            b']' => {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            _ => {}
        }
    }
    quotes / 2
}

/// 只更新一笔明细的图片引用（`details.img_json`）。
///
/// 组合账单的图片挂组根（首片）；传任一分片 id 都写到组根。
/// 返回受影响行数：成功 1；目标已软删/回收站/组根不可写 0。
pub(crate) fn set_detail_photos(detail_id: i64, photos_json: String) -> Result<i64, BridgeError> {
    with_conn(|conn| set_detail_photos_on(conn, detail_id, photos_json))
}

/// 连接级 [`set_detail_photos`]。
///
/// 只写 `img_json` 一列，不触碰金额/币种/余额/`last_update_ms`；写入经统一写门
/// 中间件在单事务内完成，边车删除日志在提交后追加。只读保护按明细自己的账本判，
/// 因为搜索页可跨账本查询，当前账本未必是明细所属账本。
pub(crate) fn set_detail_photos_on(
    conn: &Connection,
    detail_id: i64,
    photos_json: String,
) -> Result<i64, StorageError> {
    if detail_id <= 0 {
        return Err(StorageError::Invalid("明细 id 非法".into()));
    }

    // 一次查询拿齐：所在账本、删除位、组根 id（组合账单的首片）与组根旧图片。
    // 旧图片必须在 UPDATE 前读取，供显式删除日志判断哪些键被移除。
    let (book_id, deleted, target_id, previous_img) = conn
        .query_row(
            "SELECT d.book_id, d.deleted, COALESCE(d.combo_group_id, d.id),
                    (SELECT r.img_json FROM details r
                     WHERE r.id = COALESCE(d.combo_group_id, d.id))
             FROM details d WHERE d.id = ?1",
            [detail_id],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, Option<String>>(3)?,
                ))
            },
        )
        .map_err(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(detail_id, "details"),
            other => StorageError::Db(other),
        })?;

    // 回收站行不写、不复活；返回 0 让 UI 提示「账单已删除」。
    if deleted != 0 {
        return Ok(0);
    }
    let mut stored_img: Option<String> = None;
    let n = with_writable_book_on(conn, book_id, |tx| {
        let stored = normalize_photos_json(&photos_json)?;
        stored_img = stored;
        let n = tx.execute(
            "UPDATE details SET img_json = ?1
         WHERE id = ?2 AND book_id = ?3 AND deleted = 0",
            rusqlite::params![stored_img.as_deref(), target_id, book_id],
        )?;
        Ok(i64::try_from(n).unwrap_or(0))
    })?;
    if n > 0 {
        // 提交后补删除日志（引用归零才写）。
        record_explicit_photo_removals(
            conn,
            previous_img.as_deref(),
            stored_img.as_deref(),
            rstar_storage::photo_sync::DeleteSource::Unbind,
            target_id,
            wall_clock_ms(),
        )?;
    }
    Ok(n)
}

/// 规范化写入口收到的 `photos_json`：空串/空数组 → `None`（落 NULL），
/// 越界或形状非法 → [`StorageError::Invalid`]。
///
/// 写入方只有 `photo_store.encodePhotoPaths`（固定 `{"s":[...]}` 形状）；
/// 这里做形状守卫避免坏串落库，沿用 [`photo_count_of`] 的轻量扫描而不引入
/// JSON 依赖。不校验路径存在性/归属，历史数据允许绝对路径与 `rstar-photos/` 前缀。
pub(crate) fn normalize_photos_json(raw: &str) -> Result<Option<String>, StorageError> {
    let text = raw.trim();
    if text.is_empty() {
        return Ok(None);
    }
    if text.len() > 20_000 {
        // 与 save_detail_full 的字节上限同口径。
        return Err(StorageError::Invalid("图片路径过多".into()));
    }
    if !text.starts_with("{\"s\":[") || !text.ends_with("]}") {
        return Err(StorageError::Invalid("图片数据格式非法".into()));
    }
    if photo_count_of(Some(text)) <= 0 {
        // 合法空数组 = 清空图片；其余解析不出条目的串视为坏数据。
        if text == "{\"s\":[]}" {
            return Ok(None);
        }
        return Err(StorageError::Invalid("图片数据格式非法".into()));
    }
    Ok(Some(text.to_string()))
}

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`。
///
/// 整数字符串拼接（ADR-8：展示层无浮点）。
pub(crate) fn format_cents(cents: i64) -> String {
    format_cents_for_decimals(cents, 2)
}

/// 分 → 按显示小数位预格式化的纯数字文本（只读 DTO 用）。
///
/// 0 位按 half-up 输出整数主单位（与 Dart `formatCents`/`moneyTextOf` 对齐），
/// 其余保持两位小数；`unsigned_abs` 避免 `i64::MIN` 取绝对值溢出。
pub(crate) fn format_cents_for_decimals(cents: i64, decimals: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let sign = if neg { "-" } else { "" };
    if decimals == 0 {
        let major = abs / 100 + u64::from(abs % 100 >= 50);
        return format!("{sign}{major}");
    }
    let frac = abs % 100;
    format!("{sign}{}.{frac:02}", abs / 100)
}

/// 行金额方向符号（口径对齐旧 UI `amount_prefix` + `borrow_sign`，见 [`DetailDto::sign`]）。
pub(crate) fn row_sign(d: &Detail, c_repo: &CategoryRepo) -> String {
    row_sign_with_name(d, |id| {
        c_repo
            .get_category(id)
            .ok()
            .map(|c| c.name)
            .unwrap_or_default()
    })
}

fn row_sign_with_name(d: &Detail, category_name: impl FnOnce(i64) -> String) -> String {
    match d.detail_type {
        detail_type::EXPENSE => "-",
        detail_type::INCOME => "+",
        detail_type::TRANSFER => "⇄",
        detail_type::BORROW => {
            // 借贷方向优先读取 loan_role，缺失时再回退到二级分类名（与 recalc_sql 同口径）。
            if let Some(role) = d.loan_role.as_deref() {
                match role {
                    "borrow_in" | "collect" => "+",
                    "lend_out" | "repay" => "-",
                    _ => "",
                }
            } else {
                let name = d.category_id.map(category_name).unwrap_or_default();
                match name.as_str() {
                    BORROW_IN | COLLECT => "+",
                    LEND_OUT | REPAY => "-",
                    _ => "",
                }
            }
        }
        detail_type::SYSTEM => {
            // 退款等系统行用带符号金额表达方向（F1-02）；0 不显示符号。
            if d.amount_cents > 0 {
                "+"
            } else if d.amount_cents < 0 {
                "-"
            } else {
                ""
            }
        }
        _ => "",
    }
    .to_string()
}

/// 分类名解析：二级名优先，缺二级退一级组名；两者皆无 → 空串。
pub(crate) fn resolve_category_name(d: &Detail, c_repo: &CategoryRepo) -> String {
    if let Some(id) = d.category_id {
        if let Ok(c) = c_repo.get_category(id) {
            return c.name;
        }
    }
    if let Some(gid) = d.group_id {
        if let Ok(g) = c_repo.get_group(gid) {
            return g.name;
        }
    }
    String::new()
}

/// 批量明细 DTO 预加载的名称/对方映射（避免逐行点查）。
pub(crate) struct DetailLookup {
    account_names: HashMap<i64, String>,
    category_names: HashMap<i64, String>,
    group_names: HashMap<i64, String>,
    counterparties: HashMap<i64, (i64, String, bool)>,
}

fn load_id_name_map(conn: &Connection, sql: &str) -> HashMap<i64, String> {
    let mut map = HashMap::new();
    let Ok(mut stmt) = conn.prepare(sql) else {
        return map;
    };
    let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))) else {
        return map;
    };
    for row in rows.flatten() {
        map.insert(row.0, row.1);
    }
    map
}

impl DetailLookup {
    pub(crate) fn preload(conn: &Connection, details: &[Detail]) -> Self {
        let account_names = load_id_name_map(conn, "SELECT id, name FROM accounts");
        let category_names = load_id_name_map(conn, "SELECT id, name FROM categories");
        let group_names = load_id_name_map(conn, "SELECT id, name FROM type_groups");
        let mut counterparties = HashMap::new();
        let mut seen = HashSet::new();
        let mut ids: Vec<i64> = details
            .iter()
            .map(|d| d.id)
            .filter(|id| seen.insert(*id))
            .collect();
        for chunk in ids.chunks_mut(500) {
            let placeholders = vec!["?"; chunk.len()].join(",");
            let sql = format!(
                "SELECT dm.detail_id, m.id, m.name, m.deleted
                 FROM detail_members dm JOIN members m ON m.id = dm.member_id
                 WHERE dm.detail_id IN ({placeholders})
                 ORDER BY dm.detail_id, dm.member_id"
            );
            let Ok(mut stmt) = conn.prepare(&sql) else {
                continue;
            };
            let Ok(rows) = stmt.query_map(rusqlite::params_from_iter(chunk.iter()), |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)? != 0,
                ))
            }) else {
                continue;
            };
            for row in rows.flatten() {
                counterparties.entry(row.0).or_insert((row.1, row.2, row.3));
            }
        }
        Self {
            account_names,
            category_names,
            group_names,
            counterparties,
        }
    }

    fn account_name(&self, id: Option<i64>) -> String {
        id.and_then(|id| self.account_names.get(&id))
            .cloned()
            .unwrap_or_default()
    }

    fn category_name(&self, d: &Detail) -> String {
        if let Some(id) = d.category_id {
            if let Some(name) = self.category_names.get(&id) {
                return name.clone();
            }
        }
        if let Some(gid) = d.group_id {
            if let Some(name) = self.group_names.get(&gid) {
                return name.clone();
            }
        }
        String::new()
    }

    fn row_sign(&self, d: &Detail) -> String {
        row_sign_with_name(d, |id| {
            self.category_names.get(&id).cloned().unwrap_or_default()
        })
    }
}

/// 用预加载映射生成 DTO；字段/方向符号/缺失引用回退口径与 [`detail_dto_of`] 一致。
pub(crate) fn detail_dto_of_with_lookup(
    d: &Detail,
    lookup: &DetailLookup,
    codes: &HashMap<i64, String>,
) -> DetailDto {
    let currency_amount = d.currency_amount_cents.unwrap_or(0);
    let counterparty = lookup.counterparties.get(&d.id);
    DetailDto {
        id: d.id,
        book_id: d.book_id,
        detail_type: i64::from(d.detail_type),
        time_ms: d.time_ms,
        amount_cents: d.amount_cents,
        sign: lookup.row_sign(d),
        category_name: lookup.category_name(d),
        account_name: lookup.account_name(d.account_id),
        remark: d.remark.clone().unwrap_or_default(),
        group_id: d.group_id.unwrap_or(0),
        category_id: d.category_id.unwrap_or(0),
        account_id: d.account_id.unwrap_or(0),
        target_account_id: d.target_account_id.unwrap_or(0),
        target_account_name: lookup.account_name(d.target_account_id),
        currency_amount_cents: currency_amount,
        currency_id: d.currency_id,
        currency_rate_x1000: d.currency_rate_x1000,
        currency_note: match currency_amount {
            0 => String::new(),
            orig => format!(
                "({}{})",
                codes.get(&d.currency_id).cloned().unwrap_or_default(),
                format_cents(orig)
            ),
        },
        from_src: i64::from(d.from_src),
        bx_state: i64::from(d.bx_state),
        counterparty_member_id: counterparty.map(|c| c.0).unwrap_or(0),
        counterparty_member_name: counterparty.map(|c| c.1.clone()).unwrap_or_default(),
        counterparty_member_deleted: counterparty.map(|c| c.2).unwrap_or(false),
        // 优惠/手续费（ADR-0045）：只记录与展示，不减余额/统计。
        preferential_cents: d.preferential_cents,
        refund_cents: d.refund_amount_cents.unwrap_or(0),
        combo_group_id: d.combo_group_id.unwrap_or(0),
        combo_name: d.combo_name.clone().unwrap_or_default(),
        split_parent_id: d.split_parent_id.unwrap_or(0),
        merged_into_id: d.merged_into_id.unwrap_or(0),
        import_batch_id: d.import_batch_id.unwrap_or(0),
        fee_cents: d.fee_cents,
        include_in_budget: !d.not_include,
        budget_exclude: d.budget_exclude,
        counts_in_regular_stats: d.counts_in_regular_stats(),
        paid: d.paid.unwrap_or(true),
        due_date_ms: d.due_date_ms.unwrap_or(0),
        photo_count: photo_count_of(d.img_json.as_deref()),
        address: d.address.clone().unwrap_or_default(),
        link_id: d.link_id.unwrap_or(0),
        checked: d.checked,
        img_json: d.img_json.clone().unwrap_or_default(),
    }
}

/// 按主键取明细（WP-12 编辑回填：Dart 据此 prefill 记账页）。
pub(crate) fn get_detail(id: i64) -> Result<DetailDto, BridgeError> {
    with_conn(|conn| get_detail_on(conn, id))
}

/// 连接级 [`get_detail`]。
pub(crate) fn get_detail_on(conn: &Connection, id: i64) -> Result<DetailDto, StorageError> {
    let d = DetailRepo::new(conn).get(id)?;
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(detail_dto_of(&d, &c_repo, &a_repo, &codes, conn))
}

/// 更新明细（WP-12 编辑流；支出/收入/转账/借贷可编辑，系统行仍拒绝）。
///
/// 口径同旧 UI `save_draft` 编辑分支：**先读旧值**再全量 `update`——
/// - 旧账户 ∪ 新账户（转账双向）逐一重算余额；
/// - `from_src` 保持原样（手动/自动/导入不因编辑改变）；
/// - 其余未在参数面的列（报销状态/不计入/商家/图片/分期/周期等）一律保留——
///   旧 DB 导入行可能带有这些标记，禁止被编辑清空（WP-11「可空 0」约定下
///   Dart 不回传它们，由本函数从旧值承接）；
/// - 币种（多币种 Stage 1）：`amount_cents` 为所选币种的原币金额，由服务端按
///   `local_date` 解析汇率换算账本主币并写完整快照；`currency_id=0` 为账本主币直记。
///
/// 连接级 `update_detail`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn update_detail_on(
    conn: &Connection,
    id: i64,
    detail_type: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    now_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<(), StorageError> {
    update_detail_on_impl(
        conn,
        id,
        detail_type,
        amount_cents,
        group_id,
        category_id,
        account_id,
        target_account_id,
        occurred_at_ms,
        now_ms,
        remark,
        currency_id,
        local_date,
        false,
    )
}

/// [`update_detail_on`] 内核；`defer_counterparty_check` 供 `save_detail_full_on`
/// 在统一对方校验（`apply_counterparty_on`）之前跳过中间态拒绝。
#[allow(clippy::too_many_arguments)]
pub(crate) fn update_detail_on_impl(
    conn: &Connection,
    id: i64,
    detail_type: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    now_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
    defer_counterparty_check: bool,
) -> Result<(), StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    let kind = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    // 编辑白名单：借贷行可编辑（RP-31 需要保存 paid/还款日）；系统行语义不同仍拦截。
    if !matches!(
        kind,
        detail_type::EXPENSE | detail_type::INCOME | detail_type::TRANSFER | detail_type::BORROW
    ) {
        return Err(StorageError::Invalid(format!(
            "该明细类型不支持编辑 detail_type={kind}"
        )));
    }
    if kind == detail_type::TRANSFER {
        if target_account_id <= 0 {
            return Err(StorageError::Invalid("转账缺少对方账户".into()));
        }
        if target_account_id == account_id {
            return Err(StorageError::Invalid("转出与转入账户相同".into()));
        }
    }
    if kind == detail_type::BORROW && category_id <= 0 {
        return Err(StorageError::Invalid("借贷必须选择二级分类".into()));
    }
    ensure_no_target_for_single_leg(kind, target_account_id)?;
    // 先读旧值：余额重算要覆盖旧账户；币种校验需知道原行币种以保留已停用币种。
    let mut d = DetailRepo::new(conn).get(id)?;
    with_writable_book_on(conn, d.book_id, |tx| {
        ensure_detail_refs_in_book_keeping(
            tx,
            d.book_id,
            account_id,
            target_account_id,
            group_id,
            category_id,
            Some(&d),
        )?;
        let resolved = fx::resolve_detail_amount_for_edit(
            tx,
            d.book_id,
            currency_id,
            amount_cents,
            local_date,
            d.currency_id,
        )?;
        // 借贷对方规则：update_detail 无对方入参，不得切换潜在对方状态。
        if !defer_counterparty_check {
            let mrepo = MemberRepo::new(tx);
            let old_cp = mrepo.get_detail_counterparty(id)?;
            let was_borrow = d.detail_type == detail_type::BORROW;
            let live = mrepo.live_members_exist(d.book_id)?;
            if kind == detail_type::BORROW {
                if let Some(cp) = old_cp.as_ref() {
                    if cp.deleted {
                        return Err(member_err("counterparty_deleted", "借贷对方成员已删除"));
                    }
                    if !mrepo
                        .find(cp.member_id)?
                        .map(|m| m.book_id == d.book_id)
                        .unwrap_or(false)
                    {
                        return Err(member_err("counterparty_invalid", "借贷对方成员无效"));
                    }
                } else if live {
                    return Err(member_err("counterparty_required", "请选择借贷对方成员"));
                }
            } else {
                if old_cp.is_some() {
                    return Err(member_err(
                        "counterparty_present",
                        "请先确认清除借贷对方成员",
                    ));
                }
                if was_borrow && live && old_cp.is_none() {
                    // 允许无对方的借贷切出（目标不要求对方）
                }
            }
        }
        let old_account = d.account_id;
        let old_target = d.target_account_id;
        if d.detail_type == detail_type::BORROW && kind != detail_type::BORROW {
            d.loan_role = None;
            d.due_date_ms = None;
        }
        if d.detail_type == detail_type::BORROW
            && (kind != d.detail_type || d.category_id != (category_id > 0).then_some(category_id))
        {
            d.loan_role = None;
        }
        d.detail_type = kind;
        d.time_ms = occurred_at_ms;
        d.amount_cents = resolved.amount_cents;
        d.currency_id = resolved.currency_id;
        d.currency_amount_cents =
            (resolved.currency_id != 0).then_some(resolved.currency_amount_cents);
        d.currency_rate_x1000 = resolved.currency_rate_x1000;
        d.group_id = (group_id > 0).then_some(group_id);
        d.category_id = (category_id > 0).then_some(category_id);
        d.account_id = (account_id > 0).then_some(account_id);
        d.target_account_id = (target_account_id > 0).then_some(target_account_id);
        d.remark = (!remark.trim().is_empty()).then(|| remark.trim().to_string());
        d.last_update_ms = now_ms;
        // 写明细与重算同一事务：余额失败必须回滚明细并向上冒泡，不能返回 Ok
        // 却留下「金额已改、余额未变」的半成品。
        DetailRepo::new(tx).update(&d)?;
        write_detail_snapshot(tx, d.id, &resolved)?;
        // 余额重算：旧账户 ∪ 新账户（转账双向）
        recalc_accounts_checked(
            tx,
            &[
                old_account.unwrap_or(0),
                old_target.unwrap_or(0),
                d.account_id.unwrap_or(0),
                d.target_account_id.unwrap_or(0),
            ],
        )?;
        Ok(())
    })
}

/// 软删明细（WP-12 行内删除；调用方 UI 负责两击确认）。
///
/// 口径同旧 UI `delete_detail`：先读旧值（软删后取不到关联账户）→ 软删 →
/// 旧明细关联的全部账户（转账双向）重算余额。
/// 删除前的共享守卫（单删/批删/组合展开后都要先过）。
///
/// - 有有效退款子单或父单退款字段的支出：拒绝，引导先撤销退款；
/// - 退款来源记录（`from_src=5`，含退款子单与退款差额行）：拒绝普通删除，
///   引导走退款撤销（专有入口会同步父单累计；差额行同样受保护）。
pub(crate) fn ensure_deletable_details(repo: &DetailRepo, ids: &[i64]) -> Result<(), StorageError> {
    for id in ids {
        let d = repo.get(*id)?;
        if d.deleted {
            continue;
        }
        if d.from_src == source::REFUND {
            return Err(StorageError::Invalid("退款记录请在退款管理中撤销".into()));
        }
        if d.refund_amount_cents.unwrap_or(0) > 0 || !repo.list_refunds(*id)?.is_empty() {
            return Err(StorageError::Invalid(
                "这笔支出有退款，请先撤销退款再删除".into(),
            ));
        }
    }
    Ok(())
}

/// 连接级 [`soft_delete_detail`]。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn soft_delete_detail_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id: i64 = conn.query_row("SELECT book_id FROM details WHERE id = ?1", [id], |r| {
        r.get(0)
    })?;
    with_writable_book_on(conn, book_id, |tx| {
        let old = DetailRepo::new(tx).get(id)?;
        ensure_deletable_details(&DetailRepo::new(tx), &[id])?;
        DetailRepo::new(tx).soft_delete(id)?;
        recalc_accounts_checked(
            tx,
            &[
                old.account_id.unwrap_or(0),
                old.target_account_id.unwrap_or(0),
            ],
        )?;
        Ok(())
    })
}

/// 批量软删明细（F1-04：列表多选的删除改为单事务）。
///
/// 与逐笔 [`soft_delete_detail`] 的差别：所有明细与余额重算在**同一事务**内，
/// 任一笔不存在/账本不可写则整体回滚，不会出现「删了几笔、余额只算了一部分」
/// 的半成品。空集合视为参数错误。
pub(crate) fn soft_delete_details(ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_details_on(conn, ids))
}

/// 连接级 [`soft_delete_details`]。
pub(crate) fn soft_delete_details_on(conn: &Connection, ids: Vec<i64>) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择要删除的明细".into()));
    }
    with_checked_tx_value_on(
        conn,
        |conn| {
            let repo = DetailRepo::new(conn);
            // 组合账单选中任一分片 = 整组软删（ADR-0045 D3），避免留下半组。
            let mut expanded = ids;
            let mut idx = 0;
            while idx < expanded.len() {
                let id = expanded[idx];
                idx += 1;
                if let Ok(d) = repo.get(id) {
                    if let Some(group_id) = d.combo_group_id {
                        for m in repo.list_combo_group(group_id)? {
                            if !expanded.contains(&m.id) {
                                expanded.push(m.id);
                            }
                        }
                    }
                }
            }
            // 先整批校验（含组合展开后的全部成员），任何一笔有退款就整批拒绝，
            // 不能删掉一部分再报错。
            ensure_deletable_details(&repo, &expanded)?;
            let mut accounts: Vec<i64> = Vec::new();
            for id in &expanded {
                let d = repo.get(*id)?;
                fx::ensure_book_writable(conn, d.book_id)?;
                accounts.push(d.account_id.unwrap_or(0));
                accounts.push(d.target_account_id.unwrap_or(0));
            }
            Ok((expanded, accounts))
        },
        |(expanded, accounts), tx| {
            DetailRepo::new(tx).soft_delete_many(&expanded)?;
            recalc_accounts_checked(tx, &accounts)?;
            Ok(())
        },
    )
}

// ---------- F1-04：批量备注（单事务、全有或全无） ----------

/// 批量覆盖备注（空串 = 清空）；不改金额，不重算余额。
pub(crate) fn set_details_remark_batch(ids: Vec<i64>, remark: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_details_remark_batch_on(conn, ids, remark))
}

/// 连接级 [`set_details_remark_batch`]。
pub(crate) fn set_details_remark_batch_on(
    conn: &Connection,
    ids: Vec<i64>,
    remark: String,
) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择要改备注的明细".into()));
    }
    if remark.chars().count() > 2000 {
        return Err(StorageError::Invalid("备注过长".into()));
    }
    let mut seen = std::collections::HashSet::new();
    let ids: Vec<i64> = ids.into_iter().filter(|id| seen.insert(*id)).collect();
    with_checked_tx_value_on(
        conn,
        |conn| {
            for id in &ids {
                let detail = DetailRepo::new(conn).get(*id)?;
                if detail.deleted {
                    return Err(StorageError::Invalid(format!("明细 {id} 已删除")));
                }
                fx::ensure_book_writable(conn, detail.book_id)?;
            }
            Ok(ids)
        },
        |ids, tx| {
            for id in ids {
                tx.execute(
                    "UPDATE details SET remark = ?1 WHERE id = ?2 AND deleted = 0",
                    rusqlite::params![remark, id],
                )?;
            }
            Ok(())
        },
    )
}

/// 列出父账单的有效退款子单（按时间正序）。
pub(crate) fn list_detail_refunds(parent_id: i64) -> Result<Vec<RefundDto>, BridgeError> {
    with_conn(|conn| list_detail_refunds_on(conn, parent_id))
}

/// 连接级 [`list_detail_refunds`]。
pub(crate) fn list_detail_refunds_on(
    conn: &Connection,
    parent_id: i64,
) -> Result<Vec<RefundDto>, StorageError> {
    let a_repo = AccountRepo::new(conn);
    Ok(DetailRepo::new(conn)
        .list_refunds(parent_id)?
        .into_iter()
        .map(|d| {
            let account_id = d.account_id.unwrap_or(0);
            RefundDto {
                id: d.id,
                parent_id: d.refund_parent_id.unwrap_or(parent_id),
                account_id,
                account_name: a_repo.get(account_id).map(|a| a.name).unwrap_or_default(),
                amount_cents: d.amount_cents.abs(),
                difference_cents: refund_difference_of(
                    conn,
                    d.refund_parent_id.unwrap_or(parent_id),
                ),
                time_ms: d.time_ms,
                remark: d.remark.unwrap_or_default(),
            }
        })
        .collect())
}

/// 父单退款差额（v6/v13：同父单、`from_src=5`、`refund_parent_id`、非系统行的补差明细合计）。
pub(crate) fn refund_difference_of(conn: &Connection, parent_id: i64) -> i64 {
    conn.query_row(
        "SELECT COALESCE(SUM(amount_cents), 0) FROM details
         WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type <> 4 AND deleted = 0",
        [parent_id],
        |r| r.get(0),
    )
    .unwrap_or(0)
}

/// 新增 / 编辑退款子单（父单、子单、父单累计与余额同一事务）。
///
/// 口径（原 App `c3/m.java::j` + ADR-0039 D5 + ADR-0086）：
/// - 子单 = 系统行（`detail_type=4`、`from=5`），`refund_parent_id` 指向父单；
/// - 金额带符号：支出退款为正（钱回到账户）、收入退款为负（钱退出去）；
/// - 父单只累计 `refund_amount_cents`，普通统计用 `amount - refund` 净额；
/// - 子单不参与普通收支，避免「既冲父单又加子单」的双计。
pub(crate) fn save_detail_refund(input: RefundSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_detail_refund_on(conn, input))
}

/// 连接级 [`save_detail_refund`]。
pub(crate) fn save_detail_refund_on(
    conn: &Connection,
    input: RefundSaveInput,
) -> Result<i64, StorageError> {
    if input.amount_cents <= 0 {
        return Err(StorageError::Invalid("退款金额必须大于 0".into()));
    }
    if input.difference_cents < 0 {
        return Err(StorageError::Invalid("退款差额不能为负".into()));
    }
    let repo = DetailRepo::new(conn);
    let (parent_id, old_child) = if input.edit_id > 0 {
        let old = repo.get(input.edit_id)?;
        if old.detail_type != detail_type::SYSTEM || old.from_src != source::REFUND {
            return Err(StorageError::Invalid("该明细不是退款子单".into()));
        }
        let parent_id = old
            .refund_parent_id
            .ok_or_else(|| StorageError::Invalid("退款子单缺少父账单".into()))?;
        (parent_id, Some(old))
    } else {
        if input.parent_id <= 0 {
            return Err(StorageError::Invalid("缺少父账单".into()));
        }
        (input.parent_id, None)
    };
    let parent = repo.get(parent_id)?;
    if parent.deleted {
        return Err(StorageError::Invalid("父账单已删除".into()));
    }
    if !matches!(
        parent.detail_type,
        detail_type::EXPENSE | detail_type::INCOME
    ) {
        return Err(StorageError::Invalid("只有支出/收入账单可以退款".into()));
    }
    if parent.is_pre {
        return Err(StorageError::Invalid("待结算账单不能退款".into()));
    }
    // 待报销支出挂账不扣余额；若此时再挂一笔独立入账的退款子单（+amount），
    // 父子并存会让余额凭空多出退款额，故与 is_pre 对称禁止退款。
    if parent.detail_type == detail_type::EXPENSE && parent.bx_state == 1 {
        return Err(StorageError::Invalid("待报销账单不能退款".into()));
    }
    with_writable_book_on(conn, parent.book_id, |tx| {
        let repo = DetailRepo::new(tx);
        // 超原额校验：其他有效退款 + 本次 ≤ 父单金额。
        let mut others = repo.refund_sum(parent_id)?;
        if let Some(old) = old_child.as_ref() {
            others -= old.amount_cents.abs();
        }
        let total = others
            .checked_add(input.amount_cents)
            .ok_or_else(|| StorageError::Invalid("退款金额溢出".into()))?;
        if total > parent.amount_cents {
            return Err(StorageError::Invalid(format!(
                "退款累计 {total} 超过父单金额 {}",
                parent.amount_cents
            )));
        }
        let account_id = if input.account_id > 0 {
            input.account_id
        } else {
            parent.account_id.unwrap_or(0)
        };
        if account_id <= 0 {
            return Err(StorageError::Invalid("退款缺少入账账户".into()));
        }
        ensure_detail_refs_in_book_keeping(
            tx,
            parent.book_id,
            account_id,
            0,
            0,
            0,
            old_child.as_ref(),
        )?;
        // 方向：支出退款为正、收入退款为负（原 App 同语义）。
        let signed_amount = if parent.detail_type == detail_type::EXPENSE {
            input.amount_cents
        } else {
            -input.amount_cents
        };
        let remark = {
            let r = input.remark.trim();
            if r.is_empty() {
                "退款".to_string()
            } else {
                r.to_string()
            }
        };
        let old_account = old_child.as_ref().and_then(|d| d.account_id).unwrap_or(0);
        // 退款子单/补差按账本主币直记（identity 快照）；父单累计使用主币金额。
        let id = if let Some(mut old) = old_child {
            old.time_ms = input.time_ms;
            old.amount_cents = signed_amount;
            old.account_id = Some(account_id);
            old.remark = Some(remark);
            old.currency_id = RMB_ID;
            old.currency_amount_cents = None;
            old.currency_rate_x1000 = 1000;
            old.last_update_ms = input.now_ms;
            repo.update(&old)?;
            repo.set_currency_snapshot(old.id, 100_000_000, "", "identity", false)?;
            old.id
        } else {
            let id = repo.insert(&Detail {
                book_id: parent.book_id,
                detail_type: detail_type::SYSTEM,
                from_src: source::REFUND,
                time_ms: input.time_ms,
                amount_cents: signed_amount,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(account_id),
                remark: Some(remark),
                refund_parent_id: Some(parent_id),
                last_update_ms: input.now_ms,
                ..Default::default()
            })?;
            repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            id
        };
        // 退款差额（v6/v13）：与原单同类型、`from_src=5`、`refund_parent_id=父单`，不进入退款累计。
        let existing_diff = match tx.query_row(
            "SELECT id FROM details
             WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = ?2 AND deleted = 0
             LIMIT 1",
            rusqlite::params![parent_id, parent.detail_type],
            |r| r.get::<_, i64>(0),
        ) {
            Ok(diff_id) => Some(repo.get(diff_id)?),
            Err(rusqlite::Error::QueryReturnedNoRows) => None,
            Err(e) => return Err(e.into()),
        };
        let old_diff_account = existing_diff
            .as_ref()
            .and_then(|d| d.account_id)
            .unwrap_or(0);
        if input.difference_cents > 0 {
            if let Some(mut diff) = existing_diff {
                diff.time_ms = input.time_ms;
                diff.amount_cents = input.difference_cents;
                diff.account_id = Some(account_id);
                diff.currency_id = RMB_ID;
                diff.currency_amount_cents = None;
                diff.currency_rate_x1000 = 1000;
                diff.last_update_ms = input.now_ms;
                repo.update(&diff)?;
                repo.set_currency_snapshot(diff.id, 100_000_000, "", "identity", false)?;
            } else {
                let id = repo.insert(&Detail {
                    book_id: parent.book_id,
                    detail_type: parent.detail_type,
                    from_src: source::REFUND,
                    time_ms: input.time_ms,
                    amount_cents: input.difference_cents,
                    currency_id: RMB_ID,
                    currency_rate_x1000: 1000,
                    account_id: Some(account_id),
                    remark: Some("退款差额".into()),
                    refund_parent_id: Some(parent_id),
                    last_update_ms: input.now_ms,
                    ..Default::default()
                })?;
                repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            }
        } else if let Some(diff) = existing_diff {
            repo.soft_delete(diff.id)?;
        }
        // 父单累计 = 全部有效退款子单绝对值之和。
        let total_refund = repo.refund_sum(parent_id)?;
        tx.execute(
            "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
            rusqlite::params![total_refund, parent_id],
        )?;
        recalc_accounts_checked(
            tx,
            &[
                parent.account_id.unwrap_or(0),
                parent.target_account_id.unwrap_or(0),
                old_account,
                old_diff_account,
                account_id,
            ],
        )?;
        Ok(id)
    })
}

/// 删除退款子单（软删子单 + 重算父单累计/余额）。
pub(crate) fn delete_detail_refund(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| delete_detail_refund_on(conn, id))
}

/// 连接级 [`delete_detail_refund`]。
pub(crate) fn delete_detail_refund_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let child = DetailRepo::new(conn).get(id)?;
    if child.deleted {
        return Err(StorageError::Invalid("该退款子单已删除".into()));
    }
    if child.detail_type != detail_type::SYSTEM || child.from_src != source::REFUND {
        return Err(StorageError::Invalid("该明细不是退款子单".into()));
    }
    let parent_id = child
        .refund_parent_id
        .ok_or_else(|| StorageError::Invalid("退款子单缺少父账单".into()))?;
    let parent = DetailRepo::new(conn).get(parent_id)?;
    if parent.deleted {
        return Err(StorageError::Invalid("父账单已删除".into()));
    }
    with_writable_book_on(conn, parent.book_id, |tx| {
        let repo = DetailRepo::new(tx);
        // 提前收集既有差额行账户，用于重算余额。
        let mut diff_accounts = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT account_id FROM details
                 WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type <> 4 AND deleted = 0",
            )?;
            let rows = stmt.query_map([parent_id], |r| r.get::<_, Option<i64>>(0))?;
            for r in rows {
                if let Some(a) = r? {
                    diff_accounts.push(a);
                }
            }
        }
        repo.soft_delete(id)?;
        let total_refund = repo.refund_sum(parent_id)?;
        // 只有全部有效退款都被删除时才一并软删共享差额行；仍有其他退款时保留差额行。
        if total_refund == 0 {
            tx.execute(
                "UPDATE details SET deleted = 1
                 WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type <> 4 AND deleted = 0",
                [parent_id],
            )?;
        }
        tx.execute(
            "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
            rusqlite::params![total_refund, parent_id],
        )?;
        let mut affected = vec![
            parent.account_id.unwrap_or(0),
            parent.target_account_id.unwrap_or(0),
            child.account_id.unwrap_or(0),
        ];
        affected.extend(diff_accounts);
        recalc_accounts_checked(tx, &affected)?;
        Ok(())
    })
}

/// 月视图明细：`anchor_ms` 落在哪个账单月就取哪个月（账单月起算日 `month_start`
/// 可能非 1，窗口由 timeutil 划定——Dart 不做日历运算，只回传窗口/锚点）。
///
/// 月导航：上一月 = 以 `month_start_ms - 1` 为锚，下一月 = 以 `month_end_ms` 为锚
/// （与旧 UI `list_shift_month` 完全同法）。
/// 月视图明细（RP-02，显式本地窗口版）：`start_ms/end_ms` 与标题年月由 Dart
/// 用设备本地日历算好，Rust 不再用 UTC 切本地账期。
///
/// `utc_offset_ms` 仅用于把明细归入本地日分组（窗口内部日期键）。
pub(crate) fn day_groups_window(
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    year: i64,
    month: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, BridgeError> {
    with_conn(|conn| {
        day_groups_range_on(conn, book_id, start_ms, end_ms, year, month, utc_offset_ms)
    })
}

/// 连接级 [`day_groups`]。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn day_groups_on(
    conn: &Connection,
    book_id: i64,
    month_start: i64,
    anchor_ms: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    let ms = month_start.max(1) as u32;
    let start = billing_month_start_ms(anchor_ms, ms);
    let end = next_billing_month_start_ms(anchor_ms, ms);
    let (year, month, _) = civil_from_days(start.div_euclid(DAY_MS));
    day_groups_range_on(
        conn,
        book_id,
        start,
        end,
        i64::from(year),
        i64::from(month),
        utc_offset_ms,
    )
}

/// [`day_groups`] / [`day_groups_window`] 的共享实现。
pub(crate) fn day_groups_range_on(
    conn: &Connection,
    book_id: i64,
    start: i64,
    end: i64,
    year: i64,
    month: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    if start >= end {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let summary = DetailRepo::new(conn).month_summary(book_id, start, end)?;
    let details = DetailRepo::new(conn).list_by_range(book_id, start, end)?;
    let hide_system = hide_system_bills(conn);
    let dtos = detail_dtos(conn, &details)?;
    // 输入时间倒序 → 分组段也倒序（同旧 UI：与上一行同日并入，否则开新组）
    let mut days: Vec<DayGroupDto> = Vec::with_capacity(details.len() / 4 + 1);
    for (d, dto) in details.iter().zip(dtos) {
        // 展示策略：隐藏系统明细时整行不出现（不改任何合计；系统行本就不计收支）。
        if hide_system && d.detail_type == detail_type::SYSTEM {
            continue;
        }
        // 待报销支出挂账不进账本流水（由报销管理页承接）：与余额/统计口径一致，
        // 也避免只含待报销行的日期生成空日分组。确认报销（bx_state=2）后自动出现。
        if d.detail_type == detail_type::EXPENSE && d.bx_state == 1 {
            continue;
        }
        // 本地日键：(时间 + 时区偏移) 整除一天 = 本地日序号（与 bridge today_window 同法）
        let local_day = (d.time_ms + utc_offset_ms).div_euclid(DAY_MS);
        let (y, m, dd) = civil_from_days(local_day);
        // 与 month_summary 同一谓词/退款净额（ADR-0039 D3/D5）：日头之和必须
        // 等于月合计，不能在这里另写一套按类型加原额的口径。
        let (inc, exp) = d.regular_stat_delta();
        if let Some(g) = days
            .last_mut()
            .filter(|g| (g.year, g.month, g.day) == (i64::from(y), i64::from(m), i64::from(dd)))
        {
            g.rows.push(dto);
            g.expense_cents += exp;
            g.income_cents += inc;
        } else {
            days.push(DayGroupDto {
                year: i64::from(y),
                month: i64::from(m),
                day: i64::from(dd),
                weekday_index: weekday_index_from_days(local_day),
                expense_cents: exp,
                income_cents: inc,
                rows: vec![dto],
            });
        }
    }
    Ok(MonthDetailDto {
        year,
        month,
        month_start_ms: start,
        month_end_ms: end,
        expense_cents: summary.expense_cents,
        income_cents: summary.income_cents,
        transfer_cents: summary.transfer_cents,
        days,
    })
}

/// 本地日序号 → 星期索引（0=周一；1970-01-01 为周四 → +3）。
pub(crate) fn weekday_index_from_days(days: i64) -> i64 {
    (days + 3).rem_euclid(7)
}

/// 记一笔支出（WP-11 既有入口，WP-12 起与 income/transfer/loan 共用入库路径）：
/// `from=MANUAL`，经统一 resolver 按所选币种与交易日换算入账，入库后重算账户余额（口径同旧 UI `save_draft` 新增分支）。
///
/// - `amount_cents` 必须为正（金额键盘保证；此处再校验一道）；
/// - `group_id`/`category_id`/`account_id` 由 Dart 侧选择器给出（0 = 未选）；
/// - 币种（多币种 Stage 1）：`amount_cents` 为**所选币种的原币金额**，换算在 Rust 侧
///   按 `local_date` 解析；`currency_id=0` 即账本主币直记。
///
/// 连接级 `create_expense`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn create_expense_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::EXPENSE,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 校验明细引用的账户/分类属于同一账本（外键只保证「存在」）。
///
/// 跨账本引用会让账户腿串到另一本的余额与报表；批量改账户/分类尤其容易
/// 把 A 本明细挂到 B 本账户上。`ids <= 0` 视为未设置，跳过。
pub(crate) fn ensure_detail_refs_in_book(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
) -> Result<(), StorageError> {
    ensure_detail_refs_in_book_keeping(
        conn,
        book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
        None,
    )
}

/// 同 [`ensure_detail_refs_in_book`]，但校验 `deleted = 0`；编辑时允许保留
/// 原行既有且未变更的软删引用（`keep`）。
pub(crate) fn ensure_detail_refs_in_book_keeping(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
    keep: Option<&Detail>,
) -> Result<(), StorageError> {
    let check = |sql_live: &str,
                 sql_keep: &str,
                 id: i64,
                 unchanged: bool,
                 label: &str|
     -> Result<(), StorageError> {
        if id <= 0 {
            return Ok(());
        }
        let sql = if unchanged { sql_keep } else { sql_live };
        let ok: i64 = conn.query_row(sql, rusqlite::params![id, book_id], |r| r.get(0))?;
        if ok == 0 {
            return Err(StorageError::Invalid(format!(
                "{label}不属于当前账本或已删除"
            )));
        }
        Ok(())
    };
    check(
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2",
        account_id,
        keep.is_some_and(|d| d.account_id == Some(account_id)),
        "账户",
    )?;
    check(
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2",
        target_account_id,
        keep.is_some_and(|d| d.target_account_id == Some(target_account_id)),
        "对方账户",
    )?;
    check(
        "SELECT COUNT(*) FROM type_groups WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM type_groups WHERE id = ?1 AND book_id = ?2",
        group_id,
        keep.is_some_and(|d| d.group_id == Some(group_id)),
        "分类组",
    )?;
    check(
        "SELECT COUNT(*) FROM categories WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM categories WHERE id = ?1 AND book_id = ?2",
        category_id,
        keep.is_some_and(|d| d.category_id == Some(category_id)),
        "分类",
    )?;
    Ok(())
}

/// 普通收支只有一条账户腿：携带第二端会让余额重算把它当成第二个付款账户
/// （从转账切回支出时表单可能残留目标账户）。写入前明确拒绝，而不是静默丢弃。
pub(crate) fn ensure_no_target_for_single_leg(
    kind: i32,
    target_account_id: i64,
) -> Result<(), StorageError> {
    if matches!(kind, detail_type::EXPENSE | detail_type::INCOME) && target_account_id > 0 {
        return Err(StorageError::Invalid("收支不能指定对方账户".into()));
    }
    Ok(())
}

/// 手动记一笔的公共入库路径（支出/收入/借贷/转账四个 create_* 共用）。
///
/// 与旧 UI `save_draft` 新增分支同口径：`from=MANUAL`、入库后相关账户余额实时重算；
/// 入库与余额重算在同一事务内，任一步失败整体回滚（不会出现「界面报成功但账对不上」）。
/// 转账必须有对方账户且与转出账户不同（存储层 insert 再兜一道）。
///
/// 币种（多币种 Stage 1）：`amount_cents` 是所选币种的原币金额，由统一 resolver
/// 按 `local_date` 解析汇率换算账本主币并写完整快照；`currency_id=0` 为账本主币直记。
#[allow(clippy::too_many_arguments)]
pub(crate) fn insert_manual_on(
    conn: &Connection,
    kind: i32,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
    img_json: Option<String>,
) -> Result<i64, StorageError> {
    insert_manual_on_at(
        conn,
        kind,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        target_account_id,
        occurred_at_ms,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        img_json,
    )
}

/// 手动记一笔入库，显式区分发生时间 `occurred_at_ms` 与审计 `last_update_ms`。
#[allow(clippy::too_many_arguments)]
pub(crate) fn insert_manual_on_at(
    conn: &Connection,
    kind: i32,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    last_update_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
    img_json: Option<String>,
) -> Result<i64, StorageError> {
    with_writable_book_on(conn, book_id, |tx| {
        ensure_detail_refs_in_book(
            tx,
            book_id,
            account_id,
            target_account_id,
            group_id,
            category_id,
        )?;
        if amount_cents <= 0 {
            return Err(StorageError::Invalid("金额必须大于 0".into()));
        }
        if kind == detail_type::TRANSFER {
            if target_account_id <= 0 {
                return Err(StorageError::Invalid("转账缺少对方账户".into()));
            }
            if target_account_id == account_id {
                return Err(StorageError::Invalid("转出与转入账户相同".into()));
            }
        }
        if kind == detail_type::BORROW && category_id <= 0 {
            // 借贷方向由二级分类名映射（借入/收款 +、借出/还款 −），缺分类则余额零影响，拦截
            return Err(StorageError::Invalid("借贷必须选择二级分类".into()));
        }
        ensure_no_target_for_single_leg(kind, target_account_id)?;
        let resolved =
            fx::resolve_detail_amount(tx, book_id, currency_id, amount_cents, local_date)?;
        let detail = Detail {
            book_id,
            detail_type: kind,
            from_src: source::MANUAL,
            time_ms: occurred_at_ms,
            amount_cents: resolved.amount_cents,
            currency_id: resolved.currency_id,
            currency_amount_cents: (resolved.currency_id != 0)
                .then_some(resolved.currency_amount_cents),
            currency_rate_x1000: resolved.currency_rate_x1000,
            group_id: (group_id > 0).then_some(group_id),
            category_id: (category_id > 0).then_some(category_id),
            account_id: (account_id > 0).then_some(account_id),
            target_account_id: (target_account_id > 0).then_some(target_account_id),
            remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
            img_json,
            last_update_ms,
            ..Default::default()
        };
        // 入库与重算同一事务：余额失败回滚，避免「界面报成功但账对不上」。
        let id = DetailRepo::new(tx).insert(&detail)?;
        write_detail_snapshot(tx, id, &resolved)?;
        recalc_accounts_checked(tx, &[account_id, target_account_id])?;
        Ok(id)
    })
}

/// 写入明细汇率快照四列（与明细主行同事务；调用方负责事务边界）。
pub(crate) fn write_detail_snapshot(
    conn: &Connection,
    detail_id: i64,
    resolved: &fx::ConvertedAmount,
) -> Result<(), StorageError> {
    DetailRepo::new(conn).set_currency_snapshot(
        detail_id,
        resolved.currency_rate_e8,
        &resolved.currency_rate_date,
        &resolved.currency_rate_source,
        resolved.currency_rate_est,
    )
}

/// 记一笔完整保存（RP-11）：明细、借贷对方、报销与余额重算在同一事务内，
/// 任一步失败整体回滚，不会留下「界面报失败但账已入」的半成品。
pub(crate) fn save_detail_full(input: DetailSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_detail_full_on(conn, input))
}

/// 写入记一笔选项（RP-31，补丁语义）。
///
/// `None` = 不修改；`Some` = 覆盖。`due_date_ms=Some(0)` 表示明确清除。
/// 类型不适用时拒绝（防止切换类型后把借贷字段误写到支出）。
pub(crate) fn apply_detail_options_on(
    conn: &Connection,
    id: i64,
    kind: i32,
    not_include: Option<bool>,
    paid: Option<bool>,
    due_date_ms: Option<i64>,
) -> Result<(), StorageError> {
    if paid.is_some()
        && !matches!(
            kind,
            detail_type::EXPENSE | detail_type::INCOME | detail_type::BORROW
        )
    {
        return Err(StorageError::Invalid("该账单类型不支持付款状态".into()));
    }
    if due_date_ms.is_some() && kind != detail_type::BORROW {
        return Err(StorageError::Invalid("只有借贷账单可以设置还款日".into()));
    }
    if not_include.is_none() && paid.is_none() && due_date_ms.is_none() {
        return Ok(());
    }
    let mut d = DetailRepo::new(conn).get(id)?;
    if let Some(v) = not_include {
        d.not_include = v;
    }
    if let Some(v) = paid {
        d.paid = Some(v);
        // 支出/收入勾「未付/未收款」= 预记（应收应付）；确认收付后退出预记。
        // 借贷的 paid 仍只表示结算状态，不进入应收应付页（F2-02）。
        if matches!(kind, detail_type::EXPENSE | detail_type::INCOME) {
            d.is_pre = !v;
        }
    }
    if let Some(v) = due_date_ms {
        d.due_date_ms = (v > 0).then_some(v);
    }
    DetailRepo::new(conn).update(&d)?;
    Ok(())
}

/// 写入优惠/手续费（ADR-0045，补丁语义）。
///
/// 只影响展示与筛选，不参与余额/普通收支/预算金额；负数拒绝。
pub(crate) fn apply_extra_amounts_on(
    conn: &Connection,
    id: i64,
    preferential_cents: Option<i64>,
    fee_cents: Option<i64>,
    fee_included: Option<bool>,
) -> Result<(), StorageError> {
    if preferential_cents.is_none() && fee_cents.is_none() && fee_included.is_none() {
        return Ok(());
    }
    if preferential_cents.is_some_and(|v| v < 0) || fee_cents.is_some_and(|v| v < 0) {
        return Err(StorageError::Invalid("优惠/手续费不能为负".into()));
    }
    let repo = DetailRepo::new(conn);
    let mut d = repo.get(id)?;
    if let Some(v) = preferential_cents {
        d.preferential_cents = v;
    }
    if let Some(v) = fee_cents {
        d.fee_cents = v;
    }
    if let Some(v) = fee_included {
        d.fee_included = v;
    }
    repo.update(&d)
}

/// 连接级 [`save_detail_full`]。
pub(crate) fn save_detail_full_on(
    conn: &Connection,
    input: DetailSaveInput,
) -> Result<i64, StorageError> {
    let now_ms = input.now_ms;
    // 图片可能在保存中被清空/替换；旧值与新值都要留给显式删除日志对比。
    let requested_img = input.img_json.clone();
    let mut previous_img: Option<String> = None;
    let guard_book = if input.edit_id > 0 {
        conn.query_row(
            "SELECT book_id FROM details WHERE id = ?1",
            [input.edit_id],
            |r| r.get::<_, i64>(0),
        )?
    } else {
        input.book_id
    };
    let mut stored_img: Option<String> = None;
    let id = with_writable_book_on(conn, guard_book, |tx| {
        let mut affected: Vec<i64> = Vec::new();
        let old_edit = if input.edit_id > 0 {
            Some(DetailRepo::new(tx).get(input.edit_id)?)
        } else {
            None
        };
        ensure_detail_refs_in_book_keeping(
            tx,
            guard_book,
            input.account_id,
            input.target_account_id,
            input.group_id,
            input.category_id,
            old_edit.as_ref(),
        )?;
        let id = if input.edit_id > 0 {
            let old = DetailRepo::new(tx).get(input.edit_id)?;
            // A08: 编辑分支强制校验账本归属一致
            if input.book_id != old.book_id {
                return Err(StorageError::Invalid("不能跨账本编辑明细".into()));
            }
            // A09: 禁止用单笔编辑保存组合行
            if old.combo_group_id.is_some() {
                return Err(StorageError::Invalid(
                    "组合账单不能通过单笔编辑保存，请使用组合编辑".into(),
                ));
            }
            previous_img = old.img_json.clone();
            // 旧外币明细按交易日重算；原行已停用的币种允许保留。
            let resolved = fx::resolve_detail_amount_for_edit(
                tx,
                guard_book,
                input.currency_id,
                input.amount_cents,
                &input.local_date,
                old.currency_id,
            )?;
            let new_base = resolved.amount_cents;
            // 已发生退款不能被编辑后的金额吞掉，也不允许切换账单类型（F1-02）。
            if (old.refund_amount_cents.unwrap_or(0) > 0
                || !DetailRepo::new(tx).list_refunds(old.id)?.is_empty())
                && i64::from(old.detail_type) != input.detail_type
            {
                return Err(StorageError::Invalid("已有退款的账单不能切换类型".into()));
            }
            if new_base < old.refund_amount_cents.unwrap_or(0) {
                return Err(StorageError::Invalid("账单金额不能小于已退款金额".into()));
            }
            affected.extend(old.account_id);
            affected.extend(old.target_account_id);
            update_detail_on_impl(
                tx,
                input.edit_id,
                input.detail_type,
                input.amount_cents,
                input.group_id,
                input.category_id,
                input.account_id,
                input.target_account_id,
                input.occurred_at_ms,
                input.now_ms,
                input.remark.clone(),
                input.currency_id,
                &input.local_date,
                true,
            )?;
            affected.push(input.account_id);
            affected.push(input.target_account_id);
            input.edit_id
        } else {
            let kind = i32::try_from(input.detail_type).map_err(|_| {
                StorageError::Invalid(format!("非法账单类型: {}", input.detail_type))
            })?;
            let id = insert_manual_on(
                tx,
                kind,
                input.book_id,
                input.amount_cents,
                input.group_id,
                input.category_id,
                input.account_id,
                input.target_account_id,
                input.occurred_at_ms,
                input.remark.clone(),
                input.currency_id,
                &input.local_date,
                None,
            )?;
            affected.push(input.account_id);
            affected.push(input.target_account_id);
            id
        };
        // 选项补丁（not_include / paid / 还款日）：未传 = 保持旧值，传了 = 覆盖。
        let kind_i32 = i32::try_from(input.detail_type)
            .map_err(|_| StorageError::Invalid(format!("非法账单类型: {}", input.detail_type)))?;
        apply_detail_options_on(
            tx,
            id,
            kind_i32,
            input.not_include,
            input.paid,
            input.due_date_ms,
        )?;
        if let Some(budget_exclude) = input.budget_exclude {
            tx.execute(
                "UPDATE details SET budget_exclude = ?1 WHERE id = ?2",
                rusqlite::params![budget_exclude, id],
            )?;
        }
        // B09: 转账新保存/编辑恒置 preferential_cents = 0（历史存量行不动）
        let effective_pref = if kind_i32 == detail_type::TRANSFER {
            Some(0)
        } else {
            input.preferential_cents
        };
        // 优惠/手续费（ADR-0045）：补丁语义，负数拒绝。
        apply_extra_amounts_on(tx, id, effective_pref, input.fee_cents, input.fee_included)?;
        // 借贷对方引用规则（新建/编辑/切换类型统一校验）。
        apply_counterparty_on(
            tx,
            id,
            guard_book,
            old_edit.as_ref(),
            kind_i32,
            input.counterparty_member_id,
        )?;
        if let Some(state) = input.bx_state {
            set_bx_state_on(tx, id, state)?;
        }
        if let Some(address) = input.address {
            let normalized = normalize_address(&address)?;
            tx.execute(
                "UPDATE details SET address = ?1 WHERE id = ?2",
                rusqlite::params![normalized, id],
            )?;
        }
        if let Some(img) = input.img_json {
            stored_img = normalize_photos_json(&img)?;
            tx.execute(
                "UPDATE details SET img_json = ?1 WHERE id = ?2",
                rusqlite::params![&stored_img, id],
            )?;
        }
        // 余额重算必须冒泡：失败即回滚明细与关系写入
        recalc_accounts_checked(tx, &affected)?;
        Ok(id)
    })?;
    if requested_img.is_some() {
        // 提交后再记删除日志：日志失败不回滚账单，但错误要冒泡提示同步可能滞后。
        record_explicit_photo_removals(
            conn,
            previous_img.as_deref(),
            stored_img.as_deref(),
            rstar_storage::photo_sync::DeleteSource::Unbind,
            id,
            now_ms,
        )?;
    }
    Ok(id)
}

pub(crate) fn member_err(code: &str, detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!("MEMBER_ERR:{code}: {}", detail.into()))
}

/// 校验并写入/保留明细的借贷对方引用（事务内）。
pub(crate) fn apply_counterparty_on(
    conn: &Connection,
    detail_id: i64,
    book_id: i64,
    old: Option<&Detail>,
    new_type: i32,
    requested: Option<i64>,
) -> Result<(), StorageError> {
    let repo = MemberRepo::new(conn);
    let old_cp = if old.is_some() {
        repo.get_detail_counterparty(detail_id)?
    } else {
        None
    };
    let was_borrow = old
        .map(|d| d.detail_type == detail_type::BORROW)
        .unwrap_or(false);
    let live = repo.live_members_exist(book_id)?;
    let validate_live = |id: i64| -> Result<i64, StorageError> {
        let Some(m) = repo.find(id)? else {
            return Err(member_err(
                "counterparty_invalid",
                format!("成员不存在: {id}"),
            ));
        };
        if m.book_id != book_id {
            return Err(member_err("counterparty_invalid", "成员不属于当前账本"));
        }
        if m.deleted {
            return Err(member_err("counterparty_deleted", "成员已删除"));
        }
        Ok(m.id)
    };
    if new_type == detail_type::BORROW {
        let target = match requested {
            Some(0) => {
                if live {
                    return Err(member_err("counterparty_required", "请选择借贷对方成员"));
                }
                None
            }
            Some(id) if id > 0 => {
                if let Some(cp) = old_cp.as_ref() {
                    if was_borrow && cp.member_id == id {
                        Some(id)
                    } else {
                        Some(validate_live(id)?)
                    }
                } else if live {
                    Some(validate_live(id)?)
                } else {
                    return Err(member_err("counterparty_invalid", "当前账本没有可用成员"));
                }
            }
            _ => {
                if let Some(cp) = old_cp.as_ref() {
                    if was_borrow {
                        Some(cp.member_id)
                    } else {
                        let id = validate_live(cp.member_id)?;
                        Some(id)
                    }
                } else if live {
                    return Err(member_err("counterparty_required", "请选择借贷对方成员"));
                } else {
                    None
                }
            }
        };
        let current = repo.detail_counterparty_id(detail_id)?;
        if current != target {
            repo.set_detail_counterparty(detail_id, target)?;
        }
        return Ok(());
    }
    // 非 BORROW：不允许选择对方；切换出 BORROW 需显式清除或拒绝。
    if let Some(id) = requested {
        if id > 0 {
            return Err(member_err(
                "counterparty_not_allowed",
                "只有借贷账单可以设置对方成员",
            ));
        }
        if id == 0 {
            repo.set_detail_counterparty(detail_id, None)?;
            return Ok(());
        }
    }
    if let Some(cp) = old_cp.as_ref() {
        if was_borrow {
            return Err(member_err(
                "counterparty_present",
                "切换账单类型前请确认清除对方成员",
            ));
        }
        return Err(member_err(
            "counterparty_present",
            format!("非借贷账单存在对方成员: {}", cp.member_id),
        ));
    }
    Ok(())
}

pub(crate) fn normalize_address(address: &str) -> Result<Option<String>, StorageError> {
    let a = address.trim();
    if a.is_empty() {
        return Ok(None);
    }
    if a.chars().count() > 200 {
        return Err(StorageError::Invalid("地址不能超过 200 字".into()));
    }
    Ok(Some(a.to_string()))
}

/// 严格版余额重算：任一账户失败即返回错误（供事务命令回滚）。
pub(crate) fn recalc_accounts_checked(conn: &Connection, ids: &[i64]) -> Result<(), StorageError> {
    let a_repo = AccountRepo::new(conn);
    let mut seen = Vec::new();
    for id in ids.iter().copied().filter(|id| *id > 0) {
        if seen.contains(&id) {
            continue;
        }
        seen.push(id);
        if let Err(e) = a_repo.recalc_balance(id) {
            log::error!("账户余额重算失败 id={id}: {e}");
            return Err(e);
        }
    }
    Ok(())
}

/// 组合保存：整组插入/替换与余额重算在同一事务内，任一失败整体回滚。
pub(crate) fn save_detail_combo(input: ComboSaveInput) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| save_detail_combo_on(conn, input))
}

/// 连接级 [`save_detail_combo`]。
fn save_combo_parts_insert_on(
    tx: &Connection,
    input: &ComboSaveInput,
    kind: i32,
    book_id: i64,
    mut affected: Vec<i64>,
    preserved_budget_exclude: Option<bool>,
) -> Result<Vec<i64>, StorageError> {
    for p in &input.parts {
        let target = if kind == detail_type::TRANSFER {
            input.target_account_id
        } else {
            p.target_account_id
        };
        ensure_detail_refs_in_book(
            tx,
            book_id,
            p.account_id,
            target,
            input.group_id,
            input.category_id,
        )?;
    }

    let mut ids: Vec<i64> = Vec::with_capacity(input.parts.len());
    for p in &input.parts {
        let target = if kind == detail_type::TRANSFER {
            input.target_account_id
        } else {
            p.target_account_id
        };
        let id = insert_manual_on(
            tx,
            kind,
            book_id,
            p.amount_cents,
            input.group_id,
            input.category_id,
            p.account_id,
            target,
            input.occurred_at_ms,
            input.remark.clone(),
            input.currency_id,
            &input.local_date,
            None,
        )?;
        affected.push(p.account_id);
        affected.push(target);
        ids.push(id);
    }
    let group_id = ids[0];
    let combo_name =
        (!input.combo_name.trim().is_empty()).then(|| input.combo_name.trim().to_string());
    let address = normalize_address(&input.address)?;
    for (index, id) in ids.iter().enumerate() {
        let repo = DetailRepo::new(tx);
        let mut d = repo.get(*id)?;
        d.combo_group_id = Some(group_id);
        d.combo_name = combo_name.clone();
        if index == 0 {
            d.address = address.clone();
            d.img_json =
                (!input.img_json.trim().is_empty()).then(|| input.img_json.trim().to_string());
        }
        repo.update(&d)?;
    }
    for id in &ids {
        apply_detail_options_on(
            tx,
            *id,
            kind,
            input.not_include,
            input.paid,
            input.due_date_ms,
        )?;
        if let Some(budget_exclude) = input.budget_exclude.or(preserved_budget_exclude) {
            tx.execute(
                "UPDATE details SET budget_exclude = ?1 WHERE id = ?2",
                rusqlite::params![budget_exclude, *id],
            )?;
        }
        if let Some(state) = input.bx_state {
            set_bx_state_on(tx, *id, state)?;
        }
    }
    // B09: 转账组合新保存/编辑恒置 preferential_cents = 0
    let combo_pref = if kind == detail_type::TRANSFER {
        0
    } else {
        input.preferential_cents.max(0)
    };
    // 优惠/手续费只记首片（ADR-0045 D3，对齐原版 clone 行为）。
    apply_extra_amounts_on(
        tx,
        group_id,
        Some(combo_pref),
        Some(input.fee_cents.max(0)),
        Some(input.fee_included),
    )?;
    recalc_accounts_checked(tx, &affected)?;
    Ok(ids)
}

pub(crate) fn save_detail_combo_on(
    conn: &Connection,
    input: ComboSaveInput,
) -> Result<Vec<i64>, StorageError> {
    let now_ms = input.now_ms;
    // 组合图片只挂在组根首片；旧/新值用于提交后的显式删除日志。
    let new_root_img =
        (!input.img_json.trim().is_empty()).then(|| input.img_json.trim().to_string());
    let kind = u8::try_from(input.detail_type)
        .ok()
        .map(i32::from)
        .filter(|k| (0..=3).contains(k))
        .ok_or_else(|| StorageError::Invalid(format!("非法账单类型: {}", input.detail_type)))?;
    if input.parts.len() < 2 {
        return Err(StorageError::Invalid("组合账户至少需要两个账户".into()));
    }
    if kind == detail_type::BORROW {
        return Err(member_err(
            "combo_loan_not_allowed",
            "组合支付不支持借贷账单",
        ));
    }
    if input.total_cents <= 0 {
        return Err(StorageError::Invalid("组合金额必须大于 0".into()));
    }
    let mut seen = std::collections::HashSet::new();
    let mut sum: i64 = 0;
    for p in &input.parts {
        if p.account_id <= 0 {
            return Err(StorageError::Invalid("组合账户不能为空".into()));
        }
        if p.amount_cents <= 0 {
            return Err(StorageError::Invalid("每个账户的金额必须大于 0".into()));
        }
        if !seen.insert(p.account_id) {
            return Err(StorageError::Invalid("组合账户不能重复".into()));
        }
        sum = sum
            .checked_add(p.amount_cents)
            .ok_or_else(|| StorageError::Invalid("组合金额溢出".into()))?;
    }
    if sum != input.total_cents {
        return Err(StorageError::Invalid(format!(
            "组合金额合计 {sum} 与总额 {} 不一致",
            input.total_cents
        )));
    }

    type ComboEditCtx = (
        i64,
        Vec<Detail>,
        bool,
        Option<bool>,
        Option<String>,
        Vec<i64>,
    );
    let (ids, sidecar_target_id, previous_root_img) = with_checked_tx_value_on(
        conn,
        |conn| -> Result<(i64, Option<ComboEditCtx>), StorageError> {
            if input.edit_group_id > 0 {
                let anchor = DetailRepo::new(conn).get(input.edit_group_id)?;
                // A09: 禁止普通单笔通过组合编辑转为组合
                if anchor.combo_group_id.is_none() {
                    return Err(StorageError::Invalid("目标不是组合账单".into()));
                }
                let book_id = anchor.book_id;
                let group_id = anchor.combo_group_id.unwrap_or(anchor.id);
                let members = DetailRepo::new(conn).list_combo_group(group_id)?;
                if members.len() < 2 {
                    return Err(StorageError::Invalid("目标不是组合账单".into()));
                }
                let preserved_budget_exclude = members
                    .iter()
                    .find(|m| m.id == group_id)
                    .or_else(|| members.first())
                    .map(|m| m.budget_exclude);
                let previous_root_img = members
                    .iter()
                    .find(|m| m.id == group_id)
                    .and_then(|m| m.img_json.clone());
                let mut has_refunds = false;
                let mut affected: Vec<i64> = Vec::new();
                for m in &members {
                    fx::ensure_book_writable(conn, m.book_id)?;
                    if m.refund_amount_cents.unwrap_or(0) > 0
                        || !DetailRepo::new(conn).list_refunds(m.id)?.is_empty()
                    {
                        has_refunds = true;
                    }
                    affected.push(m.account_id.unwrap_or(0));
                    affected.push(m.target_account_id.unwrap_or(0));
                }
                Ok((
                    book_id,
                    Some((
                        group_id,
                        members,
                        has_refunds,
                        preserved_budget_exclude,
                        previous_root_img,
                        affected,
                    )),
                ))
            } else {
                fx::ensure_book_writable(conn, input.book_id)?;
                Ok((input.book_id, None))
            }
        },
        |(book_id, edit_ctx), tx| -> Result<(Vec<i64>, i64, Option<String>), StorageError> {
            if let Some((
                group_id,
                members,
                has_refunds,
                preserved_budget_exclude,
                previous_root_img,
                affected,
            )) = edit_ctx
            {
                if has_refunds {
                    // 账户结构必须保持不变：按账户 id 一一对应原位改写金额/分类/状态。
                    if members.len() != input.parts.len() {
                        return Err(StorageError::Invalid(
                            "组合账单已有退款，不能增删分片账户".into(),
                        ));
                    }
                    let mut members_by_account = std::collections::HashMap::new();
                    for m in &members {
                        members_by_account.insert(m.account_id.unwrap_or(0), m.clone());
                    }
                    for p in &input.parts {
                        if !members_by_account.contains_key(&p.account_id) {
                            return Err(StorageError::Invalid(
                                "组合账单已有退款，不能更换分片账户".into(),
                            ));
                        }
                    }
                    let mut ids = Vec::with_capacity(input.parts.len());
                    for p in &input.parts {
                        let Some(mut d) = members_by_account.remove(&p.account_id) else {
                            return Err(StorageError::Invalid("组合分片账户重复".into()));
                        };
                        let target = if kind == detail_type::TRANSFER {
                            input.target_account_id
                        } else {
                            p.target_account_id
                        };
                        ensure_detail_refs_in_book_keeping(
                            tx,
                            d.book_id,
                            p.account_id,
                            target,
                            input.group_id,
                            input.category_id,
                            Some(&d),
                        )?;
                        if input.category_id > 0 {
                            let c = CategoryRepo::new(tx).get_category(input.category_id)?;
                            d.group_id = Some(c.group_id);
                            d.category_id = Some(input.category_id);
                        } else {
                            d.group_id = (input.group_id > 0).then_some(input.group_id);
                            d.category_id = None;
                        }
                        // 与新建分支共用统一 resolver：原币 → 账本主币，原币金额随片保存。
                        // 不能直接把分片金额写进 amount_cents，否则已退款的外币组合
                        // 原位编辑会把「10 美元」写成「10 元」，净额从 196 元掉到 16 元。
                        let resolved = fx::resolve_detail_amount_for_edit(
                            tx,
                            d.book_id,
                            input.currency_id,
                            p.amount_cents,
                            &input.local_date,
                            d.currency_id,
                        )?;
                        if resolved.amount_cents < d.refund_amount_cents.unwrap_or(0) {
                            return Err(StorageError::Invalid("分片金额不能小于已退款金额".into()));
                        }
                        d.amount_cents = resolved.amount_cents;
                        d.currency_amount_cents =
                            (resolved.currency_id != 0).then_some(resolved.currency_amount_cents);
                        d.currency_id = resolved.currency_id;
                        d.currency_rate_x1000 = resolved.currency_rate_x1000;
                        d.time_ms = input.occurred_at_ms;
                        d.remark = (!input.remark.trim().is_empty())
                            .then(|| input.remark.trim().to_string());
                        d.combo_name = (!input.combo_name.trim().is_empty())
                            .then(|| input.combo_name.trim().to_string());
                        if d.id == group_id {
                            d.address = normalize_address(&input.address)?;
                            d.img_json = (!input.img_json.trim().is_empty())
                                .then(|| input.img_json.trim().to_string());
                        }
                        d.target_account_id =
                            (kind == detail_type::TRANSFER || target > 0).then_some(target);
                        d.last_update_ms = input.now_ms;
                        DetailRepo::new(tx).update(&d)?;
                        write_detail_snapshot(tx, d.id, &resolved)?;
                        apply_detail_options_on(
                            tx,
                            d.id,
                            kind,
                            input.not_include,
                            input.paid,
                            input.due_date_ms,
                        )?;
                        if let Some(budget_exclude) = input.budget_exclude {
                            tx.execute(
                                "UPDATE details SET budget_exclude = ?1 WHERE id = ?2",
                                rusqlite::params![budget_exclude, d.id],
                            )?;
                        }
                        if let Some(state) = input.bx_state {
                            set_bx_state_on(tx, d.id, state)?;
                        }
                        ids.push(d.id);
                    }
                    // B09: 转账组合新保存/编辑恒置 preferential_cents = 0
                    let combo_pref = if kind == detail_type::TRANSFER {
                        0
                    } else {
                        input.preferential_cents.max(0)
                    };
                    apply_extra_amounts_on(
                        tx,
                        group_id,
                        Some(combo_pref),
                        Some(input.fee_cents.max(0)),
                        Some(input.fee_included),
                    )?;
                    recalc_accounts_checked(tx, &affected)?;
                    return Ok((ids, group_id, previous_root_img));
                }
                let ids: Vec<i64> = members.iter().map(|m| m.id).collect();
                DetailRepo::new(tx).soft_delete_many(&ids)?;
                let new_ids = save_combo_parts_insert_on(
                    tx,
                    &input,
                    kind,
                    book_id,
                    affected,
                    preserved_budget_exclude,
                )?;
                let target_id = new_ids.first().copied().unwrap_or(0);
                return Ok((new_ids, target_id, previous_root_img));
            }
            let new_ids = save_combo_parts_insert_on(tx, &input, kind, book_id, Vec::new(), None)?;
            let target_id = new_ids.first().copied().unwrap_or(0);
            Ok((new_ids, target_id, None))
        },
    )?;
    record_explicit_photo_removals(
        conn,
        previous_root_img.as_deref(),
        new_root_img.as_deref(),
        rstar_storage::photo_sync::DeleteSource::Unbind,
        sidecar_target_id,
        now_ms,
    )?;
    Ok(ids)
}

/// 组合组有效子单（组根或任一行 id 均可；非组合行返回其自身一条）。
pub(crate) fn list_combo_parts(id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_combo_parts_on(conn, id))
}

/// 连接级 [`list_combo_parts`]。
pub(crate) fn list_combo_parts_on(
    conn: &Connection,
    id: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    let d = DetailRepo::new(conn).get(id)?;
    let group_id = d.combo_group_id.unwrap_or(d.id);
    let mut rows = DetailRepo::new(conn).list_combo_group(group_id)?;
    if rows.is_empty() {
        rows.push(d);
    }
    detail_dtos(conn, &rows)
}

/// 整组软删（组合支付/收款/转出/还款）；有退款子单时拒绝。
pub(crate) fn soft_delete_combo(group_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_combo_on(conn, group_id))
}

/// 连接级 [`soft_delete_combo`]。
pub(crate) fn soft_delete_combo_on(conn: &Connection, group_id: i64) -> Result<(), StorageError> {
    with_checked_tx_value_on(
        conn,
        |conn| {
            let members = DetailRepo::new(conn).list_combo_group(group_id)?;
            if members.len() < 2 {
                return Err(StorageError::Invalid("目标不是组合账单".into()));
            }
            let mut accounts: Vec<i64> = Vec::new();
            for m in &members {
                fx::ensure_book_writable(conn, m.book_id)?;
                if m.refund_amount_cents.unwrap_or(0) > 0
                    || !DetailRepo::new(conn).list_refunds(m.id)?.is_empty()
                {
                    return Err(StorageError::Invalid(
                        "组合账单已有退款，不能整组删除".into(),
                    ));
                }
                accounts.push(m.account_id.unwrap_or(0));
                accounts.push(m.target_account_id.unwrap_or(0));
            }
            let ids: Vec<i64> = members.iter().map(|m| m.id).collect();
            Ok((ids, accounts))
        },
        |(ids, accounts), tx| {
            DetailRepo::new(tx).soft_delete_many(&ids)?;
            recalc_accounts_checked(tx, &accounts)?;
            Ok(())
        },
    )
}

/// 拆分一条明细（原单软删；子单同账户/币种/类型，标签/图片/地址复刻）。
pub(crate) fn split_detail(input: SplitDetailInput) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| split_detail_on(conn, &input))
}

/// 连接级 [`split_detail`]。
pub(crate) fn split_detail_on(
    conn: &Connection,
    input: &SplitDetailInput,
) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.parts.len() < 2 {
        return Err(StorageError::Invalid("拆分至少需要两片".into()));
    }
    let d_repo = DetailRepo::new(conn);
    let orig = d_repo.get(input.detail_id)?;
    if orig.deleted {
        return Err(StorageError::Invalid("原账单已删除".into()));
    }
    if !matches!(orig.detail_type, detail_type::EXPENSE | detail_type::INCOME) {
        return Err(StorageError::Invalid("转账/借贷/退款不能拆分".into()));
    }
    if orig.combo_group_id.is_some()
        || orig.split_parent_id.is_some()
        || orig.merged_into_id.is_some()
    {
        return Err(StorageError::Invalid("组合/拆分/合并账单不能再拆分".into()));
    }
    if orig.is_pre
        || orig.refund_amount_cents.unwrap_or(0) > 0
        || !d_repo.list_refunds(orig.id)?.is_empty()
    {
        return Err(StorageError::Invalid(
            "有退款/预付/成员分摊的账单不能拆分".into(),
        ));
    }
    if orig.amount_cents <= 0 {
        return Err(StorageError::Invalid("原账单金额必须大于 0".into()));
    }
    // 外币拆分只有基准币分片输入，没有原币尾差分配规则；直接拒绝，
    // 避免子单丢失原币快照导致金额口径错位。
    if orig.currency_id != RMB_ID || orig.currency_amount_cents.is_some() {
        return Err(StorageError::Invalid("外币账单暂不支持拆分".into()));
    }
    // 优惠/手续费只记在首行，拆分不复制会静默丢失；先在写入前拒绝。
    if orig.preferential_cents != 0 || orig.fee_cents != 0 {
        return Err(StorageError::Invalid(
            "含优惠/手续费的账单暂不支持拆分".into(),
        ));
    }
    let mut sum = 0i64;
    for p in &input.parts {
        if p.amount_cents <= 0 {
            return Err(StorageError::Invalid("拆分金额必须大于 0".into()));
        }
        sum = sum
            .checked_add(p.amount_cents)
            .ok_or_else(|| StorageError::Invalid("拆分金额溢出".into()))?;
    }
    if sum != orig.amount_cents {
        return Err(StorageError::Invalid(format!(
            "拆分金额合计 {sum} 与原单 {} 不一致",
            orig.amount_cents
        )));
    }
    with_writable_book_on(conn, orig.book_id, |tx| {
        let d_repo = DetailRepo::new(tx);
        let mut ids = Vec::with_capacity(input.parts.len());
        for p in &input.parts {
            let (group_id, category_id) = if p.category_id > 0 {
                let c = CategoryRepo::new(tx).get_category(p.category_id)?;
                if c.deleted || c.book_id != orig.book_id || c.detail_type != orig.detail_type {
                    return Err(StorageError::Invalid(
                        "拆分分类无效或不属于当前账本/类型".into(),
                    ));
                }
                (Some(c.group_id), Some(p.category_id))
            } else if p.group_id > 0 {
                let g = CategoryRepo::new(tx).get_group(p.group_id)?;
                if g.deleted || g.book_id != orig.book_id || g.detail_type != orig.detail_type {
                    return Err(StorageError::Invalid(
                        "拆分分类组无效或不属于当前账本/类型".into(),
                    ));
                }
                (Some(p.group_id), None)
            } else {
                (orig.group_id, orig.category_id)
            };
            let id = d_repo.insert(&Detail {
                book_id: orig.book_id,
                detail_type: orig.detail_type,
                from_src: orig.from_src,
                time_ms: orig.time_ms,
                amount_cents: p.amount_cents,
                currency_id: RMB_ID,
                currency_amount_cents: None,
                currency_rate_x1000: 1000,
                import_batch_id: orig.import_batch_id,
                group_id,
                category_id,
                account_id: orig.account_id,
                target_account_id: None,
                remark: if p.remark.trim().is_empty() {
                    orig.remark.clone()
                } else {
                    Some(p.remark.trim().to_string())
                },
                img_json: orig.img_json.clone(),
                address: orig.address.clone(),
                split_parent_id: Some(orig.id),
                bx_state: orig.bx_state,
                is_reimburse: orig.is_reimburse,
                not_include: orig.not_include,
                budget_exclude: orig.budget_exclude,
                paid: orig.paid,
                due_date_ms: orig.due_date_ms,
                last_update_ms: orig.last_update_ms,
                ..Default::default()
            })?;
            d_repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            ids.push(id);
        }
        DetailRepo::new(tx).soft_delete(orig.id)?;
        if let Some(account_id) = orig.account_id {
            recalc_accounts_checked(tx, &[account_id])?;
        }
        Ok(ids)
    })
}

/// 合并 2..N 条同账户/同币种/同类型明细。
pub(crate) fn merge_details(input: MergeDetailsInput) -> Result<i64, BridgeError> {
    with_conn(|conn| merge_details_on(conn, &input))
}

/// 连接级 [`merge_details`]。
pub(crate) fn merge_details_on(
    conn: &Connection,
    input: &MergeDetailsInput,
) -> Result<i64, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.len() < 2 {
        return Err(StorageError::Invalid("合并至少需要两条账单".into()));
    }
    let mut ids = input.ids.clone();
    ids.sort_unstable();
    ids.dedup();
    if ids.len() < 2 {
        return Err(StorageError::Invalid("合并账单不能重复".into()));
    }
    let d_repo = DetailRepo::new(conn);
    let mut rows = Vec::with_capacity(ids.len());
    for id in &ids {
        let d = d_repo.get(*id)?;
        if d.deleted {
            return Err(StorageError::Invalid("不能合并已删除账单".into()));
        }
        if !matches!(d.detail_type, detail_type::EXPENSE | detail_type::INCOME) {
            return Err(StorageError::Invalid("只能合并支出/收入".into()));
        }
        if d.combo_group_id.is_some()
            || d.split_parent_id.is_some()
            || d.merged_into_id.is_some()
            || !d_repo.list_merge_sources(d.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "组合/拆分/已合并账单不能再合并".into(),
            ));
        }
        if d.is_pre
            || d.refund_amount_cents.unwrap_or(0) > 0
            || !d_repo.list_refunds(d.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "有退款/预付/成员分摊的账单不能合并".into(),
            ));
        }
        rows.push(d);
    }
    let first = &rows[0];
    let first_snapshot = DetailRepo::new(conn).currency_snapshot(first.id)?;
    for d in &rows[1..] {
        // 结果单只保留一份分类/商家/计入/结算/币种与汇率快照字段，混合语义会让统计
        // 口径随「首行是谁」整体翻转，因此在写入前拒绝，而不是静默取首行。
        if d.book_id != first.book_id
            || d.detail_type != first.detail_type
            || d.account_id != first.account_id
            || d.currency_id != first.currency_id
            || d.target_account_id != first.target_account_id
            || d.currency_rate_x1000 != first.currency_rate_x1000
            || DetailRepo::new(conn).currency_snapshot(d.id)? != first_snapshot
            || d.group_id != first.group_id
            || d.category_id != first.category_id
            || d.not_include != first.not_include
            || d.budget_exclude != first.budget_exclude
            || d.bx_state != first.bx_state
            || d.is_reimburse != first.is_reimburse
            || d.paid != first.paid
            || d.due_date_ms != first.due_date_ms
            || d.installment != first.installment
        {
            return Err(StorageError::Invalid(
                "只能合并同账本/同账户/同类型且分类、币种、汇率快照、计入与结算状态一致的账单"
                    .into(),
            ));
        }
    }
    // 来源只在完全一致且非空时继承到结果；混合来源由撤销时沿
    // `merged_into_id` 反查来源处理，不靠结果单的批次号猜测。
    let mut shared_batch = first.import_batch_id;
    for d in &rows[1..] {
        if d.import_batch_id != shared_batch {
            shared_batch = None;
            break;
        }
    }
    // 优惠/手续费只记在首行，合并成一行会静默丢掉其余行；先行拒绝。
    if rows
        .iter()
        .any(|d| d.preferential_cents != 0 || d.fee_cents != 0)
    {
        return Err(StorageError::Invalid(
            "含优惠/手续费的账单暂不支持合并".into(),
        ));
    }
    let total = rows.iter().try_fold(0i64, |acc, d| {
        acc.checked_add(d.amount_cents)
            .ok_or_else(|| StorageError::Invalid("合并金额溢出".into()))
    })?;
    // 外币保留原币合计；缺原币金额则拒绝，避免结果单只剩基准币。
    let currency_amount_cents = if first.currency_id == RMB_ID {
        None
    } else {
        let mut sum = 0i64;
        for d in &rows {
            let Some(v) = d.currency_amount_cents else {
                return Err(StorageError::Invalid(
                    "外币账单元币金额缺失，无法合并".into(),
                ));
            };
            sum = sum
                .checked_add(v)
                .ok_or_else(|| StorageError::Invalid("原币金额溢出".into()))?;
        }
        Some(sum)
    };
    if total <= 0 {
        return Err(StorageError::Invalid("合并金额必须大于 0".into()));
    }
    let remark = if input.remark.trim().is_empty() {
        let mut parts: Vec<String> = Vec::new();
        for d in &rows {
            if let Some(r) = d.remark.as_deref().map(str::trim) {
                if !r.is_empty() && !parts.iter().any(|p| p == r) {
                    parts.push(r.to_string());
                }
            }
        }
        (!parts.is_empty()).then(|| parts.join(" / "))
    } else {
        Some(input.remark.trim().to_string())
    };
    let latest = rows
        .iter()
        .map(|d| d.time_ms)
        .max()
        .unwrap_or(first.time_ms);
    with_writable_book_on(conn, first.book_id, |tx| {
        let new_id = DetailRepo::new(tx).insert(&Detail {
            book_id: first.book_id,
            detail_type: first.detail_type,
            from_src: first.from_src,
            time_ms: latest,
            amount_cents: total,
            currency_id: first.currency_id,
            currency_amount_cents,
            currency_rate_x1000: first.currency_rate_x1000,
            group_id: first.group_id,
            category_id: first.category_id,
            account_id: first.account_id,
            remark,
            img_json: first.img_json.clone(),
            address: first.address.clone(),
            bx_state: first.bx_state,
            is_reimburse: first.is_reimburse,
            not_include: first.not_include,
            budget_exclude: first.budget_exclude,
            paid: first.paid,
            due_date_ms: first.due_date_ms,
            installment: first.installment,
            import_batch_id: shared_batch,
            last_update_ms: first.last_update_ms,
            ..Default::default()
        })?;
        DetailRepo::new(tx).set_currency_snapshot(
            new_id,
            first_snapshot.0,
            &first_snapshot.1,
            &first_snapshot.2,
            first_snapshot.3,
        )?;
        let d_repo = DetailRepo::new(tx);
        for d in &rows {
            if !d_repo.mark_merged_into(d.id, new_id)? {
                return Err(StorageError::Invalid(
                    "合并原单状态已变化，请刷新后重试".into(),
                ));
            }
        }
        if let Some(account_id) = first.account_id {
            recalc_accounts_checked(tx, &[account_id])?;
        }
        Ok(new_id)
    })
}

/// 同账本复制明细（新 id、可选新发生时间；标签一并复制）。
pub(crate) fn copy_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| copy_details_on(conn, &ids, now_ms))
}

/// 连接级 [`copy_details`]。
pub(crate) fn copy_details_on(
    conn: &Connection,
    ids: &[i64],
    now_ms: i64,
) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    type PreparedCopy = (Detail, (i64, String, String, bool), Option<i64>);
    with_checked_tx_value_on(
        conn,
        |conn| -> Result<(Vec<PreparedCopy>, Vec<i64>), StorageError> {
            let mut out = Vec::with_capacity(ids.len());
            let mut accounts = Vec::new();
            for id in ids {
                let d = DetailRepo::new(conn).get(*id)?;
                if d.deleted {
                    return Err(StorageError::Invalid("不能复制已删除账单".into()));
                }
                if d.from_src == source::REFUND || d.detail_type == detail_type::SYSTEM {
                    return Err(StorageError::Invalid("退款或系统账单不能复制".into()));
                }
                if d.combo_group_id.is_some()
                    || d.merged_into_id.is_some()
                    || d.refund_amount_cents.unwrap_or(0) > 0
                    || !DetailRepo::new(conn).list_refunds(d.id)?.is_empty()
                {
                    return Err(StorageError::Invalid(
                        "组合/合并/有退款的账单请用组合或拆分工具处理".into(),
                    ));
                }
                fx::ensure_book_writable(conn, d.book_id)?;
                let snapshot = DetailRepo::new(conn).currency_snapshot(d.id)?;
                let source_cp = if d.detail_type == detail_type::BORROW {
                    let mrepo = MemberRepo::new(conn);
                    let cp = mrepo.get_detail_counterparty(d.id)?;
                    if let Some(c) = cp.as_ref() {
                        if c.deleted {
                            return Err(member_err("counterparty_deleted", "借贷对方成员已删除"));
                        }
                    } else if mrepo.live_members_exist(d.book_id)? {
                        return Err(member_err("counterparty_required", "借贷账单缺少对方成员"));
                    }
                    cp.map(|c| c.member_id)
                } else {
                    None
                };
                let mut copy = d.clone();
                copy.id = 0;
                copy.time_ms = if now_ms > 0 { now_ms } else { d.time_ms };
                copy.last_update_ms = if now_ms > 0 { now_ms } else { d.last_update_ms };
                copy.combo_group_id = None;
                copy.combo_name = None;
                copy.split_parent_id = None;
                copy.merged_into_id = None;
                copy.import_batch_id = None;
                copy.import_row_key = None;
                copy.link_id = None;
                copy.checked = false;
                copy.refund_account_id = None;
                copy.refund_amount_cents = None;
                copy.cycle_id = None;
                copy.refund_parent_id = None;
                for acc in [d.account_id, d.target_account_id].into_iter().flatten() {
                    if !accounts.contains(&acc) {
                        accounts.push(acc);
                    }
                }
                out.push((copy, snapshot, source_cp));
            }
            Ok((out, accounts))
        },
        |(prepared, accounts), tx| {
            let mut out = Vec::with_capacity(prepared.len());
            for (copy, snapshot, source_cp) in prepared {
                let new_id = DetailRepo::new(tx).insert(&copy)?;
                DetailRepo::new(tx).set_currency_snapshot(
                    new_id,
                    snapshot.0,
                    &snapshot.1,
                    &snapshot.2,
                    snapshot.3,
                )?;
                if let Some(member_id) = source_cp {
                    MemberRepo::new(tx).set_detail_counterparty(new_id, Some(member_id))?;
                }
                out.push(new_id);
            }
            recalc_accounts_checked(tx, &accounts)?;
            Ok(out)
        },
    )
}

/// 构造带稳定 `TRANSFER_ERR:<code>:` 前缀的存储层错误。
pub(crate) fn transfer_err(code: &str, detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!("{TRANSFER_ERR_PREFIX}{code}: {}", detail.into()))
}

/// 保证公开转移接口返回的 `BridgeError.message` 以 `TRANSFER_ERR:` 开头。
///
/// `StorageError::Invalid` 的 Display 会带「非法数据: 」前缀；这里截取到机器前缀处，
/// 非转移来源的错误统一归为 `internal`，Dart 侧回退通用本地化文案、不直接展示原文。
pub(crate) fn ensure_transfer_error_prefix(mut e: BridgeError) -> BridgeError {
    match e.message.find(TRANSFER_ERR_PREFIX) {
        Some(0) => e,
        Some(idx) => {
            e.message = e.message[idx..].to_string();
            e
        }
        None => BridgeError {
            message: format!("{TRANSFER_ERR_PREFIX}internal: {}", e.message),
        },
    }
}

/// 把输入 id 去重后按组合组展开：有效组合（≥2 条有效成员）整组加入，组根优先；
/// 悬空/单成员组按普通行处理。成员跨账本/已删会被拒绝。
pub(crate) fn expand_transfer_rows(
    conn: &Connection,
    ids: &[i64],
) -> Result<ExpandedTransfer, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    let mut unique_ids: Vec<i64> = Vec::with_capacity(ids.len());
    let mut seen_input = HashSet::new();
    for id in ids {
        if seen_input.insert(*id) {
            unique_ids.push(*id);
        }
    }
    let repo = DetailRepo::new(conn);
    let mut source_rows: Vec<Detail> = Vec::with_capacity(unique_ids.len());
    for id in &unique_ids {
        let d = repo
            .get(*id)
            .map_err(|_| transfer_err("source_missing", format!("明细不存在: {id}")))?;
        if d.deleted {
            return Err(transfer_err("deleted", format!("明细已删除: {id}")));
        }
        source_rows.push(d);
    }
    if source_rows.is_empty() {
        return Ok(ExpandedTransfer {
            rows: Vec::new(),
            groups: Vec::new(),
        });
    }
    let source_book = source_rows[0].book_id;
    if let Some(other) = source_rows.iter().find(|d| d.book_id != source_book) {
        return Err(transfer_err(
            "mixed_books",
            format!("请只选择同一账本的明细（混合账本: {}）", other.id),
        ));
    }
    let mut rows: Vec<ExpandedTransferRow> = Vec::new();
    let mut groups: Vec<ExpandedTransferGroup> = Vec::new();
    let mut group_index_by_source: HashMap<i64, usize> = HashMap::new();
    let mut seen_row_ids: HashSet<i64> = HashSet::new();
    for d in source_rows {
        if let Some(gid) = d.combo_group_id {
            let raw_members = repo.list_combo_group(gid)?;
            // 组根（id == combo_group_id）优先；组根缺失时其余成员按 id 升序。
            let mut ordered: Vec<Detail> = Vec::with_capacity(raw_members.len());
            if let Some(root) = raw_members.iter().find(|m| m.id == gid) {
                ordered.push(root.clone());
            }
            for m in &raw_members {
                if m.id != gid {
                    ordered.push(m.clone());
                }
            }
            if ordered.len() >= 2 && ordered.iter().any(|m| m.id == d.id) {
                for m in &ordered {
                    if m.deleted {
                        return Err(transfer_err("deleted", format!("明细已删除: {}", m.id)));
                    }
                    if m.book_id != source_book {
                        return Err(transfer_err(
                            "mixed_books",
                            format!("组合成员不属于同一账本: {}", m.id),
                        ));
                    }
                }
                let group_index = match group_index_by_source.get(&gid).copied() {
                    Some(idx) => idx,
                    None => {
                        let idx = groups.len();
                        let combo_name = ordered
                            .iter()
                            .find_map(|m| m.combo_name.clone())
                            .unwrap_or_default();
                        groups.push(ExpandedTransferGroup {
                            group_id: gid,
                            combo_name,
                            row_indexes: Vec::new(),
                        });
                        group_index_by_source.insert(gid, idx);
                        idx
                    }
                };
                for (ordinal, m) in ordered.into_iter().enumerate() {
                    if !seen_row_ids.insert(m.id) {
                        continue;
                    }
                    let row_idx = rows.len();
                    rows.push(ExpandedTransferRow {
                        detail: m,
                        combo_group_id: Some(gid),
                        combo_ordinal: ordinal,
                        combo_group_index: Some(group_index),
                    });
                    groups[group_index].row_indexes.push(row_idx);
                }
                continue;
            }
        }
        if seen_row_ids.insert(d.id) {
            rows.push(ExpandedTransferRow {
                detail: d,
                combo_group_id: None,
                combo_ordinal: 0,
                combo_group_index: None,
            });
        }
    }
    Ok(ExpandedTransfer { rows, groups })
}

/// 只读预览：把选中的明细 id 按组合组展开为完整成员列表。
///
/// 与 [`copy_details_to_book`] / [`move_details_to_book`] 使用同一展开规则：
/// 有效组合（≥2 条有效成员）整组展开且组根在前；悬空/单成员组合按普通行处理。
/// 只读、不改任何数据；组合组名与成员 id 供 Dart 在确认前展示整组范围。
pub(crate) fn expand_transfer_combos(
    ids: Vec<i64>,
) -> Result<TransferComboExpansionDto, BridgeError> {
    let result = with_conn(|conn| {
        if ids.is_empty() {
            return Ok(TransferComboExpansionDto {
                detail_ids: Vec::new(),
                total_count: 0,
                groups: Vec::new(),
            });
        }
        let expanded = expand_transfer_rows(conn, &ids)?;
        let detail_ids: Vec<i64> = expanded.rows.iter().map(|r| r.detail.id).collect();
        let groups = expanded
            .groups
            .iter()
            .map(|g| {
                let member_ids: Vec<i64> = g
                    .row_indexes
                    .iter()
                    .map(|i| expanded.rows[*i].detail.id)
                    .collect();
                TransferComboGroupDto {
                    group_id: g.group_id,
                    combo_name: g.combo_name.clone(),
                    member_count: i64::try_from(member_ids.len()).unwrap_or(i64::MAX),
                    member_ids,
                }
            })
            .collect();
        Ok(TransferComboExpansionDto {
            total_count: i64::try_from(detail_ids.len()).unwrap_or(i64::MAX),
            detail_ids,
            groups,
        })
    });
    result.map_err(ensure_transfer_error_prefix)
}

pub(crate) fn unique_target_name_map(
    rows: Vec<(String, i64)>,
    code: &str,
    label: &str,
) -> Result<HashMap<String, i64>, StorageError> {
    let mut map = HashMap::new();
    for (name, id) in rows {
        if map.insert(name.clone(), id).is_some() {
            return Err(transfer_err(
                code,
                format!("目标账本存在重名{label}：{name}"),
            ));
        }
    }
    Ok(map)
}

/// 存储层照片复制错误 → 带稳定 `photo_*` 码的存储层错误。
pub(crate) fn map_photo_copy_error(e: rstar_storage::photo_sync::PhotoCopyError) -> StorageError {
    use rstar_storage::photo_sync::PhotoCopyError;
    match e {
        PhotoCopyError::NoCurrentGeneration => transfer_err(
            "photo_generation_missing",
            "当前照片代不存在或非法，无法复制图片",
        ),
        PhotoCopyError::InvalidPath(path) => {
            transfer_err("photo_invalid_path", format!("图片路径非法: {path}"))
        }
        PhotoCopyError::Io(msg) => transfer_err("photo_io", msg),
    }
}

/// 复制明细到其他账本（同币种/RMB；自动创建缺失字典、组合整组随迁、复制照片）。
///
/// 源明细保持不动；返回新插入的明细 id（按展开后的成员顺序）。失败整体回滚并清理
/// 本次新建的照片文件。错误消息以 `TRANSFER_ERR:<code>:` 开头。
pub(crate) fn copy_details_to_book(input: BookTransferInput) -> Result<Vec<i64>, BridgeError> {
    let result = (|| {
        let photo_root = rstar_paths()?.2;
        with_conn(|conn| transfer_details_to_book_on(conn, &input, false, &photo_root))
    })();
    result.map_err(ensure_transfer_error_prefix)
}

/// 迁移明细到其他账本（复制成功后软删展开后的全部源成员，单事务）。
///
/// 语义同 [`copy_details_to_book`]；组合只选部分成员时仍整组迁移。
pub(crate) fn move_details_to_book(input: BookTransferInput) -> Result<Vec<i64>, BridgeError> {
    let result = (|| {
        let photo_root = rstar_paths()?.2;
        with_conn(|conn| transfer_details_to_book_on(conn, &input, true, &photo_root))
    })();
    result.map_err(ensure_transfer_error_prefix)
}

/// 连接级复制/迁移实现（`photo_root` 为 `<db parent>/rstar-photos`）。
pub(crate) fn transfer_details_to_book_on(
    conn: &Connection,
    input: &BookTransferInput,
    move_source: bool,
    photo_root: &std::path::Path,
) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.is_empty() {
        return Err(transfer_err("no_selection", "未选择明细"));
    }
    if input.target_book_id <= 0 {
        return Err(transfer_err("target_required", "请选择目标账本"));
    }
    let mut copier = rstar_storage::photo_sync::PhotoCopier::new(photo_root, input.target_book_id)
        .map_err(map_photo_copy_error)?;
    let result = with_checked_tx_value_on(
        conn,
        |conn| -> Result<ExpandedTransfer, StorageError> {
            let expanded = expand_transfer_rows(conn, &input.ids)?;
            let source_book_id = expanded
                .rows
                .first()
                .map(|r| r.detail.book_id)
                .ok_or_else(|| transfer_err("no_selection", "未选择明细"))?;
            if source_book_id == input.target_book_id {
                return Err(transfer_err("same_book", "目标账本不能是当前账本"));
            }
            let target_book = fx::ensure_book_writable(conn, input.target_book_id)
                .map_err(|e| transfer_err("target_read_only", e.to_string()))?;
            let target_currency = target_book.currency_id;
            let source_currency: i64 = if move_source {
                fx::ensure_book_writable(conn, source_book_id)
                    .map_err(|e| transfer_err("source_read_only", e.to_string()))?
                    .currency_id
            } else {
                conn.query_row(
                    "SELECT currency_id FROM books WHERE id = ?1 AND deleted = 0",
                    [source_book_id],
                    |row| row.get(0),
                )
                .map_err(|_| transfer_err("source_missing", "源账本不存在"))?
            };
            if source_currency != target_currency {
                return Err(transfer_err(
                    "currency_mismatch",
                    format!("两个账本位币不同: source={source_currency} target={target_currency}"),
                ));
            }
            if source_currency != RMB_ID || target_currency != RMB_ID {
                return Err(transfer_err("non_rmb", "仅支持人民币账本之间复制/迁移"));
            }
            Ok(expanded)
        },
        |expanded, tx| -> Result<Vec<i64>, StorageError> {
            let d_repo = DetailRepo::new(tx);
            // 结构校验：任一成员命中即整单拒绝（写入前全部完成）。
            for row in &expanded.rows {
                let d = &row.detail;
                let in_combo = row.combo_group_id.is_some();
                if d.from_src == source::REFUND {
                    return Err(transfer_err(
                        "unsupported_refund",
                        format!("退款记录不能跨账本搬移: {}", d.id),
                    ));
                }
                if d.detail_type == detail_type::SYSTEM {
                    return Err(transfer_err(
                        "unsupported_system",
                        format!("系统记录不能跨账本搬移: {}", d.id),
                    ));
                }
                if d.is_pre {
                    return Err(transfer_err(
                        "unsupported_pre",
                        format!("预记记录不能跨账本搬移: {}", d.id),
                    ));
                }
                if d.refund_amount_cents.unwrap_or(0) > 0 || !d_repo.list_refunds(d.id)?.is_empty()
                {
                    let code = if in_combo {
                        "unsupported_combo_refund"
                    } else {
                        "unsupported_refund"
                    };
                    return Err(transfer_err(
                        code,
                        format!("含退款记录不能跨账本搬移: {}", d.id),
                    ));
                }
                if d.detail_type == detail_type::BORROW {
                    let mrepo = MemberRepo::new(tx);
                    let cp = mrepo.get_detail_counterparty(d.id)?;
                    match cp {
                        // 跨账本转移拒绝含对方成员借贷（含 live 与已删），防止丢失成员绑定。
                        Some(_) => {
                            return Err(transfer_err(
                                "unsupported_member",
                                format!("带对方成员的借贷记录不能跨账本搬移: {}", d.id),
                            ));
                        }
                        None if mrepo.live_members_exist(input.target_book_id)? => {
                            return Err(transfer_err(
                                "counterparty_required",
                                format!("借贷账单缺少对方成员: {}", d.id),
                            ));
                        }
                        None => {}
                    }
                }
                if d.split_parent_id.is_some()
                    || d.merged_into_id.is_some()
                    || !d_repo.list_merge_sources(d.id)?.is_empty()
                {
                    return Err(transfer_err(
                        "unsupported_split_merge",
                        format!("拆分/合并记录不能跨账本搬移: {}", d.id),
                    ));
                }
            }

            let mut maps = TransferTargetMaps::new(tx, input.target_book_id)?;
            let d_repo = DetailRepo::new(tx);
            let mut out: Vec<i64> = Vec::with_capacity(expanded.rows.len());
            let mut target_accounts: Vec<i64> = Vec::new();
            let mut source_accounts: Vec<i64> = Vec::new();
            let mut new_combo_ids: Vec<Vec<i64>> = vec![Vec::new(); expanded.groups.len()];
            for row in &expanded.rows {
                let d = &row.detail;
                let is_combo = row.combo_group_id.is_some();
                let is_combo_first = is_combo && row.combo_ordinal == 0;
                let account_id = match d.account_id {
                    Some(id) => Some(maps.ensure_account(id)?),
                    None => None,
                };
                let target_account_id = match d.target_account_id {
                    Some(id) => Some(maps.ensure_account(id)?),
                    None => None,
                };
                let (group_id, category_id) = maps.ensure_category(d.group_id, d.category_id)?;
                let link_id = maps.ensure_link(d.link_id)?;
                let mapped_counterparty = if d.detail_type == detail_type::BORROW {
                    match MemberRepo::new(tx).get_detail_counterparty(d.id)? {
                        Some(cp) => {
                            let target_member = maps
                                .member_map
                                .get(&cp.member_name)
                                .copied()
                                .and_then(|(id, deleted)| (!deleted).then_some(id));
                            Some(target_member.ok_or_else(|| {
                                transfer_err(
                                    "unsupported_member",
                                    format!("目标账本缺少同名成员: {}", cp.member_name),
                                )
                            })?)
                        }
                        None => None,
                    }
                } else {
                    None
                };

                let mut copy = d.clone();
                copy.id = 0;
                copy.book_id = input.target_book_id;
                copy.time_ms = if input.now_ms > 0 {
                    input.now_ms
                } else {
                    d.time_ms
                };
                copy.last_update_ms = if input.now_ms > 0 {
                    input.now_ms
                } else {
                    d.last_update_ms
                };
                copy.account_id = account_id;
                copy.target_account_id = target_account_id;
                copy.group_id = group_id;
                copy.category_id = category_id;
                copy.link_id = link_id;
                copy.split_parent_id = None;
                copy.merged_into_id = None;
                copy.import_batch_id = None;
                copy.import_row_key = None;
                copy.checked = false;
                copy.refund_account_id = None;
                copy.refund_amount_cents = None;
                copy.cycle_id = None;
                copy.refund_parent_id = None;
                if is_combo {
                    // combo_group_id 在整组插入后统一回填为新组首行 id。
                    copy.combo_group_id = None;
                    if !is_combo_first {
                        copy.address = None;
                        copy.img_json = None;
                        copy.preferential_cents = 0;
                        copy.fee_cents = 0;
                        copy.fee_included = false;
                    }
                } else {
                    copy.combo_group_id = None;
                    copy.combo_name = None;
                }
                if !is_combo || is_combo_first {
                    let rewritten = copier
                        .rewrite_img_json(copy.img_json.as_deref())
                        .map_err(map_photo_copy_error)?;
                    copy.img_json = rewritten;
                }
                // 两个账本主币一致（上方已校验同币种）；外币明细的原币→主币快照随行保留。
                let snapshot = d_repo.currency_snapshot(d.id)?;
                let new_id = d_repo.insert(&copy)?;
                d_repo.set_currency_snapshot(
                    new_id,
                    snapshot.0,
                    &snapshot.1,
                    &snapshot.2,
                    snapshot.3,
                )?;
                if let Some(member_id) = mapped_counterparty {
                    MemberRepo::new(tx).set_detail_counterparty(new_id, Some(member_id))?;
                }
                if let Some(gi) = row.combo_group_index {
                    new_combo_ids[gi].push(new_id);
                }
                target_accounts.push(account_id.unwrap_or(0));
                target_accounts.push(target_account_id.unwrap_or(0));
                if move_source {
                    d_repo.soft_delete(d.id)?;
                    source_accounts.push(d.account_id.unwrap_or(0));
                    source_accounts.push(d.target_account_id.unwrap_or(0));
                }
                out.push(new_id);
            }
            for group_new_ids in &new_combo_ids {
                if let Some(root_id) = group_new_ids.first().copied() {
                    for new_id in group_new_ids {
                        tx.execute(
                            "UPDATE details SET combo_group_id = ?1 WHERE id = ?2",
                            rusqlite::params![root_id, new_id],
                        )?;
                    }
                }
            }
            recalc_accounts_checked(tx, &target_accounts)?;
            if move_source {
                recalc_accounts_checked(tx, &source_accounts)?;
            }
            Ok(out)
        },
    );
    if result.is_err() {
        copier.cleanup_created();
    }
    result
}

/// 批量改分类/账户/日期（单事务，余额冒泡）。
pub(crate) fn update_details_batch(input: BatchUpdateInput) -> Result<(), BridgeError> {
    with_conn(|conn| update_details_batch_on(conn, &input))
}

/// 连接级 [`update_details_batch`]。
pub(crate) fn update_details_batch_on(
    conn: &Connection,
    input: &BatchUpdateInput,
) -> Result<(), StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    if let Some(ref times) = input.times_ms {
        if times.len() != input.ids.len() {
            return Err(StorageError::Invalid(
                "批量日期数组长度与选中明细数量不一致".into(),
            ));
        }
        if times.iter().any(|&t| t <= 0) {
            return Err(StorageError::Invalid("批量日期数组含非法时间值".into()));
        }
    }
    with_checked_tx_value_on(
        conn,
        |conn| -> Result<(Vec<Detail>, Vec<i64>), StorageError> {
            let d_repo = DetailRepo::new(conn);
            // 目标分类/组只取一次；类型必须与每条明细一致，否则会静默把支出记到收入分类。
            let target_category = if input.category_id > 0 {
                let c = CategoryRepo::new(conn).get_category(input.category_id)?;
                Some((c.group_id, c.detail_type))
            } else {
                None
            };
            let target_group = if input.category_id == 0 && input.group_id > 0 {
                Some(
                    CategoryRepo::new(conn)
                        .get_group(input.group_id)?
                        .detail_type,
                )
            } else {
                None
            };
            let mut accounts = Vec::<i64>::new();
            let mut updates: Vec<Detail> = Vec::with_capacity(input.ids.len());
            for (idx, id) in input.ids.iter().enumerate() {
                let mut d = d_repo.get(*id)?;
                if d.deleted {
                    return Err(StorageError::Invalid("不能修改已删除账单".into()));
                }
                fx::ensure_book_writable(conn, d.book_id)?;
                ensure_detail_refs_in_book(
                    conn,
                    d.book_id,
                    input.account_id,
                    0,
                    input.group_id,
                    input.category_id,
                )?;
                if input.account_id > 0 {
                    if matches!(d.detail_type, detail_type::TRANSFER | detail_type::BORROW) {
                        return Err(StorageError::Invalid("转账/借贷请逐笔修改账户".into()));
                    }
                    if let Some(old) = d.account_id {
                        if !accounts.contains(&old) {
                            accounts.push(old);
                        }
                    }
                    if !accounts.contains(&input.account_id) {
                        accounts.push(input.account_id);
                    }
                    d.account_id = Some(input.account_id);
                }
                if (input.category_id > 0 || input.group_id > 0)
                    && !matches!(d.detail_type, detail_type::EXPENSE | detail_type::INCOME)
                {
                    return Err(StorageError::Invalid("转账/借贷请逐笔修改分类".into()));
                }
                if let Some((group_id, kind)) = target_category {
                    if kind != d.detail_type {
                        return Err(StorageError::Invalid(
                            "分类类型与选中明细不一致，请分开批量修改".into(),
                        ));
                    }
                    d.group_id = Some(group_id);
                    d.category_id = Some(input.category_id);
                } else if let Some(kind) = target_group {
                    if kind != d.detail_type {
                        return Err(StorageError::Invalid(
                            "分类组类型与选中明细不一致，请分开批量修改".into(),
                        ));
                    }
                    d.group_id = Some(input.group_id);
                    d.category_id = None;
                }
                if let Some(ref times) = input.times_ms {
                    let t = times[idx];
                    d.time_ms = t;
                    d.last_update_ms = d.last_update_ms.max(t);
                } else if input.time_ms > 0 {
                    d.time_ms = input.time_ms;
                    d.last_update_ms = d.last_update_ms.max(input.time_ms);
                }
                updates.push(d);
            }
            Ok((updates, accounts))
        },
        |(updates, accounts), tx| {
            let d_repo = DetailRepo::new(tx);
            for d in &updates {
                d_repo.update(d)?;
            }
            recalc_accounts_checked(tx, &accounts)?;
            Ok(())
        },
    )
}

// ---------- F2-02：应收应付（预记） ----------

/// 待确认的应收/应付列表（`is_pre=1 AND paid=0`；ADR-0039 D3）。
///
/// `detail_type` 0 = 应付（支出）、1 = 应收（收入）；按发生时间倒序。
pub(crate) fn list_pre_details(
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_pre_details_on(conn, book_id, detail_type))
}

/// 连接级 [`list_pre_details`]。
pub(crate) fn list_pre_details_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    let kind = u8::try_from(detail_type)
        .ok()
        .map(i32::from)
        .filter(|k| matches!(*k, detail_type::EXPENSE | detail_type::INCOME))
        .ok_or_else(|| StorageError::Invalid(format!("非法应收应付类型: {detail_type}")))?;
    let rows = DetailRepo::new(conn).list_pending_pre(book_id, kind)?;
    detail_dtos(conn, &rows)
}

/// 确认一笔应收/应付（F2-02）：全额或部分确认，返回实际入账明细 id。
///
/// - 全额：原行 `is_pre=0, paid=1`，开始进入余额与收支；
/// - 部分：原行金额减去确认额继续待确认，另插一条已确认明细（同字段、同时间）；
/// - 已确认、超原额、带退款子单的行拒绝。
pub(crate) fn confirm_pre_detail(
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| confirm_pre_detail_on(conn, id, amount_cents, now_ms))
}

/// 连接级 [`confirm_pre_detail`]。
pub(crate) fn confirm_pre_detail_on(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    confirm_pre_detail_inner(conn, id, amount_cents, now_ms)
}

/// 批量确认多笔应收/应付（每笔全额），单事务；任一笔失败全部回滚。
///
/// 只允许同一账本、同一方向（应收或应付）的待确认行；跨账本/混合方向拒绝。
pub(crate) fn confirm_pre_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| confirm_pre_details_on(conn, ids, now_ms))
}

/// 连接级 [`confirm_pre_details`]。
pub(crate) fn confirm_pre_details_on(
    conn: &Connection,
    ids: Vec<i64>,
    now_ms: i64,
) -> Result<Vec<i64>, StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("请选择要确认的应收应付".into()));
    }
    let mut unique = Vec::with_capacity(ids.len());
    for id in ids {
        if !unique.contains(&id) {
            unique.push(id);
        }
    }
    let repo = DetailRepo::new(conn);
    let mut book_id = None;
    let mut kind = None;
    for id in &unique {
        let d = repo.get(*id)?;
        if !d.is_pre || d.paid != Some(false) {
            return Err(StorageError::Invalid("存在非待确认的应收应付".into()));
        }
        if let Some(b) = book_id {
            if b != d.book_id {
                return Err(StorageError::Invalid("不能跨账本合并确认".into()));
            }
        } else {
            book_id = Some(d.book_id);
        }
        if let Some(k) = kind {
            if k != d.detail_type {
                return Err(StorageError::Invalid("应收与应付不能混合确认".into()));
            }
        } else {
            kind = Some(d.detail_type);
        }
    }
    let Some(book_id) = book_id else {
        return Ok(Vec::new());
    };
    with_writable_book_on(conn, book_id, |tx| {
        let mut confirmed = Vec::with_capacity(unique.len());
        for id in unique {
            let amount = DetailRepo::new(tx).get(id)?.amount_cents;
            confirmed.push(confirm_pre_detail_inner(tx, id, amount, now_ms)?);
        }
        Ok(confirmed)
    })
}

/// 确认实现：写门与单事务由统一中间件负责；在调用方事务内时复用外层事务。
pub(crate) fn confirm_pre_detail_inner(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("确认金额必须大于 0".into()));
    }
    let repo = DetailRepo::new(conn);
    let d = repo.get(id)?;
    if d.deleted {
        return Err(StorageError::Invalid("不能确认已删除的账单".into()));
    }
    if !d.is_pre || d.paid != Some(false) {
        return Err(StorageError::Invalid("该账单不是待确认的应收应付".into()));
    }
    if d.refund_amount_cents.unwrap_or(0) > 0 || !repo.list_refunds(id)?.is_empty() {
        return Err(StorageError::Invalid("该应收应付已有退款，不能确认".into()));
    }
    if amount_cents > d.amount_cents {
        return Err(StorageError::Invalid("确认金额不能大于待确认金额".into()));
    }
    with_writable_book_on(conn, d.book_id, |tx| {
        let repo = DetailRepo::new(tx);
        let snapshot = repo.currency_snapshot(id)?;
        let affected = [d.account_id.unwrap_or(0), d.target_account_id.unwrap_or(0)];
        let confirmed_id = if amount_cents == d.amount_cents {
            let mut full = d.clone();
            full.is_pre = false;
            full.paid = Some(true);
            full.last_update_ms = now_ms;
            repo.update(&full)?;
            id
        } else {
            // 原行保留剩余待确认金额；确认部分另插入一条普通明细。
            let mut rest = d.clone();
            rest.amount_cents = d.amount_cents - amount_cents;
            if let Some(orig) = d.currency_amount_cents {
                let part = (i128::from(orig) * i128::from(amount_cents)
                    / i128::from(d.amount_cents)) as i64;
                rest.currency_amount_cents = Some(orig - part);
            }
            rest.is_pre = true;
            rest.paid = Some(false);
            rest.last_update_ms = now_ms;
            repo.update(&rest)?;
            let mut confirmed = d.clone();
            confirmed.amount_cents = amount_cents;
            if let Some(orig) = d.currency_amount_cents {
                let part = (i128::from(orig) * i128::from(amount_cents)
                    / i128::from(d.amount_cents)) as i64;
                confirmed.currency_amount_cents = Some(part);
            }
            confirmed.is_pre = false;
            confirmed.paid = Some(true);
            confirmed.import_row_key = None;
            confirmed.refund_amount_cents = None;
            confirmed.refund_account_id = None;
            confirmed.last_update_ms = now_ms;
            let new_id = repo.insert(&confirmed)?;
            repo.set_currency_snapshot(new_id, snapshot.0, &snapshot.1, &snapshot.2, snapshot.3)?;
            new_id
        };
        recalc_accounts_checked(tx, &affected)?;
        Ok(confirmed_id)
    })
}

/// 记一笔收入（WP-12）：语义同 [`create_expense`]，`detail_type=INCOME`。
/// 连接级 `create_income`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn create_income_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::INCOME,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 记一笔转账（WP-12）：转出 `account_id` → 转入 `target_account_id`（两者必须不同），
/// 不挂分类（口径同旧 UI `build_draft`：转账 group/category 置空）。
/// 连接级 `create_transfer`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn create_transfer_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::TRANSFER,
        book_id,
        amount_cents,
        0,
        0,
        account_id,
        target_account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 记一笔借贷（WP-12）：`detail_type=BORROW`，金额恒正、方向由二级分类名映射
/// （借入/收款 +、借出/还款 −），必须携带二级分类。
/// 连接级 `create_loan`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn create_loan_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::BORROW,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 待报销列表（仅支出 + `bx_state=1` + 未删；合计在 Rust 侧对全量求和）。
/// 连接级 `list_wait_reimburse`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn list_wait_reimburse_on(
    conn: &Connection,
    book_id: i64,
) -> Result<ReimbursePageDto, StorageError> {
    let details = DetailRepo::new(conn).list_wait_reimburse(book_id)?;
    let total_count = details.len() as i64;
    let total_cents = details.iter().map(|d| d.amount_cents).sum();
    Ok(ReimbursePageDto {
        rows: detail_dtos(conn, &details)?,
        total_cents,
        has_more: false,
        total_count,
    })
}

/// 待报销分页（RP-33）：全量合计 + 稳定排序 + offset 翻页。
pub(crate) fn list_wait_reimburse_page(
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, BridgeError> {
    with_conn(|conn| list_wait_reimburse_page_on(conn, book_id, limit, offset))
}

/// 连接级 [`list_wait_reimburse_page`]。
pub(crate) fn list_wait_reimburse_page_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, StorageError> {
    let (details, total_count, total_cents) =
        DetailRepo::new(conn).list_wait_reimburse_page(book_id, limit, offset)?;
    let has_more = offset.max(0) + (details.len() as i64) < total_count;
    Ok(ReimbursePageDto {
        rows: detail_dtos(conn, &details)?,
        total_cents,
        has_more,
        total_count,
    })
}

/// 批量把明细行转 DTO（分类/账户/币种名称缓存一次）。
pub(crate) fn detail_dtos(
    conn: &Connection,
    details: &[Detail],
) -> Result<Vec<DetailDto>, StorageError> {
    let lookup = DetailLookup::preload(conn, details);
    let codes = currency_codes(conn);
    Ok(details
        .iter()
        .map(|d| detail_dto_of_with_lookup(d, &lookup, &codes))
        .collect())
}

/// 设置报销状态（0无/1待报销/2已报销）。`state` 越界夹到 0..=2。
///
/// 状态决定付款账户是否扣款：待报销（1）挂账不扣、确认报销（2）或改回普通（0）
/// 时扣减，因此更新状态后同事务按统一公式重算涉及账户余额（ADR-0109）。
pub(crate) fn set_bx_state(id: i64, state: i64) -> Result<(), BridgeError> {
    with_conn(|conn| set_bx_state_on(conn, id, state))
}

/// 连接级 [`set_bx_state`]。
pub(crate) fn set_bx_state_on(conn: &Connection, id: i64, state: i64) -> Result<(), StorageError> {
    let book_id = DetailRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |tx| {
        let mut d = DetailRepo::new(tx).get(id)?;
        if d.deleted {
            return Err(StorageError::Invalid("已删除账单不能修改报销状态".into()));
        }
        let clamped = state.clamp(0, 2) as i32;
        // 仅支出允许置非 0 报销状态；0 放行以便清空历史收入行的遗留标记。
        if clamped != 0 && d.detail_type != detail_type::EXPENSE {
            return Err(StorageError::Invalid("仅支出账单支持设置报销状态".into()));
        }
        // 退款子单独立入账（+退款额）而待报销父单不扣款；两者并存余额会凭空多钱，
        // 故已有退款的支出禁止设为待报销（与退款入口的拦截双向互斥）。
        if clamped == 1
            && (d.refund_amount_cents.unwrap_or(0) > 0
                || !DetailRepo::new(tx).list_refunds(id)?.is_empty())
        {
            return Err(StorageError::Invalid("已有退款的账单不能设为待报销".into()));
        }
        d.bx_state = clamped;
        DetailRepo::new(tx).update(&d)?;
        recalc_accounts_checked(
            tx,
            &[d.account_id.unwrap_or(0), d.target_account_id.unwrap_or(0)],
        )
    })
}

/// 报销状态循环切换：无(0) → 待报销(1) → 已报销(2) → 无(0)。
///
/// 纯函数，逐字对齐旧 `reimburse::next_bx_state`（含异常值 `rem_euclid` 防御）。
pub(crate) fn next_bx_state(state: i64) -> i64 {
    (state + 1).rem_euclid(3)
}
