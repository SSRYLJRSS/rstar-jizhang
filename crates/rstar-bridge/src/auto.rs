//! 自动记账服务接线（WP-14 自 `rstar-android/src/auto.rs` 迁入，逐函数对齐）。
//!
//! 本模块是纯逻辑层：不依赖 JNI，可在宿主端编译并单测。
//! JNI 侧（[`crate::auto_jni`]，仅安卓目标编译）在无障碍服务回调线程调用本模块，
//! 完成端到端链路：页面文本 → 解析 → 去重 → 入库 → 通知。
//!
//! 判重四件（对应原 App AutoService/e.j 语义，见 docs/research/app-autoparser.md §1）：
//! ① 自我保护 [`is_own_ui`]；② 忽略页（由引擎 `parse()` 内建拦截，见 [`precheck`] 注）；
//! ③ 解析前不按同页相似度丢弃：解析后按完整事件键去重（避免金额相近的真实两笔被吞）；
//! ④ 近 [`DEDUP_WINDOW_MS`] 内已入库 from=AUTO 且同金额（±slack）明细 → 丢弃（查库）。
//!
//! 迁移说明：本文件与旧 `rstar-android/src/auto.rs` 逻辑逐函数一致，仅两处差异——
//! ① 金额格式化改用本 crate 内的 [`format_cents`]（旧为 `crate::amount::format_cents`，
//! 输出逐字相同）；② 模块路径自 `crate::auto` 变为 `crate::auto`（crate 根变化）。
//! 旧文件按工作包红线保持原样不动。

use std::path::Path;
use std::sync::Mutex;

use rstar_autoparse::{fingerprint, is_own_ui, DEDUP_AMOUNT_SLACK_CENTS, DEDUP_WINDOW_MS};
use rstar_core::i18n::{strings, Lang};
use rstar_core::{detail_type, source, BillKind, DraftBill, TimestampMs};
use rstar_storage::repo::{
    Account, AccountRepo, BookRepo, CategoryMatch, CategoryRepo, ConfigRepo, Detail, DetailRepo,
};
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

/// 配置键：自动记账总开关（`"1"` 开；空/其它 = 关；WP-23a）。
pub const CONFIG_AUTO_ENABLED: &str = "auto_bookkeeping";
/// 配置键：入库后是否发系统通知（空 = 开，`"0"` = 关）。
pub const CONFIG_AUTO_NOTIFY: &str = "auto_notify";
/// 配置键：自动记账写入的目标账本 id（空 = 当前账本）。
pub const CONFIG_AUTO_BOOK: &str = "auto_book_id";
/// 配置键：未识别到账户时的默认账户 id（空 = 按名称匹配，再兜底首个账户）。
pub const CONFIG_AUTO_ACCOUNT: &str = "auto_default_account";
/// 配置键：落库策略（`"save"` = 识别即入库；空/其它 = 先进草稿待确认；WP-23a2）。
pub const CONFIG_AUTO_MODE: &str = "auto_mode";
/// 配置键：被禁用的应用 key 列表（逗号分隔，见 [`AUTO_APPS`]）。
pub const CONFIG_AUTO_DISABLED_APPS: &str = "auto_disabled_apps";

/// 当前账本配置键（与 `api::CONFIG_CURRENT_BOOK` 同键；此处独立常量避免跨模块耦合）。
const CONFIG_CURRENT_BOOK: &str = "current_book_id";

/// 内置支持应用：`(应用 key, 包名列表)`。
///
/// 包名以 `.` 结尾表示前缀族（如抖音 `com.ss.android.ugc.*`、美团 `com.sankuai.*`）；
/// key 是稳定的持久化标识，显示名由 Dart 经 l10n 解析（禁止在 Rust 侧写用户文案）。
pub const AUTO_APPS: &[(&str, &[&str])] = &[
    ("alipay", &["com.eg.android.AlipayGphone"]),
    ("wechat", &["com.tencent.mm"]),
    ("unionpay", &["com.unionpay"]),
    (
        "jd",
        &["com.jingdong.app.mall", "com.jd.jrapp", "com.jd.waimai"],
    ),
    ("taobao", &["com.taobao.taobao", "com.tmall.wireless"]),
    ("meituan", &["com.sankuai.", "com.dianping.v1"]),
    ("douyin", &["com.ss.android.ugc."]),
    ("pdd", &["com.xunmeng.pinduoduo"]),
    ("dcep", &["cn.gov.pbc.dcep"]),
    ("mybank", &["com.mybank.android.phone"]),
];

/// 包名 → 内置应用 key（未收录 → None；前缀族按起点匹配）。
pub fn app_key_for_pkg(pkg: &str) -> Option<&'static str> {
    AUTO_APPS.iter().find_map(|(key, pkgs)| {
        let hit = pkgs.iter().any(|p| {
            if p.ends_with('.') {
                // 前缀族（包名以点结尾）：必须连点一起匹配，避免 `…ugc2` 误命中
                pkg.starts_with(*p)
            } else {
                pkg == *p
            }
        });
        hit.then_some(*key)
    })
}

/// 自动记账运行配置（从 `configs` 表读出；WP-23a）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoConfig {
    /// 总开关
    pub enabled: bool,
    /// 入库后是否发系统通知
    pub notify: bool,
    /// 目标账本
    pub book_id: i64,
    /// 默认账户（0 = 未设置）
    pub default_account_id: i64,
    /// 被禁用的应用 key
    pub disabled_apps: Vec<String>,
    /// 是否「先进草稿待确认」（`auto_mode != "save"`）
    pub draft_mode: bool,
}

impl AutoConfig {
    /// 默认配置（关闭；仅供测试与兜底）。
    pub fn off() -> Self {
        AutoConfig {
            enabled: false,
            notify: true,
            book_id: seed::DEFAULT_BOOK_ID,
            default_account_id: 0,
            disabled_apps: Vec::new(),
            draft_mode: false,
        }
    }

    /// 该包名是否被应用开关禁用（未收录的包名不受开关约束）。
    pub fn app_disabled(&self, pkg: &str) -> bool {
        app_key_for_pkg(pkg).is_some_and(|key| self.disabled_apps.iter().any(|k| k == key))
    }
}

/// 从 `configs` 表读取自动记账配置（键见本模块常量）。
///
/// 账号/账本读失败一律回退默认值（宁可不出账单，也不写错账本）。
pub fn auto_config(conn: &Connection) -> Result<AutoConfig, StorageError> {
    let repo = rstar_storage::repo::ConfigRepo::new(conn);
    let enabled = repo.get(CONFIG_AUTO_ENABLED)?.as_deref() == Some("1");
    let notify = repo.get(CONFIG_AUTO_NOTIFY)?.as_deref() != Some("0");
    let book_id = match repo.get_i64(CONFIG_AUTO_BOOK)? {
        Some(v) if v > 0 => v,
        _ => match repo.get_i64(CONFIG_CURRENT_BOOK)? {
            Some(v) if v > 0 => v,
            _ => seed::DEFAULT_BOOK_ID,
        },
    };
    let default_account_id = repo.get_i64(CONFIG_AUTO_ACCOUNT)?.unwrap_or(0).max(0);
    let draft_mode = repo.get(CONFIG_AUTO_MODE)?.as_deref() != Some("save");
    let disabled_apps = repo
        .get(CONFIG_AUTO_DISABLED_APPS)?
        .map(|s| {
            s.split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    Ok(AutoConfig {
        enabled,
        notify,
        book_id,
        default_account_id,
        disabled_apps,
        draft_mode,
    })
}

/// 草稿映射目标（账本 + 默认账户；WP-23a）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AutoTarget {
    /// 写入账本
    pub book_id: i64,
    /// 默认账户 id（0 = 未设置）
    pub default_account_id: i64,
}

impl Default for AutoTarget {
    fn default() -> Self {
        AutoTarget {
            book_id: seed::DEFAULT_BOOK_ID,
            default_account_id: 0,
        }
    }
}

/// 事件预检结论。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// 继续走解析与入库链路。
    Proceed,
    /// 直接丢弃（own UI / 忽略页 / 窗口内同页相似）。
    Skip,
}

/// 预检①（纯函数）：
/// ① [`is_own_ui`] 自我保护；
/// ③ 不再在解析前按「同页指纹」丢弃：解析前拿不到金额与交易身份，金额末位
/// 变化（23.45 → 23.46）会被误判为同页而漏记真实交易（N01）。去重改在解析后
/// 按完整事件键（包名+页面+金额/身份）进行，见 `store_once` 的 `claim_event`。
///
/// 注（偏差，见工作包报告）：②忽略页拦截在引擎 `parse()` 内建——未识别页在
/// 解析后草稿为 None，效果等价。
pub fn precheck(
    texts: &[String],
    _now_ms: TimestampMs,
    _last: Option<(&str, TimestampMs)>,
) -> Verdict {
    if is_own_ui(texts) {
        return Verdict::Skip;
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

/// 草稿 + 引擎映射提示 → [`Detail`]（from=AUTO）——默认目标（默认账本、无默认账户）。
///
/// 生产链路请用 [`map_draft_with`]（带配置的目标账本/默认账户）；此函数保留给旧测试与
/// 「无配置」场景，行为与 WP-14 完全一致。
pub fn map_draft(
    conn: &Connection,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<MappedDraft, StorageError> {
    map_draft_with(
        conn,
        draft,
        account_name,
        target_name,
        category_name,
        now_ms,
        lang,
        AutoTarget::default(),
    )
}

/// 草稿 + 引擎映射提示 + 目标配置 → [`Detail`]（from=AUTO）。
///
/// - 分类：`category_name` → [`CategoryRepo::find_category_by_name`]，找不到 → 无分类；
/// - 账户：`account_name` 按名精确匹配；匹配不到时优先 `target.default_account_id`
///   （须存在于目标账本），否则取目标账本首个账户并在备注追加「请确认账户」；
/// - 转账：目标账户按名匹配不到 → [`MappedDraft::SkipTransfer`]；
/// - 金额/时间/来源：草稿原值（from=AUTO），币种取默认人民币，汇率 ×1000。
#[allow(clippy::too_many_arguments)]
pub fn map_draft_with(
    conn: &Connection,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
    target: AutoTarget,
) -> Result<MappedDraft, StorageError> {
    let detail_type = match draft.kind {
        BillKind::Expense => detail_type::EXPENSE,
        BillKind::Income => detail_type::INCOME,
        BillKind::Transfer => detail_type::TRANSFER,
    };
    let accounts = AccountRepo::new(conn).list_by_book(target.book_id)?;
    // 转账：目标账户映射不到 → 跳过（不入库）
    let target_account_id = if draft.kind == BillKind::Transfer {
        match target_name.and_then(|n| find_account_by_name(&accounts, n)) {
            Some(id) => Some(id),
            None => return Ok(MappedDraft::SkipTransfer),
        }
    } else {
        None
    };
    // 分类按名；必须限定 detail_type，歧义（同名跨组）不取第一条，留空待用户确认
    let (group_id, category_id) = match category_name {
        Some(name) => match CategoryRepo::new(conn).resolve_category(
            target.book_id,
            detail_type,
            name,
            None,
        )? {
            CategoryMatch::One(c) => (Some(c.group_id), Some(c.id)),
            _ => (None, None),
        },
        None => (None, None),
    };
    // 账户按名；兜底顺序：配置的默认账户 → 目标账本首个账户（并提示确认，提示文案随 lang）
    let confirm_hint = strings(lang).auto_remark_confirm_account;
    let mut need_confirm = false;
    let configured_default = (target.default_account_id > 0)
        .then(|| accounts.iter().find(|a| a.id == target.default_account_id))
        .flatten()
        .map(|a| a.id);
    let account_id = account_name
        .and_then(|n| find_account_by_name(&accounts, n))
        .or_else(|| {
            configured_default.or_else(|| {
                need_confirm = true;
                accounts.first().map(|a| a.id)
            })
        });
    let remark = if need_confirm && draft.note.is_empty() {
        confirm_hint.to_string()
    } else if need_confirm {
        format!("{}；{confirm_hint}", draft.note)
    } else {
        draft.note.clone()
    };
    let detail = Detail {
        book_id: target.book_id,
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
    /// 自动记账总开关关闭 / 该应用被禁用（WP-23a）：静默丢弃，不写库不通知。
    Disabled,
    /// 已存为待确认草稿（WP-23a2 「默认进草稿」模式）：调用方弹悬浮窗确认。
    Drafted { draft_id: i64 },
}

/// 分金额文本（与旧 `rstar-android/src/amount.rs::format_cents` 输出逐字一致）。
fn format_cents(cents: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let int_part = abs / 100;
    let frac = abs % 100;
    if neg {
        format!("-{int_part}.{frac:02}")
    } else {
        format!("{int_part}.{frac:02}")
    }
}

/// 通知正文：「{已添加文案}：{分类名} {金额元}」；无分类时省略分类段。
/// 文案语言随 `lang`（WP-10a：自 auto.rs 常量迁入 i18n.rs 双语键）。
fn notice_text(draft: &DraftBill, category_name: Option<&str>, lang: Lang) -> String {
    let amount = format_cents(draft.amount);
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

/// 端到端入库：短连接打开 `db_path`（用完即关）→ 配置门控（WP-23a）→ ④窗口去重 →
/// 草稿映射 → 插入明细 → 相关账户余额重算。锁冲突重试 1 次（WP-09 §1）。
/// 通知/备注文案语言随 `lang`（服务线程经 JNI 探测，见 `auto_jni::service_lang`）。
///
/// `package` 为来源包名（应用开关按 key 匹配；空串 = 不做应用级拦截，供测试/兜底）。
/// `page_fp` 为本次页面文本指纹（`rstar_autoparse::fingerprint`）：持久去重用它区分
/// 「同一页面重复事件」与「两笔内容不同的真实交易」；空串 = 退回按事件时间计数（测试/兜底）。
///
/// 注意：调用方在服务回调线程（已挂 JVM）调用；本函数不触碰 JNI。
#[allow(clippy::too_many_arguments)]
pub fn store_draft(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    match store_once(
        db_path,
        package,
        page_fp,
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
                package,
                page_fp,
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

/// 持久事件去重 key 前缀（RP-21；configs KV，带 TTL 清理）。
const EVENT_PREFIX: &str = "auto_event:";
/// 已确认草稿 → 明细 id 的持久映射（RP-21：并发/重复确认幂等）。
const CONFIRMED_PREFIX: &str = "auto_confirmed:";
/// 草稿确认占位 key（唯一约束用于抢占，失败回滚后可重试）。
const CLAIM_PREFIX: &str = "auto_claim:";
/// 事件记录保留期（7 天；大于支付页重复出现的最长时间）。
const EVENT_TTL_MS: i64 = 7 * 24 * 3_600_000;

/// 完整事件键：包名 + 类型 + 页面身份 + 金额 + 备注。
///
/// 没有可靠交易号时，「同一事件」由**页面文本指纹**证明：同一支付页的重复事件
/// （内容变化、App 重启后重放）指纹一致 → 去重；两笔真实交易即使金额/备注相同，
/// 单号、时间等文本不同 → 指纹不同，都会保留（RP-21）。
///
/// 生产路径的 `draft.occurred_at` 是「事件到达时刻」，每次事件都不同，不能入键
/// （否则持久去重永远失效）；只有调用方拿不到文本（`page_fp` 为空）时才退回旧口径。
fn event_key(package: &str, page_fp: &str, draft: &DraftBill) -> String {
    let note = draft
        .note
        .chars()
        .map(|c| {
            if c == '\n' || c == '\r' || c == '|' {
                ' '
            } else {
                c
            }
        })
        .collect::<String>();
    let identity = if page_fp.is_empty() {
        draft.occurred_at.to_string()
    } else {
        // 指数字节可能很长（最多 80 个节点），入 configs 键前压成 64 位
        format!("{:016x}", fnv1a64(page_fp))
    };
    format!(
        "{EVENT_PREFIX}{package}|{}|{identity}|{}|{}",
        bill_kind_code(draft.kind),
        draft.amount,
        note
    )
}

/// FNV-1a 64 位（确定性、无依赖）：仅用于把页面指纹压成短键，不用于安全场景。
fn fnv1a64(s: &str) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in s.as_bytes() {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// 抢占事件 key（唯一约束）：true = 本次首次处理，false = 已处理过。
fn claim_event(conn: &Connection, key: &str, value: &str) -> Result<bool, StorageError> {
    match conn.execute(
        "INSERT INTO configs(key, value) VALUES (?1, ?2)",
        [key, value],
    ) {
        Ok(_) => Ok(true),
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            Ok(false)
        }
        Err(e) => Err(e.into()),
    }
}

/// 清理过期事件/确认记录（避免 configs 无限增长）。
fn prune_auto_events(conn: &Connection, now_ms: i64) -> Result<(), StorageError> {
    let repo = ConfigRepo::new(conn);
    for prefix in [EVENT_PREFIX, CONFIRMED_PREFIX, CLAIM_PREFIX] {
        for (key, value) in repo.list_prefix(prefix)? {
            let ts = value
                .split(':')
                .next()
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(0);
            if now_ms.saturating_sub(ts) > EVENT_TTL_MS {
                repo.delete(&key)?;
            }
        }
    }
    Ok(())
}

/// 单次尝试：打开连接 → 门控 → 持久事件去重 → 映射 → 插入 → 余额重算（连接随作用域关闭）。
#[allow(clippy::too_many_arguments)]
fn store_once(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    // 短连接：服务事件频率低，用完即关，规避 rusqlite Connection 跨线程（WP-09 §1）
    // 先收敛可能中断的普通恢复，避免在缺主文件时把它当空库。
    rstar_storage::backup::recover_pending_db_swap(db_path)?;
    let conn = rstar_storage::open(db_path)?;
    // WP-23a 门控：总开关关闭 / 该应用被禁用 → 静默丢弃（不写库、不通知）
    let cfg = auto_config(&conn)?;
    if !cfg.enabled || (!package.is_empty() && cfg.app_disabled(package)) {
        return Ok(StoreResult::Disabled);
    }
    prune_auto_events(&conn, now_ms)?;
    let target = AutoTarget {
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
    };
    // RP-21：只按完整事件键去重；不再按「金额相近」静默丢弃真实交易。
    let tx = conn.unchecked_transaction()?;
    let key = event_key(package, page_fp, draft);
    if !claim_event(&tx, &key, &format!("{now_ms}:pending"))? {
        return Ok(StoreResult::Duplicate);
    }
    // WP-23a2：默认「进草稿待确认」——不直接入库，交给悬浮窗/草稿箱确认
    let mode = ConfigRepo::new(&tx).get(CONFIG_AUTO_MODE)?;
    if mode.as_deref() != Some("save") {
        let draft_id = save_draft(
            &tx,
            &AutoDraft {
                id: 0,
                pkg: package.to_string(),
                kind: bill_kind_code(draft.kind),
                amount_cents: draft.amount,
                time_ms: draft.occurred_at,
                account_name: account_name.unwrap_or_default().to_string(),
                target_name: target_name.unwrap_or_default().to_string(),
                category_name: category_name.unwrap_or_default().to_string(),
                note: draft.note.clone(),
                created_ms: now_ms,
            },
        )?;
        ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:draft:{draft_id}"))?;
        tx.commit()?;
        return Ok(StoreResult::Drafted { draft_id });
    }
    let mapped = map_draft_with(
        &tx,
        draft,
        account_name,
        target_name,
        category_name,
        now_ms,
        lang,
        target,
    )?;
    let result = match mapped {
        MappedDraft::SkipTransfer => {
            ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:skipped"))?;
            StoreResult::SkippedTransfer {
                // 通知关闭时空串 = 调用方不发通知（WP-23a）
                reason: if cfg.notify {
                    strings(lang).auto_notice_skip_transfer.to_string()
                } else {
                    String::new()
                },
            }
        }
        MappedDraft::Detail(detail) => {
            let detail_id = DetailRepo::new(&tx).insert(&detail)?;
            let a_repo = AccountRepo::new(&tx);
            if let Some(a) = detail.account_id {
                a_repo.recalc_balance(a)?;
            }
            if let Some(t) = detail.target_account_id {
                a_repo.recalc_balance(t)?;
            }
            ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:detail:{detail_id}"))?;
            StoreResult::Stored {
                detail_id,
                // 通知关闭时空串 = 调用方不发通知（WP-23a）
                notice: if cfg.notify {
                    notice_text(draft, category_name, lang)
                } else {
                    String::new()
                },
            }
        }
    };
    tx.commit()?;
    Ok(result)
}

// ===== WP-23a2 待确认草稿 + 悬浮窗数据 =====

/// 草稿在 `configs` 表中的 key 前缀（草稿少，走 KV 不建表；见 WP-23a2 报告）。
const DRAFT_PREFIX: &str = "auto_draft:";
/// 草稿字段分隔符（U+001F，用户文本不可能出现；写入前再兜底净化）。
const DRAFT_SEP: char = '\u{1f}';

/// [`BillKind`] → 草稿/面板用的整型编码（0 支出 / 1 收入 / 2 转账）。
pub fn bill_kind_code(kind: BillKind) -> i32 {
    match kind {
        BillKind::Expense => 0,
        BillKind::Income => 1,
        BillKind::Transfer => 2,
    }
}

/// 待确认草稿（识别结果，未入库）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoDraft {
    /// 草稿 id（= 创建毫秒，冲突时 +1）
    pub id: i64,
    /// 来源包名
    pub pkg: String,
    /// 0 支出 / 1 收入 / 2 转账
    pub kind: i32,
    /// 金额（分，正数）
    pub amount_cents: i64,
    /// 交易时间（毫秒 UTC）
    pub time_ms: TimestampMs,
    /// 引擎识别的账户名（可能为空）
    pub account_name: String,
    /// 引擎识别的转入账户名（仅转账）
    pub target_name: String,
    /// 引擎识别的分类名（可能为空）
    pub category_name: String,
    /// 引擎识别的备注/摘要
    pub note: String,
    /// 草稿创建时间
    pub created_ms: TimestampMs,
}

/// 净化字段（去掉分隔符与换行，避免破坏编码）。
fn clean_field(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c == DRAFT_SEP || c == '\n' || c == '\r' {
                ' '
            } else {
                c
            }
        })
        .collect()
}

impl AutoDraft {
    /// 编码为 `configs` 的 value（10 段，`\u{1f}` 分隔）。
    pub fn encode(&self) -> String {
        [
            self.id.to_string(),
            self.kind.to_string(),
            self.amount_cents.to_string(),
            self.time_ms.to_string(),
            self.created_ms.to_string(),
            clean_field(&self.pkg),
            clean_field(&self.account_name),
            clean_field(&self.target_name),
            clean_field(&self.category_name),
            clean_field(&self.note),
        ]
        .join(&DRAFT_SEP.to_string())
    }

    /// 从 `configs` 的 value 解码（段数不符/数字非法 → None）。
    pub fn decode(raw: &str) -> Option<AutoDraft> {
        let parts: Vec<&str> = raw.split(DRAFT_SEP).collect();
        if parts.len() != 10 {
            return None;
        }
        Some(AutoDraft {
            id: parts[0].parse().ok()?,
            kind: parts[1].parse().ok()?,
            amount_cents: parts[2].parse().ok()?,
            time_ms: parts[3].parse().ok()?,
            created_ms: parts[4].parse().ok()?,
            pkg: parts[5].to_string(),
            account_name: parts[6].to_string(),
            target_name: parts[7].to_string(),
            category_name: parts[8].to_string(),
            note: parts[9].to_string(),
        })
    }
}

/// 保存草稿（`id <= 0` 时按 `created_ms` 生成，冲突 +1），返回草稿 id。
pub fn save_draft(conn: &Connection, draft: &AutoDraft) -> Result<i64, StorageError> {
    let repo = ConfigRepo::new(conn);
    let mut id = if draft.id > 0 {
        draft.id
    } else {
        draft.created_ms.max(1)
    };
    while repo.get(&format!("{DRAFT_PREFIX}{id}"))?.is_some() {
        id += 1;
    }
    let mut d = draft.clone();
    d.id = id;
    repo.set(&format!("{DRAFT_PREFIX}{id}"), &d.encode())?;
    Ok(id)
}

/// 列出草稿（按创建时间倒序）。
pub fn list_drafts(conn: &Connection) -> Result<Vec<AutoDraft>, StorageError> {
    let mut list: Vec<AutoDraft> = ConfigRepo::new(conn)
        .list_prefix(DRAFT_PREFIX)?
        .into_iter()
        .filter_map(|(_, v)| AutoDraft::decode(&v))
        .collect();
    list.sort_by(|a, b| b.created_ms.cmp(&a.created_ms).then(b.id.cmp(&a.id)));
    Ok(list)
}

/// 按 id 取草稿。
pub fn get_draft(conn: &Connection, id: i64) -> Result<Option<AutoDraft>, StorageError> {
    Ok(ConfigRepo::new(conn)
        .get(&format!("{DRAFT_PREFIX}{id}"))?
        .and_then(|v| AutoDraft::decode(&v)))
}

/// 删除草稿（取消/已确认后调用）。
pub fn delete_draft(conn: &Connection, id: i64) -> Result<(), StorageError> {
    ConfigRepo::new(conn).delete(&format!("{DRAFT_PREFIX}{id}"))
}

/// 账户解析：名称精确匹配 → 配置默认账户（须存在）→ 账本首个账户。
fn resolve_account(accounts: &[Account], name: &str, default_account_id: i64) -> Option<i64> {
    if !name.is_empty() {
        if let Some(id) = find_account_by_name(accounts, name) {
            return Some(id);
        }
    }
    if default_account_id > 0 {
        if let Some(a) = accounts.iter().find(|a| a.id == default_account_id) {
            return Some(a.id);
        }
    }
    accounts.first().map(|a| a.id)
}

/// 确认草稿入库（悬浮窗「保存」/ 草稿箱「保存」）。
///
/// - `kind` 用户可在面板切换（0/1/2），`amount_cents` 为面板上的最新金额；
/// - `category_id` / `account_id` / `target_account_id` 为面板选择（0 = 未选，按草稿/默认兜底）；
/// - 成功后删除草稿并重算账户余额；返回通知文案（通知关闭时为空串）。
#[allow(clippy::too_many_arguments)]
pub fn confirm_draft(
    db_path: &Path,
    draft_id: i64,
    kind: i32,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: &str,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    rstar_storage::backup::recover_pending_db_swap(db_path)?;
    let conn = rstar_storage::open(db_path)?;
    confirm_draft_on(
        &conn,
        draft_id,
        kind,
        amount_cents,
        category_id,
        account_id,
        target_account_id,
        remark,
        now_ms,
        lang,
    )
}

/// 连接级 [`confirm_draft`]（bridge 全局连接直接用）。
#[allow(clippy::too_many_arguments)]
pub fn confirm_draft_on(
    conn: &Connection,
    draft_id: i64,
    kind: i32,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: &str,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    if !(0..=2).contains(&kind) {
        return Err(StorageError::Invalid(format!("非法账单类型: {kind}")));
    }
    let cfg = auto_config(conn)?;
    // RP-04 止血：非人民币账本只读，自动记账确认同样禁止写入。
    let currency: i64 = conn.query_row(
        "SELECT currency_id FROM books WHERE id = ?1",
        [cfg.book_id],
        |r| r.get(0),
    )?;
    if currency != seed::RMB_ID {
        return Err(StorageError::Invalid(
            "该账本使用非人民币币种：当前版本仅支持人民币账本，已禁止写入（只读保护）".into(),
        ));
    }
    let confirmed_key = format!("{CONFIRMED_PREFIX}{draft_id}");
    // RP-21：重复/并发确认幂等返回第一次的明细 id。
    if let Some(id) = confirmed_detail(conn, &confirmed_key)? {
        return Ok(StoreResult::Stored {
            detail_id: id,
            notice: String::new(),
        });
    }
    let tx = conn.unchecked_transaction()?;
    if let Some(id) = confirmed_detail(&tx, &confirmed_key)? {
        return Ok(StoreResult::Stored {
            detail_id: id,
            notice: String::new(),
        });
    }
    // 抢占草稿：唯一约束保证两个连接只有一个能继续插入。
    let claim_key = format!("{CLAIM_PREFIX}{draft_id}");
    let claim_value = format!("{now_ms}:1");
    match tx.execute(
        "INSERT INTO configs(key, value) VALUES (?1, ?2)",
        [claim_key.as_str(), claim_value.as_str()],
    ) {
        Ok(_) => {}
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            tx.rollback()?;
            if let Some(id) = confirmed_detail(conn, &confirmed_key)? {
                return Ok(StoreResult::Stored {
                    detail_id: id,
                    notice: String::new(),
                });
            }
            return Err(StorageError::Invalid(
                "草稿正在确认或已失效，请稍后重试".into(),
            ));
        }
        Err(e) => return Err(e.into()),
    }
    let Some(draft) = get_draft(&tx, draft_id)? else {
        return Err(StorageError::Invalid(format!("草稿不存在: {draft_id}")));
    };
    let accounts = AccountRepo::new(&tx).list_by_book(cfg.book_id)?;
    let acc = if account_id > 0 {
        account_id
    } else {
        resolve_account(&accounts, &draft.account_name, cfg.default_account_id)
            .ok_or_else(|| StorageError::Invalid("请选择账户".into()))?
    };
    let target = if kind == 2 {
        let t = if target_account_id > 0 {
            target_account_id
        } else {
            find_account_by_name(&accounts, &draft.target_name)
                .ok_or_else(|| StorageError::Invalid("请选择转入账户".into()))?
        };
        if t == acc {
            return Err(StorageError::Invalid("转出与转入账户相同".into()));
        }
        Some(t)
    } else {
        None
    };
    // 分类：面板显式选择优先；否则按引擎识别的分类名回查（草稿箱「保存」路径）
    let (group_id, category_id, category_name) = if category_id > 0 {
        let c = CategoryRepo::new(&tx).get_category(category_id)?;
        (Some(c.group_id), Some(category_id), c.name)
    } else if !draft.category_name.is_empty() {
        match CategoryRepo::new(&tx).resolve_category(
            cfg.book_id,
            kind,
            &draft.category_name,
            None,
        )? {
            CategoryMatch::One(c) => (Some(c.group_id), Some(c.id), c.name),
            _ => (None, None, String::new()),
        }
    } else {
        (None, None, String::new())
    };
    let detail = Detail {
        book_id: cfg.book_id,
        detail_type: kind,
        from_src: source::AUTO,
        time_ms: draft.time_ms,
        amount_cents,
        currency_id: seed::RMB_ID,
        currency_rate_x1000: 1000,
        group_id,
        category_id,
        account_id: Some(acc),
        target_account_id: target,
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        last_update_ms: now_ms,
        ..Default::default()
    };
    let detail_id = DetailRepo::new(&tx).insert(&detail)?;
    // 余额重算必须冒泡：失败则明细/草稿状态一起回滚，草稿仍可再次确认。
    let a_repo = AccountRepo::new(&tx);
    a_repo.recalc_balance(acc)?;
    if let Some(t) = target {
        a_repo.recalc_balance(t)?;
    }
    delete_draft(&tx, draft_id)?;
    ConfigRepo::new(&tx).set(&confirmed_key, &detail_id.to_string())?;
    tx.commit()?;
    Ok(StoreResult::Stored {
        detail_id,
        notice: if cfg.notify {
            let sep = if lang == Lang::Zh { "：" } else { ": " };
            let added = strings(lang).auto_notice_added;
            if category_name.is_empty() {
                format!("{added}{sep}{}", format_cents(amount_cents))
            } else {
                format!("{added}{sep}{category_name} {}", format_cents(amount_cents))
            }
        } else {
            String::new()
        },
    })
}

/// 读取已确认草稿对应的明细 id（无则 None）。
fn confirmed_detail(conn: &Connection, key: &str) -> Result<Option<i64>, StorageError> {
    Ok(ConfigRepo::new(conn)
        .get(key)?
        .and_then(|v| v.parse::<i64>().ok()))
}

/// JSON 字符串转义（仅用于悬浮窗数据；不追求通用 JSON 库）。
fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push(' '),
            c => out.push(c),
        }
    }
    out
}

/// 悬浮窗数据（JSON）：草稿 + 账本 + 账户 + 四档分类 + 文案。
///
/// Java 侧只负责渲染与回传选择（不查库、不拼账务语义）。
pub fn panel_json(conn: &Connection, draft_id: i64) -> Result<String, StorageError> {
    let cfg = auto_config(conn)?;
    let draft = get_draft(conn, draft_id)?
        .ok_or_else(|| StorageError::Invalid(format!("草稿不存在: {draft_id}")))?;
    let book = BookRepo::new(conn).get(cfg.book_id)?;
    let accounts = AccountRepo::new(conn).list_by_book(cfg.book_id)?;
    let acc = resolve_account(&accounts, &draft.account_name, cfg.default_account_id).unwrap_or(0);
    let target = if draft.kind == 2 {
        resolve_account(&accounts, &draft.target_name, 0).unwrap_or(0)
    } else {
        0
    };
    // 分类：按 detail_type 取一级组下的二级分类（面板展示前 N 个由 Java 截断）
    let c_repo = CategoryRepo::new(conn);
    let mut cats_json = String::new();
    for (i, dt) in [
        detail_type::EXPENSE,
        detail_type::INCOME,
        detail_type::TRANSFER,
        detail_type::BORROW,
    ]
    .iter()
    .enumerate()
    {
        if i > 0 {
            cats_json.push(',');
        }
        cats_json.push_str(&format!("\"{dt}\":["));
        let mut first = true;
        for g in c_repo.list_groups(cfg.book_id, *dt)? {
            for c in c_repo.list_categories_by_group(g.id)? {
                if !first {
                    cats_json.push(',');
                }
                first = false;
                cats_json.push_str(&format!(
                    "{{\"id\":{},\"name\":\"{}\",\"groupId\":{},\"groupName\":\"{}\"}}",
                    c.id,
                    json_escape(&c.name),
                    c.group_id,
                    json_escape(&g.name)
                ));
            }
        }
        cats_json.push(']');
    }
    let accounts_json: Vec<String> = accounts
        .iter()
        .map(|a| format!("{{\"id\":{},\"name\":\"{}\"}}", a.id, json_escape(&a.name)))
        .collect();
    let s = strings(Lang::Zh);
    Ok(format!(
        "{{\"draftId\":{},\"bookName\":\"{}\",\"kind\":{},\"amountCents\":{},\"timeMs\":{},\
          \"accountId\":{},\"targetAccountId\":{},\"categoryName\":\"{}\",\"remark\":\"{}\",\
          \"accounts\":[{}],\"categories\":{{{}}},\
          \"labels\":{{\"title\":\"{}\",\"expense\":\"{}\",\"income\":\"{}\",\"transfer\":\"{}\",\
          \"borrow\":\"{}\",\"account\":\"{}\",\"remark\":\"{}\",\"save\":\"{}\",\"cancel\":\"{}\",\
          \"draft\":\"{}\",\"chooseCategory\":\"{}\",\"more\":\"{}\",\
          \"search\":\"{}\",\"all\":\"{}\",\
          \"draftSaved\":\"{}\",\"invalidAmount\":\"{}\",\"saveFailed\":\"{}\"}}}}",
        draft.id,
        json_escape(&book.name),
        draft.kind,
        draft.amount_cents,
        draft.time_ms,
        acc,
        target,
        json_escape(&draft.category_name),
        json_escape(&draft.note),
        accounts_json.join(","),
        cats_json,
        json_escape(s.auto_notice_title),
        json_escape(s.expense),
        json_escape(s.income),
        json_escape(s.transfer),
        json_escape(s.type_borrow),
        json_escape(s.account),
        json_escape(s.remark),
        json_escape(s.save),
        json_escape(s.cancel),
        json_escape(s.save_draft),
        json_escape(s.auto_panel_choose_category),
        json_escape(s.auto_panel_more),
        json_escape(s.auto_panel_search),
        json_escape(s.auto_panel_all),
        json_escape(s.auto_draft_saved),
        json_escape(s.auto_invalid_amount),
        json_escape(s.auto_save_failed),
    ))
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

    #[test]
    fn own_ui_is_skipped() {
        let own = v(&["小星记账", "该账单已添加"]);
        assert_eq!(precheck(&own, 0, None), Verdict::Skip);
        let own2 = v(&["x", "支出", "收入", "保存"]);
        assert_eq!(precheck(&own2, 0, None), Verdict::Skip);
    }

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

    /// N01：解析前不再按同页相似度丢弃——金额末位变化的真实第二笔必须放行，
    /// 由解析后的完整事件键决定是否重复。
    #[test]
    fn same_page_within_window_is_no_longer_prefiltered() {
        let t = v(&["支付成功", "¥23.45", "完成"]);
        let fp = fingerprint(&t);
        let now = 1_760_000_000_000;
        assert_eq!(
            precheck(&t, now + 1_000, Some((&fp, now))),
            Verdict::Proceed
        );
        let t2 = v(&["支付成功", "¥23.46", "返回"]);
        assert_eq!(
            precheck(&t2, now + 2_000, Some((&fp, now))),
            Verdict::Proceed
        );
    }

    #[test]
    fn same_page_outside_window_passes() {
        let t = v(&["支付成功", "¥23.45", "完成"]);
        let fp = fingerprint(&t);
        let now = 1_760_000_000_000;
        assert_eq!(
            precheck(&t, now + DEDUP_WINDOW_MS, Some((&fp, now))),
            Verdict::Proceed
        );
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
        ));
        assert!(!dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + 5_000,
            3000
        ));
        assert!(!dup_in_window(
            &conn,
            seed::DEFAULT_BOOK_ID,
            now + DEDUP_WINDOW_MS + 1,
            2345
        ));
        // 手动明细（from=0）不算重复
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
        let mapped = map_draft(&conn, &draft, Some("不存在的卡"), None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        let expect_remark = format!("测试超市；{hint}");
        assert_eq!(d.remark.as_deref(), Some(expect_remark.as_str()));
        let mapped = map_draft(&conn, &draft, None, None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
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
        let mapped =
            map_draft(&conn, &draft, Some("现金"), Some("现金"), None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("目标账户存在时不应跳过");
        };
        assert_eq!(d.detail_type, detail_type::TRANSFER);
        assert_eq!(d.target_account_id, Some(seed::DEFAULT_ACCOUNT_ID));
    }

    fn temp_db(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!(
            "rstar_bridge_auto_{}_{}.db",
            tag,
            std::process::id()
        ));
        let _ = std::fs::remove_file(&p);
        let conn = rstar_storage::open(&p).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        // WP-23a：单测默认开启自动记账（生产默认关闭，需用户在设置页打开）
        let cfg = rstar_storage::repo::ConfigRepo::new(&conn);
        cfg.set(CONFIG_AUTO_ENABLED, "1").unwrap();
        // 既有用例固定「识别即入库」；草稿模式由单独用例覆盖
        cfg.set(CONFIG_AUTO_MODE, "save").unwrap();
        p
    }

    #[test]
    fn store_draft_end_to_end_and_duplicate() {
        let db = temp_db("e2e");
        let draft = expense_draft("测试奶茶店");
        let now = draft.occurred_at;
        let expect_notice = format!("{}：午餐 23.45", strings(Lang::Zh).auto_notice_added);
        let r = store_draft(
            &db,
            "",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored { detail_id, notice } = r else {
            panic!("首次入库应为 Stored");
        };
        assert!(detail_id > 0);
        assert_eq!(notice, expect_notice);
        let r = store_draft(
            &db,
            "",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Duplicate));
        let r = store_draft(
            &db,
            "",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + DEDUP_WINDOW_MS,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Duplicate));
        let r = store_draft(
            &db,
            "",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + DEDUP_WINDOW_MS + 1_000,
            Lang::Zh,
        )
        .unwrap();
        // RP-21：同一完整事件（同包/同时间/同金额/同备注）无论隔多久都只入一笔
        assert!(matches!(r, StoreResult::Duplicate));
        let a = rstar_storage::repo::AccountRepo::new(&rstar_storage::open(&db).unwrap())
            .get(seed::DEFAULT_ACCOUNT_ID)
            .unwrap();
        assert_eq!(a.balance_cents, -2345);
        let _ = std::fs::remove_file(&db);
    }

    /// RP-21：两笔真实同额、相隔 1 秒的交易必须都保留（旧实现会按 ±2 元静默吞掉）。
    #[test]
    fn two_real_same_amount_transactions_one_second_apart_both_kept() {
        let db = temp_db("same_amount_real");
        let mut a = expense_draft("便利店");
        a.occurred_at = 1_700_000_000_000;
        let mut b = a.clone();
        b.occurred_at = a.occurred_at + 1_000;
        let r1 = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &a,
            Some("现金"),
            None,
            None,
            a.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &b,
            Some("现金"),
            None,
            None,
            b.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(
            matches!(r2, StoreResult::Stored { .. }),
            "真实第二笔不得被吞"
        );
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// N01 回归：同一成功页 1 秒内金额末位变化（23.45 → 23.46）是两笔真实交易，
    /// 解析后按完整事件键（含金额）判定，不得被「同页相似」预检吞掉。
    #[test]
    fn same_page_different_amount_keeps_both_transactions() {
        let db = temp_db("n01_amount");
        let fp = "支付成功# ¥23.45#完成";
        let mut a = expense_draft("便利店");
        a.amount = 2345;
        a.occurred_at = 1_700_000_000_000;
        let mut b = a.clone();
        b.amount = 2346;
        b.occurred_at = a.occurred_at + 1_000; // 1 秒后
        let r1 = store_draft(
            &db,
            "com.tencent.mm",
            fp,
            &a,
            Some("现金"),
            None,
            None,
            a.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft(
            &db,
            "com.tencent.mm",
            fp,
            &b,
            Some("现金"),
            None,
            None,
            b.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(
            matches!(r2, StoreResult::Stored { .. }),
            "金额不同的真实第二笔不得被吞"
        );
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// 回归（N-P1-2）：生产路径每个事件的 `occurred_at` 都是「到达时刻」，
    /// 持久去重必须以页面指纹为准：同页重放（含跨分钟）只入库一次。
    #[test]
    fn same_page_fingerprint_dedupes_across_event_times() {
        let db = temp_db("page_fp_dup");
        let fp = "支付成功# ¥23.45#订单号 4200001";
        let mut a = expense_draft("便利店");
        a.occurred_at = 1_700_000_000_000;
        let mut b = a.clone();
        b.occurred_at = a.occurred_at + 120_000; // 两分钟后同一页面再次上报
        let r1 = store_draft(
            &db,
            "com.tencent.mm",
            fp,
            &a,
            Some("现金"),
            None,
            None,
            a.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft(
            &db,
            "com.tencent.mm",
            fp,
            &b,
            Some("现金"),
            None,
            None,
            b.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(matches!(r2, StoreResult::Duplicate), "同页重放必须去重");
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 回归（N-P1-2）：单号/时间不同的两笔真实交易（金额、备注相同）仍各自保留。
    #[test]
    fn different_page_fingerprints_keep_both_transactions() {
        let db = temp_db("page_fp_real");
        let mut a = expense_draft("便利店");
        a.occurred_at = 1_700_000_000_000;
        let mut b = a.clone();
        b.occurred_at = a.occurred_at + 1_000;
        let r1 = store_draft(
            &db,
            "com.tencent.mm",
            "支付成功# ¥23.45#订单号 4200001",
            &a,
            Some("现金"),
            None,
            None,
            a.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft(
            &db,
            "com.tencent.mm",
            "支付成功# ¥23.45#订单号 4200002",
            &b,
            Some("现金"),
            None,
            None,
            b.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(
            matches!(r2, StoreResult::Stored { .. }),
            "真实第二笔不得被吞"
        );
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// RP-21：无交易号、金额 100/150 分且同页时，不得按金额窗口丢弃。
    #[test]
    fn different_amounts_same_window_both_kept() {
        let db = temp_db("diff_amount");
        let mut a = expense_draft("小卖部");
        a.amount = 100;
        a.occurred_at = 1_700_000_100_000;
        let mut b = a.clone();
        b.amount = 150;
        let r1 = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &a,
            Some("现金"),
            None,
            None,
            a.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &b,
            Some("现金"),
            None,
            None,
            a.occurred_at + 500,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(
            matches!(r2, StoreResult::Stored { .. }),
            "不同金额不得静默丢弃"
        );
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// RP-21：重复确认同一草稿只入一笔，第二次幂等返回第一次的明细 id。
    #[test]
    fn confirm_draft_twice_is_idempotent() {
        let db = temp_db_draft("confirm_idem");
        let draft = expense_draft("重复确认");
        let now = draft.occurred_at;
        let StoreResult::Drafted { draft_id } = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("草稿模式应返回 Drafted");
        };
        let r1 = confirm_draft(&db, draft_id, 0, 2345, 0, 0, 0, "", now + 1_000, Lang::Zh).unwrap();
        let r2 = confirm_draft(&db, draft_id, 0, 2345, 0, 0, 0, "", now + 2_000, Lang::Zh).unwrap();
        let StoreResult::Stored { detail_id: d1, .. } = r1 else {
            panic!("首次确认应入库");
        };
        let StoreResult::Stored { detail_id: d2, .. } = r2 else {
            panic!("第二次确认应幂等返回");
        };
        assert_eq!(d1, d2);
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// RP-21：余额更新失败时确认整体回滚，草稿保留可重试。
    #[test]
    fn confirm_draft_rolls_back_on_balance_failure() {
        let db = temp_db_draft("confirm_rollback");
        let draft = expense_draft("回滚");
        let now = draft.occurred_at;
        let StoreResult::Drafted { draft_id } = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("草稿模式应返回 Drafted");
        };
        let conn = rstar_storage::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TRIGGER fail_balance BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        drop(conn);
        let r = confirm_draft(&db, draft_id, 0, 2345, 0, 0, 0, "", now + 1_000, Lang::Zh);
        assert!(r.is_err(), "余额失败应返回错误");
        let conn = rstar_storage::open(&db).unwrap();
        assert_eq!(auto_rows(&db), 0, "不得留下半成品明细");
        assert_eq!(list_drafts(&conn).unwrap().len(), 1, "草稿应保留可重试");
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
            "",
            "",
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
        let db = temp_db("lang");
        let draft = expense_draft("测试便利店");
        let r = store_draft(
            &db,
            "",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            0,
            Lang::En,
        )
        .unwrap();
        let StoreResult::Stored { notice, .. } = r else {
            panic!("入库应为 Stored");
        };
        assert_eq!(
            notice,
            format!("{}: 午餐 23.45", strings(Lang::En).auto_notice_added)
        );
        let _ = std::fs::remove_file(&db);
    }

    /// 库里自动记账明细条数（直接数 DB，验证「没写库」）。
    fn auto_rows(db: &std::path::Path) -> i64 {
        let conn = rstar_storage::open(db).unwrap();
        DetailRepo::new(&conn)
            .count_by_source_range(
                seed::DEFAULT_BOOK_ID,
                source::AUTO as i64,
                i64::MIN / 2,
                i64::MAX / 2,
            )
            .unwrap()
    }

    #[test]
    fn app_key_mapping_handles_prefix_families() {
        assert_eq!(
            app_key_for_pkg("com.eg.android.AlipayGphone"),
            Some("alipay")
        );
        assert_eq!(app_key_for_pkg("com.tencent.mm"), Some("wechat"));
        assert_eq!(app_key_for_pkg("com.ss.android.ugc.aweme"), Some("douyin"));
        assert_eq!(
            app_key_for_pkg("com.ss.android.ugc.live.wallet.ui.X"),
            Some("douyin")
        );
        assert_eq!(app_key_for_pkg("com.sankuai.meituan"), Some("meituan"));
        assert_eq!(app_key_for_pkg("com.tmall.wireless"), Some("taobao"));
        assert_eq!(app_key_for_pkg("com.example.unknown"), None);
        // 前缀族必须带点，`…ugc2` 不命中
        assert_eq!(app_key_for_pkg("com.ss.android.ugc2"), None);
    }

    #[test]
    fn auto_config_reads_defaults_and_overrides() {
        let conn = seeded();
        let cfg = auto_config(&conn).unwrap();
        assert!(!cfg.enabled);
        assert!(cfg.notify);
        assert_eq!(cfg.book_id, seed::DEFAULT_BOOK_ID);
        assert_eq!(cfg.default_account_id, 0);

        let repo = rstar_storage::repo::ConfigRepo::new(&conn);
        repo.set(CONFIG_AUTO_ENABLED, "1").unwrap();
        repo.set(CONFIG_AUTO_NOTIFY, "0").unwrap();
        repo.set_i64(CONFIG_AUTO_BOOK, 7).unwrap();
        repo.set_i64(CONFIG_AUTO_ACCOUNT, 3).unwrap();
        repo.set(CONFIG_AUTO_DISABLED_APPS, "wechat, douyin,")
            .unwrap();
        let cfg = auto_config(&conn).unwrap();
        assert!(cfg.enabled);
        assert!(!cfg.notify);
        assert_eq!(cfg.book_id, 7);
        assert_eq!(cfg.default_account_id, 3);
        assert_eq!(cfg.disabled_apps, vec!["wechat", "douyin"]);
        assert!(cfg.app_disabled("com.tencent.mm"));
        assert!(cfg.app_disabled("com.ss.android.ugc.aweme"));
        assert!(!cfg.app_disabled("com.eg.android.AlipayGphone"));
    }

    #[test]
    fn gating_off_writes_nothing() {
        let db = temp_db("gate_off");
        {
            let conn = rstar_storage::open(&db).unwrap();
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_ENABLED, "0")
                .unwrap();
        }
        let draft = expense_draft("关开关");
        let r = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Disabled));
        assert_eq!(auto_rows(&db), 0);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn gating_disabled_app_writes_nothing() {
        let db = temp_db("gate_app");
        {
            let conn = rstar_storage::open(&db).unwrap();
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_DISABLED_APPS, "wechat")
                .unwrap();
        }
        let draft = expense_draft("禁用应用");
        let r = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Disabled));
        assert_eq!(auto_rows(&db), 0);
        // 未禁用的应用照常入库
        let r = store_draft(
            &db,
            "com.eg.android.AlipayGphone",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Stored { .. }));
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn notify_off_yields_empty_notice() {
        let db = temp_db("gate_notify");
        {
            let conn = rstar_storage::open(&db).unwrap();
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_NOTIFY, "0")
                .unwrap();
        }
        let draft = expense_draft("静默入库");
        let r = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            1_000,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored { notice, .. } = r else {
            panic!("应入库");
        };
        assert!(notice.is_empty(), "通知关闭时不应有通知文案");
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 草稿模式库：开启自动记账但保持默认（草稿待确认）。
    fn temp_db_draft(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!(
            "rstar_bridge_auto_{}_{}.db",
            tag,
            std::process::id()
        ));
        let _ = std::fs::remove_file(&p);
        let conn = rstar_storage::open(&p).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        rstar_storage::repo::ConfigRepo::new(&conn)
            .set(CONFIG_AUTO_ENABLED, "1")
            .unwrap();
        p
    }

    #[test]
    fn draft_roundtrip_encode_decode() {
        let d = AutoDraft {
            id: 7,
            pkg: "com.tencent.mm".into(),
            kind: 0,
            amount_cents: 2345,
            time_ms: 1,
            account_name: "现金".into(),
            target_name: String::new(),
            category_name: "午餐".into(),
            note: "备注\u{1f}含分隔符".into(),
            created_ms: 2,
        };
        let decoded = AutoDraft::decode(&d.encode()).unwrap();
        assert_eq!(decoded.amount_cents, 2345);
        assert_eq!(decoded.category_name, "午餐");
        // 控制符被净化，不会破坏分段
        assert!(!decoded.note.contains('\u{1f}'));
        assert!(AutoDraft::decode("bad").is_none());
    }

    #[test]
    fn draft_mode_then_confirm_creates_detail() {
        let db = temp_db_draft("draft_flow");
        let draft = expense_draft("奶茶店");
        let now = draft.occurred_at;
        let r = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Drafted { draft_id } = r else {
            panic!("草稿模式应返回 Drafted");
        };
        // 尚未入库
        assert_eq!(auto_rows(&db), 0);
        let conn = rstar_storage::open(&db).unwrap();
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), 1);
        assert_eq!(drafts[0].pkg, "com.tencent.mm");
        assert_eq!(drafts[0].amount_cents, 2345);
        // 面板数据：账本名 + 金额 + 账户 + 分类
        let json = panel_json(&conn, draft_id).unwrap();
        assert!(json.contains("\"amountCents\":2345"), "{json}");
        assert!(json.contains("日常账本"), "{json}");
        assert!(json.contains("\"accounts\":"), "{json}");
        let cat = rstar_storage::repo::CategoryRepo::new(&conn)
            .find_category_by_name(seed::DEFAULT_BOOK_ID, "早餐")
            .unwrap()
            .expect("种子分类应存在");
        drop(conn);

        // 面板确认：改金额 26.00 + 选分类 + 备注
        let r = confirm_draft(
            &db,
            draft_id,
            0,
            2600,
            cat.id,
            0,
            0,
            "确认备注",
            now + 5_000,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored { detail_id, notice } = r else {
            panic!("确认后应入库");
        };
        assert!(detail_id > 0);
        assert!(notice.contains("26.00"), "{notice}");
        let conn = rstar_storage::open(&db).unwrap();
        assert!(list_drafts(&conn).unwrap().is_empty(), "确认后草稿应删除");
        let rows = DetailRepo::new(&conn)
            .list_by_source(seed::DEFAULT_BOOK_ID, i64::from(source::AUTO), 10)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].amount_cents, 2600);
        assert_eq!(rows[0].category_id, Some(cat.id));
        assert_eq!(rows[0].remark.as_deref(), Some("确认备注"));
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn draft_can_be_discarded() {
        let db = temp_db_draft("draft_discard");
        let draft = expense_draft("待取消");
        let r = store_draft(
            &db,
            "com.tencent.mm",
            "",
            &draft,
            Some("现金"),
            None,
            None,
            draft.occurred_at,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Drafted { draft_id } = r else {
            panic!("应返回草稿");
        };
        let conn = rstar_storage::open(&db).unwrap();
        delete_draft(&conn, draft_id).unwrap();
        assert!(list_drafts(&conn).unwrap().is_empty());
        drop(conn);
        // 确认一个已删除的草稿 → 报错
        assert!(confirm_draft(&db, draft_id, 0, 100, 0, 0, 0, "", 0, Lang::Zh).is_err());
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn default_account_overrides_first_account() {
        let conn = seeded();
        let account_id = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: seed::DEFAULT_BOOK_ID,
                kind: 1,
                name: "招行卡".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        let draft = expense_draft("默认账户");
        // 引擎未识别账户 → 使用配置的默认账户，且不再追加「请确认账户」
        let mapped = map_draft_with(
            &conn,
            &draft,
            None,
            None,
            Some("午餐"),
            0,
            Lang::Zh,
            AutoTarget {
                book_id: seed::DEFAULT_BOOK_ID,
                default_account_id: account_id,
            },
        )
        .unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("应生成明细草稿");
        };
        assert_eq!(d.account_id, Some(account_id));
        assert_eq!(d.remark.as_deref(), Some("默认账户"));
    }

    #[test]
    fn confirm_rejected_for_non_rmb_auto_book() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (9, 'USD', '美元')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO books(id, name, currency_id) VALUES (9, 'usd-book', 9)",
            [],
        )
        .unwrap();
        ConfigRepo::new(&conn).set_i64(CONFIG_AUTO_BOOK, 9).unwrap();
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "auto:test".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: 1_760_000_000_000,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: 1_760_000_000_000,
            },
        )
        .unwrap();
        // RP-04：非人民币账本只读，自动确认也不得写入
        assert!(
            confirm_draft_on(&conn, id, 0, 100, 0, 0, 0, "", 1_760_000_001_000, Lang::Zh).is_err()
        );
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM details WHERE book_id = 9", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(n, 0);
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
        assert_eq!(notice_text(&d, None, Lang::En), "Entry added: 23.45");
    }
}
