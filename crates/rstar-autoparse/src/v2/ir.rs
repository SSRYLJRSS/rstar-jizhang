//! rule-pack-v2 编译后 IR 类型定义（规范 §3–§10 / ADR-0103）。
//!
//! `V2CompiledPack`/`V2CompiledApp`/`V2CompiledScene`/`V2CompiledRule` 由
//! `v2compile` 再导出，保留既有公共字段与路径不变，新增运行期 IR 字段压至 `pub(crate)`。

use std::collections::BTreeMap;

use crate::catalog::RuleMode;
use crate::rule_common::VersionConstraint;
use crate::v2schema::VarPath;
use crate::PageKind;

/// 编译后的 v2 规则包。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V2CompiledPack {
    /// 规则格式版本（== 2）。
    pub schema: u32,
    /// 包稳定 id。
    pub id: String,
    /// 包展示名（`trimAscii` 后）。
    pub name: String,
    /// 包版本。
    pub version: u32,
    /// 最低引擎版本（== 2）。
    pub min_engine: u32,
    /// 编译后的应用列表。
    pub apps: Vec<V2CompiledApp>,
    /// 运行期只读 `defs`（`selectors` 已在编译期展开）。
    pub(crate) defs: V2CompiledDefs,
}

/// 编译后的 v2 应用。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V2CompiledApp {
    /// canonical 包名或前缀 spec 列表。
    pub package_names: Vec<String>,
    /// 应用展示名（可选）。
    pub name: Option<String>,
    /// 被至少一条规则引用的场景元数据。
    pub scenes: Vec<V2CompiledScene>,
    /// 规则列表。
    pub rules: Vec<V2CompiledRule>,
}

/// 编译后的 v2 场景元数据。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V2CompiledScene {
    /// 场景 id。
    pub id: String,
    /// 中文/默认名。
    pub name: Option<String>,
    /// 英文名。
    pub name_en: Option<String>,
    /// 别名列表。
    pub aliases: Vec<String>,
}

/// 编译后的 v2 规则。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V2CompiledRule {
    /// 规则 id。
    pub id: String,
    /// 规则展示名。
    pub name: Option<String>,
    /// 模式。
    pub mode: RuleMode,
    /// 场景 id。
    pub scene: String,
    /// 版本约束。
    pub version: VersionConstraint,
    /// 版本分组 id（与 `rule_common::version_constraint_id` 同源）。
    pub(crate) version_group_id: String,
    /// 规则根条件。
    pub(crate) when: V2When,
    /// 编译期展开后的步骤列表。
    pub(crate) steps: Vec<V2Step>,
    /// 规则级 `emit` 输出契约。
    pub(crate) emit: V2EmitSpec,
    /// 若 OCR 规则省略 `emit.currency`，指向本规则唯一的 `ocr.classifyCurrency` 绑定变量。
    pub(crate) auto_currency_var: Option<String>,
}

/// 运行期只读 `defs`（不含编译期已展开的 `selectors`）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2CompiledDefs {
    /// 有序映射表。
    pub(crate) tables: BTreeMap<String, V2TableDef>,
    /// 静态常量值。
    pub(crate) values: BTreeMap<String, V2DefValue>,
    /// 命名模板。
    pub(crate) templates: BTreeMap<String, V2Template>,
}

/// `defs.values` 静态值。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2DefValue {
    String(String),
    Int(i64),
    StringArray(Vec<String>),
    IntArray(Vec<i64>),
}

/// `defs.tables` 或内联 `map.table` 的匹配模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2TableMatch {
    Exact,
    Contains,
    Prefix,
    Suffix,
    Token,
}

/// `map.table.fallback` 语义。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TableFallback {
    Keep,
    Empty,
    Literal(String),
}

/// 顺序敏感有序映射表。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2TableDef {
    pub(crate) match_kind: V2TableMatch,
    pub(crate) ascii_case_insensitive: bool,
    pub(crate) entries: Vec<(String, String)>,
    pub(crate) fallback: V2TableFallback,
}

/// 字符串列表引用（内联数组或 `defs.values` 键）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2StringListRef {
    Inline(Vec<String>),
    ValueRef(String),
}

/// `source` 标识。
#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2SourceSpec {
    A11yTexts,
    A11yActivity,
    A11yExtraActivities,
    A11yPackage,
    NoticeTexts,
    NoticeTitle,
    NoticeBody,
    OcrLines,
    OcrRows,
    Now,
    EventHour,
    EventUtcOffsetMs,
    Literal,
    Value(VarPath),
    DefValues(String),
}

/// `in` / `notIn` 的 `values` 参数（静态列表 / `valueRef` / 动态 `a11y.extraActivities`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2InValues {
    Static(Vec<String>),
    ValueRef(String),
    DynamicSource(V2SourceSpec),
}

/// 整数比较操作符。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2Cmp {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

/// `when` 条件树。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2When {
    /// 空 `{}`（恒真）。
    AlwaysTrue,
    /// v1 兼容条件对象。
    V1(V2WhenV1),
    /// v2 组合节点（`all`/`any`/`none` 隐式 AND；`not` 互斥）。
    Comb(V2WhenComb),
    /// v2 原子谓词。
    Atom(Box<V2WhenAtom>),
}

/// v1 兼容 `when` 节点。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2WhenV1 {
    pub(crate) activity_ids: Vec<String>,
    pub(crate) exclude_activity_ids: Vec<String>,
    pub(crate) all: Vec<V2WhenV1Cond>,
    pub(crate) any: Vec<V2WhenV1Cond>,
    pub(crate) none: Vec<V2WhenV1Cond>,
    pub(crate) page_kind: Option<PageKind>,
}

/// v1 兼容原子条件。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2WhenV1Cond {
    Text(String),
    Pair {
        label: String,
        value: Option<String>,
    },
}

/// v2 组合条件节点。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2WhenComb {
    pub(crate) all: Vec<V2When>,
    pub(crate) any: Vec<V2When>,
    pub(crate) none: Vec<V2When>,
    pub(crate) not: Option<Box<V2When>>,
}

/// `when` 文本/token 谓词种类。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2TextPredOp {
    Exact,
    Contains,
    Prefix,
    Suffix,
    AbsentExact,
    AbsentContains,
    AbsentPrefix,
    NotPrefix,
    NotContains,
    Token,
    TokenGuarded,
}

/// `intCmp` / `valueEq` 操作数。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Operand {
    Path(VarPath),
    IntLit(i64),
    StrLit(String),
    BoolLit(bool),
}

/// v2 原子谓词。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2WhenAtom {
    Text {
        source: Option<V2SourceSpec>,
        op: V2TextPredOp,
        text: String,
        ascii_case_insensitive: bool,
        ocr_negation_guard: bool,
    },
    InList {
        source: V2SourceSpec,
        negated: bool,
        values: V2InValues,
    },
    Count {
        source: V2SourceSpec,
        filter: Option<Box<V2WhenAtom>>,
        cmp: V2Cmp,
        value: i64,
    },
    First {
        source: V2SourceSpec,
        cond: Box<V2When>,
    },
    Nth {
        source: V2SourceSpec,
        index: usize,
        cond: Box<V2When>,
    },
    Unique {
        source: V2SourceSpec,
        filter: Box<V2WhenAtom>,
    },
    IntCmp {
        left: VarPath,
        cmp: V2Cmp,
        right: V2Operand,
    },
    ValueEq {
        left: VarPath,
        right: V2Operand,
    },
}

/// 编译后单步指令。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Step {
    Select(Box<V2SelectSpec>),
    Transform(V2TransformSpec),
    Extract(Box<V2ExtractSpec>),
    Map(V2MapSpec),
    Direction(V2DirectionSpec),
    Time(V2TimeSpec),
    Ocr(Box<V2OcrSpec>),
    Validate(V2ValidateSpec),
    Branch(V2BranchSpec),
    Emit(Box<V2EmitSpec>),
}

/// `onMissing` 行为。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2OnMissing {
    Empty,
    Keep,
    Reject,
}

/// `select.afterIndex` 缺失策略。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2AfterIndexMissing {
    Start,
    Reject,
}

/// `select.afterIndex` 值。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2AfterIndex {
    Lit(i64),
    Var(VarPath),
}

/// `select.where` 内核匹配器。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2WhereKind {
    DotTwo,
    BareCents,
    UnionpayMixedNode,
}

/// `select.where`（`defs.selectors` 已在编译期展开）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Where {
    Atom(Box<V2WhenAtom>),
    Kind(V2WhereKind),
}

/// `select.anchor.ocr` 类型。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2OcrAnchorKind {
    SameRowRight,
    NextLineBelow,
    Continuation,
}

/// `select.anchor.dir` 方向。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2AnchorDir {
    Next,
    Prev,
    NextNonEmpty,
}

/// 非负整数常量或变量路径。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2IndexOrVar {
    Lit(i64),
    Var(VarPath),
}

/// `select.anchor` 变体。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Anchor {
    Label {
        label: String,
        dir: V2AnchorDir,
        offset: Option<i32>,
    },
    Index {
        at: V2AnchorAt,
    },
    Ocr {
        ocr: V2OcrAnchorKind,
        reference: V2IndexOrVar,
        terminal: Option<Box<V2When>>,
    },
}

/// `select.anchor.at`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2AnchorAt {
    Index(usize),
    Last,
    Var(VarPath),
}

/// `select.take`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SelectTake {
    First,
    Last,
    All,
}

/// `select.require`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SelectRequire {
    One,
    Some,
    Exact(usize),
}

/// `select.sort`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SelectSort {
    Input,
    OcrRows,
}

/// P2 `select` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2SelectSpec {
    pub(crate) as_name: String,
    pub(crate) source: V2SourceSpec,
    pub(crate) where_clause: Option<V2Where>,
    pub(crate) anchor: Option<V2Anchor>,
    pub(crate) offset: Option<i32>,
    pub(crate) after_index: Option<V2AfterIndex>,
    pub(crate) after_index_missing: V2AfterIndexMissing,
    pub(crate) matched_index: Option<String>,
    pub(crate) take: Option<V2SelectTake>,
    pub(crate) occurrence: Option<usize>,
    pub(crate) require: Option<V2SelectRequire>,
    pub(crate) sort: V2SelectSort,
    pub(crate) on_missing: V2OnMissing,
    pub(crate) required: bool,
}

/// 字符串 trim 模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2TrimMode {
    Ascii,
    Unicode,
    None,
}

/// `split.take` 参数。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SplitTake {
    First,
    Last,
    Index(usize),
}

/// `sliceFromNode.fallback` 参数。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SliceFallback {
    All,
    Empty,
}

/// `replace.pairs` 引用。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2ReplacePairsRef {
    Inline(Vec<(String, String)>),
    ValueRef(String),
}

/// P3 `transform` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2TransformSpec {
    pub(crate) as_name: String,
    pub(crate) source: V2SourceSpec,
    pub(crate) literal_value: Option<String>,
    pub(crate) ops: Vec<V2TransformOp>,
    pub(crate) matched_index: Option<String>,
    pub(crate) on_missing: V2OnMissing,
    pub(crate) required: bool,
}

/// `transform.ops[]` 全部 17 个操作（规范 §6.3.1）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TransformOp {
    Trim,
    TrimAscii,
    StripPrefix {
        text: String,
        require: bool,
    },
    StripSuffix {
        text: String,
        require: bool,
    },
    RemoveLiteral {
        text: String,
    },
    RemoveChars {
        chars: String,
    },
    Replace {
        pairs: V2ReplacePairsRef,
    },
    Split {
        sep: String,
        take: Option<V2SplitTake>,
        trim: V2TrimMode,
    },
    Slice {
        start: i64,
        end: Option<i64>,
    },
    SliceFromNode {
        titles: V2StringListRef,
        min_index: usize,
        fallback: V2SliceFallback,
    },
    AfterAnyKey {
        keys: V2StringListRef,
        strip_colon: bool,
    },
    TruncateBefore {
        text: String,
    },
    Join {
        sep: String,
    },
    NormalizeWidth,
    DropTrailing {
        suffixes: V2StringListRef,
    },
    AsciiLower,
    AsciiUpper,
}

/// `extract.onMultiple`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2OnMultiple {
    First,
    Last,
    AllSame,
    Reject,
}

/// `categoryFor` 的 `hour` 参数。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2CategoryHour {
    EventHour,
    Var(VarPath),
}

/// `extract.kind` 全部 21 个变体（含 `standaloneAmount`，ADR-0103）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2ExtractKind {
    Int {
        min: Option<i64>,
        max: Option<i64>,
        exclude_min: Option<i64>,
        exclude_max: Option<i64>,
    },
    Decimal,
    Digits {
        min_len: Option<i64>,
        max_len: Option<i64>,
    },
    Between {
        starts_after: Option<String>,
        ends_before: Option<String>,
        trim: V2TrimMode,
    },
    OrderId,
    OcrOrderId {
        labels: Option<V2StringListRef>,
    },
    OcrContinuation {
        reference: V2IndexOrVar,
        terminal: Option<Box<V2When>>,
        max_lines: usize,
    },
    BareCents,
    DotTwo {
        signed: bool,
    },
    BuiltinMoney {
        priority_labels: Option<V2StringListRef>,
        amount_labels: Option<V2StringListRef>,
        order_hints: Option<V2StringListRef>,
        pay_context: Option<V2StringListRef>,
        max_abs_cents: Option<i64>,
    },
    NotificationAmount,
    ExtractNumber,
    ToCents,
    OcrSignedAmount,
    StandaloneAmount {
        exclude_pairs: Vec<V2OcrPairSpec>,
        context_anchors: Option<V2StringListRef>,
    },
    GroupTotal {
        marker: String,
    },
    MerchantGuess {
        account_name: Option<VarPath>,
    },
    PacketSender,
    UnionpaySplitNode {
        state: Option<VarPath>,
    },
    PddSplitPay {
        label_index: V2IndexOrVar,
    },
    CategoryFor {
        kind: String,
        hour: Option<V2CategoryHour>,
        incoming: bool,
    },
}

/// P4 `extract` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2ExtractSpec {
    pub(crate) as_name: String,
    pub(crate) source: V2SourceSpec,
    pub(crate) kind: V2ExtractKind,
    pub(crate) on_multiple: V2OnMultiple,
    pub(crate) on_missing: V2OnMissing,
    pub(crate) required: bool,
}

/// `map.table` 引用。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TableRef {
    Def(String),
    Inline(V2TableDef),
}

/// `map.byHour[]` 区间。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2ByHourRange {
    pub(crate) from: i64,
    pub(crate) to: i64,
    pub(crate) value: String,
}

/// `map.byHourMode`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2ByHourMode {
    Fallback,
    Override,
}

/// `map` 字面量输入。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2MapLiteral {
    Str(String),
    Int(i64),
}

/// P5 `map` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2MapSpec {
    pub(crate) as_name: String,
    pub(crate) source: Option<V2SourceSpec>,
    pub(crate) literal_value: Option<V2MapLiteral>,
    pub(crate) table: Option<V2TableRef>,
    pub(crate) by_hour: Vec<V2ByHourRange>,
    pub(crate) by_hour_mode: V2ByHourMode,
    pub(crate) trim: V2TrimMode,
    pub(crate) on_missing: V2OnMissing,
    pub(crate) required: bool,
}

/// `direction` 策略。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2DirectionStrategy {
    Sign,
    TokenScan,
    Fixed,
    Page,
    Ocr,
}

/// `direction` 目标方向。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2DirectionTarget {
    Expense,
    Income,
    Transfer,
}

impl V2DirectionTarget {
    /// 稳定字符串表示。
    #[allow(dead_code)]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            V2DirectionTarget::Expense => "expense",
            V2DirectionTarget::Income => "income",
            V2DirectionTarget::Transfer => "transfer",
        }
    }
}

/// `direction.conflict`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2DirectionConflict {
    Reject,
    First,
    Last,
}

/// `direction.onMissing`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2DirectionOnMissing {
    Reject,
    Default,
}

/// `direction.tokens` 列表引用。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TokenListRef {
    TableRef(String),
    Inline(Vec<String>),
}

/// `direction.tokens` 集合。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2DirectionTokens {
    pub(crate) expense: Option<V2TokenListRef>,
    pub(crate) income: Option<V2TokenListRef>,
    pub(crate) transfer: Option<V2TokenListRef>,
}

/// P6 `direction` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2DirectionSpec {
    pub(crate) as_name: String,
    pub(crate) strategy: V2DirectionStrategy,
    pub(crate) target: Option<V2DirectionTarget>,
    pub(crate) source: Option<V2SourceSpec>,
    pub(crate) tokens: Option<V2DirectionTokens>,
    pub(crate) skip_labels: Option<V2StringListRef>,
    pub(crate) skip_values_of_labels: bool,
    pub(crate) skip_nodes: Option<V2StringListRef>,
    pub(crate) conflict: V2DirectionConflict,
    pub(crate) on_missing: V2DirectionOnMissing,
    pub(crate) default_target: Option<V2DirectionTarget>,
}

/// `time.kind`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2TimeKind {
    EpochMs,
    V1DateTime,
    BuiltinPage,
    EnglishOcrTime,
    Now,
}

/// `time.fallback`。
///
/// 注意（I1 N3）：当前静态校验对 OCR 规则省略 `time.fallback` 不报错，
/// 降级缺省为 `V2TimeFallback::None`；计划 §2.1 要求 OCR 规则 `fallback` 必为 `"reject"`，
/// 由 I3 运行期按规则 `mode == RuleMode::Ocr` 归一为 `Reject`（本卡不改规范与静态校验）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2TimeFallback {
    Now,
    None,
    Reject,
}

/// `time.stale.onStale`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2StaleAction {
    Reject,
    Clear,
}

/// `time.stale`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2TimeStale {
    pub(crate) max_age_ms: i64,
    pub(crate) on_stale: V2StaleAction,
    pub(crate) only_if_time_present: bool,
}

/// P7 `time` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2TimeSpec {
    pub(crate) as_name: String,
    pub(crate) source: V2SourceSpec,
    pub(crate) kind: V2TimeKind,
    pub(crate) labels: Option<V2StringListRef>,
    pub(crate) fallback: V2TimeFallback,
    pub(crate) stale: Option<V2TimeStale>,
    pub(crate) on_missing: V2OnMissing,
    pub(crate) required: bool,
}

/// `ocr.pairs[].field`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2OcrPairField {
    Amount,
    Merchant,
    Remark,
    Status,
    Account,
    Time,
    OrderId,
}

/// `ocr.pairs[].valueLines`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2OcrValueLines {
    Indices(Vec<i64>),
    Var(VarPath),
}

/// `ocr.pairs[]` 与 `standaloneAmount.params.excludePairs[]` 项。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2OcrPairSpec {
    pub(crate) field: V2OcrPairField,
    pub(crate) label_line: V2IndexOrVar,
    pub(crate) value_lines: V2OcrValueLines,
}

/// P8 `ocr.action`（保持 5 项）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2OcrAction {
    OrderLines {
        lines: Option<V2SourceSpec>,
    },
    ClassifyCurrency {
        template: Option<String>,
        lines: Option<V2SourceSpec>,
        pairs: Vec<V2OcrPairSpec>,
    },
    SameRowRight {
        reference: V2IndexOrVar,
    },
    NextLineBelow {
        reference: V2IndexOrVar,
    },
    Continuation {
        reference: V2IndexOrVar,
        terminal: Option<Box<V2When>>,
    },
}

/// P8 `ocr` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2OcrSpec {
    pub(crate) as_name: String,
    pub(crate) action: V2OcrAction,
}

/// `validate.onFail`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2OnFail {
    Continue,
    Stop,
}

/// `validate.checks[].values`（`kind == "match"`）列表引用，支持字符串/整数数组与 `valueRef`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2MatchValues {
    Strings(Vec<String>),
    Ints(Vec<i64>),
    ValueRef(String),
}

/// `validate.checks[]` 变体。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2Check {
    Required {
        reference: VarPath,
    },
    Equals {
        left: VarPath,
        right: V2Operand,
    },
    AllSame {
        reference: VarPath,
        field: Option<String>,
        require_non_empty: bool,
    },
    Unique {
        reference: VarPath,
    },
    CountEq {
        reference: VarPath,
        value: i64,
    },
    Min {
        reference: VarPath,
        value: i64,
    },
    Max {
        reference: VarPath,
        value: i64,
    },
    Present {
        cond: V2When,
    },
    Absent {
        cond: V2When,
    },
    Match {
        reference: VarPath,
        values: V2MatchValues,
    },
}

/// P9 `validate` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2ValidateSpec {
    pub(crate) checks: Vec<V2Check>,
    pub(crate) on_fail: V2OnFail,
    pub(crate) reason: Option<String>,
}

/// 有界 `branch` 步骤。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2BranchSpec {
    pub(crate) when: V2When,
    pub(crate) then_steps: Vec<V2Step>,
    pub(crate) else_steps: Vec<V2Step>,
}

/// 模板引用（内联或 `defs.templates` 键）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TemplateRef {
    Inline(V2Template),
    Def(String),
}

/// 已解析模板段。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum V2TemplateSeg {
    Lit(String),
    Placeholder { path: VarPath, optional: bool },
}

/// 编译期已解析模板。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2Template {
    pub(crate) raw: String,
    pub(crate) segments: Vec<V2TemplateSeg>,
}

/// `emit.timeFallback`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2EmitTimeFallback {
    Now,
    Reject,
}

/// `emit.sourcePolicy`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum V2SourcePolicy {
    Default,
    RedPacketIn,
    RedPacketOut,
}

/// `emit.fallbacks`。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct V2EmitFallbacks {
    pub(crate) merchant: Vec<VarPath>,
    pub(crate) note: Vec<VarPath>,
    pub(crate) account_from: Vec<VarPath>,
    pub(crate) account_to: Vec<VarPath>,
    pub(crate) order_id: Vec<VarPath>,
    pub(crate) category_hint: Vec<VarPath>,
}

/// P10 `emit` 输出契约。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct V2EmitSpec {
    pub(crate) target_type: V2DirectionTarget,
    pub(crate) amount: Option<V2Template>,
    pub(crate) currency: Option<V2Template>,
    pub(crate) time: Option<V2Template>,
    pub(crate) time_fallback: V2EmitTimeFallback,
    pub(crate) merchant: Option<V2TemplateRef>,
    pub(crate) note: Option<V2TemplateRef>,
    pub(crate) account_from: Option<V2TemplateRef>,
    pub(crate) account_to: Option<V2TemplateRef>,
    pub(crate) order_id: Option<V2TemplateRef>,
    pub(crate) category_hint: Option<V2TemplateRef>,
    pub(crate) page_kind: PageKind,
    pub(crate) source_policy: V2SourcePolicy,
    pub(crate) empty: bool,
    pub(crate) fallbacks: V2EmitFallbacks,
}
