//! rule-pack-v2 三级工作单位预算与 33 项内部原因码（规范 §3.5 / §10.3）。

/// 单规则工作单位预算上限。
pub(crate) const BUDGET_RULE: u32 = 10_000;
/// 单包单事件工作单位预算上限。
pub(crate) const BUDGET_PACK: u32 = 100_000;
/// 单事件全部包累计工作单位预算上限。
pub(crate) const BUDGET_EVENT: u32 = 500_000;
/// `select.take == "all"` 结果上限（不截断，超限报 `budget_exceeded`）。
#[allow(dead_code)]
pub(crate) const MAX_TAKE_ALL: usize = 256;
/// 动态运行期列表上限（如 `a11y.extraActivities`，超限仅对引用规则 fail-closed）。
#[allow(dead_code)]
pub(crate) const MAX_DYNAMIC_LIST: usize = 256;
/// 标量字符串长度上限（Unicode 标量数，不截断，超限报 `value_too_long`）。
pub(crate) const MAX_SCALAR_LEN: usize = 4096;

/// 预算超限作用域。
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum BudgetScope {
    /// 当前规则超限：仅中止当前规则，继续同包后续规则。
    Rule,
    /// 当前包超限：跳过当前包余下规则，继续下一候选包。
    Pack,
    /// 全局事件超限：停止余下全部包求值。
    Event,
}

impl BudgetScope {
    /// 稳定字符串表示。
    #[allow(dead_code)]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            BudgetScope::Rule => "rule",
            BudgetScope::Pack => "pack",
            BudgetScope::Event => "event",
        }
    }
}

/// 三级事件工作单位记账器。
///
/// 生命周期：每个事件在进入 `ordered_packs` 前唯一创建一次；
/// `begin_pack`/`begin_rule` **绝不清零 `event_used`**。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Budget {
    /// 当前规则已消耗单位。
    pub(crate) rule_used: u32,
    /// 当前包已消耗单位。
    pub(crate) pack_used: u32,
    /// 本事件全部包累计已消耗单位。
    pub(crate) event_used: u32,
    /// 是否触发过任意层级或动态上限超限。
    pub(crate) exceeded_any: bool,
}

impl Budget {
    /// 在三模式候选入口进入 `ordered_packs` 前创建唯一事件预算。
    #[allow(dead_code)]
    pub(crate) const fn new_event() -> Self {
        Self {
            rule_used: 0,
            pack_used: 0,
            event_used: 0,
            exceeded_any: false,
        }
    }

    /// 开始评估新候选包：仅重置 `pack_used` 与 `rule_used`，保留 `event_used`。
    #[allow(dead_code)]
    pub(crate) fn begin_pack(&mut self) {
        self.pack_used = 0;
        self.rule_used = 0;
    }

    /// 开始评估新规则：仅重置 `rule_used`，保留 `pack_used` 与 `event_used`。
    #[allow(dead_code)]
    pub(crate) fn begin_rule(&mut self) {
        self.rule_used = 0;
    }

    /// 记账 `units` 个工作单位；超限时置 `exceeded_any` 并返回最高受影响作用域。
    pub(crate) fn charge(&mut self, units: u32) -> Result<(), BudgetScope> {
        let next_event = self.event_used.saturating_add(units);
        let next_pack = self.pack_used.saturating_add(units);
        let next_rule = self.rule_used.saturating_add(units);
        self.event_used = next_event;
        self.pack_used = next_pack;
        self.rule_used = next_rule;
        if next_event > BUDGET_EVENT {
            self.exceeded_any = true;
            return Err(BudgetScope::Event);
        }
        if next_pack > BUDGET_PACK {
            self.exceeded_any = true;
            return Err(BudgetScope::Pack);
        }
        if next_rule > BUDGET_RULE {
            self.exceeded_any = true;
            return Err(BudgetScope::Rule);
        }
        Ok(())
    }

    /// 标记一次非计步类预算超限（如 `take:"all" > 256` 或 `extraActivities > 256`）。
    #[allow(dead_code)]
    pub(crate) fn mark_exceeded(&mut self) {
        self.exceeded_any = true;
    }
}

/// 内部运行原因码（规范 §10.3 全量 33 项，无 `version_mismatch` / `currency_invalid`）。
#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) enum ReasonCode {
    // 未命中（2）
    NoMatch,
    NoRuleMatched,
    // 前置闸门（6）
    NoText,
    OwnUi,
    IgnoredPage,
    UnsupportedPackage,
    ListPage,
    NotificationGate,
    // 覆盖阻断（3）
    DisabledByOverride,
    SceneDisabled,
    ModeDisabled,
    // select（4）
    SelectorMissing,
    SelectorAmbiguous,
    AnchorNotFound,
    AnchorAmbiguous,
    // transform（2）
    TransformFailed,
    ValueTooLong,
    // extract / 模板 / 金额（5）
    ExtractMissing,
    ExtractAmbiguous,
    NumberOverflow,
    AmountInvalid,
    TemplateFailed,
    // map（1）
    MapMissing,
    // direction（3）
    DirectionMissing,
    DirectionAmbiguous,
    DirectionConflict,
    // time（2）
    TimeInvalid,
    DetailStale,
    // ocr（2）
    OcrAnchorMissing,
    CurrencyAmbiguous,
    // validate（2）
    ValidationFailed,
    StoppedByRule,
    // 预算（1）
    BudgetExceeded,
}

impl ReasonCode {
    /// 稳定 `snake_case` 诊断码（严格对齐规范 §10.3 与 simulate JSON schema）。
    #[allow(dead_code)]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            ReasonCode::NoMatch => "no_match",
            ReasonCode::NoRuleMatched => "no_rule_matched",
            ReasonCode::NoText => "no_text",
            ReasonCode::OwnUi => "own_ui",
            ReasonCode::IgnoredPage => "ignored_page",
            ReasonCode::UnsupportedPackage => "unsupported_package",
            ReasonCode::ListPage => "list_page",
            ReasonCode::NotificationGate => "notification_gate",
            ReasonCode::DisabledByOverride => "disabled_by_override",
            ReasonCode::SceneDisabled => "scene_disabled",
            ReasonCode::ModeDisabled => "mode_disabled",
            ReasonCode::SelectorMissing => "selector_missing",
            ReasonCode::SelectorAmbiguous => "selector_ambiguous",
            ReasonCode::AnchorNotFound => "anchor_not_found",
            ReasonCode::AnchorAmbiguous => "anchor_ambiguous",
            ReasonCode::TransformFailed => "transform_failed",
            ReasonCode::ValueTooLong => "value_too_long",
            ReasonCode::ExtractMissing => "extract_missing",
            ReasonCode::ExtractAmbiguous => "extract_ambiguous",
            ReasonCode::NumberOverflow => "number_overflow",
            ReasonCode::AmountInvalid => "amount_invalid",
            ReasonCode::TemplateFailed => "template_failed",
            ReasonCode::MapMissing => "map_missing",
            ReasonCode::DirectionMissing => "direction_missing",
            ReasonCode::DirectionAmbiguous => "direction_ambiguous",
            ReasonCode::DirectionConflict => "direction_conflict",
            ReasonCode::TimeInvalid => "time_invalid",
            ReasonCode::DetailStale => "detail_stale",
            ReasonCode::OcrAnchorMissing => "ocr_anchor_missing",
            ReasonCode::CurrencyAmbiguous => "currency_ambiguous",
            ReasonCode::ValidationFailed => "validation_failed",
            ReasonCode::StoppedByRule => "stopped_by_rule",
            ReasonCode::BudgetExceeded => "budget_exceeded",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_resets_rule_and_pack_but_never_event() {
        let mut b = Budget::new_event();
        assert_eq!(b.charge(9_500), Ok(()));
        b.begin_rule();
        assert_eq!(b.rule_used, 0);
        assert_eq!(b.pack_used, 9_500);
        assert_eq!(b.event_used, 9_500);

        // 触发单规则上限
        assert_eq!(b.charge(10_001), Err(BudgetScope::Rule));
        assert!(b.exceeded_any);

        // 跨包重置：5 包各 95k（累积 475k）后第 6 包触发 500k 全局上限
        let mut ev = Budget::new_event();
        for _ in 0..5 {
            ev.begin_pack();
            for _ in 0..10 {
                ev.begin_rule();
                assert_eq!(ev.charge(9_500), Ok(()));
            }
            assert_eq!(ev.pack_used, 95_000);
        }
        assert_eq!(ev.event_used, 475_000);
        ev.begin_pack();
        assert_eq!(ev.pack_used, 0);
        assert_eq!(ev.event_used, 475_000);
        for _ in 0..2 {
            ev.begin_rule();
            assert_eq!(ev.charge(9_500), Ok(()));
        }
        ev.begin_rule();
        assert_eq!(ev.charge(6_001), Err(BudgetScope::Event));
        assert!(ev.exceeded_any);
    }

    #[test]
    fn reason_codes_cover_all_33_unique_names() {
        let all = [
            ReasonCode::NoMatch,
            ReasonCode::NoRuleMatched,
            ReasonCode::NoText,
            ReasonCode::OwnUi,
            ReasonCode::IgnoredPage,
            ReasonCode::UnsupportedPackage,
            ReasonCode::ListPage,
            ReasonCode::NotificationGate,
            ReasonCode::DisabledByOverride,
            ReasonCode::SceneDisabled,
            ReasonCode::ModeDisabled,
            ReasonCode::SelectorMissing,
            ReasonCode::SelectorAmbiguous,
            ReasonCode::AnchorNotFound,
            ReasonCode::AnchorAmbiguous,
            ReasonCode::TransformFailed,
            ReasonCode::ValueTooLong,
            ReasonCode::ExtractMissing,
            ReasonCode::ExtractAmbiguous,
            ReasonCode::NumberOverflow,
            ReasonCode::AmountInvalid,
            ReasonCode::TemplateFailed,
            ReasonCode::MapMissing,
            ReasonCode::DirectionMissing,
            ReasonCode::DirectionAmbiguous,
            ReasonCode::DirectionConflict,
            ReasonCode::TimeInvalid,
            ReasonCode::DetailStale,
            ReasonCode::OcrAnchorMissing,
            ReasonCode::CurrencyAmbiguous,
            ReasonCode::ValidationFailed,
            ReasonCode::StoppedByRule,
            ReasonCode::BudgetExceeded,
        ];
        assert_eq!(all.len(), 33);
        let uniq: std::collections::BTreeSet<&str> = all.iter().map(|c| c.as_str()).collect();
        assert_eq!(uniq.len(), 33);
        assert!(!uniq.contains("version_mismatch"));
        assert!(!uniq.contains("currency_invalid"));
    }
}
