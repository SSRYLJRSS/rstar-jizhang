//! 自动记账服务接线（WP-09）：事件预检去重、草稿→明细映射、短连接入库。
//!
//! 本模块是纯逻辑层：不依赖 JNI，可在宿主端编译并单测（三门验收的 test 项）。
//! JNI 侧（`jni_bridge.rs`，仅安卓目标编译）在无障碍服务回调线程调用本模块，
//! 完成端到端链路：页面文本 → 解析 → 去重 → 入库 → 通知。
//!
//! 判重四件（对应原 App AutoService/e.j 语义，见 docs/research/app-autoparser.md §1）：
//! ① 自我保护 [`is_own_ui`]；② 忽略页（由引擎 `parse()` 内建拦截，见 [`precheck`] 注）；
//! ③ 与上次成功事件 `same_page`(指纹) 相似且在窗口内 → 丢弃（进程级 [`AUTO_STATE`]）；
//! ④ 近 [`DEDUP_WINDOW_MS`] 内已入库 from=AUTO 且同金额（±slack）明细 → 丢弃（查库）。

use std::path::Path;
use std::sync::Mutex;

use rstar_autoparse::{
    fingerprint, is_own_ui, same_page, DEDUP_AMOUNT_SLACK_CENTS, DEDUP_WINDOW_MS,
};
use rstar_core::i18n::{strings, Lang};
use rstar_core::{detail_type, source, BillKind, DraftBill, TimestampMs};
use rstar_storage::repo::{Account, AccountRepo, CategoryRepo, Detail, DetailRepo};
use rstar_storage::{seed, StorageError};
use rusqlite::Connection;

/// 进程级去重状态（原 AutoService.g/f 语义：只记「上次成功处理」的事件）。
#[derive(Debug, Default)]
pub struct AutoState {
    /// 上次成功入库（或已发跳过通知）事件的页面指纹。
    pub last_fp: String,
    /// 上次成功处理时间（毫秒）；指纹仅在窗口内生效，防长期停留页误拦。
    pub last_ms: TimestampMs,
}

/// 进程级单例（`String::new`/`Mutex::new` 均为 const 可用）。
static AUTO_STATE: Mutex<AutoState> = Mutex::new(AutoState {
    last_fp: String::new(),
    last_ms: 0,
});

/// 事件预检结论。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// 继续走解析与入库链路。
    Proceed,
    /// 直接丢弃（own UI / 忽略页 / 窗口内同页相似）。
    Skip,
}

/// 预检①③（纯函数）：
/// ① [`is_own_ui`] 自我保护；
/// ③ 与 `last`（上次成功事件指纹 + 时间）[`same_page`] 相似且在 60s 窗口内 → 丢弃。
///
/// 注（偏差，见工作包报告）：②忽略页拦截在引擎 `parse()` 内建（`common::is_ignored_page`
/// 未从 rstar-autoparse 导出，本包红线禁改引擎）——未识别页在解析后草稿为 None，效果等价。
pub fn precheck(
    texts: &[String],
    now_ms: TimestampMs,
    last: Option<(&str, TimestampMs)>,
) -> Verdict {
    if is_own_ui(texts) {
        return Verdict::Skip;
    }
    if let Some((last_fp, last_ms)) = last {
        // 时钟回拨（now < last_ms）视作窗口外放行
        let in_window = now_ms >= last_ms && now_ms - last_ms < DEDUP_WINDOW_MS;
        if in_window && same_page(last_fp, &fingerprint(texts)) {
            return Verdict::Skip;
        }
    }
    Verdict::Proceed
}

/// 读取进程级状态快照（`(上次指纹, 上次时间)`；空指纹 = 无历史）。
/// 锁中毒（理论不发生）按无历史兜底。
pub fn snapshot_state() -> (String, TimestampMs) {
    match AUTO_STATE.lock() {
        Ok(g) => (g.last_fp.clone(), g.last_ms),
        Err(_) => (String::new(), 0),
    }
}

/// 事件已处理（入库成功 / 已发跳过通知 / 判重复）后更新状态，
/// 拦住同一页面后续无障碍事件的重复解析与通知。
pub fn mark_handled(texts: &[String], now_ms: TimestampMs) {
    if let Ok(mut g) = AUTO_STATE.lock() {
        g.last_fp = fingerprint(texts);
        g.last_ms = now_ms;
    }
}

/// ④ 金额窗口去重：近 [`DEDUP_WINDOW_MS`] 内是否已存在同金额（±slack）的
/// 自动记账（from=AUTO）未删明细（原 e.j 语义，对称 ±2 元按 WP-09 精化版）。
/// 查询失败按「无重复」放行——宁可重复，不漏记。
pub fn dup_in_window(
    conn: &Connection,
    book_id: i64,
    now_ms: TimestampMs,
    amount_cents: i64,
) -> bool {
    let repo = DetailRepo::new(conn);
    let list = match repo.list_by_range(book_id, now_ms - DEDUP_WINDOW_MS, now_ms + 1) {
        Ok(v) => v,
        Err(e) => {
            log::warn!("自动记账窗口去重查询失败，按无重复放行: {e}");
            return false;
        }
    };
    list.iter().any(|d| {
        d.from_src == source::AUTO
            && (d.amount_cents - amount_cents).abs() <= DEDUP_AMOUNT_SLACK_CENTS
    })
}

/// 草稿映射结果。
#[derive(Debug)]
pub enum MappedDraft {
    /// 映射完成，待入库（Detail 结构较大，装箱减小枚举体积）。
    Detail(Box<Detail>),
    /// 转账草稿目标账户映射不到 → 跳过（原 App 该类草稿必须有目标账户）。
    SkipTransfer,
}

/// 账户按名精确匹配（WP-09：无 find_by_name 则 list 后过滤）。
fn find_account_by_name(accounts: &[Account], name: &str) -> Option<i64> {
    accounts.iter().find(|a| a.name == name).map(|a| a.id)
}

/// 草稿 + 引擎映射提示 → [`Detail`]（from=AUTO）。
///
/// - 分类：`category_name` → [`CategoryRepo::find_category_by_name`]，找不到 → 无分类；
/// - 账户：`account_name` 按名精确匹配；找不到（含引擎未识别）→ 默认账本首个账户，
///   并在备注追加「请确认账户」（`lang` 决定提示文案语言）；
/// - 转账：目标账户按名匹配不到 → [`MappedDraft::SkipTransfer`]；
/// - 金额/时间/来源：草稿原值（from=AUTO），币种取默认人民币，汇率 ×1000。
pub fn map_draft(
    conn: &Connection,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<MappedDraft, StorageError> {
    let detail_type = match draft.kind {
        BillKind::Expense => detail_type::EXPENSE,
        BillKind::Income => detail_type::INCOME,
        BillKind::Transfer => detail_type::TRANSFER,
    };
    let accounts = AccountRepo::new(conn).list_by_book(seed::DEFAULT_BOOK_ID)?;
    // 转账：目标账户映射不到 → 跳过（不入库）
    let target_account_id = if draft.kind == BillKind::Transfer {
        match target_name.and_then(|n| find_account_by_name(&accounts, n)) {
            Some(id) => Some(id),
            None => return Ok(MappedDraft::SkipTransfer),
        }
    } else {
        None
    };
    // 分类按名；找不到 → 无分类（group/category 均空）
    let (group_id, category_id) = match category_name {
        Some(name) => {
            match CategoryRepo::new(conn).find_category_by_name(seed::DEFAULT_BOOK_ID, name)? {
                Some(c) => (Some(c.group_id), Some(c.id)),
                None => (None, None),
            }
        }
        None => (None, None),
    };
    // 账户按名；兜底默认账本首个账户 + 备注提示（提示文案随 lang）
    let confirm_hint = strings(lang).auto_remark_confirm_account;
    let mut need_confirm = false;
    let account_id = account_name
        .and_then(|n| find_account_by_name(&accounts, n))
        .or_else(|| {
            need_confirm = true;
            accounts.first().map(|a| a.id)
        });
    let remark = if need_confirm && draft.note.is_empty() {
        confirm_hint.to_string()
    } else if need_confirm {
        format!("{}；{confirm_hint}", draft.note)
    } else {
        draft.note.clone()
    };
    let detail = Detail {
        book_id: seed::DEFAULT_BOOK_ID,
        detail_type,
        from_src: source::AUTO,
        time_ms: draft.occurred_at,
        amount_cents: draft.amount,
        currency_id: seed::RMB_ID,
        currency_rate_x1000: 1000,
        group_id,
        category_id,
        account_id,
        target_account_id,
        // 空备注落 NULL（与 UI 手动记账一致）
        remark: (!remark.is_empty()).then_some(remark),
        last_update_ms: now_ms,
        ..Default::default()
    };
    Ok(MappedDraft::Detail(Box::new(detail)))
}

/// 入库结果。
#[derive(Debug)]
pub enum StoreResult {
    /// 已入库：新明细 id + 通知正文（「该账单已添加：分类 金额」）。
    Stored { detail_id: i64, notice: String },
    /// 窗口内重复（④），静默丢弃（原 e.j 语义：无通知）。
    Duplicate,
    /// 转账目标账户映射不到，跳过未入库；`reason` 为通知正文。
    SkippedTransfer { reason: String },
}

/// 通知正文：「{已添加文案}：{分类名} {金额元}」；无分类时省略分类段。
/// 文案语言随 `lang`（WP-10a：自 auto.rs 常量迁入 i18n.rs 双语键）。
fn notice_text(draft: &DraftBill, category_name: Option<&str>, lang: Lang) -> String {
    let amount = crate::amount::format_cents(draft.amount);
    let added = strings(lang).auto_notice_added;
    // 分隔符随语言：中文全角冒号（与迁移前文案逐字一致），英文半角冒号加空格
    let sep = if lang == Lang::Zh { "：" } else { ": " };
    match category_name {
        Some(c) if !c.is_empty() => format!("{added}{sep}{c} {amount}"),
        _ => format!("{added}{sep}{amount}"),
    }
}

/// 是否锁冲突（rusqlite Busy/Locked）——仅这类错误重试 1 次。
fn is_lock_conflict(e: &StorageError) -> bool {
    match e {
        StorageError::Db(rusqlite::Error::SqliteFailure(f, _)) => matches!(
            f.code,
            rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
        ),
        _ => false,
    }
}

/// 端到端入库：短连接打开 `db_path`（用完即关）→ ④窗口去重 → 草稿映射 →
/// 插入明细 → 相关账户余额重算。锁冲突重试 1 次（WP-09 §1）。
/// 通知/备注文案语言随 `lang`（服务线程经 JNI 探测，见 `jni_bridge::service_lang`）。
///
/// 注意：调用方在服务回调线程（已挂 JVM）调用；本函数不触碰 JNI。
pub fn store_draft(
    db_path: &Path,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    match store_once(
        db_path,
        draft,
        account_name,
        target_name,
        category_name,
        now_ms,
        lang,
    ) {
        Ok(v) => Ok(v),
        Err(e) if is_lock_conflict(&e) => {
            log::warn!("自动记账入库遇锁冲突，重试 1 次: {e}");
            store_once(
                db_path,
                draft,
                account_name,
                target_name,
                category_name,
                now_ms,
                lang,
            )
        }
        Err(e) => Err(e),
    }
}

/// 单次尝试：打开连接 → 去重④ → 映射 → 插入 → 余额重算（连接随作用域关闭）。
fn store_once(
    db_path: &Path,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    // 短连接：服务事件频率低，用完即关，规避 rusqlite Connection 跨线程（WP-09 §1）
    let conn = rstar_storage::open(db_path)?;
    // ④ 近 60s 同金额自动明细 → 重复
    if dup_in_window(&conn, seed::DEFAULT_BOOK_ID, now_ms, draft.amount) {
        return Ok(StoreResult::Duplicate);
    }
    match map_draft(
        &conn,
        draft,
        account_name,
        target_name,
        category_name,
        now_ms,
        lang,
    )? {
        MappedDraft::SkipTransfer => Ok(StoreResult::SkippedTransfer {
            reason: strings(lang).auto_notice_skip_transfer.to_string(),
        }),
        MappedDraft::Detail(detail) => {
            let detail_id = DetailRepo::new(&conn).insert(&detail)?;
            // 余额实时重算（转账双向）；失败仅记日志，不影响入库结果（与 UI 侧一致）
            let a_repo = rstar_storage::repo::AccountRepo::new(&conn);
            if let Some(a) = detail.account_id {
                if let Err(e) = a_repo.recalc_balance(a) {
                    log::error!("自动记账余额重算失败 account={a}: {e}");
                }
            }
            if let Some(t) = detail.target_account_id {
                if let Err(e) = a_repo.recalc_balance(t) {
                    log::error!("自动记账余额重算失败 target={t}: {e}");
                }
            }
            Ok(StoreResult::Stored {
                detail_id,
                notice: notice_text(draft, category_name, lang),
            })
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    /// 内存库 + 建账种子（默认账本/现金账户/168 分类）。
    fn seeded() -> Connection {
        let conn = rstar_storage::open_memory().unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        conn
    }

    /// 支出草稿（金额 2345 分）。
    fn expense_draft(note: &str) -> DraftBill {
        DraftBill {
            kind: BillKind::Expense,
            amount: 2345,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: 1_760_000_000_000,
            note: note.to_string(),
            source: "auto:test".into(),
        }
    }

    // —— 预检① own UI ——

    #[test]
    fn own_ui_is_skipped() {
        let own = v(&["小星记账", "该账单已添加"]);
        assert_eq!(precheck(&own, 0, None), Verdict::Skip);
        let own2 = v(&["x", "支出", "收入", "保存"]);
        assert_eq!(precheck(&own2, 0, None), Verdict::Skip);
    }

    // —— 预检② 忽略页（由引擎 parse() 内建拦截，端到端验证） ——

    #[test]
    fn ignored_page_yields_no_draft_via_engine() {
        // 云闪付主界面 activity 在引擎忽略清单内 → parse() 返回 Unknown、无草稿
        let t = v(&["首页", "账单", "我的"]);
        let out = rstar_autoparse::parse(rstar_autoparse::PageInput {
            package: "com.unionpay",
            activity: "com.unionpay.activity.UPActivityMain",
            texts: &t,
            now_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        });
        assert_eq!(out.page, rstar_autoparse::PageKind::Unknown);
        assert!(out.draft.is_none());
        // 支付宝首页 activity 同样拦截
        let out = rstar_autoparse::parse(rstar_autoparse::PageInput {
            package: "com.eg.android.AlipayGphone",
            activity: "com.alipay.mobile.quinox.LauncherActivity",
            texts: &t,
            now_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        });
        assert!(out.draft.is_none());
    }

    // —— 预检③ 同页指纹（60s 窗口） ——

    #[test]
    fn same_page_within_window_is_skipped() {
        let t = v(&["支付成功", "¥23.45", "完成"]);
        let fp = fingerprint(&t);
        let now = 1_760_000_000_000;
        // 同文本、窗口内 → 丢弃（同页停留产生的连续事件）
        assert_eq!(precheck(&t, now + 1_000, Some((&fp, now))), Verdict::Skip);
        // 前缀相似（≥0.5）也算同页：尾部文本变化不影响
        let t2 = v(&["支付成功", "¥23.45", "返回"]);
        assert_eq!(precheck(&t2, now + 2_000, Some((&fp, now))), Verdict::Skip);
    }

    #[test]
    fn same_page_outside_window_passes() {
        let t = v(&["支付成功", "¥23.45", "完成"]);
        let fp = fingerprint(&t);
        let now = 1_760_000_000_000;
        // 超过 60s 的相似页放行（窗口过期）
        assert_eq!(
            precheck(&t, now + DEDUP_WINDOW_MS, Some((&fp, now))),
            Verdict::Proceed
        );
        // 时钟回拨（now < last_ms）放行
        assert_eq!(precheck(&t, now - 1, Some((&fp, now))), Verdict::Proceed);
    }

    #[test]
    fn different_page_passes() {
        let now = 1_760_000_000_000;
        let last_fp = fingerprint(&v(&["账单详情", "订单编号", "1"]));
        let t = v(&["支付成功", "¥10.00", "完成"]);
        assert_eq!(
            precheck(&t, now, Some((&last_fp, now - 100))),
            Verdict::Proceed
        );
        // 无历史（空指纹）放行
        assert_eq!(precheck(&t, now, None), Verdict::Proceed);
    }

    #[test]
    fn state_roundtrip() {
        let t = v(&["支付成功", "¥9.90", "完成"]);
        mark_handled(&t, 123_456);
        let (fp, ms) = snapshot_state();
        assert_eq!(fp, fingerprint(&t));
        assert_eq!(ms, 123_456);
    }

    // —— ④ 金额窗口去重（查库） ——

    #[test]
    fn dup_in_window_detects_recent_auto_bill() {
        let conn = seeded();
        let draft = expense_draft("午餐");
        let mapped = match map_draft(&conn, &draft, Some("现金"), None, Some("午餐"), 0, Lang::Zh)
            .unwrap()
        {
            MappedDraft::Detail(d) => *d,
            other => panic!("应为 Detail，实际 {other:?}"),
        };
        DetailRepo::new(&conn).insert(&mapped).unwrap();
        let now = draft.occurred_at;
        // 同金额（±200 分内）→ 重复
        assert!(dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + 5_000,
            2345
        ));
        assert!(dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + 5_000,
            2445
        )); // +1.00 元
            // 超出 slack → 不算重复
        assert!(!dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + 5_000,
            3000
        ));
        // 超过 60s 窗口 → 不算重复
        assert!(!dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + DEDUP_WINDOW_MS + 1,
            2345
        ));
        // 手动明细（from=0）不算重复：换个金额插入一条手动单再验证同金额自动判定不受影响
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                 currency_id, currency_rate_x1000, last_update_ms, deleted)
             VALUES (1, 0, 0, ?1, 8888, 0, 1000, ?1, 0)",
            rusqlite::params![now],
        )
        .unwrap();
        assert!(!dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + 1_000,
            8888
        ));
    }

    // —— 映射（分类/账户按名 → id） ——

    #[test]
    fn map_draft_resolves_category_and_account() {
        let conn = seeded();
        let draft = expense_draft("测试超市");
        let mapped =
            map_draft(&conn, &draft, Some("现金"), None, Some("早餐"), 5, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.detail_type, detail_type::EXPENSE);
        assert_eq!(d.from_src, source::AUTO);
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        assert!(d.category_id.is_some());
        assert!(d.group_id.is_some());
        assert_eq!(d.time_ms, draft.occurred_at);
        assert_eq!(d.amount_cents, 2345);
        assert_eq!(d.currency_rate_x1000, 1000);
        assert_eq!(d.remark.as_deref(), Some("测试超市"));
    }

    #[test]
    fn map_draft_unknown_category_yields_none() {
        let conn = seeded();
        let draft = expense_draft("未知商户");
        let mapped = map_draft(
            &conn,
            &draft,
            Some("现金"),
            None,
            Some("不存在的分类"),
            0,
            Lang::Zh,
        )
        .unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert!(d.category_id.is_none());
        assert!(d.group_id.is_none());
    }

    #[test]
    fn map_draft_unknown_account_falls_back_with_remark() {
        let conn = seeded();
        let draft = expense_draft("测试超市");
        let hint = strings(Lang::Zh).auto_remark_confirm_account;
        // 账户名匹配不到 → 默认账本首个账户 + 备注追加提示
        let mapped = map_draft(&conn, &draft, Some("不存在的卡"), None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        let expect_remark = format!("测试超市；{hint}");
        assert_eq!(d.remark.as_deref(), Some(expect_remark.as_str()));
        // 引擎未识别账户（None）同样兜底 + 提示
        let mapped = map_draft(&conn, &draft, None, None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        let expect_remark = format!("测试超市；{hint}");
        assert_eq!(d.remark.as_deref(), Some(expect_remark.as_str()));
    }

    #[test]
    fn map_draft_fallback_remark_on_empty_note() {
        let conn = seeded();
        let draft = expense_draft("");
        let mapped = map_draft(&conn, &draft, None, None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        // 草稿备注为空时提示独占备注字段
        assert_eq!(
            d.remark.as_deref(),
            Some(strings(Lang::Zh).auto_remark_confirm_account)
        );
    }

    #[test]
    fn map_draft_transfer_without_target_skips() {
        let conn = seeded();
        let draft = DraftBill {
            kind: BillKind::Transfer,
            amount: 10_000,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: 0,
            note: "转账给老王".into(),
            source: "auto:test".into(),
        };
        // 目标账户映射不到 → 跳过（不入库）
        let mapped = map_draft(
            &conn,
            &draft,
            Some("现金"),
            Some("不存在银行"),
            None,
            0,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(mapped, MappedDraft::SkipTransfer));
        // 目标账户匹配到 → 入库，target_account_id 正确
        let mapped =
            map_draft(&conn, &draft, Some("现金"), Some("现金"), None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("目标账户存在时不应跳过");
        };
        assert_eq!(d.detail_type, detail_type::TRANSFER);
        assert_eq!(d.target_account_id, Some(seed::DEFAULT_ACCOUNT_ID));
    }

    // —— 端到端 store_draft（短连接 + 重试语义走真实文件库） ——

    fn temp_db(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!("rstar_auto_{}_{}.db", tag, std::process::id()));
        let _ = std::fs::remove_file(&p);
        // 预置建账种子（真实运行时由 UI 首启写入；store_draft 内的 open 不做种子）
        let conn = rstar_storage::open(&p).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        p
    }

    #[test]
    fn store_draft_end_to_end_and_duplicate() {
        let db = temp_db("e2e");
        let draft = expense_draft("测试奶茶店");
        let now = draft.occurred_at;
        let expect_notice = format!("{}：午餐 23.45", strings(Lang::Zh).auto_notice_added);
        // 首次：入库成功，通知文本带分类与金额（中文）
        let r = store_draft(&db, &draft, Some("现金"), None, Some("午餐"), now, Lang::Zh).unwrap();
        let StoreResult::Stored { detail_id, notice } = r else {
            panic!("首次入库应为 Stored");
        };
        assert!(detail_id > 0);
        assert_eq!(notice, expect_notice);
        // 同金额再来一笔（60s 内）→ ④ 判重复，静默丢弃
        let r = store_draft(
            &db,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Duplicate));
        // 恰好 60s 边界仍判重（窗口为半开区间 [now-60s, now)，起点含端点）
        let r = store_draft(
            &db,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + DEDUP_WINDOW_MS,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Duplicate));
        // 窗口外同金额 → 再次入库成功
        let r = store_draft(
            &db,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + DEDUP_WINDOW_MS + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Stored { .. }));
        // 余额已被重算（现金 -23.45×2）
        let a = rstar_storage::repo::AccountRepo::new(&rstar_storage::open(&db).unwrap())
            .get(seed::DEFAULT_ACCOUNT_ID)
            .unwrap();
        assert_eq!(a.balance_cents, -4690);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn store_draft_transfer_skip_notifies() {
        let db = temp_db("transfer");
        let draft = DraftBill {
            kind: BillKind::Transfer,
            amount: 5_000,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: 0,
            note: "提现".into(),
            source: "auto:test".into(),
        };
        let r = store_draft(
            &db,
            &draft,
            Some("现金"),
            Some("不存在银行"),
            None,
            0,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::SkippedTransfer { reason } = r else {
            panic!("目标账户缺失应为 SkippedTransfer");
        };
        assert_eq!(reason, strings(Lang::Zh).auto_notice_skip_transfer);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn store_draft_notice_follows_lang() {
        // i18n 迁移（WP-10a）：lang=En 时通知正文为英文
        let db = temp_db("lang");
        let draft = expense_draft("测试便利店");
        let r = store_draft(&db, &draft, Some("现金"), None, Some("午餐"), 0, Lang::En).unwrap();
        let StoreResult::Stored { notice, .. } = r else {
            panic!("入库应为 Stored");
        };
        assert_eq!(
            notice,
            format!("{}: 午餐 23.45", strings(Lang::En).auto_notice_added)
        );
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn notice_text_formats_amount() {
        let d = expense_draft("n");
        assert_eq!(
            notice_text(&d, Some("早餐"), Lang::Zh),
            "该账单已添加：早餐 23.45"
        );
        assert_eq!(notice_text(&d, None, Lang::Zh), "该账单已添加：23.45");
        assert_eq!(notice_text(&d, Some(""), Lang::Zh), "该账单已添加：23.45");
        // 英文分隔符为半角冒号加空格
        assert_eq!(notice_text(&d, None, Lang::En), "Entry added: 23.45");
    }
}
