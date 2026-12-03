//! I2：全库候选、冻结预检、幂等事务与原子发布（`host-import`）。
//!
//! 流程：`preflight`（只读，不碰目标）→ `build_candidate`（同盘唯一候选，
//! 单事务写入并硬对账）→ `publish_candidate`（安全副本 + 原子替换 + 重开
//! 复验，失败回滚）。候选通过前目标库不变；`import_to_db` 的“先删旧输出”
//! 行为不在此复用。
//!
//! 幂等：预检凭证由 `输入内容摘要 + 转换版本 + 活动本 + 目标修订号` 决定；
//! 发布成功后在 `state_dir` 写脱敏回执。同一来源/选项、目标未变化时再次
//! 预检返回 `already_imported`；目标之后被编辑则旧凭证失效，必须重新预检
//! 并再次确认整库替换，绝不按文件名或金额近似去重。

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};
use sha2::{Digest, Sha256};

use crate::importer::flatbuf_decode::FbTable;
use crate::importer::lmdb_reader::{RawDump, RawRecord};
use crate::importer::migrate::{self, DetailSkipAudit, ImportReport};
use crate::StorageError;

/// 已验证的源模型版本（I0：小星 4.0.8 ObjectBox 模型）。
pub const SOURCE_MODEL_VERSION: &str = "xxjz-objectbox-4.0.8";
/// 转换版本：映射规则变化时必须递增，旧回执随之失效。
pub const CONVERSION_VERSION: u32 = 1;
/// 活动账本配置键（bridge `current_book_id` 同键；候选库必须显式写）。
pub const CURRENT_BOOK_KEY: &str = "current_book_id";

/// 预检选项。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PreflightOptions {
    /// 导入后活动本；`None` = 默认本（id=1，否则最小存活本）。
    pub active_book_id: Option<i64>,
}

/// 来源账本预览（只含结构/计数，不含明细内容）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BookPreview {
    /// 源账本 id
    pub id: i64,
    /// 账本名（导入后原样保留）
    pub name: String,
    /// 源标记：隐藏
    pub hidden: bool,
    /// 源标记：软删（数据保留，但不能选为活动本）
    pub deleted: bool,
    /// 该本明细条数（含软删；无效行不计）
    pub detail_count: i64,
    /// 该本明细金额合计（分，含软删；与 `details.amount_cents` 同口径）
    pub amount_sum_cents: i64,
    /// 最早发生时间（毫秒）
    pub min_time_ms: Option<i64>,
    /// 最晚发生时间（毫秒）
    pub max_time_ms: Option<i64>,
    /// 该本明细出现的币种 id
    pub currency_ids: Vec<i64>,
}

/// 目标库摘要（用于预检绑定与回执复验；只含计数/合计）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TargetSummary {
    /// 账本数
    pub books: i64,
    /// 明细数（含软删）
    pub details: i64,
    /// 明细金额合计（分，含软删）
    pub amount_sum_cents: i64,
    /// 配置键数
    pub configs: i64,
    /// 账户数
    pub accounts: i64,
}

/// 冻结的预检结果。`token` 是后续提交的唯一凭证。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PreflightReport {
    /// 一次性预检凭证（输入/选项/目标修订绑定）
    pub token: String,
    /// 输入内容摘要（SHA-256）
    pub input_digest: String,
    /// 源模型版本
    pub source_model_version: &'static str,
    /// 转换版本
    pub conversion_version: u32,
    /// 预检时的目标修订摘要
    pub target_revision: String,
    /// 目标是否存在
    pub target_exists: bool,
    /// 目标摘要
    pub target_summary: TargetSummary,
    /// 全部来源账本（含隐藏/软删）
    pub books: Vec<BookPreview>,
    /// 导入后活动本
    pub selected_book_id: Option<i64>,
    /// 源明细记录总数
    pub total_details: i64,
    /// 有效明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 最早发生时间
    pub min_time_ms: Option<i64>,
    /// 最晚发生时间
    pub max_time_ms: Option<i64>,
    /// 出现过的币种 id（升序）
    pub currency_ids: Vec<i64>,
    /// 软删明细条数
    pub deleted_details: i64,
    /// 掩码修复（已导入）条数
    pub repaired_mask_rows: i64,
    /// 无效明细条数（缺本/缺时间/坏类型/缺金额/解码失败）
    pub unsupported_detail_rows: i64,
    /// 源没有任何明细：只预检、不覆盖
    pub empty_source: bool,
    /// 同一输入/选项且目标未变化，已成功导入过
    pub already_imported: bool,
    /// 阻断项（非空则禁止提交）
    pub blockers: Vec<String>,
    /// 需用户知晓但不阻断的差异
    pub warnings: Vec<String>,
}

impl PreflightReport {
    /// 是否允许进入候选构建。
    pub fn is_importable(&self) -> bool {
        self.blockers.is_empty() && !self.empty_source && !self.already_imported
    }
}

/// 硬对账结果（全部检查通过才会返回）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Reconciliation {
    /// 已执行的检查项数
    pub checks: usize,
    /// 重放余额的账户数
    pub accounts_replayed: usize,
    /// 核对的账本数
    pub books_checked: usize,
    /// 核对的明细数
    pub details_checked: i64,
}

/// 候选库构建结果（目标未改动）。
#[derive(Debug, Clone)]
pub struct Candidate {
    /// 同一文件系统上的候选路径（发布成功后由原子 rename 消费）
    pub path: PathBuf,
    /// 候选文件 SHA-256（发布前复验，防止构建后被替换/篡改）
    pub digest: String,
    /// 转换报告
    pub report: ImportReport,
    /// 硬对账结果
    pub reconciliation: Reconciliation,
}

/// 发布结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PublishReport {
    /// 替换前的安全副本（首次安装无旧库时为 None）
    pub safety_copy: Option<PathBuf>,
    /// 是否替换了既有目标
    pub replaced: bool,
    /// 目标已导入且未变化，本次未重复写入
    pub already_imported: bool,
    /// 幂等回执路径
    pub receipt_path: Option<PathBuf>,
    /// 回执是否写入成功（写入失败不影响已发布数据，但幂等性会退化）
    pub receipt_written: bool,
}

// ---------------------------------------------------------------------------
// 输入摘要、目标修订与回执
// ---------------------------------------------------------------------------

/// 计算 `RawDump` 的稳定内容摘要（排序后逐条哈希，与读取顺序无关）。
pub fn input_digest(dump: &RawDump) -> String {
    let mut h = Sha256::new();
    h.update(b"rstar-import-input-v1");
    let mut recs: Vec<&RawRecord> = dump.records.iter().collect();
    recs.sort_by_key(|r| (r.entity_id, r.object_id));
    h.update(u64::try_from(recs.len()).unwrap_or(u64::MAX).to_le_bytes());
    for r in recs {
        h.update(r.entity_id.to_le_bytes());
        h.update(r.object_id.to_le_bytes());
        h.update(
            u64::try_from(r.value.len())
                .unwrap_or(u64::MAX)
                .to_le_bytes(),
        );
        h.update(&r.value);
    }
    let mut rels: Vec<_> = dump.relations.iter().collect();
    rels.sort_by_key(|r| (r.relation_id, r.source_id, r.target_id));
    h.update(u64::try_from(rels.len()).unwrap_or(u64::MAX).to_le_bytes());
    for r in rels {
        h.update(r.relation_id.to_le_bytes());
        h.update(r.source_id.to_le_bytes());
        h.update(r.target_id.to_le_bytes());
    }
    format!("{:x}", h.finalize())
}

/// 目标摘要（只读查询；用于预检绑定与发布后复验）。
pub fn target_summary(conn: &Connection) -> Result<TargetSummary, StorageError> {
    let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    let (details, amount_sum_cents): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let configs: i64 = conn.query_row("SELECT COUNT(*) FROM configs", [], |r| r.get(0))?;
    let accounts: i64 = conn.query_row("SELECT COUNT(*) FROM accounts", [], |r| r.get(0))?;
    Ok(TargetSummary {
        books,
        details,
        amount_sum_cents,
        configs,
        accounts,
    })
}

/// 目标修订摘要：计数/合计 + id 与更新时间累计，任何新增/修改都会改变。
///
/// 不使用文件 mtime：VACUUM/复制会改变 mtime 而不改变内容；也不使用
/// `PRAGMA data_version`：它只在同一连接内比较。此处是绑定凭证的近似，
/// 发布前仍会重开并做完整性/读验证。
pub fn target_revision(conn: &Connection) -> Result<String, StorageError> {
    let s = target_summary(conn)?;
    let detail_ids: (i64, i64) = conn.query_row(
        "SELECT COALESCE(SUM(id), 0), COALESCE(SUM(last_update_ms), 0) FROM details",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let account_sum: (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(balance_cents), 0) FROM accounts",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let config_len: i64 = conn.query_row(
        "SELECT COALESCE(SUM(LENGTH(key) + LENGTH(value)), 0) FROM configs",
        [],
        |r| r.get(0),
    )?;
    let mut h = Sha256::new();
    h.update(b"rstar-target-revision-v1");
    for v in [
        s.books,
        s.details,
        s.amount_sum_cents,
        s.configs,
        s.accounts,
        detail_ids.0,
        detail_ids.1,
        account_sum.0,
        account_sum.1,
        config_len,
    ] {
        h.update(v.to_le_bytes());
    }
    Ok(format!("{:x}", h.finalize()))
}

fn make_token(input_digest: &str, selected_book_id: Option<i64>, target_revision: &str) -> String {
    let mut h = Sha256::new();
    h.update(b"rstar-import-token-v1");
    h.update(input_digest.as_bytes());
    h.update(CONVERSION_VERSION.to_le_bytes());
    h.update(selected_book_id.unwrap_or(-1).to_le_bytes());
    h.update(target_revision.as_bytes());
    format!("{:x}", h.finalize())
}

const RECEIPT_PREFIX: &str = "import-receipt-";

fn receipt_path(state_dir: &Path, digest: &str, book_id: i64) -> PathBuf {
    let short: String = digest.chars().take(16).collect();
    state_dir.join(format!("{RECEIPT_PREFIX}{short}-{book_id}.txt"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Receipt {
    token: String,
    input_digest: String,
    conversion_version: u32,
    active_book_id: i64,
    result_revision: String,
    summary: TargetSummary,
    completed_ms: i64,
}

impl Receipt {
    fn to_text(&self) -> String {
        format!(
            "rstar-import-receipt\n\
             version=1\n\
             token={}\n\
             input_digest={}\n\
             conversion_version={}\n\
             source_model={}\n\
             active_book_id={}\n\
             result_revision={}\n\
             books={}\n\
             details={}\n\
             amount_sum_cents={}\n\
             configs={}\n\
             accounts={}\n\
             completed_ms={}\n",
            self.token,
            self.input_digest,
            self.conversion_version,
            SOURCE_MODEL_VERSION,
            self.active_book_id,
            self.result_revision,
            self.summary.books,
            self.summary.details,
            self.summary.amount_sum_cents,
            self.summary.configs,
            self.summary.accounts,
            self.completed_ms
        )
    }

    fn parse(text: &str) -> Option<Self> {
        let mut lines = text.lines();
        if lines.next()? != "rstar-import-receipt" {
            return None;
        }
        let mut kv: BTreeMap<&str, &str> = BTreeMap::new();
        let mut version = None;
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let (k, v) = line.split_once('=')?;
            if k == "version" {
                version = v.parse::<u32>().ok();
                continue;
            }
            if kv.insert(k, v).is_some() {
                return None;
            }
        }
        if version != Some(1) {
            return None;
        }
        let get = |k: &str| kv.get(k).copied();
        Some(Self {
            token: get("token")?.to_string(),
            input_digest: get("input_digest")?.to_string(),
            conversion_version: get("conversion_version")?.parse().ok()?,
            active_book_id: get("active_book_id")?.parse().ok()?,
            result_revision: get("result_revision")?.to_string(),
            summary: TargetSummary {
                books: get("books")?.parse().ok()?,
                details: get("details")?.parse().ok()?,
                amount_sum_cents: get("amount_sum_cents")?.parse().ok()?,
                configs: get("configs")?.parse().ok()?,
                accounts: get("accounts")?.parse().ok()?,
            },
            completed_ms: get("completed_ms")?.parse().ok()?,
        })
    }
}

fn read_receipt(path: &Path) -> Option<Receipt> {
    let text = std::fs::read_to_string(path).ok()?;
    Receipt::parse(&text)
}

fn write_receipt_atomic(path: &Path, receipt: &Receipt) -> Result<(), StorageError> {
    let tmp = path.with_extension("txt.tmp");
    {
        let mut f = std::fs::File::create(&tmp)?;
        use std::io::Write;
        f.write_all(receipt.to_text().as_bytes())?;
        f.flush()?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

// ---------------------------------------------------------------------------
// 预检
// ---------------------------------------------------------------------------

#[derive(Default)]
struct DetailAgg {
    count: i64,
    sum: i64,
    min: Option<i64>,
    max: Option<i64>,
    currencies: BTreeSet<i64>,
}

impl DetailAgg {
    fn add(&mut self, time: i64, amount: i64, currency: i64) -> Result<(), StorageError> {
        self.count = self
            .count
            .checked_add(1)
            .ok_or_else(|| StorageError::Invalid("明细计数溢出".into()))?;
        self.sum = self
            .sum
            .checked_add(amount)
            .ok_or_else(|| StorageError::Invalid("明细金额合计溢出".into()))?;
        self.min = Some(self.min.map_or(time, |v| v.min(time)));
        self.max = Some(self.max.map_or(time, |v| v.max(time)));
        self.currencies.insert(currency);
        Ok(())
    }
}

/// 冻结预检：只读分析输入与目标，绝不写目标。
///
/// `target` 可以是只读连接；`None` 表示目标库尚不存在。`state_dir` 用于
/// 读取既往导入回执（不存在则视为首次）。
pub fn preflight(
    dump: &RawDump,
    target: Option<&Connection>,
    state_dir: &Path,
    options: &PreflightOptions,
) -> Result<PreflightReport, StorageError> {
    let digest = input_digest(dump);
    let (target_revision, target_summary, target_exists) = match target {
        Some(conn) => (target_revision(conn)?, target_summary(conn)?, true),
        None => (String::from("absent"), TargetSummary::default(), false),
    };

    // 1) 来源账本（名称只用于预览；长度做脱敏记录，不写日志）
    let mut src_books: BTreeMap<i64, (String, bool, bool)> = BTreeMap::new();
    for r in dump
        .records
        .iter()
        .filter(|r| r.entity_id == migrate::ent::ACCOUNT_BOOK)
    {
        let t = match FbTable::root(&r.value) {
            Ok(t) => t,
            Err(_) => continue,
        };
        let name = t.get_string(1)?.unwrap_or_default();
        let deleted = t.get_bool(3)?.unwrap_or(false);
        let hidden = t.get_bool(9)?.unwrap_or(false);
        src_books.insert(r.object_id as i64, (name, hidden, deleted));
    }

    let mut blockers: Vec<String> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    if src_books.is_empty() {
        blockers.push("来源不含可打开的账本（AccountBookEntity）".into());
    }

    // 2) 明细独立扫描（不调用 mapper；逐本计数/合计/时间范围）
    let mut aggs: BTreeMap<i64, DetailAgg> = BTreeMap::new();
    let mut unsupported = 0i64;
    let mut skipped_no_book = 0i64;
    let mut skipped_bad_type = 0i64;
    let mut skipped_no_time = 0i64;
    let mut skipped_no_amount = 0i64;
    let mut skipped_decode = 0i64;
    let mut repaired = 0i64;
    let mut deleted = 0i64;
    let mut total_details = 0i64;
    let mut all_currencies: BTreeSet<i64> = BTreeSet::new();
    let mut global_min: Option<i64> = None;
    let mut global_max: Option<i64> = None;
    let mut global_sum = 0i64;

    for r in dump
        .records
        .iter()
        .filter(|r| r.entity_id == migrate::ent::DETAIL)
    {
        total_details = total_details.saturating_add(1);
        let t = match FbTable::root(&r.value) {
            Ok(t) => t,
            Err(_) => {
                skipped_decode += 1;
                unsupported += 1;
                continue;
            }
        };
        let book_id = t.get_i64(11)?;
        let time = t.get_i64(1)?;
        let detail_type = t.get_i32(12)?.unwrap_or(0);
        let amount = match migrate::decode_detail_amount(&r.value) {
            Ok(v) => v,
            Err(_) => {
                skipped_decode += 1;
                unsupported += 1;
                continue;
            }
        };
        let bad_book = book_id.is_none_or(|id| !src_books.contains_key(&id));
        let bad_type = !(0..=4).contains(&detail_type);
        if bad_book {
            skipped_no_book += 1;
            unsupported += 1;
            continue;
        }
        if time.is_none() {
            skipped_no_time += 1;
            unsupported += 1;
            continue;
        }
        if bad_type {
            skipped_bad_type += 1;
            unsupported += 1;
            continue;
        }
        let Some(amount) = amount else {
            skipped_no_amount += 1;
            unsupported += 1;
            continue;
        };
        let (Some(book_id), Some(time)) = (book_id, time) else {
            // 已在上方计入并 continue。
            continue;
        };
        let raw_amount = t.get_f64_bits(3)?.map(f64::from_bits);
        if raw_amount.is_some_and(|v| v < 0.0) {
            repaired += 1;
        }
        if t.get_bool(15)?.unwrap_or(false) {
            deleted += 1;
        }
        let currency = i64::from(t.get_i32(4)?.unwrap_or(0));
        all_currencies.insert(currency);
        global_sum = global_sum
            .checked_add(amount)
            .ok_or_else(|| StorageError::Invalid("源明细金额合计溢出".into()))?;
        global_min = Some(global_min.map_or(time, |v| v.min(time)));
        global_max = Some(global_max.map_or(time, |v| v.max(time)));
        aggs.entry(book_id)
            .or_default()
            .add(time, amount, currency)?;
    }

    if total_details == 0 {
        warnings.push("来源没有任何明细：只生成预检，不覆盖目标".into());
    }
    if skipped_decode > 0 {
        blockers.push(format!("{skipped_decode} 行明细无法解码（输入可能损坏）"));
    }
    if skipped_no_book > 0 {
        blockers.push(format!(
            "{skipped_no_book} 行明细缺少账本或引用未知账本，不能静默丢弃"
        ));
    }
    if skipped_no_time > 0 {
        blockers.push(format!("{skipped_no_time} 行明细缺少发生时间"));
    }
    if skipped_bad_type > 0 {
        blockers.push(format!(
            "{skipped_bad_type} 行明细 detailType 不在 0..=4（未知枚举需确认）"
        ));
    }
    if skipped_no_amount > 0 {
        blockers.push(format!(
            "{skipped_no_amount} 行明细金额缺失或负掩码无有效候选"
        ));
    }
    if repaired > 0 {
        warnings.push(format!(
            "{repaired} 行明细使用负掩码替代金额（已导入，见转换报告）"
        ));
    }
    if deleted > 0 {
        warnings.push(format!("{deleted} 行明细为软删（保留但不计有效统计）"));
    }
    if !target_exists {
        warnings.push("目标库不存在：确认后按首次安装写入".into());
    } else if target_summary.details > 0 || target_summary.books > 0 {
        warnings.push(format!(
            "目标非空（{} 本 / {} 条明细），确认后将整库替换而不是合并",
            target_summary.books, target_summary.details
        ));
    }

    // 3) 活动本：存活本可选；隐藏可选；软删不可选
    let alive: Vec<i64> = src_books
        .iter()
        .filter(|(_, (_, _, deleted))| !deleted)
        .map(|(id, _)| *id)
        .collect();
    let selected = match options.active_book_id {
        Some(id) => {
            if !src_books.contains_key(&id) {
                blockers.push(format!("活动本 id={id} 不在来源账本中"));
                None
            } else if src_books.get(&id).is_some_and(|(_, _, del)| *del) {
                blockers.push(format!("活动本 id={id} 在来源中已软删，不能选中"));
                None
            } else {
                Some(id)
            }
        }
        None => {
            if alive.contains(&1) {
                Some(1)
            } else {
                alive.iter().min().copied()
            }
        }
    };
    if selected.is_none() && !alive.is_empty() {
        blockers.push("没有可用的活动本".into());
    }

    // 4) 组装账本预览（含没有明细的账本）
    let mut books: Vec<BookPreview> = Vec::with_capacity(src_books.len());
    for (id, (name, hidden, deleted)) in &src_books {
        let agg = aggs.get(id);
        books.push(BookPreview {
            id: *id,
            name: name.clone(),
            hidden: *hidden,
            deleted: *deleted,
            detail_count: agg.map_or(0, |a| a.count),
            amount_sum_cents: agg.map_or(0, |a| a.sum),
            min_time_ms: agg.and_then(|a| a.min),
            max_time_ms: agg.and_then(|a| a.max),
            currency_ids: agg
                .map(|a| a.currencies.iter().copied().collect())
                .unwrap_or_default(),
        });
    }

    // 5) 幂等回执：同一输入/转换/活动本，且目标未变化
    let mut already_imported = false;
    if let Some(book_id) = selected {
        if let Some(rc) = read_receipt(&receipt_path(state_dir, &digest, book_id)) {
            let same_binding = rc.input_digest == digest
                && rc.conversion_version == CONVERSION_VERSION
                && rc.active_book_id == book_id;
            if same_binding && rc.result_revision == target_revision && rc.summary == target_summary
            {
                already_imported = true;
                warnings.push("该来源已导入且目标未变化：重复提交将直接返回既有结果".into());
            } else if same_binding {
                warnings
                    .push("该来源导入后目标已发生变化：旧凭证失效，继续需重新确认整库替换".into());
            }
        }
    }

    let token = make_token(&digest, selected, &target_revision);
    Ok(PreflightReport {
        token,
        input_digest: digest,
        source_model_version: SOURCE_MODEL_VERSION,
        conversion_version: CONVERSION_VERSION,
        target_revision,
        target_exists,
        target_summary,
        books,
        selected_book_id: selected,
        total_details,
        amount_sum_cents: global_sum,
        min_time_ms: global_min,
        max_time_ms: global_max,
        currency_ids: all_currencies.into_iter().collect(),
        deleted_details: deleted,
        repaired_mask_rows: repaired,
        unsupported_detail_rows: unsupported,
        empty_source: total_details == 0,
        already_imported,
        blockers,
        warnings,
    })
}

// ---------------------------------------------------------------------------
// 候选构建与硬对账
// ---------------------------------------------------------------------------

/// 构建候选库：同盘唯一临时文件、单事务转换、硬对账后返回；失败删除候选。
///
/// 目标库只被只读校验（`target`），本函数不写目标。
pub fn build_candidate(
    target_path: &Path,
    dump: &RawDump,
    target: Option<&Connection>,
    preflight: &PreflightReport,
    _now_ms: i64,
) -> Result<Candidate, StorageError> {
    if !preflight.blockers.is_empty() {
        return Err(StorageError::Invalid(format!(
            "预检未通过：{}",
            preflight.blockers.join("；")
        )));
    }
    if preflight.empty_source {
        return Err(StorageError::Invalid("空来源，不覆盖目标".into()));
    }
    if preflight.already_imported {
        return Err(StorageError::Invalid(
            "该来源已导入且目标未变化，无需重复导入".into(),
        ));
    }
    if preflight.conversion_version != CONVERSION_VERSION
        || preflight.source_model_version != SOURCE_MODEL_VERSION
    {
        return Err(StorageError::Invalid("预检版本已过期，请重新预检".into()));
    }
    let digest = input_digest(dump);
    if digest != preflight.input_digest {
        return Err(StorageError::Invalid(
            "输入在预检后发生变化，请重新预检".into(),
        ));
    }
    let (revision, summary, exists) = match target {
        Some(conn) => (target_revision(conn)?, target_summary(conn)?, true),
        None => (String::from("absent"), TargetSummary::default(), false),
    };
    if revision != preflight.target_revision
        || summary != preflight.target_summary
        || exists != preflight.target_exists
    {
        return Err(StorageError::Invalid(
            "目标在预检后发生变化，请重新预检".into(),
        ));
    }
    let Some(selected) = preflight.selected_book_id else {
        return Err(StorageError::Invalid("未选择活动本".into()));
    };
    let expected = make_token(&digest, Some(selected), &revision);
    if expected != preflight.token {
        return Err(StorageError::Invalid("预检凭证无效或已失效".into()));
    }

    let candidate_path = unique_sibling(target_path, "import");
    let result = build_candidate_inner(&candidate_path, dump, preflight, selected);
    match result {
        Ok((report, reconciliation)) => {
            let digest = match file_digest(&candidate_path) {
                Ok(d) => d,
                Err(e) => {
                    remove_with_sidecars(&candidate_path);
                    return Err(e);
                }
            };
            Ok(Candidate {
                path: candidate_path,
                digest,
                report,
                reconciliation,
            })
        }
        Err(e) => {
            remove_with_sidecars(&candidate_path);
            Err(e)
        }
    }
}

fn build_candidate_inner(
    candidate_path: &Path,
    dump: &RawDump,
    preflight: &PreflightReport,
    selected_book_id: i64,
) -> Result<(ImportReport, Reconciliation), StorageError> {
    let conn = Connection::open(candidate_path)?;
    crate::apply_pragmas(&conn, false)?;
    crate::migrate::migrate(&conn)?;
    // 候选是全新库：活动本必须由本次选择显式写入，不继承来源/目标配置。
    let report = migrate::run(&conn, dump)?;
    conn.execute(
        "INSERT INTO configs(key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        rusqlite::params![CURRENT_BOOK_KEY, selected_book_id.to_string()],
    )?;
    let exists: i64 = conn.query_row(
        "SELECT COUNT(*) FROM books WHERE id = ?1",
        [selected_book_id],
        |r| r.get(0),
    )?;
    if exists != 1 {
        return Err(StorageError::Invalid("活动本不在候选库中".into()));
    }
    let reconciliation = reconcile(&conn, dump, preflight, &report)?;
    validate_candidate(&conn, selected_book_id)?;
    Ok((report, reconciliation))
}

fn validate_candidate(conn: &Connection, selected_book_id: i64) -> Result<(), StorageError> {
    crate::backup::validate_open_connection(conn)?;
    let current: Option<String> = conn
        .query_row(
            "SELECT value FROM configs WHERE key = ?1",
            [CURRENT_BOOK_KEY],
            |r| r.get(0),
        )
        .ok();
    let want = selected_book_id.to_string();
    if current.as_deref() != Some(want.as_str()) {
        return Err(StorageError::Invalid("候选库活动本配置缺失或不一致".into()));
    }
    Ok(())
}

/// 硬对账：任意一项失败即拒绝提交/替换。
pub fn reconcile(
    conn: &Connection,
    dump: &RawDump,
    preflight: &PreflightReport,
    report: &ImportReport,
) -> Result<Reconciliation, StorageError> {
    let mut checks = 0usize;
    let fail =
        |msg: String| -> StorageError { StorageError::Invalid(format!("硬对账失败：{msg}")) };

    // 1) 结构完整性/外键
    let integrity: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    if !integrity.eq_ignore_ascii_case("ok") {
        return Err(fail(format!("integrity_check={integrity}")));
    }
    checks += 1;
    {
        let mut stmt = conn.prepare("PRAGMA foreign_key_check")?;
        if stmt.exists([])? {
            return Err(fail("存在外键悬空记录".into()));
        }
    }
    checks += 1;

    // 2) 逐实体守恒：total = imported + skipped
    for e in &report.entities {
        if e.imported + e.skipped != e.total {
            return Err(fail(format!(
                "实体 {} 行数不守恒：总 {} / 导入 {} / 跳过 {}",
                e.name, e.total, e.imported, e.skipped
            )));
        }
    }
    checks += 1;

    // 3) 明细不得静默丢弃
    let skips: DetailSkipAudit = report.detail_skips;
    if skips.total() > 0 {
        return Err(fail(format!(
            "明细未导入 {} 行（解码 {} / 账本 {} / 时间 {} / 类型 {} / 金额 {}）",
            skips.total(),
            skips.decode,
            skips.no_book,
            skips.no_time,
            skips.bad_type,
            skips.no_amount
        )));
    }
    checks += 1;
    if report.dropped_links > 0 {
        return Err(fail(format!(
            "{} 条关系因端点缺失被丢弃",
            report.dropped_links
        )));
    }
    checks += 1;

    // 4) 源侧合计 vs 库内合计（含软删）
    let (db_count, db_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if db_count != preflight.total_details - preflight.unsupported_detail_rows {
        return Err(fail(format!(
            "明细条数不等：源有效 {} / 库 {db_count}",
            preflight.total_details - preflight.unsupported_detail_rows
        )));
    }
    if db_sum != preflight.amount_sum_cents {
        return Err(fail(format!(
            "明细金额合计不等：源 {} / 库 {db_sum}",
            preflight.amount_sum_cents
        )));
    }
    if report.source_amount_sum_cents != db_sum || report.db_amount_sum_cents != db_sum {
        return Err(fail("转换报告的源/库金额合计不一致".into()));
    }
    checks += 1;

    // 5) 逐本计数/合计/时间范围（源侧独立聚合）
    let mut by_book: BTreeMap<i64, (i64, i64, Option<i64>, Option<i64>)> = BTreeMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT book_id, COUNT(*), COALESCE(SUM(amount_cents), 0),
                    MIN(time_ms), MAX(time_ms)
             FROM details GROUP BY book_id ORDER BY book_id",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                (
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get(3)?,
                    r.get(4)?,
                ),
            ))
        })?;
        for row in rows {
            let (id, agg) = row?;
            by_book.insert(id, agg);
        }
    }
    let mut expected_books = 0usize;
    for b in &preflight.books {
        if b.detail_count == 0 {
            continue;
        }
        expected_books += 1;
        let got = by_book.get(&b.id);
        match got {
            Some((count, sum, min, max))
                if *count == b.detail_count
                    && *sum == b.amount_sum_cents
                    && *min == b.min_time_ms
                    && *max == b.max_time_ms => {}
            _ => {
                return Err(fail(format!(
                    "账本 {} 明细统计不一致（源 {} 条 / {} 分 / {:?}..{:?}）",
                    b.id, b.detail_count, b.amount_sum_cents, b.min_time_ms, b.max_time_ms
                )));
            }
        }
    }
    if by_book.len() != expected_books {
        return Err(fail(format!(
            "明细涉及账本数不等：源 {expected_books} / 库 {}",
            by_book.len()
        )));
    }
    checks += 1;

    // 5) 逐行身份：源 id → (账本/时间/金额/类型/软删) 必须与库一致。
    //    仅比总数/合计无法发现“两本互换同额明细”或同额改行。
    let mut db_rows: BTreeMap<i64, (i64, i64, i64, i32, bool)> = BTreeMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT id, book_id, time_ms, amount_cents, detail_type, deleted FROM details",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                (
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, i32>(4)?,
                    r.get::<_, bool>(5)?,
                ),
            ))
        })?;
        for row in rows {
            let (id, v) = row?;
            db_rows.insert(id, v);
        }
    }
    let mut source_rows: BTreeMap<i64, (i64, i64, i64, i32, bool)> = BTreeMap::new();
    for r in dump
        .records
        .iter()
        .filter(|r| r.entity_id == migrate::ent::DETAIL)
    {
        let t = FbTable::root(&r.value)?;
        let book_id = t.get_i64(11)?.unwrap_or_default();
        let time = t.get_i64(1)?.unwrap_or_default();
        let Some(amount) = migrate::decode_detail_amount(&r.value)? else {
            continue;
        };
        let detail_type = t.get_i32(12)?.unwrap_or_default();
        let deleted = t.get_bool(15)?.unwrap_or_default();
        source_rows.insert(
            r.object_id as i64,
            (book_id, time, amount, detail_type, deleted),
        );
    }
    if source_rows != db_rows {
        let missing = source_rows.len().saturating_sub(
            source_rows
                .keys()
                .filter(|id| db_rows.contains_key(id))
                .count(),
        );
        return Err(fail(format!(
            "逐行映射不一致（源 {} / 库 {}，缺 {missing} 行）",
            source_rows.len(),
            db_rows.len()
        )));
    }
    checks += 1;

    // 6) 每个账户独立重放（不复用 recalc_sql）
    let accounts_replayed = replay_accounts(conn)?;
    checks += 1;

    // 7) 币种引用与活动本
    let bad_currency: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details d
         WHERE NOT EXISTS (SELECT 1 FROM currencies c WHERE c.id = d.currency_id)",
        [],
        |r| r.get(0),
    )?;
    if bad_currency > 0 {
        return Err(fail(format!("{bad_currency} 行明细引用未知币种")));
    }
    checks += 1;

    // 8) 输入摘要必须仍与预检一致（防止边转换边改源）
    if input_digest(dump) != preflight.input_digest {
        return Err(fail("输入在转换期间发生变化".into()));
    }
    checks += 1;

    Ok(Reconciliation {
        checks,
        accounts_replayed,
        books_checked: expected_books,
        details_checked: db_count,
    })
}

/// 逐账户独立重放余额：直接按 S2 规则遍历明细，与 `accounts.balance_cents`
/// 比较。任何账户差异即失败（不设“总差 1 分”豁免）。
fn replay_accounts(conn: &Connection) -> Result<usize, StorageError> {
    let mut accounts: BTreeMap<i64, (i64, i64)> = BTreeMap::new();
    {
        let mut stmt = conn
            .prepare("SELECT id, opening_balance_cents, balance_cents FROM accounts ORDER BY id")?;
        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
            ))
        })?;
        for row in rows {
            let (id, opening, balance) = row?;
            accounts.insert(id, (opening, balance));
        }
    }
    let mut want: BTreeMap<i64, i64> = accounts
        .iter()
        .map(|(id, (opening, _))| (*id, *opening))
        .collect();
    {
        let mut stmt = conn.prepare(
            "SELECT d.detail_type, d.amount_cents, d.target_amount_cents,
                    d.account_id, d.target_account_id, d.loan_role,
                    d.is_pre, d.paid, d.deleted, c.name
             FROM details d LEFT JOIN categories c ON c.id = d.category_id
             ORDER BY d.id",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let deleted: bool = row.get(8)?;
            let is_pre: bool = row.get(6)?;
            let paid: Option<bool> = row.get(7)?;
            if deleted || (is_pre && paid == Some(false)) {
                continue;
            }
            let detail_type: i32 = row.get(0)?;
            let amount: i64 = row.get(1)?;
            let target_amount: Option<i64> = row.get(2)?;
            let account: Option<i64> = row.get(3)?;
            let target: Option<i64> = row.get(4)?;
            let loan_role: Option<String> = row.get(5)?;
            let category_name: Option<String> = row.get(9)?;
            let leg2 = target_amount.unwrap_or(amount);
            let sign_for = |role: &str, is_target: bool| -> i64 {
                let s = match role {
                    "borrow_in" | "collect" => 1,
                    "lend_out" | "repay" => -1,
                    _ => return 0,
                };
                if is_target {
                    -s
                } else {
                    s
                }
            };
            let role = loan_role
                .as_deref()
                .unwrap_or_else(|| category_name.as_deref().unwrap_or(""));
            match detail_type {
                0 => {
                    if let Some(a) = account {
                        sub(&mut want, a, amount)?;
                    }
                }
                1 => {
                    if let Some(a) = account {
                        add(&mut want, a, amount)?;
                    }
                }
                2 => {
                    if account.is_some() && account == target {
                        // 同账户转账净 0
                    } else {
                        if let Some(a) = account {
                            sub(&mut want, a, amount)?;
                        }
                        if let Some(t) = target {
                            add(&mut want, t, leg2)?;
                        }
                    }
                }
                3 => {
                    if account.is_some() && account == target {
                        // 同账户借贷净 0
                    } else {
                        if let Some(a) = account {
                            let signed = if loan_role.is_some() {
                                sign_for(role, false)
                            } else {
                                legacy_role_sign(role)
                            };
                            if signed >= 0 {
                                add(&mut want, a, amount)?;
                            } else {
                                sub(&mut want, a, amount)?;
                            }
                        }
                        if let Some(t) = target {
                            // 角色已知用双边金额；未知角色按旧分类名以基准金额计。
                            let base = if loan_role.is_some() { leg2 } else { amount };
                            let target_sign = if loan_role.is_some() {
                                sign_for(role, true)
                            } else {
                                legacy_role_sign(role)
                            };
                            if target_sign >= 0 {
                                add(&mut want, t, base)?;
                            } else {
                                sub(&mut want, t, base)?;
                            }
                        }
                    }
                }
                4 => {
                    if let Some(a) = account {
                        // 系统行保留符号（含 from=7 余额调整）
                        add(&mut want, a, amount)?;
                    }
                }
                _ => {}
            }
        }
    }
    for (id, (_, balance)) in &accounts {
        let got = want.get(id).copied().unwrap_or(0);
        if got != *balance {
            return Err(StorageError::Invalid(format!(
                "硬对账失败：账户 {id} 余额重放不一致（期望 {got} / 库 {balance}）"
            )));
        }
    }
    Ok(accounts.len())
}

fn legacy_role_sign(name: &str) -> i64 {
    if name == crate::seed::BORROW_IN || name == crate::seed::COLLECT {
        1
    } else if name == crate::seed::LEND_OUT || name == crate::seed::REPAY {
        -1
    } else {
        0
    }
}

fn add(map: &mut BTreeMap<i64, i64>, id: i64, v: i64) -> Result<(), StorageError> {
    let e = map
        .get_mut(&id)
        .ok_or_else(|| StorageError::Invalid(format!("余额重放引用未知账户 {id}")))?;
    *e = e
        .checked_add(v)
        .ok_or_else(|| StorageError::Invalid("余额重放溢出".into()))?;
    Ok(())
}

fn sub(map: &mut BTreeMap<i64, i64>, id: i64, v: i64) -> Result<(), StorageError> {
    add(map, id, -v)
}

fn file_digest(path: &Path) -> Result<String, StorageError> {
    use std::io::Read;
    let mut f = std::fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(format!("{:x}", h.finalize()))
}

/// 丢弃尚未发布的候选（取消/抽检失败；不触碰目标/安全副本）。
pub fn discard_candidate(candidate: &Candidate) {
    remove_with_sidecars(&candidate.path);
}

// ---------------------------------------------------------------------------
// 原子发布
// ---------------------------------------------------------------------------

/// 发布候选到目标库：安全副本 → 关闭连接 → 原子替换 → 重开复验 → 回执。
///
/// 目标不存在时按首次安装 rename；中途失败保留/回退旧库。回执写入失败
/// 不回滚已发布数据，只在结果中标记（幂等性退化，重试会重新预检）。
pub fn publish_candidate(
    slot: &mut Option<Connection>,
    db_path: &Path,
    candidate: &Candidate,
    safety_dir: &Path,
    state_dir: &Path,
    preflight: &PreflightReport,
    now_ms: i64,
) -> Result<PublishReport, StorageError> {
    if preflight.already_imported {
        return Ok(PublishReport {
            safety_copy: None,
            replaced: false,
            already_imported: true,
            receipt_path: None,
            receipt_written: true,
        });
    }
    if !preflight.is_importable() {
        return Err(StorageError::Invalid(
            "预检未通过或来源为空，不能发布".into(),
        ));
    }
    let Some(selected) = preflight.selected_book_id else {
        return Err(StorageError::Invalid("未选择活动本".into()));
    };
    if !candidate.path.is_file() {
        return Err(StorageError::Invalid("候选库不存在".into()));
    }
    // 构建后被替换/截断/改写的候选一律拒绝。
    if file_digest(&candidate.path)? != candidate.digest {
        return Err(StorageError::Invalid(
            "候选库在构建后被修改，请重新转换".into(),
        ));
    }
    // 预检后目标任何变化都使凭证失效（不按金额/文件名近似）。
    let (current_revision, current_summary, exists) = match slot.as_ref() {
        Some(conn) => (target_revision(conn)?, target_summary(conn)?, true),
        None if db_path.exists() => {
            let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
            (target_revision(&conn)?, target_summary(&conn)?, true)
        }
        None => (String::from("absent"), TargetSummary::default(), false),
    };
    if current_revision != preflight.target_revision
        || current_summary != preflight.target_summary
        || exists != preflight.target_exists
    {
        return Err(StorageError::Invalid(
            "预检后目标已变化，请重新预检并确认".into(),
        ));
    }
    let expected = make_token(&preflight.input_digest, Some(selected), &current_revision);
    if expected != preflight.token {
        return Err(StorageError::Invalid("预检凭证无效或已失效".into()));
    }

    let reopen = |p: &Path| -> Result<Connection, StorageError> {
        let conn = Connection::open(p)?;
        crate::apply_pragmas(&conn, true)?;
        crate::migrate::migrate(&conn)?;
        Ok(conn)
    };

    let mut safety_copy = None;
    let replaced;
    if exists {
        let dir = db_path
            .parent()
            .ok_or_else(|| StorageError::Invalid("目标库路径缺少父目录".into()))?;
        let roots = vec![dir.to_path_buf()];
        safety_copy = Some(crate::backup::restore_snapshot_with_safety(
            slot,
            db_path,
            &roots,
            &candidate.path,
            safety_dir,
            now_ms,
            reopen,
        )?);
        replaced = true;
    } else {
        // 首次安装：候选已在目标同目录；rename 即发布。
        let conn = slot.take();
        if let Some(conn) = conn {
            drop(conn);
        }
        remove_sidecars(db_path);
        if let Err(e) = std::fs::rename(&candidate.path, db_path) {
            return Err(StorageError::Invalid(format!("写入目标库失败: {e}")));
        }
        match reopen(db_path) {
            Ok(conn) => match validate_candidate(&conn, selected) {
                Ok(()) => *slot = Some(conn),
                Err(e) => {
                    drop(conn);
                    remove_with_sidecars(db_path);
                    return Err(StorageError::Invalid(format!(
                        "首次安装后校验失败，已移除目标: {e}"
                    )));
                }
            },
            Err(e) => {
                remove_with_sidecars(db_path);
                return Err(StorageError::Invalid(format!(
                    "首次安装后重新打开失败，已移除目标: {e}"
                )));
            }
        }
        replaced = false;
    }

    // 发布后才计算修订号并写回执；失败不影响已发布数据。
    remove_with_sidecars(&candidate.path);
    let (result_revision, result_summary) = slot
        .as_ref()
        .map(|conn| Ok::<_, StorageError>((target_revision(conn)?, target_summary(conn)?)))
        .transpose()?
        .unwrap_or((String::new(), TargetSummary::default()));
    let receipt = Receipt {
        token: preflight.token.clone(),
        input_digest: preflight.input_digest.clone(),
        conversion_version: CONVERSION_VERSION,
        active_book_id: selected,
        result_revision,
        summary: result_summary,
        completed_ms: now_ms,
    };
    let path = receipt_path(state_dir, &preflight.input_digest, selected);
    let mut receipt_written = false;
    if std::fs::create_dir_all(state_dir).is_ok() {
        receipt_written = write_receipt_atomic(&path, &receipt).is_ok();
    }
    Ok(PublishReport {
        safety_copy,
        replaced,
        already_imported: false,
        receipt_path: Some(path),
        receipt_written,
    })
}

// ---------------------------------------------------------------------------
// 路径工具
// ---------------------------------------------------------------------------

fn unique_sibling(db_path: &Path, tag: &str) -> PathBuf {
    let base = db_path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "ledger.db".to_string());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for seq in 0u32.. {
        let path = db_path.with_file_name(format!(
            ".{base}.{tag}-{}-{nanos}-{seq}",
            std::process::id()
        ));
        if !path.exists() {
            return path;
        }
    }
    db_path.with_file_name(format!(".{base}.{tag}-{}", std::process::id()))
}

fn remove_sidecars(db_path: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut p = db_path.to_path_buf().into_os_string();
        p.push(suffix);
        let _ = std::fs::remove_file(p);
    }
}

fn remove_with_sidecars(path: &Path) {
    let _ = std::fs::remove_file(path);
    remove_sidecars(path);
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::importer::lmdb_reader::RawRecord;
    use crate::importer::migrate::ent;
    use flatbuffers::FlatBufferBuilder;

    /// 与 migrate 测试相同的合成 FlatBuffers 构造器（槽 = pid−1）。
    struct ValueBuilder {
        i64s: Vec<(u16, i64)>,
        i32s: Vec<(u16, i32)>,
        f32s: Vec<(u16, f32)>,
        f64s: Vec<(u16, f64)>,
        bools: Vec<(u16, bool)>,
        strings: Vec<(u16, String)>,
    }

    impl ValueBuilder {
        fn new() -> Self {
            Self {
                i64s: vec![],
                i32s: vec![],
                f32s: vec![],
                f64s: vec![],
                bools: vec![],
                strings: vec![],
            }
        }
        fn i64(mut self, pid: u16, v: i64) -> Self {
            self.i64s.push((pid * 2 + 2, v));
            self
        }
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
            for (off, v) in &self.f32s {
                b.push_slot(*off, *v, 0.0f32);
            }
            for (off, v) in &self.f64s {
                b.push_slot(*off, *v, 0.0f64);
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

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let path =
                std::env::temp_dir().join(format!("rstar-i2-{tag}-{}-{nanos}", std::process::id()));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// 合成来源：本 7（隐藏）+ 本 9；4 条明细（1 条软删、1 条不计收支）。
    fn fixture() -> RawDump {
        let mut d = RawDump::default();
        d.records.push(raw(
            ent::CURRENCY,
            0,
            ValueBuilder::new()
                .string(2, "人民币")
                .string(3, "CNY")
                .f32(4, 1.0)
                .boolean(8, true)
                .build(),
        ));
        d.records.push(raw(
            ent::ACCOUNT_BOOK,
            7,
            ValueBuilder::new()
                .string(2, "Book7")
                .boolean(10, true)
                .build(),
        ));
        d.records.push(raw(
            ent::ACCOUNT_BOOK,
            9,
            ValueBuilder::new().string(2, "Book9").build(),
        ));
        d.records.push(raw(
            ent::ACCOUNT,
            100,
            ValueBuilder::new()
                .string(2, "Cash7")
                .i32(3, 0)
                .i64(21, 7)
                .build(),
        ));
        d.records.push(raw(
            ent::ACCOUNT,
            101,
            ValueBuilder::new()
                .string(2, "Cash9")
                .i32(3, 0)
                .i64(21, 9)
                .build(),
        ));
        let detail = |id: u64, book: i64, account: i64, time: i64, ty: i32, amount: f64| {
            raw(
                ent::DETAIL,
                id,
                ValueBuilder::new()
                    .i64(2, time)
                    .f64(4, amount)
                    .i64(11, account)
                    .i64(12, book)
                    .i32(13, ty)
                    .build(),
            )
        };
        d.records
            .push(detail(1001, 7, 100, 1_700_000_000_000, 0, 10.0));
        d.records
            .push(detail(1002, 9, 101, 1_700_000_100_000, 1, 25.0));
        d.records.push(raw(
            ent::DETAIL,
            1003,
            ValueBuilder::new()
                .i64(2, 1_700_000_200_000)
                .f64(4, 7.0)
                .i64(11, 101)
                .i64(12, 9)
                .i32(13, 0)
                .boolean(16, true)
                .build(),
        ));
        d.records.push(raw(
            ent::DETAIL,
            1004,
            ValueBuilder::new()
                .i64(2, 1_700_000_300_000)
                .f64(4, 3.0)
                .i64(11, 101)
                .i64(12, 9)
                .i32(13, 0)
                .boolean(35, true)
                .build(),
        ));
        // 与 1001 同额同时间：用于验证“两本互换同额明细”也被逐行身份检查拒绝
        d.records
            .push(detail(1005, 9, 101, 1_700_000_000_000, 0, 10.0));
        d
    }

    fn seeded_target(path: &Path) -> Connection {
        let conn = crate::open(path).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (7, 'Old7')", [])
            .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (9, 'Old9')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents)
             VALUES (900, 7, 0, 1_600_000_000_000, 500)",
            [],
        )
        .unwrap();
        conn
    }

    fn fetch(pf: &PreflightReport, id: i64) -> &BookPreview {
        pf.books.iter().find(|b| b.id == id).unwrap()
    }

    #[test]
    fn preflight_lists_all_books_and_picks_active() {
        let dir = TempDir::new("pf");
        let dump = fixture();
        let target = seeded_target(&dir.path().join("ledger.db"));
        let state = dir.path().join("state");

        let pf = preflight(
            &dump,
            Some(&target),
            &state,
            &PreflightOptions {
                active_book_id: Some(9),
            },
        )
        .unwrap();
        assert!(pf.blockers.is_empty(), "{:?}", pf.blockers);
        assert_eq!(pf.selected_book_id, Some(9));
        assert_eq!(pf.books.len(), 2);
        assert!(fetch(&pf, 7).hidden);
        assert_eq!(fetch(&pf, 7).detail_count, 1);
        assert_eq!(fetch(&pf, 7).amount_sum_cents, 1000);
        assert_eq!(fetch(&pf, 9).detail_count, 4);
        assert_eq!(fetch(&pf, 9).amount_sum_cents, 4500);
        assert_eq!(pf.total_details, 5);
        assert_eq!(pf.amount_sum_cents, 5500);
        assert_eq!(pf.deleted_details, 1);
        assert_eq!(pf.target_summary.details, 1);
        assert!(!pf.already_imported);
        // 同名/隐藏不影响；软删本不可选
        let bad = preflight(
            &dump,
            Some(&target),
            &state,
            &PreflightOptions {
                active_book_id: Some(999),
            },
        )
        .unwrap();
        assert!(!bad.blockers.is_empty());
    }

    #[test]
    fn candidate_and_publish_replace_atomically_with_safety_copy() {
        let dir = TempDir::new("publish");
        let target_path = dir.path().join("ledger.db");
        let mut slot = Some(seeded_target(&target_path));
        let state = dir.path().join("state");
        let safety = dir.path().join("safety");
        let dump = fixture();
        let opts = PreflightOptions {
            active_book_id: Some(9),
        };

        let pf = preflight(&dump, slot.as_ref(), &state, &opts).unwrap();
        let cand = build_candidate(&target_path, &dump, slot.as_ref(), &pf, 1_000).unwrap();
        // 构建候选不碰目标
        let old: i64 = slot
            .as_ref()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        assert_eq!(old, 1);
        assert!(cand.path.is_file());
        assert_eq!(cand.reconciliation.accounts_replayed, 2);
        assert_eq!(cand.reconciliation.details_checked, 5);

        let pubr =
            publish_candidate(&mut slot, &target_path, &cand, &safety, &state, &pf, 2_000).unwrap();
        assert!(pubr.replaced);
        let safety_copy = pubr.safety_copy.unwrap();
        assert!(safety_copy.is_file());
        assert!(pubr.receipt_written);

        {
            let conn = slot.as_ref().unwrap();
            let (books, details, sum): (i64, i64, i64) = conn
                .query_row(
                    "SELECT (SELECT COUNT(*) FROM books), COUNT(*),
                            COALESCE(SUM(amount_cents),0) FROM details",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .unwrap();
            assert_eq!(books, 2);
            assert_eq!(details, 5);
            assert_eq!(sum, 5500);
            // 旧目标的 7 本数据被整库替换，不和来源本 7 合并
            let old_gone: i64 = conn
                .query_row("SELECT COUNT(*) FROM details WHERE id = 900", [], |r| {
                    r.get(0)
                })
                .unwrap();
            assert_eq!(old_gone, 0);
            let current: String = conn
                .query_row(
                    "SELECT value FROM configs WHERE key = 'current_book_id'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(current, "9");
            // 余额：本 7 账户 -1000；本 9 账户 +2500-700(软删不计)-300-1000 = +1200
            let balances: Vec<i64> = {
                let mut stmt = conn
                    .prepare("SELECT balance_cents FROM accounts ORDER BY id")
                    .unwrap();
                let rows = stmt.query_map([], |r| r.get(0)).unwrap();
                rows.collect::<Result<_, _>>().unwrap()
            };
            assert_eq!(balances, vec![-1000, 1200]);
        }

        // 目标未变化 → 同一来源幂等
        let pf2 = preflight(&dump, slot.as_ref(), &state, &opts).unwrap();
        assert!(pf2.already_imported);
        assert!(!pf2.is_importable());
        assert!(build_candidate(&target_path, &dump, slot.as_ref(), &pf2, 3_000).is_err());
        let again = publish_candidate(&mut slot, &target_path, &cand, &safety, &state, &pf2, 3_000)
            .unwrap();
        assert!(again.already_imported);

        // 目标后来新增账目 → 旧回执失效，需重新确认
        slot.as_ref()
            .unwrap()
            .execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents)
                 VALUES (901, 9, 0, 1_700_000_400_000, 123)",
                [],
            )
            .unwrap();
        let pf3 = preflight(&dump, slot.as_ref(), &state, &opts).unwrap();
        assert!(!pf3.already_imported);
        assert!(pf3.warnings.iter().any(|w| w.contains("旧凭证失效")));
        // 新预检允许再次整库替换（需调用方二次确认）
        assert!(pf3.is_importable());
    }

    #[test]
    fn first_install_without_book_one_and_receipt() {
        let dir = TempDir::new("first");
        let target_path = dir.path().join("ledger.db");
        let state = dir.path().join("state");
        let safety = dir.path().join("safety");
        let dump = fixture();
        let opts = PreflightOptions::default();

        let pf = preflight(&dump, None, &state, &opts).unwrap();
        assert_eq!(pf.selected_book_id, Some(7));
        assert!(pf.blockers.is_empty());
        assert!(!pf.target_exists);
        let cand = build_candidate(&target_path, &dump, None, &pf, 1).unwrap();
        let mut slot: Option<Connection> = None;
        let pubr =
            publish_candidate(&mut slot, &target_path, &cand, &safety, &state, &pf, 2).unwrap();
        assert!(!pubr.replaced);
        assert!(pubr.safety_copy.is_none());
        assert!(target_path.is_file());
        let conn = slot.as_ref().unwrap();
        let current: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'current_book_id'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(current, "7");
        let pf2 = preflight(&dump, slot.as_ref(), &state, &opts).unwrap();
        assert!(pf2.already_imported);
    }

    #[test]
    fn empty_source_and_tampered_candidate_are_refused() {
        let dir = TempDir::new("refuse");
        let target_path = dir.path().join("ledger.db");
        let mut slot = Some(seeded_target(&target_path));
        let state = dir.path().join("state");
        let safety = dir.path().join("safety");

        // 空来源：只预检、不覆盖
        let mut empty = RawDump::default();
        empty.records.push(raw(
            ent::ACCOUNT_BOOK,
            7,
            ValueBuilder::new().string(2, "B").build(),
        ));
        let pf = preflight(&empty, slot.as_ref(), &state, &PreflightOptions::default()).unwrap();
        assert!(pf.empty_source);
        assert!(!pf.is_importable());
        assert!(build_candidate(&target_path, &empty, slot.as_ref(), &pf, 1).is_err());

        // 候选被截断：发布前拒绝，旧库与连接不变
        let dump = fixture();
        let pf = preflight(
            &dump,
            slot.as_ref(),
            &state,
            &PreflightOptions {
                active_book_id: Some(9),
            },
        )
        .unwrap();
        let cand = build_candidate(&target_path, &dump, slot.as_ref(), &pf, 1).unwrap();
        std::fs::write(&cand.path, b"not sqlite").unwrap();
        let err =
            publish_candidate(&mut slot, &target_path, &cand, &safety, &state, &pf, 2).unwrap_err();
        assert!(
            err.to_string().contains("候选库在构建后被修改")
                || err.to_string().contains("SQLite")
                || err.to_string().contains("备份"),
            "{err}"
        );
        let old: i64 = slot
            .as_ref()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM details WHERE id = 900", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(old, 1);
    }

    #[test]
    fn publish_rejects_target_changed_after_preflight() {
        let dir = TempDir::new("target-changed");
        let target_path = dir.path().join("ledger.db");
        let mut slot = Some(seeded_target(&target_path));
        let state = dir.path().join("state");
        let safety = dir.path().join("safety");
        let dump = fixture();
        let pf = preflight(
            &dump,
            slot.as_ref(),
            &state,
            &PreflightOptions {
                active_book_id: Some(9),
            },
        )
        .unwrap();
        let cand = build_candidate(&target_path, &dump, slot.as_ref(), &pf, 1).unwrap();
        // 预检后目标被另一条路径修改（模拟 JNI/并发写入）。
        slot.as_ref()
            .unwrap()
            .execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents)
                 VALUES (902, 7, 0, 1_600_000_900_000, 77)",
                [],
            )
            .unwrap();
        let err =
            publish_candidate(&mut slot, &target_path, &cand, &safety, &state, &pf, 2).unwrap_err();
        assert!(err.to_string().contains("目标已变化"), "{err}");
        let conn = slot.as_ref().unwrap();
        let rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE id IN (900, 902)",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(rows, 2, "目标既有行与新增行都必须保留");
        assert_eq!(cand.report.db_detail_count, 5);
    }

    #[test]
    fn reconcile_rejects_row_level_tamper_even_when_sum_matches() {
        let dir = TempDir::new("reconcile");
        let target_path = dir.path().join("ledger.db");
        let mut slot = Some(seeded_target(&target_path));
        let state = dir.path().join("state");
        let dump = fixture();
        let pf = preflight(
            &dump,
            slot.as_ref(),
            &state,
            &PreflightOptions {
                active_book_id: Some(9),
            },
        )
        .unwrap();
        let cand = build_candidate(&target_path, &dump, slot.as_ref(), &pf, 1).unwrap();

        // 同额互换账本（1001/1005 都是 1000 分）：逐本统计不变，
        // 逐行身份检查必须失败。
        let conn = Connection::open(&cand.path).unwrap();
        conn.execute("UPDATE details SET book_id = 9 WHERE id = 1001", [])
            .unwrap();
        conn.execute("UPDATE details SET book_id = 7 WHERE id = 1005", [])
            .unwrap();
        let err = reconcile(&conn, &dump, &pf, &cand.report).unwrap_err();
        assert!(err.to_string().contains("逐行映射不一致"), "{err}");
        drop(conn);

        let _ = publish_candidate(&mut slot, &target_path, &cand, &state, &state, &pf, 2);
        // 目标仍是预检时的旧库
        let old: i64 = slot
            .as_ref()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM details WHERE id = 900", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(old, 1);
    }

    #[test]
    fn input_digest_is_order_independent() {
        let a = fixture();
        let mut b = a.clone();
        b.records.reverse();
        assert_eq!(input_digest(&a), input_digest(&b));
        b.records.push(raw(ent::DETAIL, 9999, Vec::new()));
        assert_ne!(input_digest(&a), input_digest(&b));
    }
}
