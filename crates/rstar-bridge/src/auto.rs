//! 自动记账服务接线（WP-14 迁入）。
//!
//! 本模块是纯逻辑层：不依赖 JNI，可在宿主端编译并单测。
//! JNI 侧（[`crate::auto_jni`]，仅安卓目标编译）在无障碍服务回调线程调用本模块，
//! 完成端到端链路：页面文本 → 解析 → 去重（页面指纹 + 订单号 `import_row_key`）→ 入库 → 通知。
//!
//! 判重四件（对应原 App AutoService/e.j 语义，历史自动解析调研已清理）：
//! ① 自我保护 [`is_own_ui`]；② 忽略页（由候选解析入口内建拦截，见 [`precheck`] 注）；
//! ③ 解析前不按同页相似度丢弃：解析后按完整事件键去重（避免金额相近的真实两笔被吞）；
//! ④ 金额窗口去重 [`dup_in_window`]：语义保留在单测里；与 ③/订单号去重叠加会吞掉
//!    同额的真实第二笔，生产链路只用 ③ 与订单号/导入行键。
//!
//! 本模块与旧 egui 线的同名实现不再逐函数对应；旧实现已随 ADR-0064 移除。

use std::path::Path;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Mutex;

use rstar_autoparse::{
    catalog, fingerprint, is_own_ui, is_red_packet_source, DEDUP_AMOUNT_SLACK_CENTS,
    DEDUP_WINDOW_MS,
};
use rstar_core::i18n::{strings, Lang};
use rstar_core::{detail_type, source, BillKind, DraftBill, TimestampMs};
use rstar_storage::repo::automap::kind as automap_kind;
use rstar_storage::repo::{
    Account, AccountRepo, AutoMapRepo, BookRepo, Category, CategoryGroup, CategoryMatch,
    CategoryRepo, ConfigRepo, Detail, DetailRepo, SearchRepo,
};
use rstar_storage::{seed, StorageError};

use crate::api::{current_book_id, ensure_detail_refs_in_book};
use rusqlite::{Connection, OptionalExtension};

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
/// 配置键：未识别到账户时的默认账户 id（空 = 留空，由用户在草稿里选）。
pub const CONFIG_AUTO_ACCOUNT: &str = "auto_default_account";
/// 配置键：落库策略（`"save"` = 识别即入库；空/其它 = 先进草稿待确认；WP-23a2）。
pub const CONFIG_AUTO_MODE: &str = "auto_mode";
/// 配置键：被禁用的应用 key 或第三方包/前缀 spec 列表（逗号分隔，读写均经 [`normalize_disabled_app_key`] 归一）。
pub const CONFIG_AUTO_DISABLED_APPS: &str = "auto_disabled_apps";
/// `configs.auto_disabled_apps` 最多保留的归一化条目数。
pub const MAX_DISABLED_APPS: usize = 256;

/// 当前账本配置键（与 `api::CONFIG_CURRENT_BOOK` 同键；此处独立常量避免跨模块耦合）。
const CONFIG_CURRENT_BOOK: &str = "current_book_id";

/// 收支配色互换键（与 `api::CONFIG_KEY_AMOUNT_COLOR_SWAP` 同键；`"1"` = 红涨绿跌）。
const CONFIG_AMOUNT_COLOR_SWAP: &str = "amount_color_swap";

/// 记账默认账户键（与 Flutter `create_settings_page.dart` 同键；0/空 = 用账本首个账户）。
const CONFIG_CREATE_DEFAULT_ACCOUNT: &str = "create_default_account";
/// 旧全局 `create_default_account` 迁至 per-book 动态键的幂等哨兵（A15）。
pub const CONFIG_MIGRATED_DEFAULT_ACCOUNT_PER_BOOK: &str = "migrated_default_account_per_book";
/// 应用语言配置键（`'system'` / `'zh'` / `'en'`，B03）。
pub const CONFIG_APP_LANGUAGE: &str = "app_language";

/// 面板外观配置键（与 Flutter `theme_controller.dart` 同键；值口径保持一致）。
const CONFIG_THEME_MODE: &str = "theme_mode";
const CONFIG_DYNAMIC_THEME: &str = "dynamic_theme";
const CONFIG_THEME_SEED: &str = "theme_seed_color";
const CONFIG_FONT_SCALE_MODE: &str = "font_scale_mode";
const CONFIG_LEGACY_FONT_SCALE: &str = "font_scale";
/// 首页「常用分类数量」与「常用备注」配置键（与 `create_settings_page.dart` 同键）。
const CONFIG_CREATE_COMMON_CATEGORY_COUNT: &str = "create_common_category_count";
const CONFIG_CREATE_COMMON_REMARKS: &str = "create_common_remarks";

/// 生成账本级默认记账账户配置键（A15）。
pub fn default_account_config_key(book_id: i64) -> String {
    format!("{CONFIG_CREATE_DEFAULT_ACCOUNT}_{book_id}")
}

/// 读取某账本的默认记账账户配置；缺失或非法返回 `None`（A15）。
pub fn default_account_for_book(conn: &Connection, book_id: i64) -> Option<i64> {
    if book_id <= 0 {
        return None;
    }
    ConfigRepo::new(conn)
        .get_i64(&default_account_config_key(book_id))
        .ok()
        .flatten()
        .filter(|v| *v > 0)
}

/// 幂等迁移旧全局 `create_default_account` → `create_default_account_<book_id>`（A15）。
///
/// - 目标键已存在时绝不覆盖；
/// - 账户不存在或已软删时仅清理旧键并写哨兵；
/// - 单事务内完成写入、旧键清理与置位 `migrated_default_account_per_book = 1`。
pub fn migrate_default_account_per_book(conn: &Connection) -> Result<(), StorageError> {
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let repo = ConfigRepo::new(c);
    if repo
        .get(CONFIG_MIGRATED_DEFAULT_ACCOUNT_PER_BOOK)?
        .as_deref()
        == Some("1")
    {
        return Ok(());
    }
    if let Some(old_acc_id) = repo
        .get_i64(CONFIG_CREATE_DEFAULT_ACCOUNT)?
        .filter(|id| *id > 0)
    {
        let book_id: Option<i64> = c
            .query_row(
                "SELECT book_id FROM accounts WHERE id = ?1 AND deleted = 0",
                [old_acc_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(bid) = book_id {
            let key = default_account_config_key(bid);
            let existing = repo.get(&key)?;
            if existing.as_deref().unwrap_or("").trim().is_empty() {
                repo.set(&key, &old_acc_id.to_string())?;
            }
        } else {
            log::warn!(
                "default account migration: legacy account id={old_acc_id} missing or deleted"
            );
        }
    }
    c.execute(
        "DELETE FROM configs WHERE key = ?1",
        [CONFIG_CREATE_DEFAULT_ACCOUNT],
    )?;
    repo.set(CONFIG_MIGRATED_DEFAULT_ACCOUNT_PER_BOOK, "1")?;
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(())
}

/// 从连接读取 `configs.app_language` 映射 `Lang`；缺键/`"system"`/非法值回退 `fallback`（B03）。
pub fn app_language_from_conn(conn: &Connection, fallback: Lang) -> Lang {
    let raw = ConfigRepo::new(conn)
        .get(CONFIG_APP_LANGUAGE)
        .ok()
        .flatten();
    match raw.as_deref().map(str::trim) {
        Some("zh") | Some("zh-CN") | Some("zh-Hans") => Lang::Zh,
        Some("en") | Some("en-US") => Lang::En,
        _ => fallback,
    }
}

/// 只读打开数据库读取 `configs.app_language`（供 JNI 自动记账面板复用，B03）。
pub fn app_language_from_db(db_path: &Path, fallback: Lang) -> Lang {
    let Ok(conn) = Connection::open_with_flags(db_path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
    else {
        return fallback;
    };
    app_language_from_conn(&conn, fallback)
}

/// 内置支持应用：`(应用 key, 包名列表)`。
///
/// 包名以 `.` 结尾表示前缀族（如美团 `com.sankuai.*`）；
/// key 是稳定的持久化标识，显示名由 Dart 经 l10n 解析（禁止在 Rust 侧写用户文案）。
///
/// 只保留真机验证过能读到页面的五家。云闪付、数字人民币、网商银行是安全窗口，
/// `uiautomator dump` 返回 null root，无障碍读不到节点；抖音是自绘 SurfaceView，
/// 页面节点极少且重启后可能停在启动页，同样按读不到处理；拼多多支付走微信/支付宝。
/// 引擎里的包名规则保留，重开时只需加回本表。
pub const AUTO_APPS: &[(&str, &[&str])] = &[
    ("alipay", &["com.eg.android.AlipayGphone"]),
    ("wechat", &["com.tencent.mm"]),
    (
        "jd",
        &["com.jingdong.app.mall", "com.jd.jrapp", "com.jd.waimai"],
    ),
    ("taobao", &["com.taobao.taobao", "com.tmall.wireless"]),
    ("meituan", &["com.sankuai.", "com.dianping.v1"]),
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

/// 归一单个禁用应用 key 或第三方包/前缀 spec。
///
/// `raw` 须已由入口 `trim()`；失败只返回稳定内部码，由入口映射为 [`StorageError`]。
pub fn normalize_disabled_app_key(raw: &str) -> Result<String, &'static str> {
    if raw.is_empty() {
        return Err("empty_key");
    }
    if catalog::canonical_app(raw).is_some() {
        return Ok(raw.to_string());
    }
    if !raw.contains('.') || !catalog::is_valid_pkg_spec(raw) {
        return Err("invalid_pkg_spec");
    }
    for app in catalog::CANONICAL_APPS {
        for spec in app.packages {
            if catalog::package_spec_contains(spec.pattern(), raw) {
                return Ok(app.key.to_string());
            }
        }
    }
    if raw.ends_with('.')
        && catalog::CANONICAL_APPS.iter().any(|app| {
            app.packages
                .iter()
                .any(|spec| catalog::package_spec_contains(raw, spec.pattern()))
        })
    {
        return Err("canonical_prefix_conflict");
    }
    Ok(raw.to_string())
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
    /// 被禁用的应用 key 或第三方包/前缀 spec（读取时已归一）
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

    /// 该包名是否被禁用：canonical 10 项优先，未命中再匹配第三方精确/前缀 spec。
    pub fn app_disabled(&self, pkg: &str) -> bool {
        if let Some(key) = catalog::app_key_for_pkg(pkg) {
            return self.disabled_apps.iter().any(|k| k == key);
        }
        self.disabled_apps.iter().any(|k| {
            k.contains('.')
                && (k.as_str() == pkg || (k.ends_with('.') && pkg.starts_with(k.as_str())))
        })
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
            let mut out: Vec<String> = Vec::new();
            for raw in s.split(',') {
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(key) = normalize_disabled_app_key(trimmed) else {
                    continue;
                };
                if out.contains(&key) {
                    continue;
                }
                out.push(key);
                if out.len() == MAX_DISABLED_APPS {
                    break;
                }
            }
            out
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
/// 注（偏差，见工作包报告）：②忽略页拦截在候选解析入口内建——未识别页在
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

/// 记录最近一次已处理事件的指纹与时间，供 [`snapshot_state`] 诊断/对照使用；
/// 解析前预检不再据此丢弃事件（同页也可能藏着一笔新交易）。
pub fn mark_handled(texts: &[String], now_ms: TimestampMs) {
    if let Ok(mut g) = AUTO_STATE.lock() {
        g.last_fp = fingerprint(texts);
        g.last_ms = now_ms;
    }
}

/// ④ 金额窗口去重：近 [`DEDUP_WINDOW_MS`] 内是否已存在同金额（±slack）的
/// 自动记账（from=AUTO）未删明细（原 e.j 语义，对称 ±2 元按 WP-09 精化版）。
/// 查询失败按「无重复」放行——宁可重复，不漏记。
///
/// 与页面指纹 / `import_row_key` 判重叠加会吞掉同额的真实第二笔，所以链路不调用它；
/// 保留函数是为了窗口语义仍有单测覆盖，重新接入前必须先确认不与现有判重冲突。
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
        "",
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
/// - 分类：`category_name` → [`CategoryRepo::resolve_category`]，找不到 → 无分类；
/// - 账户：[`resolve_account`]（学习映射/归一/精确/默认账户）；匹配不到留空并在备注
///   追加「请确认账户」，不再静默落到账本首个账户；
/// - 转账：目标账户映射不到 → [`MappedDraft::SkipTransfer`]；
/// - 金额/时间/来源：草稿原值（from=AUTO），币种取默认人民币，汇率 ×1000。
#[allow(clippy::too_many_arguments)]
pub fn map_draft_with(
    conn: &Connection,
    package: &str,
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
    // 转账：目标账户映射不到 → 跳过（不入库）。
    // 目标账户不套「默认账户」兜底：默认账户是付款来源，套用会变成自己转自己。
    let target_account_id = if draft.kind == BillKind::Transfer {
        match target_name.and_then(|n| resolve_account(conn, &accounts, package, n, 0)) {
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
    // 账户：学习映射/归一/精确匹配 → 配置默认账户；都没有就留空（提示确认）。
    let confirm_hint = strings(lang).auto_remark_confirm_account;
    let account_id = account_name
        .filter(|n| !n.trim().is_empty())
        .and_then(|n| resolve_account(conn, &accounts, package, n, 0))
        .or_else(|| {
            (target.default_account_id > 0)
                .then(|| {
                    accounts
                        .iter()
                        .find(|a| a.id == target.default_account_id)
                        .map(|a| a.id)
                })
                .flatten()
        });
    let need_confirm = account_id.is_none();
    // 转账必须同时有转出与转入账户：只写转入方会让目标账户余额凭空增加。
    if draft.kind == BillKind::Transfer && (account_id.is_none() || account_id == target_account_id)
    {
        return Ok(MappedDraft::SkipTransfer);
    }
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

/// 识别来源通道：无障碍 / 通知监听。
///
/// 跨通道互斥只覆盖「同一应用 + 同类型 + 同金额 + 约 12 秒内」：支付宝等应用
/// 在付款瞬间会同时产生页面事件与系统通知，两路文本集合不同、页面指纹必然
/// 不同，必须靠通道级短窗口挡住第二笔；窗口刻意取短，避免把 12 秒内真实发生
/// 的第二笔同额消费误吞。能提取到订单号时，订单号并入互斥键：单号不同的同额
/// 交易直接放行，只有单号相同（或都拿不到单号）才走窗口互斥。
/// 同通道去重仍由 [`event_key`] 的页面指纹负责。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Channel {
    /// 无障碍事件（`nativeOnEvent`）。
    A11y,
    /// 通知监听（`nativeOnNotification`）。
    Notification,
    /// 截图 OCR（ADR-0079）。
    Ocr,
}

impl Channel {
    fn as_str(self) -> &'static str {
        match self {
            Channel::A11y => "a11y",
            Channel::Notification => "notify",
            Channel::Ocr => "ocr",
        }
    }
}

/// OCR 草稿侧键：绑定原草稿币种与原目标账本（ADR-0079 RB2）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DraftSideKeys {
    /// 规范大写 ISO-4217 币种。
    pub currency: String,
    /// 存草稿时同一事务读取的目标账本 id。
    pub book_id: i64,
}

/// 入库内部可选项（旧通道用默认值，OCR 覆盖身份/强制草稿/脱敏诊断/草稿侧键）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StoreOptions {
    /// 来源通道。
    pub channel: Channel,
    /// 低置信度强制草稿（即使 `auto_mode=save`）。
    pub force_draft: bool,
    /// 覆盖事件身份（OCR 用 `ocr:{scan_ms}`，与页面时间解耦）。
    pub event_identity: Option<String>,
    /// 诊断行仅输出匹配结果，不带分类/账户原名。
    pub redact_diag_names: bool,
    /// OCR 草稿侧键；`book_id` 由同一事务的 cfg 覆盖，避免事务外读取。
    pub draft_side_keys: Option<DraftSideKeys>,
}

impl StoreOptions {
    fn legacy(channel: Channel) -> Self {
        StoreOptions {
            channel,
            force_draft: false,
            event_identity: None,
            redact_diag_names: false,
            draft_side_keys: None,
        }
    }
}

/// OCR 存储期错误（C6 门后同一事务内币种校验等）。
#[derive(Debug, thiserror::Error)]
pub enum OcrStoreError {
    /// 解析币种与目标账本主币不一致。
    #[error(
        "FX_ERR:ocr_currency_mismatch: parsed currency differs from target book main currency"
    )]
    CurrencyMismatch,
    /// IO/DB 或参数校验失败。
    #[error(transparent)]
    Storage(#[from] StorageError),
}

/// 草稿确认错误：旧非 RMB 审计门、OCR 侧键不一致/不可用、存储失败。
#[derive(Debug, thiserror::Error)]
pub enum ConfirmDraftError {
    /// 旧非 RMB 待审计账本只读。
    #[error("FX_ERR:legacy_audit_pending: {0}")]
    LegacyAuditPending(String),
    /// OCR 草稿的账本或币种与当前目标不一致。
    #[error("FX_ERR:ocr_draft_book_currency_mismatch: {0}")]
    BookCurrencyMismatch(String),
    /// 目标账本已软删（A07）。
    #[error("FX_ERR:book_deleted: {0}")]
    BookDeleted(String),
    /// OCR 草稿侧键缺失/非法、目标账本不存在，或目标账本主币不可用。
    #[error("FX_ERR:ocr_draft_currency_unavailable: {0}")]
    CurrencyUnavailable(String),
    /// 其它存储/校验错误。
    #[error(transparent)]
    Storage(#[from] StorageError),
}

impl From<rusqlite::Error> for ConfirmDraftError {
    fn from(error: rusqlite::Error) -> Self {
        ConfirmDraftError::Storage(error.into())
    }
}

impl ConfirmDraftError {
    /// 映射为 storage 错误（Flutter 桥接旧签名仍返回 StorageError/BridgeError）。
    pub(crate) fn into_storage_error(self) -> StorageError {
        match self {
            ConfirmDraftError::Storage(error) => error,
            ConfirmDraftError::LegacyAuditPending(detail) => {
                StorageError::Invalid(format!("FX_ERR:legacy_audit_pending: {detail}"))
            }
            ConfirmDraftError::BookCurrencyMismatch(detail) => {
                StorageError::Invalid(format!("FX_ERR:ocr_draft_book_currency_mismatch: {detail}"))
            }
            ConfirmDraftError::BookDeleted(detail) => {
                StorageError::Invalid(format!("FX_ERR:book_deleted: {detail}"))
            }
            ConfirmDraftError::CurrencyUnavailable(detail) => {
                StorageError::Invalid(format!("FX_ERR:ocr_draft_currency_unavailable: {detail}"))
            }
        }
    }
}

/// 入库结果。
#[derive(Debug)]
pub enum StoreResult {
    /// 已入库：新明细 id + 通知正文（「该账单已添加：分类 金额」）。
    Stored { detail_id: i64, notice: String },
    /// 重复事件（事件键或订单号已存在），静默丢弃（原 e.j 语义：无通知）。
    Duplicate,
    /// 另一通道已在短窗口内记录了同应用/同类型/同金额的一笔：
    /// 静默丢弃本次，不写库、不弹窗、不发通知。
    CrossChannelDuplicate,
    /// 转账目标账户映射不到，跳过未入库；`reason` 为通知正文。
    SkippedTransfer { reason: String },
    /// 自动记账总开关关闭 / 该应用被禁用（WP-23a）：静默丢弃，不写库不通知。
    Disabled,
    /// 已存为待确认草稿（WP-23a2 「默认进草稿」模式）：调用方弹悬浮窗确认。
    Drafted { draft_id: i64 },
}

/// 分金额文本（通知文案固定两位小数，沿用旧 UI 输出）。
///
/// 通知与原生面板契约未携带显示小数位，0 位账本仍按两位展示；精确格式化
/// 需要先扩展通知契约。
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

/// 端到端入库：短连接打开 `db_path`（用完即关）→ 配置门控（WP-23a）→ 事件键/订单号去重 →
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
    store_draft_from(
        db_path,
        package,
        page_fp,
        Channel::A11y,
        draft,
        account_name,
        target_name,
        category_name,
        now_ms,
        lang,
    )
}

/// 带来源通道的入库入口（通知监听必须显式传 [`Channel::Notification`]）。
///
/// 无障碍路径继续用 [`store_draft`]（等价于 `Channel::A11y`），保持历史测试与
/// 调用方式不变；只有通知 JNI 入口走本函数，避免“默认通道”被静默复用。
#[allow(clippy::too_many_arguments)]
pub fn store_draft_from(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    channel: Channel,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    store_draft_with_order(
        db_path,
        package,
        page_fp,
        channel,
        draft,
        account_name,
        target_name,
        category_name,
        None,
        now_ms,
        lang,
    )
}

/// 与 [`store_draft_from`] 相同，但带「订单号」强身份（P2）。
///
/// `order_id` 同时写入 `details.import_row_key`，与 CSV 账单导入共用同一唯一索引：
/// 通知/页面已记的订单，之后导入同月账单会被跳过；反之亦然。空串/None = 无单号，
/// 仍走页面指纹 + 事件键去重。
#[allow(clippy::too_many_arguments)]
pub fn store_draft_with_order(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    channel: Channel,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    with_lock_retry(|| {
        store_once(
            db_path,
            package,
            page_fp,
            channel,
            draft,
            account_name,
            target_name,
            category_name,
            order_id,
            now_ms,
            lang,
        )
    })
}

/// 与 [`store_draft_with_order`] 相同，额外把「写入分支」的解析结果交给 `on_diag`。
///
/// 只在事件被抢占（真正会写草稿/明细）时回调一行，重复/禁用事件不写；回调由
/// Android 侧转进 `rstar_diag.log`，用于在真机上区分「分类名没传进来」还是
/// 「传进来了但账本里匹配不到」。
#[allow(clippy::too_many_arguments)]
pub fn store_draft_with_order_diag(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    channel: Channel,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
    on_diag: &mut dyn FnMut(&str),
) -> Result<StoreResult, StorageError> {
    with_lock_retry(|| {
        store_once_diag(
            db_path,
            package,
            page_fp,
            channel,
            draft,
            account_name,
            target_name,
            category_name,
            order_id,
            now_ms,
            lang,
            &mut *on_diag,
        )
    })
}

/// 锁冲突重试 1 次（服务事件可能撞上备份/确认等短写事务）。
fn with_lock_retry<T>(
    mut attempt: impl FnMut() -> Result<T, StorageError>,
) -> Result<T, StorageError> {
    match attempt() {
        Ok(v) => Ok(v),
        Err(e) if is_lock_conflict(&e) => {
            log::warn!("自动记账入库遇锁冲突，重试 1 次: {e}");
            attempt()
        }
        Err(e) => Err(e),
    }
}

/// 持久事件去重 key 前缀（RP-21；configs KV，带 TTL 清理）。
///
/// v2：身份从有损 `fingerprint` 改为 `dedup_identity`（含交易单号）。旧 `auto_event:`
/// 键在 `prune_auto_events` 中一次性清掉，避免升级后旧键永久堆积。
const EVENT_PREFIX: &str = "auto_event:v2:";
/// 已确认草稿 → 明细 id 的持久映射（RP-21：并发/重复确认幂等）。
const CONFIRMED_PREFIX: &str = "auto_confirmed:";
/// 草稿确认占位 key（唯一约束用于抢占，失败回滚后可重试）。
const CLAIM_PREFIX: &str = "auto_claim:";
/// 事件记录保留期（7 天；大于支付页重复出现的最长时间）。
const EVENT_TTL_MS: i64 = 7 * 24 * 3_600_000;
/// 跨通道互斥键前缀。键 = `auto_xchan:{app_key}|{kind}|{amount_cents}`；
/// 有订单号时再追加 `|{order_id}`，把「同额不同单号」的两笔真实交易区分开。
const XCHAN_PREFIX: &str = "auto_xchan:";
/// 跨通道短窗口（12 秒）：同一笔支付的无障碍事件与系统通知通常相差 < 2 秒，
/// 12 秒覆盖通知延迟，又不会把随后真实发生的第二笔同额消费误判为重复。
const XCHAN_TTL_MS: i64 = 12_000;
/// 红包事件去重键前缀（`auto_rp:v1:{direction}:{amount_cents}:{counterparty}:{package}`）。
///
/// 红包详情页没有交易单号，同发送者/同金额/同文案的两个红包页面指纹完全一致；
/// 通用 7 天事件键会把第二笔静默判成重复，所以红包改用短窗口标记。
const RP_PREFIX: &str = "auto_rp:v1:";
/// 红包去重窗口：同一详情页的多次内容事件（领取列表刷新、时间变化）只记一笔。
/// 窗口外重新打开同一详情页可能再记一笔，属于已知限制。
const RP_TTL_MS: i64 = 300_000;
/// 过期键清理的最小间隔；清理失败只记日志，绝不阻断入账。
const PRUNE_INTERVAL_MS: i64 = 60_000;
/// 上次清理时间（进程级；0 = 尚未清理）。
static LAST_PRUNE_MS: AtomicI64 = AtomicI64::new(0);

/// 标记是否仍在 TTL 内且来自另一通道（值格式 `{时间戳}:{通道}`）。
fn other_channel_marker(value: &str, channel: Channel, now_ms: TimestampMs) -> bool {
    let (ts, ch) = value
        .split_once(':')
        .map(|(ts, ch)| (ts.parse::<i64>().unwrap_or(0), ch))
        .unwrap_or((0, ""));
    now_ms.saturating_sub(ts) <= XCHAN_TTL_MS && ch != channel.as_str()
}

/// 跨通道命中标记的消费策略：命中带订单号的键时保留标记（第三通道继续被拦），
/// 命中旧版无后缀 base 时由调用方消费删除（避免压住下一笔真实交易）。
struct CrossChannelHit {
    key: String,
    keep_marker: bool,
}

/// 跨通道同额不同单号的诊断日志行（刻意只带 app_key，不带金额/单号/页面文本）。
fn cross_channel_diff_order_log(app_key: &str) -> String {
    format!("跨通道同额但单号不同，放行第二笔 app={app_key}")
}

/// 跨通道互斥检查（必须在入账事务内调用）。
///
/// - 首次写入标记 → 放行；
/// - 标记未过期且来自**另一通道** → 返回命中信息，调用方按 `keep_marker` 决定是否消费；
/// - 同通道或已过期 → 刷新时间后放行（同通道的真实第二笔由 `event_key` 判定）。
///
/// 订单号能证明交易身份：带上 `order_id` 时键里多一段，**不同单号**的
/// 同应用/同类型/同金额交易不会互相互斥（只记诊断），从而不再被 12 秒窗口静默吞掉；
/// 单号缺失时沿用无后缀键的旧行为（宁可不判重也不吞账）。
/// 旧版本/无单号事件只写无后缀键，因此带单号的事件仍要查一次它：TTL 内命中另一通道
/// 时按「同一笔的无单号一支」保守抑制，避免升级瞬间把同一笔记成两笔。
fn cross_channel_check(
    tx: &Connection,
    app_key: &str,
    draft: &DraftBill,
    channel: Channel,
    now_ms: TimestampMs,
    order_id: Option<&str>,
) -> Result<Option<CrossChannelHit>, StorageError> {
    let base = format!(
        "{XCHAN_PREFIX}{app_key}|{}|{}",
        bill_kind_code(draft.kind),
        draft.amount
    );
    let order = order_id.map(str::trim).filter(|s| !s.is_empty());
    let key = match order {
        Some(o) => format!("{base}|{o}"),
        None => base.clone(),
    };
    if order.is_some() {
        let legacy: Option<String> = tx
            .query_row("SELECT value FROM configs WHERE key = ?1", [&base], |row| {
                row.get(0)
            })
            .optional()?;
        if legacy
            .as_deref()
            .is_some_and(|v| other_channel_marker(v, channel, now_ms))
        {
            return Ok(Some(CrossChannelHit {
                key: base,
                keep_marker: false,
            }));
        }
        // 同额不同单号必然来自另一笔真实交易：先记诊断，再按新键放行。
        for (old_key, old_value) in ConfigRepo::new(tx).list_prefix(&format!("{base}|"))? {
            if old_key != key && other_channel_marker(&old_value, channel, now_ms) {
                log::info!("{}", cross_channel_diff_order_log(app_key));
            }
        }
    }
    let inserted = tx.execute(
        "INSERT OR IGNORE INTO configs(key, value) VALUES (?1, ?2)",
        rusqlite::params![key, format!("{now_ms}:{}", channel.as_str())],
    )?;
    if inserted > 0 {
        return Ok(None);
    }
    let value: String =
        tx.query_row("SELECT value FROM configs WHERE key = ?1", [&key], |row| {
            row.get(0)
        })?;
    if other_channel_marker(&value, channel, now_ms) {
        return Ok(Some(CrossChannelHit {
            key,
            keep_marker: order.is_some(),
        }));
    }
    tx.execute(
        "UPDATE configs SET value = ?1 WHERE key = ?2",
        rusqlite::params![format!("{now_ms}:{}", channel.as_str()), key],
    )?;
    Ok(None)
}

/// best-effort 清理过期键：限频 + 失败只记日志（清理失败不能导致账单丢失）。
fn maybe_prune(conn: &Connection, now_ms: TimestampMs) {
    let last = LAST_PRUNE_MS.load(Ordering::Relaxed);
    if now_ms.saturating_sub(last) < PRUNE_INTERVAL_MS {
        return;
    }
    if LAST_PRUNE_MS
        .compare_exchange(last, now_ms, Ordering::Relaxed, Ordering::Relaxed)
        .is_err()
    {
        return;
    }
    if let Err(e) = prune_auto_events(conn, now_ms) {
        log::warn!("自动记账清理过期键失败（忽略本次）: {e}");
    }
}

/// 完整事件键：包名 + 类型 + 页面身份 + 金额（无障碍再加备注）。
///
/// 没有可靠交易号时，「同一事件」由**页面文本指纹**证明：同一支付页的重复事件
/// （内容变化、App 重启后重放）指纹一致 → 去重；两笔真实交易即使金额/备注相同，
/// 单号、时间等文本不同 → 指纹不同，都会保留（RP-21）。
///
/// 通知通道不带备注：备注由正文提炼，同一条通知更新正文时备注会变，
/// 带进来就会把「同一条通知的更新」当成新事件重复入账。
///
/// 生产路径的事件身份来自页面文本指纹（`page_fp`）；OCR 由调用方传入
/// 触发扫描时刻身份 `"ocr:{scan_ms}"`（与页面时间 `draft.occurred_at` 解耦）。
/// 只有调用方既没有文本指纹也没有显式身份时，才退回 `occurred_at` 旧口径。
fn event_key(
    package: &str,
    page_fp: &str,
    draft: &DraftBill,
    include_note: bool,
    identity_override: Option<&str>,
) -> String {
    let note = if include_note {
        draft
            .note
            .chars()
            .map(|c| {
                if c == '\n' || c == '\r' || c == '|' {
                    ' '
                } else {
                    c
                }
            })
            .collect::<String>()
    } else {
        String::new()
    };
    let identity = match identity_override {
        Some(identity) => identity.to_string(),
        None if page_fp.is_empty() => draft.occurred_at.to_string(),
        None => {
            // 页面指纹可能很长，入 configs 键前压成 64 位
            format!("{:016x}", fnv1a64(page_fp))
        }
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

/// 红包事件键：方向 + 金额 + 对方/备注 + 包名。
///
/// 不含页面指纹（红包页没有单号，指纹会随领取列表刷新变化），改用 5 分钟窗口
/// 合并同一页面的重复事件；备注里的对方名是稳定标识，换成另一人/另一个红包即新键。
fn red_packet_key(package: &str, draft: &DraftBill) -> String {
    let direction = if draft.kind == BillKind::Income {
        "in"
    } else {
        "out"
    };
    let counterparty: String = draft
        .note
        .trim()
        .chars()
        .map(|c| {
            if c == '|' || c == ':' || c == '\n' || c == '\r' {
                ' '
            } else {
                c
            }
        })
        .collect();
    let counterparty = if counterparty.is_empty() {
        "-"
    } else {
        counterparty.as_str()
    };
    format!(
        "{RP_PREFIX}{direction}:{}:{counterparty}:{package}",
        draft.amount
    )
}

/// 抢占红包事件键：窗口内同键 → false（重复）；窗口外刷新时间戳后放行。
fn claim_red_packet(conn: &Connection, key: &str, now_ms: i64) -> Result<bool, StorageError> {
    let repo = ConfigRepo::new(conn);
    match repo.get(key)? {
        None => {
            repo.set(key, &now_ms.to_string())?;
            Ok(true)
        }
        Some(value) => {
            let first = value
                .split(':')
                .next()
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(0);
            if now_ms.saturating_sub(first) <= RP_TTL_MS {
                Ok(false)
            } else {
                repo.set(key, &now_ms.to_string())?;
                Ok(true)
            }
        }
    }
}

/// 诊断字段：去掉空白，空值写 `-`（一行内可读，不含昵称/页面原文）。
fn diag_field(s: &str) -> String {
    let t = s.trim();
    if t.is_empty() {
        return "-".to_string();
    }
    t.chars()
        .map(|c| if c.is_whitespace() { '_' } else { c })
        .collect()
}

/// 写入分支诊断行：账本 + 分类名/匹配结果 + 账户名/匹配结果 + 草稿来源。
///
/// 用与真实入库同一套解析函数（不改语义）；查询失败只降级成 `error`，
/// 绝不因为诊断把入账弄失败。
fn write_diag_line(
    conn: &Connection,
    package: &str,
    cfg: &AutoConfig,
    draft: &DraftBill,
    account_name: Option<&str>,
    category_name: Option<&str>,
) -> String {
    let kind = bill_kind_code(draft.kind);
    let cat = category_name.map(str::trim).unwrap_or("");
    let cat_match = if cat.is_empty() {
        "none".to_string()
    } else {
        match CategoryRepo::new(conn).resolve_category(cfg.book_id, kind, cat, None) {
            Ok(CategoryMatch::One(c)) => format!("one:{}", c.id),
            Ok(CategoryMatch::Ambiguous) => "ambiguous".to_string(),
            Ok(CategoryMatch::None) => "none".to_string(),
            Err(e) => {
                log::warn!("自动记账分类诊断失败: {e}");
                "error".to_string()
            }
        }
    };
    let acct = account_name.map(str::trim).unwrap_or("");
    let amatch = match AccountRepo::new(conn).list_by_book(cfg.book_id) {
        Ok(accounts) => {
            let hit = (!acct.is_empty())
                .then(|| resolve_account(conn, &accounts, package, acct, 0))
                .flatten();
            if let Some(id) = hit {
                id.to_string()
            } else if cfg.default_account_id > 0
                && accounts.iter().any(|a| a.id == cfg.default_account_id)
            {
                format!("default:{}", cfg.default_account_id)
            } else {
                "none".to_string()
            }
        }
        Err(e) => {
            log::warn!("自动记账账户诊断失败: {e}");
            "error".to_string()
        }
    };
    format!(
        "auto book={} cat={} match={} acct={} amatch={} src={}",
        cfg.book_id,
        diag_field(cat),
        cat_match,
        diag_field(acct),
        amatch,
        diag_field(&draft.source)
    )
}

/// OCR 脱敏写入分支诊断行：只输出匹配结果与规则 source，不带分类/账户原名与金额。
fn write_diag_line_redacted(
    conn: &Connection,
    package: &str,
    cfg: &AutoConfig,
    draft: &DraftBill,
    account_name: Option<&str>,
    category_name: Option<&str>,
) -> String {
    let kind = bill_kind_code(draft.kind);
    let cat = category_name.map(str::trim).unwrap_or("");
    let cat_match = if cat.is_empty() {
        "none".to_string()
    } else {
        match CategoryRepo::new(conn).resolve_category(cfg.book_id, kind, cat, None) {
            Ok(CategoryMatch::One(c)) => format!("one:{}", c.id),
            Ok(CategoryMatch::Ambiguous) => "ambiguous".to_string(),
            Ok(CategoryMatch::None) => "none".to_string(),
            Err(e) => {
                log::warn!("自动记账分类诊断失败: {e}");
                "error".to_string()
            }
        }
    };
    let acct = account_name.map(str::trim).unwrap_or("");
    let amatch = match AccountRepo::new(conn).list_by_book(cfg.book_id) {
        Ok(accounts) => {
            let hit = (!acct.is_empty())
                .then(|| resolve_account(conn, &accounts, package, acct, 0))
                .flatten();
            if let Some(id) = hit {
                id.to_string()
            } else if cfg.default_account_id > 0
                && accounts.iter().any(|a| a.id == cfg.default_account_id)
            {
                format!("default:{}", cfg.default_account_id)
            } else {
                "none".to_string()
            }
        }
        Err(e) => {
            log::warn!("自动记账账户诊断失败: {e}");
            "error".to_string()
        }
    };
    format!(
        "auto_ocr book={} cat_match={} amatch={} src={}",
        cfg.book_id,
        cat_match,
        amatch,
        diag_field(&draft.source)
    )
}

/// 清理过期事件/确认记录（避免 configs 无限增长）。
fn prune_auto_events(conn: &Connection, now_ms: i64) -> Result<(), StorageError> {
    let repo = ConfigRepo::new(conn);
    // v2 迁移：旧 `auto_event:` 键的身份算法有损，升级后不再命中；直接删除。
    // `list_prefix("auto_event:")` 会同时返回 v2 键，先跳过它们。
    for (key, value) in repo.list_prefix("auto_event:")? {
        if !key.starts_with(EVENT_PREFIX) {
            repo.delete(&key)?;
            continue;
        }
        let ts = value
            .split(':')
            .next()
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);
        if now_ms.saturating_sub(ts) > EVENT_TTL_MS {
            repo.delete(&key)?;
        }
    }
    for prefix in [CONFIRMED_PREFIX, CLAIM_PREFIX] {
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
    // 跨通道标记只有 12 秒语义，留 5 倍余量即可；避免 configs 里长期堆积。
    for (key, value) in repo.list_prefix(XCHAN_PREFIX)? {
        let ts = value
            .split(':')
            .next()
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);
        if now_ms.saturating_sub(ts) > XCHAN_TTL_MS * 5 {
            repo.delete(&key)?;
        }
    }
    // 红包标记只有 5 分钟语义；留 2 倍余量，避免 configs 长期堆积。
    for (key, value) in repo.list_prefix(RP_PREFIX)? {
        let ts = value
            .split(':')
            .next()
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);
        if now_ms.saturating_sub(ts) > RP_TTL_MS * 2 {
            repo.delete(&key)?;
        }
    }
    prune_drafts(&repo)?;
    Ok(())
}

/// 草稿数量上限：只防无限堆积，不按时间静默删除——草稿对应尚未确认的真实账单，
/// 删掉用户就看不到了；清理由用户在草稿箱里主动做。
const DRAFT_MAX: usize = 1000;

/// 清理超量草稿（保留最新 `DRAFT_MAX` 条）与无法解析的历史残留。
fn prune_drafts(repo: &ConfigRepo<'_>) -> Result<(), StorageError> {
    let mut drafts: Vec<(i64, i64)> = Vec::new(); // (id, created_ms)
    for (key, value) in repo.list_prefix(DRAFT_PREFIX)? {
        match AutoDraft::decode(&value) {
            Some(d) => drafts.push((d.id, d.created_ms)),
            // 段数/数字异常（旧版本升级残留）：删掉，避免列表永远无法渲染。
            None => {
                let canonical_id = key
                    .strip_prefix(DRAFT_PREFIX)
                    .and_then(|s| s.parse::<i64>().ok())
                    .filter(|id| format!("{DRAFT_PREFIX}{id}") == key);
                // 先删这个损坏键本身；只有规范 key 才连带清理该 id 的 row/侧键，
                // 避免非规范残留（如 auto_draft:0012）借解析 id 误删规范草稿。
                repo.delete(&key)?;
                if let Some(id) = canonical_id {
                    delete_draft_config_keys(repo, id)?;
                }
            }
        }
    }
    if drafts.len() > DRAFT_MAX {
        drafts.sort_by(|a, b| b.1.cmp(&a.1).then(b.0.cmp(&a.0)));
        for (id, _) in drafts.into_iter().skip(DRAFT_MAX) {
            delete_draft_config_keys(repo, id)?;
        }
    }
    // 孤儿侧键：仅当对应活动草稿 `auto_draft:{id}` 不存在时删除；无 row 键的活动草稿保留侧键。
    for prefix in [OCR_DRAFT_CURRENCY_PREFIX, OCR_DRAFT_BOOK_PREFIX] {
        for (key, _) in repo.list_prefix(prefix)? {
            let draft_exists = key
                .strip_prefix(prefix)
                .and_then(|s| s.parse::<i64>().ok())
                .map(|id| repo.get(&format!("{DRAFT_PREFIX}{id}")))
                .transpose()?
                .flatten()
                .is_some();
            if !draft_exists {
                repo.delete(&key)?;
            }
        }
    }
    Ok(())
}

/// 同额提示窗口：跨 App 付款可能被商户页与支付页各记一次，短时间内出现同额自动
/// 明细时提醒用户核对。窗口取短值，避免把半小时后的第二笔同额消费也标上。
const SAME_AMOUNT_HINT_MS: i64 = 60_000;

/// 近 [`SAME_AMOUNT_HINT_MS`] 内已有同账本、同方向、同金额的自动明细或草稿 → 返回提示文案。
///
/// 只提示、不拦截：两笔真实的同额消费同样可能落在窗口内，自动删除用户账单不可逆。
fn same_amount_hint(
    conn: &Connection,
    book_id: i64,
    draft: &DraftBill,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<Option<String>, StorageError> {
    let hint = || strings(lang).auto_remark_same_amount.to_string();
    let count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
          WHERE book_id = ?1 AND deleted = 0 AND from_src = ?2
            AND detail_type = ?3 AND amount_cents = ?4
            AND time_ms > ?5 AND time_ms <= ?6",
        rusqlite::params![
            book_id,
            source::AUTO,
            bill_kind_code(draft.kind),
            draft.amount,
            now_ms - SAME_AMOUNT_HINT_MS,
            now_ms
        ],
        |r| r.get(0),
    )?;
    if count > 0 {
        return Ok(Some(hint()));
    }
    // 默认是草稿模式：第一笔还没进 details，同额冲突必须在草稿之间也能提示。
    // 按 ocr_draft_book 过滤账本（无侧键的旧草稿视为同属当前目标账本）。
    let cfg_repo = ConfigRepo::new(conn);
    let current_book_str = book_id.to_string();
    let kind = bill_kind_code(draft.kind);
    for (key, value) in cfg_repo.list_prefix(DRAFT_PREFIX)? {
        if let Some(id_str) = key.strip_prefix(DRAFT_PREFIX) {
            if let Ok(did) = id_str.parse::<i64>() {
                if let Some(draft_book) = cfg_repo.get(&ocr_draft_book_key(did))? {
                    if draft_book.trim() != current_book_str {
                        continue;
                    }
                }
            }
        }
        let Some(d) = AutoDraft::decode(&value) else {
            continue;
        };
        if d.kind == kind
            && d.amount_cents == draft.amount
            && d.created_ms > now_ms - SAME_AMOUNT_HINT_MS
            && d.created_ms <= now_ms
        {
            return Ok(Some(hint()));
        }
    }
    Ok(None)
}

/// 单次尝试（无诊断回调）。
///
/// 保留原来的 11 参数签名：新增诊断回调若直接加进该函数，会让其它分支已有的
/// 调用方（如恢复门测试）在合并后编译失败；诊断统一走 [`store_once_diag`]。
#[allow(clippy::too_many_arguments)]
fn store_once(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    channel: Channel,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, StorageError> {
    store_once_diag(
        db_path,
        package,
        page_fp,
        channel,
        draft,
        account_name,
        target_name,
        category_name,
        order_id,
        now_ms,
        lang,
        &mut |_| {},
    )
}

#[derive(Debug)]
enum StoreError {
    Storage(StorageError),
    CurrencyMismatch,
}

impl StoreError {
    fn into_storage(self) -> StorageError {
        match self {
            StoreError::Storage(error) => error,
            StoreError::CurrencyMismatch => StorageError::Invalid(
                "FX_ERR:ocr_currency_mismatch: parsed currency differs from target book main currency"
                    .into(),
            ),
        }
    }

    #[cfg_attr(not(target_os = "android"), allow(dead_code))]
    fn into_ocr_store_error(self) -> OcrStoreError {
        match self {
            StoreError::Storage(error) => OcrStoreError::Storage(error),
            StoreError::CurrencyMismatch => OcrStoreError::CurrencyMismatch,
        }
    }
}

impl From<StorageError> for StoreError {
    fn from(error: StorageError) -> Self {
        StoreError::Storage(error)
    }
}

impl From<rusqlite::Error> for StoreError {
    fn from(error: rusqlite::Error) -> Self {
        StoreError::Storage(error.into())
    }
}

/// 单次尝试：打开连接 → 门控 → 持久事件去重 → 映射 → 插入 → 余额重算
/// （连接随作用域关闭）；`on_diag` 只在真正写入时回调。
#[allow(clippy::too_many_arguments)]
fn store_once_diag(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    channel: Channel,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
    on_diag: &mut dyn FnMut(&str),
) -> Result<StoreResult, StorageError> {
    let options = StoreOptions::legacy(channel);
    store_once_with_options(
        db_path,
        package,
        page_fp,
        draft,
        account_name,
        target_name,
        category_name,
        order_id,
        None,
        now_ms,
        lang,
        options,
        on_diag,
    )
    .map_err(StoreError::into_storage)
}

/// 带内部选项的单次入库实现（旧通道/OCR 共用同一事务链路）。
#[allow(clippy::too_many_arguments)]
fn store_once_with_options(
    db_path: &Path,
    package: &str,
    page_fp: &str,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    parsed_currency: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
    mut options: StoreOptions,
    on_diag: &mut dyn FnMut(&str),
) -> Result<StoreResult, StoreError> {
    // 短连接：服务事件频率低，用完即关，规避 rusqlite Connection 跨线程（WP-09 §1）
    // 持有恢复读门贯穿整个临界区：避免 TOCTOU 窗口内换库/收敛破坏回滚链。
    let _gate = crate::recovery_gate::try_read()
        .map_err(|e| StoreError::Storage(StorageError::Invalid(e.message)))?;
    // pending 迁移/未确认旧版本库：拒绝自动记账且不收敛/不写入。
    let version = rstar_storage::peek_version(db_path)?;
    if (1..=12).contains(&version)
        || rstar_storage::backup::migration_sidecar_path(db_path).exists()
    {
        return Err(StorageError::Invalid(
            "MIGRATION_ERR:pending: 数据库待确认迁移，自动记账已暂停".into(),
        )
        .into());
    }
    // 先收敛可能中断的普通恢复，避免在缺主文件时把它当空库。
    rstar_storage::backup::recover_pending_db_swap(db_path)?;
    let conn = rstar_storage::open(db_path)?;
    // 跨通道标记、写门禁与币种比较必须与入账同事务：失败/判重回滚时一起回滚。
    // IMMEDIATE 直接拿写锁，避免两通道并发时 DEFERRED 升级写锁直接 SQLITE_BUSY。
    let tx = rusqlite::Transaction::new_unchecked(&conn, rusqlite::TransactionBehavior::Immediate)?;
    // WP-23a 门控：总开关关闭 / 该应用被禁用 → 静默丢弃（不写库、不通知）
    let cfg = auto_config(&tx)?;
    if !cfg.enabled || (!package.is_empty() && cfg.app_disabled(package)) {
        return Ok(StoreResult::Disabled);
    }
    // 写入门禁（与 confirm_draft_on 同一语义）：旧非 RMB 待审计账本只读；
    // 目标账本软删时保留草稿（仍走去重/认领/修剪与 OCR 侧键绑定），
    // 以 AutoSettingsDto.target_book_deleted/name 与 confirm_draft_on 的 FX_ERR:book_deleted: 作为唯一失效信号（A07）。
    let (currency, audit, book_deleted): (i64, i64, bool) = match tx.query_row(
        "SELECT currency_id, currency_audit, deleted FROM books WHERE id = ?1",
        [cfg.book_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2)? != 0)),
    ) {
        Ok(v) => v,
        Err(rusqlite::Error::QueryReturnedNoRows) => {
            log::warn!("自动记账目标账本不存在，按只读丢弃");
            return Ok(StoreResult::Disabled);
        }
        Err(e) => return Err(e.into()),
    };
    if !book_deleted && currency != seed::RMB_ID && audit == 1 {
        log::warn!("自动记账目标账本为旧非 RMB 待审计账本，按只读丢弃");
        return Ok(StoreResult::Disabled);
    }
    // 软删目标账本也要先绑定 OCR 侧键 book_id，防止写成 "0" 导致恢复后永久无法确认（A07）。
    if let Some(keys) = options.draft_side_keys.as_mut() {
        keys.book_id = cfg.book_id;
    }
    // OCR 解析币种一致性：必须在 C6 写门通过之后、任何写入之前比较（含 maybe_prune）。
    if !book_deleted {
        if let Some(parsed) = parsed_currency.map(|s| s.trim().to_ascii_uppercase()) {
            if !rstar_autoparse::ocr::is_iso_currency_code(&parsed) {
                on_diag("auto_ocr reason=CurrencyAmbiguous result=StorageError");
                return Err(StoreError::Storage(StorageError::Invalid(
                    "invalid parsed currency".into(),
                )));
            }
            let book_code = match lookup_book_currency_code(&tx, cfg.book_id) {
                Ok(Some(code)) => code,
                Ok(None) => {
                    log::warn!("自动记账目标账本主币缺失或非法 book={}", cfg.book_id);
                    on_diag("auto_ocr reason=book_currency_invalid");
                    return Err(StoreError::Storage(StorageError::Invalid(
                        "book_currency_invalid".into(),
                    )));
                }
                Err(e) => {
                    log::warn!("自动记账目标账本主币查询失败 book={}: {e}", cfg.book_id);
                    on_diag("auto_ocr reason=book_currency_invalid");
                    return Err(StoreError::Storage(e));
                }
            };
            if parsed != book_code {
                on_diag("auto_ocr reason=CurrencyMismatch");
                return Err(StoreError::CurrencyMismatch);
            }
        }
    } else {
        log::warn!("自动记账目标账本已软删，保留草稿并走去重/修剪");
    }
    let target = AutoTarget {
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
    };
    // 清理是 best-effort：失败只记日志，不影响本次入账（进程内限频 60 秒）。
    maybe_prune(&tx, now_ms);
    // 内置应用按稳定 key 归并包名前缀族（如小程序宿主包名），避免两通道键不一致。
    let app_key = app_key_for_pkg(package).unwrap_or(package);
    // 订单号强身份：`{app}:{order}` 与 CSV 导入的行键同格式（支付宝即
    // `alipay:{交易号}`），使「自动已记」与「之后导入账单」共用唯一索引。
    let row_key = order_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|o| format!("{app_key}:{o}"));
    // 账户文本归一：草稿箱与入库都看到稳定名称（余额→支付宝、零钱→微信零钱…）。
    let account_owned = account_name.map(|n| canonical_account_name(app_key, n));
    let target_owned = target_name.map(|n| canonical_account_name(app_key, n));
    let account_name = account_owned.as_deref();
    let target_name = target_owned.as_deref();
    let channel = options.channel;
    // RP-21：只按完整事件键去重；不再按「金额相近」静默丢弃真实交易。
    // 红包事件改走独立短窗口键：页面没有单号，7 天通用键会把「同发送者/同金额/
    // 同文案」的第二笔红包静默吞掉；也不参与跨通道互斥（红包只有无障碍通道，
    // 且 0.01 元的真实支付不该被红包标记压掉）。
    let red_packet = is_red_packet_source(&draft.source);
    let key = if red_packet {
        red_packet_key(package, draft)
    } else {
        event_key(
            package,
            page_fp,
            draft,
            channel == Channel::A11y,
            options.event_identity.as_deref(),
        )
    };
    if !red_packet {
        if let Some(hit) = cross_channel_check(&tx, app_key, draft, channel, now_ms, order_id)? {
            // 同时记下本通道的事件键：通知连接重放/进程重启后同一通知不会再绕过
            // 12 秒窗口重新入账。只有带订单号的命中保留标记（第三通道继续被拦）。
            ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:xchan"))?;
            if !hit.keep_marker {
                tx.execute("DELETE FROM configs WHERE key = ?1", [&hit.key])?;
            }
            tx.commit()?;
            return Ok(StoreResult::CrossChannelDuplicate);
        }
    }
    // OCR 写前同订单检查：已入账明细（本账本未软删）或活动草稿 row_key 已存在 →
    // 判重且不写草稿/明细/事件键；软删与其他账本不拦。
    if channel == Channel::Ocr {
        if let Some(k) = row_key.as_deref() {
            let detail_hit: Option<i64> = tx
                .query_row(
                    "SELECT 1 FROM details
                      WHERE book_id = ?1 AND import_row_key = ?2 AND deleted = 0 LIMIT 1",
                    rusqlite::params![cfg.book_id, k],
                    |r| r.get(0),
                )
                .optional()?;
            let draft_hit = if detail_hit.is_some() {
                true
            } else {
                active_draft_with_row_key(&tx, k)?
            };
            if detail_hit.is_some() || draft_hit {
                on_diag("auto_ocr reason=DuplicateOrder");
                return Ok(StoreResult::Duplicate);
            }
        }
    }
    let claimed = if red_packet {
        claim_red_packet(&tx, &key, now_ms)?
    } else {
        claim_event(&tx, &key, &format!("{now_ms}:pending"))?
    };
    if !claimed {
        return Ok(StoreResult::Duplicate);
    }
    // 只在真正要写草稿/明细的分支写一行：分类/账户名是否已传到入库层、
    // 在当前账本里能否匹配。OCR 路径改为脱敏匹配结果，不带原名与金额。
    if options.redact_diag_names {
        on_diag(&write_diag_line_redacted(
            &tx,
            package,
            &cfg,
            draft,
            account_name,
            category_name,
        ));
    } else {
        on_diag(&write_diag_line(
            &tx,
            package,
            &cfg,
            draft,
            account_name,
            category_name,
        ));
    }
    // 同额短窗口提示：不拦截（可能是两笔真实同额消费），只把「可能重复」写进备注。
    // 红包已用 auto_rp 5 分钟键按「方向+金额+对方」去重，收发同额是正常场景；
    // 再追加「同额账单，请核对是否重复」只会误导。
    let hinted;
    let draft = if red_packet {
        draft
    } else {
        match same_amount_hint(&tx, cfg.book_id, draft, now_ms, lang)? {
            Some(hint) if !draft.note.contains(&hint) => {
                let note = if draft.note.is_empty() {
                    hint
                } else {
                    format!("{}（{hint}）", draft.note)
                };
                hinted = DraftBill {
                    note,
                    ..draft.clone()
                };
                &hinted
            }
            _ => draft,
        }
    };
    // WP-23a2：默认「进草稿待确认」——不直接入库，交给悬浮窗/草稿箱确认；
    // 低置信度 OCR 或目标账本已软删（A07）即使处于 save 模式也强制走草稿。
    let mode = ConfigRepo::new(&tx).get(CONFIG_AUTO_MODE)?;
    if book_deleted || mode.as_deref() != Some("save") || options.force_draft {
        let draft_id = save_draft_with_row_and_side_keys(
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
            row_key.as_deref(),
            options.draft_side_keys.as_ref(),
        )?;
        ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:draft:{draft_id}"))?;
        tx.commit()?;
        return Ok(StoreResult::Drafted { draft_id });
    }
    let mapped = map_draft_with(
        &tx,
        package,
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
        MappedDraft::Detail(mut detail) => {
            detail.import_row_key = row_key;
            let inserted = DetailRepo::new(&tx).insert(&detail);
            let detail_id = match inserted {
                Ok(id) => {
                    DetailRepo::new(&tx).set_currency_snapshot(
                        id,
                        100_000_000,
                        "",
                        "identity",
                        false,
                    )?;
                    id
                }
                Err(e) => {
                    // 只把「同 book_id + 同 import_row_key」的冲突当重复：外键/
                    // NOT NULL 等其它约束错误若也吞成重复，会静默丢账。
                    let unique = matches!(
                        &e,
                        StorageError::Db(rusqlite::Error::SqliteFailure(f, _))
                            if f.code == rusqlite::ErrorCode::ConstraintViolation
                    );
                    let duplicate = unique
                        && detail.import_row_key.as_deref().is_some_and(|k| {
                            tx.query_row(
                                "SELECT 1 FROM details
                                   WHERE book_id = ?1 AND import_row_key = ?2 AND deleted = 0",
                                rusqlite::params![detail.book_id, k],
                                |_| Ok(()),
                            )
                            .is_ok()
                        });
                    if !duplicate {
                        return Err(e.into());
                    }
                    log::info!("订单号已入账，跳过重复插入");
                    // 记下事件键并提交：否则同一页面/通知重放时会反复走到唯一索引。
                    ConfigRepo::new(&tx).set(&key, &format!("{now_ms}:dup-order"))?;
                    tx.commit()?;
                    return Ok(StoreResult::Duplicate);
                }
            };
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

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
fn is_ocr_lock_conflict(error: &OcrStoreError) -> bool {
    matches!(error, OcrStoreError::Storage(storage) if is_lock_conflict(storage))
}

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
fn with_ocr_lock_retry<T>(
    mut attempt: impl FnMut() -> Result<T, OcrStoreError>,
) -> Result<T, OcrStoreError> {
    match attempt() {
        Ok(value) => Ok(value),
        Err(error) if is_ocr_lock_conflict(&error) => {
            log::warn!("自动记账 OCR 入库遇锁冲突，重试 1 次: {error}");
            attempt()
        }
        Err(error) => Err(error),
    }
}

/// OCR 入库入口（ADR-0079）：解析成功且币种确定后调用；同屏签名短窗口 → 同一事务
/// C6 门 + 账本主币比较 + 草稿/明细写入；事件身份使用 `ocr:{scan_ms}`。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn store_ocr(
    db_path: &Path,
    package: &str,
    signature: &str,
    scan_ms: TimestampMs,
    draft: &DraftBill,
    account_name: Option<&str>,
    target_name: Option<&str>,
    category_name: Option<&str>,
    order_id: Option<&str>,
    parsed_currency: &str,
    low_confidence: bool,
    lang: Lang,
    on_diag: &mut dyn FnMut(&str),
) -> Result<StoreResult, OcrStoreError> {
    let canonical = parsed_currency.trim().to_ascii_uppercase();
    if !rstar_autoparse::ocr::is_iso_currency_code(&canonical) {
        on_diag("auto_ocr reason=CurrencyAmbiguous result=StorageError");
        return Err(OcrStoreError::Storage(StorageError::Invalid(
            "invalid parsed currency".into(),
        )));
    }
    if !signature.is_empty() && ocr_page_seen(package, signature, scan_ms) {
        on_diag("auto_ocr reason=SamePage");
        return Ok(StoreResult::Duplicate);
    }
    let options = StoreOptions {
        channel: Channel::Ocr,
        force_draft: low_confidence,
        event_identity: Some(format!("ocr:{scan_ms}")),
        redact_diag_names: true,
        draft_side_keys: Some(DraftSideKeys {
            currency: canonical.clone(),
            book_id: 0,
        }),
    };
    let result = with_ocr_lock_retry(|| {
        store_once_with_options(
            db_path,
            package,
            "",
            draft,
            account_name,
            target_name,
            category_name,
            order_id,
            Some(canonical.as_str()),
            scan_ms,
            lang,
            options.clone(),
            &mut *on_diag,
        )
        .map_err(StoreError::into_ocr_store_error)
    })?;
    if matches!(
        result,
        StoreResult::Drafted { .. } | StoreResult::Stored { .. }
    ) && !signature.is_empty()
    {
        ocr_page_record(package, signature, scan_ms);
    }
    Ok(result)
}

// ===== WP-23a2 待确认草稿 + 悬浮窗数据 =====

/// 草稿在 `configs` 表中的 key 前缀（草稿少，走 KV 不建表；见 WP-23a2 报告）。
const DRAFT_PREFIX: &str = "auto_draft:";
/// 草稿对应的订单号（`details.import_row_key`，与 `auto_draft:{id}` 同生命周期）。
const DRAFT_ROW_PREFIX: &str = "auto_draft_row:";
/// 草稿字段分隔符（U+001F，用户文本不可能出现；写入前再兜底净化）。
const DRAFT_SEP: char = '\u{1f}';
/// OCR 草稿侧键前缀：规范大写 ISO 币种与目标账本 id（ADR-0079 RB2）。
const OCR_DRAFT_CURRENCY_PREFIX: &str = "ocr_draft_currency:";
const OCR_DRAFT_BOOK_PREFIX: &str = "ocr_draft_book:";
/// OCR 同屏签名短窗口与多槽上限。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
const OCR_PAGE_TTL_MS: i64 = 300_000;
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
const OCR_PAGE_MAX_SLOTS: usize = 32;

fn ocr_draft_currency_key(id: i64) -> String {
    format!("{OCR_DRAFT_CURRENCY_PREFIX}{id}")
}

fn ocr_draft_book_key(id: i64) -> String {
    format!("{OCR_DRAFT_BOOK_PREFIX}{id}")
}

/// 删除草稿及其全部附属键（订单号、OCR 币种/账本侧键）。
fn delete_draft_config_keys(repo: &ConfigRepo<'_>, id: i64) -> Result<(), StorageError> {
    repo.delete(&format!("{DRAFT_PREFIX}{id}"))?;
    repo.delete(&format!("{DRAFT_ROW_PREFIX}{id}"))?;
    repo.delete(&ocr_draft_currency_key(id))?;
    repo.delete(&ocr_draft_book_key(id))
}

/// 目标账本主币币种：`books.currency_id → currencies.code`，trim+大写+非空+ISO 白名单。
/// 返回 `Ok(None)` 表示账本/币种行缺失或代码非法（调用方必须 fail-closed）。
fn lookup_book_currency_code(
    conn: &Connection,
    book_id: i64,
) -> Result<Option<String>, StorageError> {
    let raw: Option<Option<String>> = conn
        .query_row(
            "SELECT c.code FROM books b LEFT JOIN currencies c ON c.id = b.currency_id WHERE b.id = ?1",
            [book_id],
            |row| row.get::<_, Option<String>>(0),
        )
        .optional()?;
    let Some(Some(code)) = raw else {
        return Ok(None);
    };
    let normalized = code.trim().to_ascii_uppercase();
    if normalized.is_empty() || !rstar_autoparse::ocr::is_iso_currency_code(&normalized) {
        return Ok(None);
    }
    Ok(Some(normalized))
}

/// OCR 同屏去重多槽进程状态（TTL 5 分钟，最多 32 槽，进程重启清空）。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
#[derive(Clone)]
struct OcrPageSlot {
    package: String,
    signature: String,
    scan_ms: TimestampMs,
}

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
static OCR_PAGE_STATE: Mutex<Vec<OcrPageSlot>> = Mutex::new(Vec::new());

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
fn ocr_page_seen(package: &str, signature: &str, scan_ms: TimestampMs) -> bool {
    let Ok(mut slots) = OCR_PAGE_STATE.lock() else {
        return false;
    };
    slots.retain(|slot| scan_ms.saturating_sub(slot.scan_ms) <= OCR_PAGE_TTL_MS);
    slots
        .iter()
        .any(|slot| slot.package == package && slot.signature == signature)
}

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
fn ocr_page_record(package: &str, signature: &str, scan_ms: TimestampMs) {
    let Ok(mut slots) = OCR_PAGE_STATE.lock() else {
        return;
    };
    slots.retain(|slot| scan_ms.saturating_sub(slot.scan_ms) <= OCR_PAGE_TTL_MS);
    if let Some(slot) = slots
        .iter_mut()
        .find(|slot| slot.package == package && slot.signature == signature)
    {
        slot.scan_ms = scan_ms;
        return;
    }
    while slots.len() >= OCR_PAGE_MAX_SLOTS {
        let Some((oldest, _)) = slots
            .iter()
            .enumerate()
            .min_by_key(|(_, slot)| slot.scan_ms)
        else {
            break;
        };
        slots.remove(oldest);
    }
    slots.push(OcrPageSlot {
        package: package.to_string(),
        signature: signature.to_string(),
        scan_ms,
    });
}

/// 是否存在同一 row_key 的活动草稿（`auto_draft_row:*` 对应有效 `auto_draft:*`）。
fn active_draft_with_row_key(conn: &Connection, row_key: &str) -> Result<bool, StorageError> {
    let target = row_key.trim();
    if target.is_empty() {
        return Ok(false);
    }
    let repo = ConfigRepo::new(conn);
    for (key, value) in repo.list_prefix(DRAFT_ROW_PREFIX)? {
        if value.trim() != target {
            continue;
        }
        let Some(id) = key.strip_prefix(DRAFT_ROW_PREFIX) else {
            continue;
        };
        if let Some(raw) = repo.get(&format!("{DRAFT_PREFIX}{id}"))? {
            if AutoDraft::decode(&raw).is_some() {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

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
    /// 编码为 `configs` 的 value（`\u{1f}` 分隔，段序与 [`Self::decode`] 一一对应）。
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
    save_draft_with_row(conn, draft, None)
}

/// 保存草稿并记录订单号强身份（确认时写入 `details.import_row_key`）。
pub fn save_draft_with_row(
    conn: &Connection,
    draft: &AutoDraft,
    row_key: Option<&str>,
) -> Result<i64, StorageError> {
    save_draft_with_row_and_side_keys(conn, draft, row_key, None)
}

/// 保存草稿并在同一连接/事务内处理 OCR 侧键：分配最终 id 后先清该 id 残留侧键（全通道），
/// 再写草稿；`side_keys` 存在时随后写 OCR 币种/账本侧键，写失败由上层事务回滚。
fn save_draft_with_row_and_side_keys(
    conn: &Connection,
    draft: &AutoDraft,
    row_key: Option<&str>,
    side_keys: Option<&DraftSideKeys>,
) -> Result<i64, StorageError> {
    let repo = ConfigRepo::new(conn);
    let mut id = if draft.id > 0 {
        draft.id
    } else {
        draft.created_ms.max(1)
    };
    while repo.get(&format!("{DRAFT_PREFIX}{id}"))?.is_some() {
        id += 1;
    }
    // 全通道清理同 id 残留侧键，避免删除后同毫秒复用 id 时旧 OCR 侧键误匹配。
    repo.delete(&ocr_draft_currency_key(id))?;
    repo.delete(&ocr_draft_book_key(id))?;
    let mut d = draft.clone();
    d.id = id;
    repo.set(&format!("{DRAFT_PREFIX}{id}"), &d.encode())?;
    match row_key.map(str::trim).filter(|s| !s.is_empty()) {
        Some(k) => repo.set(&format!("{DRAFT_ROW_PREFIX}{id}"), k)?,
        None => repo.delete(&format!("{DRAFT_ROW_PREFIX}{id}"))?,
    }
    if let Some(keys) = side_keys {
        repo.set(&ocr_draft_currency_key(id), &keys.currency)?;
        repo.set(&ocr_draft_book_key(id), &keys.book_id.to_string())?;
    }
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
///
/// 事件键刻意保留到 7 天 TTL：用户取消后，同一页面（同一文本指纹）不应立刻重新
/// 弹草稿；真正的新交易页面指纹不同，不受影响。
pub fn delete_draft(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let repo = ConfigRepo::new(conn);
    delete_draft_config_keys(&repo, id)
}

/// 读取草稿的订单号强身份（无则 None）。
fn draft_row_key(conn: &Connection, id: i64) -> Result<Option<String>, StorageError> {
    Ok(ConfigRepo::new(conn)
        .get(&format!("{DRAFT_ROW_PREFIX}{id}"))?
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty()))
}

/// 把各 App 的支付方式文本归一成稳定的账户名。
///
/// 只做“同一钱包的多种叫法”收敛（余额/零钱/花呗/白条…），不改用户自建的账户名。
/// 真正的「这段文本对应该选哪个账户」优先由 `auto_maps` 学习结果决定；归一只是
/// 在没有学习记录时提高精确匹配命中率。
fn canonical_account_name(app_key: &str, raw: &str) -> String {
    let name = raw.trim();
    if name.is_empty() {
        return String::new();
    }
    // 已带明确前缀的完整名直接保留（美团月付/京东小金库/某银行卡…）。
    if name == "余额" || name == "账户余额" || name == "余额支付" {
        return match app_key {
            "alipay" => "支付宝".to_string(),
            "wechat" => "微信零钱".to_string(),
            _ => "余额".to_string(),
        };
    }
    if name == "零钱" || name == "微信支付" || name == "微信" {
        return "微信零钱".to_string();
    }
    if name == "零钱通" {
        return "微信零钱通".to_string();
    }
    if name == "分付" {
        return "微信分付".to_string();
    }
    if name == "花呗" {
        return "花呗".to_string();
    }
    if name == "白条" {
        return "京东白条".to_string();
    }
    if name == "月付" {
        return match app_key {
            "meituan" => "美团月付".to_string(),
            _ => "月付".to_string(),
        };
    }
    name.to_string()
}

/// 账户解析：学习映射 → 归一/原名精确匹配 → 唯一包含匹配 → 配置默认账户。
///
/// 刻意**不**回落到「账本第一个账户」：识别不到时先用设置页配置的默认账户，
/// 连默认账户也没配置才留空，由草稿让用户选，避免把账单静默记到错误钱包上。
fn resolve_account(
    conn: &Connection,
    accounts: &[Account],
    package: &str,
    name: &str,
    default_account_id: i64,
) -> Option<i64> {
    let in_book = |id: i64| accounts.iter().any(|a| a.id == id).then_some(id);
    let maps = AutoMapRepo::new(conn);
    if !name.is_empty() {
        // 学习映射（应用级优先，其次全局）：先按原始文本，再按归一文本。
        let app_key = app_key_for_pkg(package).unwrap_or(package);
        let candidates = [name.to_string(), canonical_account_name(app_key, name)];
        for text in &candidates {
            for app in [package, app_key, ""] {
                if let Ok(Some(id)) = maps.find(automap_kind::ACCOUNT, app, text) {
                    if let Some(hit) = in_book(id) {
                        return Some(hit);
                    }
                }
            }
        }
        for text in &candidates {
            if let Some(id) = find_account_by_name(accounts, text) {
                return Some(id);
            }
        }
        // 唯一包含匹配：「微信零钱」↔「微信零钱（日常）」；多个命中则放弃。
        for text in &candidates {
            if text.is_empty() {
                continue;
            }
            let hits: Vec<i64> = accounts
                .iter()
                .filter(|a| a.name.contains(text.as_str()) || text.contains(a.name.as_str()))
                .map(|a| a.id)
                .collect();
            if hits.len() == 1 {
                return Some(hits[0]);
            }
            if hits.len() > 1 {
                // 歧义：宁可不选，交给默认账户/用户。
                break;
            }
        }
    }
    if default_account_id > 0 {
        if let Some(a) = accounts.iter().find(|a| a.id == default_account_id) {
            return Some(a.id);
        }
    }
    None
}

/// 确认草稿入库（悬浮窗「保存」/ 草稿箱「保存」）。
///
/// - `kind` 用户可在面板切换（0/1/2），`amount_cents` 为面板上的最新金额；
/// - `category_id` / `account_id` / `target_account_id` 为面板选择（0 = 未选，按草稿/默认兜底）；
/// - `photos_img_json` 为已 materialize 的最终 `{"s":[...]}`（无照片 `None`）；
///   仅当带照片时，幂等/重复订单分支会按确定性 key 去重合并照片与备注而不新插明细；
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
    // 持有恢复读门贯穿整个临界区（换库 window 里的短连接会写丢或破坏回滚链）。
    let _gate = crate::recovery_gate::try_read().map_err(|e| StorageError::Invalid(e.message))?;
    let version = rstar_storage::peek_version(db_path)?;
    if (1..=12).contains(&version)
        || rstar_storage::backup::migration_sidecar_path(db_path).exists()
    {
        return Err(StorageError::Invalid(
            "MIGRATION_ERR:pending: 数据库待确认迁移，自动记账已暂停".into(),
        ));
    }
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
        None,
        now_ms,
        lang,
    )
    .map_err(ConfirmDraftError::into_storage_error)
}

/// 确认草稿的写入门禁（C6 旧非 RMB 待审计门）与 OCR 侧键校验。
///
/// 必须在写事务内调用；抢占冲突回滚后的 tx2 也再次调用，关闭回滚到重开事务间的
/// 目标账本/侧键 TOCTOU 窗口。目标账本行不存在统一按 `CurrencyUnavailable`（码 3）
/// 处理（旧非 OCR 草稿同样走此语义，已在 ADR-0079 记录）。
fn validate_confirm_target(
    conn: &Connection,
    cfg: &AutoConfig,
    draft_id: i64,
) -> Result<(), ConfirmDraftError> {
    // 写入门禁：旧非 RMB 待审计账本只读；目标账本软删返 FX_ERR:book_deleted:（A07）。
    let (currency, audit, book_deleted): (i64, i64, bool) = match conn.query_row(
        "SELECT currency_id, currency_audit, deleted FROM books WHERE id = ?1",
        [cfg.book_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2)? != 0)),
    ) {
        Ok(v) => v,
        Err(rusqlite::Error::QueryReturnedNoRows) => {
            return Err(ConfirmDraftError::CurrencyUnavailable(
                "目标账本不存在，请在自动记账设置里重新选择账本".into(),
            ));
        }
        Err(e) => return Err(ConfirmDraftError::from(e)),
    };
    if book_deleted {
        return Err(ConfirmDraftError::BookDeleted(
            "目标账本已删除，请在自动记账设置里重新选择账本".into(),
        ));
    }
    if currency != seed::RMB_ID && audit == 1 {
        return Err(ConfirmDraftError::LegacyAuditPending(
            "legacy non-RMB book awaits currency audit".into(),
        ));
    }
    // OCR 草稿侧键：两个都不存在 → 旧非 OCR 草稿；任一缺失/非法/目标主币不可用 fail-closed。
    let repo = ConfigRepo::new(conn);
    let raw_currency = repo.get(&ocr_draft_currency_key(draft_id))?;
    let raw_book = repo.get(&ocr_draft_book_key(draft_id))?;
    match (raw_currency.as_deref(), raw_book.as_deref()) {
        (None, None) => Ok(()),
        (Some(raw_currency), Some(raw_book)) => {
            let side_currency = if raw_currency.chars().all(|c| c.is_ascii_uppercase())
                && rstar_autoparse::ocr::is_iso_currency_code(raw_currency)
            {
                Some(raw_currency.to_string())
            } else {
                None
            };
            let side_book = if !raw_book.is_empty() && raw_book.chars().all(|c| c.is_ascii_digit())
            {
                raw_book.parse::<i64>().ok().filter(|id| *id >= 0)
            } else {
                None
            };
            let (Some(side_currency), Some(side_book)) = (side_currency, side_book) else {
                return Err(ConfirmDraftError::CurrencyUnavailable(
                    "draft currency side keys malformed".into(),
                ));
            };
            let book_currency = match lookup_book_currency_code(conn, cfg.book_id) {
                Ok(Some(code)) => code,
                Ok(None) | Err(_) => {
                    return Err(ConfirmDraftError::CurrencyUnavailable(
                        "target book main currency unavailable".into(),
                    ));
                }
            };
            if cfg.book_id != side_book || book_currency != side_currency {
                return Err(ConfirmDraftError::BookCurrencyMismatch(
                    "draft book or currency no longer matches target book".into(),
                ));
            }
            Ok(())
        }
        _ => Err(ConfirmDraftError::CurrencyUnavailable(
            "draft currency side keys incomplete".into(),
        )),
    }
}

/// 抢占 claim 冲突后的幂等结算：在 tx2 内重新读取目标账本并重校验 C6/侧键，
/// 再合并照片/备注、清理草稿后返回已确认明细；任一校验失败整事务回滚。
fn reconcile_confirmed_claim_on(
    conn: &Connection,
    draft_id: i64,
    confirmed_key: &str,
    photos: Option<&str>,
    remark: &str,
    now_ms: TimestampMs,
) -> Result<StoreResult, ConfirmDraftError> {
    let tx2 = rusqlite::Transaction::new_unchecked(conn, rusqlite::TransactionBehavior::Immediate)?;
    let cfg2 = auto_config(&tx2)?;
    validate_confirm_target(&tx2, &cfg2, draft_id)?;
    let Some(id) = confirmed_detail(&tx2, confirmed_key)? else {
        return Err(StorageError::Invalid("草稿正在确认或已失效，请稍后重试".into()).into());
    };
    if photos.is_some() {
        merge_panel_photo_and_remark_on(&tx2, id, cfg2.book_id, photos, remark, now_ms)?;
    }
    delete_draft(&tx2, draft_id)?;
    tx2.commit()?;
    Ok(StoreResult::Stored {
        detail_id: id,
        notice: String::new(),
    })
}

/// 连接级 [`confirm_draft`]（bridge 全局连接直接用）。
///
/// `photos_img_json` 是面板照片最终 `{"s":[...]}`（无照片 `None`）；在任何事务/
/// claim 写入前先校验备注长度与照片 key（只接受当前账本 `panel_<token>_<seq>.jpg`）。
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
    photos_img_json: Option<&str>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, ConfirmDraftError> {
    confirm_draft_on_at(
        conn,
        draft_id,
        kind,
        amount_cents,
        category_id,
        account_id,
        target_account_id,
        remark,
        photos_img_json,
        None,
        now_ms,
        lang,
    )
}

/// 连接级 [`confirm_draft_on`]，可显式指定确认时间（分钟整点或保留历史毫秒）。
///
/// `Some(ms)` 只校验 `ms > 0`，不要求分钟整除；`None` 保留草稿原 `time_ms > 0`，
/// 否则回退 `now_ms`（并要求 `now_ms > 0`）。校验失败在 claim/写入前拒绝，
/// 或回滚事务，不残留 claim。
#[allow(clippy::too_many_arguments)]
pub fn confirm_draft_on_at(
    conn: &Connection,
    draft_id: i64,
    kind: i32,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: &str,
    photos_img_json: Option<&str>,
    occurred_at_ms: Option<i64>,
    now_ms: TimestampMs,
    lang: Lang,
) -> Result<StoreResult, ConfirmDraftError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()).into());
    }
    if !(0..=2).contains(&kind) {
        return Err(StorageError::Invalid(format!("非法账单类型: {kind}")).into());
    }
    let requested_time_ms = match occurred_at_ms {
        Some(ms) if ms > 0 => Some(ms),
        Some(_) => return Err(StorageError::Invalid("草稿时间无效".into()).into()),
        None => None,
    };
    // 与 store_once 一致用 IMMEDIATE：并发确认（悬浮窗短连接 + Flutter 连接）
    // 若在 DEFERRED 下先读后写，后写者会直接 SQLITE_BUSY_SNAPSHOT。
    let tx = rusqlite::Transaction::new_unchecked(conn, rusqlite::TransactionBehavior::Immediate)?;
    let cfg = auto_config(&tx)?;
    validate_confirm_target(&tx, &cfg, draft_id)?;
    if remark.trim().chars().count() > MAX_PANEL_REMARK_CHARS {
        return Err(StorageError::Invalid("备注过长".into()).into());
    }
    let photos = crate::panel_photo::validate_final_photos_json(cfg.book_id, photos_img_json)
        .map_err(crate::panel_photo::photo_err_to_storage)?;
    let confirmed_key = format!("{CONFIRMED_PREFIX}{draft_id}");
    // RP-21：重复/并发确认幂等返回第一次的明细 id；必须先过侧键校验并清理侧键/草稿。
    if let Some(id) = confirmed_detail(&tx, &confirmed_key)? {
        if photos.is_some() {
            merge_panel_photo_and_remark_on(
                &tx,
                id,
                cfg.book_id,
                photos.as_deref(),
                remark,
                now_ms,
            )?;
        }
        delete_draft(&tx, draft_id)?;
        tx.commit()?;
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
            // 回滚后到 tx2 之间仍可能有并发写者切换目标账本/改侧键：tx2 内重校验。
            return reconcile_confirmed_claim_on(
                conn,
                draft_id,
                &confirmed_key,
                photos.as_deref(),
                remark,
                now_ms,
            );
        }
        Err(e) => return Err(e.into()),
    }
    let Some(draft) = get_draft(&tx, draft_id)? else {
        return Err(StorageError::Invalid(format!("草稿不存在: {draft_id}")).into());
    };
    let detail_time_ms = match requested_time_ms {
        Some(ms) => ms,
        None if draft.time_ms > 0 => draft.time_ms,
        None => {
            if now_ms <= 0 {
                tx.rollback()?;
                return Err(StorageError::Invalid("草稿时间无效".into()).into());
            }
            now_ms
        }
    };
    let accounts = AccountRepo::new(&tx).list_by_book(cfg.book_id)?;
    // 账户必须属于当前账本：面板回传的 id 可能已过期/来自其它账本（2026-12-09 审查）。
    let acc = if account_id > 0 {
        if !accounts.iter().any(|a| a.id == account_id) {
            return Err(StorageError::Invalid("所选账户不属于当前账本".into()).into());
        }
        Some(account_id)
    } else {
        // 识别不到就留空（用户之后可补），不再静默落到「账本第一个账户」。
        resolve_account(
            &tx,
            &accounts,
            &draft.pkg,
            &draft.account_name,
            cfg.default_account_id,
        )
    };
    let target = if kind == 2 {
        // 转账必须两端都有账户：只有目标账户时余额会单边增加（与 map_draft_with 同约束）。
        let source = acc.ok_or_else(|| StorageError::Invalid("请选择转出账户".into()))?;
        let t = if target_account_id > 0 {
            if !accounts.iter().any(|a| a.id == target_account_id) {
                return Err(StorageError::Invalid("所选转入账户不属于当前账本".into()).into());
            }
            target_account_id
        } else {
            resolve_account(&tx, &accounts, &draft.pkg, &draft.target_name, 0)
                .ok_or_else(|| StorageError::Invalid("请选择转入账户".into()))?
        };
        if t == source {
            return Err(StorageError::Invalid("转出与转入账户相同".into()).into());
        }
        Some(t)
    } else {
        None
    };
    // 分类：面板显式选择优先；否则按引擎识别的分类名回查（草稿箱「保存」路径）
    let (group_id, category_id, category_name) = if category_id > 0 {
        let c = CategoryRepo::new(&tx).get_category(category_id)?;
        // 分类也必须未删除、属于本账本且与账单类型一致，避免面板回传脏 id 写坏统计。
        if c.deleted || c.book_id != cfg.book_id || c.detail_type != kind {
            return Err(StorageError::Invalid("所选分类不属于当前账本或账单类型".into()).into());
        }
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
        time_ms: detail_time_ms,
        amount_cents,
        currency_id: seed::RMB_ID,
        currency_rate_x1000: 1000,
        group_id,
        category_id,
        account_id: acc,
        target_account_id: target,
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        img_json: photos.clone(),
        last_update_ms: now_ms,
        // 订单号与 CSV 导入共用唯一索引：同订单已存在时下面按幂等处理。
        import_row_key: draft_row_key(&tx, draft_id)?,
        ..Default::default()
    };
    let inserted = DetailRepo::new(&tx).insert(&detail);
    let detail_id = match inserted {
        Ok(id) => {
            DetailRepo::new(&tx).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            id
        }
        Err(e) => {
            // 与 store_once 同口径：只有「同 book_id + 同 import_row_key」的冲突
            // 才是「这笔已入账」，其余约束错误必须冒泡，不能伪装成重复。
            let unique = matches!(
                &e,
                StorageError::Db(rusqlite::Error::SqliteFailure(f, _))
                    if f.code == rusqlite::ErrorCode::ConstraintViolation
            );
            let existing = if unique {
                detail.import_row_key.as_deref().and_then(|k| {
                    tx.query_row(
                        "SELECT id FROM details
                           WHERE book_id = ?1 AND import_row_key = ?2 AND deleted = 0",
                        rusqlite::params![cfg.book_id, k],
                        |r| r.get::<_, i64>(0),
                    )
                    .ok()
                })
            } else {
                None
            };
            match existing {
                // 该订单号已入账（页面/通知/CSV 已先记）：删掉草稿，返回已存在的明细，
                // 用户看到的是「已保存」，账本不会出现第二笔。
                Some(id) => {
                    if photos.is_some() {
                        merge_panel_photo_and_remark_on(
                            &tx,
                            id,
                            cfg.book_id,
                            photos.as_deref(),
                            remark,
                            now_ms,
                        )?;
                    }
                    delete_draft(&tx, draft_id)?;
                    ConfigRepo::new(&tx).set(&confirmed_key, &format!("{now_ms}:{id}"))?;
                    tx.commit()?;
                    return Ok(StoreResult::Stored {
                        detail_id: id,
                        notice: String::new(),
                    });
                }
                None => return Err(e.into()),
            }
        }
    };
    // 用户显式选了账户 → 记住「来源 App + 识别文本 → 账户」，下次识别直接命中。
    if let (Some(a), true) = (acc, account_id > 0) {
        if !draft.account_name.trim().is_empty() {
            let repo = AutoMapRepo::new(&tx);
            repo.upsert(
                automap_kind::ACCOUNT,
                &draft.pkg,
                draft.account_name.trim(),
                a,
                now_ms,
            )?;
            // 前缀族应用（美团等）的不同包名共享同一条学习结果：
            // 只按原始包名写会让 resolve_account 的 app_key 分支永远查不到。
            let app_key = app_key_for_pkg(&draft.pkg);
            if let Some(key) = app_key.filter(|k| *k != draft.pkg) {
                repo.upsert(
                    automap_kind::ACCOUNT,
                    key,
                    draft.account_name.trim(),
                    a,
                    now_ms,
                )?;
            }
        }
    }
    // 余额重算必须冒泡：失败则明细/草稿状态一起回滚，草稿仍可再次确认。
    let a_repo = AccountRepo::new(&tx);
    if let Some(a) = acc {
        a_repo.recalc_balance(a)?;
    }
    if let Some(t) = target {
        a_repo.recalc_balance(t)?;
    }
    delete_draft(&tx, draft_id)?;
    ConfigRepo::new(&tx).set(&confirmed_key, &format!("{now_ms}:{detail_id}"))?;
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

/// 面板备注/合并后备注的字符上限。
const MAX_PANEL_REMARK_CHARS: usize = 20_000;

/// 幂等/重复订单分支：把面板照片与备注合并进已有明细（不新插、不改金额/账户等）。
///
/// 照片按确定性 key 精确字符串去重追加（旧 key 原样保留）；备注空不覆盖、已包含
/// 新值不重复、否则以全角分号追加；合并后超 20,000 字符或照片 JSON 超 20,000 字节
/// 返回 `Invalid` 由调用方回滚。
fn merge_panel_photo_and_remark_on(
    tx: &Connection,
    detail_id: i64,
    expected_book_id: i64,
    photos: Option<&str>,
    remark: &str,
    _now_ms: TimestampMs,
) -> Result<(), StorageError> {
    if remark.trim().chars().count() > MAX_PANEL_REMARK_CHARS {
        return Err(StorageError::Invalid("备注过长".into()));
    }
    let detail = DetailRepo::new(tx).get(detail_id).map_err(|e| match e {
        StorageError::NotFound(..) => StorageError::Invalid("对应明细不存在或已删除".into()),
        other => other,
    })?;
    if detail.deleted || detail.book_id != expected_book_id {
        return Err(StorageError::Invalid("对应明细不存在或已删除".into()));
    }
    let merged_photos = match photos {
        Some(raw) => {
            let new_json =
                crate::panel_photo::validate_final_photos_json(expected_book_id, Some(raw))
                    .map_err(crate::panel_photo::photo_err_to_storage)?;
            match new_json {
                Some(new_json) => {
                    let mut keys = match detail.img_json.as_deref() {
                        Some(old) if !old.trim().is_empty() => {
                            crate::panel_photo::decode_photo_paths(old)
                                .ok_or_else(|| StorageError::Invalid("已有图片数据非法".into()))?
                        }
                        _ => Vec::new(),
                    };
                    let new_keys = crate::panel_photo::decode_photo_paths(&new_json)
                        .ok_or_else(|| StorageError::Invalid("照片数据非法".into()))?;
                    for key in new_keys {
                        if !keys.contains(&key) {
                            keys.push(key);
                        }
                    }
                    let encoded = crate::panel_photo::encode_photo_paths(&keys);
                    if encoded.len() > crate::panel_photo::MAX_PHOTOS_JSON_BYTES {
                        return Err(StorageError::Invalid("照片数据过长".into()));
                    }
                    Some(encoded)
                }
                // 空 Some（""/{"s":[]}）等同 None：仍继续合并备注，不改 img_json。
                None => detail.img_json.clone(),
            }
        }
        None => detail.img_json.clone(),
    };
    let old_remark = detail.remark.as_deref().unwrap_or("").trim().to_string();
    let trimmed = remark.trim();
    let merged_remark = if trimmed.is_empty() || old_remark.contains(trimmed) {
        detail.remark.clone()
    } else if old_remark.is_empty() {
        Some(trimmed.to_string())
    } else {
        let joined = format!("{old_remark}；{trimmed}");
        if joined.chars().count() > MAX_PANEL_REMARK_CHARS {
            return Err(StorageError::Invalid("备注过长".into()));
        }
        Some(joined)
    };
    if merged_photos != detail.img_json || merged_remark != detail.remark {
        tx.execute(
            "UPDATE details SET img_json = ?1, remark = ?2 WHERE id = ?3",
            rusqlite::params![merged_photos, merged_remark, detail_id],
        )?;
    }
    Ok(())
}

/// 读取已确认草稿对应的明细 id（无则 None）。
///
/// 值形如 `{确认时刻}:{detail_id}`：带时间戳才能被 `prune_auto_events` 按 TTL 清理，
/// 否则纯数字会被当成毫秒时间戳立刻删掉、幂等确认失效。
fn confirmed_detail(conn: &Connection, key: &str) -> Result<Option<i64>, StorageError> {
    Ok(ConfigRepo::new(conn)
        .get(key)?
        .and_then(|v| v.rsplit(':').next().and_then(|s| s.parse::<i64>().ok())))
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

/// 快速记账结果码（ADR-0066，JNI 返回给 Java；改值前先改 ADR）。
///
/// 只在 Android JNI 与宿主单测使用；宿主编译（非测试）无调用点。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub mod quick_result {
    /// 成功。
    pub const OK: i32 = 0;
    /// 金额无效（<= 0）。
    pub const AMOUNT: i32 = 1;
    /// 账本已切换/不存在/非人民币。
    pub const BOOK: i32 = 2;
    /// 账户或分类不属于该账本。
    pub const REFS: i32 = 3;
    /// 分类与收支类型不一致。
    pub const CATEGORY: i32 = 4;
    /// 转账缺对方账户或两端相同。
    pub const TRANSFER: i32 = 5;
    /// 存储/数据库错误。
    pub const STORAGE: i32 = 6;
    /// 其它参数非法。
    pub const PARAM: i32 = 7;
}

/// 快速记账失败：结果码 + 原始错误（日志/单测用，用户原因由 Java 按码本地化）。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
#[derive(Debug, thiserror::Error)]
#[error("quick entry failed (code {code}): {source}")]
pub struct QuickEntryError {
    /// [`quick_result`] 中的结果码。
    pub code: i32,
    /// 底层错误。
    #[source]
    pub source: StorageError,
}

#[cfg_attr(not(target_os = "android"), allow(dead_code))]
impl QuickEntryError {
    fn new(code: i32, msg: &str) -> Self {
        Self {
            code,
            source: StorageError::Invalid(msg.to_string()),
        }
    }

    fn storage(code: i32, source: StorageError) -> Self {
        Self { code, source }
    }
}

/// 校验快速记账目标账本仍是当前活动账本、存在且可写（非旧非 RMB 待审计只读）。
///
/// 供 JNI 在落盘照片前提前确定期望账本，`quick_entry_on` 内部复用同一口径。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub(crate) fn validate_quick_book(conn: &Connection, book_id: i64) -> Result<(), QuickEntryError> {
    if book_id != current_book_id(conn) {
        return Err(QuickEntryError::new(
            quick_result::BOOK,
            "current book changed",
        ));
    }
    let row: Option<(i64, i64)> = conn
        .query_row(
            "SELECT currency_id, currency_audit FROM books WHERE id = ?1 AND deleted = 0",
            [book_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(|e| QuickEntryError::storage(quick_result::STORAGE, e.into()))?;
    let Some((currency, audit)) = row else {
        return Err(QuickEntryError::new(
            quick_result::BOOK,
            "current book missing",
        ));
    };
    if currency != seed::RMB_ID && audit == 1 {
        return Err(QuickEntryError::new(
            quick_result::BOOK,
            "legacy non-RMB book awaits currency audit",
        ));
    }
    Ok(())
}

/// UTC 日期 `YYYY-MM-DD`（自动记账直记 identity 只用它满足日期格式校验）。
#[allow(dead_code)]
fn utc_date_string(ms: i64) -> String {
    let (y, m, d) = rstar_storage::timeutil::civil_from_days(ms.div_euclid(86_400_000));
    format!("{y:04}-{m:02}-{d:02}")
}

/// 快速记账（通知常驻栏「+」）：当前账本手工入库，无草稿、无通知、无幂等键。
///
/// 面板回传的 `book_id` 在真正写入前再核对一次：通知里的面板可能停留过账本切换，
/// 过期 bookId 必须拒绝而不是写进另一个账本。`photos_img_json` 为已 materialize
/// 的最终 `{"s":[...]}`（无照片 `None`），与明细插入同事务写入 `img_json`。
///
/// 校验顺序与 [`crate::api::save_detail_full_on`] 一致：账本 → 引用归属 → 分类类型 →
/// 照片/备注参数 → 手工入库（内部同事务重算余额）。
#[allow(dead_code)]
#[allow(clippy::too_many_arguments)]
pub(crate) fn quick_entry_on(
    conn: &Connection,
    book_id: i64,
    kind: i32,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: &str,
    photos_img_json: Option<&str>,
    now_ms: TimestampMs,
) -> Result<i64, QuickEntryError> {
    quick_entry_on_at(
        conn,
        book_id,
        kind,
        amount_cents,
        category_id,
        account_id,
        target_account_id,
        remark,
        photos_img_json,
        now_ms,
        &utc_date_string(now_ms),
        now_ms,
    )
}

/// 快速记账（显式发生时间与本地日期）：详情写入 `occurred_at_ms`，汇率解析用
/// 调用方传入的本地日历日 `local_date`，审计 `last_update_ms` 用 `now_ms`。
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn quick_entry_on_at(
    conn: &Connection,
    book_id: i64,
    kind: i32,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: &str,
    photos_img_json: Option<&str>,
    occurred_at_ms: i64,
    local_date: &str,
    now_ms: TimestampMs,
) -> Result<i64, QuickEntryError> {
    if occurred_at_ms <= 0 {
        return Err(QuickEntryError::new(
            quick_result::PARAM,
            "invalid occurred_at_ms",
        ));
    }
    if !crate::fx::is_valid_local_date(local_date) {
        return Err(QuickEntryError::new(
            quick_result::PARAM,
            "invalid local_date",
        ));
    }
    validate_quick_book(conn, book_id)?;
    if !(0..=2).contains(&kind) {
        return Err(QuickEntryError::new(
            quick_result::PARAM,
            "invalid detail type",
        ));
    }
    if amount_cents <= 0 {
        return Err(QuickEntryError::new(
            quick_result::AMOUNT,
            "amount must be positive",
        ));
    }
    ensure_detail_refs_in_book(conn, book_id, account_id, target_account_id, 0, category_id)
        .map_err(|e| QuickEntryError::storage(quick_result::REFS, e))?;
    let group_id = if category_id > 0 {
        let category = CategoryRepo::new(conn)
            .get_category(category_id)
            .map_err(|e| QuickEntryError::storage(quick_result::REFS, e))?;
        if category.detail_type != kind {
            return Err(QuickEntryError::new(
                quick_result::CATEGORY,
                "category type mismatch",
            ));
        }
        category.group_id
    } else {
        0
    };
    let accounts = AccountRepo::new(conn)
        .list_by_book(book_id)
        .map_err(|e| QuickEntryError::storage(quick_result::STORAGE, e))?;
    let account_id = if account_id > 0 {
        account_id
    } else {
        quick_default_account(conn, book_id, &accounts)
    };
    if kind == detail_type::TRANSFER {
        if target_account_id <= 0 {
            return Err(QuickEntryError::new(
                quick_result::TRANSFER,
                "transfer target missing",
            ));
        }
        if target_account_id == account_id {
            return Err(QuickEntryError::new(
                quick_result::TRANSFER,
                "transfer accounts are the same",
            ));
        }
    }
    if remark.trim().chars().count() > MAX_PANEL_REMARK_CHARS {
        return Err(QuickEntryError::new(quick_result::PARAM, "remark too long"));
    }
    let photos = crate::panel_photo::validate_final_photos_json(book_id, photos_img_json).map_err(
        |error| match error {
            crate::panel_photo::PhotoError::Param(message) => {
                QuickEntryError::new(quick_result::PARAM, &message)
            }
            crate::panel_photo::PhotoError::Storage(storage) => {
                QuickEntryError::storage(quick_result::STORAGE, storage)
            }
        },
    )?;
    crate::api_impl::detail::insert_manual_on_at(
        conn,
        kind,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        target_account_id,
        occurred_at_ms,
        now_ms,
        remark.to_string(),
        seed::RMB_ID,
        local_date,
        photos,
    )
    .map_err(|e| QuickEntryError::storage(quick_result::STORAGE, e))
}

/// 快速记账默认账户：按账本动态键 `create_default_account_<bookId>` 读取；
/// 缺失或不属于该账本时回退该账本首个账户（A15）。
fn quick_default_account(conn: &Connection, book_id: i64, accounts: &[Account]) -> i64 {
    let preferred = default_account_for_book(conn, book_id).unwrap_or(0);
    if preferred > 0 && accounts.iter().any(|a| a.id == preferred) {
        preferred
    } else {
        accounts.first().map(|a| a.id).unwrap_or(0)
    }
}

/// 面板内部 JSON 协议版本：`rstar/record_panel` open 消息与 payload 双端校验用。
pub const PANEL_PROTOCOL_VERSION: u32 = 1;
/// 面板内部 JSON schema 版本：新增字段时递增，不改 JNI/FRB 公开签名。
pub const PANEL_SCHEMA_VERSION: u32 = 2;

const PANEL_RECENT_REMARK_LIMIT: i64 = 10;
const PANEL_COMMON_CATEGORY_DEFAULT: i64 = 8;
const PANEL_COMMON_CATEGORY_MIN: i64 = 4;
const PANEL_COMMON_CATEGORY_MAX: i64 = 12;

fn lang_tag(lang: Lang) -> &'static str {
    match lang {
        Lang::Zh => "zh",
        Lang::En => "en",
    }
}

/// 面板打开时刻截断到分钟整点（与 Java `Math.floorMod` 一致）。
fn panel_open_ms(now_ms: i64) -> i64 {
    now_ms - now_ms.rem_euclid(60_000)
}

/// 分类对象 JSON（面板 `categories` 与预排 `commonCategories` 共用同一形状）。
fn category_obj_json(category: &Category, group: &CategoryGroup) -> String {
    format!(
        "{{\"id\":{},\"name\":\"{}\",\"groupId\":{},\"groupName\":\"{}\",\
          \"icon\":\"{}\",\"color\":\"{}\"}}",
        category.id,
        json_escape(&category.name),
        category.group_id,
        json_escape(&group.name),
        json_escape(category.icon.as_deref().unwrap_or("")),
        json_escape(category.color.as_deref().unwrap_or("")),
    )
}

/// 账户对象 JSON：除旧 `id/name` 外补首页 `AccountPickerSheet` 显示所需字段。
fn account_obj_json(account: &Account) -> String {
    format!(
        "{{\"id\":{},\"name\":\"{}\",\"kind\":{},\"balanceCents\":{}}}",
        account.id,
        json_escape(&account.name),
        account.kind,
        account.balance_cents,
    )
}

/// 配置布尔口径与 Flutter `ThemeController._parseBit` 一致：仅 `"1"`/`"0"` 生效。
fn parse_panel_config_bit(raw: Option<&str>, fallback: bool) -> bool {
    match raw {
        Some("1") => true,
        Some("0") => false,
        _ => fallback,
    }
}

/// 规范化字体档（与 Flutter `normalizeFontScaleMode` 同规则）。
fn normalize_panel_font_scale_mode(raw: &str) -> &'static str {
    match raw {
        "system" => "system",
        "fixed_xs" => "fixed_xs",
        "fixed_s" => "fixed_s",
        "fixed_m" => "fixed_m",
        "fixed_l" => "fixed_l",
        "fixed_xl" => "fixed_xl",
        "fixed_small" => "fixed_m",
        "fixed_large" => "fixed_l",
        _ => "fixed_m",
    }
}

/// 有效字体档：优先 `font_scale_mode`，缺失时按 Flutter 同规则迁移旧 `font_scale`。
fn panel_font_scale_mode(conn: &Connection) -> Result<&'static str, StorageError> {
    let repo = ConfigRepo::new(conn);
    let raw = repo.get(CONFIG_FONT_SCALE_MODE)?.unwrap_or_default();
    if !raw.is_empty() {
        return Ok(normalize_panel_font_scale_mode(&raw));
    }
    let legacy = repo.get(CONFIG_LEGACY_FONT_SCALE)?.unwrap_or_default();
    Ok(if legacy == "large" {
        "fixed_l"
    } else {
        "fixed_m"
    })
}

/// 外观快照 JSON：与首页 `ThemeSettings` 同键同默认，由 Dart 共享 helper 解析。
fn panel_appearance_json(
    conn: &Connection,
    lang: Lang,
    swap_amount_colors: bool,
) -> Result<String, StorageError> {
    let repo = ConfigRepo::new(conn);
    let theme_mode = match repo.get(CONFIG_THEME_MODE)?.as_deref() {
        Some("light") => "light",
        Some("dark") => "dark",
        _ => "system",
    };
    let dynamic_theme = parse_panel_config_bit(repo.get(CONFIG_DYNAMIC_THEME)?.as_deref(), false);
    let seed_color = repo
        .get(CONFIG_THEME_SEED)?
        .and_then(|raw| raw.parse::<i64>().ok())
        .unwrap_or(0);
    let font_scale_mode = panel_font_scale_mode(conn)?;
    let app_language = match repo.get(CONFIG_APP_LANGUAGE)?.as_deref() {
        Some("zh") => "zh",
        Some("en") => "en",
        _ => "system",
    };
    Ok(format!(
        "{{\"themeMode\":\"{}\",\"dynamicTheme\":{},\"seedColor\":{},\
          \"amountColorSwap\":{},\"fontScaleMode\":\"{}\",\"lang\":\"{}\",\
          \"appLanguage\":\"{}\"}}",
        theme_mode,
        dynamic_theme,
        seed_color,
        swap_amount_colors,
        font_scale_mode,
        lang_tag(lang),
        app_language,
    ))
}

/// 常用分类数量：默认 8，clamp 到 4..12（与 Flutter `CreatePage` 相同）。
fn panel_common_category_count(conn: &Connection) -> Result<i64, StorageError> {
    let raw = ConfigRepo::new(conn)
        .get(CONFIG_CREATE_COMMON_CATEGORY_COUNT)?
        .unwrap_or_default();
    Ok(raw
        .parse::<i64>()
        .unwrap_or(PANEL_COMMON_CATEGORY_DEFAULT)
        .clamp(PANEL_COMMON_CATEGORY_MIN, PANEL_COMMON_CATEGORY_MAX))
}

fn skip_json_whitespace(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    while chars.peek().is_some_and(|c| c.is_whitespace()) {
        chars.next();
    }
}

fn read_json_hex4(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) -> Option<u32> {
    let mut value = 0_u32;
    for _ in 0..4 {
        let digit = chars.next()?.to_digit(16)?;
        value = (value << 4) | digit;
    }
    Some(value)
}

fn parse_panel_json_string(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) -> Option<String> {
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => {
                let escape = chars.next()?;
                match escape {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    '/' => out.push('/'),
                    'b' => out.push('\u{0008}'),
                    'f' => out.push('\u{000C}'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    'u' => {
                        let hi = read_json_hex4(chars)?;
                        if (0xD800..=0xDBFF).contains(&hi) {
                            if chars.next()? != '\\' || chars.next()? != 'u' {
                                return None;
                            }
                            let lo = read_json_hex4(chars)?;
                            if !(0xDC00..=0xDFFF).contains(&lo) {
                                return None;
                            }
                            let code = 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
                            out.push(char::from_u32(code)?);
                        } else if (0xDC00..=0xDFFF).contains(&hi) {
                            return None;
                        } else {
                            out.push(char::from_u32(hi)?);
                        }
                    }
                    _ => return None,
                }
            }
            c if (c as u32) < 0x20 => return None,
            c => out.push(c),
        }
    }
    None
}

/// 解析设置里的 `create_common_remarks`（JSON 字符串数组）；脏值按首页规则忽略。
fn parse_panel_common_remarks(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    let Some(inner) = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
        return Vec::new();
    };
    let mut chars = inner.chars().peekable();
    skip_json_whitespace(&mut chars);
    if chars.peek().is_none() {
        return Vec::new();
    }
    let mut out = Vec::new();
    loop {
        skip_json_whitespace(&mut chars);
        if chars.next() != Some('"') {
            return Vec::new();
        }
        let Some(value) = parse_panel_json_string(&mut chars) else {
            return Vec::new();
        };
        out.push(value);
        skip_json_whitespace(&mut chars);
        match chars.next() {
            None => break,
            Some(',') => continue,
            _ => return Vec::new(),
        }
    }
    out
}

/// 最近备注与首页同源：`loadRecentRemarks`（limit=10）后按设置常用备注去重保序合并。
fn panel_recent_remarks(conn: &Connection, book_id: i64) -> Result<Vec<String>, StorageError> {
    let mut remarks = SearchRepo::new(conn).recent_remarks(book_id, PANEL_RECENT_REMARK_LIMIT)?;
    let raw = ConfigRepo::new(conn)
        .get(CONFIG_CREATE_COMMON_REMARKS)?
        .unwrap_or_default();
    for item in parse_panel_common_remarks(&raw) {
        let trimmed = item.trim().to_string();
        if trimmed.is_empty() || remarks.contains(&trimmed) {
            continue;
        }
        remarks.push(trimmed);
    }
    Ok(remarks)
}

struct PanelCategoryJson {
    categories_json: String,
    common_categories_json: String,
}

/// 四档分类全量 + 支出/收入各一份预排常用分类。
///
/// 组序按 `type_groups ORDER BY sort, id`，组内按 `categories ORDER BY common_sort, sort, id`
/// 展平取前 N；不做全局 `common_sort` 排序（与首页 `CreatePage` 精确一致）。
fn build_panel_category_json(
    conn: &Connection,
    book_id: i64,
    common_limit: i64,
) -> Result<PanelCategoryJson, StorageError> {
    let repo = CategoryRepo::new(conn);
    let mut categories_json = String::new();
    let mut common_expense: Vec<String> = Vec::new();
    let mut common_income: Vec<String> = Vec::new();
    for (index, dt) in [
        detail_type::EXPENSE,
        detail_type::INCOME,
        detail_type::TRANSFER,
        detail_type::BORROW,
    ]
    .iter()
    .enumerate()
    {
        if index > 0 {
            categories_json.push(',');
        }
        categories_json.push_str(&format!("\"{dt}\":["));
        let mut first = true;
        for group in repo.list_groups(book_id, *dt)? {
            for category in repo.list_categories_by_group(group.id)? {
                let obj = category_obj_json(&category, &group);
                if !first {
                    categories_json.push(',');
                }
                first = false;
                if *dt == detail_type::EXPENSE && (common_expense.len() as i64) < common_limit {
                    common_expense.push(obj.clone());
                } else if *dt == detail_type::INCOME && (common_income.len() as i64) < common_limit
                {
                    common_income.push(obj.clone());
                }
                categories_json.push_str(&obj);
            }
        }
        categories_json.push(']');
    }
    let common_categories_json = format!(
        "{{\"0\":[{}],\"1\":[{}]}}",
        common_expense.join(","),
        common_income.join(",")
    );
    Ok(PanelCategoryJson {
        categories_json,
        common_categories_json,
    })
}

struct PanelCommonData {
    swap_amount_colors: bool,
    accounts_json: String,
    categories_json: String,
    fields_json: String,
}

fn panel_common_data(
    conn: &Connection,
    book_id: i64,
    accounts: &[Account],
    lang: Lang,
    now_ms: i64,
) -> Result<PanelCommonData, StorageError> {
    let repo = ConfigRepo::new(conn);
    let swap_amount_colors =
        parse_panel_config_bit(repo.get(CONFIG_AMOUNT_COLOR_SWAP)?.as_deref(), true);
    let appearance_json = panel_appearance_json(conn, lang, swap_amount_colors)?;
    let common_category_count = panel_common_category_count(conn)?;
    let categories = build_panel_category_json(conn, book_id, common_category_count)?;
    let accounts_json = accounts
        .iter()
        .map(account_obj_json)
        .collect::<Vec<_>>()
        .join(",");
    let recent_remarks = panel_recent_remarks(conn, book_id)?;
    let recent_remarks_json = recent_remarks
        .iter()
        .map(|remark| format!("\"{}\"", json_escape(remark)))
        .collect::<Vec<_>>()
        .join(",");
    let fields_json = format!(
        "\"protocolVersion\":{},\"schemaVersion\":{},\"panelOpenMs\":{},\
          \"commonCategoryCount\":{},\"commonCategories\":{},\
          \"recentRemarks\":[{}],\"appearance\":{}",
        PANEL_PROTOCOL_VERSION,
        PANEL_SCHEMA_VERSION,
        panel_open_ms(now_ms),
        common_category_count,
        categories.common_categories_json,
        recent_remarks_json,
        appearance_json,
    );
    Ok(PanelCommonData {
        swap_amount_colors,
        accounts_json,
        categories_json: categories.categories_json,
        fields_json,
    })
}

/// 快速记账面板数据（无草稿）：当前账本、默认账户、四档分类。
///
/// 与自动草稿面板共用同一套 JSON 结构，Java 侧只按 `"quick": true` 分支出快速语义；
/// 不读 `auto_config`（通知「+」必须记到用户当前正在看的账本，而不是自动记账配置本）。
fn quick_panel_json_at(conn: &Connection, lang: Lang, now_ms: i64) -> Result<String, StorageError> {
    let book_id = current_book_id(conn);
    let book = BookRepo::new(conn).get(book_id)?;
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    let account_id = quick_default_account(conn, book_id, &accounts);
    let common = panel_common_data(conn, book_id, &accounts, lang, now_ms)?;
    Ok(format!(
        "{{{},\"quick\":true,\"draftId\":0,\"bookId\":{},\"bookName\":\"{}\",\"kind\":0,\
          \"amountCents\":0,\"timeMs\":0,\"accountId\":{},\"targetAccountId\":0,\
          \"swapAmountColors\":{},\"categoryName\":\"\",\"remark\":\"\",\
          \"suggestedCategoryId\":0,\"suggestedCategoryName\":\"\",\
          \"accounts\":[{}],\"categories\":{{{}}},\
          \"lang\":\"{}\"}}",
        common.fields_json,
        book_id,
        json_escape(&book.name),
        account_id,
        common.swap_amount_colors,
        common.accounts_json,
        common.categories_json,
        lang_tag(lang),
    ))
}

/// 悬浮窗数据（JSON）：草稿 + 账本 + 账户 + 四档分类 + v2 展示合同字段。
///
/// `draft_id == 0` 为通知常驻栏「+」的快速面板（无草稿，ADR-0066），其余仍是
/// 自动记账草稿面板。
///
/// Java 侧只负责渲染与回传选择（不查库、不拼账务语义）。`lang` 与通知文案同源：
/// 系统语言为英文时面板不应还是中文。
pub fn panel_json(conn: &Connection, draft_id: i64, lang: Lang) -> Result<String, StorageError> {
    panel_json_at(conn, draft_id, lang, crate::api::wall_clock_ms())
}

/// 带显式打开时刻的 [`panel_json`]（JNI 与测试复用同一 `now_ms` 计算 `panelOpenMs`）。
pub(crate) fn panel_json_at(
    conn: &Connection,
    draft_id: i64,
    lang: Lang,
    now_ms: i64,
) -> Result<String, StorageError> {
    if draft_id == 0 {
        return quick_panel_json_at(conn, lang, now_ms);
    }
    let cfg = auto_config(conn)?;
    let draft = get_draft(conn, draft_id)?
        .ok_or_else(|| StorageError::Invalid(format!("草稿不存在: {draft_id}")))?;
    let book = BookRepo::new(conn).get(cfg.book_id)?;
    let accounts = AccountRepo::new(conn).list_by_book(cfg.book_id)?;
    let acc = resolve_account(
        conn,
        &accounts,
        &draft.pkg,
        &draft.account_name,
        cfg.default_account_id,
    )
    .unwrap_or(0);
    let target = if draft.kind == 2 {
        resolve_account(conn, &accounts, &draft.pkg, &draft.target_name, 0).unwrap_or(0)
    } else {
        0
    };
    let (suggested_category_id, suggested_category_name) = if draft.category_name.trim().is_empty()
    {
        (0_i64, String::new())
    } else {
        match CategoryRepo::new(conn).resolve_category(
            cfg.book_id,
            draft.kind,
            &draft.category_name,
            None,
        )? {
            CategoryMatch::One(category) if category.id > 0 => (category.id, category.name),
            _ => (0, String::new()),
        }
    };
    let common = panel_common_data(conn, cfg.book_id, &accounts, lang, now_ms)?;
    Ok(format!(
        "{{{},\"suggestedCategoryId\":{},\"suggestedCategoryName\":\"{}\",\
          \"draftId\":{},\"bookId\":{},\"bookName\":\"{}\",\"kind\":{},\"amountCents\":{},\"timeMs\":{},\
          \"accountId\":{},\"targetAccountId\":{},\"swapAmountColors\":{},\
          \"categoryName\":\"{}\",\"remark\":\"{}\",\
          \"accounts\":[{}],\"categories\":{{{}}},\
          \"lang\":\"{}\"}}",
        common.fields_json,
        suggested_category_id,
        json_escape(&suggested_category_name),
        draft.id,
        cfg.book_id,
        json_escape(&book.name),
        draft.kind,
        draft.amount_cents,
        draft.time_ms,
        acc,
        target,
        common.swap_amount_colors,
        json_escape(&draft.category_name),
        json_escape(&draft.note),
        common.accounts_json,
        common.categories_json,
        lang_tag(lang),
    ))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)] // 测试断言允许 unwrap/expect
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    fn official_v2_packs() -> &'static [rstar_autoparse::V2CompiledPack] {
        static PACKS: std::sync::OnceLock<Vec<rstar_autoparse::V2CompiledPack>> =
            std::sync::OnceLock::new();
        PACKS.get_or_init(|| {
            let raw = include_bytes!("../../../rules-source/official-v2.json");
            let text = std::str::from_utf8(raw).expect("official-v2.json utf8");
            let doc = rstar_autoparse::v1json::parse(text).expect("parse official-v2.json");
            let pack = rstar_autoparse::v2compile::compile_v2_pack(&doc)
                .expect("compile official-v2.json");
            assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
            vec![pack]
        })
    }

    fn parse_a11y_with_official_v2(
        package: &str,
        activity: &str,
        texts: &[String],
        now_ms: i64,
        hour: u32,
    ) -> rstar_autoparse::ParseOutcome {
        parse_a11y_with_official_v2_versioned(
            package,
            activity,
            texts,
            now_ms,
            hour,
            rstar_autoparse::VersionInfo::default(),
        )
    }

    fn parse_a11y_with_official_v2_versioned(
        package: &str,
        activity: &str,
        texts: &[String],
        now_ms: i64,
        hour: u32,
        version: rstar_autoparse::VersionInfo<'_>,
    ) -> rstar_autoparse::ParseOutcome {
        let candidates = rstar_autoparse::RuleCandidates {
            compat_rules: None,
            subscriptions: official_v2_packs(),
            preferred_pack_id: None,
        };
        rstar_autoparse::parse_candidates_with_overrides(
            rstar_autoparse::PageInput {
                version,
                package,
                activity,
                texts,
                now_ms,
                utc_offset_ms: 0,
                hour,
                extra_ali_activities: &[],
            },
            &candidates,
            &rstar_autoparse::overrides::Overrides::empty(),
        )
    }

    /// 官方 v5 微信旧版 a11y 组以 `codes.max: 3239` 约束，用例显式给出旧版版本证据。
    fn wechat_legacy_version() -> rstar_autoparse::VersionInfo<'static> {
        rstar_autoparse::VersionInfo::normalized(Some("8.0.80"), Some(3239))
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
    fn store_once_refuses_while_recovery_gate_active() {
        let gate = crate::recovery_gate::enter("test").unwrap();
        let dir = std::env::temp_dir().join(format!("rstar-recovery-gate-{}", std::process::id()));
        let db_path = dir.join("ledger.db");
        let _ = std::fs::remove_file(&db_path);
        let err = store_once(
            &db_path,
            "com.example.pay",
            "fp-1",
            Channel::A11y,
            &expense_draft("恢复中"),
            None,
            None,
            None,
            None,
            1_760_000_000_000,
            Lang::Zh,
        )
        .unwrap_err();
        assert!(err.to_string().contains("恢复进行中"));
        // 被门拒绝时连库文件都不应创建（没有执行启动收敛/开库）。
        assert!(!db_path.exists());
        drop(gate);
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
        // 云闪付主界面 activity 在忽略清单内 → 候选解析返回 Unknown、无草稿
        let t = v(&["首页", "账单", "我的"]);
        let out = parse_a11y_with_official_v2(
            "com.unionpay",
            "com.unionpay.activity.UPActivityMain",
            &t,
            0,
            12,
        );
        assert_eq!(out.page, rstar_autoparse::PageKind::Unknown);
        assert!(out.draft.is_none());
        let out = parse_a11y_with_official_v2(
            "com.eg.android.AlipayGphone",
            "com.alipay.mobile.quinox.LauncherActivity",
            &t,
            0,
            12,
        );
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
    fn map_draft_unknown_account_is_left_empty_with_remark() {
        let conn = seeded();
        let draft = expense_draft("测试超市");
        let hint = strings(Lang::Zh).auto_remark_confirm_account;
        let mapped = map_draft(&conn, &draft, Some("不存在的卡"), None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        // 识别不到账户且未配置默认账户：留空并提示确认，不落到账本第一个账户。
        assert_eq!(d.account_id, None);
        let expect_remark = format!("测试超市；{hint}");
        assert_eq!(d.remark.as_deref(), Some(expect_remark.as_str()));
        let mapped = map_draft(&conn, &draft, None, None, None, 0, Lang::Zh).unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("支出草稿不应跳过");
        };
        assert_eq!(d.account_id, None);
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
    fn map_draft_transfer_requires_distinct_accounts() {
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
        // 转出=转入是无效转账：只写一条会凭空产生余额
        let mapped =
            map_draft(&conn, &draft, Some("现金"), Some("现金"), None, 0, Lang::Zh).unwrap();
        assert!(matches!(mapped, MappedDraft::SkipTransfer));
        // 两个不同账户才是有效转账
        let target = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: seed::DEFAULT_BOOK_ID,
                kind: 1,
                name: "招行卡".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        let mapped = map_draft(
            &conn,
            &draft,
            Some("现金"),
            Some("招行卡"),
            None,
            0,
            Lang::Zh,
        )
        .unwrap();
        let MappedDraft::Detail(d) = mapped else {
            panic!("两个不同账户时不应跳过");
        };
        assert_eq!(d.detail_type, detail_type::TRANSFER);
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        assert_eq!(d.target_account_id, Some(target));
    }

    #[test]
    fn transfer_target_does_not_fall_back_to_default_account() {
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
        // 默认账户是付款来源，不能拿来当转入账户（否则会成自己转自己）
        let mapped = map_draft_with(
            &conn,
            "",
            &draft,
            Some("现金"),
            Some("不存在银行"),
            None,
            0,
            Lang::Zh,
            AutoTarget {
                book_id: seed::DEFAULT_BOOK_ID,
                default_account_id: seed::DEFAULT_ACCOUNT_ID,
            },
        )
        .unwrap();
        assert!(matches!(mapped, MappedDraft::SkipTransfer));
    }

    fn open_test(path: &std::path::Path) -> Connection {
        if path.exists() {
            rstar_storage::open(path).unwrap()
        } else {
            rstar_storage::open_new(path).unwrap()
        }
    }

    fn temp_db(tag: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!(
            "rstar_bridge_auto_{}_{}.db",
            tag,
            std::process::id()
        ));
        let _ = std::fs::remove_file(&p);
        let conn = open_test(&p);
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
        let a = rstar_storage::repo::AccountRepo::new(&open_test(&db))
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
        let conn = open_test(&db);
        conn.execute_batch(
            "CREATE TRIGGER fail_balance BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        drop(conn);
        let r = confirm_draft(&db, draft_id, 0, 2345, 0, 0, 0, "", now + 1_000, Lang::Zh);
        assert!(r.is_err(), "余额失败应返回错误");
        let conn = open_test(&db);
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
        let conn = open_test(db);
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
    fn support_surface_is_exactly_five_apps() {
        let keys: Vec<&str> = AUTO_APPS.iter().map(|(key, _)| *key).collect();
        assert_eq!(keys, vec!["alipay", "wechat", "jd", "taobao", "meituan"]);
    }

    #[test]
    fn app_key_mapping_handles_prefix_families() {
        assert_eq!(
            app_key_for_pkg("com.eg.android.AlipayGphone"),
            Some("alipay")
        );
        assert_eq!(app_key_for_pkg("com.tencent.mm"), Some("wechat"));
        assert_eq!(app_key_for_pkg("com.sankuai.meituan"), Some("meituan"));
        assert_eq!(
            app_key_for_pkg("com.sankuai.meituan.takeoutnew"),
            Some("meituan")
        );
        assert_eq!(app_key_for_pkg("com.tmall.wireless"), Some("taobao"));
        assert_eq!(app_key_for_pkg("com.example.unknown"), None);
        // 已下线/读不到的四家不再映射
        assert_eq!(app_key_for_pkg("com.ss.android.ugc.aweme"), None);
        assert_eq!(app_key_for_pkg("com.unionpay"), None);
        assert_eq!(app_key_for_pkg("cn.gov.pbc.dcep"), None);
        assert_eq!(app_key_for_pkg("com.mybank.android.phone"), None);
        // 前缀族必须带点，`…ugc2` 不命中
        assert_eq!(app_key_for_pkg("com.ss.android.ugc2"), None);
    }

    #[test]
    fn normalize_disabled_app_key_canonicalizes_and_rejects_overbroad_prefix() {
        for key in [
            "alipay", "wechat", "jd", "taobao", "meituan", "pdd", "dcep", "unionpay", "douyin",
            "mybank",
        ] {
            assert_eq!(
                normalize_disabled_app_key(key),
                Ok(key.to_string()),
                "canonical key={key}"
            );
        }
        for (raw, expected) in [
            ("com.eg.android.AlipayGphone", "alipay"),
            ("com.tencent.mm", "wechat"),
            ("com.jingdong.app.mall", "jd"),
            ("com.jd.jrapp", "jd"),
            ("com.jd.waimai", "jd"),
            ("com.taobao.taobao", "taobao"),
            ("com.tmall.wireless", "taobao"),
            ("com.sankuai.", "meituan"),
            ("com.sankuai.meituan", "meituan"),
            ("com.sankuai.meituan.", "meituan"),
            ("com.dianping.v1", "meituan"),
            ("com.xunmeng.pinduoduo", "pdd"),
            ("cn.gov.pbc.dcep", "dcep"),
            ("com.unionpay", "unionpay"),
            ("com.ss.android.ugc.", "douyin"),
            ("com.ss.android.ugc.aweme", "douyin"),
            ("com.ss.android.ugc.other", "douyin"),
            ("com.mybank.android.phone", "mybank"),
        ] {
            assert_eq!(
                normalize_disabled_app_key(raw),
                Ok(expected.to_string()),
                "raw={raw}"
            );
        }
        // 更窄 canonical 子前缀归一后覆盖整个 canonical 族（含 com.dianping.v1）。
        assert_eq!(
            normalize_disabled_app_key("com.sankuai.meituan."),
            Ok("meituan".to_string())
        );
        assert_eq!(
            normalize_disabled_app_key("com.tencent."),
            Err("canonical_prefix_conflict")
        );
        assert_eq!(
            normalize_disabled_app_key("com."),
            Err("canonical_prefix_conflict")
        );
        assert_eq!(normalize_disabled_app_key(""), Err("empty_key"));
        assert_eq!(normalize_disabled_app_key("nope"), Err("invalid_pkg_spec"));
        assert_eq!(
            normalize_disabled_app_key("com..example"),
            Err("invalid_pkg_spec")
        );
        assert_eq!(
            normalize_disabled_app_key(".com.example"),
            Err("invalid_pkg_spec")
        );
        // 第三方精确包/前缀原样保留，大小写不折叠。
        assert_eq!(
            normalize_disabled_app_key("com.Example.Pay"),
            Ok("com.Example.Pay".to_string())
        );
        assert_eq!(
            normalize_disabled_app_key("com.Example."),
            Ok("com.Example.".to_string())
        );
        assert_eq!(
            normalize_disabled_app_key("com.example."),
            Ok("com.example.".to_string())
        );
        assert_eq!(
            normalize_disabled_app_key("com.example.a-b_c"),
            Ok("com.example.a-b_c".to_string())
        );
        assert!(catalog::package_spec_contains(
            "com.example.",
            "com.example.a"
        ));
        assert!(catalog::package_spec_contains(
            "com.example.a",
            "com.example.a"
        ));
        assert!(!catalog::package_spec_contains(
            "com.example",
            "com.example.a"
        ));
        assert!(!catalog::package_spec_contains(
            "com.example.a",
            "com.example."
        ));
        assert!(catalog::package_specs_overlap(
            "com.example.",
            "com.example.a"
        ));
        assert!(catalog::package_specs_overlap(
            "com.example.a",
            "com.example."
        ));
        assert!(!catalog::package_specs_overlap(
            "com.Example.",
            "com.example.a"
        ));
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
        repo.set(CONFIG_AUTO_DISABLED_APPS, "wechat, meituan,")
            .unwrap();
        let cfg = auto_config(&conn).unwrap();
        assert!(cfg.enabled);
        assert!(!cfg.notify);
        assert_eq!(cfg.book_id, 7);
        assert_eq!(cfg.default_account_id, 3);
        assert_eq!(cfg.disabled_apps, vec!["wechat", "meituan"]);
        assert!(cfg.app_disabled("com.tencent.mm"));
        assert!(cfg.app_disabled("com.sankuai.meituan"));
        assert!(!cfg.app_disabled("com.eg.android.AlipayGphone"));
        // 本地 5 项映射不扩，但 10 canonical 事实都参与应用禁用判定。
        assert_eq!(app_key_for_pkg("com.ss.android.ugc.aweme"), None);
        assert!(!cfg.app_disabled("com.ss.android.ugc.aweme"));
        repo.set(CONFIG_AUTO_DISABLED_APPS, "wechat, meituan, douyin")
            .unwrap();
        let cfg = auto_config(&conn).unwrap();
        assert_eq!(cfg.disabled_apps, vec!["wechat", "meituan", "douyin"]);
        assert!(cfg.app_disabled("com.ss.android.ugc.aweme"));
        assert!(cfg.app_disabled("com.ss.android.ugc.other"));
    }

    #[test]
    fn gating_off_writes_nothing() {
        let db = temp_db("gate_off");
        {
            let conn = open_test(&db);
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
            let conn = open_test(&db);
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
    fn store_three_channels_block_disabled_canonical_and_third_party_apps() {
        let db = temp_db("three_channels_disabled");
        {
            let conn = open_test(&db);
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_DISABLED_APPS, "wechat,douyin,com.example.")
                .unwrap();
        }
        let draft = expense_draft("三通道禁用");
        let now = 1_760_000_000_000;
        let disabled_packages = [
            "com.tencent.mm",
            "com.ss.android.ugc.aweme",
            "com.example.a",
        ];

        for pkg in disabled_packages {
            let r = store_draft(
                &db,
                pkg,
                "",
                &draft,
                Some("现金"),
                None,
                Some("午餐"),
                now,
                Lang::Zh,
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Disabled), "a11y pkg={pkg}");
            assert_eq!(crate::auto_result::result_code(&r), 4);
            assert_eq!(
                crate::auto_result::result_code(&r),
                crate::auto_result::RESULT_DISABLED
            );

            let r = store_draft_from(
                &db,
                pkg,
                "",
                Channel::Notification,
                &draft,
                Some("现金"),
                None,
                Some("午餐"),
                now,
                Lang::Zh,
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Disabled), "notification pkg={pkg}");
            assert_eq!(crate::auto_result::result_code(&r), 4);
            assert_eq!(
                crate::auto_result::result_code(&r),
                crate::auto_result::RESULT_DISABLED
            );

            let r = store_ocr(
                &db,
                pkg,
                "",
                now,
                &draft,
                Some("现金"),
                None,
                Some("午餐"),
                None,
                "CNY",
                false,
                Lang::Zh,
                &mut |_| {},
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Disabled), "ocr pkg={pkg}");
            assert_eq!(crate::ocr_result::store_result_code(&r), 4);
            assert_eq!(
                crate::ocr_result::store_result_code(&r),
                crate::ocr_result::OCR_DISABLED
            );
        }
        assert_eq!(auto_rows(&db), 0, "禁用应用在三通道均不得写库");
        let conn = open_test(&db);
        assert!(list_drafts(&conn).unwrap().is_empty(), "禁用应用不得留草稿");
        drop(conn);

        let r = store_draft(
            &db,
            "com.eg.android.AlipayGphone",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Stored { .. }));
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// Card 3a：P1 放开的非 canonical 精确包能经 v2 订阅解析入库，
    /// 但通用禁用开关仍按精确包/前缀在通知、无障碍与 OCR 三通道拦截。
    #[test]
    fn third_party_p1_package_respects_disabled_switch() {
        let pack_json = r#"{
          "schema": 2, "id": "example.third.party", "name": "T", "version": 1, "minEngine": 2,
          "apps": [{
            "packageNames": ["com.example.pay"],
            "scenes": [{ "id": "s1", "name": "S1" }],
            "rules": [{
              "id": "r1", "mode": "a11y", "scene": "s1",
              "when": { "all": [{ "source": "a11y.texts", "op": "contains", "text": "支付成功" }] },
              "steps": [
                { "op": "extract", "as": "amt", "source": "a11y.texts", "kind": "builtinMoney" }
              ],
              "emit": { "type": "expense", "amount": "{amt}" }
            }]
          }]
        }"#;
        let doc = rstar_autoparse::v1json::parse(pack_json).expect("parse synthetic pack");
        let pack = rstar_autoparse::v2compile::compile_v2_pack(&doc)
            .expect("P1 must accept exact non-canonical package");
        let packs = vec![pack];
        let texts = v(&["支付成功", "¥18.50"]);
        let input = rstar_autoparse::PageInput {
            version: rstar_autoparse::VersionInfo::default(),
            package: "com.example.pay",
            activity: "com.example.pay.PayActivity",
            texts: &texts,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        };
        let outcome = rstar_autoparse::parse_candidates_with_overrides(
            input,
            &rstar_autoparse::RuleCandidates {
                compat_rules: None,
                subscriptions: &packs,
                preferred_pack_id: None,
            },
            &rstar_autoparse::overrides::Overrides::empty(),
        );
        let draft = outcome
            .draft
            .expect("P1 exact third-party package should parse to a draft");
        assert_eq!(draft.amount, 1850);

        let db = temp_db("third_party_p1_disabled");
        let now = 1_760_000_000_000;
        let stored = store_draft(
            &db,
            "com.example.pay",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(stored, StoreResult::Stored { .. }));
        assert_eq!(auto_rows(&db), 1);

        {
            let conn = open_test(&db);
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_DISABLED_APPS, "com.example.pay")
                .unwrap();
        }
        let cfg = auto_config(&open_test(&db)).unwrap();
        assert!(cfg.app_disabled("com.example.pay"));
        assert!(
            !cfg.app_disabled("com.example.pay2"),
            "精确第三方包禁用键不得误伤兄弟包"
        );
        assert!(!cfg.app_disabled("com.eg.android.AlipayGphone"));

        let a11y = store_draft(
            &db,
            "com.example.pay",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(a11y, StoreResult::Disabled), "{a11y:?}");
        assert_eq!(crate::auto_result::result_code(&a11y), 4);
        let notice = store_draft_from(
            &db,
            "com.example.pay",
            "",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 2_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(notice, StoreResult::Disabled), "{notice:?}");
        assert_eq!(crate::auto_result::result_code(&notice), 4);
        let ocr = store_ocr(
            &db,
            "com.example.pay",
            "",
            now + 3_000,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            None,
            "CNY",
            false,
            Lang::Zh,
            &mut |_| {},
        )
        .unwrap();
        assert!(matches!(ocr, StoreResult::Disabled), "{ocr:?}");
        assert_eq!(crate::ocr_result::store_result_code(&ocr), 4);
        assert_eq!(auto_rows(&db), 1, "禁用的第三方包不得再写库");

        let sibling = store_draft(
            &db,
            "com.example.pay2",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 4_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(sibling, StoreResult::Stored { .. }), "{sibling:?}");
        assert_eq!(auto_rows(&db), 2);

        {
            let conn = open_test(&db);
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_DISABLED_APPS, "com.example.")
                .unwrap();
        }
        let prefixed = store_draft(
            &db,
            "com.example.pay2",
            "",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 5_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(
            matches!(prefixed, StoreResult::Disabled),
            "第三方前缀禁用须覆盖其子包: {prefixed:?}"
        );

        {
            let conn = open_test(&db);
            rstar_storage::repo::ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_DISABLED_APPS, "wechat")
                .unwrap();
        }
        let third_party_again = store_draft(
            &db,
            "com.example.pay2",
            "third-party-again",
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            now + 6_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(
            matches!(third_party_again, StoreResult::Stored { .. }),
            "canonical 禁用键不应拦截第三方包: {third_party_again:?}"
        );
        let _ = std::fs::remove_file(&db);
    }

    #[test]
    fn notify_off_yields_empty_notice() {
        let db = temp_db("gate_notify");
        {
            let conn = open_test(&db);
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
        let conn = open_test(&p);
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
    fn order_key_is_reused_for_row_dedupe() {
        let db = temp_db_draft("order_key");
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_MODE, "save")
                .unwrap();
        }
        let draft = expense_draft("测试商店");
        let now = draft.occurred_at;
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            Some("4200001234567890"),
            now,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored { detail_id, .. } = r else {
            panic!("首次应入库");
        };
        let conn = open_test(&db);
        let key: Option<String> = conn
            .query_row(
                "SELECT import_row_key FROM details WHERE id = ?1",
                [detail_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(key.as_deref(), Some("wechat:4200001234567890"));
        drop(conn);
        // 页面指纹不同但订单号相同（另一通道 / 重放 / 之后导入的 CSV）→ 唯一索引兜底
        let r2 = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-b",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            Some("4200001234567890"),
            now + 20_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r2, StoreResult::Duplicate), "{r2:?}");
        assert_eq!(auto_rows(&db), 1);
    }

    #[test]
    fn draft_order_key_lands_on_confirmed_detail() {
        let db = temp_db_draft("draft_order");
        let draft = expense_draft("奶茶店");
        let now = draft.occurred_at;
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-1",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            Some("4200009999999999"),
            now,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Drafted { draft_id } = r else {
            panic!("草稿模式应返回 Drafted");
        };
        let conn = open_test(&db);
        assert_eq!(
            draft_row_key(&conn, draft_id).unwrap().as_deref(),
            Some("wechat:4200009999999999")
        );
        drop(conn);
        let r = confirm_draft(&db, draft_id, 0, 2345, 0, 0, 0, "", now + 1_000, Lang::Zh).unwrap();
        let StoreResult::Stored { detail_id, .. } = r else {
            panic!("确认后应入库");
        };
        let conn = open_test(&db);
        let key: Option<String> = conn
            .query_row(
                "SELECT import_row_key FROM details WHERE id = ?1",
                [detail_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(key.as_deref(), Some("wechat:4200009999999999"));
        drop(conn);
        // 同订单号的第二个草稿：确认时命中唯一索引，按幂等返回已存在的明细
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-2",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            Some("午餐"),
            Some("4200009999999999"),
            now + 60_000,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Drafted { draft_id: second } = r else {
            panic!("第二笔应仍是草稿");
        };
        let r = confirm_draft(&db, second, 0, 2345, 0, 0, 0, "", now + 61_000, Lang::Zh).unwrap();
        let StoreResult::Stored {
            detail_id: same, ..
        } = r
        else {
            panic!("重复订单应幂等返回");
        };
        assert_eq!(same, detail_id);
        assert_eq!(auto_rows(&db), 1, "同一订单号只能有一笔");
    }

    #[test]
    fn same_amount_within_minute_gets_review_hint() {
        let db = temp_db_draft("same_amount_hint");
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_MODE, "save")
                .unwrap();
        }
        let now = 1_760_000_000_000;
        store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-1",
            Channel::A11y,
            &expense_draft("奶茶店"),
            Some("现金"),
            None,
            None,
            None,
            now,
            Lang::Zh,
        )
        .unwrap();
        // 另一 App、10 秒后、同金额：可能是同一笔跨 App 双记，只提示不拦截
        let r = store_draft_with_order(
            &db,
            "com.sankuai.meituan",
            "fp-2",
            Channel::A11y,
            &expense_draft("咖啡店"),
            Some("现金"),
            None,
            None,
            None,
            now + 10_000,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored { detail_id, .. } = r else {
            panic!("第二笔应入库");
        };
        let conn = open_test(&db);
        let remark: Option<String> = conn
            .query_row(
                "SELECT remark FROM details WHERE id = ?1",
                [detail_id],
                |r| r.get(0),
            )
            .unwrap();
        let hint = strings(Lang::Zh).auto_remark_same_amount;
        assert!(
            remark.as_deref().is_some_and(|s| s.contains(hint)),
            "{remark:?}"
        );
    }

    #[test]
    fn same_amount_hint_works_between_pending_drafts() {
        let db = temp_db_draft("same_amount_hint_drafts");
        let now = 1_760_000_000_000;
        store_draft_with_order(
            &db,
            "com.tencent.mm",
            "fp-1",
            Channel::A11y,
            &expense_draft("奶茶店"),
            Some("现金"),
            None,
            None,
            None,
            now,
            Lang::Zh,
        )
        .unwrap();
        store_draft_with_order(
            &db,
            "com.sankuai.meituan",
            "fp-2",
            Channel::A11y,
            &expense_draft("咖啡店"),
            Some("现金"),
            None,
            None,
            None,
            now + 10_000,
            Lang::Zh,
        )
        .unwrap();
        let conn = open_test(&db);
        let drafts = list_drafts(&conn).unwrap();
        let hint = strings(Lang::Zh).auto_remark_same_amount;
        let newest = drafts.first().unwrap();
        assert!(newest.note.contains(hint), "{}", newest.note);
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
        let conn = open_test(&db);
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), 1);
        assert_eq!(drafts[0].pkg, "com.tencent.mm");
        assert_eq!(drafts[0].amount_cents, 2345);
        // 面板数据：账本名 + 金额 + 账户 + 分类
        let json = panel_json(&conn, draft_id, Lang::Zh).unwrap();
        assert!(json.contains("\"amountCents\":2345"), "{json}");
        assert!(json.contains("日常账本"), "{json}");
        assert!(json.contains("\"accounts\":"), "{json}");
        // 红涨绿跌是应用默认（未配置 = 开），悬浮窗必须同源，否则两处颜色相反。
        assert!(json.contains("\"swapAmountColors\":true"), "{json}");
        ConfigRepo::new(&conn)
            .set(CONFIG_AMOUNT_COLOR_SWAP, "0")
            .unwrap();
        let json = panel_json(&conn, draft_id, Lang::Zh).unwrap();
        assert!(json.contains("\"swapAmountColors\":false"), "{json}");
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
        let conn = open_test(&db);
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
        let conn = open_test(&db);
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
            "",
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
    fn canonical_account_names_follow_app_wallet() {
        assert_eq!(canonical_account_name("alipay", "余额"), "支付宝");
        assert_eq!(canonical_account_name("wechat", "余额"), "微信零钱");
        assert_eq!(canonical_account_name("wechat", "零钱"), "微信零钱");
        assert_eq!(canonical_account_name("wechat", "零钱通"), "微信零钱通");
        assert_eq!(canonical_account_name("wechat", "分付"), "微信分付");
        assert_eq!(canonical_account_name("meituan", "月付"), "美团月付");
        // 抖音已不在支持面，月付不再被归一到抖音钱包名
        assert_eq!(canonical_account_name("douyin", "月付"), "月付");
        assert_eq!(canonical_account_name("jd", "白条"), "京东白条");
        assert_eq!(canonical_account_name("alipay", "花呗"), "花呗");
        // 用户自建名/银行卡原样保留
        assert_eq!(
            canonical_account_name("alipay", "招行储蓄卡(1234)"),
            "招行储蓄卡(1234)"
        );
    }

    #[test]
    fn resolve_account_learns_alias_and_never_uses_first_account() {
        let conn = seeded();
        let wechat_pay = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: seed::DEFAULT_BOOK_ID,
                kind: 1,
                name: "微信零钱".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        let accounts = AccountRepo::new(&conn)
            .list_by_book(seed::DEFAULT_BOOK_ID)
            .unwrap();
        // 未识别且无默认账户 → 留空，而不是账本第一个账户（旧行为）
        assert_eq!(
            resolve_account(&conn, &accounts, "com.tencent.mm", "不存在的卡", 0),
            None
        );
        // 归一后精确命中
        assert_eq!(
            resolve_account(&conn, &accounts, "com.tencent.mm", "零钱", 0),
            Some(wechat_pay)
        );
        // 学习映射（应用级）优先
        AutoMapRepo::new(&conn)
            .upsert(
                automap_kind::ACCOUNT,
                "com.tencent.mm",
                "工行卡",
                seed::DEFAULT_ACCOUNT_ID,
                0,
            )
            .unwrap();
        assert_eq!(
            resolve_account(&conn, &accounts, "com.tencent.mm", "工行卡", 0),
            Some(seed::DEFAULT_ACCOUNT_ID)
        );
        // 映射指向已不存在的账户 → 不生效
        AutoMapRepo::new(&conn)
            .upsert(
                automap_kind::ACCOUNT,
                "com.tencent.mm",
                "已删卡",
                999_999,
                0,
            )
            .unwrap();
        assert_eq!(
            resolve_account(&conn, &accounts, "com.tencent.mm", "已删卡", 0),
            None
        );
    }

    #[test]
    fn confirm_rejects_foreign_account_and_learns_alias() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO books(id, name, currency_id) VALUES (7, 'b2', ?1)",
            [seed::RMB_ID],
        )
        .unwrap();
        let foreign = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: 7,
                kind: 1,
                name: "外账本卡".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: 1_760_000_000_000,
                account_name: "工行卡".into(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: 1_760_000_000_000,
            },
        )
        .unwrap();
        // 面板回传的账户必须属于当前账本
        assert!(confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            foreign,
            0,
            "",
            None,
            1_760_000_001_000,
            Lang::Zh
        )
        .is_err());
        // 选本账本账户确认 → 学到「微信 + 工行卡 → 该账户」
        confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            1_760_000_002_000,
            Lang::Zh,
        )
        .unwrap();
        let accounts = AccountRepo::new(&conn)
            .list_by_book(seed::DEFAULT_BOOK_ID)
            .unwrap();
        assert_eq!(
            resolve_account(&conn, &accounts, "com.tencent.mm", "工行卡", 0),
            Some(seed::DEFAULT_ACCOUNT_ID)
        );
    }

    #[test]
    fn prune_drafts_never_drops_by_age() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "p".into(),
                kind: 0,
                amount_cents: 1,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "old".into(),
                created_ms: now - EVENT_TTL_MS * 10,
            },
        )
        .unwrap();
        // 草稿可能对应未确认的真实账单：不按时间静默删除
        prune_drafts(&ConfigRepo::new(&conn)).unwrap();
        assert_eq!(list_drafts(&conn).unwrap().len(), 1);
    }

    #[test]
    fn prune_drafts_caps_count_keeping_newest() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        for i in 0..(DRAFT_MAX + 5) {
            save_draft(
                &conn,
                &AutoDraft {
                    id: 0,
                    pkg: "p".into(),
                    kind: 0,
                    amount_cents: 1,
                    time_ms: now,
                    account_name: String::new(),
                    target_name: String::new(),
                    category_name: String::new(),
                    note: format!("n{i}"),
                    created_ms: now + i as i64,
                },
            )
            .unwrap();
        }
        prune_drafts(&ConfigRepo::new(&conn)).unwrap();
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), DRAFT_MAX);
        // 保留的是最新的一批
        assert_eq!(drafts.first().unwrap().note, format!("n{}", DRAFT_MAX + 4));
    }

    /// 回归：confirmed 值必须带时间戳，否则 prune 会把纯数字 id 当成毫秒时间戳、
    /// 在下一次清理时立刻删掉，幂等确认失效。
    #[test]
    fn confirmed_record_survives_prune_until_ttl() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now + 10,
            Lang::Zh,
        )
        .unwrap();
        let key = format!("{CONFIRMED_PREFIX}{id}");
        prune_auto_events(&conn, now + 60_000).unwrap();
        assert!(confirmed_detail(&conn, &key).unwrap().is_some());
        prune_auto_events(&conn, now + EVENT_TTL_MS + 60_000).unwrap();
        assert!(confirmed_detail(&conn, &key).unwrap().is_none());
    }

    /// 回归：目标账户能解析、来源账户为空时拒绝确认——否则会出现只有转入方的
    /// 转账，目标账户余额凭空增加。
    #[test]
    fn confirm_transfer_requires_source_account() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 2,
                amount_cents: 10_000,
                time_ms: now,
                account_name: String::new(),
                target_name: "现金".into(),
                category_name: String::new(),
                note: "转账".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let err = confirm_draft_on(&conn, id, 2, 10_000, 0, 0, 0, "", None, now + 10, Lang::Zh)
            .unwrap_err()
            .into_storage_error();
        assert!(
            matches!(err, StorageError::Invalid(ref m) if m.contains("转出账户")),
            "应要求选择转出账户: {err:?}"
        );
        assert_eq!(
            DetailRepo::new(&conn)
                .count_by_source_range(
                    seed::DEFAULT_BOOK_ID,
                    source::AUTO as i64,
                    i64::MIN / 2,
                    i64::MAX / 2,
                )
                .unwrap(),
            0
        );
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
            "INSERT INTO books(id, name, currency_id, currency_audit)
             VALUES (9, 'usd-book', 9, 1)",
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
        assert!(confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            0,
            0,
            "",
            None,
            1_760_000_001_000,
            Lang::Zh
        )
        .is_err());
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM details WHERE book_id = 9", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(n, 0);
    }

    #[test]
    fn confirm_draft_on_new_non_rmb_book_writes_identity_snapshot() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO currencies(id, code, name, decimals, decimals_unknown, use,
                 rate_e8, rate_source, custom)
             VALUES (9, 'USD', '美元', 2, 0, 1, 712340000, 'manual', 1)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO books(id, name, currency_id, currency_audit)
             VALUES (9, 'usd-book', 9, 0)",
            [],
        )
        .unwrap();
        let account_id = rstar_storage::repo::AccountRepo::new(&conn)
            .insert(&rstar_storage::repo::Account {
                book_id: 9,
                kind: 0,
                name: "美元现金".into(),
                currency_id: 9,
                ..Default::default()
            })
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
                account_name: "美元现金".into(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: 1_760_000_000_000,
            },
        )
        .unwrap();
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            account_id,
            0,
            "",
            None,
            1_760_000_001_000,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("新非 RMB 账本确认应入库");
        };
        let row: (i64, i64, i64, Option<i64>) = conn
            .query_row(
                "SELECT book_id, currency_id, currency_rate_x1000, currency_amount_cents
                 FROM details WHERE id = ?1",
                [detail_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(row, (9, 0, 1000, None));
        assert_eq!(
            rstar_storage::repo::DetailRepo::new(&conn)
                .currency_snapshot(detail_id)
                .unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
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

    // ---- 跨通道互斥（P0）----

    /// 同一笔支付：无障碍先到、通知 3 秒后到 → 只入一笔。
    #[test]
    fn cross_channel_a11y_then_notify_keeps_one_row() {
        let db = temp_db("xchan_an");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            t + 3_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r2, StoreResult::CrossChannelDuplicate));
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 反向顺序同样只入一笔（通知先到、无障碍后到）。
    #[test]
    fn cross_channel_notify_then_a11y_keeps_one_row() {
        let db = temp_db("xchan_na");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t + 3_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r2, StoreResult::CrossChannelDuplicate));
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 同通道、同金额、不同页面指纹（两笔真实交易）必须都保留。
    #[test]
    fn same_channel_same_amount_two_pages_both_kept() {
        let db = temp_db("xchan_same");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-b",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(matches!(r2, StoreResult::Stored { .. }));
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// 超过 12 秒短窗口后，另一通道的真实同额交易必须放行。
    #[test]
    fn cross_channel_expires_after_window() {
        let db = temp_db("xchan_ttl");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:2:def",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            t + XCHAN_TTL_MS + 1,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }));
        assert!(matches!(r2, StoreResult::Stored { .. }));
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// 默认草稿模式：两通道同额只产生一个待确认草稿。
    #[test]
    fn cross_channel_draft_mode_keeps_one_draft() {
        let db = temp_db_draft("xchan_draft");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            t + 2_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Drafted { .. }));
        assert!(matches!(r2, StoreResult::CrossChannelDuplicate));
        let conn = open_test(&db);
        assert_eq!(list_drafts(&conn).unwrap().len(), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 总开关关闭时不得写跨通道标记（否则重开后的第一笔会被误拦）。
    #[test]
    fn disabled_does_not_write_channel_marker() {
        let db = temp_db("xchan_disabled");
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn)
                .set(CONFIG_AUTO_ENABLED, "0")
                .unwrap();
        }
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_from(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            t + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Disabled));
        assert!(matches!(r2, StoreResult::Disabled));
        let _ = std::fs::remove_file(&db);
    }

    /// 跨通道窗口内，同应用/同类型/同金额但**订单号不同**的两笔真实交易都必须保留：
    /// 订单号已能证明它们是不同交易，不能再被「同额短窗口」静默吞掉。
    #[test]
    fn two_same_amount_different_order_ids_across_channels_both_kept() {
        let db = temp_db("xchan_diff_order");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_with_order(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            Some("4200000000000001"),
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_with_order(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            Some("4200000000000002"),
            t + 3_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }), "{r1:?}");
        assert!(
            matches!(r2, StoreResult::Stored { .. }),
            "单号不同的第二笔不得被跨通道窗口吞掉: {r2:?}"
        );
        assert_eq!(auto_rows(&db), 2);
        let _ = std::fs::remove_file(&db);
    }

    /// 同一订单号跨通道重复上报（无障碍先、通知后）仍只入一笔。
    #[test]
    fn same_order_id_across_channels_keeps_one_row() {
        let db = temp_db("xchan_same_order");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let r1 = store_draft_with_order(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            Some("4200000000000001"),
            t,
            Lang::Zh,
        )
        .unwrap();
        let r2 = store_draft_with_order(
            &db,
            "com.eg.android.AlipayGphone",
            "notify:1:abc",
            Channel::Notification,
            &draft,
            Some("现金"),
            None,
            None,
            Some("4200000000000001"),
            t + 3_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r1, StoreResult::Stored { .. }), "{r1:?}");
        assert!(matches!(r2, StoreResult::CrossChannelDuplicate), "{r2:?}");
        assert_eq!(auto_rows(&db), 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 老键兼容：旧版本只写「无单号」标记；带单号的事件在 TTL 内遇到另一通道的
    /// 无单号标记时，仍按「同一笔的无单号一支」保守抑制，不升级成两笔。
    #[test]
    fn legacy_marker_without_order_still_suppresses_ordered_event() {
        let db = temp_db("xchan_legacy");
        let draft = expense_draft("便利店");
        let t = 1_760_000_000_000;
        let key = format!(
            "{XCHAN_PREFIX}alipay|{}|{}",
            bill_kind_code(draft.kind),
            draft.amount
        );
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn)
                .set(&key, &format!("{t}:notify"))
                .unwrap();
        }
        let r = store_draft_with_order(
            &db,
            "com.eg.android.AlipayGphone",
            "page-a",
            Channel::A11y,
            &draft,
            Some("现金"),
            None,
            None,
            Some("4200000000000001"),
            t + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::CrossChannelDuplicate), "{r:?}");
        assert_eq!(auto_rows(&db), 0);
        let _ = std::fs::remove_file(&db);
    }

    // ---- 快速记账（ADR-0066）----

    /// 取某档第一个二级分类 id。
    fn first_category(conn: &Connection, dt: i32) -> i64 {
        let repo = CategoryRepo::new(conn);
        for g in repo.list_groups(seed::DEFAULT_BOOK_ID, dt).unwrap() {
            if let Some(c) = repo.list_categories_by_group(g.id).unwrap().first() {
                return c.id;
            }
        }
        panic!("seed 缺少分类");
    }

    /// 新建账本并返回 id（快速记账跨账本用例）。
    fn insert_book(conn: &Connection, name: &str) -> i64 {
        BookRepo::new(conn)
            .insert(&rstar_storage::repo::Book {
                name: name.into(),
                ..Default::default()
            })
            .unwrap()
    }

    /// 在账本下新建账户并返回 id。
    fn insert_account(conn: &Connection, book_id: i64, name: &str) -> i64 {
        AccountRepo::new(conn)
            .insert(&Account {
                book_id,
                name: name.into(),
                ..Default::default()
            })
            .unwrap()
    }

    fn count_config_prefix(conn: &Connection, prefix: &str) -> i64 {
        conn.query_row(
            "SELECT COUNT(*) FROM configs WHERE key LIKE ?1",
            [format!("{prefix}%")],
            |r| r.get(0),
        )
        .unwrap()
    }

    /// 快速记账 = 当前账本手工入库：MANUAL、无草稿、无幂等/认领键、无通知。
    #[test]
    fn quick_entry_is_manual_without_draft_or_idempotency() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let id = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            1234,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "   ",
            None,
            1_760_000_000_000,
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.book_id, seed::DEFAULT_BOOK_ID);
        assert_eq!(d.from_src, source::MANUAL);
        assert_eq!(d.amount_cents, 1234);
        assert_eq!(d.category_id, Some(cat));
        // 手工记账不写订单号：重复点按会各自入账，不去重（ADR-0066 明示取舍）。
        assert!(d.import_row_key.is_none());
        assert!(d.remark.is_none());
        assert_eq!(count_config_prefix(&conn, "auto_draft:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_confirmed:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 0);
    }

    #[test]
    fn quick_entry_allows_new_non_rmb_book_and_rejects_legacy_non_rmb() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO currencies(id, code, name, decimals, decimals_unknown, use,
                 rate_e8, rate_source, custom)
             VALUES (9, 'USD', '美元', 2, 0, 1, 712340000, 'manual', 1)",
            [],
        )
        .unwrap();
        let book = BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "美元新账本".into(),
                currency_id: 9,
                ..Default::default()
            })
            .unwrap();
        let acc = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: book,
                name: "美元现金".into(),
                currency_id: 9,
                ..Default::default()
            })
            .unwrap();
        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, book)
            .unwrap();
        let id = quick_entry_on(
            &conn,
            book,
            detail_type::EXPENSE,
            1234,
            0,
            acc,
            0,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.book_id, book);
        assert_eq!(d.amount_cents, 1234);
        assert_eq!(d.currency_id, 0);
        assert_eq!(d.currency_amount_cents, None);
        assert_eq!(d.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );

        conn.execute("UPDATE books SET currency_audit = 1 WHERE id = ?1", [book])
            .unwrap();
        let err = quick_entry_on(
            &conn,
            book,
            detail_type::EXPENSE,
            1234,
            0,
            acc,
            0,
            "",
            None,
            1_760_000_000_001,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::BOOK);
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [book],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 1, "旧非 RMB 账本快速记账不得新增明细");
    }

    /// 金额必须 > 0。
    #[test]
    fn quick_entry_rejects_non_positive_amount() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            0,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            1,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::AMOUNT);
    }

    /// 跨账本：面板 bookId 已过期（当前账本已切换）或引用属于别的账本都拒绝。
    #[test]
    fn quick_entry_rejects_stale_or_cross_book_refs() {
        let conn = seeded();
        let book2 = insert_book(&conn, "旅行账本");
        let account2 = insert_account(&conn, book2, "旅费");
        let cat = first_category(&conn, detail_type::EXPENSE);
        let now = 1_760_000_000_000;
        // 账本不是当前账本
        let err = quick_entry_on(
            &conn,
            book2,
            detail_type::EXPENSE,
            100,
            0,
            account2,
            0,
            "",
            None,
            now,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::BOOK);
        // 当前账本 + 另一账本的账户
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            cat,
            account2,
            0,
            "",
            None,
            now,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::REFS);
    }

    /// 分类必须与收支档一致。
    #[test]
    fn quick_entry_rejects_category_of_other_kind() {
        let conn = seeded();
        let income_cat = first_category(&conn, detail_type::INCOME);
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            income_cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::CATEGORY);
    }

    /// 转账两端都要在本账本，且明细两端都写入。
    #[test]
    fn quick_entry_transfer_records_both_legs() {
        let conn = seeded();
        let target = insert_account(&conn, seed::DEFAULT_BOOK_ID, "银行卡");
        let id = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::TRANSFER,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            target,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.detail_type, detail_type::TRANSFER);
        assert_eq!(d.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        assert_eq!(d.target_account_id, Some(target));
        // 同一账户两端/缺目标账户都拒绝
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::TRANSFER,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            seed::DEFAULT_ACCOUNT_ID,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::TRANSFER);
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::TRANSFER,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::TRANSFER);
    }

    /// 不传账户时落到「记账默认项」账户；未配置时落到账本首个账户。
    #[test]
    fn quick_entry_falls_back_to_book_default_account() {
        let conn = seeded();
        let preferred = insert_account(&conn, seed::DEFAULT_BOOK_ID, "常用卡");
        ConfigRepo::new(&conn)
            .set(
                &default_account_config_key(rstar_storage::seed::DEFAULT_BOOK_ID),
                &preferred.to_string(),
            )
            .unwrap();
        let id = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            0,
            0,
            0,
            "",
            None,
            1_760_000_000_000,
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(id).unwrap().account_id,
            Some(preferred)
        );
    }

    /// 快速面板 JSON 不带草稿，并带当前账本 id / 默认账户。
    #[test]
    fn quick_panel_json_uses_current_book_without_draft() {
        let conn = seeded();
        let json = panel_json(&conn, 0, Lang::Zh).unwrap();
        assert!(json.contains("\"quick\":true"));
        assert!(json.contains(&format!("\"bookId\":{}", seed::DEFAULT_BOOK_ID)));
        assert!(json.contains(&format!("\"accountId\":{}", seed::DEFAULT_ACCOUNT_ID)));
        assert!(!json.contains("\"labels\":"));
        assert!(!json.contains("\"amountCents\":2345"));
    }

    /// 分类样式：`panel_json` 的分类项带库内 icon/color 原文，供原生圆标按
    /// Flutter 同一套规则解析；种子分类 icon 落库为分类名本身、color 为空串。
    #[test]
    fn panel_json_categories_carry_icon_and_color() {
        let conn = seeded();
        let repo = CategoryRepo::new(&conn);
        let cat = repo
            .find_category_by_name(seed::DEFAULT_BOOK_ID, "早餐")
            .unwrap()
            .expect("种子分类应存在");
        let json = panel_json(&conn, 0, Lang::Zh).unwrap();
        assert!(json.contains("\"icon\":\"早餐\",\"color\":\"\""), "{json}");
        repo.set_style(cat.id, "3", "#FFE9839B").unwrap();
        let json = panel_json(&conn, 0, Lang::Zh).unwrap();
        assert!(
            json.contains("\"icon\":\"3\",\"color\":\"#FFE9839B\""),
            "{json}"
        );
    }

    // —— 微信红包：落库策略与 5 分钟去重 ——

    fn rp_draft(kind: BillKind, amount: i64, note: &str) -> DraftBill {
        DraftBill {
            kind,
            amount,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: 1_760_000_000_000,
            note: note.to_string(),
            source: if kind == BillKind::Income {
                rstar_autoparse::RP_SOURCE_IN
            } else {
                rstar_autoparse::RP_SOURCE_OUT
            }
            .to_string(),
        }
    }

    /// 种子数据里收入「红包」只有一条，必须能按名解析（排除规则/常量错误）。
    #[test]
    fn seeded_income_red_packet_category_resolves() {
        let conn = seeded();
        let m = CategoryRepo::new(&conn)
            .resolve_category(seed::DEFAULT_BOOK_ID, detail_type::INCOME, "红包", None)
            .unwrap();
        assert!(matches!(m, CategoryMatch::One(_)), "{m:?}");
    }

    /// 端到端：与 `nativeOnEvent` 同一条链（parse → DraftBill → AutoDraft 编码/
    /// 解码 → store_draft_with_order），断言草稿行里分类/账户没有在传递中丢失。
    #[test]
    fn red_packet_parse_to_draft_row_end_to_end() {
        const RP_DETAIL: &str = "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI";
        let db = temp_db("rp_e2e_draft");
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn).set(CONFIG_AUTO_MODE, "").unwrap();
        }
        let cases: [(&[&str], i32, &str, &str); 2] = [
            (
                &[
                    "图片",
                    "返回",
                    "更多",
                    "<发送者>的红包",
                    "恭喜发财，大吉大利",
                    "0.01",
                    "元",
                    "已存入零钱，可直接提现",
                    "回复表情到聊天",
                ],
                1,
                "红包",
                "微信零钱",
            ),
            (
                &[
                    "图片",
                    "返回",
                    "更多",
                    "封面由个人制作",
                    "<自己的>红包",
                    "恭喜发财，大吉大利",
                    "1个红包共0.01元",
                    "<接收者>",
                    "0.01元",
                    "18:01",
                ],
                0,
                "礼金红包",
                "",
            ),
        ];
        let now = 1_760_000_000_000;
        for (i, (raw, kind, category, _account)) in cases.iter().enumerate() {
            let texts: Vec<String> = raw.iter().map(|s| s.to_string()).collect();
            let out = parse_a11y_with_official_v2_versioned(
                "com.tencent.mm",
                RP_DETAIL,
                &texts,
                now + i as i64 * 1_000,
                18,
                wechat_legacy_version(),
            );
            assert_eq!(
                out.category_name.as_deref(),
                Some(*category),
                "ParseOutcome 应带分类名"
            );
            let draft = out.draft.expect("红包页应产草稿");
            assert_eq!(draft.kind == BillKind::Income, *kind == 1);
            let r = store_draft_with_order(
                &db,
                "com.tencent.mm",
                "rp-e2e",
                Channel::A11y,
                &draft,
                out.account_name.as_deref(),
                out.target_account_name.as_deref(),
                out.category_name.as_deref(),
                None,
                now + i as i64 * 1_000,
                Lang::Zh,
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Drafted { .. }), "{r:?}");
        }
        let conn = open_test(&db);
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), 2);
        for (_, kind, category, account) in cases.iter() {
            let d = drafts.iter().find(|d| d.kind == *kind).expect("方向缺失");
            assert_eq!(d.category_name, *category, "kind={kind}");
            assert_eq!(d.account_name, *account, "kind={kind}");
        }
        let _ = std::fs::remove_file(&db);
    }

    /// 写入分支诊断行：真机据此看出「分类名到没到入库层、账本匹配到没有」。
    #[test]
    fn red_packet_write_emits_resolution_diag() {
        let db = temp_db("rp_diag");
        let now = 1_760_000_000_000;
        let draft = rp_draft(BillKind::Income, 1, "<发送者>的红包");
        let mut lines: Vec<String> = Vec::new();
        let r = store_draft_with_order_diag(
            &db,
            "com.tencent.mm",
            "rp-diag",
            Channel::A11y,
            &draft,
            Some("微信零钱"),
            None,
            Some("红包"),
            None,
            now,
            Lang::Zh,
            &mut |line| lines.push(line.to_string()),
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Stored { .. }), "{r:?}");
        let line = lines
            .iter()
            .find(|l| l.starts_with("auto book="))
            .expect("写入分支应写一行诊断");
        assert!(line.contains("cat=红包"), "{line}");
        assert!(line.contains("match=one:"), "{line}");
        assert!(line.contains("acct=微信零钱"), "{line}");
        assert!(line.contains("amatch=none"), "{line}");
        assert!(
            line.contains("src=auto:wechat:redpacket_in"),
            "诊断行应带来源以便区分分支：{line}"
        );
        let _ = std::fs::remove_file(&db);
    }

    /// 端到端（直接入账）：同一链路在 save 模式下必须把分类解析成 id。
    #[test]
    fn red_packet_parse_to_detail_row_end_to_end() {
        const RP_DETAIL: &str = "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI";
        let db = temp_db("rp_e2e_save"); // temp_db 默认 auto_mode=save
        let now = 1_760_000_000_000;
        let raw = [
            "图片",
            "返回",
            "更多",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
            "回复表情到聊天",
        ];
        let texts: Vec<String> = raw.iter().map(|s| s.to_string()).collect();
        let out = parse_a11y_with_official_v2_versioned(
            "com.tencent.mm",
            RP_DETAIL,
            &texts,
            now,
            18,
            wechat_legacy_version(),
        );
        let draft = out.draft.expect("红包页应产草稿");
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "rp-e2e",
            Channel::A11y,
            &draft,
            out.account_name.as_deref(),
            out.target_account_name.as_deref(),
            out.category_name.as_deref(),
            None,
            now,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Stored { .. }), "{r:?}");
        let conn = open_test(&db);
        let list = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(list.len(), 1);
        let d = &list[0];
        let cat_id = d.category_id.expect("分类必须解析成 id");
        let cat = CategoryRepo::new(&conn).get_category(cat_id).unwrap();
        assert_eq!(cat.name, "红包");
        assert_eq!(cat.group_id, d.group_id.expect("组 id 必须一起写入"));
        // 日常账本没有「微信零钱」账户，且未配置默认账户 → 留空符合预期。
        assert_eq!(d.account_id, None);
        let _ = std::fs::remove_file(&db);
    }

    /// 收发红包都走现有 `auto_mode`：草稿模式下两条都进草稿箱，不直接入账。
    #[test]
    fn red_packet_both_directions_follow_draft_mode() {
        let db = temp_db("rp_draft_mode");
        {
            let conn = open_test(&db);
            ConfigRepo::new(&conn).set(CONFIG_AUTO_MODE, "").unwrap();
        }
        let now = 1_760_000_000_000;
        let recv = rp_draft(BillKind::Income, 1, "<发送者>的红包");
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "rp-recv",
            Channel::A11y,
            &recv,
            Some("微信零钱"),
            None,
            Some("红包"),
            None,
            now,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Drafted { .. }), "{r:?}");

        let send = rp_draft(BillKind::Expense, 1, "微信红包");
        let r = store_draft_with_order(
            &db,
            "com.tencent.mm",
            "rp-send",
            Channel::A11y,
            &send,
            None,
            None,
            Some("礼金红包"),
            None,
            now + 1_000,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(r, StoreResult::Drafted { .. }), "{r:?}");

        let conn = open_test(&db);
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), 2, "收/发红包都应进草稿箱");
        assert!(drafts.iter().any(|d| d.kind == 1 && d.amount_cents == 1));
        assert!(drafts.iter().any(|d| d.kind == 0 && d.amount_cents == 1));
        let _ = std::fs::remove_file(&db);
    }

    /// 同一笔红包的两次事件（详情 activity + 滞后的打开 activity）只落 1 条草稿。
    ///
    /// 回归：活动缓存滞后时通用分支曾按「已存入零钱」的页面文本再记一笔
    /// 「未分类 / 图片」收入；两次都必须走红包来源，由红包 5 分钟键归并。
    #[test]
    fn red_packet_produces_exactly_one_draft() {
        const DETAIL: &str = "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI";
        const STALE: &str = "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI";
        let db = temp_db_draft("rp_one_draft");
        let now = 1_760_000_000_000;
        let raw = [
            "图片",
            "返回",
            "更多",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
        ];
        let texts: Vec<String> = raw.iter().map(|s| s.to_string()).collect();
        for (i, activity) in [DETAIL, STALE].iter().enumerate() {
            let out = parse_a11y_with_official_v2_versioned(
                "com.tencent.mm",
                activity,
                &texts,
                now + i as i64 * 1_000,
                18,
                wechat_legacy_version(),
            );
            let draft = out.draft.expect("红包页应产草稿");
            assert_eq!(
                draft.source,
                rstar_autoparse::RP_SOURCE_IN,
                "act={activity}"
            );
            let r = store_draft_with_order(
                &db,
                "com.tencent.mm",
                "rp-one",
                Channel::A11y,
                &draft,
                out.account_name.as_deref(),
                out.target_account_name.as_deref(),
                out.category_name.as_deref(),
                None,
                now + i as i64 * 1_000,
                Lang::Zh,
            )
            .unwrap();
            if i == 0 {
                assert!(matches!(r, StoreResult::Drafted { .. }), "{r:?}");
            } else {
                assert!(matches!(r, StoreResult::Duplicate), "{r:?}");
            }
        }
        let conn = open_test(&db);
        let drafts = list_drafts(&conn).unwrap();
        assert_eq!(drafts.len(), 1, "同一笔红包只应有一条草稿");
        assert_eq!(drafts[0].category_name, "红包");
        assert_eq!(drafts[0].note, "<发送者>的红包");
        assert_eq!(drafts[0].amount_cents, 1);
        let _ = std::fs::remove_file(&db);
    }

    /// 同一详情页 5 分钟内重复事件只记一笔；超过窗口后可再记一笔。
    #[test]
    fn red_packet_dedup_within_five_minutes() {
        let db = temp_db("rp_dedup");
        let draft = rp_draft(BillKind::Income, 1, "<发送者>的红包");
        let now = draft.occurred_at;
        let store = |at: i64| {
            store_draft_with_order(
                &db,
                "com.tencent.mm",
                "rp-fp",
                Channel::A11y,
                &draft,
                Some("微信零钱"),
                None,
                Some("红包"),
                None,
                at,
                Lang::Zh,
            )
            .unwrap()
        };
        assert!(matches!(store(now), StoreResult::Stored { .. }));
        assert!(matches!(store(now + 4 * 60_000), StoreResult::Duplicate));
        // 窗口外：已知限制，重开同一详情页可能再记一笔。
        assert!(matches!(
            store(now + 6 * 60_000),
            StoreResult::Stored { .. }
        ));
        let conn = open_test(&db);
        let list = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(list.len(), 2, "5 分钟内 1 笔，窗口外第 2 笔");
        let _ = std::fs::remove_file(&db);
    }

    /// 红包来源不追加「同额账单，请核对是否重复」：收发/不同发送者同额 0.01 是
    /// 正常场景，红包已有自己的 5 分钟去重键。
    #[test]
    fn red_packet_has_no_same_amount_hint() {
        let db = temp_db("rp_no_hint");
        let now = 1_760_000_000_000;
        let mut first = rp_draft(BillKind::Income, 1, "<甲>的红包");
        first.occurred_at = now;
        let mut second = rp_draft(BillKind::Income, 1, "<乙>的红包");
        second.occurred_at = now + 1_000;
        for (d, at) in [(&first, now), (&second, now + 1_000)] {
            let r = store_draft_with_order(
                &db,
                "com.tencent.mm",
                "rp-fp",
                Channel::A11y,
                d,
                Some("微信零钱"),
                None,
                Some("红包"),
                None,
                at,
                Lang::Zh,
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Stored { .. }), "{r:?}");
        }
        let hint = strings(Lang::Zh).auto_remark_same_amount;
        let conn = open_test(&db);
        let list = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(list.len(), 2);
        for d in &list {
            assert!(
                d.remark.as_deref().is_none_or(|r| !r.contains(hint)),
                "红包备注不应带同额提示: {:?}",
                d.remark
            );
        }
        let _ = std::fs::remove_file(&db);
    }

    /// 对照：非红包的同额自动明细仍保留「同额」提示（本修复只针对红包来源）。
    #[test]
    fn non_red_packet_still_gets_same_amount_hint() {
        // 多条同额提示用例并行跑在同一进程；共用库名会互相删库/改配置，
        // 表现为随机失败，故各自用独立库名。
        let db = temp_db("non_rp_same_amount_hint");
        let now = 1_760_000_000_000;
        let first = expense_draft("甲店");
        let mut second = expense_draft("乙店");
        second.occurred_at = now + 1_000;
        for (d, fp, at) in [(&first, "page-a", now), (&second, "page-b", now + 1_000)] {
            let r = store_draft_with_order(
                &db,
                "com.example.app",
                fp,
                Channel::A11y,
                d,
                Some("现金"),
                None,
                Some("午餐"),
                None,
                at,
                Lang::Zh,
            )
            .unwrap();
            assert!(matches!(r, StoreResult::Stored { .. }), "{r:?}");
        }
        let hint = strings(Lang::Zh).auto_remark_same_amount;
        let conn = open_test(&db);
        let list = DetailRepo::new(&conn)
            .list_by_range(seed::DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(list.len(), 2);
        assert!(
            list.iter()
                .any(|d| d.remark.as_deref().is_some_and(|r| r.contains(hint))),
            "非红包同额仍应提示"
        );
        let _ = std::fs::remove_file(&db);
    }

    /// 红包键带对方：同金额但不同发送者的两个红包不会被 5 分钟窗口合并。
    #[test]
    fn red_packet_different_counterparties_are_distinct() {
        let db = temp_db("rp_counterparty");
        let now = 1_760_000_000_000;
        let mut a = rp_draft(BillKind::Income, 1, "<甲>的红包");
        a.occurred_at = now;
        let mut b = rp_draft(BillKind::Income, 1, "<乙>的红包");
        b.occurred_at = now;
        let store = |d: &DraftBill| {
            store_draft_with_order(
                &db,
                "com.tencent.mm",
                "rp-fp",
                Channel::A11y,
                d,
                Some("微信零钱"),
                None,
                Some("红包"),
                None,
                now + 1_000,
                Lang::Zh,
            )
            .unwrap()
        };
        assert!(matches!(store(&a), StoreResult::Stored { .. }));
        assert!(matches!(store(&b), StoreResult::Stored { .. }));
        let _ = std::fs::remove_file(&db);
    }

    // ---- 面板备注/照片（ADR-0078）----

    fn temp_panel_dir(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "rstar-auto-panel-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn panel_token() -> String {
        "abcdef0123456789abcdef0123456789".to_string()
    }

    fn write_panel_stage(
        files_dir: &std::path::Path,
        token: &str,
        seq: u32,
        bytes: &[u8],
    ) -> String {
        let dir = files_dir.join("panel-photo-stage").join(token);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(format!("{seq}.jpg")), bytes).unwrap();
        format!("{{\"s\":[\"{token}/{seq}.jpg\"]}}")
    }

    fn details_count(conn: &Connection) -> i64 {
        conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap()
    }

    #[test]
    fn quick_entry_with_photos_writes_remark_img_json_and_reuses_single_tx() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let files_dir = temp_panel_dir("quick-photo");
        let token = panel_token();
        let manifest = write_panel_stage(&files_dir, &token, 0, b"jpeg");
        let now = 1_760_000_000_000;
        let id = crate::panel_photo::run_confirm_with_photos(
            &conn,
            &files_dir,
            seed::DEFAULT_BOOK_ID,
            &manifest,
            now,
            |photos| {
                quick_entry_on(
                    &conn,
                    seed::DEFAULT_BOOK_ID,
                    detail_type::EXPENSE,
                    1234,
                    cat,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "合成-午餐",
                    photos,
                    now,
                )
            },
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.from_src, source::MANUAL);
        assert_eq!(d.remark.as_deref(), Some("合成-午餐"));
        assert_eq!(
            d.img_json.as_deref(),
            Some(format!("{{\"s\":[\"book_1/panel_{token}_0.jpg\"]}}").as_str())
        );
        let bal = AccountRepo::new(&conn)
            .get(seed::DEFAULT_ACCOUNT_ID)
            .unwrap()
            .balance_cents;
        assert_eq!(bal, -1234, "余额只算一次");
        assert_eq!(count_config_prefix(&conn, "auto_draft:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_confirmed:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 0);
        let target = files_dir
            .join("rstar-photos/gen-1760000000000/photos/book_1")
            .join(format!("panel_{token}_0.jpg"));
        assert_eq!(std::fs::read(&target).unwrap(), b"jpeg");
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn quick_entry_rejects_bad_photos_with_param_and_no_side_effects() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let now = 1_760_000_000_000;
        let before_balance = AccountRepo::new(&conn)
            .get(seed::DEFAULT_ACCOUNT_ID)
            .unwrap()
            .balance_cents;
        let token = panel_token();
        let files_dir = temp_panel_dir("quick-bad");
        let cross = format!("{{\"s\":[\"book_2/panel_{token}_0.jpg\"]}}");
        let ten: Vec<String> = (0..10)
            .map(|i| format!("\"book_1/panel_{token}_{i}.jpg\""))
            .collect();
        let ten = format!("{{\"s\":[{}]}}", ten.join(","));
        let wrong = format!("{{\"s\":[\"book_1/evil_{token}_0.jpg\"]}}");
        for bad in [cross.as_str(), ten.as_str(), wrong.as_str(), "not json"] {
            let err = quick_entry_on(
                &conn,
                seed::DEFAULT_BOOK_ID,
                detail_type::EXPENSE,
                100,
                cat,
                seed::DEFAULT_ACCOUNT_ID,
                0,
                "",
                Some(bad),
                now,
            )
            .unwrap_err();
            assert_eq!(err.code, quick_result::PARAM, "bad={bad}");
        }
        let long_remark = "a".repeat(20_001);
        let err = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            &long_remark,
            None,
            now,
        )
        .unwrap_err();
        assert_eq!(err.code, quick_result::PARAM);
        let err = crate::panel_photo::run_confirm_with_photos::<i64, QuickEntryError, _>(
            &conn,
            &files_dir,
            seed::DEFAULT_BOOK_ID,
            "{\"s\":[\"bad\"]}",
            now,
            |photos| {
                quick_entry_on(
                    &conn,
                    seed::DEFAULT_BOOK_ID,
                    detail_type::EXPENSE,
                    100,
                    cat,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "",
                    photos,
                    now,
                )
            },
        )
        .unwrap_err();
        assert!(matches!(
            err,
            crate::panel_photo::ConfirmError::Photo(crate::panel_photo::PhotoError::Param(_))
        ));
        assert_eq!(details_count(&conn), 0);
        assert_eq!(
            AccountRepo::new(&conn)
                .get(seed::DEFAULT_ACCOUNT_ID)
                .unwrap()
                .balance_cents,
            before_balance
        );
        assert!(!files_dir.join("rstar-photos").exists());
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn quick_entry_empty_photos_leaves_img_json_null() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let id = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            Some("{\"s\":[]}"),
            1_760_000_000_000,
        )
        .unwrap();
        assert!(DetailRepo::new(&conn).get(id).unwrap().img_json.is_none());
    }

    #[test]
    fn confirm_draft_with_photos_writes_img_json_and_deletes_draft() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 2345,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "原标题".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let cfg = auto_config(&conn).unwrap();
        let files_dir = temp_panel_dir("draft-photo");
        let token = panel_token();
        let manifest = write_panel_stage(&files_dir, &token, 0, b"img");
        let result = crate::panel_photo::run_confirm_with_photos(
            &conn,
            &files_dir,
            cfg.book_id,
            &manifest,
            now,
            |photos| {
                confirm_draft_on(
                    &conn,
                    id,
                    0,
                    2345,
                    0,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "合成-备注",
                    photos,
                    now + 10,
                    Lang::Zh,
                )
            },
        )
        .unwrap();
        let detail_id = match result {
            StoreResult::Stored { detail_id, .. } => detail_id,
            other => panic!("unexpected: {other:?}"),
        };
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(d.from_src, source::AUTO);
        assert_eq!(d.remark.as_deref(), Some("合成-备注"));
        assert_eq!(
            d.img_json.as_deref(),
            Some(format!("{{\"s\":[\"book_1/panel_{token}_0.jpg\"]}}").as_str())
        );
        assert!(list_drafts(&conn).unwrap().is_empty());
        let target = files_dir
            .join(format!("rstar-photos/gen-{now}/photos/book_1"))
            .join(format!("panel_{token}_0.jpg"));
        assert!(target.is_file());
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn confirm_draft_bad_photos_preserves_draft_and_claim_and_no_detail() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 2345,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let token = panel_token();
        let bad = format!("{{\"s\":[\"book_2/panel_{token}_0.jpg\"]}}");
        assert!(confirm_draft_on(
            &conn,
            id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            Some(&bad),
            now + 10,
            Lang::Zh,
        )
        .is_err());
        let long_remark = "b".repeat(20_001);
        assert!(confirm_draft_on(
            &conn,
            id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            &long_remark,
            None,
            now + 10,
            Lang::Zh,
        )
        .is_err());
        assert_eq!(list_drafts(&conn).unwrap().len(), 1);
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_confirmed:"), 0);
        assert_eq!(details_count(&conn), 0);
        confirm_draft_on(
            &conn,
            id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now + 20,
            Lang::Zh,
        )
        .unwrap();
        assert_eq!(details_count(&conn), 1);
    }

    #[test]
    fn confirm_draft_idempotent_second_confirm_merges_photos_and_remark() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 500,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let first = confirm_draft_on(
            &conn,
            id,
            0,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now + 10,
            Lang::Zh,
        )
        .unwrap();
        let detail_id = match first {
            StoreResult::Stored { detail_id, .. } => detail_id,
            other => panic!("unexpected: {other:?}"),
        };
        let files_dir = temp_panel_dir("draft-idem");
        let token = panel_token();
        let manifest = write_panel_stage(&files_dir, &token, 0, b"img");
        let cfg = auto_config(&conn).unwrap();
        for i in 0..2 {
            let result = crate::panel_photo::run_confirm_with_photos(
                &conn,
                &files_dir,
                cfg.book_id,
                &manifest,
                now + 20 + i,
                |photos| {
                    confirm_draft_on(
                        &conn,
                        id,
                        0,
                        500,
                        0,
                        seed::DEFAULT_ACCOUNT_ID,
                        0,
                        "补记",
                        photos,
                        now + 20 + i,
                        Lang::Zh,
                    )
                },
            )
            .unwrap();
            assert!(matches!(
                result,
                StoreResult::Stored { detail_id: got, .. } if got == detail_id
            ));
        }
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(
            d.img_json.as_deref(),
            Some(format!("{{\"s\":[\"book_1/panel_{token}_0.jpg\"]}}").as_str())
        );
        assert_eq!(d.remark.as_deref(), Some("补记"));
        assert_eq!(details_count(&conn), 1);
        let gen_dirs: Vec<_> = std::fs::read_dir(files_dir.join("rstar-photos"))
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().starts_with("gen-"))
            .collect();
        assert_eq!(gen_dirs.len(), 1);
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn confirm_draft_duplicate_order_attaches_photos_and_merges_remark() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 500,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        ConfigRepo::new(&conn)
            .set(&format!("{DRAFT_ROW_PREFIX}{id}"), "ord-dup")
            .unwrap();
        let old_keys: Vec<String> = (0..10).map(|i| format!("book_1/old_{i}.jpg")).collect();
        let existing_id = DetailRepo::new(&conn)
            .insert(&rstar_storage::repo::Detail {
                book_id: 1,
                detail_type: 0,
                time_ms: now,
                amount_cents: 500,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                remark: Some("旧备注".into()),
                img_json: Some(crate::panel_photo::encode_photo_paths(&old_keys)),
                last_update_ms: now,
                import_row_key: Some("ord-dup".into()),
                ..Default::default()
            })
            .unwrap();
        let files_dir = temp_panel_dir("draft-dup");
        let token = panel_token();
        let manifest = write_panel_stage(&files_dir, &token, 0, b"img");
        let cfg = auto_config(&conn).unwrap();
        let result = crate::panel_photo::run_confirm_with_photos(
            &conn,
            &files_dir,
            cfg.book_id,
            &manifest,
            now + 10,
            |photos| {
                confirm_draft_on(
                    &conn,
                    id,
                    0,
                    500,
                    0,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "新备注",
                    photos,
                    now + 10,
                    Lang::Zh,
                )
            },
        )
        .unwrap();
        assert!(matches!(
            result,
            StoreResult::Stored { detail_id, .. } if detail_id == existing_id
        ));
        let d = DetailRepo::new(&conn).get(existing_id).unwrap();
        let keys = crate::panel_photo::decode_photo_paths(d.img_json.as_deref().unwrap()).unwrap();
        assert_eq!(keys.len(), 11, "旧 >9 张保留并追加新 key");
        assert_eq!(keys[10], format!("book_1/panel_{token}_0.jpg"));
        assert_eq!(d.remark.as_deref(), Some("旧备注；新备注"));
        assert_eq!(details_count(&conn), 1);
        assert!(list_drafts(&conn).unwrap().is_empty());
        assert_eq!(count_config_prefix(&conn, "auto_confirmed:"), 1);
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 1);
        let id2 = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 500,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        ConfigRepo::new(&conn)
            .set(&format!("{DRAFT_ROW_PREFIX}{id2}"), "ord-dup")
            .unwrap();
        let big_old = "x".repeat(19_000);
        conn.execute(
            "UPDATE details SET remark = ?1 WHERE id = ?2",
            rusqlite::params![big_old, existing_id],
        )
        .unwrap();
        let new_remark = "y".repeat(2_000);
        let photo_json = format!("{{\"s\":[\"book_1/panel_{token}_0.jpg\"]}}");
        let err = confirm_draft_on(
            &conn,
            id2,
            0,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            &new_remark,
            Some(&photo_json),
            now + 30,
            Lang::Zh,
        );
        assert!(err.is_err());
        assert_eq!(details_count(&conn), 1);
        assert!(list_drafts(&conn).unwrap().iter().any(|d| d.id == id2));
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 1);
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn confirm_draft_duplicate_order_merge_failure_rolls_back_draft() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 500,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        ConfigRepo::new(&conn)
            .set(&format!("{DRAFT_ROW_PREFIX}{id}"), "ord-bad")
            .unwrap();
        let existing_id = DetailRepo::new(&conn)
            .insert(&rstar_storage::repo::Detail {
                book_id: 1,
                detail_type: 0,
                time_ms: now,
                amount_cents: 500,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                img_json: Some("not json".into()),
                last_update_ms: now,
                import_row_key: Some("ord-bad".into()),
                ..Default::default()
            })
            .unwrap();
        let token = panel_token();
        let good = format!("{{\"s\":[\"book_1/panel_{token}_0.jpg\"]}}");
        let err = confirm_draft_on(
            &conn,
            id,
            0,
            500,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "新备注",
            Some(&good),
            now + 10,
            Lang::Zh,
        );
        assert!(err.is_err());
        let d = DetailRepo::new(&conn).get(existing_id).unwrap();
        assert_eq!(d.img_json.as_deref(), Some("not json"));
        assert!(d.remark.is_none());
        assert!(list_drafts(&conn).unwrap().iter().any(|d| d.id == id));
        assert_eq!(count_config_prefix(&conn, "auto_confirmed:"), 0);
        assert_eq!(count_config_prefix(&conn, "auto_claim:"), 0);
    }

    #[test]
    fn merge_panel_empty_photos_equals_none_and_still_merges_remark() {
        let conn = seeded();
        let old_img = "{\"s\":[\"book_1/old.jpg\"]}".to_string();
        let detail_id = DetailRepo::new(&conn)
            .insert(&rstar_storage::repo::Detail {
                book_id: 1,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 500,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                img_json: Some(old_img.clone()),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        merge_panel_photo_and_remark_on(&conn, detail_id, 1, Some(""), "空图备注", 10).unwrap();
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(d.remark.as_deref(), Some("空图备注"));
        assert_eq!(d.img_json.as_deref(), Some(old_img.as_str()));
        merge_panel_photo_and_remark_on(&conn, detail_id, 1, Some("{\"s\":[]}"), "第二条", 20)
            .unwrap();
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(d.remark.as_deref(), Some("空图备注；第二条"));
        assert_eq!(d.img_json.as_deref(), Some(old_img.as_str()));
    }

    #[test]
    fn panel_json_omits_legacy_labels_for_zh_en() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let draft_id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        for lang in [Lang::Zh, Lang::En] {
            for json in [
                panel_json(&conn, 0, lang).unwrap(),
                panel_json(&conn, draft_id, lang).unwrap(),
            ] {
                assert!(!json.contains("\"labels\":"), "{json}");
                assert!(!json.contains("\"remarkHint\":"), "{json}");
                assert!(!json.contains("\"photoAdd\":"), "{json}");
            }
        }
        let draft_json = panel_json(&conn, draft_id, Lang::Zh).unwrap();
        assert!(
            draft_json.contains(&format!("\"bookId\":{},", seed::DEFAULT_BOOK_ID)),
            "草稿 JSON 应输出当前账本 bookId: {draft_json}"
        );
    }

    #[test]
    fn confirm_draft_nonempty_photos_without_current_creates_gen_and_recovery_gate_rejects_when_active(
    ) {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let files_dir = temp_panel_dir("draft-gen");
        let token = panel_token();
        let manifest = write_panel_stage(&files_dir, &token, 0, b"img");
        // 恢复临界区内：JNI 的 try_read 与孤儿回收都被拒绝，不落最终文件。
        let gate = crate::recovery_gate::enter("test").unwrap();
        assert!(crate::recovery_gate::try_read().is_err());
        assert!(crate::panel_photo::reclaim_orphan_panel_photos(&conn, &files_dir, now).is_err());
        assert!(!files_dir.join("rstar-photos").exists());
        drop(gate);
        let cfg = auto_config(&conn).unwrap();
        let result = crate::panel_photo::run_confirm_with_photos(
            &conn,
            &files_dir,
            cfg.book_id,
            &manifest,
            now,
            |photos| {
                confirm_draft_on(
                    &conn,
                    id,
                    0,
                    100,
                    0,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "",
                    photos,
                    now + 10,
                    Lang::Zh,
                )
            },
        )
        .unwrap();
        assert!(matches!(result, StoreResult::Stored { .. }));
        let current = std::fs::read_to_string(files_dir.join("rstar-photos/CURRENT")).unwrap();
        assert_eq!(current, format!("gen-{now}"));
        assert!(rstar_storage::photo_sync::is_strict_generation_name(
            &current
        ));
        let target = files_dir
            .join(format!("rstar-photos/gen-{now}/photos/book_1"))
            .join(format!("panel_{token}_0.jpg"));
        assert!(target.is_file());
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn confirm_draft_stage_manifest_rejects_missing_stage_without_side_effects() {
        let conn = seeded();
        let now = 1_760_000_000_000;
        let id = save_draft(
            &conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 100,
                time_ms: now,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: "n".into(),
                created_ms: now,
            },
        )
        .unwrap();
        let files_dir = temp_panel_dir("draft-missing");
        let token = panel_token();
        let manifest = format!("{{\"s\":[\"{token}/0.jpg\"]}}");
        let cfg = auto_config(&conn).unwrap();
        let err = crate::panel_photo::run_confirm_with_photos::<StoreResult, ConfirmDraftError, _>(
            &conn,
            &files_dir,
            cfg.book_id,
            &manifest,
            now,
            |photos| {
                confirm_draft_on(
                    &conn,
                    id,
                    0,
                    100,
                    0,
                    seed::DEFAULT_ACCOUNT_ID,
                    0,
                    "",
                    photos,
                    now + 10,
                    Lang::Zh,
                )
            },
        )
        .unwrap_err();
        assert!(matches!(
            err,
            crate::panel_photo::ConfirmError::Photo(crate::panel_photo::PhotoError::Param(_))
        ));
        assert_eq!(details_count(&conn), 0);
        assert!(list_drafts(&conn).unwrap().iter().any(|d| d.id == id));
        assert!(!files_dir.join("rstar-photos").exists());
        std::fs::remove_dir_all(&files_dir).ok();
    }

    #[test]
    fn wp02_soft_deleted_book_and_category_rejected_in_auto() {
        let dir = std::env::temp_dir().join(format!(
            "rstar-auto-delbook-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("ledger.db");
        let conn = rstar_storage::open_new(&db_path).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        let book2 = rstar_storage::repo::BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "已删自动本".into(),
                ..Default::default()
            })
            .unwrap();
        let cfg_repo = ConfigRepo::new(&conn);
        cfg_repo.set(CONFIG_AUTO_ENABLED, "1").unwrap();
        cfg_repo.set(CONFIG_AUTO_BOOK, &book2.to_string()).unwrap();
        cfg_repo.set(CONFIG_AUTO_MODE, "save").unwrap();
        conn.execute("UPDATE books SET deleted = 1 WHERE id = ?1", [book2])
            .unwrap();

        let now = 1_700_000_000_000i64;
        let bill = |amount: i64| DraftBill {
            kind: BillKind::Expense,
            amount,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: now,
            note: "测试".into(),
            source: "auto:test".into(),
        };
        let auto_draft = |amount: i64, ts: i64| AutoDraft {
            id: 0,
            pkg: "com.eg.android.AlipayGphone".into(),
            kind: 0,
            amount_cents: amount,
            time_ms: ts,
            created_ms: ts,
            account_name: String::new(),
            target_name: String::new(),
            category_name: String::new(),
            note: "测试".into(),
        };
        // A07: 目标账本软删 → 保留草稿并标示失效状态，不直接入账明细
        let res = store_once_with_options(
            &db_path,
            "com.eg.android.AlipayGphone",
            "page-fp-deleted",
            &bill(100),
            None,
            None,
            None,
            None,
            None,
            now,
            Lang::Zh,
            StoreOptions::legacy(Channel::A11y),
            &mut |_| {},
        )
        .unwrap();
        let drafted_id = match res {
            StoreResult::Drafted { draft_id } => draft_id,
            other => panic!("expected Drafted on soft-deleted book, got {other:?}"),
        };
        assert_eq!(details_count(&conn), 0);
        assert!(list_drafts(&conn)
            .unwrap()
            .iter()
            .any(|d| d.id == drafted_id));
        // 同事件重放不得重复建草稿（A07）
        let dup_res = store_once_with_options(
            &db_path,
            "com.eg.android.AlipayGphone",
            "page-fp-deleted",
            &bill(100),
            None,
            None,
            None,
            None,
            None,
            now + 1_000,
            Lang::Zh,
            StoreOptions::legacy(Channel::A11y),
            &mut |_| {},
        )
        .unwrap();
        assert!(matches!(dup_res, StoreResult::Duplicate), "{dup_res:?}");
        assert_eq!(list_drafts(&conn).unwrap().len(), 1);

        // validate_confirm_target / confirm_draft_on：目标账本软删 → 稳定 FX_ERR:book_deleted:
        let cfg = auto_config(&conn).unwrap();
        let draft_id = save_draft(&conn, &auto_draft(200, now)).unwrap();
        let v_err = validate_confirm_target(&conn, &cfg, draft_id).unwrap_err();
        assert!(
            matches!(v_err, ConfirmDraftError::BookDeleted(_)),
            "{v_err:?}"
        );
        let c_err = confirm_draft_on(
            &conn,
            draft_id,
            0,
            200,
            0,
            rstar_storage::seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now + 10,
            Lang::Zh,
        )
        .unwrap_err();
        assert!(
            matches!(c_err, ConfirmDraftError::BookDeleted(_)),
            "{c_err:?}"
        );
        assert!(c_err
            .into_storage_error()
            .to_string()
            .contains("FX_ERR:book_deleted:"));

        // 切回有效默认账本后，已软删分类必须在 confirm_draft_on 被拒绝
        cfg_repo
            .set(
                CONFIG_AUTO_BOOK,
                &rstar_storage::seed::DEFAULT_BOOK_ID.to_string(),
            )
            .unwrap();
        let cat_id: i64 = conn
            .query_row(
                "SELECT id FROM categories WHERE book_id = 1 AND detail_type = 0 LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute("UPDATE categories SET deleted = 1 WHERE id = ?1", [cat_id])
            .unwrap();
        let cat_err = confirm_draft_on(
            &conn,
            draft_id,
            0,
            200,
            cat_id,
            rstar_storage::seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now + 20,
            Lang::Zh,
        )
        .unwrap_err();
        assert!(
            cat_err
                .to_string()
                .contains("所选分类不属于当前账本或账单类型"),
            "{cat_err}"
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn wp07_soft_deleted_target_ocr_draft_keeps_book_key_and_prunes() {
        let dir = std::env::temp_dir().join(format!(
            "rstar_wp07_ocr_soft_del_{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db_path = dir.join("ledger.db");
        let conn = rstar_storage::open_new(&db_path).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        let now = 1_700_000_000_000i64;
        let book2 = rstar_storage::repo::BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "软删OCR本".into(),
                ..Default::default()
            })
            .unwrap();
        let acc2 = rstar_storage::repo::AccountRepo::new(&conn)
            .insert(&rstar_storage::repo::Account {
                book_id: book2,
                name: "OCR账户".into(),
                ..Default::default()
            })
            .unwrap();
        let cfg_repo = ConfigRepo::new(&conn);
        cfg_repo.set(CONFIG_AUTO_ENABLED, "1").unwrap();
        cfg_repo.set(CONFIG_AUTO_BOOK, &book2.to_string()).unwrap();
        cfg_repo.set(CONFIG_AUTO_MODE, "save").unwrap();
        conn.execute("UPDATE books SET deleted = 1 WHERE id = ?1", [book2])
            .unwrap();

        let ocr_opts = StoreOptions {
            channel: Channel::Ocr,
            force_draft: false,
            event_identity: Some("ocr:soft-del-1".into()),
            redact_diag_names: true,
            draft_side_keys: Some(DraftSideKeys {
                currency: "CNY".into(),
                book_id: 0, // 由 store_once_with_options 按 cfg.book_id 修正
            }),
        };
        let bill = |amt: i64, note: &str| DraftBill {
            kind: BillKind::Expense,
            amount: amt,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: now,
            note: note.into(),
            source: "auto:test".into(),
        };
        let res = store_once_with_options(
            &db_path,
            "com.eg.android.AlipayGphone",
            "page-ocr-soft-del-1",
            &bill(1500, "软删OCR草稿"),
            None,
            None,
            None,
            None,
            None,
            now,
            Lang::Zh,
            ocr_opts,
            &mut |_| {},
        )
        .unwrap();
        let draft_id = match res {
            StoreResult::Drafted { draft_id } => draft_id,
            other => panic!("expected Drafted, got {other:?}"),
        };
        let stored_book = cfg_repo.get(&ocr_draft_book_key(draft_id)).unwrap();
        assert_eq!(stored_book.as_deref(), Some(book2.to_string().as_str()));

        // 目标账本仍软删时确认必须返回稳定 FX_ERR:book_deleted:
        let err = confirm_draft_on(
            &conn,
            draft_id,
            0,
            1500,
            0,
            acc2,
            0,
            "软删OCR草稿",
            None,
            now + 5,
            Lang::Zh,
        )
        .unwrap_err();
        assert!(err
            .into_storage_error()
            .to_string()
            .contains("FX_ERR:book_deleted:"));

        // 恢复目标账本后该草稿可以正常确认（book_id 不再为 0）
        conn.execute("UPDATE books SET deleted = 0 WHERE id = ?1", [book2])
            .unwrap();
        let saved = confirm_draft_on(
            &conn,
            draft_id,
            0,
            1500,
            0,
            acc2,
            0,
            "软删OCR草稿",
            None,
            now + 10,
            Lang::Zh,
        )
        .unwrap();
        assert!(matches!(saved, StoreResult::Stored { .. }), "{saved:?}");
        // 确认后不得残留无消费者的 auto_draft_book_deleted（含旧冒号/下划线前缀）死键
        let leftover_dead_keys: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM configs WHERE key LIKE 'auto_draft_book_deleted%'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(leftover_dead_keys, 0);

        // 验证软删目标下走 maybe_prune（预填超量草稿后触发修剪间隔，再重放重复事件）
        conn.execute("UPDATE books SET deleted = 1 WHERE id = ?1", [book2])
            .unwrap();
        for i in 0..(DRAFT_MAX + 5) {
            save_draft(
                &conn,
                &AutoDraft {
                    id: 0,
                    pkg: "com.eg.android.AlipayGphone".into(),
                    kind: 0,
                    amount_cents: 100 + i as i64,
                    time_ms: now + 100 + i as i64,
                    created_ms: now + 100 + i as i64,
                    account_name: String::new(),
                    target_name: String::new(),
                    category_name: String::new(),
                    note: format!("prune-{i}"),
                },
            )
            .unwrap();
        }
        let prune_ts_1 =
            LAST_PRUNE_MS.load(Ordering::Relaxed).max(now) + PRUNE_INTERVAL_MS + 10_000;
        let after_prune = store_once_with_options(
            &db_path,
            "com.eg.android.AlipayGphone",
            "prune-trigger-fp",
            &bill(999, "prune-trigger"),
            None,
            None,
            None,
            None,
            None,
            prune_ts_1,
            Lang::Zh,
            StoreOptions::legacy(Channel::A11y),
            &mut |_| {},
        )
        .unwrap();
        assert!(matches!(after_prune, StoreResult::Drafted { .. }));
        // 重放同一事件并跨过下一修剪窗口：返回 Duplicate 且总量被修剪到 DRAFT_MAX
        let prune_ts_2 =
            LAST_PRUNE_MS.load(Ordering::Relaxed).max(prune_ts_1) + PRUNE_INTERVAL_MS + 20_000;
        let after_dup = store_once_with_options(
            &db_path,
            "com.eg.android.AlipayGphone",
            "prune-trigger-fp",
            &bill(999, "prune-trigger"),
            None,
            None,
            None,
            None,
            None,
            prune_ts_2,
            Lang::Zh,
            StoreOptions::legacy(Channel::A11y),
            &mut |_| {},
        )
        .unwrap();
        assert!(matches!(after_dup, StoreResult::Duplicate), "{after_dup:?}");
        // maybe_prune 在事务内先将 1005 条裁至 DRAFT_MAX 再插入新草稿（1001）；
        // 随后 Duplicate 提前返回不提交事务，因此结果保持为 DRAFT_MAX + 1（远小于 1005 且未倍增）。
        assert_eq!(list_drafts(&conn).unwrap().len(), DRAFT_MAX + 1);
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn wp03_same_amount_hint_filters_drafts_by_ocr_draft_book() {
        let conn = seeded();
        let now = 1_700_000_000_000i64;
        let book2 = rstar_storage::repo::BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "第二本".into(),
                ..Default::default()
            })
            .unwrap();
        let draft = AutoDraft {
            id: 0,
            pkg: "com.eg.android.AlipayGphone".into(),
            kind: 0,
            amount_cents: 2345,
            time_ms: now - 1_000,
            created_ms: now - 1_000,
            account_name: String::new(),
            target_name: String::new(),
            category_name: String::new(),
            note: "同额测试".into(),
        };
        let d_id = save_draft(&conn, &draft).unwrap();
        ConfigRepo::new(&conn)
            .set(&ocr_draft_book_key(d_id), &book2.to_string())
            .unwrap();
        let bill = DraftBill {
            kind: BillKind::Expense,
            amount: 2345,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: now,
            note: "同额测试".into(),
            source: "auto:test".into(),
        };
        // 另一账本的同额草稿不应触发当前账本的同额提示
        assert!(same_amount_hint(&conn, 1, &bill, now, Lang::Zh)
            .unwrap()
            .is_none());
        // 同一账本应正常触发
        assert!(same_amount_hint(&conn, book2, &bill, now, Lang::Zh)
            .unwrap()
            .is_some());
    }

    #[test]
    fn a15_default_account_per_book_migration_is_idempotent_and_no_overwrite() {
        let conn = seeded();
        let acc_repo = AccountRepo::new(&conn);
        let acc1 = acc_repo
            .insert(&Account {
                book_id: 1,
                name: "卡1".into(),
                ..Default::default()
            })
            .unwrap();
        let acc2 = acc_repo
            .insert(&Account {
                book_id: 1,
                name: "卡2".into(),
                ..Default::default()
            })
            .unwrap();
        let cfg = ConfigRepo::new(&conn);
        assert_eq!(default_account_for_book(&conn, 1), None);
        // 目标键已存在时不覆盖，仅清理旧键并写哨兵
        cfg.set(CONFIG_CREATE_DEFAULT_ACCOUNT, &acc1.to_string())
            .unwrap();
        cfg.set(&default_account_config_key(1), &acc2.to_string())
            .unwrap();
        migrate_default_account_per_book(&conn).unwrap();
        assert_eq!(default_account_for_book(&conn, 1), Some(acc2));
        assert_eq!(cfg.get(CONFIG_CREATE_DEFAULT_ACCOUNT).unwrap(), None);
        assert_eq!(
            cfg.get(CONFIG_MIGRATED_DEFAULT_ACCOUNT_PER_BOOK)
                .unwrap()
                .as_deref(),
            Some("1")
        );
        // 哨兵存在时二次运行完全幂等
        cfg.set(CONFIG_CREATE_DEFAULT_ACCOUNT, &acc1.to_string())
            .unwrap();
        migrate_default_account_per_book(&conn).unwrap();
        assert_eq!(default_account_for_book(&conn, 1), Some(acc2));

        // 无哨兵且无目标键时迁入对应账本
        conn.execute(
            "DELETE FROM configs WHERE key IN (?1, ?2)",
            [
                CONFIG_MIGRATED_DEFAULT_ACCOUNT_PER_BOOK,
                &default_account_config_key(1),
            ],
        )
        .unwrap();
        migrate_default_account_per_book(&conn).unwrap();
        assert_eq!(default_account_for_book(&conn, 1), Some(acc1));
        assert_eq!(default_account_for_book(&conn, 999), None);
    }

    #[test]
    fn b03_app_language_from_conn_maps_values_and_default() {
        let conn = seeded();
        assert_eq!(app_language_from_conn(&conn, Lang::Zh), Lang::Zh);
        assert_eq!(app_language_from_conn(&conn, Lang::En), Lang::En);
        let cfg = ConfigRepo::new(&conn);
        cfg.set(CONFIG_APP_LANGUAGE, "en").unwrap();
        assert_eq!(app_language_from_conn(&conn, Lang::Zh), Lang::En);
        cfg.set(CONFIG_APP_LANGUAGE, "zh").unwrap();
        assert_eq!(app_language_from_conn(&conn, Lang::En), Lang::Zh);
        cfg.set(CONFIG_APP_LANGUAGE, "system").unwrap();
        assert_eq!(app_language_from_conn(&conn, Lang::En), Lang::En);
        cfg.set(CONFIG_APP_LANGUAGE, "fr").unwrap();
        assert_eq!(app_language_from_conn(&conn, Lang::Zh), Lang::Zh);
    }

    fn draft_with_time(conn: &Connection, time_ms: TimestampMs, note: &str) -> i64 {
        static NEXT_CREATED_MS: std::sync::atomic::AtomicI64 =
            std::sync::atomic::AtomicI64::new(1_760_000_000_000);
        let created_ms = NEXT_CREATED_MS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        save_draft(
            conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind: 0,
                amount_cents: 2345,
                time_ms,
                account_name: String::new(),
                target_name: String::new(),
                category_name: String::new(),
                note: note.into(),
                created_ms,
            },
        )
        .unwrap()
    }

    /// 73B：confirm_draft_on_at 的时间合同——Some 只校验 >0（不拒绝非分钟整点）、
    /// None 保留草稿原 time_ms 或回退 now_ms、now<=0 拒绝且不残留 claim、幂等不改时间。
    #[test]
    fn confirm_draft_on_at_covers_some_none_and_idempotency() {
        let conn = seeded();
        let now = 1_760_000_200_000_i64;
        let chosen = 1_760_000_123_456_i64;
        let detail_count = |conn: &Connection| -> i64 {
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
                .unwrap()
        };

        // Some(ms>0) 原样写入（含秒/毫秒，不强制 %60000==0），审计用 now_ms。
        let some_id = draft_with_time(&conn, 1_760_000_000_456, "some");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on_at(
            &conn,
            some_id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            Some(chosen),
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("Some(ms>0) 应保存成功");
        };
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(d.time_ms, chosen);
        assert_eq!(d.last_update_ms, now);
        // 幂等命中不改原时间；即使第二次传了不同的 Some。
        let replay = confirm_draft_on_at(
            &conn,
            some_id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            Some(chosen + 60_000),
            now + 999,
            Lang::Zh,
        )
        .unwrap();
        let StoreResult::Stored {
            detail_id: replay_id,
            ..
        } = replay
        else {
            panic!("幂等确认应返回 Stored");
        };
        assert_eq!(replay_id, detail_id);
        let after_replay = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(after_replay.time_ms, chosen);
        assert_eq!(after_replay.last_update_ms, now);

        // None + draft.time_ms>0：逐毫秒保留原值。
        let keep_id = draft_with_time(&conn, 1_760_000_000_789, "keep");
        let StoreResult::Stored {
            detail_id: keep_detail,
            ..
        } = confirm_draft_on_at(
            &conn,
            keep_id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            None,
            now,
            Lang::Zh,
        )
        .unwrap()
        else {
            panic!("None 保留草稿时间应成功");
        };
        let kept = DetailRepo::new(&conn).get(keep_detail).unwrap();
        assert_eq!(kept.time_ms, 1_760_000_000_789);
        assert_eq!(kept.last_update_ms, now);

        // None + draft.time_ms<=0：回退 now_ms（正数）。
        let fallback_now = 1_760_000_600_123_i64;
        let zero_id = draft_with_time(&conn, 0, "zero");
        let StoreResult::Stored {
            detail_id: zero_detail,
            ..
        } = confirm_draft_on_at(
            &conn,
            zero_id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            None,
            fallback_now,
            Lang::Zh,
        )
        .unwrap()
        else {
            panic!("time_ms=0 应回退 now_ms");
        };
        let zero = DetailRepo::new(&conn).get(zero_detail).unwrap();
        assert_eq!(zero.time_ms, fallback_now);
        assert_eq!(zero.last_update_ms, fallback_now);

        let neg_id = draft_with_time(&conn, -7, "neg");
        let StoreResult::Stored {
            detail_id: neg_detail,
            ..
        } = confirm_draft_on_at(
            &conn,
            neg_id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            None,
            fallback_now + 1,
            Lang::Zh,
        )
        .unwrap()
        else {
            panic!("time_ms<0 应回退 now_ms");
        };
        let neg = DetailRepo::new(&conn).get(neg_detail).unwrap();
        assert_eq!(neg.time_ms, fallback_now + 1);

        // Some(0)/负数拒绝，且不写明细、不残留 claim、草稿保留。
        let invalid_id = draft_with_time(&conn, 1_760_000_000_999, "invalid_some");
        let before = detail_count(&conn);
        for bad in [0_i64, -1, i64::MIN] {
            let err = confirm_draft_on_at(
                &conn,
                invalid_id,
                0,
                2345,
                0,
                seed::DEFAULT_ACCOUNT_ID,
                0,
                "",
                None,
                Some(bad),
                now,
                Lang::Zh,
            )
            .unwrap_err();
            assert!(err.to_string().contains("草稿时间无效"), "{err}");
            assert!(ConfigRepo::new(&conn)
                .get(&format!("{CLAIM_PREFIX}{invalid_id}"))
                .unwrap()
                .is_none());
        }
        assert_eq!(detail_count(&conn), before);
        assert!(get_draft(&conn, invalid_id).unwrap().is_some());

        // None + 草稿 time<=0 + now<=0：拒绝并回滚，不残留 claim。
        let zero_now_id = draft_with_time(&conn, 0, "zero_now");
        for bad_now in [0_i64, -10] {
            let err = confirm_draft_on_at(
                &conn,
                zero_now_id,
                0,
                2345,
                0,
                seed::DEFAULT_ACCOUNT_ID,
                0,
                "",
                None,
                None,
                bad_now,
                Lang::Zh,
            )
            .unwrap_err();
            assert!(err.to_string().contains("草稿时间无效"), "{err}");
            assert!(ConfigRepo::new(&conn)
                .get(&format!("{CLAIM_PREFIX}{zero_now_id}"))
                .unwrap()
                .is_none());
        }
        assert_eq!(detail_count(&conn), before);
        assert!(get_draft(&conn, zero_now_id).unwrap().is_some());
    }

    /// 73B：旧 confirm_draft_on 包装等价于 None + draft.time_ms>0 保留原毫秒。
    #[test]
    fn confirm_draft_on_legacy_wrapper_preserves_draft_time() {
        let conn = seeded();
        let draft_time = 1_760_000_000_321_i64;
        let id = draft_with_time(&conn, draft_time, "legacy");
        let now = 1_760_000_444_000_i64;
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            2345,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("旧包装应成功");
        };
        let d = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(d.time_ms, draft_time);
        assert_eq!(d.last_update_ms, now);
    }

    /// 73B：quick_entry_on_at 校验 occurred_at_ms>0 与严格 local_date，明细/审计分离；
    /// 旧 quick_entry_on 包装保持 time_ms=last_update_ms=now_ms。
    #[test]
    fn quick_entry_on_at_validates_time_and_local_date() {
        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let occurred = 1_760_000_000_123_i64;
        let now = occurred + 55_000;
        let id = quick_entry_on_at(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            1234,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "  备注  ",
            None,
            occurred,
            "2025-10-09",
            now,
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.time_ms, occurred);
        assert_eq!(d.last_update_ms, now);
        assert_eq!(d.amount_cents, 1234);
        assert_eq!(d.remark.as_deref(), Some("备注"));

        let count = |conn: &Connection| -> i64 {
            conn.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
                .unwrap()
        };
        let before = count(&conn);
        for bad in [0_i64, -1, i64::MIN] {
            let err = quick_entry_on_at(
                &conn,
                seed::DEFAULT_BOOK_ID,
                detail_type::EXPENSE,
                1234,
                cat,
                seed::DEFAULT_ACCOUNT_ID,
                0,
                "",
                None,
                bad,
                "2025-10-09",
                now,
            )
            .unwrap_err();
            assert_eq!(err.code, quick_result::PARAM);
        }
        for bad_date in [
            "",
            "2025-02-30",
            "2025-02-29",
            "2024-02-30",
            "2025-13-01",
            "2025-00-10",
            "2025-1-09",
            "2025-10-09x",
            "0000-01-01",
        ] {
            let err = quick_entry_on_at(
                &conn,
                seed::DEFAULT_BOOK_ID,
                detail_type::EXPENSE,
                1234,
                cat,
                seed::DEFAULT_ACCOUNT_ID,
                0,
                "",
                None,
                occurred,
                bad_date,
                now,
            )
            .unwrap_err();
            assert_eq!(err.code, quick_result::PARAM, "日期应被拒绝: {bad_date}");
        }
        assert_eq!(count(&conn), before, "拒绝路径不得写库");

        // 闰年 2/29 合法；新值仍只校验 >0（不强制 %60000==0）。
        let leap = quick_entry_on_at(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            100,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            1_709_164_801_234,
            "2024-02-29",
            now,
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(leap).unwrap().time_ms,
            1_709_164_801_234
        );

        // 旧包装：time_ms 与 last_update_ms 都用 now_ms。
        let legacy_now = 1_760_000_777_000_i64;
        let legacy = quick_entry_on(
            &conn,
            seed::DEFAULT_BOOK_ID,
            detail_type::EXPENSE,
            1234,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            legacy_now,
        )
        .unwrap();
        let legacy_detail = DetailRepo::new(&conn).get(legacy).unwrap();
        assert_eq!(legacy_detail.time_ms, legacy_now);
        assert_eq!(legacy_detail.last_update_ms, legacy_now);
    }

    /// 73B：insert_manual_on_at 分离发生时间与审计时间，旧包装保持相等；
    /// 外币明细按传入的 local_date 解析汇率快照。
    #[test]
    fn insert_manual_on_at_separates_time_and_audit_and_uses_local_date_for_fx() {
        use rstar_storage::repo::{ExchangeRate, ExchangeRateRepo};

        let conn = seeded();
        let cat = first_category(&conn, detail_type::EXPENSE);
        let occurred = 1_760_000_000_123_i64;
        let last_update = 1_760_000_999_456_i64;
        let id = crate::api_impl::detail::insert_manual_on_at(
            &conn,
            detail_type::EXPENSE,
            seed::DEFAULT_BOOK_ID,
            5000,
            0,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            occurred,
            last_update,
            "remark".into(),
            seed::RMB_ID,
            "2025-10-09",
            None,
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.time_ms, occurred);
        assert_eq!(d.last_update_ms, last_update);
        assert_eq!(d.amount_cents, 5000);

        let legacy = crate::api_impl::detail::insert_manual_on(
            &conn,
            detail_type::EXPENSE,
            seed::DEFAULT_BOOK_ID,
            5000,
            0,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            occurred,
            "legacy".into(),
            seed::RMB_ID,
            "2025-10-09",
            None,
        )
        .unwrap();
        let legacy_detail = DetailRepo::new(&conn).get(legacy).unwrap();
        assert_eq!(legacy_detail.time_ms, occurred);
        assert_eq!(legacy_detail.last_update_ms, occurred);

        let usd_id: i64 = 9;
        conn.execute(
            "INSERT INTO currencies(id, code, name, decimals, decimals_unknown, use,
                 rate_e8, rate_source, custom)
             VALUES (?1, 'USD', '美元', 2, 0, 1, 0, '', 0)",
            [usd_id],
        )
        .unwrap();
        let rates = ExchangeRateRepo::new(&conn);
        for (date, rate_e8) in [
            ("2025-10-08", 700_000_000_i64),
            ("2025-10-09", 800_000_000_i64),
        ] {
            rates
                .upsert(&ExchangeRate {
                    rate_date: date.into(),
                    base_code: "CNY".into(),
                    quote_code: "USD".into(),
                    rate_e8,
                    source: "frankfurter".into(),
                    fetched_ms: occurred,
                })
                .unwrap();
        }
        let fx_1 = crate::api_impl::detail::insert_manual_on_at(
            &conn,
            detail_type::EXPENSE,
            seed::DEFAULT_BOOK_ID,
            10_000,
            0,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            occurred,
            last_update,
            String::new(),
            usd_id,
            "2025-10-08",
            None,
        )
        .unwrap();
        let fx_2 = crate::api_impl::detail::insert_manual_on_at(
            &conn,
            detail_type::EXPENSE,
            seed::DEFAULT_BOOK_ID,
            10_000,
            0,
            cat,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            occurred,
            last_update,
            String::new(),
            usd_id,
            "2025-10-09",
            None,
        )
        .unwrap();
        let snap_1 = DetailRepo::new(&conn).currency_snapshot(fx_1).unwrap();
        let snap_2 = DetailRepo::new(&conn).currency_snapshot(fx_2).unwrap();
        assert_eq!(snap_1.1, "2025-10-08");
        assert_eq!(snap_2.1, "2025-10-09");
        assert_ne!(snap_1.0, snap_2.0, "local_date 应命中不同汇率日");
    }

    /// 73B：panel_json/quick_panel_json 带顶层 `lang`，中英文一致，且不再输出旧 labels。
    #[test]
    fn panel_json_exposes_lang_without_legacy_labels_for_zh_en() {
        let conn = seeded();
        let draft_id = draft_with_time(&conn, 1_760_000_000_123, "json");
        let cases = [(Lang::Zh, "zh"), (Lang::En, "en")];
        for (lang, tag) in cases {
            let quick = panel_json(&conn, 0, lang).unwrap();
            let draft = panel_json(&conn, draft_id, lang).unwrap();
            for json in [&quick, &draft] {
                assert!(json.contains(&format!("\"lang\":\"{tag}\"")), "{json}");
                assert!(json.contains("\"swapAmountColors\":true"), "{json}");
                assert!(json.contains("\"accounts\":["), "{json}");
                assert!(!json.contains("\"labels\":"), "{json}");
            }
            assert!(quick.contains("\"quick\":true"), "{quick}");
            assert!(quick.contains("\"timeMs\":0"), "{quick}");
            assert!(draft.contains("\"timeMs\":1760000000123"), "{draft}");
            assert!(draft.contains("\"draftId\":"), "{draft}");
        }
    }

    fn draft_with_category(conn: &Connection, kind: i32, category_name: &str, note: &str) -> i64 {
        static NEXT_CREATED_MS: std::sync::atomic::AtomicI64 =
            std::sync::atomic::AtomicI64::new(1_760_100_000_000);
        let created_ms = NEXT_CREATED_MS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        save_draft(
            conn,
            &AutoDraft {
                id: 0,
                pkg: "com.tencent.mm".into(),
                kind,
                amount_cents: 2345,
                time_ms: 1_760_000_000_000,
                account_name: String::new(),
                target_name: String::new(),
                category_name: category_name.into(),
                note: note.into(),
                created_ms,
            },
        )
        .unwrap()
    }

    fn panel_common_ids(json: &str, kind: i64) -> Vec<i64> {
        let section_start = json
            .find("\"commonCategories\":{")
            .expect("commonCategories");
        let section = &json[section_start..];
        let (start_marker, end_marker) = match kind {
            0 => ("\"0\":[", "],\"1\":["),
            1 => ("\"1\":[", "]},"),
            _ => panic!("unsupported kind"),
        };
        let begin = section.find(start_marker).expect("kind start") + start_marker.len();
        let end = section[begin..].find(end_marker).expect("kind end") + begin;
        section[begin..end]
            .split("\"id\":")
            .skip(1)
            .map(|part| {
                part.chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect::<String>()
                    .parse::<i64>()
                    .unwrap()
            })
            .collect()
    }

    #[test]
    fn panel_json_v2_adds_contract_fields_and_keeps_old_shape() {
        let conn = seeded();
        let now = 1_760_000_123_456_i64;
        assert_eq!(panel_open_ms(now), 1_760_000_100_000);
        let draft_id = draft_with_category(&conn, 0, "早餐", "v2");
        let cat = CategoryRepo::new(&conn)
            .find_category_by_name(seed::DEFAULT_BOOK_ID, "早餐")
            .unwrap()
            .unwrap();
        let accounts = AccountRepo::new(&conn)
            .list_by_book(seed::DEFAULT_BOOK_ID)
            .unwrap();
        let account = accounts.first().unwrap();
        let cfg = ConfigRepo::new(&conn);
        cfg.set(CONFIG_THEME_MODE, "dark").unwrap();
        cfg.set(CONFIG_DYNAMIC_THEME, "1").unwrap();
        cfg.set(CONFIG_THEME_SEED, "4283215696").unwrap();
        cfg.set(CONFIG_AMOUNT_COLOR_SWAP, "0").unwrap();
        cfg.set(CONFIG_FONT_SCALE_MODE, "fixed_l").unwrap();
        cfg.set(CONFIG_APP_LANGUAGE, "en").unwrap();
        cfg.set(CONFIG_CREATE_COMMON_CATEGORY_COUNT, "4").unwrap();
        cfg.set(CONFIG_CREATE_COMMON_REMARKS, r#"["加餐","早餐",""]"#)
            .unwrap();

        let cases = [(Lang::Zh, "zh"), (Lang::En, "en")];
        for (lang, tag) in cases {
            let quick = panel_json_at(&conn, 0, lang, now).unwrap();
            let draft = panel_json_at(&conn, draft_id, lang, now).unwrap();
            for json in [&quick, &draft] {
                assert!(json.contains("\"protocolVersion\":1"), "{json}");
                assert!(json.contains("\"schemaVersion\":2"), "{json}");
                assert!(json.contains("\"panelOpenMs\":1760000100000"), "{json}");
                assert!(json.contains("\"commonCategoryCount\":4"), "{json}");
                assert!(json.contains("\"commonCategories\":{\"0\":["), "{json}");
                assert!(json.contains("],\"1\":["), "{json}");
                assert!(
                    json.contains("\"recentRemarks\":[\"加餐\",\"早餐\"]"),
                    "{json}"
                );
                assert!(json.contains(&format!("\"lang\":\"{tag}\"")), "{json}");
                assert!(json.contains("\"swapAmountColors\":false"), "{json}");
                assert!(!json.contains("\"labels\":"), "{json}");
                assert!(
                    json.contains(&format!(
                        "\"kind\":{},\"balanceCents\":{}",
                        account.kind, account.balance_cents
                    )),
                    "{json}"
                );
                assert!(
                    json.contains(&format!(
                        "\"appearance\":{{\"themeMode\":\"dark\",\"dynamicTheme\":true,\
                         \"seedColor\":4283215696,\"amountColorSwap\":false,\
                         \"fontScaleMode\":\"fixed_l\",\"lang\":\"{tag}\",\
                         \"appLanguage\":\"en\"}}"
                    )),
                    "{json}"
                );
            }
            assert!(quick.contains("\"quick\":true"), "{quick}");
            assert!(quick.contains("\"suggestedCategoryId\":0"), "{quick}");
            assert!(
                draft.contains(&format!("\"suggestedCategoryId\":{}", cat.id)),
                "{draft}"
            );
            assert!(
                draft.contains("\"suggestedCategoryName\":\"早餐\""),
                "{draft}"
            );
            assert!(draft.contains("\"draftId\":"), "{draft}");
            assert!(draft.contains("\"amountCents\":2345"), "{draft}");
            assert!(
                draft.contains(&format!("\"bookId\":{},", seed::DEFAULT_BOOK_ID)),
                "{draft}"
            );
            assert!(
                quick.contains(&format!("\"bookId\":{},", seed::DEFAULT_BOOK_ID)),
                "{quick}"
            );
        }
    }

    #[test]
    fn panel_json_auto_book_id_uses_auto_config_book() {
        let conn = seeded();
        let book2 = insert_book(&conn, "旅行账本");
        ConfigRepo::new(&conn)
            .set(CONFIG_AUTO_BOOK, &book2.to_string())
            .unwrap();
        let draft_id = draft_with_category(&conn, 0, "早餐", "book");
        let json = panel_json(&conn, draft_id, Lang::Zh).unwrap();
        assert!(
            json.contains(&format!("\"bookId\":{book2},\"bookName\":\"旅行账本\"")),
            "{json}"
        );
        let quick = panel_json(&conn, 0, Lang::Zh).unwrap();
        assert!(
            quick.contains(&format!("\"bookId\":{},", seed::DEFAULT_BOOK_ID)),
            "{quick}"
        );
    }

    #[test]
    fn panel_appearance_defaults_and_font_scale_resolution() {
        let conn = seeded();
        let json = panel_json_at(&conn, 0, Lang::Zh, 1_760_000_000_000).unwrap();
        assert!(
            json.contains(
                "\"appearance\":{\"themeMode\":\"system\",\"dynamicTheme\":false,\
                 \"seedColor\":0,\"amountColorSwap\":true,\"fontScaleMode\":\"fixed_m\",\
                 \"lang\":\"zh\",\"appLanguage\":\"system\"}"
            ),
            "{json}"
        );
        assert!(json.contains("\"commonCategoryCount\":8"), "{json}");
        assert!(json.contains("\"recentRemarks\":[]"), "{json}");

        let cfg = ConfigRepo::new(&conn);
        for (raw, expected) in [
            ("system", "system"),
            ("fixed_xs", "fixed_xs"),
            ("fixed_s", "fixed_s"),
            ("fixed_m", "fixed_m"),
            ("fixed_l", "fixed_l"),
            ("fixed_xl", "fixed_xl"),
            ("fixed_small", "fixed_m"),
            ("fixed_large", "fixed_l"),
            ("bogus", "fixed_m"),
        ] {
            cfg.set(CONFIG_FONT_SCALE_MODE, raw).unwrap();
            assert_eq!(panel_font_scale_mode(&conn).unwrap(), expected, "{raw}");
        }
        cfg.set(CONFIG_FONT_SCALE_MODE, "").unwrap();
        cfg.set(CONFIG_LEGACY_FONT_SCALE, "large").unwrap();
        assert_eq!(panel_font_scale_mode(&conn).unwrap(), "fixed_l");
        cfg.set(CONFIG_LEGACY_FONT_SCALE, "small").unwrap();
        assert_eq!(panel_font_scale_mode(&conn).unwrap(), "fixed_m");
    }

    #[test]
    fn panel_recent_remarks_merge_details_and_common_setting() {
        let conn = seeded();
        let book = seed::DEFAULT_BOOK_ID;
        let insert = |time_ms: i64, remark: &str| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: book,
                    detail_type: detail_type::EXPENSE,
                    time_ms,
                    amount_cents: 100,
                    currency_id: seed::RMB_ID,
                    currency_rate_x1000: 1000,
                    remark: Some(remark.into()),
                    last_update_ms: time_ms,
                    ..Default::default()
                })
                .unwrap();
        };
        insert(1_000, "午餐");
        insert(2_000, "打车");
        insert(3_000, "午餐");
        insert(4_000, "");
        let cfg = ConfigRepo::new(&conn);
        cfg.set(
            CONFIG_CREATE_COMMON_REMARKS,
            r#"[" 午餐 ","加餐","加餐",""]"#,
        )
        .unwrap();
        let json = panel_json_at(&conn, 0, Lang::Zh, 1_760_000_000_000).unwrap();
        assert!(
            json.contains("\"recentRemarks\":[\"午餐\",\"打车\",\"加餐\"]"),
            "{json}"
        );
        cfg.set(CONFIG_CREATE_COMMON_REMARKS, r#"["未闭合""#)
            .unwrap();
        let json = panel_json_at(&conn, 0, Lang::Zh, 1_760_000_000_000).unwrap();
        assert!(
            json.contains("\"recentRemarks\":[\"午餐\",\"打车\"]"),
            "{json}"
        );
        assert_eq!(
            parse_panel_common_remarks(r#"["a","b\"c","\u52a0\u9910"]"#),
            vec!["a".to_string(), "b\"c".to_string(), "加餐".to_string()]
        );
        assert!(parse_panel_common_remarks("not-json").is_empty());

        let conn2 = seeded();
        for i in 0..11_i64 {
            DetailRepo::new(&conn2)
                .insert(&Detail {
                    book_id: book,
                    detail_type: detail_type::EXPENSE,
                    time_ms: 1_000 + i,
                    amount_cents: 100,
                    currency_id: seed::RMB_ID,
                    currency_rate_x1000: 1000,
                    remark: Some(format!("r{i:02}")),
                    last_update_ms: 1_000 + i,
                    ..Default::default()
                })
                .unwrap();
        }
        ConfigRepo::new(&conn2)
            .set(CONFIG_CREATE_COMMON_REMARKS, r#"["common"]"#)
            .unwrap();
        let json2 = panel_json_at(&conn2, 0, Lang::Zh, 1_760_000_000_000).unwrap();
        assert!(
            json2.contains(
                "\"recentRemarks\":[\"r10\",\"r09\",\"r08\",\"r07\",\"r06\",\
                 \"r05\",\"r04\",\"r03\",\"r02\",\"r01\",\"common\"]"
            ),
            "{json2}"
        );
    }

    #[test]
    fn panel_common_categories_match_home_group_order_and_clamp_count() {
        let conn = seeded();
        let book_id = BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "排序账本".into(),
                currency_id: seed::RMB_ID,
                ..Default::default()
            })
            .unwrap();
        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, book_id)
            .unwrap();
        let repo = CategoryRepo::new(&conn);
        let group_first = repo
            .insert_group(&CategoryGroup {
                book_id,
                detail_type: detail_type::EXPENSE,
                name: "第一组".into(),
                sort: 10,
                ..Default::default()
            })
            .unwrap();
        let group_second = repo
            .insert_group(&CategoryGroup {
                book_id,
                detail_type: detail_type::EXPENSE,
                name: "第二组".into(),
                sort: 20,
                ..Default::default()
            })
            .unwrap();
        let insert_cat = |group_id: i64, name: &str, sort: i64, common_sort: i64| {
            repo.insert_category(&Category {
                book_id,
                detail_type: detail_type::EXPENSE,
                group_id,
                name: name.into(),
                sort,
                common_sort,
                ..Default::default()
            })
            .unwrap()
        };
        // 故意乱序插入；组内应先按 common_sort 再按 sort 排序。
        let tie_late = insert_cat(group_first, "组一·十", 2, 10);
        let tie_early = insert_cat(group_first, "组一·十早", 1, 10);
        let eleven = insert_cat(group_first, "组一·十一", 0, 11);
        let mut second_ids = Vec::new();
        for i in 0..12_i64 {
            second_ids.push(insert_cat(group_second, &format!("组二{i:02}"), 100 - i, i));
        }
        let income_group = repo
            .insert_group(&CategoryGroup {
                book_id,
                detail_type: detail_type::INCOME,
                name: "收入组".into(),
                sort: 1,
                ..Default::default()
            })
            .unwrap();
        let income_ids: Vec<i64> = ["收一", "收二"]
            .iter()
            .map(|name| {
                repo.insert_category(&Category {
                    book_id,
                    detail_type: detail_type::INCOME,
                    group_id: income_group,
                    name: (*name).into(),
                    sort: 0,
                    common_sort: 0,
                    ..Default::default()
                })
                .unwrap()
            })
            .collect();
        let ordered_expense_prefix = vec![tie_early, tie_late, eleven];

        let cases: [(&str, i64); 6] = [
            ("", 8),
            ("4", 4),
            ("12", 12),
            ("100", 12),
            ("1", 4),
            ("abc", 8),
        ];
        for (raw, expected_count) in cases {
            let cfg = ConfigRepo::new(&conn);
            if raw.is_empty() {
                cfg.delete(CONFIG_CREATE_COMMON_CATEGORY_COUNT).unwrap();
            } else {
                cfg.set(CONFIG_CREATE_COMMON_CATEGORY_COUNT, raw).unwrap();
            }
            let json = panel_json_at(&conn, 0, Lang::Zh, 1_760_000_000_000).unwrap();
            assert!(
                json.contains(&format!("\"commonCategoryCount\":{expected_count}")),
                "{json}"
            );
            let mut expected_ids = ordered_expense_prefix.clone();
            let remaining = (expected_count as usize).saturating_sub(3);
            expected_ids.extend(second_ids.iter().take(remaining).copied());
            assert_eq!(panel_common_ids(&json, 0), expected_ids, "count raw={raw}");
            assert_eq!(panel_common_ids(&json, 1), income_ids, "income raw={raw}");
        }
        // 全局按 common_sort 排序会把第二组排到第一组前面；组序必须优先。
        ConfigRepo::new(&conn)
            .set(CONFIG_CREATE_COMMON_CATEGORY_COUNT, "8")
            .unwrap();
        let json = panel_json_at(&conn, 0, Lang::Zh, 1_760_000_000_000).unwrap();
        let ids = panel_common_ids(&json, 0);
        assert_eq!(
            ids,
            vec![
                tie_early,
                tie_late,
                eleven,
                second_ids[0],
                second_ids[1],
                second_ids[2],
                second_ids[3],
                second_ids[4],
            ]
        );
    }

    #[test]
    fn panel_suggested_category_and_confirm_races_follow_old_fallback() {
        let conn = seeded();
        let now = 1_760_000_200_000_i64;
        let repo = CategoryRepo::new(&conn);
        let group = repo
            .insert_group(&CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                name: "竞态组".into(),
                sort: 900,
                ..Default::default()
            })
            .unwrap();
        let other_group = repo
            .insert_group(&CategoryGroup {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                name: "竞态二组".into(),
                sort: 901,
                ..Default::default()
            })
            .unwrap();
        let new_cat = |group_id: i64, name: &str| {
            repo.insert_category(&Category {
                book_id: seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                group_id,
                name: name.into(),
                ..Default::default()
            })
            .unwrap()
        };
        let c_rename = new_cat(group, "竞态改名");
        let c_delete = new_cat(group, "竞态删除");
        let c_dup = new_cat(group, "竞态重名");

        // 唯一匹配：只显示建议，保存回传 0 仍按旧规则解析到同一分类。
        let id = draft_with_category(&conn, 0, "竞态改名", "base");
        let json = panel_json_at(&conn, id, Lang::Zh, now).unwrap();
        assert!(
            json.contains(&format!("\"suggestedCategoryId\":{c_rename}")),
            "{json}"
        );
        assert!(
            json.contains("\"suggestedCategoryName\":\"竞态改名\""),
            "{json}"
        );
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("baseline should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            Some(c_rename)
        );

        // 改名竞态：未触碰回传 0 按原名解析不到；显式正数保留原 id 语义。
        crate::api_impl::category::rename_category_on(&conn, c_rename, "竞态改名改".into())
            .unwrap();
        let id = draft_with_category(&conn, 0, "竞态改名", "rename");
        let json = panel_json_at(&conn, id, Lang::Zh, now).unwrap();
        assert!(json.contains("\"suggestedCategoryId\":0"), "{json}");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("rename fallback should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            None
        );
        let explicit = draft_with_category(&conn, 0, "竞态改名改", "rename-explicit");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            explicit,
            0,
            100,
            c_rename,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("rename explicit should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            Some(c_rename)
        );

        // 删除竞态：未触碰按旧规则留空；显式正数被 Rust 拒绝。
        let id = draft_with_category(&conn, 0, "竞态删除", "delete");
        crate::api_impl::category::soft_delete_category_on(&conn, c_delete).unwrap();
        let json = panel_json_at(&conn, id, Lang::Zh, now).unwrap();
        assert!(json.contains("\"suggestedCategoryId\":0"), "{json}");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("delete fallback should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            None
        );
        let explicit = draft_with_category(&conn, 0, "竞态删除", "delete-explicit");
        assert!(confirm_draft_on(
            &conn,
            explicit,
            0,
            100,
            c_delete,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .is_err());

        // 重名竞态：未触碰因歧义留空；显式正数仍指向原分类。
        let id = draft_with_category(&conn, 0, "竞态重名", "dup");
        let _duplicate = new_cat(other_group, "竞态重名");
        let json = panel_json_at(&conn, id, Lang::Zh, now).unwrap();
        assert!(json.contains("\"suggestedCategoryId\":0"), "{json}");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            id,
            0,
            100,
            0,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("duplicate fallback should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            None
        );
        let explicit = draft_with_category(&conn, 0, "竞态重名", "dup-explicit");
        let StoreResult::Stored { detail_id, .. } = confirm_draft_on(
            &conn,
            explicit,
            0,
            100,
            c_dup,
            seed::DEFAULT_ACCOUNT_ID,
            0,
            "",
            None,
            now,
            Lang::Zh,
        )
        .unwrap() else {
            panic!("duplicate explicit should store");
        };
        assert_eq!(
            DetailRepo::new(&conn).get(detail_id).unwrap().category_id,
            Some(c_dup)
        );
    }
}

#[cfg(test)]
#[path = "auto_ocr_rb2_tests.rs"]
mod ocr_rb2_tests;
#[cfg(test)]
#[path = "auto_ocr_test_support.rs"]
mod ocr_test_support;
#[cfg(test)]
#[path = "auto_ocr_tests.rs"]
mod ocr_tests;
