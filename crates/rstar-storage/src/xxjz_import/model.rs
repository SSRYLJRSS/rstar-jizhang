//! 小星六表预检的数据模型与错误。
//!
//! 预检只读：产出的 [`ImportPlan`] 只描述将要写入的内容，不接触数据库或照片目录。

use crate::xxjz_import::xls_read::XlsError;

/// 小星导出的六张工作表。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SheetKind {
    /// 支出。
    Expense,
    /// 收入。
    Income,
    /// 转账。
    Transfer,
    /// 借贷（本卡不导入）。
    Borrow,
    /// 应付款（本卡不导入）。
    Payable,
    /// 应收款（本卡不导入）。
    Receivable,
}

impl SheetKind {
    /// 六表固定顺序。
    pub const ALL: [SheetKind; 6] = [
        SheetKind::Expense,
        SheetKind::Income,
        SheetKind::Transfer,
        SheetKind::Borrow,
        SheetKind::Payable,
        SheetKind::Receivable,
    ];

    /// 按工作表名识别；未知表返回 `None`。
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "支出" => Some(SheetKind::Expense),
            "收入" => Some(SheetKind::Income),
            "转账" => Some(SheetKind::Transfer),
            "借贷" => Some(SheetKind::Borrow),
            "应付款" => Some(SheetKind::Payable),
            "应收款" => Some(SheetKind::Receivable),
            _ => None,
        }
    }

    /// 工作表名。
    pub fn name(self) -> &'static str {
        match self {
            SheetKind::Expense => "支出",
            SheetKind::Income => "收入",
            SheetKind::Transfer => "转账",
            SheetKind::Borrow => "借贷",
            SheetKind::Payable => "应付款",
            SheetKind::Receivable => "应收款",
        }
    }

    /// 有数据即整批拒绝的表的错误码；支出/收入/转账返回 `None`。
    pub fn reject_code(self) -> Option<&'static str> {
        match self {
            SheetKind::Borrow => Some("borrow_not_empty"),
            SheetKind::Payable => Some("payable_not_empty"),
            SheetKind::Receivable => Some("receivable_not_empty"),
            _ => None,
        }
    }
}

/// 报销状态（只映射已证实的三个源文案）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ReimburseState {
    /// 空或“非报销”。
    #[default]
    None,
    /// 待报销。
    Pending,
    /// 已报销。
    Done,
}

/// 默认成员名；源「角色」列里的「自己」。
pub(crate) const SELF_MEMBER: &str = "自己";

/// 角色分摊的一段。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MemberShare {
    /// 成员显示名。
    pub name: String,
    /// 份额，分。
    pub amount_cents: i64,
}

/// 支出/收入的一行。
#[derive(Clone, Debug, PartialEq)]
pub struct EntryRow {
    /// 明细类型：0 支出、1 收入。
    pub detail_type: i32,
    /// 源工作表行号（1 起，表头为第 1 行）。
    pub source_row: usize,
    /// 源账本显示名。
    pub book: String,
    /// UTC 毫秒（源墙钟按固定 UTC+8 解释）。
    pub time_ms: i64,
    /// 金额，分。
    pub amount_cents: i64,
    /// 一级分类显示名。
    pub group: String,
    /// 二级分类显示名。
    pub category: String,
    /// 账户显示名。
    pub account: String,
    /// 币种；预检只接受人民币。
    pub currency: String,
    /// 优惠，分；不参与余额与统计。
    pub preferential_cents: i64,
    /// 退款金额，分；统计与预算按 `金额 - 退款` 计算。
    pub refund_cents: i64,
    /// 退款账户显示名；未提供时为空。
    pub refund_account: Option<String>,
    /// 不计入收支统计（源「收支统计设置」= 不计入收支）。
    pub not_include: bool,
    /// 商家显示名。
    pub shop: Option<String>,
    /// 备注原文。
    pub remark: Option<String>,
    /// 标签显示名。
    pub tags: Vec<String>,
    /// 角色份额。
    pub members: Vec<MemberShare>,
    /// 报销状态。
    pub reimbursement: ReimburseState,
    /// 图片 basename，保持源单元格顺序。
    pub images: Vec<String>,
}

/// 转账的一行。
#[derive(Clone, Debug, PartialEq)]
pub struct TransferRow {
    /// 源工作表行号（1 起）。
    pub source_row: usize,
    /// 源账本显示名。
    pub book: String,
    /// UTC 毫秒（源墙钟按固定 UTC+8 解释）。
    pub time_ms: i64,
    /// 金额，分。
    pub amount_cents: i64,
    /// 转账类别显示名。
    pub category: Option<String>,
    /// 转出账户显示名。
    pub from_account: String,
    /// 转入账户显示名。
    pub to_account: String,
    /// 币种；预检只接受人民币。
    pub currency: String,
    /// 备注原文。
    pub remark: Option<String>,
    /// 标签显示名。
    pub tags: Vec<String>,
    /// 图片 basename。
    pub images: Vec<String>,
}

/// 预检产出的结构化行。
#[derive(Clone, Debug, PartialEq)]
pub enum MappedRow {
    /// 支出。
    Expense(EntryRow),
    /// 收入。
    Income(EntryRow),
    /// 转账。
    Transfer(TransferRow),
}

impl MappedRow {
    /// 源工作表行号（1 起）。
    pub fn source_row(&self) -> usize {
        match self {
            MappedRow::Expense(r) | MappedRow::Income(r) => r.source_row,
            MappedRow::Transfer(r) => r.source_row,
        }
    }

    /// 金额，分。
    pub fn amount_cents(&self) -> i64 {
        match self {
            MappedRow::Expense(r) | MappedRow::Income(r) => r.amount_cents,
            MappedRow::Transfer(r) => r.amount_cents,
        }
    }

    /// 源账本名。
    pub fn book(&self) -> &str {
        match self {
            MappedRow::Expense(r) | MappedRow::Income(r) => &r.book,
            MappedRow::Transfer(r) => &r.book,
        }
    }

    /// UTC 毫秒。
    pub fn time_ms(&self) -> i64 {
        match self {
            MappedRow::Expense(r) | MappedRow::Income(r) => r.time_ms,
            MappedRow::Transfer(r) => r.time_ms,
        }
    }

    /// 图片 basename。
    pub fn images(&self) -> &[String] {
        match self {
            MappedRow::Expense(r) | MappedRow::Income(r) => &r.images,
            MappedRow::Transfer(r) => &r.images,
        }
    }

    /// 所属表。
    pub fn sheet_kind(&self) -> SheetKind {
        match self {
            MappedRow::Expense(_) => SheetKind::Expense,
            MappedRow::Income(_) => SheetKind::Income,
            MappedRow::Transfer(_) => SheetKind::Transfer,
        }
    }
}

/// 图片包核对结果。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ImageReport {
    /// ZIP 内文件条目数（不含目录）。
    pub entries: usize,
    /// 单元格图片引用总数（含同一 basename 的多次引用）。
    pub refs: usize,
    /// 被引用图片的不同内容数（按 SHA-256）。
    pub unique_contents: usize,
    /// ZIP 中缺失的引用数（成功预检时为 0）。
    pub missing: usize,
    /// 同名不同内容的 basename 数（成功预检时为 0）。
    pub same_name_conflicts: usize,
    /// ZIP 内未被任何单元格引用的文件条目数。
    pub unreferenced: usize,
}

/// 逐账户条数与合计（转账两条腿分别计）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccountTotal {
    /// 账户显示名。
    pub account: String,
    /// 条数。
    pub count: usize,
    /// 合计，分。
    pub total_cents: i64,
}

/// 预检汇总。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ImportSummary {
    /// 源账本名；无数据行为空。
    pub book_name: String,
    /// 支出条数。
    pub expense_count: usize,
    /// 支出合计，分。
    pub expense_total_cents: i64,
    /// 收入条数。
    pub income_count: usize,
    /// 收入合计，分。
    pub income_total_cents: i64,
    /// 转账条数。
    pub transfer_count: usize,
    /// 转账合计，分。
    pub transfer_total_cents: i64,
    /// 优惠大于 0 的支出条数。
    pub preferential_count: usize,
    /// 优惠合计，分。
    pub preferential_total_cents: i64,
    /// 最早时间，UTC 毫秒。
    pub date_min_ms: Option<i64>,
    /// 最晚时间，UTC 毫秒。
    pub date_max_ms: Option<i64>,
    /// 逐账户条数与合计，按账户名排序。
    pub accounts: Vec<AccountTotal>,
    /// 图片包核对结果。
    pub images: ImageReport,
}

/// 预检发现但本次不导入的一张表。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SkippedSheet {
    /// 源工作表名（借贷/应付款/应收款或未知表）。
    pub name: String,
    /// 非空数据行数（不含识别出的表头）。
    pub data_rows: usize,
}

/// 映射失败而被跳过的一行（不静默丢弃）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SkippedRow {
    /// 源工作表名。
    pub sheet: String,
    /// 源行号（1 起，表头为第 1 行）。
    pub row: usize,
    /// 具体原因。
    pub reason: String,
}

/// 解析一整本 `.xls` 的预检结果（可含多本账本）。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct WorkbookPlan {
    /// 按源文件出现顺序排列的每本账本。
    pub books: Vec<ImportPlan>,
    /// 图片包核对结果（整份文件一次）。
    pub images: ImageReport,
    /// 预检提示（无害记录、跳过表/行、未找到表等）。
    pub warnings: Vec<String>,
    /// 有数据但本次未导入的表。
    pub skipped_sheets: Vec<SkippedSheet>,
    /// 映射失败被跳过的行（保留首个样例原因）。
    pub skipped_rows: Vec<SkippedRow>,
}

impl WorkbookPlan {
    /// 所有账本的映射行总数。
    pub fn rows_total(&self) -> usize {
        self.books.iter().map(|book| book.rows.len()).sum()
    }
}

/// 只读预检结果。
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ImportPlan {
    /// 源账本名；无数据行为空。
    pub book_name: String,
    /// 按源工作表与行顺序排列的映射行。
    pub rows: Vec<MappedRow>,
    /// 汇总。
    pub summary: ImportSummary,
    /// 预检提示（无害记录被跳过、未支持表被跳过等），按出现顺序去重。
    pub warnings: Vec<String>,
    /// 有数据但本次未导入的表。
    pub skipped_sheets: Vec<SkippedSheet>,
    /// 映射失败被跳过的行。
    pub skipped_rows: Vec<SkippedRow>,
}

/// 预检错误。
#[derive(Debug, thiserror::Error)]
pub enum PreflightError {
    /// `.xls` 解析失败。
    #[error("解析 .xls 失败: {0}")]
    Xls(#[from] XlsError),
    /// 表头/工作表结构错误。
    #[error("表结构错误（{sheet}）: {reason}")]
    Sheet {
        /// 工作表名。
        sheet: String,
        /// 具体原因。
        reason: String,
    },
    /// 行错误。
    #[error("行错误（{sheet} 第 {row} 行）: {reason}")]
    Row {
        /// 工作表名。
        sheet: String,
        /// 源行号（1 起）。
        row: usize,
        /// 具体原因。
        reason: String,
    },
    /// 整批拒绝。
    #[error("整批拒绝 [{code}]（{context}）: {reason}")]
    Batch {
        /// 结构化错误码。
        code: &'static str,
        /// 发生位置（工作表名或“工作簿”）。
        context: String,
        /// 具体原因。
        reason: String,
    },
}
