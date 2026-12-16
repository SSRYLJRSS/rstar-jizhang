//! 中间解码 → WP-01 SQLite schema 迁移层。
//!
//! 每个实体的 FlatBuffers 值按 property id（槽 = pid−1）解码为中间结构，
//! 再以**保留原 id** 的显式主键写入 WP-01 schema（导入是一次性 ETL，直接
//! SQL 而不走 repo 运行时接口；repo 的不变量校验不适用于外部数据）。
//!
//! 映射规则（docs/research/app-data-model.md §7 + WP-02）：
//! - double → i64 分（round）；Date → i64 毫秒；float 汇率 → ×1000；
//! - ToOne 外键列（accountId/typeId/itemTypeId/…）直取；
//! - ToMany 关系从关系 key 重建（rel 1 = 明细成员、rel 5 = 明细标签）；
//! - 软删标记保留；冗余显示字段（amountDisplay 等）不导入。

use std::collections::HashMap;

use rusqlite::Connection;

use super::flatbuf_decode::{
    double_to_cents, float_rate_to_x1000, id_list_to_json, parse_id_list, tint_to_color_text,
    FbTable,
};
use super::lmdb_reader::{RawDump, RawRecord};
use crate::seed;
use crate::StorageError;

/// 实体 id 常量（objectbox-schema.json；注意 pid 3/5/26 的 `type` 属性在
/// 该 JSON 中缺失——名字是常量引用，本模块的槽位表已修正，见 ADR-0011）。
pub(crate) mod ent {
    pub const ACCOUNT_BOOK: u16 = 2;
    pub const ACCOUNT: u16 = 3;
    pub const BUDGET: u16 = 4;
    pub const MEMBER: u16 = 7;
    pub const ITEM_TYPE: u16 = 13;
    pub const TYPE: u16 = 14;
    pub const CONFIG: u16 = 17;
    pub const AUTO_ACCOUNT_MAP: u16 = 18;
    pub const AUTO_TYPE_MAP: u16 = 19;
    pub const ACCOUNT_GROUP: u16 = 20;
    pub const CYCLE: u16 = 21;
    pub const ITEM_TYPE_ACCOUNT_MAP: u16 = 22;
    pub const IMPORT_BILL: u16 = 23;
    pub const IMPORT_TYPE_MAP: u16 = 24;
    pub const ITEM_TYPE_MEMBER_MAP: u16 = 25;
    pub const TAG: u16 = 26;
    pub const SEARCH_HISTORY: u16 = 27;
    pub const BUDGET_ITEM: u16 = 28;
    pub const SMS: u16 = 30;
    pub const CURRENCY: u16 = 31;
    pub const TEMPLATE: u16 = 32;
    pub const AUTO_REMARK_MAP: u16 = 33;
    pub const AUTO_TAG_MAP: u16 = 34;
    pub const AUTO_BOOK_MAP: u16 = 35;
    pub const SHOP: u16 = 36;
    pub const AUTO_SHOP_MAP: u16 = 37;
    pub const AUTO_MEMBER_MAP: u16 = 38;
    pub const CREDIT_MANAGE_FEE: u16 = 39;
    pub const AUTO_DRAFT: u16 = 40;
    pub const TAG_GROUP: u16 = 42;
    pub const ITEM_TYPE_SHOP_MAP: u16 = 43;
    pub const ACCOUNT_BALANCE_EDIT: u16 = 44;
    pub const SHOP_GROUP: u16 = 45;
    pub const DETAIL_RESTART_CONFIG: u16 = 47;
    pub const ACCOUNT_BALANCE_NOTIFY: u16 = 48;
    pub const PRAISE: u16 = 49;
    pub const DB_FIX: u16 = 50;
    pub const APP_CONFIG: u16 = 51;
    pub const HOOK: u16 = 52;
    pub const DETAIL_LINK: u16 = 53;
    pub const CHART_SUMMARY: u16 = 54;
    pub const LOCATION: u16 = 55;
    pub const BUDGET_GROUP: u16 = 56;
    pub const COMMON_REMARK: u16 = 57;
    pub const COMMON_FILTER: u16 = 58;
    /// DetailEntity
    pub const DETAIL: u16 = 6;
}

/// ToMany 关系 id（实体绑定类里写死的全局 id，见 ADR-0011）。
mod rel {
    /// DetailEntity.members
    pub const DETAIL_MEMBERS: u16 = 1;
    /// ItemTypeMemberMapEntity.members
    pub const ITEM_TYPE_MEMBER_MAP: u16 = 4;
    /// DetailEntity.tags
    pub const DETAIL_TAGS: u16 = 5;
}

/// DetailEntity 金额负数掩码（原 `DetailEntity.java` 常量；仅在
/// amount 为对应掩码值时按语义取替代金额字段）。
mod mask {
    pub const TRANSFER: i64 = -1;
    pub const BORROW: i64 = -2;
    pub const BX: i64 = -3;
    pub const REFUND: i64 = -4;
}

/// 单实体导入统计。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EntityStat {
    /// 实体 id
    pub entity_id: u16,
    /// 实体名
    pub name: &'static str,
    /// 源记录总数
    pub total: usize,
    /// 成功导入条数
    pub imported: usize,
    /// 未能导入的条数（原因见 [`ImportReport::notes`] 汇总）
    pub skipped: usize,
    /// 导入但做了外键/掩码修复的条数（是 `imported` 的子集，不再重复计入
    /// `skipped`；I2 的 `total = imported + skipped` 硬对账依赖此口径）
    pub repaired: usize,
}

/// 明细行未导入的分因计数（I2 硬对账要求财务行不得静默丢弃）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct DetailSkipAudit {
    /// FlatBuffers 无法解码
    pub decode: usize,
    /// 缺少账本 id 或账本不在已导入账本中
    pub no_book: usize,
    /// 缺少发生时间
    pub no_time: usize,
    /// detailType 不在 0..=4
    pub bad_type: usize,
    /// 金额缺失或掩码无有效候选
    pub no_amount: usize,
}

impl DetailSkipAudit {
    /// 合计。
    pub fn total(&self) -> usize {
        self.decode + self.no_book + self.no_time + self.bad_type + self.no_amount
    }
}

/// 全量导入汇总报告（脱敏：只含计数与合计，不含账单内容）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ImportReport {
    /// 按实体统计（按 entity_id 升序）
    pub entities: Vec<EntityStat>,
    /// 明细↔标签关系重建条数
    pub detail_tag_links: usize,
    /// 明细↔成员关系重建条数
    pub detail_member_links: usize,
    /// 因端点缺失被丢弃的关系条数
    pub dropped_links: usize,
    /// 辅助索引 key 条数（0x20，未解码）
    pub aux_index_keys: usize,
    /// 其他/内部 key 条数
    pub other_keys: usize,
    /// 源 FlatBuffers 侧明细金额合计（分）
    pub source_amount_sum_cents: i64,
    /// 导入后 SQLite 侧明细金额合计（分）
    pub db_amount_sum_cents: i64,
    /// 导入后 SQLite 明细条数（含软删）
    pub db_detail_count: i64,
    /// 重算余额的账户数
    pub balances_recalculated: usize,
    /// 明细未导入分因计数
    pub detail_skips: DetailSkipAudit,
    /// 说明性备注（脱敏）
    pub notes: Vec<String>,
}

/// 明细中间结构（已换算成 WP-01 单位：分/毫秒）。
struct IDetail {
    id: i64,
    book_id: i64,
    detail_type: i32,
    from_src: i32,
    time_ms: i64,
    amount_cents: i64,
    currency_id: i64,
    currency_amount_cents: Option<i64>,
    currency_rate_x1000: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
    account_id: Option<i64>,
    target_account_id: Option<i64>,
    /// 第二端账户币种金额（ADR-0039 D4；无第二端/源缺失 = None）
    target_amount_cents: Option<i64>,
    /// 借贷角色（ADR-0039 D1；仅 type=3 且分类名可识别时回填）
    loan_role: Option<String>,
    shop_id: Option<i64>,
    remark: Option<String>,
    img_json: Option<String>,
    member_amount_json: Option<String>,
    refund_account_id: Option<i64>,
    refund_amount_cents: Option<i64>,
    bx_state: i32,
    is_reimburse: bool,
    not_include: bool,
    is_pre: bool,
    installment: Option<i32>,
    cycle_id: Option<i64>,
    borrow_date: Option<i64>,
    last_update_ms: i64,
    deleted: bool,
    /// 解码期修复计数（外键缺失置 NULL 等）
    repaired: usize,
}

/// 金额合计（源侧，用于对账）。
#[derive(Default)]
struct AmountAudit {
    sum_cents: i64,
    count: usize,
}

/// 一步到位：新建（存在则先删除重建）输出 SQLite 库、迁移到当前 schema、
/// 执行全量导入。返回 (报告, 连接)——连接供调用方做只读抽检查询
/// （如 xtask 的脱敏金额抽检），不用于继续写库。
pub fn import_to_db(
    out_db: &std::path::Path,
    dump: &RawDump,
) -> Result<(ImportReport, Connection), StorageError> {
    if out_db.exists() {
        std::fs::remove_file(out_db)
            .map_err(|e| StorageError::Invalid(format!("无法删除旧输出库: {e}")))?;
    }
    let conn = Connection::open(out_db)?;
    crate::migrate::migrate(&conn)?;
    let report = run(&conn, dump)?;
    Ok((report, conn))
}

/// 全量导入：把 [`RawDump`] 写入已迁移到当前 schema 的空库（I2 候选流程使用）。
pub fn run(conn: &Connection, dump: &RawDump) -> Result<ImportReport, StorageError> {
    let mut stats: HashMap<u16, EntityStat> = HashMap::new();
    let mut notes: Vec<String> = Vec::new();

    let mut by_entity: HashMap<u16, Vec<&RawRecord>> = HashMap::new();
    for r in &dump.records {
        by_entity.entry(r.entity_id).or_default().push(r);
    }
    for v in by_entity.values_mut() {
        v.sort_by_key(|r| r.object_id);
    }

    let tx = conn.unchecked_transaction()?;

    // 1) 币种（ books 的外键前置）
    let currencies = import_currencies(&tx, remove(&mut by_entity, ent::CURRENCY))?;
    stat(
        &mut stats,
        ent::CURRENCY,
        "CurrencyEntity",
        currencies.clone(),
    );
    ensure_rmb(&tx)?;
    if currencies.imported > 0 && currencies.skipped == 0 {
        notes.push("币种汇率已按 ×1000 整数化（四舍五入）".into());
    }

    // 2) 账本；随后建立外键修复上下文（缺失账本引用回退到最小 id 账本）
    let books = import_books(&tx, remove(&mut by_entity, ent::ACCOUNT_BOOK))?;
    stat(&mut stats, ent::ACCOUNT_BOOK, "AccountBookEntity", books);
    let fk = FkCtx {
        books: load_ids(&tx, "books")?,
        default_book: {
            let mut stmt = tx.prepare("SELECT MIN(id) FROM books")?;
            stmt.query_row([], |r| r.get::<_, Option<i64>>(0))?
        },
    };

    // 3) 分类（一级 → 二级）
    let groups = import_type_groups(&tx, remove(&mut by_entity, ent::TYPE), &fk)?;
    stat(&mut stats, ent::TYPE, "TypeEntity", groups);
    let categories = import_item_types(&tx, remove(&mut by_entity, ent::ITEM_TYPE), &fk)?;
    stat(&mut stats, ent::ITEM_TYPE, "ItemTypeEntity", categories);

    // 4) 账户
    let accounts = import_accounts(&tx, remove(&mut by_entity, ent::ACCOUNT), &fk)?;
    stat(&mut stats, ent::ACCOUNT, "AccountEntity", accounts);

    // 5) 成员/标签/商家
    let members = import_members(&tx, remove(&mut by_entity, ent::MEMBER), &fk)?;
    stat(&mut stats, ent::MEMBER, "MemberEntity", members);
    let tag_groups = import_tag_groups(&tx, remove(&mut by_entity, ent::TAG_GROUP), &fk)?;
    stat(&mut stats, ent::TAG_GROUP, "TagGroupEntity", tag_groups);
    let tags = import_tags(&tx, remove(&mut by_entity, ent::TAG), &fk)?;
    stat(&mut stats, ent::TAG, "TagEntity", tags);
    let shop_groups = import_shop_groups(&tx, remove(&mut by_entity, ent::SHOP_GROUP), &fk)?;
    stat(&mut stats, ent::SHOP_GROUP, "ShopGroupEntity", shop_groups);
    let shops = import_shops(&tx, remove(&mut by_entity, ent::SHOP), &fk)?;
    stat(&mut stats, ent::SHOP, "ShopEntity", shops);

    // 6) 明细（核心）
    let details = import_details(&tx, remove(&mut by_entity, ent::DETAIL), &fk)?;
    stat(&mut stats, ent::DETAIL, "DetailEntity", details.0);
    let repaired_mask = details.1.iter().map(|d| d.repaired).sum::<usize>();
    if repaired_mask > 0 {
        notes.push(format!(
            "DetailEntity 有 {repaired_mask} 行金额为负掩码（-1/-2/-3/-4），\
             已按掩码语义取替代金额字段换算"
        ));
    }
    let role_unknown = details
        .1
        .iter()
        .filter(|d| d.detail_type == 3 && d.loan_role.is_none())
        .count();
    if role_unknown > 0 {
        notes.push(format!(
            "DetailEntity 有 {role_unknown} 行 type=3 但分类名不是借入/收款/借出/还款，\
             loan_role 留空，需预检确认；余额暂按旧分类名回退"
        ));
    }
    let target_zero = details
        .1
        .iter()
        .filter(|d| d.target_account_id.is_some() && d.target_amount_cents == Some(0))
        .count();
    if target_zero > 0 {
        notes.push(format!(
            "DetailEntity 有 {target_zero} 行有第二账户但源 accountAmount2=0，\
             已按显式 0 保留；跨币种请预检"
        ));
    }
    let skipped_detail_rows = details.3.total();
    if skipped_detail_rows > 0 {
        notes.push(format!(
            "DetailEntity 有 {skipped_detail_rows} 行未导入（解码 {} / 账本 {} / 时间 {} / \
             类型 {} / 金额 {}），I2 硬对账将拒绝提交",
            details.3.decode,
            details.3.no_book,
            details.3.no_time,
            details.3.bad_type,
            details.3.no_amount
        ));
    }

    // 7) ToMany 关系重建（条数进报告专用字段，不并入实体计数）
    let links = import_relations(&tx, dump, &details.1)?;

    // 8) 周期/模板/预算
    let cycles = import_cycles(&tx, remove(&mut by_entity, ent::CYCLE), &fk)?;
    stat(&mut stats, ent::CYCLE, "CycleEntity", cycles);
    let templates = import_templates(&tx, remove(&mut by_entity, ent::TEMPLATE), &fk)?;
    stat(&mut stats, ent::TEMPLATE, "TemplateEntity", templates);
    let budget_groups = import_budget_groups(&tx, remove(&mut by_entity, ent::BUDGET_GROUP), &fk)?;
    stat(
        &mut stats,
        ent::BUDGET_GROUP,
        "BudgetGroupEntity",
        budget_groups,
    );
    let budgets = import_budgets(&tx, remove(&mut by_entity, ent::BUDGET), &fk)?;
    stat(&mut stats, ent::BUDGET, "BudgetEntity", budgets);
    let budget_items = import_budget_items(&tx, remove(&mut by_entity, ent::BUDGET_ITEM), &fk)?;
    stat(
        &mut stats,
        ent::BUDGET_ITEM,
        "BudgetItemEntity",
        budget_items,
    );

    // 9) 自动记账映射（map_kind 用 automap::kind 常量，与运行时仓储一致）
    let mut auto_maps = EntityStat::default();
    for (id, kind) in [
        (ent::AUTO_ACCOUNT_MAP, crate::repo::automap::kind::ACCOUNT),
        (ent::AUTO_TYPE_MAP, crate::repo::automap::kind::CATEGORY),
        (ent::AUTO_SHOP_MAP, crate::repo::automap::kind::SHOP),
        (ent::AUTO_BOOK_MAP, crate::repo::automap::kind::BOOK),
    ] {
        let s = import_auto_maps(&tx, remove(&mut by_entity, id), kind)?;
        auto_maps.total += s.total;
        auto_maps.imported += s.imported;
        auto_maps.skipped += s.skipped;
    }
    stat(&mut stats, 0, "Auto*MapEntity(4)", auto_maps);

    // 10) 配置
    let app_cfg = import_app_config(&tx, remove(&mut by_entity, ent::APP_CONFIG))?;
    stat(&mut stats, ent::APP_CONFIG, "AppConfigEntity", app_cfg);
    let cfg = import_config(&tx, remove(&mut by_entity, ent::CONFIG))?;
    stat(&mut stats, ent::CONFIG, "ConfigEntity", cfg);

    // 11) 其余实体：当前 schema 无对应表，计数并说明
    let deferred = defer_rest(&mut by_entity, &mut notes);
    for (id, name, s) in deferred {
        stat(&mut stats, id, name, s);
    }
    for (id, recs) in by_entity.iter() {
        if !recs.is_empty() {
            notes.push(format!(
                "未知实体编号 {id}：{} 条未导入（不在 46 项模型内）",
                recs.len()
            ));
        }
    }

    // 审计标记：全部实体落库后按共享谓词重算每个账本（含软删明细/引用币种）。
    {
        let mut stmt = tx.prepare("SELECT id FROM books ORDER BY id")?;
        let book_ids: Vec<i64> = stmt
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        drop(stmt);
        for book_id in book_ids {
            crate::migrate::recompute_book_currency_audit(&tx, book_id)?;
        }
    }

    // 12) 余额实时重算（导入侧以明细为准）
    let mut balances_recalculated = 0usize;
    {
        let mut stmt = tx.prepare("SELECT id FROM accounts ORDER BY id")?;
        let ids: Vec<i64> = stmt
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        drop(stmt);
        let repo = crate::repo::AccountRepo::new(&tx);
        for id in ids {
            repo.recalc_balance(id)?;
            balances_recalculated += 1;
        }
    }

    // 汇总：金额合计对账
    let source_amount_sum_cents = details.2.sum_cents;
    let db_amount_sum_cents: i64 = tx.query_row(
        "SELECT COALESCE(SUM(amount_cents), 0) FROM details",
        [],
        |r| r.get(0),
    )?;
    let db_detail_count: i64 = tx.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))?;

    tx.commit()?;

    let mut entities: Vec<EntityStat> = stats.into_values().collect();
    entities.sort_by_key(|s| s.entity_id);

    Ok(ImportReport {
        entities,
        detail_tag_links: links.tags,
        detail_member_links: links.members,
        dropped_links: links.dropped,
        aux_index_keys: dump.aux_index_keys,
        other_keys: dump.other_keys,
        source_amount_sum_cents,
        db_amount_sum_cents,
        db_detail_count,
        balances_recalculated,
        detail_skips: details.3,
        notes,
    })
}

fn remove<'a>(by_entity: &mut HashMap<u16, Vec<&'a RawRecord>>, id: u16) -> Vec<&'a RawRecord> {
    by_entity.remove(&id).unwrap_or_default()
}

fn stat(stats: &mut HashMap<u16, EntityStat>, id: u16, name: &'static str, s: EntityStat) {
    let e = stats.entry(id).or_insert_with(|| EntityStat {
        entity_id: id,
        name,
        ..EntityStat::default()
    });
    e.name = name;
    e.total += s.total;
    e.imported += s.imported;
    e.skipped += s.skipped;
    e.repaired += s.repaired;
}

/// 当前 schema 无对应表的实体：全部计入 skipped 并生成说明。
fn defer_rest(
    by_entity: &mut HashMap<u16, Vec<&RawRecord>>,
    notes: &mut Vec<String>,
) -> Vec<(u16, &'static str, EntityStat)> {
    let table: &[(u16, &'static str)] = &[
        (ent::ACCOUNT_GROUP, "AccountGroupEntity"),
        (ent::ITEM_TYPE_ACCOUNT_MAP, "ItemTypeAccountMapEntity"),
        (ent::IMPORT_BILL, "ImportBillEntity"),
        (ent::IMPORT_TYPE_MAP, "ImportTypeMapEntity"),
        (ent::ITEM_TYPE_MEMBER_MAP, "ItemTypeMemberMapEntity"),
        (ent::SEARCH_HISTORY, "SearchHistoryEntity"),
        (ent::SMS, "SmsEntity"),
        (ent::AUTO_REMARK_MAP, "AutoRemarkMapEntity"),
        (ent::AUTO_TAG_MAP, "AutoTagMapEntity"),
        (ent::AUTO_MEMBER_MAP, "AutoMemberMapEntity"),
        (ent::CREDIT_MANAGE_FEE, "CreditManageFeeEntity"),
        (ent::AUTO_DRAFT, "AutoDraftEntity"),
        (ent::ITEM_TYPE_SHOP_MAP, "ItemTypeShopMapEntity"),
        (ent::ACCOUNT_BALANCE_EDIT, "AccountBalanceEditEntity"),
        (ent::DETAIL_RESTART_CONFIG, "DetailRestartConfig"),
        (ent::ACCOUNT_BALANCE_NOTIFY, "AccountBalanceNotifyEntity"),
        (ent::PRAISE, "PraiseEntity"),
        (ent::DB_FIX, "DbFixEntity"),
        (ent::HOOK, "HookEntity"),
        (ent::DETAIL_LINK, "DetailLinkEntity"),
        (ent::CHART_SUMMARY, "ChartSummaryEntity"),
        (ent::LOCATION, "LocationEntity"),
        (ent::COMMON_REMARK, "CommonRemarkEntity"),
        (ent::COMMON_FILTER, "CommonFilterEntity"),
    ];
    let mut out = Vec::new();
    for (id, name) in table {
        let recs = remove(by_entity, *id);
        if recs.is_empty() {
            continue;
        }
        out.push((
            *id,
            *name,
            EntityStat {
                entity_id: *id,
                name,
                total: recs.len(),
                imported: 0,
                skipped: recs.len(),
                repaired: 0,
            },
        ));
    }
    notes.push(
        "24 个辅助实体（成员分组映射/短信/搜索历史/位置等）当前 schema 无对应表，\
         仅计数未导入；其中 LocationEntity 与明细的关联列待后续工作包扩展"
            .into(),
    );
    out
}

// ---------- 各实体解码与写入 ----------

fn decode_fb(r: &RawRecord) -> Result<FbTable<'_>, StorageError> {
    FbTable::root(&r.value)
}

/// 外键修复上下文：books 现存 id 与兜底账本（源数据 bookId 指向已删/缺失
/// 账本时回退到最小 id 的账本，计入 repaired）。
struct FkCtx {
    books: std::collections::HashSet<i64>,
    default_book: Option<i64>,
}

/// 读取父表现存 id 集合（FK 修复用）。
fn load_ids(tx: &Connection, table: &str) -> Result<std::collections::HashSet<i64>, StorageError> {
    let mut stmt = tx.prepare(&format!("SELECT id FROM {table}"))?;
    let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
    let set: std::collections::HashSet<i64> = rows.collect::<Result<_, _>>()?;
    Ok(set)
}

/// NOT NULL 的 book_id 修复：已知缺失时回退默认账本；无从回退返回 None（跳过）。
fn fix_book(book_id: i64, fk: &FkCtx) -> Option<(i64, bool)> {
    if fk.books.contains(&book_id) {
        Some((book_id, false))
    } else {
        fk.default_book.map(|b| (b, true))
    }
}

/// 可空外键修复：引用的父行不存在时置 NULL（保数据不丢行），返回是否修复。
fn fix_opt_fk(v: Option<i64>, parents: &std::collections::HashSet<i64>) -> (Option<i64>, bool) {
    match v {
        None => (None, false),
        Some(id) if parents.contains(&id) => (Some(id), false),
        Some(_) => (None, true),
    }
}

/// 保证人民币（id=0）存在：books.currency_id 的外键锚点。
fn ensure_rmb(tx: &Connection) -> Result<(), StorageError> {
    let n: i64 = tx.query_row("SELECT COUNT(*) FROM currencies WHERE id = 0", [], |r| {
        r.get(0)
    })?;
    if n == 0 {
        tx.execute(
            "INSERT OR REPLACE INTO currencies(
                 id, code, name, rate_x1000, use, auto, custom, sort, deleted,
                 symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
             VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0, 0,
                     '¥', 2, 0, 100000000, 'base', '', 0)",
            [],
        )?;
    }
    Ok(())
}

fn import_currencies(tx: &Connection, recs: Vec<&RawRecord>) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::CURRENCY,
        name: "CurrencyEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO currencies(
             id, code, name, rate_x1000, use, auto, custom, sort, deleted,
             symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6, ?7, ?8,
                 ?9, ?10, ?11, ?12, ?13, '', 0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 code, 4 rate(float), 6 order, 7 custom, 8 use, 9 isDelete
        let name = t.get_string(1)?.unwrap_or_default();
        let code = t.get_string(2)?.unwrap_or_default();
        let rate = t.get_f32_bits(3)?.map(f32::from_bits).unwrap_or(1.0);
        let custom = t.get_bool(6)?.unwrap_or(false);
        let enabled = t.get_bool(7)?.unwrap_or(true);
        let deleted = t.get_bool(8)?.unwrap_or(false);
        let rate_x1000 = float_rate_to_x1000(rate);
        let is_cny = r.object_id == 0 || code.eq_ignore_ascii_case("CNY");
        // 旧币种无小数位信息：除 CNY 外一律标 decimals_unknown=1 并排除新写入；
        // 旧 rate_x1000 按溢出保护阈值放大到 e8，越界/非正值标 legacy_invalid。
        let (symbol, decimals_unknown, rate_e8, rate_source) = if is_cny {
            ("¥", 0i64, 100_000_000i64, "base")
        } else if (1..=92_233_720_368_547_i64).contains(&rate_x1000) {
            match rate_x1000.checked_mul(100_000) {
                Some(e8) if e8 > 0 => ("", 1i64, e8, "legacy_x1000"),
                _ => ("", 1i64, 0i64, "legacy_invalid"),
            }
        } else {
            ("", 1i64, 0i64, "legacy_invalid")
        };
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            code,
            name,
            rate_x1000,
            enabled,
            custom,
            t.get_i64(5)?.unwrap_or(0),
            deleted,
            symbol,
            2i64,
            decimals_unknown,
            rate_e8,
            rate_source
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_books(tx: &Connection, recs: Vec<&RawRecord>) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::ACCOUNT_BOOK,
        name: "AccountBookEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO books(
             id, name, icon, currency_id, month_start, theme, sort, disabled, hidden, deleted,
             currency_audit, currency_audit_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, ?8, ?9, ?10, 0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 4 isDelete, 5 icon, 6 theme, 7 currency, 8 monthStart,
        //       9 order, 10 isHide（3 useCount、11/12 默认分类、13/14 配置缓存不导入）
        let name = t.get_string(1)?.unwrap_or_default();
        let month_start = t.get_i32(7)?.unwrap_or(1).clamp(1, 31);
        // 币种/主题是 int；必须按 4 字节读，不能 get_i64 拼进相邻字段。
        let currency_id = i64::from(t.get_i32(6)?.unwrap_or(0));
        let known: i64 = tx.query_row(
            "SELECT COUNT(*) FROM currencies WHERE id = ?1",
            [currency_id],
            |r| r.get(0),
        )?;
        let currency_id = if known == 0 { 0 } else { currency_id };
        // 初值：非 RMB 账本一律待审计（1），RMB 由导入完成后的统一谓词重算。
        let audit = if currency_id != seed::RMB_ID {
            1i64
        } else {
            0i64
        };
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            name,
            t.get_string(4)?,
            currency_id,
            month_start,
            t.get_i32(5)?.unwrap_or(0),
            t.get_i64(8)?.unwrap_or(0),
            t.get_bool(9)?.unwrap_or(false),
            t.get_bool(3)?.unwrap_or(false),
            audit
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_type_groups(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::TYPE,
        name: "TypeEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO type_groups(id, book_id, detail_type, icon, name, color, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 detailType, 4 icon, 5 isDelete, 6 order, 7 bookId, 8 tint
        let Some((book_id, fixed)) = t.get_i64(6)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let color = t.get_i32(7)?.map(tint_to_color_text);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_i32(2)?.unwrap_or(0),
            t.get_string(3)?,
            t.get_string(1)?.unwrap_or_default(),
            color,
            t.get_i64(5)?.unwrap_or(0),
            t.get_bool(4)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_item_types(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::ITEM_TYPE,
        name: "ItemTypeEntity",
        total: recs.len(),
        ..Default::default()
    };
    let groups = load_ids(tx, "type_groups")?;
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO categories(id, book_id, detail_type, group_id, icon, name, color, sort, common_sort, use_count, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 useCount, 5 typeId, 7 detailType, 8 isDelete,
        //       9 order, 10 bookId, 11 icon, 12 tint, 13 commonlyOrder
        // bookId 兜底；typeId（一级分类外键，NOT NULL）缺失则跳过该行
        let Some((book_id, fixed_book)) = t.get_i64(9)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed_book);
        let (group_id, fixed_group) = fix_opt_fk(t.get_i64(4)?, &groups);
        let Some(group_id) = group_id else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed_group);
        let color = t.get_i32(11)?.map(tint_to_color_text);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_i32(6)?.unwrap_or(0),
            group_id,
            t.get_string(10)?,
            t.get_string(1)?.unwrap_or_default(),
            color,
            t.get_i64(8)?.unwrap_or(0),
            t.get_i64(12)?.unwrap_or(0),
            t.get_i64(2)?.unwrap_or(0),
            t.get_bool(7)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_accounts(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::ACCOUNT,
        name: "AccountEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO accounts(id, book_id, books_json, type, name, icon, icon_res, currency_id,
             limit_cents, billing_date, repay_date, repay_day_type, include_in_net, hide_type,
             delete_state, card_num, other_info, remark, sort, expire_date, recent_used_at, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 type(!), 8 limit, 9 billingDate, 10 repayDate,
        //       12 isInclude, 13 isDelete, 15 iconRes, 16 recentUseData, 17 order,
        //       21 bookId, 23 cardNum, 24 icon, 26 deleteState, 29 otherInfo,
        //       30 books(IdListConvert), 31 currency, 32 expireDate, 34 hideType
        //       （5/6/18/19/20/22/25/27/33 为通知/排序/隐藏辅助，不导入）
        let Some((book_id, fixed)) = t.get_i64(20)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let books_json = t
            .get_string(29)?
            .map(|raw| id_list_to_json(&parse_id_list(&raw)));
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            books_json,
            t.get_i32(2)?.unwrap_or(0),
            t.get_string(1)?.unwrap_or_default(),
            t.get_string(23)?,
            // pid 15 iconRes 在原实体是 int 资源 id（AccountEntity.java L53），
            // 以十进制文本保留（无法映射到我们的资源体系）；必须按 int 读。
            t.get_i32(14)?.map(|v| v.to_string()),
            // pid 31 currency 是 int，不能 get_i64（会把相邻字段拼成 0x2_0000_0000）。
            i64::from(t.get_i32(30)?.unwrap_or(0)),
            t.get_f64_bits(7)?
                .map(|b| double_to_cents(f64::from_bits(b))),
            t.get_i32(8)?.map(|v| v.clamp(0, 31)),
            t.get_i32(9)?.map(|v| v.clamp(0, 31)),
            t.get_i32(19)?,
            t.get_bool(11)?.unwrap_or(true),
            t.get_i32(33)?.unwrap_or(0),
            t.get_i32(25)?.unwrap_or(0),
            t.get_string(22)?,
            t.get_string(28)?,
            t.get_string(6)?,
            t.get_i64(16)?.unwrap_or(0),
            t.get_i64(31)?,
            t.get_i64(15)?,
            t.get_bool(12)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_members(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::MEMBER,
        name: "MemberEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO members(id, book_id, name, is_default, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 6 isDelete, 7 isDefault, 10 bookId（8 order、9 icon 不导入）
        let Some((book_id, fixed)) = t.get_i64(9)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_bool(6)?.unwrap_or(false),
            t.get_bool(5)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_tag_groups(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::TAG_GROUP,
        name: "TagGroupEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO tag_groups(id, book_id, name, deleted) VALUES (?1, ?2, ?3, ?4)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 isDelete, 4 bookId, 5 order
        let Some((book_id, fixed)) = t.get_i64(3)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_bool(2)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_tags(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::TAG,
        name: "TagEntity",
        total: recs.len(),
        ..Default::default()
    };
    let groups = load_ids(tx, "tag_groups")?;
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO tags(id, book_id, group_id, name, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 isDelete, 4 bookId, 5 order, 7 groupId
        //       （6 color、8 isMark、9 markOrder 不导入）
        let Some((book_id, fixed)) = t.get_i64(3)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let (group_id, fixed_group) = fix_opt_fk(t.get_i64(6)?, &groups);
        s.repaired += usize::from(fixed_group);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            group_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_i64(4)?.unwrap_or(0),
            t.get_bool(2)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_shop_groups(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::SHOP_GROUP,
        name: "ShopGroupEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO shop_groups(id, book_id, name, deleted) VALUES (?1, ?2, ?3, ?4)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 isDelete, 4 bookId, 5 order
        let Some((book_id, fixed)) = t.get_i64(3)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_bool(2)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_shops(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::SHOP,
        name: "ShopEntity",
        total: recs.len(),
        ..Default::default()
    };
    let groups = load_ids(tx, "shop_groups")?;
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO shops(id, book_id, group_id, name, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 isDelete, 4 order, 5 bookId, 7 groupId（6 icon 不导入）
        let Some((book_id, fixed)) = t.get_i64(4)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let (group_id, fixed_group) = fix_opt_fk(t.get_i64(6)?, &groups);
        s.repaired += usize::from(fixed_group);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            group_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_i64(3)?.unwrap_or(0),
            t.get_bool(2)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

/// 从明细 FlatBuffers 表解码金额（分）。
///
/// 返回 `(金额, 是否走了掩码替代路径)`；金额为 None 表示无法确定
/// （缺省或掩码行找不到替代字段），导入侧按 skipped 计。
fn detail_amount_cents(t: &FbTable<'_>) -> Result<(Option<i64>, bool), StorageError> {
    let amount_raw = t.get_f64_bits(3)?.map(f64::from_bits);
    let account_amount = t.get_f64_bits(47)?.map(f64::from_bits);
    let account_amount2 = t.get_f64_bits(48)?.map(f64::from_bits);
    let bx_amount = t.get_f64_bits(40)?.map(f64::from_bits);
    let refund_amount = t.get_f64_bits(24)?.map(f64::from_bits);
    let currency_amount = t.get_f64_bits(32)?.map(f64::from_bits);
    Ok(match amount_raw {
        Some(v) if v >= 0.0 => (Some(double_to_cents(v)), false),
        Some(v) => {
            // 负数掩码行：按掩码语义取替代金额（见 ADR-0011）
            let candidate = if v == mask::TRANSFER as f64 {
                account_amount.or(account_amount2)
            } else if v == mask::BORROW as f64 {
                account_amount.or(currency_amount)
            } else if v == mask::BX as f64 {
                bx_amount
            } else if v == mask::REFUND as f64 {
                refund_amount
            } else {
                account_amount.or(currency_amount)
            }
            .map(double_to_cents)
            .filter(|c| *c >= 0);
            (candidate, candidate.is_some())
        }
        None => (None, false),
    })
}

/// 抽检复核用：与导入同规则解码一条 DetailEntity 值的金额（分）。
pub fn decode_detail_amount(value: &[u8]) -> Result<Option<i64>, StorageError> {
    let t = FbTable::root(value)?;
    Ok(detail_amount_cents(&t)?.0)
}

fn import_details(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<(EntityStat, Vec<IDetail>, AmountAudit, DetailSkipAudit), StorageError> {
    let mut s = EntityStat {
        entity_id: ent::DETAIL,
        name: "DetailEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut audit = AmountAudit::default();
    let mut skips = DetailSkipAudit::default();
    let mut details = Vec::with_capacity(recs.len());
    let mut repaired_total = 0usize;
    let type_group_ids = load_ids(tx, "type_groups")?;
    let category_ids = load_ids(tx, "categories")?;
    let account_ids = load_ids(tx, "accounts")?;
    let shop_ids = load_ids(tx, "shops")?;
    // 旧 type=3 借贷方向只在导入期按分类名回填一次（ADR-0039 D1）；之后余额
    // 只认 loan_role，不再读显示名。
    let category_names: HashMap<i64, String> = {
        let mut stmt = tx.prepare("SELECT id, name FROM categories")?;
        let rows = stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
        rows.collect::<Result<HashMap<_, _>, _>>()?
    };
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                skips.decode += 1;
                continue;
            }
        };
        // pids（槽 = pid−1）：1 id(1→0), 2 time, 4 amount, 5 currency, 6 isReimbursement,
        // 7 remark, 11 accountId, 12 accountBookId, 13 detailType, 14 typeId,
        // 15 itemTypeId, 16 isDelete, 17 account2Id, 22 from, 23 bx, 24 cycleId,
        // 25 refundAmount, 26 refundAccountId, 27 img, 31 installment, 32 isPre,
        // 33 currencyAmount, 35 isNotInclude, 36 preferentialAmount, 37 shopId,
        // 41 bxAmount, 43 memberAmount, 44 currencyRate, 47 borrowDate, 48 accountAmount,
        // 49 accountAmount2, 52 lastUpdateTime（冗余显示字段 19/20/21/29/38/42 不导入）
        // 明细的 bookId 必须是已知账本；不能像旧实现那样回退 MIN(id)，
        // 否则多本导入会把别本明细写到第一本（I1.2）。
        let Some(book_id) = t.get_i64(11)? else {
            s.skipped += 1;
            skips.no_book += 1;
            continue;
        };
        if !fk.books.contains(&book_id) {
            s.skipped += 1;
            skips.no_book += 1;
            continue;
        }
        let Some(time_ms) = t.get_i64(1)? else {
            s.skipped += 1;
            skips.no_time += 1;
            continue;
        };
        let detail_type = t.get_i32(12)?.unwrap_or(0);
        if !(0..=4).contains(&detail_type) {
            // 未知类型不能静默当支出/系统行；报告后跳过。
            s.skipped += 1;
            skips.bad_type += 1;
            continue;
        }
        let (amount_opt, repaired_mask) = detail_amount_cents(&t)?;
        let Some(amount_cents) = amount_opt else {
            s.skipped += 1;
            skips.no_amount += 1;
            continue;
        };
        let repaired = usize::from(repaired_mask);
        let currency_amount = t.get_f64_bits(32)?.map(f64::from_bits);
        let refund_amount = t.get_f64_bits(24)?.map(f64::from_bits);
        audit.sum_cents += amount_cents;
        audit.count += 1;

        // 可空外键修复：引用的分类/账户/商家缺失时置 NULL（行不丢）
        let (group_id, g_fixed) = fix_opt_fk(t.get_i64(13)?, &type_group_ids);
        let (category_id, c_fixed) = fix_opt_fk(t.get_i64(14)?, &category_ids);
        let (account_id, a_fixed) = fix_opt_fk(t.get_i64(10)?, &account_ids);
        let (target_account_id, t_fixed) = fix_opt_fk(t.get_i64(16)?, &account_ids);
        let (shop_id, s_fixed) = fix_opt_fk(t.get_i64(36)?, &shop_ids);
        let fk_repairs = usize::from(g_fixed)
            + usize::from(c_fixed)
            + usize::from(a_fixed)
            + usize::from(t_fixed)
            + usize::from(s_fixed);

        // 借贷角色：只按四个种子名回填；改名/空分类/自定义同名 → NULL，
        // 由 I1 预检报告，不按“最像”猜。
        let loan_role = if detail_type == 3 {
            category_id
                .and_then(|id| category_names.get(&id))
                .and_then(|name| match name.as_str() {
                    seed::BORROW_IN => Some("borrow_in".to_string()),
                    seed::COLLECT => Some("collect".to_string()),
                    seed::LEND_OUT => Some("lend_out".to_string()),
                    seed::REPAY => Some("repay".to_string()),
                    _ => None,
                })
        } else {
            None
        };
        // 第二端金额：源 pid49 accountAmount2（目标账户币种）。无第二端不写。
        let target_amount_cents = if target_account_id.is_some() {
            t.get_f64_bits(48)?
                .map(|b| double_to_cents(f64::from_bits(b)))
        } else {
            None
        };

        details.push(IDetail {
            id: r.object_id as i64,
            book_id,
            detail_type,
            from_src: t.get_i32(21)?.unwrap_or(0),
            time_ms,
            amount_cents,
            currency_id: i64::from(t.get_i32(4)?.unwrap_or(0)),
            currency_amount_cents: currency_amount.map(double_to_cents),
            currency_rate_x1000: t
                .get_f32_bits(43)?
                .map(|b| float_rate_to_x1000(f32::from_bits(b)))
                .unwrap_or(1000),
            group_id,
            category_id,
            account_id,
            target_account_id,
            target_amount_cents,
            loan_role,
            shop_id,
            remark: t.get_string(6)?,
            img_json: t.get_string(26)?,
            member_amount_json: t.get_string(42)?,
            // 源 0/-100 都不是账户 FK；只保留正的真实账户 id。
            refund_account_id: t.get_i64(25)?.filter(|v| *v > 0),
            refund_amount_cents: refund_amount.map(double_to_cents),
            bx_state: t.get_i32(22)?.unwrap_or(0),
            is_reimburse: t.get_bool(5)?.unwrap_or(false),
            not_include: t.get_bool(34)?.unwrap_or(false),
            is_pre: t.get_bool(31)?.unwrap_or(false),
            // 0 是“无分期”哨兵，落 NULL 而不是真实期数 0。
            installment: t.get_i32(30)?.filter(|v| *v > 0),
            cycle_id: t.get_i64(23)?.filter(|v| *v > 0),
            borrow_date: t.get_i64(46)?,
            last_update_ms: t.get_i64(51)?.unwrap_or(0),
            deleted: t.get_bool(15)?.unwrap_or(false),
            repaired,
        });
        repaired_total += repaired;
        s.repaired += fk_repairs;
        s.imported += 1;
    }
    // 掩码修复行是 imported 的子集；单独计入 repaired，不再进 skipped，
    // 保证 `total = imported + skipped` 可作为 I2 的提交门。
    debug_assert_eq!(
        repaired_total,
        details.iter().filter(|d| d.repaired > 0).count()
    );

    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents,
             currency_id, currency_amount_cents, currency_rate_x1000, group_id, category_id,
             account_id, target_account_id, target_amount_cents, loan_role, shop_id, shop_name,
             remark, img_json, member_amount_json, refund_account_id, refund_amount_cents,
             bx_state, is_reimburse, not_include, is_pre, installment, cycle_id, borrow_date,
             last_update_ms, deleted, currency_rate_e8, currency_rate_date, currency_rate_source,
             currency_rate_est)
         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,NULL,?17,?18,?19,
                 ?20,?21,?22,?23,?24,?25,?26,?27,?28,?29,?30,?31,?32,?33,?34)",
    )?;
    for d in &details {
        // v11 快照：直记 identity；非 0 按旧 rate_x1000 阈值放大，越界/非正标 legacy_invalid。
        let (snap_e8, snap_source, snap_est) = if d.currency_id == seed::RMB_ID {
            (100_000_000i64, "identity", 0i64)
        } else if (1..=92_233_720_368_547_i64).contains(&d.currency_rate_x1000) {
            match d.currency_rate_x1000.checked_mul(100_000) {
                Some(e8) if e8 > 0 => (e8, "legacy_x1000", 1i64),
                _ => (0i64, "legacy_invalid", 1i64),
            }
        } else {
            (0i64, "legacy_invalid", 1i64)
        };
        stmt.execute(rusqlite::params![
            d.id,
            d.book_id,
            d.detail_type,
            d.from_src,
            d.time_ms,
            d.amount_cents,
            d.currency_id,
            d.currency_amount_cents,
            d.currency_rate_x1000,
            d.group_id,
            d.category_id,
            d.account_id,
            d.target_account_id,
            d.target_amount_cents,
            d.loan_role,
            d.shop_id,
            d.remark,
            d.img_json,
            d.member_amount_json,
            d.refund_account_id,
            d.refund_amount_cents,
            d.bx_state,
            d.is_reimburse,
            d.not_include,
            d.is_pre,
            d.installment,
            d.cycle_id,
            d.borrow_date,
            d.last_update_ms,
            d.deleted,
            snap_e8,
            "",
            snap_source,
            snap_est
        ])?;
    }
    Ok((s, details, audit, skips))
}

/// ToMany 关系重建结果。
struct Links {
    tags: usize,
    members: usize,
    dropped: usize,
}

fn import_relations(
    tx: &Connection,
    dump: &RawDump,
    details: &[IDetail],
) -> Result<Links, StorageError> {
    let detail_ids: std::collections::HashSet<i64> = details.iter().map(|d| d.id).collect();
    let tag_ids: std::collections::HashSet<i64> = {
        let mut stmt = tx.prepare("SELECT id FROM tags")?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
        rows.collect::<Result<_, _>>()?
    };
    let member_ids: std::collections::HashSet<i64> = {
        let mut stmt = tx.prepare("SELECT id FROM members")?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
        rows.collect::<Result<_, _>>()?
    };
    let mut links = Links {
        tags: 0,
        members: 0,
        dropped: 0,
    };
    let mut ins_tag =
        tx.prepare("INSERT OR IGNORE INTO detail_tags(detail_id, tag_id) VALUES (?1, ?2)")?;
    let mut ins_member = tx.prepare(
        "INSERT OR IGNORE INTO detail_members(detail_id, member_id, amount_cents, is_custom)
         VALUES (?1, ?2, 0, 0)",
    )?;
    for rel in &dump.relations {
        let source = rel.source_id as i64;
        let target = rel.target_id as i64;
        match rel.relation_id {
            rel::DETAIL_TAGS => {
                if detail_ids.contains(&source) && tag_ids.contains(&target) {
                    ins_tag.execute(rusqlite::params![source, target])?;
                    links.tags += 1;
                } else {
                    links.dropped += 1;
                }
            }
            rel::DETAIL_MEMBERS => {
                if detail_ids.contains(&source) && member_ids.contains(&target) {
                    ins_member.execute(rusqlite::params![source, target])?;
                    links.members += 1;
                } else {
                    links.dropped += 1;
                }
            }
            // ItemTypeMemberMap rel4 的目标实体本身被跳过（无 schema 落点）。
            rel::ITEM_TYPE_MEMBER_MAP => links.dropped += 1,
            // 其余关系（模板成员 rel10/rel11、AutoTagMap rel13 等）属于被
            // 跳过的实体或可从 ToOne 列派生（tag_groups/type→items），不重建。
            _ => links.dropped += 1,
        }
    }
    Ok(links)
}

fn import_cycles(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::CYCLE,
        name: "CycleEntity",
        total: recs.len(),
        ..Default::default()
    };
    let account_ids = load_ids(tx, "accounts")?;
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO cycles(id, book_id, account_id, amount_cents, data_json, cycle_type,
             recent_type, start_ms, end_ms, next_create_ms, num, detail_type, end_mode,
             execute_count, add_count, is_pause, disabled, error, error_msg,
             not_include_sum_cents, handle_fee_cents, handle_fee_type, sort, deleted)
         VALUES (?1,?2,?3,0,?4,?5,?6,?7,?8,?9,?10,0,?11,?12,?13,?14,0,?15,?16,?17,?18,?19,?20,0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 4 num, 5 type(周期单位，无对应列→note), 6 isPause, 8 data(JSON),
        // 9 startTime, 10 endTime, 12 nextCreateTime, 13 endMode, 15 executeCount,
        // 16 addCount, 18 error, 19 cycleType, 20 handleFee, 21 handleFeeType,
        // 22 recentType, 23 accountId, 25 notIncludeSum, 27 bookId, 28 order, 29 errorMsg
        let Some((book_id, fixed)) = t.get_i64(26)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let (account_id, a_fixed) = fix_opt_fk(t.get_i64(22)?, &account_ids);
        s.repaired += usize::from(a_fixed);
        // 每期金额在 data JSON（混淆字段）中，amount_cents 置 0 并整体保留 data_json
        s.imported += 1;
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            account_id,
            t.get_string(7)?,
            t.get_i32(18)?.unwrap_or(0),
            t.get_i32(21)?.unwrap_or(0),
            t.get_i64(8)?,
            t.get_i64(9)?,
            t.get_i64(11)?,
            t.get_i32(3)?.unwrap_or(0),
            t.get_i32(12)?.unwrap_or(0),
            t.get_i32(14)?.unwrap_or(0),
            t.get_i32(15)?.unwrap_or(0),
            t.get_bool(5)?.unwrap_or(false),
            t.get_bool(17)?.unwrap_or(false),
            t.get_string(28)?,
            // 源 notIncludeSum（pid25）是 boolean，不是金额；不得写进“分”列。
            0i64,
            t.get_f64_bits(19)?
                .map(|b| double_to_cents(f64::from_bits(b)))
                .unwrap_or(0),
            t.get_i32(20)?.unwrap_or(0),
            t.get_i64(27)?.unwrap_or(0)
        ])?;
    }
    Ok(s)
}

/// 字符串 JSON 转义（最小实现，覆盖模板快照字段）。
fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn import_templates(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::TEMPLATE,
        name: "TemplateEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO templates(id, book_id, name, detail_json, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, 0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 isAuto, 3 name, 4 order, 5 detailType, 7 currency, 8 currencyAmount,
        // 9 isReimbursement, 10 bx, 11 remark, 12 isPre, 14 itemTypeId, 15 accountId,
        // 16 account2Id, 18 handingFeeAmount, 19 outIncludeHandlingFee, 20 interest,
        // 21 bookId, 22 isNotInclude, 23 shopId, 24 preferentialAmount
        let Some((book_id, fixed)) = t.get_i64(20)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let name = t.get_string(2)?.unwrap_or_default();
        let opt_i = |slot: usize| -> Result<Option<i64>, StorageError> {
            Ok(t.get_f64_bits(slot)?
                .map(|b| double_to_cents(f64::from_bits(b))))
        };
        // TemplateEntity 只有一个金额字段 currencyAmount（pid8 → 槽7）；
        // 它没有 DetailEntity 的 pid33 currencyAmount。旧实现照抄了明细的
        // opt_i(32)，读的是不存在的 pid33，导致 currencyAmountCents 恒 null。
        let detail_json = format!(
            "{{\"detailType\":{},\"amountCents\":{},\"currencyAmountCents\":{},\"currencyId\":{},\
             \"remark\":\"{}\",\"itemTypeId\":{},\"accountId\":{},\"account2Id\":{},\"shopId\":{},\
             \"isReimburse\":{},\"bxState\":{},\"isPre\":{},\"isNotInclude\":{},\"isAuto\":{},\
             \"interestCents\":{},\"handlingFeeCents\":{},\"outIncludeHandlingFee\":{},\"preferentialCents\":{}}}",
            t.get_i32(4)?.unwrap_or(0),
            opt_i(7)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            opt_i(7)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            t.get_i32(6)?.unwrap_or(0),
            json_escape(&t.get_string(10)?.unwrap_or_default()),
            t.get_i64(13)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            t.get_i64(14)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            t.get_i64(15)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            t.get_i64(22)?.map(|v| v.to_string()).unwrap_or_else(|| "null".into()),
            t.get_bool(8)?.unwrap_or(false),
            t.get_i32(9)?.unwrap_or(0),
            t.get_bool(11)?.unwrap_or(false),
            t.get_bool(21)?.unwrap_or(false),
            t.get_bool(1)?.unwrap_or(false),
            opt_i(19)?.map(|v| v.to_string()).unwrap_or_else(|| "0".into()),
            opt_i(17)?.map(|v| v.to_string()).unwrap_or_else(|| "0".into()),
            t.get_bool(18)?.unwrap_or(false),
            opt_i(23)?.map(|v| v.to_string()).unwrap_or_else(|| "0".into()),
        );
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            name,
            detail_json,
            t.get_i64(3)?.unwrap_or(0)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_budget_groups(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::BUDGET_GROUP,
        name: "BudgetGroupEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO budget_groups(id, book_id, name, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 isDelete, 4 bookId, 5 order
        let Some((book_id, fixed)) = t.get_i64(3)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_i64(4)?.unwrap_or(0),
            t.get_bool(2)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_budgets(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::BUDGET,
        name: "BudgetEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO budgets(id, book_id, month, type, limit_cents, class_group_id, class_category_id, sort, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 date("yyyy-MM"), 3 limit, 5 type(!), 6 classTypeId,
        // 7 classItemTypeId, 8 order, 9 bookId
        let Some((book_id, fixed)) = t.get_i64(8)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let Some(month) = t.get_string(1)? else {
            s.skipped += 1;
            continue;
        };
        let group_ids = load_ids(tx, "type_groups")?;
        let category_ids = load_ids(tx, "categories")?;
        let (class_group_id, g_fixed) = fix_opt_fk(t.get_i64(5)?, &group_ids);
        let (class_category_id, c_fixed) = fix_opt_fk(t.get_i64(6)?, &category_ids);
        s.repaired += usize::from(g_fixed) + usize::from(c_fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            month,
            t.get_i32(4)?.unwrap_or(0),
            t.get_f64_bits(2)?
                .map(|b| double_to_cents(f64::from_bits(b)))
                .unwrap_or(0),
            class_group_id,
            class_category_id,
            t.get_i64(7)?.unwrap_or(0)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_budget_items(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    fk: &FkCtx,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::BUDGET_ITEM,
        name: "BudgetItemEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO budget_items(id, book_id, group_id, name, icon, amount_cents, detail_type,
             start_ms, end_ms, is_repeat, period_type, is_carry_over, next_carry_over_ms,
             carry_over_cents, transfer_valid_ms, show_home, is_default, deleted)
         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 name, 3 icon, 4 amount, 5 startDate, 6 endDate, 7 isRepeat,
        // 10 isCarryOver, 11 order, 12 bookId, 15 nextCarryOverTime, 16 carryOverAmount,
        // 17 detailType, 18 showHome, 22 isDefault, 24 transferValidTime, 26 type(!)
        // （13/19/20/21/25 IdListConvert 过滤条件不导入，报告说明）
        let Some((book_id, fixed)) = t.get_i64(11)?.and_then(|v| fix_book(v, fk)) else {
            s.skipped += 1;
            continue;
        };
        s.repaired += usize::from(fixed);
        let bgroup_ids = load_ids(tx, "budget_groups")?;
        let (group_id, g_fixed) = fix_opt_fk(t.get_i64(26)?, &bgroup_ids);
        s.repaired += usize::from(g_fixed);
        stmt.execute(rusqlite::params![
            r.object_id as i64,
            book_id,
            group_id,
            t.get_string(1)?.unwrap_or_default(),
            t.get_string(2)?,
            t.get_f64_bits(3)?
                .map(|b| double_to_cents(f64::from_bits(b)))
                .unwrap_or(0),
            t.get_i32(16)?.unwrap_or(0),
            t.get_i64(4)?,
            t.get_i64(5)?,
            t.get_bool(6)?.unwrap_or(false),
            t.get_i32(25)?.unwrap_or(0),
            t.get_bool(9)?.unwrap_or(false),
            t.get_i64(14)?,
            t.get_f64_bits(15)?
                .map(|b| double_to_cents(f64::from_bits(b)))
                .unwrap_or(0),
            t.get_i64(23)?,
            t.get_bool(17)?.unwrap_or(true),
            t.get_bool(21)?.unwrap_or(false)
        ])?;
        s.imported += 1;
    }
    Ok(s)
}

fn import_auto_maps(
    tx: &Connection,
    recs: Vec<&RawRecord>,
    kind: &'static str,
) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: 0,
        name: "AutoMap",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare(
        "INSERT OR REPLACE INTO auto_maps(id, map_kind, app_package, text, target_id, updated_ms)
         VALUES (?1, ?2, '', ?3, ?4, 0)",
    )?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // AutoAccountMap: 1 id, 2 text, 3 accountId；AutoTypeMap: 3 itemTypeId；
        // AutoShopMap: 3 shopId；AutoBookMap: 3 bookId —— 目标都在 pid 3。
        let Some(text) = t.get_string(1)? else {
            s.skipped += 1;
            continue;
        };
        let Some(target) = t.get_i64(2)? else {
            s.skipped += 1;
            continue;
        };
        stmt.execute(rusqlite::params![r.object_id as i64, kind, text, target])?;
        s.imported += 1;
    }
    Ok(s)
}

/// AppConfigEntity（key/value 文本对）→ configs 原样导入。
fn import_app_config(tx: &Connection, recs: Vec<&RawRecord>) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::APP_CONFIG,
        name: "AppConfigEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare("INSERT OR REPLACE INTO configs(key, value) VALUES (?1, ?2)")?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 1 id, 2 key, 3 value
        let Some(key) = t.get_string(1)? else {
            s.skipped += 1;
            continue;
        };
        let value = match t.get_string(2)? {
            Some(v) => v,
            None => match t.get_i64(2)? {
                Some(n) => n.to_string(),
                None => {
                    s.skipped += 1;
                    continue;
                }
            },
        };
        stmt.execute(rusqlite::params![key, value])?;
        s.imported += 1;
    }
    Ok(s)
}

/// ConfigEntity → configs：仅导入语义已确认的键（调研报告 §8 存疑点 4）。
fn import_config(tx: &Connection, recs: Vec<&RawRecord>) -> Result<EntityStat, StorageError> {
    let mut s = EntityStat {
        entity_id: ent::CONFIG,
        name: "ConfigEntity",
        total: recs.len(),
        ..Default::default()
    };
    let mut stmt = tx.prepare("INSERT OR REPLACE INTO configs(key, value) VALUES (?1, ?2)")?;
    for r in recs {
        let t = match decode_fb(r) {
            Ok(t) => t,
            Err(_) => {
                s.skipped += 1;
                continue;
            }
        };
        // pids: 5 monthStart, 6 defaultBookId, 7 defaultAccountId, 14 hideBudget,
        // 16 hideQuickEntry, 17 hideBudgetItem, 18 currency, 20 weekStart, 31 accountStyle
        // int 用 get_i32、bool 用 get_bool、id 用 get_i64；不能一律 get_i64。
        let mut put = |key: &str, value: String| -> Result<(), StorageError> {
            stmt.execute(rusqlite::params![key, value])?;
            Ok(())
        };
        if let Some(v) = t.get_i32(4)? {
            put("month_start", v.to_string())?;
        }
        if let Some(v) = t.get_i64(5)? {
            put("default_book_id", v.to_string())?;
        }
        if let Some(v) = t.get_i64(6)? {
            put("default_account_id", v.to_string())?;
        }
        if let Some(v) = t.get_bool(13)? {
            put("hide_budget", v.to_string())?;
        }
        if let Some(v) = t.get_bool(15)? {
            put("hide_quick_entry", v.to_string())?;
        }
        if let Some(v) = t.get_bool(16)? {
            put("hide_budget_item", v.to_string())?;
        }
        if let Some(v) = t.get_i32(17)? {
            put("currency_id", v.to_string())?;
        }
        if let Some(v) = t.get_i32(19)? {
            put("week_start", v.to_string())?;
        }
        if let Some(v) = t.get_i32(30)? {
            put("account_style", v.to_string())?;
        }
        s.imported += 1;
    }
    Ok(s)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use flatbuffers::FlatBufferBuilder;

    /// 用 builder 构造一个「实体值」：给定位点写入字段（vtable 字节偏移 = 4+2*槽）。
    struct ValueBuilder {
        i64s: Vec<(u16, i64)>,
        i32s: Vec<(u16, i32)>,
        f64s: Vec<(u16, f64)>,
        f32s: Vec<(u16, f32)>,
        bools: Vec<(u16, bool)>,
        strings: Vec<(u16, String)>,
    }

    impl ValueBuilder {
        fn new() -> Self {
            Self {
                i64s: vec![],
                i32s: vec![],
                f64s: vec![],
                f32s: vec![],
                bools: vec![],
                strings: vec![],
            }
        }
        fn i64(mut self, pid: u16, v: i64) -> Self {
            self.i64s.push((pid * 2 + 2, v));
            self
        }
        /// 按 int（4 字节）写槽：与 ObjectBox 的 int 属性一致。
        fn i32(mut self, pid: u16, v: i32) -> Self {
            self.i32s.push((pid * 2 + 2, v));
            self
        }
        fn f64(mut self, pid: u16, v: f64) -> Self {
            self.f64s.push((pid * 2 + 2, v));
            self
        }
        fn f32(mut self, pid: u16, v: f32) -> Self {
            self.f32s.push((pid * 2 + 2, v));
            self
        }
        fn boolean(mut self, pid: u16, v: bool) -> Self {
            self.bools.push((pid * 2 + 2, v));
            self
        }
        fn string(mut self, pid: u16, v: &str) -> Self {
            self.strings.push((pid * 2 + 2, v.to_string()));
            self
        }
        fn build(self) -> Vec<u8> {
            let mut b = FlatBufferBuilder::new();
            let mut strs = Vec::new();
            for (_, s) in &self.strings {
                strs.push(b.create_string(s));
            }
            let start = b.start_table();
            for (off, v) in &self.i64s {
                b.push_slot(*off, *v, 0i64);
            }
            for (off, v) in &self.i32s {
                b.push_slot(*off, *v, 0i32);
            }
            for (off, v) in &self.f64s {
                b.push_slot(*off, *v, 0.0f64);
            }
            for (off, v) in &self.f32s {
                b.push_slot(*off, *v, 0.0f32);
            }
            for (off, v) in &self.bools {
                b.push_slot(*off, *v, false);
            }
            for (i, (off, _)) in self.strings.iter().enumerate() {
                b.push_slot_always(*off, strs[i]);
            }
            let end = b.end_table(start);
            b.finish_minimal(end);
            b.finished_data().to_vec()
        }
    }

    fn raw(entity_id: u16, object_id: u64, value: Vec<u8>) -> RawRecord {
        RawRecord {
            entity_id,
            object_id,
            value,
        }
    }

    fn fresh_db() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        crate::migrate::migrate(&conn).unwrap();
        conn
    }

    fn db_count(conn: &Connection, table: &str) -> i64 {
        conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn imports_book_currency_type_category_account_detail() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        // 币种 0：人民币
        dump.records.push(raw(
            ent::CURRENCY,
            0,
            ValueBuilder::new()
                .string(2, "人民币")
                .string(3, "CNY")
                .f32(4, 1.0)
                .boolean(8, true)
                .build(),
        ));
        // 账本 1
        dump.records.push(raw(
            ent::ACCOUNT_BOOK,
            1,
            ValueBuilder::new()
                .string(2, "默认账本")
                .i64(8, 1)
                .i64(9, 0)
                .build(),
        ));
        // 一级分类 8（支出）与二级分类 143
        dump.records.push(raw(
            ent::TYPE,
            8,
            ValueBuilder::new()
                .string(2, "餐饮")
                .i64(3, 0)
                .i64(7, 1)
                .i64(8, 0xFF3F51B5i64)
                .build(),
        ));
        dump.records.push(raw(
            ent::ITEM_TYPE,
            143,
            ValueBuilder::new()
                .string(2, "午饭")
                .i64(5, 8)
                .i64(7, 0)
                .i64(10, 1)
                .i64(3, 7)
                .build(),
        ));
        // 账户 2（储蓄卡）
        dump.records.push(raw(
            ent::ACCOUNT,
            2,
            ValueBuilder::new()
                .string(2, "工资卡")
                .i64(3, 1)
                .i64(21, 1)
                .i64(31, 0)
                .f64(8, 50000.0)
                .build(),
        ));
        // 明细 279：支出 12.34
        dump.records.push(raw(
            ent::DETAIL,
            279,
            ValueBuilder::new()
                .i64(2, 1_773_676_945_662)
                .f64(4, 12.34)
                .i64(11, 2)
                .i64(12, 1)
                .i64(13, 0)
                .i64(14, 8)
                .i64(15, 143)
                .i64(22, 0)
                .string(7, "备注A")
                .build(),
        ));
        // 明细 280：转账（带 account2Id）
        dump.records.push(raw(
            ent::DETAIL,
            280,
            ValueBuilder::new()
                .i64(2, 1_773_676_950_000)
                .f64(4, 100.0)
                .i64(11, 2)
                .i64(17, 3)
                .i64(12, 1)
                .i64(13, 2)
                .build(),
        ));
        // 账户 3（转账目标）
        dump.records.push(raw(
            ent::ACCOUNT,
            3,
            ValueBuilder::new()
                .string(2, "现金")
                .i64(3, 0)
                .i64(21, 1)
                .build(),
        ));
        let report = run(&conn, &dump).unwrap();
        assert_eq!(db_count(&conn, "books"), 1);
        assert_eq!(db_count(&conn, "currencies"), 1);
        assert_eq!(db_count(&conn, "type_groups"), 1);
        assert_eq!(db_count(&conn, "categories"), 1);
        assert_eq!(db_count(&conn, "accounts"), 2);
        assert_eq!(db_count(&conn, "details"), 2);
        // 金额换算：12.34 → 1234 分
        let amt: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 279", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(amt, 1234);
        // 明细分类外键直取
        let (g, c): (i64, i64) = conn
            .query_row(
                "SELECT group_id, category_id FROM details WHERE id = 279",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((g, c), (8, 143));
        // 账户余额重算：支出 12.34 → 账户2 = -1234；转账 100 → 账户2 -10000、账户3 +10000
        let b2: i64 = conn
            .query_row("SELECT balance_cents FROM accounts WHERE id = 2", [], |r| {
                r.get(0)
            })
            .unwrap();
        let b3: i64 = conn
            .query_row("SELECT balance_cents FROM accounts WHERE id = 3", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!((b2, b3), (-11234, 10000));
        // 对账
        assert_eq!(report.source_amount_sum_cents, 11234);
        assert_eq!(report.db_amount_sum_cents, 11234);
        assert_eq!(report.db_detail_count, 2);
    }

    #[test]
    fn masked_amount_rows_take_substitute() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(raw(
            ent::ACCOUNT_BOOK,
            1,
            ValueBuilder::new().string(2, "账本").build(),
        ));
        dump.records.push(raw(
            ent::ACCOUNT,
            2,
            ValueBuilder::new().string(2, "A").i64(21, 1).build(),
        ));
        // 掩码行：amount = -1（转账掩码）+ accountAmount = 88.0
        dump.records.push(raw(
            ent::DETAIL,
            10,
            ValueBuilder::new()
                .i64(2, 1_773_676_950_000)
                .f64(4, -1.0)
                .f64(48, 88.0)
                .i64(11, 2)
                .i64(12, 1)
                .i64(13, 2)
                .i64(17, 2)
                .build(),
        ));
        let report = run(&conn, &dump).unwrap();
        let amt: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 10", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(amt, 8800);
        assert_eq!(report.source_amount_sum_cents, 8800);
    }

    #[test]
    fn relations_rebuild_tags_and_members() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(raw(
            ent::ACCOUNT_BOOK,
            1,
            ValueBuilder::new().string(2, "账本").build(),
        ));
        dump.records.push(raw(
            ent::MEMBER,
            1,
            ValueBuilder::new()
                .string(2, "自己")
                .i64(10, 1)
                .boolean(7, true)
                .build(),
        ));
        dump.records.push(raw(
            ent::TAG,
            6,
            ValueBuilder::new().string(2, "报销").i64(4, 1).build(),
        ));
        dump.records.push(raw(
            ent::DETAIL,
            5,
            ValueBuilder::new()
                .i64(2, 1_773_676_950_000)
                .f64(4, 3.0)
                .i64(12, 1)
                .build(),
        ));
        dump.relations.push(super::super::lmdb_reader::RawRelation {
            relation_id: rel::DETAIL_TAGS,
            source_id: 5,
            target_id: 6,
        });
        dump.relations.push(super::super::lmdb_reader::RawRelation {
            relation_id: rel::DETAIL_MEMBERS,
            source_id: 5,
            target_id: 1,
        });
        // 端点缺失的关系应被丢弃
        dump.relations.push(super::super::lmdb_reader::RawRelation {
            relation_id: rel::DETAIL_TAGS,
            source_id: 999,
            target_id: 6,
        });
        let report = run(&conn, &dump).unwrap();
        assert_eq!(report.detail_tag_links, 1);
        assert_eq!(report.detail_member_links, 1);
        assert_eq!(report.dropped_links, 1);
        assert_eq!(db_count(&conn, "detail_tags"), 1);
        assert_eq!(db_count(&conn, "detail_members"), 1);
    }

    #[test]
    fn deleted_flag_preserved_and_soft_delete_not_counted_as_deleted_rows() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(raw(
            ent::ACCOUNT_BOOK,
            1,
            ValueBuilder::new().string(2, "账本").build(),
        ));
        dump.records.push(raw(
            ent::DETAIL,
            7,
            ValueBuilder::new()
                .i64(2, 1_773_676_950_000)
                .f64(4, 9.9)
                .i64(12, 1)
                .boolean(16, true) // isDelete
                .build(),
        ));
        run(&conn, &dump).unwrap();
        let deleted: i64 = conn
            .query_row("SELECT deleted FROM details WHERE id = 7", [], |r| r.get(0))
            .unwrap();
        assert_eq!(deleted, 1);
    }

    #[test]
    fn auto_maps_and_config_imported() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(raw(
            ent::AUTO_ACCOUNT_MAP,
            1,
            ValueBuilder::new().string(2, "微信支付").i64(3, 2).build(),
        ));
        dump.records.push(raw(
            ent::APP_CONFIG,
            1,
            ValueBuilder::new()
                .string(2, "some_key")
                .string(3, "v1")
                .build(),
        ));
        dump.records.push(raw(
            ent::CONFIG,
            1,
            ValueBuilder::new().i64(5, 25).i64(20, 1).build(),
        ));
        let report = run(&conn, &dump).unwrap();
        let target: i64 = conn
            .query_row(
                "SELECT target_id FROM auto_maps WHERE map_kind = 'account' AND text = ?1",
                ["微信支付"],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(target, 2);
        let month_start: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'month_start'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(month_start, "25");
        assert!(report.notes.iter().any(|n| n.contains("辅助实体")));
    }

    // ---------- I1：宽度 / 借贷角色 / 0 哨兵 / 严格账本 ----------

    fn base_dump() -> RawDump {
        let mut dump = RawDump::default();
        dump.records.push(raw(
            ent::CURRENCY,
            0,
            ValueBuilder::new()
                .string(2, "人民币")
                .string(3, "CNY")
                .f32(4, 1.0)
                .boolean(8, true)
                .build(),
        ));
        dump.records.push(raw(
            ent::ACCOUNT_BOOK,
            1,
            ValueBuilder::new()
                .string(2, "账本")
                .i32(7, 0)
                .i32(8, 1)
                .i32(6, 2)
                .build(),
        ));
        dump.records.push(raw(
            ent::ACCOUNT,
            1,
            ValueBuilder::new()
                .string(2, "A")
                .i32(3, 0)
                .i64(21, 1)
                .i32(31, 0)
                .build(),
        ));
        dump.records.push(raw(
            ent::ACCOUNT,
            2,
            ValueBuilder::new()
                .string(2, "B")
                .i32(3, 0)
                .i64(21, 1)
                .i32(31, 0)
                .build(),
        ));
        dump
    }

    #[test]
    fn int_fields_use_exact_width() {
        let conn = fresh_db();
        let mut dump = base_dump();
        dump.records.push(raw(
            ent::ACCOUNT,
            3,
            ValueBuilder::new()
                .string(2, "信用卡")
                .i32(3, 2)
                .i64(21, 1)
                .i32(31, 0)
                .i32(15, 12_345) // iconRes
                .i32(9, 20) // billingDate
                .i32(10, 5) // repayDate
                .i32(34, 1) // hideType
                .i32(26, 2) // deleteState
                .build(),
        ));
        run(&conn, &dump).unwrap();
        let (cur, icon, bill, repay, hide, del): (i64, Option<String>, i32, i32, i32, i32) = conn
            .query_row(
                "SELECT currency_id, icon_res, billing_date, repay_date, hide_type, delete_state
                 FROM accounts WHERE id = 3",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(cur, 0, "int 币种不能读到高位垃圾");
        assert_eq!(icon.as_deref(), Some("12345"));
        assert_eq!((bill, repay, hide, del), (20, 5, 1, 2));
    }

    #[test]
    fn loan_role_backfilled_only_for_seed_names() {
        let conn = fresh_db();
        let mut dump = base_dump();
        dump.records.push(raw(
            ent::TYPE,
            10,
            ValueBuilder::new()
                .string(2, "借贷")
                .i32(3, 3)
                .i64(7, 1)
                .build(),
        ));
        for (id, name) in [(200u64, "借出"), (201, "自定义借贷")] {
            dump.records.push(raw(
                ent::ITEM_TYPE,
                id,
                ValueBuilder::new()
                    .string(2, name)
                    .i64(5, 10)
                    .i32(7, 3)
                    .i64(10, 1)
                    .build(),
            ));
        }
        let mk = |id: u64, cat: i64, amount: f64, target: f64| {
            raw(
                ent::DETAIL,
                id,
                ValueBuilder::new()
                    .i64(2, 1_773_676_945_662)
                    .f64(4, amount)
                    .i64(11, 1)
                    .i64(12, 1)
                    .i32(13, 3)
                    .i64(14, 10)
                    .i64(15, cat)
                    .i64(17, 2)
                    .f64(49, target)
                    .build(),
            )
        };
        dump.records.push(mk(300, 200, 1500.0, 2000.0));
        dump.records.push(mk(301, 201, 700.0, 700.0));
        run(&conn, &dump).unwrap();

        let (role, target_amt): (Option<String>, Option<i64>) = conn
            .query_row(
                "SELECT loan_role, target_amount_cents FROM details WHERE id = 300",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(role.as_deref(), Some("lend_out"));
        assert_eq!(target_amt, Some(200_000));
        let role2: Option<String> = conn
            .query_row("SELECT loan_role FROM details WHERE id = 301", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(role2, None, "改名/自定义分类不得猜方向");

        // 余额按角色：A −1500、B +2000；未知角色行回落旧分类名（自定义 → 0）。
        assert_eq!(
            crate::repo::AccountRepo::new(&conn)
                .recalc_balance(1)
                .unwrap(),
            -150_000
        );
        assert_eq!(
            crate::repo::AccountRepo::new(&conn)
                .recalc_balance(2)
                .unwrap(),
            200_000
        );
    }

    #[test]
    fn zero_sentinels_become_null_but_real_ids_keep() {
        let conn = fresh_db();
        let mut dump = base_dump();
        let mk = |id: u64, refund_acc: i64, refund: f64, cycle: i64, inst: i32| {
            raw(
                ent::DETAIL,
                id,
                ValueBuilder::new()
                    .i64(2, 1_773_676_945_662)
                    .f64(4, 100.0)
                    .i64(11, 1)
                    .i64(12, 1)
                    .i32(13, 0)
                    .i64(26, refund_acc)
                    .f64(25, refund)
                    .i64(24, cycle)
                    .i32(31, inst)
                    .build(),
            )
        };
        dump.records.push(mk(400, -100, 30.0, 0, 0)); // 退款父单 + 无周期/分期
        dump.records.push(mk(401, 2, 50.0, 123, 3)); // 真实退款账户/周期/分期
        run(&conn, &dump).unwrap();

        let (ra, cycle, inst): (Option<i64>, Option<i64>, Option<i32>) = conn
            .query_row(
                "SELECT refund_account_id, cycle_id, installment FROM details WHERE id = 400",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!((ra, cycle, inst), (None, None, None), "-100/0 不是 FK/期数");
        let (ra2, cycle2, inst2): (Option<i64>, Option<i64>, Option<i32>) = conn
            .query_row(
                "SELECT refund_account_id, cycle_id, installment FROM details WHERE id = 401",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!((ra2, cycle2, inst2), (Some(2), Some(123), Some(3)));
    }

    #[test]
    fn import_templates_reads_currency_amount_from_pid8() {
        let conn = fresh_db();
        let mut dump = base_dump();
        // TemplateEntity 只有 pid8 currencyAmount（槽7），没有 DetailEntity 的 pid33。
        dump.records.push(raw(
            ent::TEMPLATE,
            50,
            ValueBuilder::new()
                .string(3, "早午餐")
                .i32(5, 0) // pid5 detailType
                .i32(7, 0) // pid7 currency
                .f64(8, 12.34) // pid8 currencyAmount
                .i64(21, 1) // pid21 bookId
                .build(),
        ));
        run(&conn, &dump).unwrap();
        let json: String = conn
            .query_row("SELECT detail_json FROM templates WHERE id = 50", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(json.contains("\"amountCents\":1234"), "{json}");
        assert!(
            json.contains("\"currencyAmountCents\":1234"),
            "pid8 currencyAmount 应写入 currencyAmountCents：{json}"
        );
    }

    #[test]
    fn unknown_book_and_detail_type_are_skipped_not_reassigned() {
        let conn = fresh_db();
        let mut dump = base_dump();
        let mk = |id: u64, book: i64, dtype: i32| {
            raw(
                ent::DETAIL,
                id,
                ValueBuilder::new()
                    .i64(2, 1_773_676_945_662)
                    .f64(4, 100.0)
                    .i64(11, 1)
                    .i64(12, book)
                    .i32(13, dtype)
                    .build(),
            )
        };
        dump.records.push(mk(500, 999, 0)); // 未知账本：不得写进第一本
        dump.records.push(mk(501, 1, 9)); // 未知类型
        let report = run(&conn, &dump).unwrap();
        let stat = report
            .entities
            .iter()
            .find(|e| e.name == "DetailEntity")
            .unwrap();
        assert_eq!((stat.imported, stat.skipped), (0, 2));
        assert_eq!(db_count(&conn, "details"), 0);
    }

    // ===== C9：旧 ObjectBox 导入写 v11 新列与快照/审计 =====

    fn cny_currency_record() -> RawRecord {
        raw(
            ent::CURRENCY,
            0,
            ValueBuilder::new()
                .string(2, "人民币")
                .string(3, "CNY")
                .f32(4, 1.0)
                .boolean(8, true)
                .build(),
        )
    }

    fn usd_currency_record(id: u64, rate: f32) -> RawRecord {
        raw(
            ent::CURRENCY,
            id,
            ValueBuilder::new()
                .string(2, "美元")
                .string(3, "USD")
                .f32(4, rate)
                .boolean(8, true)
                .build(),
        )
    }

    fn book_record(id: u64, name: &str, currency: i32) -> RawRecord {
        raw(
            ent::ACCOUNT_BOOK,
            id,
            ValueBuilder::new().string(2, name).i32(7, currency).build(),
        )
    }

    fn account_record(id: u64, book: i64, currency: i32) -> RawRecord {
        raw(
            ent::ACCOUNT,
            id,
            ValueBuilder::new()
                .string(2, "Cash")
                .i32(3, 0)
                .i64(21, book)
                .i32(31, currency)
                .build(),
        )
    }

    fn detail_record(
        id: u64,
        book: i64,
        account: i64,
        currency: i32,
        amount: f64,
        currency_amount: Option<f64>,
        rate: f32,
    ) -> RawRecord {
        let mut b = ValueBuilder::new()
            .i64(2, 1_773_676_945_662)
            .f64(4, amount)
            .i32(5, currency)
            .i64(11, account)
            .i64(12, book)
            .i32(13, 0)
            .f32(44, rate);
        if let Some(v) = currency_amount {
            b = b.f64(33, v);
        }
        raw(ent::DETAIL, id, b.build())
    }

    #[test]
    fn objectbox_import_on_v11_backfills_currency_snapshot_and_audit() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(cny_currency_record());
        dump.records.push(usd_currency_record(5, 7.25));
        dump.records.push(book_record(1, "CNYBook", 0));
        dump.records.push(book_record(2, "USDBook", 5));
        dump.records.push(account_record(10, 1, 0));
        dump.records.push(account_record(20, 2, 5));
        dump.records
            .push(detail_record(1000, 1, 10, 0, 123.45, None, 1.0));
        dump.records
            .push(detail_record(1001, 1, 10, 5, 50.0, Some(10.0), 7.25));
        dump.records
            .push(detail_record(1003, 1, 10, 5, 9.99, Some(1.0), -1.0));
        run(&conn, &dump).unwrap();

        let cny: (String, i64, i64, i64, String, String, i64) = conn
            .query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date,
                        rate_updated_ms
                 FROM currencies WHERE id = 0",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            cny,
            (
                "¥".to_string(),
                2,
                0,
                100_000_000,
                "base".to_string(),
                String::new(),
                0
            )
        );
        let usd: (String, i64, i64, i64, i64, String, String, i64) = conn
            .query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_x1000, rate_e8, rate_source,
                        rate_date, rate_updated_ms
                 FROM currencies WHERE id = 5",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            usd,
            (
                String::new(),
                2,
                1,
                7250,
                725_000_000,
                "legacy_x1000".to_string(),
                String::new(),
                0
            )
        );

        let snap = |id: i64| -> (i64, String, String, i64) {
            conn.query_row(
                "SELECT currency_rate_e8, currency_rate_date, currency_rate_source,
                        currency_rate_est
                 FROM details WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap()
        };
        assert_eq!(
            snap(1000),
            (100_000_000, String::new(), "identity".to_string(), 0)
        );
        assert_eq!(
            snap(1001),
            (725_000_000, String::new(), "legacy_x1000".to_string(), 1)
        );
        assert_eq!(
            snap(1003),
            (0, String::new(), "legacy_invalid".to_string(), 1)
        );

        let audit = |id: i64| -> i64 {
            conn.query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(audit(1), 1, "CNY 账本含外币明细 → 待审计");
        assert_eq!(audit(2), 1, "非 RMB 账本 → 待审计只读");
    }

    #[test]
    fn objectbox_import_amount_columns_unchanged() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(cny_currency_record());
        dump.records.push(usd_currency_record(5, 6.5));
        dump.records.push(book_record(1, "CNYBook", 0));
        dump.records.push(account_record(10, 1, 0));
        let detail = ValueBuilder::new()
            .i64(2, 1_773_676_945_662)
            .f64(4, 12.34)
            .i32(5, 5)
            .f64(33, 56.78)
            .f32(44, 6.5)
            .f64(25, 1.23)
            .i64(11, 10)
            .i64(12, 1)
            .i32(13, 0);
        dump.records.push(raw(ent::DETAIL, 2000, detail.build()));
        run(&conn, &dump).unwrap();

        let row: (i64, Option<i64>, i64, Option<i64>, i64) = conn
            .query_row(
                "SELECT amount_cents, currency_amount_cents, currency_rate_x1000,
                        refund_amount_cents, currency_id
                 FROM details WHERE id = 2000",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(
            row,
            (1234, Some(5678), 6500, Some(123), 5),
            "旧金额/汇率列逐列保持导入换算结果"
        );
    }

    #[test]
    fn objectbox_import_unknown_currency_marks_audit() {
        let conn = fresh_db();
        let mut dump = RawDump::default();
        dump.records.push(cny_currency_record());
        dump.records.push(book_record(1, "CNYBook", 0));
        dump.records.push(account_record(10, 1, 0));
        dump.records
            .push(detail_record(3000, 1, 10, 99, 1.0, Some(1.0), 1.0));
        run(&conn, &dump).unwrap();

        let audit: i64 = conn
            .query_row("SELECT currency_audit FROM books WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(audit, 1, "未知币种引用必须进入待审计");
    }

    #[test]
    fn objectbox_import_dump_without_cny_inserts_full_cny_metadata() {
        let conn_no_cny = fresh_db();
        let mut dump_no_cny = RawDump::default();
        dump_no_cny.records.push(book_record(1, "Book", 0));
        run(&conn_no_cny, &dump_no_cny).unwrap();

        let conn_with = fresh_db();
        let mut dump_with = RawDump::default();
        dump_with.records.push(cny_currency_record());
        run(&conn_with, &dump_with).unwrap();

        let read_cny = |conn: &Connection| -> (String, i64, i64, i64, String, String, i64) {
            conn.query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date,
                        rate_updated_ms
                 FROM currencies WHERE id = 0",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .unwrap()
        };
        let no_cny = read_cny(&conn_no_cny);
        let with = read_cny(&conn_with);
        assert_eq!(
            no_cny,
            (
                "¥".to_string(),
                2,
                0,
                100_000_000,
                "base".to_string(),
                String::new(),
                0
            )
        );
        assert_eq!(no_cny, with, "无 CNY 源行与含 CNY 源行元数据一致");
        let types: (String, String, String, String, String) = conn_no_cny
            .query_row(
                "SELECT typeof(symbol), typeof(decimals), typeof(decimals_unknown),
                        typeof(rate_e8), typeof(rate_updated_ms)
                 FROM currencies WHERE id = 0",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_eq!(
            types,
            (
                "text".to_string(),
                "integer".to_string(),
                "integer".to_string(),
                "integer".to_string(),
                "integer".to_string()
            )
        );
    }
}
