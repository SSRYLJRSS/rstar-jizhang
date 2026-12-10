//! JNI 自动记账结果码（ADR-0065）。
//!
//! 原生层只回一个整数，让 Java 能区分「未识别 / 已入账 / 草稿 / 判重 / 禁用 /
//! 转账跳过」。此前 `StoreResult` 在 JNI 边界折叠成 0/1，真机只能靠猜。
//! 数值是跨语言契约：Java 侧 `AutoResult` 必须逐值对齐，改值先改 ADR。

use crate::auto::StoreResult;

pub(crate) const RESULT_NOT_RECOGNIZED: i32 = 0;
pub(crate) const RESULT_STORED: i32 = 1;
pub(crate) const RESULT_DRAFTED: i32 = 2;
pub(crate) const RESULT_DUPLICATE: i32 = 3;
pub(crate) const RESULT_DISABLED: i32 = 4;
pub(crate) const RESULT_SKIPPED_TRANSFER: i32 = 5;

/// `StoreResult` → 结果码。
///
/// 匹配必须穷尽：新增变体时让编译器报错，而不是被 `_` 悄悄归零。
pub(crate) fn result_code(result: &StoreResult) -> i32 {
    match result {
        StoreResult::Stored { .. } => RESULT_STORED,
        StoreResult::Drafted { .. } => RESULT_DRAFTED,
        StoreResult::Duplicate | StoreResult::CrossChannelDuplicate => RESULT_DUPLICATE,
        StoreResult::Disabled => RESULT_DISABLED,
        StoreResult::SkippedTransfer { .. } => RESULT_SKIPPED_TRANSFER,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn store_result_variants_map_to_codes() {
        assert_eq!(
            result_code(&StoreResult::Stored {
                detail_id: 1,
                notice: String::new(),
            }),
            RESULT_STORED
        );
        assert_eq!(
            result_code(&StoreResult::Drafted { draft_id: 2 }),
            RESULT_DRAFTED
        );
        assert_eq!(result_code(&StoreResult::Duplicate), RESULT_DUPLICATE);
        assert_eq!(
            result_code(&StoreResult::CrossChannelDuplicate),
            RESULT_DUPLICATE
        );
        assert_eq!(result_code(&StoreResult::Disabled), RESULT_DISABLED);
        assert_eq!(
            result_code(&StoreResult::SkippedTransfer {
                reason: String::new(),
            }),
            RESULT_SKIPPED_TRANSFER
        );
    }

    /// 数值是 Java 侧常量的契约；顺序调整会让旧 APK 的日志/分支错位。
    #[test]
    fn jni_codes_are_stable() {
        assert_eq!(RESULT_NOT_RECOGNIZED, 0);
        assert_eq!(RESULT_STORED, 1);
        assert_eq!(RESULT_DRAFTED, 2);
        assert_eq!(RESULT_DUPLICATE, 3);
        assert_eq!(RESULT_DISABLED, 4);
        assert_eq!(RESULT_SKIPPED_TRANSFER, 5);
    }
}
