//! rstar-core — 领域模型层。
//!
//! 零平台依赖、零 IO。所有金额为 i64 最小货币单位（分），
//! 所有时间为 i64 毫秒 UTC（渲染层负责本地化）。见 GOALS.md ADR-8。

/// 用户可见文案集中表（中英双语，AGENTS.md『数据与账务』）。
pub mod i18n;

/// 多币种换算纯函数与汇率定点/解析工具（ADR-0076；core 不做 IO）。
pub mod currency;

/// 金额（分）。禁止 f64 存钱。
pub type Money = i64;

/// 时间戳（毫秒，UTC 纪元）。
pub type TimestampMs = i64;

/// 账单类型常量（对齐原 App `DetailEntity.detailType`，见 docs/research/app-data-model.md §2）。
pub mod detail_type {
    /// 支出
    pub const EXPENSE: i32 = 0;
    /// 收入
    pub const INCOME: i32 = 1;
    /// 转账（账户之间）
    pub const TRANSFER: i32 = 2;
    /// 借贷（借入/借出/收款/还款，按二级分类名区分）
    pub const BORROW: i32 = 3;
    /// 系统（余额变更/退款/账单分期）
    pub const SYSTEM: i32 = 4;
}

/// 账单来源常量（对齐原 App `DetailEntity.from`）。
pub mod source {
    /// 手动
    pub const MANUAL: i32 = 0;
    /// 语音
    pub const VOICE: i32 = 1;
    /// 自动记账
    pub const AUTO: i32 = 2;
    /// 周期账单
    pub const CYCLE: i32 = 3;
    /// 导入
    pub const IMPORT: i32 = 4;
    /// 退款系统行（F1-02；原 App `from=5`，v13 起 `refund_parent_id` 指向父账单）
    pub const REFUND: i32 = 5;
    /// 小星记账六表导入（ADR-0067；与 CSV/支付宝导入区分，便于批次与审计）
    pub const XXJZ_SHEET: i32 = 6;
}

/// 账单方向。与原 App 常量对齐见 docs/research/app-data-model.md（调研中）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BillKind {
    /// 支出
    Expense,
    /// 收入
    Income,
    /// 转账（账户之间）
    Transfer,
}

/// 账单草稿——自动记账引擎或 UI 表单产出，待确认入库。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftBill {
    pub kind: BillKind,
    /// 主金额（转账时为转出金额）
    pub amount: Money,
    /// 分类 id（可空 = 未分类）
    pub category_id: Option<i64>,
    /// 账户 id（可空 = 待用户选择）
    pub account_id: Option<i64>,
    /// 转账目标账户 id（仅 Transfer）
    pub target_account_id: Option<i64>,
    /// 发生时间
    pub occurred_at: TimestampMs,
    /// 备注（对方/说明合并后的展示文本）
    pub note: String,
    /// 生成来源标识（如 "auto:alipay:pay_success"）
    pub source: String,
}

impl DraftBill {
    /// 构造校验：金额不得为负。
    /// 注：转账允许 target_account_id 为空——自动记账草稿阶段目标账户尚未确认，
    /// 由用户/映射层在入库前补齐（原 App 同语义，见 app-data-model.md）。
    pub fn validated(self) -> Result<DraftBill, ValidationError> {
        if self.amount < 0 {
            return Err(ValidationError::NegativeAmount(self.amount));
        }
        Ok(self)
    }
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ValidationError {
    #[error("金额为负: {0}")]
    NegativeAmount(Money),
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn draft_validates_negative_amount() {
        let d = DraftBill {
            kind: BillKind::Expense,
            amount: -1,
            category_id: None,
            account_id: None,
            target_account_id: None,
            occurred_at: 0,
            note: String::new(),
            source: "test".into(),
        };
        assert_eq!(d.validated(), Err(ValidationError::NegativeAmount(-1)));
    }

    #[test]
    fn transfer_draft_may_lack_target() {
        let d = DraftBill {
            kind: BillKind::Transfer,
            amount: 100,
            category_id: None,
            account_id: Some(1),
            target_account_id: None,
            occurred_at: 0,
            note: String::new(),
            source: "test".into(),
        };
        // 自动记账草稿阶段目标账户未确认，允许空；入库前由用户/映射补齐
        assert!(d.validated().is_ok());
    }

    #[test]
    fn valid_expense_passes() {
        let d = DraftBill {
            kind: BillKind::Expense,
            amount: 1250,
            category_id: Some(3),
            account_id: Some(1),
            target_account_id: None,
            occurred_at: 1_760_000_000_000,
            note: "午饭".into(),
            source: "manual".into(),
        };
        assert!(d.validated().is_ok());
    }
}
