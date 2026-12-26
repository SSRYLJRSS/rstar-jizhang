//! 截图 OCR 纯函数规则引擎（ADR-0079）。
//!
//! 输入为 OCR 行（文本 + 外接框 + 置信度千分位）与页面上下文，输出草稿与规范化币种。
//! 本模块零依赖、无 IO、无正则、无浮点：ncnn 输出顺序不保证阅读顺序，排序与配对全部
//! 基于几何；规则以与 v1 JSON 同形的常量表承载，P1 再外部化。

use std::collections::BTreeSet;
use std::fmt;

use rstar_core::{BillKind, DraftBill, TimestampMs};

use crate::{PageKind, ParseOutcome, VersionInfo};

/// 单条 OCR 行。几何为原图/内部坐标（调用方负责钳制），置信度为 0–1000 千分位整数。
#[derive(Clone, PartialEq, Eq)]
pub struct OcrLine {
    /// OCR 文本。
    pub text: String,
    /// 左边界 x。
    pub left: i32,
    /// 上边界 y。
    pub top: i32,
    /// 右边界 x。
    pub right: i32,
    /// 下边界 y。
    pub bottom: i32,
    /// 置信度千分位整数（0–1000）。
    pub conf_permille: i32,
}

/// 一次 OCR 解析输入。
pub struct OcrInput<'a> {
    /// 前台应用包名。
    pub package: &'a str,
    /// 版本证据（name/code；JNI 归一后的值）。
    pub version: VersionInfo<'a>,
    /// OCR 识别出的行。
    pub lines: &'a [OcrLine],
    /// 触发扫描的墙钟毫秒（诊断/上下文）。
    pub now_ms: TimestampMs,
    /// 当前本地时区相对 UTC 的偏移（毫秒）。
    pub utc_offset_ms: i64,
    /// 当前本地小时（0–23）。
    pub hour: u32,
}

/// 解析终态失败：每个变体穷尽映射到 `OcrResultCode`，Display/Debug 只输出枚举名。
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum OcrParseError {
    /// 没有可识别文字。
    NoText,
    /// 包名不在任何 OCR 规则内。
    UnsupportedPackage,
    /// 页面未命中任何规则锚点。
    NoRule,
    /// 版本前缀不匹配。
    VersionMismatch,
    /// 列表页（列表锚点 + 多笔金额）。
    ListPage,
    /// 同一详情页存在多个不同的可计账金额候选。
    MultipleAmounts,
    /// 命中失败/待处理/退款页的逐词排除项。
    FailedPage,
    /// 缺少可解析金额。
    NoAmount,
    /// 缺少受支持的时间标签/格式。
    NoTime,
    /// 无法确定唯一币种。
    CurrencyAmbiguous,
    /// 无法确定唯一收支方向。
    DirectionAmbiguous,
    /// 场景被用户覆盖关闭（ADR-0082）；稳定名为 snake_case。
    SceneDisabled,
    /// 方式被用户覆盖关闭（ADR-0082）；稳定名为 snake_case。
    ModeDisabled,
}

impl OcrParseError {
    /// 稳定诊断名（也是 Display/Debug 的唯一输出内容）。
    pub fn name(self) -> &'static str {
        match self {
            OcrParseError::NoText => "NoText",
            OcrParseError::UnsupportedPackage => "UnsupportedPackage",
            OcrParseError::NoRule => "NoRule",
            OcrParseError::VersionMismatch => "VersionMismatch",
            OcrParseError::ListPage => "ListPage",
            OcrParseError::MultipleAmounts => "MultipleAmounts",
            OcrParseError::FailedPage => "FailedPage",
            OcrParseError::NoAmount => "NoAmount",
            OcrParseError::NoTime => "NoTime",
            OcrParseError::CurrencyAmbiguous => "CurrencyAmbiguous",
            OcrParseError::DirectionAmbiguous => "DirectionAmbiguous",
            OcrParseError::SceneDisabled => "scene_disabled",
            OcrParseError::ModeDisabled => "mode_disabled",
        }
    }
}

impl fmt::Display for OcrParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

impl fmt::Debug for OcrParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// 非终态解析诊断：只在成功结果里返回，不参与结果码映射。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct OcrParseNotes {
    /// 规则声明了版本前缀但输入版本为空（跳过版本校验）。
    pub version_unknown: bool,
    /// 参与命中行的最低置信度低于规则阈值（bridge 强制草稿）。
    pub low_confidence: bool,
}

/// 脱敏页面行诊断：只保留锚点布尔与金额行计数，不携带任何 OCR 原文。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct OcrLineDiag {
    /// 是否出现“支付成功”或英文支付成功状态。
    pub has_pay_success: bool,
    /// 是否出现任意成功/入账方向词（支付成功/付款完成/收款到账等）。
    pub has_any_success: bool,
    /// 是否出现“账单详情”标题。
    pub has_bill_detail: bool,
    /// 是否出现金额标签（支付金额/付款金额/订单金额/Amount）。
    pub has_amount_label: bool,
    /// 是否出现订单号标签（含付款单号/商户单号）。
    pub has_order_label: bool,
    /// 是否出现时间标签（含付款时间/下单时间/转账时间）。
    pub has_time: bool,
    /// 是否出现当前状态标签。
    pub has_status: bool,
    /// 是否出现商户/商品标签。
    pub has_merchant: bool,
    /// 是否出现商户/收款方标签。
    pub has_payee_label: bool,
    /// 是否出现备注/商品说明标签。
    pub has_remark_label: bool,
    /// 是否出现支付/付款/收款方式标签。
    pub has_pay_method: bool,
    /// 是否出现“商家转账”页面锚点。
    pub has_transfer_title: bool,
    /// 是否出现未带标签的日期/时间形态行。
    pub has_date_line: bool,
    /// 是否出现失败/待处理/退款排除词。
    pub has_failure: bool,
    /// 是否出现列表页锚点。
    pub has_list: bool,
    /// 严格独立金额行数量。
    pub amount_lines: usize,
}

impl OcrLineDiag {
    /// 一行脱敏诊断字段，键名稳定、全为布尔/计数。
    pub fn summary(&self) -> String {
        format!(
            "has_pay_success={} has_any_success={} has_bill_detail={} has_amount_label={} \
             has_order_label={} has_time={} has_status={} has_merchant={} has_payee_label={} \
             has_remark_label={} has_pay_method={} has_transfer_title={} has_date_line={} \
             has_failure={} has_list={} amount_lines={}",
            u8::from(self.has_pay_success),
            u8::from(self.has_any_success),
            u8::from(self.has_bill_detail),
            u8::from(self.has_amount_label),
            u8::from(self.has_order_label),
            u8::from(self.has_time),
            u8::from(self.has_status),
            u8::from(self.has_merchant),
            u8::from(self.has_payee_label),
            u8::from(self.has_remark_label),
            u8::from(self.has_pay_method),
            u8::from(self.has_transfer_title),
            u8::from(self.has_date_line),
            u8::from(self.has_failure),
            u8::from(self.has_list),
            self.amount_lines
        )
    }
}

fn line_has_date_or_time_shape(text: &str) -> bool {
    let chars: Vec<char> = normalize_fullwidth_ascii(text).chars().collect();
    for i in 0..chars.len() {
        if i + 5 <= chars.len() && chars[i..i + 4].iter().all(|c| c.is_ascii_digit()) {
            let mut year = 0i64;
            for c in &chars[i..i + 4] {
                year = year * 10 + i64::from(*c as u32 - u32::from('0'));
            }
            let sep = chars[i + 4];
            if (1900..=2100).contains(&year)
                && matches!(sep, '-' | '/' | '年')
                && chars.get(i + 5).is_some_and(|c| c.is_ascii_digit())
            {
                return true;
            }
        }
        if chars[i].is_ascii_digit() {
            let mut end = i;
            while end < chars.len() && chars[end].is_ascii_digit() {
                end += 1;
            }
            let digits = end - i;
            if (1..=2).contains(&digits) && chars.get(end) == Some(&':') {
                let minute_start = end + 1;
                if minute_start + 1 < chars.len()
                    && chars[minute_start].is_ascii_digit()
                    && chars[minute_start + 1].is_ascii_digit()
                {
                    return true;
                }
            }
        }
    }
    false
}

/// 统计页面锚点与金额行数量用于失败定位；不返回任何行文本。
pub fn ocr_line_diag(lines: &[OcrLine]) -> OcrLineDiag {
    let mut diag = OcrLineDiag::default();
    for line in lines {
        let text = normalize_fullwidth_ascii(&line.text);
        if text.contains("支付成功") || text.contains("Payment Successful") {
            diag.has_pay_success = true;
        }
        if ZH_ANY_SUCCESS_ANCHORS
            .iter()
            .any(|anchor| text.contains(anchor))
            || [
                "Payment Successful",
                "Payment Completed",
                "Payment Received",
            ]
            .iter()
            .any(|anchor| text.contains(anchor))
        {
            diag.has_any_success = true;
        }
        if text.contains("账单详情") {
            diag.has_bill_detail = true;
        }
        if text.contains("支付金额")
            || text.contains("付款金额")
            || text.contains("订单金额")
            || text.contains("转账金额")
            || text.contains("Amount")
        {
            diag.has_amount_label = true;
        }
        if ZH_ORDER_LABELS.iter().any(|label| text.contains(label))
            || EN_ORDER_LABELS.iter().any(|label| text.contains(label))
        {
            diag.has_order_label = true;
        }
        if ZH_TIME_LABELS.iter().any(|label| text.contains(label))
            || EN_TIME_LABELS.iter().any(|label| text.contains(label))
        {
            diag.has_time = true;
        }
        if text.contains("当前状态") || text.contains("Current Status") {
            diag.has_status = true;
        }
        if text.contains("商户全称")
            || text.contains("商户名称")
            || text.contains("商户")
            || text.contains("付款商家")
            || text.contains("收款方")
            || text.contains("商品说明")
            || text.contains("商品名称")
            || text.contains("商品")
            || text.contains("Merchant")
        {
            diag.has_merchant = true;
        }
        if [
            "商户全称",
            "商户名称",
            "商户",
            "付款商家",
            "收款方",
            "Merchant",
            "Payee",
        ]
        .iter()
        .any(|anchor| text.contains(anchor))
        {
            diag.has_payee_label = true;
        }
        if [
            "付款备注",
            "备注",
            "交易说明",
            "说明",
            "商品说明",
            "Remark",
            "Note",
            "Memo",
            "Description",
        ]
        .iter()
        .any(|anchor| text.contains(anchor))
        {
            diag.has_remark_label = true;
        }
        if text.contains("支付方式")
            || text.contains("付款方式")
            || text.contains("收款方式")
            || text.contains("Payment Method")
        {
            diag.has_pay_method = true;
        }
        if text.contains("商家转账") {
            diag.has_transfer_title = true;
        }
        if line_has_date_or_time_shape(&text) {
            diag.has_date_line = true;
        }
        if [
            "待支付",
            "支付失败",
            "已退款",
            "交易关闭",
            "处理中",
            "转账失败",
            "已退回",
            "Payment Failed",
            "Refunded",
            "Pending",
        ]
        .iter()
        .any(|anchor| text.contains(anchor))
        {
            diag.has_failure = true;
        }
        if [
            "账单列表",
            "全部账单",
            "筛选",
            "本月账单",
            "搜索",
            "Transactions",
            "Filter",
        ]
        .iter()
        .any(|anchor| text.contains(anchor))
        {
            diag.has_list = true;
        }
        if extract_standalone_amount(&text).is_some() {
            diag.amount_lines += 1;
        }
    }
    diag
}

/// 脱敏诊断名：Display/Debug 只输出枚举名，不携带 OCR 文本，也不承担结果码映射。
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum OcrDiag {
    /// 成功且无特殊标记。
    Ok,
    /// 无文字。
    NoText,
    /// 不支持的包名。
    UnsupportedPackage,
    /// 无规则命中。
    NoRule,
    /// 版本不匹配。
    VersionMismatch,
    /// 版本未知（非终态）。
    VersionUnknown,
    /// 低置信度（非终态）。
    LowConfidence,
    /// 列表页。
    ListPage,
    /// 多可计账金额。
    MultipleAmounts,
    /// 失败页。
    FailedPage,
    /// 无金额。
    NoAmount,
    /// 无时间。
    NoTime,
    /// 币种歧义。
    CurrencyAmbiguous,
    /// 方向不明。
    DirectionAmbiguous,
    /// 同屏重复。
    SamePage,
    /// 重复订单。
    DuplicateOrder,
    /// 自动记账关闭/禁用/账本不可写。
    Disabled,
    /// 转账跳过（防御性）。
    SkippedTransfer,
    /// 存储失败。
    StorageError,
    /// 内部错误。
    InternalError,
    /// 目标账本主币查询缺失/非法。
    BookCurrencyInvalid,
    /// 页面币种与账本主币不一致。
    CurrencyMismatch,
}

impl OcrDiag {
    /// 稳定诊断名（也是 Display/Debug 的唯一输出内容）。
    pub fn name(self) -> &'static str {
        match self {
            OcrDiag::Ok => "Ok",
            OcrDiag::NoText => "NoText",
            OcrDiag::UnsupportedPackage => "UnsupportedPackage",
            OcrDiag::NoRule => "NoRule",
            OcrDiag::VersionMismatch => "VersionMismatch",
            OcrDiag::VersionUnknown => "VersionUnknown",
            OcrDiag::LowConfidence => "LowConfidence",
            OcrDiag::ListPage => "ListPage",
            OcrDiag::MultipleAmounts => "MultipleAmounts",
            OcrDiag::FailedPage => "FailedPage",
            OcrDiag::NoAmount => "NoAmount",
            OcrDiag::NoTime => "NoTime",
            OcrDiag::CurrencyAmbiguous => "CurrencyAmbiguous",
            OcrDiag::DirectionAmbiguous => "DirectionAmbiguous",
            OcrDiag::SamePage => "SamePage",
            OcrDiag::DuplicateOrder => "DuplicateOrder",
            OcrDiag::Disabled => "Disabled",
            OcrDiag::SkippedTransfer => "SkippedTransfer",
            OcrDiag::StorageError => "StorageError",
            OcrDiag::InternalError => "InternalError",
            OcrDiag::BookCurrencyInvalid => "BookCurrencyInvalid",
            OcrDiag::CurrencyMismatch => "CurrencyMismatch",
        }
    }

    /// 只有终态解析失败对应解析错误；非终态 notes（版本未知/低置信度）返回 `None`。
    pub fn terminal_parse_error(self) -> Option<OcrParseError> {
        match self {
            OcrDiag::NoText => Some(OcrParseError::NoText),
            OcrDiag::UnsupportedPackage => Some(OcrParseError::UnsupportedPackage),
            OcrDiag::NoRule => Some(OcrParseError::NoRule),
            OcrDiag::VersionMismatch => Some(OcrParseError::VersionMismatch),
            OcrDiag::ListPage => Some(OcrParseError::ListPage),
            OcrDiag::MultipleAmounts => Some(OcrParseError::MultipleAmounts),
            OcrDiag::FailedPage => Some(OcrParseError::FailedPage),
            OcrDiag::NoAmount => Some(OcrParseError::NoAmount),
            OcrDiag::NoTime => Some(OcrParseError::NoTime),
            OcrDiag::CurrencyAmbiguous => Some(OcrParseError::CurrencyAmbiguous),
            OcrDiag::DirectionAmbiguous => Some(OcrParseError::DirectionAmbiguous),
            OcrDiag::Ok
            | OcrDiag::VersionUnknown
            | OcrDiag::LowConfidence
            | OcrDiag::SamePage
            | OcrDiag::DuplicateOrder
            | OcrDiag::Disabled
            | OcrDiag::SkippedTransfer
            | OcrDiag::StorageError
            | OcrDiag::InternalError
            | OcrDiag::BookCurrencyInvalid
            | OcrDiag::CurrencyMismatch => None,
        }
    }
}

impl fmt::Display for OcrDiag {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

impl fmt::Debug for OcrDiag {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name())
    }
}

/// 规则语言：决定整词/否定保护匹配与时间标签格式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleLocale {
    /// 中文页面。
    Zh,
    /// 英文页面（合成模板、U7 真机待验）。
    En,
}

/// 金额显式符号。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AmountSign {
    /// `+`（收入方向候选）。
    Plus,
    /// `-`（支出方向候选）。
    Minus,
}

/// 标签与值的配对几何模式（只有同视觉行/下一行两种）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PairMode {
    /// 同视觉行垂直重叠、值在标签右侧，或单行内标签后的文本。
    SameLine,
    /// 标签下方最近且水平邻近的文本行。
    NextLine,
}

/// 规则配对字段。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PairField {
    /// 当前状态。
    Status,
    /// 金额。
    Amount,
    /// 商户。
    Merchant,
    /// 备注/说明。
    Remark,
    /// 支付方式/账户提示。
    Account,
    /// 交易时间。
    Time,
    /// 强订单号。
    OrderId,
}

/// 规则配对声明（字段形状与 v1 JSON `when.pairs` 对齐）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PairSpec {
    /// 标签文本。
    pub label: &'static str,
    /// 配对几何模式（OCR 布局不一致时仍按实际几何取值）。
    pub mode: PairMode,
    /// 提取字段。
    pub field: PairField,
    /// 是否可选（文档/导出口径；解析按字段语义处理）。
    pub optional: bool,
}

/// 方向判定规则：显式符号优先（中文规则符号直接定方向，英文模板保留与相反锚点的冲突歧义），
/// 无符号时必须恰有一类方向锚点命中。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DirectionRule {
    /// 支出方向锚点。
    pub expense_anchors: &'static [&'static str],
    /// 收入方向锚点。
    pub income_anchors: &'static [&'static str],
    /// 是否使用英文整词 + 否定/失败保护匹配。
    pub english: bool,
}

/// 规则模板币种配置（与 v1 JSON `currency.template` 同形）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CurrencyRule {
    /// 规则模板币种 fallback；`None` 表示只能由页面显式币种决定。
    pub template: Option<&'static str>,
}

/// OCR 规则（v1 字段同形；P3 为 Rust 常量表，P1 导出为 v1 JSON）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OcrRule {
    /// 规则 id（`{app}.ocr.{name}`）。
    pub id: &'static str,
    /// 适用包名。
    pub packages: &'static [&'static str],
    /// 规则模式，固定 `"ocr"`。
    pub mode: &'static str,
    /// 版本前缀（对应 v1 `version.names.prefix`）；仅声明时校验。
    pub version_prefix: Option<&'static str>,
    /// 必需文本锚点（全部命中才满足）。
    pub all_text: &'static [&'static str],
    /// 状态文本锚点 any-of（空 slice 表示不要求；英文整词 + 否定保护）。
    pub status_any: &'static [&'static str],
    /// 排除文本逐词数组（任一命中即视为失败页，禁止合并串）。
    pub none_text: &'static [&'static str],
    /// 字段配对声明。
    pub pairs: &'static [PairSpec],
    /// 方向规则。
    pub direction: DirectionRule,
    /// 规则模板币种 fallback。
    pub currency: Option<&'static str>,
    /// 低置信度阈值（千分位整数）。
    pub require_confidence_permille: i32,
    /// 识别出的页面类型。
    pub page_kind: PageKind,
    /// 固定 emit 类型；`None` 表示由方向决定。
    pub emit_kind: Option<BillKind>,
    /// 规则语言。
    pub locale: RuleLocale,
}

/// 解析成功结果。
pub struct OcrParsed {
    /// 旧 `ParseOutcome` 结构（draft 必为 Some）。
    pub outcome: ParseOutcome,
    /// 规范大写 ISO-4217 币种代码。
    pub currency: String,
    /// 非终态诊断 notes。
    pub notes: OcrParseNotes,
    /// 命中规则 id。
    pub rule_id: Option<&'static str>,
    /// 参与命中行的最低置信度（千分位）。
    pub min_conf_permille: i32,
    /// 显式场景 id（ADR-0082）。
    pub scene_id: crate::catalog::SceneId,
}

/// OCR 候选来源：内置规则表 + 启用订阅规则包（ADR-0082）。
pub struct OcrCandidates<'a> {
    /// 内置 OCR 规则表（通常为 [`OCR_RULES`]）。
    pub builtin: &'static [OcrRule],
    /// 启用订阅的已编译规则包。
    pub subscriptions: &'a [crate::v1rules::V1RulePack],
    /// 当前事件包名对应的有效首选 pack id（ADR-0100 覆盖层，仅重排候选顺序）。
    pub preferred_pack_id: Option<&'a str>,
}

impl OcrCandidates<'static> {
    /// 仅内置候选（无订阅）。
    pub fn builtin_only() -> OcrCandidates<'static> {
        OcrCandidates {
            builtin: OCR_RULES,
            subscriptions: &[],
            preferred_pack_id: None,
        }
    }
}

impl fmt::Debug for OcrParsed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OcrParsed")
            .field("rule_id", &self.rule_id)
            .field("currency", &self.currency)
            .field("notes", &self.notes)
            .field("min_conf_permille", &self.min_conf_permille)
            .finish()
    }
}

/// 解析结果别名（方案中 `OcrOutcome`/`OcrParseResult` 等价）。
pub type OcrOutcome = Result<OcrParsed, OcrParseError>;

/// 通用结算成功词：支出/收入页面都可能出现，无符号时让位给明确收入锚点。
const GENERIC_EXPENSE_ANCHORS: &[&str] = &["交易成功"];

const ZH_ANY_SUCCESS_ANCHORS: &[&str] = &[
    "支付成功",
    "付款成功",
    "扣款成功",
    "消费成功",
    "已支付",
    "交易成功",
    "付款完成",
    "收款成功",
    "收款到账",
    "已到账",
    "已收款",
    "已存入零钱",
];

const ZH_EXPENSE_ANCHORS: &[&str] = &[
    "支付成功",
    "付款成功",
    "扣款成功",
    "消费成功",
    "已支付",
    "交易成功",
    "付款完成",
];

const ZH_INCOME_ANCHORS: &[&str] = &["收款成功", "收款到账", "已到账", "已收款", "已存入零钱"];

const ZH_DIRECTION: DirectionRule = DirectionRule {
    expense_anchors: ZH_EXPENSE_ANCHORS,
    income_anchors: ZH_INCOME_ANCHORS,
    english: false,
};

/// 商家转账入账页：页面无符号时由“商家转账”本身确认收入，普通支付页不受影响。
const MERCHANT_TRANSFER_DIRECTION: DirectionRule = DirectionRule {
    expense_anchors: ZH_EXPENSE_ANCHORS,
    income_anchors: &[
        "商家转账",
        "收款成功",
        "收款到账",
        "已到账",
        "已收款",
        "已存入零钱",
    ],
    english: false,
};

const EN_DIRECTION: DirectionRule = DirectionRule {
    expense_anchors: &["Payment Successful", "Payment Completed"],
    income_anchors: &["Payment Received", "Payment Received Successfully"],
    english: true,
};

const WECHAT_PAY_DETAIL_PAIRS: &[PairSpec] = &[
    PairSpec {
        label: "当前状态",
        mode: PairMode::SameLine,
        field: PairField::Status,
        optional: true,
    },
    PairSpec {
        label: "支付金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "商户全称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款商家",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "收款方",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品说明",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "交易说明",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "说明",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "支付方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "付款方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "支付时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "付款时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "创建时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "下单时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "交易订单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "商户单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "订单编号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
];

const WECHAT_BILL_DETAIL_PAIRS: &[PairSpec] = &[
    PairSpec {
        label: "当前状态",
        mode: PairMode::SameLine,
        field: PairField::Status,
        optional: true,
    },
    PairSpec {
        label: "付款金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "支付金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "订单金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "商户全称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款商家",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "收款方",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品说明",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "交易说明",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "说明",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "支付方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "付款方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "支付时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "付款时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "创建时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "下单时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "交易订单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "商户单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "订单编号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
];

const WECHAT_MERCHANT_TRANSFER_PAIRS: &[PairSpec] = &[
    PairSpec {
        label: "付款金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: true,
    },
    PairSpec {
        label: "转账金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: true,
    },
    PairSpec {
        label: "付款商家",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户全称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商户",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "收款方",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品说明",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "备注",
        mode: PairMode::SameLine,
        field: PairField::Remark,
        optional: true,
    },
    PairSpec {
        label: "收款方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "付款方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "支付方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "转账时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "支付时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "付款时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "创建时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "下单时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "付款单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "交易单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "交易订单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "商户单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "订单编号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
];

const ALIPAY_BILL_DETAIL_PAIRS: &[PairSpec] = &[
    PairSpec {
        label: "当前状态",
        mode: PairMode::SameLine,
        field: PairField::Status,
        optional: true,
    },
    PairSpec {
        label: "付款金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "支付金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "订单金额",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "商户名称",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "收款方",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "商品说明",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "付款方式",
        mode: PairMode::SameLine,
        field: PairField::Account,
        optional: true,
    },
    PairSpec {
        label: "支付时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易时间",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "交易单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "交易订单号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
    PairSpec {
        label: "订单编号",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
];

/// 微信支付/账单详情页缺标题时的详情锚点集合；至少命中 3 个且包含时间或单号锚点，
/// 才允许 `wechat.ocr.bill_detail` 走缺标题兜底，避免无锚点放宽。
const WECHAT_DETAIL_FALLBACK_ANCHORS: &[&str] = &[
    "当前状态",
    "商户全称",
    "商户名称",
    "付款商家",
    "支付方式",
    "付款方式",
    "收款方式",
    "支付时间",
    "交易时间",
    "付款时间",
    "转账时间",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
];
const WECHAT_TRANSACTION_ANCHORS: &[&str] = &[
    "支付时间",
    "交易时间",
    "付款时间",
    "转账时间",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
];
const WECHAT_WEAK_SUCCESS_ANCHORS: &[&str] = &[
    "支付成功",
    "付款成功",
    "付款完成",
    "已支付",
    "交易成功",
    "扣款成功",
];
const WECHAT_WEAK_PARTY_ANCHORS: &[&str] = &[
    "商户全称",
    "商户名称",
    "付款商家",
    "收款方",
    "商品说明",
    "商品名称",
    "付款备注",
    "备注",
];
const WECHAT_MERCHANT_TRANSFER_DETAIL_ANCHORS: &[&str] =
    &["付款商家", "转账时间", "付款单号", "收款方式", "付款备注"];
const WECHAT_MERCHANT_TRANSFER_CORE_ANCHORS: &[&str] = &["付款商家", "转账时间", "付款单号"];

const WECHAT_EN_PAIRS: &[PairSpec] = &[
    PairSpec {
        label: "Current Status",
        mode: PairMode::SameLine,
        field: PairField::Status,
        optional: true,
    },
    PairSpec {
        label: "Amount",
        mode: PairMode::SameLine,
        field: PairField::Amount,
        optional: false,
    },
    PairSpec {
        label: "Merchant",
        mode: PairMode::SameLine,
        field: PairField::Merchant,
        optional: true,
    },
    PairSpec {
        label: "Payment Time",
        mode: PairMode::SameLine,
        field: PairField::Time,
        optional: true,
    },
    PairSpec {
        label: "Transaction No.",
        mode: PairMode::SameLine,
        field: PairField::OrderId,
        optional: true,
    },
];

/// 内置 OCR 规则常量表（声明序即匹配优先序）。
pub static OCR_RULES: &[OcrRule] = &[
    OcrRule {
        id: "wechat.ocr.pay_detail",
        packages: &["com.tencent.mm"],
        mode: "ocr",
        version_prefix: Some("8.0."),
        // 真实支付成功页不一定有“支付金额”标签；金额可由独立金额行兜底，
        // 无标签且缺详情上下文/多候选时仍由 parse_ocr fail-closed。
        all_text: &["支付成功"],
        status_any: &[],
        none_text: &[
            "待支付",
            "支付失败",
            "已退款",
            "交易关闭",
            "账单列表",
            "全部账单",
            "筛选",
        ],
        pairs: WECHAT_PAY_DETAIL_PAIRS,
        direction: ZH_DIRECTION,
        currency: Some("CNY"),
        require_confidence_permille: 600,
        page_kind: PageKind::PaySuccess,
        emit_kind: Some(BillKind::Expense),
        locale: RuleLocale::Zh,
    },
    OcrRule {
        id: "wechat.ocr.merchant_transfer",
        packages: &["com.tencent.mm"],
        mode: "ocr",
        version_prefix: Some("8.0."),
        // 商家转账页以顶部标题“商家转账”命中；match_rule 另要求详情锚点组合，保持 fail-closed。
        all_text: &["商家转账"],
        status_any: &[],
        none_text: &[
            "待支付",
            "支付失败",
            "已退款",
            "交易关闭",
            "账单列表",
            "全部账单",
            "筛选",
            "处理中",
            "转账失败",
            "已退回",
        ],
        pairs: WECHAT_MERCHANT_TRANSFER_PAIRS,
        direction: MERCHANT_TRANSFER_DIRECTION,
        currency: Some("CNY"),
        require_confidence_permille: 600,
        page_kind: PageKind::TransferSuccess,
        emit_kind: Some(BillKind::Income),
        locale: RuleLocale::Zh,
    },
    OcrRule {
        id: "wechat.ocr.bill_detail",
        packages: &["com.tencent.mm"],
        mode: "ocr",
        version_prefix: Some("8.0."),
        all_text: &["账单详情"],
        status_any: &[],
        none_text: &[
            "待支付",
            "支付失败",
            "已退款",
            "交易关闭",
            "账单列表",
            "全部账单",
            "筛选",
            "处理中",
            "转账失败",
            "已退回",
        ],
        pairs: WECHAT_BILL_DETAIL_PAIRS,
        direction: ZH_DIRECTION,
        currency: Some("CNY"),
        require_confidence_permille: 600,
        page_kind: PageKind::BillDetail,
        emit_kind: None,
        locale: RuleLocale::Zh,
    },
    OcrRule {
        id: "alipay.ocr.bill_detail",
        packages: &["com.eg.android.AlipayGphone"],
        mode: "ocr",
        version_prefix: None,
        all_text: &[],
        status_any: &["账单详情", "支付成功"],
        none_text: &[
            "待支付",
            "支付失败",
            "已退款",
            "交易关闭",
            "账单列表",
            "全部账单",
            "筛选",
            "处理中",
        ],
        pairs: ALIPAY_BILL_DETAIL_PAIRS,
        direction: ZH_DIRECTION,
        currency: Some("CNY"),
        require_confidence_permille: 600,
        page_kind: PageKind::BillDetail,
        emit_kind: None,
        locale: RuleLocale::Zh,
    },
    OcrRule {
        id: "wechat.ocr.pay_detail_en",
        packages: &["com.tencent.mm"],
        mode: "ocr",
        version_prefix: Some("8.0."),
        all_text: &["Amount"],
        status_any: &["Payment Successful", "Payment Completed"],
        none_text: &[
            "Pending",
            "Payment Failed",
            "Refunded",
            "Transactions",
            "Filter",
        ],
        pairs: WECHAT_EN_PAIRS,
        direction: EN_DIRECTION,
        currency: None,
        require_confidence_permille: 600,
        page_kind: PageKind::PaySuccess,
        emit_kind: Some(BillKind::Expense),
        locale: RuleLocale::En,
    },
    OcrRule {
        id: "wechat.ocr.receive_detail_en",
        packages: &["com.tencent.mm"],
        mode: "ocr",
        version_prefix: Some("8.0."),
        all_text: &["Amount"],
        status_any: &["Payment Received", "Payment Received Successfully"],
        none_text: &[
            "Pending",
            "Payment Failed",
            "Refunded",
            "Transactions",
            "Filter",
        ],
        pairs: WECHAT_EN_PAIRS,
        direction: EN_DIRECTION,
        currency: None,
        require_confidence_permille: 600,
        page_kind: PageKind::ReceiveSuccess,
        emit_kind: Some(BillKind::Income),
        locale: RuleLocale::En,
    },
];

/// ISO-4217 现行活跃 alpha-3 白名单（含 3 位小数币种代码；去掉旧 HRK，PKR 只出现一次）。
pub const ISO_4217_ACTIVE: &[&str] = &[
    "AED", "AFN", "ALL", "AMD", "ANG", "AOA", "ARS", "AUD", "AWG", "AZN", "BAM", "BBD", "BDT",
    "BGN", "BHD", "BIF", "BMD", "BND", "BOB", "BOV", "BRL", "BSD", "BTN", "BWP", "BYN", "BZD",
    "CAD", "CDF", "CHE", "CHF", "CHW", "CLP", "CNY", "COP", "COU", "CRC", "CUP", "CVE", "CZK",
    "DJF", "DKK", "DOP", "DZD", "EGP", "ERN", "ETB", "EUR", "FJD", "FKP", "GBP", "GEL", "GHS",
    "GIP", "GMD", "GNF", "GTQ", "GYD", "HKD", "HNL", "HTG", "HUF", "IDR", "ILS", "INR", "IQD",
    "IRR", "ISK", "JMD", "JOD", "JPY", "KES", "KGS", "KHR", "KMF", "KPW", "KRW", "KWD", "KYD",
    "KZT", "LAK", "LBP", "LKR", "LRD", "LSL", "LYD", "MAD", "MDL", "MGA", "MKD", "MMK", "MNT",
    "MOP", "MRU", "MUR", "MVR", "MWK", "MXN", "MXV", "MYR", "MZN", "NAD", "NGN", "NIO", "NOK",
    "NPR", "NZD", "OMR", "PAB", "PEN", "PGK", "PHP", "PKR", "PLN", "PYG", "QAR", "RON", "RSD",
    "RUB", "RWF", "SAR", "SBD", "SCR", "SDG", "SEK", "SGD", "SHP", "SLE", "SOS", "SRD", "SSP",
    "STN", "SVC", "SYP", "SZL", "THB", "TJS", "TMT", "TND", "TOP", "TRY", "TTD", "TWD", "TZS",
    "UAH", "UGX", "USD", "USN", "UYU", "UZS", "VED", "VES", "VND", "VUV", "WST", "XAF", "XCD",
    "XCG", "XOF", "XPF", "YER", "ZAR", "ZMW", "ZWG",
];

/// 是否为内置活跃 ISO-4217 代码（大写精确匹配）。
pub fn is_iso_currency_code(code: &str) -> bool {
    ISO_4217_ACTIVE.contains(&code)
}

pub(crate) fn iso_by_code(code: &str) -> Option<&'static str> {
    ISO_4217_ACTIVE.iter().copied().find(|c| *c == code)
}

const NON_CURRENCY_LABELS: &[&str] = &[
    "商户全称",
    "商户名称",
    "商户",
    "付款商家",
    "付款备注",
    "备注",
    "说明",
    "交易说明",
    "商品",
    "商品名称",
    "商品说明",
    "收款方",
    "付款方",
    "收款人",
    "付款人",
    "对方账号",
    "对方",
    "支付方式",
    "付款方式",
    "收款方式",
    "账户",
    "交易时间",
    "支付时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "Merchant",
    "Remark",
    "Note",
    "Memo",
    "Description",
    "Payee",
    "Payer",
    "Payment Method",
    "Transaction No.",
    "Transaction No",
    "Transaction ID",
    "Order Number",
    "Payment Time",
    "Transaction Time",
    "Created Time",
];

const CURRENCY_LABELS: &[&str] = &["币种", "货币", "Currency", "Currency Type", "结算币种"];

const ZH_CURRENCY_WORDS: &[(&str, &str)] = &[
    ("瑞士法郎", "CHF"),
    ("新加坡元", "SGD"),
    ("印度卢比", "INR"),
    ("澳门元", "MOP"),
    ("新台币", "TWD"),
    ("人民币", "CNY"),
    ("美元", "USD"),
    ("日元", "JPY"),
    ("日币", "JPY"),
    ("港元", "HKD"),
    ("港币", "HKD"),
    ("欧元", "EUR"),
    ("英镑", "GBP"),
    ("韩元", "KRW"),
    ("澳元", "AUD"),
    ("加元", "CAD"),
    ("瑞郎", "CHF"),
    ("卢布", "RUB"),
    ("台币", "TWD"),
    ("泰铢", "THB"),
    ("越南盾", "VND"),
    ("印尼盾", "IDR"),
    ("林吉特", "MYR"),
    ("迪拉姆", "AED"),
];

const ZH_AMBIGUOUS_WORDS: &[&str] = &["外币", "比索", "里亚尔"];

const LATIN_CURRENCY_WORDS: &[(&[&str], &str)] = &[
    (&["us", "dollar"], "USD"),
    (&["us", "dollars"], "USD"),
    (&["hong", "kong", "dollar"], "HKD"),
    (&["hong", "kong", "dollars"], "HKD"),
    (&["japanese", "yen"], "JPY"),
    (&["euro"], "EUR"),
    (&["euros"], "EUR"),
    (&["british", "pound"], "GBP"),
    (&["british", "pounds"], "GBP"),
    (&["chinese", "yuan"], "CNY"),
    (&["renminbi"], "CNY"),
];

const ZH_TIME_LABELS: &[&str] = &[
    "支付时间",
    "交易时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
];
const EN_TIME_LABELS: &[&str] = &["Payment Time", "Transaction Time", "Created Time"];

const ZH_ORDER_LABELS: &[&str] = &[
    "交易单号",
    "交易订单号",
    "交易号",
    "商户单号",
    "订单编号",
    "付款单号",
];
const EN_ORDER_LABELS: &[&str] = &[
    "Transaction No.",
    "Transaction No",
    "Transaction ID",
    "Order Number",
];

pub(crate) const NEGATION_TOKENS: &[&str] = &[
    "not",
    "no",
    "never",
    "unpaid",
    "unreceived",
    "failed",
    "fail",
    "failure",
    "pending",
    "waiting",
    "cancelled",
    "canceled",
    "refunded",
    "refund",
    "declined",
    "expired",
    "closed",
    "void",
    "voided",
];

fn height(line: &OcrLine) -> i64 {
    (i64::from(line.bottom) - i64::from(line.top)).max(1)
}

fn same_row(a: &OcrLine, b: &OcrLine) -> bool {
    let ah = height(a);
    let bh = height(b);
    let min_h = ah.min(bh);
    let overlap = i64::from(a.bottom.min(b.bottom)) - i64::from(a.top.max(b.top));
    if overlap > 0 {
        return overlap * 2 >= min_h;
    }
    let center2_diff =
        (i64::from(a.top) + i64::from(a.bottom) - i64::from(b.top) - i64::from(b.bottom)).abs();
    center2_diff <= min_h
}

pub(crate) struct OrderedLines<'a> {
    pub(crate) lines: &'a [OcrLine],
    pub(crate) rows: Vec<Vec<usize>>,
    pub(crate) row_of: Vec<usize>,
    pub(crate) order: Vec<usize>,
}

impl<'a> OrderedLines<'a> {
    pub(crate) fn new(lines: &'a [OcrLine]) -> Self {
        let n = lines.len();
        let mut indices: Vec<usize> = (0..n).collect();
        indices.sort_by_key(|&i| {
            let l = &lines[i];
            (i64::from(l.top) + i64::from(l.bottom), l.left, l.top, i)
        });
        let mut rows: Vec<Vec<usize>> = Vec::new();
        for &idx in &indices {
            let mut placed = false;
            for row in &mut rows {
                if row.iter().any(|&m| same_row(&lines[m], &lines[idx])) {
                    row.push(idx);
                    placed = true;
                    break;
                }
            }
            if !placed {
                rows.push(vec![idx]);
            }
        }
        rows.sort_by_key(|row| {
            row.iter()
                .map(|&i| (lines[i].top, lines[i].bottom, lines[i].left, i))
                .min()
        });
        for row in &mut rows {
            row.sort_by_key(|&i| (lines[i].left, lines[i].top, i));
        }
        let mut row_of = vec![0usize; n];
        let mut order = Vec::with_capacity(n);
        for (r, row) in rows.iter().enumerate() {
            for &i in row {
                row_of[i] = r;
                order.push(i);
            }
        }
        Self {
            lines,
            rows,
            row_of,
            order,
        }
    }

    pub(crate) fn ordered_texts(&self) -> Vec<String> {
        self.order
            .iter()
            .map(|&i| self.lines[i].text.clone())
            .collect()
    }
}

pub(crate) fn find_label_occurrence(
    text: &str,
    label: &str,
    case_insensitive: bool,
) -> Option<Option<String>> {
    let t = text.trim();
    if case_insensitive {
        let t_low = t.to_ascii_lowercase();
        let label_low = label.to_ascii_lowercase();
        if !t_low.starts_with(&label_low) {
            return None;
        }
    } else if !t.starts_with(label) {
        return None;
    }
    let rest = &t[label.len()..];
    if rest.is_empty() {
        return Some(None);
    }
    if rest
        .chars()
        .all(|c| matches!(c, ':' | '：' | ' ' | '\u{3000}' | '\t'))
    {
        return Some(None);
    }
    let Some(first) = rest.chars().next() else {
        return Some(None);
    };
    let sep = matches!(first, ':' | '：' | ' ' | '\u{3000}' | '\t');
    let value_like = first.is_ascii_digit()
        || matches!(
            first,
            '-' | '+'
                | '−'
                | '－'
                | '＋'
                | '$'
                | '¥'
                | '￥'
                | '€'
                | '£'
                | '₩'
                | '฿'
                | '₹'
                | '₽'
                | '₺'
        );
    let label_ends_dot = label.ends_with('.') && first.is_ascii_alphanumeric();
    if !(sep || value_like || label_ends_dot) {
        return None;
    }
    let remainder = rest
        .trim_start_matches([':', '：', '.', ' ', '\u{3000}', '\t'])
        .trim();
    if remainder.is_empty() {
        Some(None)
    } else {
        Some(Some(remainder.to_string()))
    }
}

pub(crate) fn same_row_right_text(
    ordered: &OrderedLines<'_>,
    label_idx: usize,
) -> Option<(String, Vec<usize>)> {
    let label = &ordered.lines[label_idx];
    let lh = height(label);
    let row = ordered.row_of[label_idx];
    let mut items: Vec<usize> = ordered.rows[row]
        .iter()
        .copied()
        .filter(|&i| i != label_idx)
        .filter(|&i| {
            let o = &ordered.lines[i];
            !o.text.trim().is_empty() && i64::from(o.left) >= i64::from(label.right) - lh
        })
        .collect();
    items.sort_by_key(|&i| (ordered.lines[i].left, i));
    if items.is_empty() {
        return None;
    }
    let text = items
        .iter()
        .map(|&i| ordered.lines[i].text.trim())
        .collect::<Vec<_>>()
        .join(" ");
    if text.trim().is_empty() {
        None
    } else {
        Some((text, items))
    }
}

fn x_overlap(a: &OcrLine, b: &OcrLine) -> i64 {
    i64::from(a.right.min(b.right)) - i64::from(a.left.max(b.left))
}

pub(crate) fn next_line_below(
    ordered: &OrderedLines<'_>,
    label_idx: usize,
) -> Option<(String, Vec<usize>)> {
    let label = &ordered.lines[label_idx];
    let lh = height(label);
    let label_row = ordered.row_of[label_idx];
    let label_center = i64::from(label.left) + i64::from(label.right);
    let label_w = (i64::from(label.right) - i64::from(label.left)).max(1);
    for r in label_row + 1..ordered.rows.len() {
        let row = &ordered.rows[r];
        let row_top = row
            .iter()
            .map(|&i| i64::from(ordered.lines[i].top))
            .min()
            .unwrap_or(i64::from(label.top));
        if row_top < i64::from(label.top) + lh / 2 {
            continue;
        }
        let mut best: Option<(usize, i64)> = None;
        for &i in row {
            let cand = &ordered.lines[i];
            if cand.text.trim().is_empty() {
                continue;
            }
            let overlap = x_overlap(label, cand);
            let cand_w = (i64::from(cand.right) - i64::from(cand.left)).max(1);
            let center_diff = (i64::from(cand.left) + i64::from(cand.right) - label_center).abs();
            let degenerate =
                label.left == 0 && label.right == 0 && cand.left == 0 && cand.right == 0;
            let ok = degenerate || overlap > 0 || center_diff <= (label_w + cand_w).max(lh * 3);
            if !ok {
                continue;
            }
            let score = (-overlap).min(center_diff);
            match best {
                Some((_, s)) if s <= score => {}
                _ => best = Some((i, score)),
            }
        }
        if let Some((i, _)) = best {
            return Some((ordered.lines[i].text.trim().to_string(), vec![i]));
        }
    }
    None
}

#[derive(Clone)]
pub(crate) struct LabelValue {
    pub(crate) label_line: usize,
    pub(crate) value_text: String,
    pub(crate) value_lines: Vec<usize>,
}

pub(crate) fn extract_label_candidates(
    ordered: &OrderedLines<'_>,
    label: &str,
    case_insensitive: bool,
) -> Vec<LabelValue> {
    let mut out = Vec::new();
    for &idx in &ordered.order {
        let Some(occurrence) =
            find_label_occurrence(&ordered.lines[idx].text, label, case_insensitive)
        else {
            continue;
        };
        if let Some(inline) = occurrence {
            if !inline.trim().is_empty() {
                out.push(LabelValue {
                    label_line: idx,
                    value_text: inline,
                    value_lines: vec![idx],
                });
                continue;
            }
        }
        if let Some((text, lines)) = same_row_right_text(ordered, idx) {
            out.push(LabelValue {
                label_line: idx,
                value_text: text,
                value_lines: lines,
            });
            continue;
        }
        if let Some((text, lines)) = next_line_below(ordered, idx) {
            out.push(LabelValue {
                label_line: idx,
                value_text: text,
                value_lines: lines,
            });
        }
    }
    out
}

#[derive(Clone)]
pub(crate) struct PairMatch {
    pub(crate) field: PairField,
    pub(crate) label_line: usize,
    pub(crate) value_text: String,
    pub(crate) value_lines: Vec<usize>,
}

fn clean_pair_value(raw: &str) -> String {
    let mut value = raw.trim();
    loop {
        let trimmed = value.trim_end_matches(['>', '›', '→']).trim_end();
        if trimmed.len() == value.len() {
            break;
        }
        value = trimmed;
    }
    value.to_string()
}

fn collect_rule_pairs(ordered: &OrderedLines<'_>, rule: &OcrRule) -> Vec<PairMatch> {
    let ci = rule.locale == RuleLocale::En;
    let mut out = Vec::new();
    for spec in rule.pairs {
        for mut cand in extract_label_candidates(ordered, spec.label, ci) {
            if spec.field == PairField::OrderId {
                extend_order_continuation(ordered, &mut cand);
            }
            let value_text = clean_pair_value(&cand.value_text);
            if value_text.is_empty() {
                continue;
            }
            if matches!(spec.field, PairField::Merchant | PairField::Remark)
                && extract_standalone_amount(&value_text).is_some()
            {
                continue;
            }
            out.push(PairMatch {
                field: spec.field,
                label_line: cand.label_line,
                value_text,
                value_lines: cand.value_lines,
            });
        }
    }
    out
}

fn find_first_line(
    ordered: &OrderedLines<'_>,
    phrase: &str,
    locale: RuleLocale,
    guarded: bool,
) -> Option<usize> {
    ordered
        .order
        .iter()
        .copied()
        .find(|&idx| line_matches_phrase(&ordered.lines[idx].text, phrase, locale, guarded))
}

fn find_all_lines(
    ordered: &OrderedLines<'_>,
    phrase: &str,
    locale: RuleLocale,
    guarded: bool,
) -> Vec<usize> {
    ordered
        .order
        .iter()
        .copied()
        .filter(|&idx| line_matches_phrase(&ordered.lines[idx].text, phrase, locale, guarded))
        .collect()
}

fn line_matches_phrase(text: &str, phrase: &str, locale: RuleLocale, guarded: bool) -> bool {
    match locale {
        RuleLocale::Zh => text.contains(phrase),
        RuleLocale::En => {
            if guarded {
                english_phrase_match(text, phrase)
            } else {
                english_phrase_match_no_guard(text, phrase)
            }
        }
    }
}

fn tokenize_ascii_lower(text: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            cur.push(ch.to_ascii_lowercase());
        } else if !cur.is_empty() {
            tokens.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }
    tokens
}

fn phrase_in_tokens(tokens: &[String], phrase: &[String]) -> bool {
    if phrase.is_empty() || tokens.len() < phrase.len() {
        return false;
    }
    tokens.windows(phrase.len()).any(|window| window == phrase)
}

fn english_phrase_match_no_guard(text: &str, phrase: &str) -> bool {
    let tokens = tokenize_ascii_lower(text);
    let phrase_tokens = tokenize_ascii_lower(phrase);
    phrase_in_tokens(&tokens, &phrase_tokens)
}

fn english_phrase_match(text: &str, phrase: &str) -> bool {
    let tokens = tokenize_ascii_lower(text);
    if tokens
        .iter()
        .any(|t| NEGATION_TOKENS.iter().any(|n| t == n))
    {
        return false;
    }
    let phrase_tokens = tokenize_ascii_lower(phrase);
    phrase_in_tokens(&tokens, &phrase_tokens)
}

pub(crate) fn normalize_fullwidth_ascii(input: &str) -> String {
    input
        .chars()
        .map(|c| match c {
            '\u{FF10}'..='\u{FF19}' => {
                char::from_u32(c as u32 - 0xFF10 + u32::from(b'0')).unwrap_or(c)
            }
            '\u{FF0E}' => '.',
            '\u{FF0C}' => ',',
            '\u{FF0B}' => '+',
            '\u{FF0D}' | '−' | '—' | '–' => '-',
            '\u{FF1A}' => ':',
            '\u{FF05}' => '%',
            _ => c,
        })
        .collect()
}

pub(crate) fn normalize_order_value(raw: &str) -> Option<String> {
    let normalized = normalize_fullwidth_ascii(raw);
    let mut digits = String::new();
    for ch in normalized.chars() {
        if ch.is_whitespace() || ch == '-' {
            continue;
        }
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else {
            return None;
        }
    }
    (digits.len() >= 8).then_some(digits)
}

fn extend_order_continuation(ordered: &OrderedLines<'_>, cand: &mut LabelValue) {
    let Some(&last_idx) = cand.value_lines.last() else {
        return;
    };
    let last_line = &ordered.lines[last_idx];
    let lh = height(last_line);
    let last_row = ordered.row_of[last_idx];
    let Some(pos) = ordered.order.iter().position(|&i| i == last_idx) else {
        return;
    };
    for &next_idx in ordered.order.iter().skip(pos + 1) {
        if ordered.row_of[next_idx] <= last_row {
            continue;
        }
        let next = &ordered.lines[next_idx];
        let trimmed = normalize_fullwidth_ascii(next.text.trim());
        if trimmed.is_empty()
            || !trimmed
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c.is_whitespace() || c == '-')
        {
            break;
        }
        if i64::from(next.top) < i64::from(last_line.bottom) - lh
            || i64::from(next.top) > i64::from(last_line.bottom) + lh * 3
            || (x_overlap(last_line, next) <= 0
                && (i64::from(next.left) + i64::from(next.right)
                    - i64::from(last_line.left)
                    - i64::from(last_line.right))
                .abs()
                    > (i64::from(last_line.right) - i64::from(last_line.left)).max(lh * 3))
        {
            break;
        }
        cand.value_text.push_str(&trimmed);
        cand.value_lines.push(next_idx);
    }
}

fn extract_order_id_with_lines(ordered: &OrderedLines<'_>) -> (Option<String>, Vec<usize>) {
    for labels in [ZH_ORDER_LABELS, EN_ORDER_LABELS] {
        for label in labels {
            let ci = label.is_ascii();
            for mut cand in extract_label_candidates(ordered, label, ci) {
                extend_order_continuation(ordered, &mut cand);
                if let Some(id) = normalize_order_value(&cand.value_text) {
                    let mut lines = vec![cand.label_line];
                    lines.extend(cand.value_lines);
                    return (Some(id), lines);
                }
            }
        }
    }
    (None, Vec::new())
}

/// OCR 专用强单号：只取强标签配对值，规范化后要求纯 ASCII 数字且至少 8 位。
pub fn ocr_order_id(lines: &[OcrLine]) -> Option<String> {
    let ordered = OrderedLines::new(lines);
    extract_order_id_with_lines(&ordered).0
}

/// 拆分金额显式符号并解析为分；返回 `(绝对值分, 显式符号)`，零/多组数字/非法返回 `None`。
pub fn extract_signed_amount(text: &str) -> Option<(i64, Option<AmountSign>)> {
    let normalized = normalize_fullwidth_ascii(text);
    let mut sign: Option<AmountSign> = None;
    let mut saw_plus = false;
    let mut saw_minus = false;
    let mut runs: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut started = false;
    for ch in normalized.chars() {
        if ch.is_ascii_digit() || ch == '.' || ch == ',' {
            started = true;
            cur.push(ch);
        } else {
            if ch == '+' {
                saw_plus = true;
            } else if ch == '-' {
                saw_minus = true;
            }
            if started && !cur.is_empty() {
                runs.push(std::mem::take(&mut cur));
                started = false;
            }
        }
    }
    if !cur.is_empty() {
        runs.push(cur);
    }
    if saw_plus && saw_minus {
        return None;
    }
    if saw_plus {
        sign = Some(AmountSign::Plus);
    } else if saw_minus {
        sign = Some(AmountSign::Minus);
    }
    if runs.len() != 1 {
        return None;
    }
    let raw = runs.into_iter().next()?;
    let cleaned: String = raw.chars().filter(|c| *c != ',').collect();
    if cleaned.is_empty() || cleaned == "." {
        return None;
    }
    let (int_part, frac_part) = match cleaned.split_once('.') {
        Some((i, f)) => {
            if f.contains('.') {
                return None;
            }
            (i, f)
        }
        None => (cleaned.as_str(), ""),
    };
    if (int_part.is_empty() || !int_part.chars().all(|c| c.is_ascii_digit()))
        && !(int_part.is_empty() && !frac_part.is_empty())
    {
        return None;
    }
    if int_part.is_empty() && frac_part.is_empty() {
        return None;
    }
    if !frac_part.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let yuan: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse().ok()?
    };
    let mut chars = frac_part.chars();
    let d1 = chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0) as i64;
    let d2 = chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0) as i64;
    let d3 = chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0) as i64;
    let mut cents = d1 * 10 + d2;
    if d3 >= 5 {
        cents += 1;
    }
    let total = yuan.checked_mul(100)?.checked_add(cents)?;
    if total <= 0 {
        return None;
    }
    Some((total, sign))
}

fn is_standalone_amount_symbol(c: char) -> bool {
    matches!(
        c,
        '¥' | '￥' | '$' | '€' | '£' | '₩' | '฿' | '₹' | '₽' | '₺'
    )
}

/// 解析独立/无标签金额行：整行只能是可选符号/货币符号 + 数字 + 恰好两位小数 + 可选 `元`，
/// 可带千分位；日期、订单号、商品说明等含其他字符的行一律拒绝。
pub(crate) fn extract_standalone_amount(text: &str) -> Option<(i64, Option<AmountSign>)> {
    let normalized = normalize_fullwidth_ascii(text);
    let mut s = normalized.trim();
    if s.is_empty() {
        return None;
    }
    let mut sign: Option<AmountSign> = None;
    let mut saw_symbol = false;
    loop {
        s = s.trim_start();
        if sign.is_none() {
            if let Some(rest) = s.strip_prefix('-') {
                sign = Some(AmountSign::Minus);
                s = rest;
                continue;
            }
            if let Some(rest) = s.strip_prefix('+') {
                sign = Some(AmountSign::Plus);
                s = rest;
                continue;
            }
        }
        if !saw_symbol {
            if let Some(first) = s.chars().next() {
                if is_standalone_amount_symbol(first) {
                    saw_symbol = true;
                    s = &s[first.len_utf8()..];
                    continue;
                }
            }
        }
        break;
    }
    let mut body = s.trim_end();
    if let Some(rest) = body.strip_suffix('元') {
        body = rest.trim_end();
    } else if !saw_symbol {
        if let Some(last) = body.chars().last() {
            if is_standalone_amount_symbol(last) {
                body = &body[..body.len() - last.len_utf8()];
                body = body.trim_end();
            }
        }
    }
    let body = body.trim();
    if body.is_empty() {
        return None;
    }
    let (int_part, frac_part) = body.split_once('.')?;
    if int_part.is_empty()
        || frac_part.chars().count() != 2
        || !frac_part.chars().all(|c| c.is_ascii_digit())
    {
        return None;
    }
    if int_part.contains(',') {
        let mut groups = int_part.split(',');
        let first = groups.next()?;
        if first.is_empty() || first.len() > 3 || !first.chars().all(|c| c.is_ascii_digit()) {
            return None;
        }
        for group in groups {
            if group.len() != 3 || !group.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
        }
    } else if !int_part.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    extract_signed_amount(&normalized)
}

pub(crate) fn resolve_direction_rule(
    ordered: &OrderedLines<'_>,
    rule: &DirectionRule,
    explicit_sign: Option<AmountSign>,
    excluded: &[bool],
) -> Result<(BillKind, Vec<usize>), OcrParseError> {
    let locale = if rule.english {
        RuleLocale::En
    } else {
        RuleLocale::Zh
    };
    let mut expense_strong = false;
    let mut expense_generic = false;
    let mut income = false;
    let mut lines_hit = Vec::new();
    for &idx in &ordered.order {
        if excluded.get(idx).copied().unwrap_or(false) {
            continue;
        }
        let text = &ordered.lines[idx].text;
        let mut line_hit = false;
        for anchor in rule.expense_anchors {
            if line_matches_phrase(text, anchor, locale, true) {
                if GENERIC_EXPENSE_ANCHORS.contains(anchor) {
                    expense_generic = true;
                } else {
                    expense_strong = true;
                }
                line_hit = true;
            }
        }
        for anchor in rule.income_anchors {
            if line_matches_phrase(text, anchor, locale, true) {
                income = true;
                line_hit = true;
            }
        }
        if line_hit {
            lines_hit.push(idx);
        }
    }
    let kind = match explicit_sign {
        Some(AmountSign::Minus) => {
            if rule.english && income {
                return Err(OcrParseError::DirectionAmbiguous);
            }
            BillKind::Expense
        }
        Some(AmountSign::Plus) => {
            if rule.english && expense_strong {
                return Err(OcrParseError::DirectionAmbiguous);
            }
            BillKind::Income
        }
        None => {
            if expense_strong && income {
                return Err(OcrParseError::DirectionAmbiguous);
            }
            if expense_strong {
                BillKind::Expense
            } else if income {
                BillKind::Income
            } else if expense_generic {
                BillKind::Expense
            } else {
                return Err(OcrParseError::DirectionAmbiguous);
            }
        }
    };
    Ok((kind, lines_hit))
}

/// 纯函数方向判定：符号优先；无符号时恰有一类方向锚点命中。
pub fn resolve_direction(
    rule: &DirectionRule,
    explicit_sign: Option<AmountSign>,
    lines: &[OcrLine],
) -> Result<BillKind, OcrParseError> {
    let ordered = OrderedLines::new(lines);
    let excluded = vec![false; lines.len()];
    resolve_direction_rule(&ordered, rule, explicit_sign, &excluded).map(|(k, _)| k)
}

fn normalize_line_for_signature(text: &str) -> String {
    let mut out = String::new();
    let mut in_space = false;
    for ch in text.trim().chars() {
        if ch.is_whitespace() {
            if !in_space && !out.is_empty() {
                out.push(' ');
            }
            in_space = true;
        } else {
            out.push(ch);
            in_space = false;
        }
    }
    out.trim().to_string()
}

fn is_top_clock_text(text: &str) -> bool {
    let normalized = normalize_fullwidth_ascii(text);
    let t = normalized.trim();
    if t.is_empty() {
        return false;
    }
    let Some((left, right)) = t.split_once(':') else {
        return false;
    };
    let left_ok = (1..=2).contains(&left.chars().count())
        && (left.chars().all(|c| c.is_ascii_digit()) || left == "--");
    let right_ok =
        right.chars().count() == 2 && (right.chars().all(|c| c.is_ascii_digit()) || right == "--");
    left_ok && right_ok
}

fn fnv1a64(s: &str) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in s.as_bytes() {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// 同屏去重签名：对全部归一化内容行按阅读序拼接后做 FNV；仅排除顶栏纯时钟行。
///
/// 不调用 `common::dedup_identity`（其 20 字符截断会丢长商户/时间/单号行）。
pub fn ocr_page_signature(lines: &[OcrLine]) -> String {
    let ordered = OrderedLines::new(lines);
    let mut clock_rows: Vec<bool> = Vec::with_capacity(ordered.rows.len());
    for row in &ordered.rows {
        let non_empty: Vec<&OcrLine> = row
            .iter()
            .map(|&i| &ordered.lines[i])
            .filter(|l| !l.text.trim().is_empty())
            .collect();
        clock_rows
            .push(!non_empty.is_empty() && non_empty.iter().all(|l| is_top_clock_text(&l.text)));
    }
    let first_content_row = clock_rows.iter().position(|is_clock| !*is_clock);
    let mut parts = Vec::new();
    for (r, row) in ordered.rows.iter().enumerate() {
        if first_content_row.is_some_and(|first| r < first) && clock_rows[r] {
            continue;
        }
        for &i in row {
            let norm = normalize_line_for_signature(&ordered.lines[i].text);
            if !norm.is_empty() {
                parts.push(norm);
            }
        }
    }
    format!("{:016x}", fnv1a64(&parts.join("\n")))
}

pub(crate) fn is_list_page(lines: &[OcrLine]) -> bool {
    let mut list_anchor = false;
    let mut amount_lines = 0usize;
    for line in lines {
        let text = normalize_fullwidth_ascii(&line.text);
        if text.contains("账单列表")
            || text.contains("全部账单")
            || text.contains("筛选")
            || text.contains("本月账单")
            || text.contains("搜索")
        {
            list_anchor = true;
        }
        let tokens = tokenize_ascii_lower(&text);
        if tokens.iter().any(|t| t == "transactions" || t == "filter") {
            list_anchor = true;
        }
        let trimmed = text.trim();
        let has_digit = trimmed.chars().any(|c| c.is_ascii_digit());
        let has_sign = trimmed.starts_with(['-', '+', '−', '－', '＋']);
        let has_currency_symbol = trimmed.chars().any(|c| {
            matches!(
                c,
                '$' | '¥' | '￥' | '€' | '£' | '₩' | '฿' | '₹' | '₽' | '₺' | '円'
            )
        });
        if has_digit && (has_sign || has_currency_symbol) {
            amount_lines += 1;
        }
    }
    list_anchor && amount_lines >= 2
}

struct RuleMatch<'a> {
    rule: &'a OcrRule,
    version_unknown: bool,
    all_lines: Vec<usize>,
    status_lines: Vec<usize>,
}

fn wechat_bill_detail_missing_title_lines(ordered: &OrderedLines<'_>) -> Option<Vec<usize>> {
    let mut hits = Vec::new();
    let mut has_transaction_anchor = false;
    for anchor in WECHAT_DETAIL_FALLBACK_ANCHORS {
        if let Some(idx) = find_first_line(ordered, anchor, RuleLocale::Zh, false) {
            if !hits.contains(&idx) {
                hits.push(idx);
            }
            if WECHAT_TRANSACTION_ANCHORS.contains(anchor) {
                has_transaction_anchor = true;
            }
        }
    }
    if hits.len() >= 3 && has_transaction_anchor {
        return Some(hits);
    }
    // fail-closed 弱兜底：成功方向锚点 + 商户/商品锚点 + 时间/单号锚点；
    // 金额仍由 parse_ocr 的唯一候选与独立金额上下文约束。
    let success = WECHAT_WEAK_SUCCESS_ANCHORS
        .iter()
        .find_map(|anchor| find_first_line(ordered, anchor, RuleLocale::Zh, false))?;
    let party = WECHAT_WEAK_PARTY_ANCHORS
        .iter()
        .find_map(|anchor| find_first_line(ordered, anchor, RuleLocale::Zh, false))?;
    let transaction = WECHAT_TRANSACTION_ANCHORS
        .iter()
        .find_map(|anchor| find_first_line(ordered, anchor, RuleLocale::Zh, false))?;
    let mut weak = vec![success];
    for idx in [party, transaction] {
        if !weak.contains(&idx) {
            weak.push(idx);
        }
    }
    Some(weak)
}

fn wechat_merchant_transfer_detail_lines(ordered: &OrderedLines<'_>) -> Option<Vec<usize>> {
    let mut hits = Vec::new();
    let mut has_core = false;
    for anchor in WECHAT_MERCHANT_TRANSFER_DETAIL_ANCHORS {
        if let Some(idx) = find_first_line(ordered, anchor, RuleLocale::Zh, false) {
            if !hits.contains(&idx) {
                hits.push(idx);
            }
            if WECHAT_MERCHANT_TRANSFER_CORE_ANCHORS.contains(anchor) {
                has_core = true;
            }
        }
    }
    (hits.len() >= 2 && has_core).then_some(hits)
}

fn match_rule<'a>(
    input: &OcrInput<'_>,
    ordered: &OrderedLines<'_>,
    rules: &'a [OcrRule],
    ignore_version: bool,
) -> Result<RuleMatch<'a>, OcrParseError> {
    let candidates: Vec<&OcrRule> = rules
        .iter()
        .filter(|r| r.packages.contains(&input.package))
        .collect();
    if candidates.is_empty() {
        return Err(OcrParseError::UnsupportedPackage);
    }
    let mut saw_failed = false;
    let mut saw_version_mismatch = false;
    for rule in candidates {
        let mut matched_lines = Vec::new();
        let mut all_ok = true;
        for phrase in rule.all_text {
            match find_first_line(ordered, phrase, rule.locale, false) {
                Some(idx) => matched_lines.push(idx),
                None => {
                    all_ok = false;
                    break;
                }
            }
        }
        let mut status_lines = Vec::new();
        if all_ok && !rule.status_any.is_empty() {
            let mut any = false;
            for phrase in rule.status_any {
                let hits = find_all_lines(ordered, phrase, rule.locale, true);
                if !hits.is_empty() {
                    any = true;
                    status_lines.extend(hits);
                }
            }
            if !any {
                continue;
            }
        }
        if !all_ok {
            if rule.id != "wechat.ocr.bill_detail" {
                continue;
            }
            match wechat_bill_detail_missing_title_lines(ordered) {
                Some(lines) => matched_lines = lines,
                None => continue,
            }
        }
        if rule.id == "wechat.ocr.merchant_transfer" {
            if rule
                .none_text
                .iter()
                .any(|phrase| find_first_line(ordered, phrase, rule.locale, false).is_some())
            {
                saw_failed = true;
                continue;
            }
            match wechat_merchant_transfer_detail_lines(ordered) {
                Some(lines) => {
                    for idx in lines {
                        if !matched_lines.contains(&idx) {
                            matched_lines.push(idx);
                        }
                    }
                }
                None => continue,
            }
        }
        let none_hit = rule
            .none_text
            .iter()
            .any(|phrase| find_first_line(ordered, phrase, rule.locale, false).is_some());
        if none_hit {
            saw_failed = true;
            continue;
        }
        if let Some(prefix) = rule.version_prefix {
            if ignore_version {
                return Ok(RuleMatch {
                    rule,
                    version_unknown: false,
                    all_lines: matched_lines,
                    status_lines,
                });
            }
            let version = input
                .version
                .name
                .map(crate::ascii_trim_v1)
                .filter(|value| !value.is_empty());
            let Some(version) = version else {
                return Ok(RuleMatch {
                    rule,
                    version_unknown: true,
                    all_lines: matched_lines,
                    status_lines,
                });
            };
            if !version.starts_with(prefix) {
                saw_version_mismatch = true;
                continue;
            }
            return Ok(RuleMatch {
                rule,
                version_unknown: false,
                all_lines: matched_lines,
                status_lines,
            });
        }
        return Ok(RuleMatch {
            rule,
            version_unknown: false,
            all_lines: matched_lines,
            status_lines,
        });
    }
    if saw_failed {
        return Err(OcrParseError::FailedPage);
    }
    if saw_version_mismatch {
        return Err(OcrParseError::VersionMismatch);
    }
    Err(OcrParseError::NoRule)
}

fn chinese_time_lines(ordered: &OrderedLines<'_>) -> Vec<usize> {
    let mut lines = Vec::new();
    for (pos, &idx) in ordered.order.iter().enumerate() {
        let text = ordered.lines[idx].text.trim();
        for label in ZH_TIME_LABELS {
            let rest = if text == *label {
                Some("")
            } else if let Some(after) = text.strip_prefix(label) {
                let starts_value = after.is_empty()
                    || after.starts_with([':', '：', ' ', '\u{3000}', '\t'])
                    || after.starts_with(|c: char| c.is_ascii_digit());
                starts_value.then_some(after)
            } else {
                None
            };
            let Some(rest) = rest else { continue };
            lines.push(idx);
            if rest
                .trim_matches([':', '：', ' ', '\u{3000}', '\t'])
                .is_empty()
            {
                if let Some(&next_idx) = ordered.order[..]
                    .iter()
                    .skip(pos + 1)
                    .find(|&&ni| !ordered.lines[ni].text.trim().is_empty())
                {
                    lines.push(next_idx);
                }
            }
            break;
        }
    }
    lines
}

fn parse_uint_chars(chars: &[char], idx: &mut usize, min: usize, max: usize) -> Option<i64> {
    let start = *idx;
    let mut value: i64 = 0;
    while *idx < chars.len() && chars[*idx].is_ascii_digit() && *idx - start < max {
        value = value
            .checked_mul(10)?
            .checked_add(i64::from((chars[*idx] as u32).checked_sub(u32::from('0'))?))?;
        *idx += 1;
    }
    (*idx - start >= min).then_some(value)
}

fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = year - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn parse_local_datetime_numeric(raw: &str, utc_offset_ms: i64) -> Option<i64> {
    let normalized = normalize_fullwidth_ascii(raw);
    let chars: Vec<char> = normalized.trim().chars().collect();
    let mut i = 0usize;
    let year = parse_uint_chars(&chars, &mut i, 4, 4)?;
    if !(1900..=2100).contains(&year) {
        return None;
    }
    let sep = *chars.get(i)?;
    if sep != '-' && sep != '/' {
        return None;
    }
    i += 1;
    let month = parse_uint_chars(&chars, &mut i, 1, 2)?;
    if chars.get(i) != Some(&sep) {
        return None;
    }
    i += 1;
    let day = parse_uint_chars(&chars, &mut i, 1, 2)?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    while matches!(
        chars.get(i),
        Some(' ') | Some('\u{3000}') | Some('\t') | Some('T')
    ) {
        i += 1;
    }
    // 英文模板要求页面时间包含日期与时分（秒可选）；只有日期不按 00:00 兜底。
    if i >= chars.len() {
        return None;
    }
    let hour = parse_uint_chars(&chars, &mut i, 1, 2)?;
    if chars.get(i) != Some(&':') {
        return None;
    }
    i += 1;
    let minute = parse_uint_chars(&chars, &mut i, 2, 2)?;
    let second = if chars.get(i) == Some(&':') {
        i += 1;
        parse_uint_chars(&chars, &mut i, 2, 2)?
    } else {
        0
    };
    if hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    finish_local_ms(
        year,
        month,
        day,
        hour,
        minute,
        second,
        utc_offset_ms,
        &chars[i..],
    )
}

fn finish_local_ms(
    year: i64,
    month: i64,
    day: i64,
    hour: i64,
    minute: i64,
    second: i64,
    utc_offset_ms: i64,
    trailing: &[char],
) -> Option<i64> {
    if trailing.iter().any(|c| !c.is_whitespace()) {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let local_ms = days
        .checked_mul(86_400_000)?
        .checked_add((hour * 3600 + minute * 60 + second).checked_mul(1000)?)?;
    local_ms.checked_sub(utc_offset_ms)
}

fn english_time_ms(ordered: &OrderedLines<'_>, utc_offset_ms: i64) -> Option<(i64, Vec<usize>)> {
    for label in EN_TIME_LABELS {
        let cands = extract_label_candidates(ordered, label, true);
        let Some(cand) = cands.into_iter().next() else {
            continue;
        };
        if let Some(ms) = parse_local_datetime_numeric(&cand.value_text, utc_offset_ms) {
            let mut lines = vec![cand.label_line];
            lines.extend(cand.value_lines);
            return Some((ms, lines));
        }
    }
    None
}

fn extract_time(
    ordered: &OrderedLines<'_>,
    rule: &OcrRule,
    utc_offset_ms: i64,
) -> Option<(i64, Vec<usize>)> {
    match rule.locale {
        RuleLocale::Zh => {
            let texts = ordered.ordered_texts();
            let ms = crate::common::page_time_ms(&texts, utc_offset_ms)?;
            Some((ms, chinese_time_lines(ordered)))
        }
        RuleLocale::En => english_time_ms(ordered, utc_offset_ms),
    }
}

pub(crate) fn build_generic_excluded(ordered: &OrderedLines<'_>) -> Vec<bool> {
    let n = ordered.lines.len();
    let mut excluded = vec![false; n];
    for label in NON_CURRENCY_LABELS {
        let ci = label.is_ascii();
        for &idx in &ordered.order {
            if excluded[idx] {
                continue;
            }
            let Some(occurrence) = find_label_occurrence(&ordered.lines[idx].text, label, ci)
            else {
                continue;
            };
            excluded[idx] = true;
            if occurrence.is_none() {
                if let Some((_, lines)) = same_row_right_text(ordered, idx) {
                    for l in lines {
                        excluded[l] = true;
                    }
                } else if let Some((_, lines)) = next_line_below(ordered, idx) {
                    for l in lines {
                        excluded[l] = true;
                    }
                }
            }
        }
    }
    excluded
}

pub(crate) fn build_currency_context(
    ordered: &OrderedLines<'_>,
    rule_pairs: Option<&[PairMatch]>,
    excluded: &[bool],
) -> Vec<bool> {
    let n = ordered.lines.len();
    let mut seed = vec![false; n];
    let mut label_or_value = vec![false; n];
    if let Some(pairs) = rule_pairs {
        for m in pairs {
            if m.field == PairField::Amount {
                label_or_value[m.label_line] = true;
                for &vi in &m.value_lines {
                    if vi < n {
                        label_or_value[vi] = true;
                    }
                }
            }
        }
    }
    let mut amount_like = vec![false; n];
    for (idx, line) in ordered.lines.iter().enumerate() {
        if excluded.get(idx).copied().unwrap_or(false) {
            continue;
        }
        let normalized = normalize_fullwidth_ascii(&line.text);
        if normalized.chars().any(|c| c.is_ascii_digit()) {
            amount_like[idx] = true;
        }
    }
    let mut context = vec![false; n];
    for label in CURRENCY_LABELS {
        let ci = label.is_ascii();
        for cand in extract_label_candidates(ordered, label, ci) {
            if !excluded.get(cand.label_line).copied().unwrap_or(false) {
                context[cand.label_line] = true;
            }
            for vi in cand.value_lines {
                if !excluded.get(vi).copied().unwrap_or(false) {
                    context[vi] = true;
                }
            }
        }
    }
    for idx in 0..n {
        if !excluded.get(idx).copied().unwrap_or(false)
            && (amount_like[idx] || label_or_value[idx] || context[idx])
        {
            seed[idx] = true;
        }
    }
    let any_amount_like = amount_like.iter().any(|b| *b);
    let row_seed: Vec<bool> = ordered
        .rows
        .iter()
        .map(|row| {
            row.iter()
                .any(|&i| !excluded.get(i).copied().unwrap_or(false) && seed[i])
        })
        .collect();
    for (r, row) in ordered.rows.iter().enumerate() {
        if !row_seed[r] {
            continue;
        }
        for &i in row {
            if !excluded.get(i).copied().unwrap_or(false)
                && ordered.lines[i].text.trim().chars().count() <= 40
            {
                context[i] = true;
            }
        }
        for dr in [-1i32, 1i32] {
            let nr = r as i32 + dr;
            if nr < 0 || nr as usize >= ordered.rows.len() {
                continue;
            }
            for &i in &ordered.rows[nr as usize] {
                let short = ordered.lines[i].text.trim().chars().count() <= 24;
                if !excluded.get(i).copied().unwrap_or(false) && short {
                    context[i] = true;
                }
            }
        }
    }
    if !any_amount_like {
        for (idx, line) in ordered.lines.iter().enumerate() {
            if !excluded.get(idx).copied().unwrap_or(false)
                && line.text.trim().chars().count() <= 32
            {
                context[idx] = true;
            }
        }
    }
    context
}

fn add_currency(explicit: &mut Vec<&'static str>, iso: &'static str) {
    if !explicit.contains(&iso) {
        explicit.push(iso);
    }
}

fn dollar_prefix_iso(chars: &[char], i: usize) -> Option<&'static str> {
    if i >= 2 {
        let a = chars[i - 2].to_ascii_uppercase();
        let b = chars[i - 1].to_ascii_uppercase();
        let boundary = i < 3 || !chars[i - 3].is_ascii_alphanumeric();
        if boundary {
            match (a, b) {
                ('U', 'S') => return Some("USD"),
                ('H', 'K') => return Some("HKD"),
                ('N', 'T') => return Some("TWD"),
                ('A', 'U') => return Some("AUD"),
                ('C', 'A') => return Some("CAD"),
                ('S', 'G') => return Some("SGD"),
                _ => {}
            }
        }
    }
    if i >= 1 {
        let b = chars[i - 1].to_ascii_uppercase();
        let boundary = i < 2 || !chars[i - 2].is_ascii_alphanumeric();
        if boundary {
            match b {
                'A' => return Some("AUD"),
                'C' => return Some("CAD"),
                'S' => return Some("SGD"),
                _ => {}
            }
        }
    }
    None
}

fn scan_symbols(text: &str, explicit: &mut Vec<&'static str>, bare_dollar: &mut bool) {
    let chars: Vec<char> = text.chars().collect();
    for i in 0..chars.len() {
        match chars[i] {
            '$' => match dollar_prefix_iso(&chars, i) {
                Some(iso) => add_currency(explicit, iso),
                None => *bare_dollar = true,
            },
            '€' => add_currency(explicit, "EUR"),
            '£' => add_currency(explicit, "GBP"),
            '円' => add_currency(explicit, "JPY"),
            '₩' => add_currency(explicit, "KRW"),
            '฿' => add_currency(explicit, "THB"),
            '₹' => add_currency(explicit, "INR"),
            '₽' => add_currency(explicit, "RUB"),
            '₺' => add_currency(explicit, "TRY"),
            _ => {}
        }
    }
}

fn scan_iso_tokens(text: &str, explicit: &mut Vec<&'static str>) {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() < 3 {
        return;
    }
    for i in 0..=chars.len() - 3 {
        let (a, b, c) = (chars[i], chars[i + 1], chars[i + 2]);
        if !(a.is_ascii_uppercase() && b.is_ascii_uppercase() && c.is_ascii_uppercase()) {
            continue;
        }
        // 词边界只看 ASCII 字母：数字相邻（USD12.34、12USD）仍是独立币种标记。
        let before_ok = i == 0 || !chars[i - 1].is_ascii_alphabetic();
        let after_ok = i + 3 >= chars.len() || !chars[i + 3].is_ascii_alphabetic();
        if !before_ok || !after_ok {
            continue;
        }
        if a == 'R' && b == 'M' && c == 'B' {
            add_currency(explicit, "CNY");
            continue;
        }
        let token: String = chars[i..i + 3].iter().collect();
        if let Some(iso) = iso_by_code(&token) {
            add_currency(explicit, iso);
        }
    }
}

fn scan_rm(text: &str, explicit: &mut Vec<&'static str>) {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() < 2 {
        return;
    }
    for i in 0..chars.len() - 1 {
        if chars[i] == 'R' && chars[i + 1] == 'M' {
            let before_ok = i == 0 || !chars[i - 1].is_ascii_alphabetic();
            let after_ok = i + 2 >= chars.len() || !chars[i + 2].is_ascii_alphabetic();
            if before_ok && after_ok {
                add_currency(explicit, "MYR");
            }
        }
    }
}

fn scan_latin_words(text: &str, explicit: &mut Vec<&'static str>) {
    let tokens = tokenize_ascii_lower(text);
    for (phrase, iso) in LATIN_CURRENCY_WORDS {
        let phrase_tokens: Vec<String> = phrase.iter().map(|s| (*s).to_string()).collect();
        if phrase_in_tokens(&tokens, &phrase_tokens) {
            add_currency(explicit, iso);
        }
    }
}

fn scan_chinese_words(text: &str, explicit: &mut Vec<&'static str>, ambiguous_word: &mut bool) {
    if ZH_AMBIGUOUS_WORDS.iter().any(|w| text.contains(w)) {
        *ambiguous_word = true;
    }
    for (word, iso) in ZH_CURRENCY_WORDS {
        if text.contains(word) {
            add_currency(explicit, iso);
        }
    }
}

pub(crate) fn classify_currency_internal(
    ordered: &OrderedLines<'_>,
    rule_pairs: Option<&[PairMatch]>,
    template: Option<&'static str>,
) -> Result<String, OcrParseError> {
    let n = ordered.lines.len();
    let mut excluded = build_generic_excluded(ordered);
    if let Some(pairs) = rule_pairs {
        for m in pairs {
            if m.field != PairField::Amount {
                if m.label_line < n {
                    excluded[m.label_line] = true;
                }
                for &vi in &m.value_lines {
                    if vi < n {
                        excluded[vi] = true;
                    }
                }
            }
        }
    }
    let context = build_currency_context(ordered, rule_pairs, &excluded);
    let mut explicit: Vec<&'static str> = Vec::new();
    let mut bare_dollar = false;
    let mut ambiguous_word = false;
    for (idx, line) in ordered.lines.iter().enumerate() {
        if excluded.get(idx).copied().unwrap_or(false) {
            continue;
        }
        let text = &line.text;
        scan_symbols(text, &mut explicit, &mut bare_dollar);
        scan_iso_tokens(text, &mut explicit);
        scan_rm(text, &mut explicit);
        scan_latin_words(text, &mut explicit);
        if context.get(idx).copied().unwrap_or(false) {
            scan_chinese_words(text, &mut explicit, &mut ambiguous_word);
        }
    }
    if bare_dollar || ambiguous_word {
        return Err(OcrParseError::CurrencyAmbiguous);
    }
    if explicit.len() > 1 {
        return Err(OcrParseError::CurrencyAmbiguous);
    }
    if let Some(iso) = explicit.first().copied() {
        return Ok(iso.to_string());
    }
    match template {
        Some(code) => match iso_by_code(code) {
            Some(iso) => Ok(iso.to_string()),
            None => Err(OcrParseError::CurrencyAmbiguous),
        },
        None => Err(OcrParseError::CurrencyAmbiguous),
    }
}

/// 币种分类器：规则模板 + 页面显式标记 → 规范大写 ISO-4217 代码。
pub fn classify_currency(
    lines: &[OcrLine],
    rule_currency: Option<&'static str>,
) -> Result<String, OcrParseError> {
    let ordered = OrderedLines::new(lines);
    classify_currency_internal(&ordered, None, rule_currency)
}

/// [`CurrencyRule`] 包装入口（与 v1 JSON `currency.template` 同形）。
pub fn classify_currency_rule(
    lines: &[OcrLine],
    rule: CurrencyRule,
) -> Result<String, OcrParseError> {
    classify_currency(lines, rule.template)
}

fn rule_source(id: &'static str) -> String {
    let mut parts = id.split('.');
    let app = parts.next().unwrap_or("ocr");
    let rest: Vec<&str> = parts.collect();
    if rest.is_empty() {
        format!("auto:{app}")
    } else {
        format!("auto:{app}:{}", rest.join("_"))
    }
}

pub(crate) const STANDALONE_AMOUNT_CONTEXT_ANCHORS: &[&str] = &[
    "账单详情",
    "商家转账",
    "支付时间",
    "交易时间",
    "付款时间",
    "下单时间",
    "转账时间",
    "付款方式",
    "支付方式",
    "收款方式",
    "商品说明",
    "当前状态",
    "商户名称",
    "商户全称",
    "付款商家",
    "收款方",
    "转账金额",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "付款备注",
];

fn has_standalone_amount_context(ordered: &OrderedLines<'_>) -> bool {
    ordered.lines.iter().any(|line| {
        STANDALONE_AMOUNT_CONTEXT_ANCHORS
            .iter()
            .any(|anchor| line.text.contains(anchor))
    })
}

fn first_field_value(pairs: &[PairMatch], field: PairField) -> Option<String> {
    pairs
        .iter()
        .find(|m| m.field == field && !m.value_text.trim().is_empty())
        .map(|m| m.value_text.trim().to_string())
}

fn merge_merchant_remark_note(merchant: Option<&str>, remark: Option<&str>) -> String {
    let merchant = merchant.map(str::trim).filter(|s| !s.is_empty());
    let remark = remark.map(str::trim).filter(|s| !s.is_empty());
    match (merchant, remark) {
        (Some(m), Some(r)) if m != r => format!("{m} · {r}"),
        (Some(m), _) => m.to_string(),
        (None, Some(r)) => r.to_string(),
        (None, None) => String::new(),
    }
}

fn scene_for_ocr_rule(rule_id: &str) -> crate::catalog::SceneId {
    use crate::catalog::SceneId;
    match rule_id {
        "wechat.ocr.pay_detail" | "wechat.ocr.pay_detail_en" => SceneId::WechatPaySuccess,
        "wechat.ocr.receive_detail_en" => SceneId::WechatReceive,
        "wechat.ocr.bill_detail" => SceneId::WechatBillDetail,
        "wechat.ocr.merchant_transfer" => SceneId::WechatMerchantTransfer,
        "alipay.ocr.bill_detail" => SceneId::AlipayOcrDetail,
        _ => SceneId::Unknown,
    }
}

pub(crate) fn spec_matches_pkg(spec: &str, pkg: &str) -> bool {
    if spec.ends_with('.') {
        pkg.starts_with(spec)
    } else {
        pkg == spec
    }
}

/// OCR 解析入口（纯函数）：返回草稿、规范币种与非终态 notes。
pub fn parse_ocr(input: &OcrInput<'_>) -> OcrOutcome {
    parse_ocr_candidates_with_overrides(
        input,
        &OcrCandidates::builtin_only(),
        &crate::overrides::Overrides::empty(),
    )
}

/// 带用户覆盖的 OCR 解析（无订阅薄封装，ADR-0082）。
pub fn parse_ocr_with_overrides(
    input: &OcrInput<'_>,
    overrides: &crate::overrides::Overrides,
) -> OcrOutcome {
    parse_ocr_candidates_with_overrides(input, &OcrCandidates::builtin_only(), overrides)
}

/// OCR 解析伴随诊断（不改 `OcrParsed` 公共结构，ADR-0103）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OcrEvalDiag {
    /// 命中规则 id（内置静态 id 或订阅动态 id）。
    pub rule_id: Option<String>,
    /// 参与行最低置信度（0..=1000，无参与行则 1000）。
    pub min_conf_permille: i32,
    /// 是否低置信度（`min_conf_permille < 600`，仅写诊断不拒绝）。
    pub low_confidence: bool,
    /// 是否触发三级预算超限（仅诊断）。
    pub budget_exceeded: bool,
    /// 内部原因码（仅诊断，不改变 `OcrParseError`）。
    pub reason: Option<String>,
}

/// OCR 候选解析完整结果（原样 `OcrParsed` + 伴随诊断）。
#[derive(Debug)]
pub struct OcrParsedWithDiag {
    /// 未修改的既有公共结构。
    pub parsed: OcrParsed,
    /// 伴随诊断记录。
    pub diag: OcrEvalDiag,
}

/// OCR 事件级内部诊断（供库内 `v2::simulate_parity` 检查 13 变体聚合原因码、预算与 `stop` 语义）。
#[cfg_attr(not(test), allow(dead_code))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2OcrEventMeta {
    pub(crate) outcome: &'static str,
    pub(crate) matched_pack_id: Option<String>,
    pub(crate) matched_rule_id: Option<String>,
    pub(crate) scene_id: Option<String>,
    pub(crate) blocked: Option<crate::RuleBlock>,
    pub(crate) version_unknown: bool,
    pub(crate) min_conf_permille: i32,
    pub(crate) low_confidence: bool,
    pub(crate) ocr_error: Option<OcrParseError>,
    pub(crate) reason_code: Option<crate::v2::ReasonCode>,
    pub(crate) reason_text: Option<String>,
    pub(crate) budget_exceeded: bool,
}

pub(crate) fn eval_ocr_candidates_internal(
    input: &OcrInput<'_>,
    candidates: &OcrCandidates<'_>,
    overrides: &crate::overrides::Overrides,
) -> (Result<OcrParsedWithDiag, OcrParseError>, V2OcrEventMeta) {
    if input.lines.iter().all(|l| l.text.trim().is_empty()) {
        return (
            Err(OcrParseError::NoText),
            V2OcrEventMeta {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                blocked: None,
                version_unknown: false,
                min_conf_permille: 1000,
                low_confidence: false,
                ocr_error: Some(OcrParseError::NoText),
                reason_code: Some(crate::v2::ReasonCode::NoText),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }
    let builtin_supports = candidates
        .builtin
        .iter()
        .any(|r| r.packages.contains(&input.package));
    let sub_supports = candidates.subscriptions.iter().any(|pack| {
        pack.apps.iter().any(|app| {
            app.package_names
                .iter()
                .any(|spec| spec_matches_pkg(spec, input.package))
        })
    });
    if !builtin_supports && !sub_supports {
        return (
            Err(OcrParseError::UnsupportedPackage),
            V2OcrEventMeta {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                blocked: None,
                version_unknown: false,
                min_conf_permille: 1000,
                low_confidence: false,
                ocr_error: Some(OcrParseError::UnsupportedPackage),
                reason_code: Some(crate::v2::ReasonCode::UnsupportedPackage),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }
    if is_list_page(input.lines) {
        return (
            Err(OcrParseError::ListPage),
            V2OcrEventMeta {
                outcome: "no_match",
                matched_pack_id: None,
                matched_rule_id: None,
                scene_id: None,
                blocked: None,
                version_unknown: false,
                min_conf_permille: 1000,
                low_confidence: false,
                ocr_error: Some(OcrParseError::ListPage),
                reason_code: Some(crate::v2::ReasonCode::ListPage),
                reason_text: None,
                budget_exceeded: false,
            },
        );
    }

    // 每事件严格创建唯一三级 Budget（ADR-0103）。
    let mut budget = crate::v2::Budget::new_event();
    let mut error_slot: Option<(OcrParseError, crate::v2::ReasonCode)> = None;
    let mut first_generic_code: Option<crate::v2::ReasonCode> = None;
    let mut first_generic_text: Option<String> = None;
    let mut event_budget_exhausted = false;

    for pack in crate::source_priority::ordered_packs(
        candidates.subscriptions,
        candidates.preferred_pack_id,
        input.package,
    ) {
        if let Some(v2_pack) = pack.v2.as_deref() {
            if !crate::v1rules::has_applicable_v2_rule(
                v2_pack,
                input.package,
                crate::catalog::RuleMode::Ocr,
            ) {
                continue;
            }
            budget.begin_pack();
            let (v2_out, trace) =
                crate::v2::eval_ocr_with_trace(v2_pack, input, overrides, &mut budget);
            match v2_out {
                crate::v2::V2OcrEvalOutcome::Matched(r) => {
                    if !overrides.scene_enabled(input.package, r.scene_id.as_str()) {
                        return (
                            Err(OcrParseError::SceneDisabled),
                            V2OcrEventMeta {
                                outcome: "blocked",
                                matched_pack_id: Some(v2_pack.id.clone()),
                                matched_rule_id: Some(r.rule_id),
                                scene_id: Some(r.scene_id.as_str().to_string()),
                                blocked: Some(crate::RuleBlock::SceneDisabled),
                                version_unknown: r.version_unknown,
                                min_conf_permille: r.min_conf_permille,
                                low_confidence: r.low_confidence,
                                ocr_error: Some(OcrParseError::SceneDisabled),
                                reason_code: Some(crate::v2::ReasonCode::SceneDisabled),
                                reason_text: None,
                                budget_exceeded: budget.exceeded_any,
                            },
                        );
                    }
                    if !overrides.mode_enabled(
                        input.package,
                        r.scene_id.as_str(),
                        crate::catalog::RuleMode::Ocr,
                    ) {
                        return (
                            Err(OcrParseError::ModeDisabled),
                            V2OcrEventMeta {
                                outcome: "blocked",
                                matched_pack_id: Some(v2_pack.id.clone()),
                                matched_rule_id: Some(r.rule_id),
                                scene_id: Some(r.scene_id.as_str().to_string()),
                                blocked: Some(crate::RuleBlock::ModeDisabled),
                                version_unknown: r.version_unknown,
                                min_conf_permille: r.min_conf_permille,
                                low_confidence: r.low_confidence,
                                ocr_error: Some(OcrParseError::ModeDisabled),
                                reason_code: Some(crate::v2::ReasonCode::ModeDisabled),
                                reason_text: None,
                                budget_exceeded: budget.exceeded_any,
                            },
                        );
                    }
                    let scene_id = r.scene_id.clone();
                    let rule_id = r.rule_id.clone();
                    let min_conf_permille = r.min_conf_permille;
                    let low_confidence = r.low_confidence;
                    let version_unknown = r.version_unknown;
                    let outcome = ParseOutcome {
                        page: r.page,
                        draft: r.draft,
                        account_name: r.account_name,
                        target_account_name: r.target_account_name,
                        category_name: r.category_name,
                        merchant: r.merchant,
                        scene_id: scene_id.clone(),
                        order_id: r.order_id,
                        blocked: None,
                    };
                    let parsed = OcrParsed {
                        outcome,
                        currency: r.currency.unwrap_or_else(|| "CNY".to_string()),
                        notes: OcrParseNotes {
                            version_unknown,
                            low_confidence,
                        },
                        rule_id: None,
                        min_conf_permille,
                        scene_id: scene_id.clone(),
                    };
                    let diag = OcrEvalDiag {
                        rule_id: Some(rule_id.clone()),
                        min_conf_permille,
                        low_confidence,
                        budget_exceeded: budget.exceeded_any,
                        reason: None,
                    };
                    return (
                        Ok(OcrParsedWithDiag { parsed, diag }),
                        V2OcrEventMeta {
                            outcome: "matched",
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: Some(rule_id),
                            scene_id: Some(scene_id.as_str().to_string()),
                            blocked: None,
                            version_unknown,
                            min_conf_permille,
                            low_confidence,
                            ocr_error: None,
                            reason_code: None,
                            reason_text: None,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                crate::v2::V2OcrEvalOutcome::Stop {
                    ocr_error,
                    reason_code,
                    reason_text,
                    version_unknown,
                    rule_id,
                    scene_id,
                    ..
                } => {
                    let final_err = ocr_error.unwrap_or(OcrParseError::NoRule);
                    return (
                        Err(final_err),
                        V2OcrEventMeta {
                            outcome: "stopped",
                            matched_pack_id: Some(v2_pack.id.clone()),
                            matched_rule_id: Some(rule_id),
                            scene_id: Some(scene_id.as_str().to_string()),
                            blocked: None,
                            version_unknown,
                            min_conf_permille: 1000,
                            low_confidence: false,
                            ocr_error: Some(final_err),
                            reason_code: Some(reason_code),
                            reason_text,
                            budget_exceeded: budget.exceeded_any,
                        },
                    );
                }
                crate::v2::V2OcrEvalOutcome::Continue {
                    error_slot: pack_slot,
                    last_reason_code: pack_code,
                    last_reason_text: pack_text,
                } => {
                    if let Some((err, code)) = pack_slot {
                        crate::v2::record_ocr_error_slot(&mut error_slot, err, code);
                    }
                    // 优先级 6（NoRule / 通用失败）严格按求值顺序保留首个（含首条 reason_text）。
                    if first_generic_code.is_none() && pack_code.is_some() {
                        first_generic_code = pack_code;
                        first_generic_text = pack_text;
                    }
                    if trace
                        .diag_events
                        .iter()
                        .any(|e| e.budget_scope == Some(crate::v2::BudgetScope::Event))
                    {
                        event_budget_exhausted = true;
                        break;
                    }
                }
            }
        } else if let Some(result) = crate::v1rules::eval_ocr(pack, input, overrides) {
            if !overrides.scene_enabled(input.package, result.scene_id.as_str()) {
                return (
                    Err(OcrParseError::SceneDisabled),
                    V2OcrEventMeta {
                        outcome: "blocked",
                        matched_pack_id: Some(pack.id.clone()),
                        matched_rule_id: None,
                        scene_id: Some(result.scene_id.as_str().to_string()),
                        blocked: Some(crate::RuleBlock::SceneDisabled),
                        version_unknown: result.version_unknown,
                        min_conf_permille: 1000,
                        low_confidence: false,
                        ocr_error: Some(OcrParseError::SceneDisabled),
                        reason_code: Some(crate::v2::ReasonCode::SceneDisabled),
                        reason_text: None,
                        budget_exceeded: budget.exceeded_any,
                    },
                );
            }
            if !overrides.mode_enabled(
                input.package,
                result.scene_id.as_str(),
                crate::catalog::RuleMode::Ocr,
            ) {
                return (
                    Err(OcrParseError::ModeDisabled),
                    V2OcrEventMeta {
                        outcome: "blocked",
                        matched_pack_id: Some(pack.id.clone()),
                        matched_rule_id: None,
                        scene_id: Some(result.scene_id.as_str().to_string()),
                        blocked: Some(crate::RuleBlock::ModeDisabled),
                        version_unknown: result.version_unknown,
                        min_conf_permille: 1000,
                        low_confidence: false,
                        ocr_error: Some(OcrParseError::ModeDisabled),
                        reason_code: Some(crate::v2::ReasonCode::ModeDisabled),
                        reason_text: None,
                        budget_exceeded: budget.exceeded_any,
                    },
                );
            }
            let scene_id = result.scene_id.clone();
            let outcome = ParseOutcome {
                page: result.page,
                draft: Some(result.draft),
                account_name: result.account_name,
                target_account_name: result.target_account_name,
                category_name: result.category_name,
                merchant: result.merchant,
                scene_id: scene_id.clone(),
                order_id: result.order_id,
                blocked: None,
            };
            let parsed = OcrParsed {
                outcome,
                currency: result.currency.unwrap_or_else(|| "CNY".to_string()),
                notes: OcrParseNotes {
                    version_unknown: result.version_unknown,
                    low_confidence: false,
                },
                rule_id: None,
                min_conf_permille: 1000,
                scene_id: scene_id.clone(),
            };
            return (
                Ok(OcrParsedWithDiag {
                    parsed,
                    diag: OcrEvalDiag {
                        rule_id: None,
                        min_conf_permille: 1000,
                        low_confidence: false,
                        budget_exceeded: budget.exceeded_any,
                        reason: None,
                    },
                }),
                V2OcrEventMeta {
                    outcome: "matched",
                    matched_pack_id: Some(pack.id.clone()),
                    matched_rule_id: None,
                    scene_id: Some(scene_id.as_str().to_string()),
                    blocked: None,
                    version_unknown: result.version_unknown,
                    min_conf_permille: 1000,
                    low_confidence: false,
                    ocr_error: None,
                    reason_code: None,
                    reason_text: None,
                    budget_exceeded: budget.exceeded_any,
                },
            );
        }
    }

    if builtin_supports && !event_budget_exhausted {
        match parse_ocr_builtin_with_rules(input, candidates.builtin, overrides) {
            Ok(parsed) => {
                let diag = OcrEvalDiag {
                    rule_id: parsed.rule_id.map(str::to_string),
                    min_conf_permille: parsed.min_conf_permille,
                    low_confidence: parsed.notes.low_confidence,
                    budget_exceeded: budget.exceeded_any,
                    reason: None,
                };
                let meta = V2OcrEventMeta {
                    outcome: "matched",
                    matched_pack_id: None,
                    matched_rule_id: diag.rule_id.clone(),
                    scene_id: Some(parsed.scene_id.as_str().to_string()),
                    blocked: None,
                    version_unknown: parsed.notes.version_unknown,
                    min_conf_permille: parsed.min_conf_permille,
                    low_confidence: parsed.notes.low_confidence,
                    ocr_error: None,
                    reason_code: None,
                    reason_text: None,
                    budget_exceeded: budget.exceeded_any,
                };
                return (Ok(OcrParsedWithDiag { parsed, diag }), meta);
            }
            Err(builtin_err) => {
                // B3：builtin 非 NoRule 错误同样入槽，按优先级（同级首个）与先序 v2 错误聚合。
                let (final_err, final_code, reason_text) = if builtin_err == OcrParseError::NoRule {
                    match error_slot {
                        Some((err, code)) => (err, code, None),
                        None => (
                            OcrParseError::NoRule,
                            first_generic_code.unwrap_or(crate::v2::ReasonCode::NoRuleMatched),
                            first_generic_text,
                        ),
                    }
                } else {
                    let def_code = crate::v2::ocr_error_default_reason(builtin_err);
                    crate::v2::record_ocr_error_slot(&mut error_slot, builtin_err, def_code);
                    let (err, code) = error_slot.unwrap_or((builtin_err, def_code));
                    (err, code, None)
                };
                return (
                    Err(final_err),
                    V2OcrEventMeta {
                        outcome: "no_match",
                        matched_pack_id: None,
                        matched_rule_id: None,
                        scene_id: None,
                        blocked: None,
                        version_unknown: false,
                        min_conf_permille: 1000,
                        low_confidence: false,
                        ocr_error: Some(final_err),
                        reason_code: Some(final_code),
                        reason_text,
                        budget_exceeded: budget.exceeded_any,
                    },
                );
            }
        }
    }

    let (final_err, final_code) = error_slot.unwrap_or((
        OcrParseError::NoRule,
        first_generic_code.unwrap_or(crate::v2::ReasonCode::NoRuleMatched),
    ));
    let reason_text = if error_slot.is_none() && final_err == OcrParseError::NoRule {
        first_generic_text
    } else {
        None
    };
    (
        Err(final_err),
        V2OcrEventMeta {
            outcome: "no_match",
            matched_pack_id: None,
            matched_rule_id: None,
            scene_id: None,
            blocked: None,
            version_unknown: false,
            min_conf_permille: 1000,
            low_confidence: false,
            ocr_error: Some(final_err),
            reason_code: Some(final_code),
            reason_text,
            budget_exceeded: budget.exceeded_any,
        },
    )
}

/// Additive OCR 候选解析入口：供 `auto_jni` 与 V2-4/V2-5 golden 读取动态订阅 `rule_id` 与置信度诊断。
///
/// 接入 v2 候选求值与每事件唯一 `Budget`；v1 订阅与 builtin 行为保持不变。
pub fn parse_ocr_candidates_with_diag(
    input: &OcrInput<'_>,
    candidates: &OcrCandidates<'_>,
    overrides: &crate::overrides::Overrides,
) -> Result<OcrParsedWithDiag, OcrParseError> {
    eval_ocr_candidates_internal(input, candidates, overrides).0
}

/// OCR 候选解析：订阅优先、内置兜底，并应用场景/方式覆盖（ADR-0082）。
pub fn parse_ocr_candidates_with_overrides(
    input: &OcrInput<'_>,
    candidates: &OcrCandidates<'_>,
    overrides: &crate::overrides::Overrides,
) -> OcrOutcome {
    parse_ocr_candidates_with_diag(input, candidates, overrides).map(|r| r.parsed)
}

fn parse_ocr_builtin_with_rules(
    input: &OcrInput<'_>,
    rules: &[OcrRule],
    overrides: &crate::overrides::Overrides,
) -> OcrOutcome {
    if input.lines.iter().all(|l| l.text.trim().is_empty()) {
        return Err(OcrParseError::NoText);
    }
    let has_package = rules.iter().any(|r| r.packages.contains(&input.package));
    if !has_package {
        return Err(OcrParseError::UnsupportedPackage);
    }
    if is_list_page(input.lines) {
        return Err(OcrParseError::ListPage);
    }
    let ordered = OrderedLines::new(input.lines);
    let ignore_version = overrides.ignore_version(input.package);
    let matched = match_rule(input, &ordered, rules, ignore_version)?;
    let rule = matched.rule;
    let scene_id = scene_for_ocr_rule(rule.id);
    if !overrides.scene_enabled(input.package, scene_id.as_str()) {
        return Err(OcrParseError::SceneDisabled);
    }
    if !overrides.mode_enabled(
        input.package,
        scene_id.as_str(),
        crate::catalog::RuleMode::Ocr,
    ) {
        return Err(OcrParseError::ModeDisabled);
    }
    let pairs = collect_rule_pairs(&ordered, rule);

    let mut amount_candidates: Vec<(i64, Option<AmountSign>)> = Vec::new();
    for m in &pairs {
        if m.field != PairField::Amount {
            continue;
        }
        if let Some(parsed) = extract_signed_amount(&m.value_text) {
            amount_candidates.push(parsed);
        }
    }
    let mut standalone_amount_line: Option<usize> = None;
    if amount_candidates.is_empty() {
        // 无标签金额行兜底：先排除字段标签/值（商品说明、备注等）与通用非币种上下文，
        // 只认整行严格金额；多个候选交给现有 MultipleAmounts，缺详情上下文则不猜。
        let mut excluded_standalone = build_generic_excluded(&ordered);
        for m in &pairs {
            if m.label_line < excluded_standalone.len() {
                excluded_standalone[m.label_line] = true;
            }
            for &vi in &m.value_lines {
                if vi < excluded_standalone.len() {
                    excluded_standalone[vi] = true;
                }
            }
        }
        let mut standalone_hits: Vec<(usize, (i64, Option<AmountSign>))> = Vec::new();
        for &idx in &ordered.order {
            if excluded_standalone.get(idx).copied().unwrap_or(false) {
                continue;
            }
            if let Some(parsed) = extract_standalone_amount(&ordered.lines[idx].text) {
                standalone_hits.push((idx, parsed));
            }
        }
        if standalone_hits.len() > 1 {
            return Err(OcrParseError::MultipleAmounts);
        }
        let Some(&(idx, parsed)) = standalone_hits.first() else {
            return Err(OcrParseError::NoAmount);
        };
        if !has_standalone_amount_context(&ordered) {
            return Err(OcrParseError::NoAmount);
        }
        standalone_amount_line = Some(idx);
        amount_candidates.push(parsed);
    }
    let mut unique_amounts: BTreeSet<i64> = BTreeSet::new();
    let mut saw_plus = false;
    let mut saw_minus = false;
    for (cents, sign) in &amount_candidates {
        unique_amounts.insert(*cents);
        match sign {
            Some(AmountSign::Plus) => saw_plus = true,
            Some(AmountSign::Minus) => saw_minus = true,
            None => {}
        }
    }
    if unique_amounts.len() > 1 {
        return Err(OcrParseError::MultipleAmounts);
    }
    if saw_plus && saw_minus {
        return Err(OcrParseError::DirectionAmbiguous);
    }
    let explicit_sign = if saw_plus {
        Some(AmountSign::Plus)
    } else if saw_minus {
        Some(AmountSign::Minus)
    } else {
        None
    };
    let Some(amount_cents) = unique_amounts.into_iter().next() else {
        return Err(OcrParseError::NoAmount);
    };

    let (time_ms, time_lines) =
        extract_time(&ordered, rule, input.utc_offset_ms).ok_or(OcrParseError::NoTime)?;

    let excluded_generic = build_generic_excluded(&ordered);
    let mut excluded_direction = excluded_generic;
    for m in &pairs {
        if matches!(
            m.field,
            PairField::Merchant
                | PairField::Remark
                | PairField::Account
                | PairField::OrderId
                | PairField::Time
        ) {
            if m.label_line < excluded_direction.len() {
                excluded_direction[m.label_line] = true;
            }
            for &vi in &m.value_lines {
                if vi < excluded_direction.len() {
                    excluded_direction[vi] = true;
                }
            }
        }
    }
    let (kind, direction_lines) = resolve_direction_rule(
        &ordered,
        &rule.direction,
        explicit_sign,
        &excluded_direction,
    )?;
    if let Some(fixed) = rule.emit_kind {
        if fixed != kind {
            return Err(OcrParseError::DirectionAmbiguous);
        }
    }

    let currency = classify_currency_internal(&ordered, Some(&pairs), rule.currency)?;

    let merchant_field = first_field_value(&pairs, PairField::Merchant).filter(|s| !s.is_empty());
    let remark = first_field_value(&pairs, PairField::Remark).filter(|s| !s.is_empty());
    let merchant = merchant_field.or_else(|| remark.clone());
    let note = merge_merchant_remark_note(merchant.as_deref(), remark.as_deref());
    let account_name = first_field_value(&pairs, PairField::Account).filter(|s| !s.is_empty());
    let (order_id, order_lines) = extract_order_id_with_lines(&ordered);
    let mut participating: Vec<usize> = Vec::new();
    participating.extend(matched.all_lines);
    participating.extend(matched.status_lines);
    for m in &pairs {
        participating.push(m.label_line);
        participating.extend(&m.value_lines);
    }
    if let Some(idx) = standalone_amount_line {
        participating.push(idx);
    }
    participating.extend(time_lines);
    participating.extend(direction_lines);
    participating.extend(order_lines);
    let mut min_conf = 1000i32;
    for idx in participating {
        if let Some(line) = input.lines.get(idx) {
            min_conf = min_conf.min(line.conf_permille.clamp(0, 1000));
        }
    }
    let notes = OcrParseNotes {
        version_unknown: matched.version_unknown,
        low_confidence: min_conf < rule.require_confidence_permille,
    };
    let draft = DraftBill {
        kind,
        amount: amount_cents,
        category_id: None,
        account_id: None,
        target_account_id: None,
        occurred_at: time_ms,
        note,
        source: rule_source(rule.id),
    };
    let draft = match draft.validated() {
        Ok(d) => d,
        Err(_) => return Err(OcrParseError::NoAmount),
    };
    let outcome = ParseOutcome {
        page: rule.page_kind,
        draft: Some(draft),
        account_name,
        target_account_name: None,
        category_name: None,
        merchant,
        scene_id: scene_id.clone(),
        order_id,
        blocked: None,
    };
    Ok(OcrParsed {
        outcome,
        currency,
        notes,
        rule_id: Some(rule.id),
        min_conf_permille: min_conf,
        scene_id,
    })
}

#[cfg(test)]
#[path = "ocr_tests.rs"]
mod tests;

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_ocr_helper_parity_tests {
    use super::*;
    use crate::v2::budget::Budget;

    #[test]
    fn ocr_order_id_str_matches_normalize_order_value_i2_n1() {
        let mut b = Budget::new_event();
        for s in [
            "4200001234567890",
            "４２００－００１２ 3456",
            "  1234-5678  ",
            "1234567",
            "12345678A",
            "订单号12345678",
            "--------",
            "",
        ] {
            assert_eq!(
                crate::v2::kernels::ocr_order_id_str(s, &mut b).unwrap(),
                normalize_order_value(s),
                "raw={s:?}"
            );
        }
    }

    #[test]
    fn find_label_occurrence_and_iso_4217_parity() {
        assert_eq!(ISO_4217_ACTIVE.len(), 163);
        let mut uniq = std::collections::BTreeSet::new();
        for code in ISO_4217_ACTIVE {
            assert!(uniq.insert(*code), "duplicate ISO code: {code}");
        }
        for (text, label, ci) in [
            ("实付: ¥23.45  ", "实付", false),
            ("实付：", "实付", false),
            ("Transaction No. 123456", "Transaction No.", true),
            ("Amount USD 12", "Amount", true),
            ("无匹配", "实付", false),
        ] {
            assert_eq!(
                crate::v2::select::find_label_occurrence(text, label, ci),
                find_label_occurrence(text, label, ci),
                "({text:?}, {label:?}, {ci})"
            );
        }
    }
}
