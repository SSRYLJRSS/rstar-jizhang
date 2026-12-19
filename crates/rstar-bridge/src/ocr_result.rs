//! ADR-0079：OCR JNI 结果码与草稿确认结果码的独立映射（宿主可测）。
//!
//! 旧 `AutoResult` 0–5 的顺序（Stored=1 / Drafted=2）与本模块相反，禁止复用；
//! `nativeOnOcr` 使用本模块的 OCR 码，`nativeConfirmDraft` 使用 0=成功/非 0=失败。

#![cfg_attr(not(target_os = "android"), allow(dead_code))]

use rstar_autoparse::ocr::OcrParseError;

use crate::auto::{ConfirmDraftError, OcrStoreError, StoreResult};
use crate::panel_photo::ConfirmError;

/// OCR 结果码：未识别到可记账支付页（也用于防御性 `SkippedTransfer`）。
pub(crate) const OCR_NOT_RECOGNIZED: i32 = 0;
/// OCR 结果码：已存为草稿。
pub(crate) const OCR_DRAFTED: i32 = 1;
/// OCR 结果码：已入库。
pub(crate) const OCR_STORED: i32 = 2;
/// OCR 结果码：重复页面/订单/跨通道。
pub(crate) const OCR_DUPLICATE: i32 = 3;
/// OCR 结果码：自动记账关闭/禁用/账本不可写。
pub(crate) const OCR_DISABLED: i32 = 4;
/// OCR 结果码：无法确定页面币种。
pub(crate) const OCR_CURRENCY_AMBIGUOUS: i32 = 5;
/// OCR 结果码：无法确认收支方向。
pub(crate) const OCR_DIRECTION_AMBIGUOUS: i32 = 6;
/// OCR 结果码：未识别到文字。
pub(crate) const OCR_NO_TEXT: i32 = 7;
/// OCR 结果码：存储/IO/参数失败。
pub(crate) const OCR_STORAGE_ERROR: i32 = 8;
/// OCR 结果码：内部异常兜底。
pub(crate) const OCR_INTERNAL_ERROR: i32 = 9;
/// OCR 结果码：页面币种与目标账本主币不一致。
pub(crate) const OCR_CURRENCY_MISMATCH: i32 = 10;

/// 稳定名称表（ADR-0079 结果码表；改值前先改 ADR）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) const OCR_RESULT_CODE_NAMES: &[(&str, i32)] = &[
    ("OCR_NOT_RECOGNIZED", OCR_NOT_RECOGNIZED),
    ("OCR_DRAFTED", OCR_DRAFTED),
    ("OCR_STORED", OCR_STORED),
    ("OCR_DUPLICATE", OCR_DUPLICATE),
    ("OCR_DISABLED", OCR_DISABLED),
    ("OCR_CURRENCY_AMBIGUOUS", OCR_CURRENCY_AMBIGUOUS),
    ("OCR_DIRECTION_AMBIGUOUS", OCR_DIRECTION_AMBIGUOUS),
    ("OCR_NO_TEXT", OCR_NO_TEXT),
    ("OCR_STORAGE_ERROR", OCR_STORAGE_ERROR),
    ("OCR_INTERNAL_ERROR", OCR_INTERNAL_ERROR),
    ("OCR_CURRENCY_MISMATCH", OCR_CURRENCY_MISMATCH),
];

/// `nativeConfirmDraft` 返回码：成功（唯一允许关闭面板的值）。
pub(crate) const CONFIRM_OK: i32 = 0;
/// `nativeConfirmDraft` 返回码：通用失败。
pub(crate) const CONFIRM_FAILED: i32 = 1;
/// `nativeConfirmDraft` 返回码：账本或币种不一致，草稿保留。
pub(crate) const CONFIRM_BOOK_CURRENCY_MISMATCH: i32 = 2;
/// `nativeConfirmDraft` 返回码：草稿币种/账本信息不可用，草稿保留。
pub(crate) const CONFIRM_CURRENCY_UNAVAILABLE: i32 = 3;

/// JNI 早返回（取目录失败/恢复门拒绝等）统一使用的非 0 失败码。
pub(crate) fn confirm_early_failure_code() -> i32 {
    CONFIRM_FAILED
}

/// 解析终态错误 → OCR 结果码（穷尽 match，禁止捕获兜底）。
pub(crate) fn parse_error_code(error: &OcrParseError) -> i32 {
    match error {
        OcrParseError::UnsupportedPackage
        | OcrParseError::NoRule
        | OcrParseError::VersionMismatch
        | OcrParseError::ListPage
        | OcrParseError::MultipleAmounts
        | OcrParseError::FailedPage
        | OcrParseError::NoAmount
        | OcrParseError::NoTime
        | OcrParseError::SceneDisabled
        | OcrParseError::ModeDisabled => OCR_NOT_RECOGNIZED,
        OcrParseError::CurrencyAmbiguous => OCR_CURRENCY_AMBIGUOUS,
        OcrParseError::DirectionAmbiguous => OCR_DIRECTION_AMBIGUOUS,
        OcrParseError::NoText => OCR_NO_TEXT,
    }
}

/// 存储期错误 → OCR 结果码（穷尽 match）。
pub(crate) fn store_error_code(error: &OcrStoreError) -> i32 {
    match error {
        OcrStoreError::CurrencyMismatch => OCR_CURRENCY_MISMATCH,
        OcrStoreError::Storage(_) => OCR_STORAGE_ERROR,
    }
}

/// `StoreResult` 全变体 → OCR 结果码（穷尽 match，显式覆盖 SkippedTransfer）。
pub(crate) fn store_result_code(result: &StoreResult) -> i32 {
    match result {
        StoreResult::Drafted { .. } => OCR_DRAFTED,
        StoreResult::Stored { .. } => OCR_STORED,
        StoreResult::Duplicate | StoreResult::CrossChannelDuplicate => OCR_DUPLICATE,
        StoreResult::Disabled => OCR_DISABLED,
        StoreResult::SkippedTransfer { .. } => OCR_NOT_RECOGNIZED,
    }
}

/// 确认流程错误（含照片阶段）→ `ConfirmDraftCode`（穷尽 match，保留 2/3 区分）。
pub(crate) fn confirm_error_code(error: &ConfirmError<ConfirmDraftError>) -> i32 {
    match error {
        ConfirmError::Photo(_) => CONFIRM_FAILED,
        ConfirmError::Core(ConfirmDraftError::BookCurrencyMismatch(_)) => {
            CONFIRM_BOOK_CURRENCY_MISMATCH
        }
        // 沿用既有码 3（ADR-0079 兼容）：不新增 JNI 错误码，调用方如需区分软删账本与币种不可用，
        // 通过 bridge 错误消息前缀 FX_ERR:book_deleted: vs FX_ERR:ocr_draft_currency_unavailable: 识别。
        ConfirmError::Core(
            ConfirmDraftError::CurrencyUnavailable(_) | ConfirmDraftError::BookDeleted(_),
        ) => CONFIRM_CURRENCY_UNAVAILABLE,
        ConfirmError::Core(
            ConfirmDraftError::LegacyAuditPending(_) | ConfirmDraftError::Storage(_),
        ) => CONFIRM_FAILED,
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use rstar_core::i18n::{strings, Lang};
    use rstar_storage::StorageError;

    #[test]
    fn parse_error_codes_exhaustive() {
        let cases = [
            (OcrParseError::UnsupportedPackage, 0),
            (OcrParseError::NoRule, 0),
            (OcrParseError::VersionMismatch, 0),
            (OcrParseError::ListPage, 0),
            (OcrParseError::MultipleAmounts, 0),
            (OcrParseError::FailedPage, 0),
            (OcrParseError::NoAmount, 0),
            (OcrParseError::NoTime, 0),
            (OcrParseError::SceneDisabled, 0),
            (OcrParseError::ModeDisabled, 0),
            (OcrParseError::CurrencyAmbiguous, 5),
            (OcrParseError::DirectionAmbiguous, 6),
            (OcrParseError::NoText, 7),
        ];
        for (error, expected) in cases {
            assert_eq!(parse_error_code(&error), expected);
        }
    }

    #[test]
    fn store_error_codes_exhaustive() {
        assert_eq!(
            store_error_code(&OcrStoreError::CurrencyMismatch),
            OCR_CURRENCY_MISMATCH
        );
        assert_eq!(
            store_error_code(&OcrStoreError::Storage(StorageError::Invalid(
                "synthetic".into()
            ))),
            OCR_STORAGE_ERROR
        );
    }

    #[test]
    fn store_result_codes_exhaustive_including_skipped_transfer() {
        let cases = [
            (StoreResult::Drafted { draft_id: 1 }, OCR_DRAFTED),
            (
                StoreResult::Stored {
                    detail_id: 1,
                    notice: String::new(),
                },
                OCR_STORED,
            ),
            (StoreResult::Duplicate, OCR_DUPLICATE),
            (StoreResult::CrossChannelDuplicate, OCR_DUPLICATE),
            (StoreResult::Disabled, OCR_DISABLED),
            (
                StoreResult::SkippedTransfer {
                    reason: String::new(),
                },
                OCR_NOT_RECOGNIZED,
            ),
        ];
        for (result, expected) in cases {
            assert_eq!(store_result_code(&result), expected);
        }
    }

    #[test]
    fn old_and_ocr_result_codes_not_swapped() {
        let drafted = StoreResult::Drafted { draft_id: 1 };
        let stored = StoreResult::Stored {
            detail_id: 1,
            notice: String::new(),
        };
        assert_eq!(crate::auto_result::result_code(&drafted), 2);
        assert_eq!(store_result_code(&drafted), 1);
        assert_eq!(crate::auto_result::result_code(&stored), 1);
        assert_eq!(store_result_code(&stored), 2);
    }

    #[test]
    fn ocr_result_codes_are_stable() {
        assert_eq!(OCR_NOT_RECOGNIZED, 0);
        assert_eq!(OCR_DRAFTED, 1);
        assert_eq!(OCR_STORED, 2);
        assert_eq!(OCR_DUPLICATE, 3);
        assert_eq!(OCR_DISABLED, 4);
        assert_eq!(OCR_CURRENCY_AMBIGUOUS, 5);
        assert_eq!(OCR_DIRECTION_AMBIGUOUS, 6);
        assert_eq!(OCR_NO_TEXT, 7);
        assert_eq!(OCR_STORAGE_ERROR, 8);
        assert_eq!(OCR_INTERNAL_ERROR, 9);
        assert_eq!(OCR_CURRENCY_MISMATCH, 10);
        let names: Vec<&str> = OCR_RESULT_CODE_NAMES.iter().map(|(n, _)| *n).collect();
        assert_eq!(
            names,
            vec![
                "OCR_NOT_RECOGNIZED",
                "OCR_DRAFTED",
                "OCR_STORED",
                "OCR_DUPLICATE",
                "OCR_DISABLED",
                "OCR_CURRENCY_AMBIGUOUS",
                "OCR_DIRECTION_AMBIGUOUS",
                "OCR_NO_TEXT",
                "OCR_STORAGE_ERROR",
                "OCR_INTERNAL_ERROR",
                "OCR_CURRENCY_MISMATCH",
            ]
        );
    }

    #[test]
    fn ocr_currency_codes_5_10_toast_resources() {
        assert_eq!(OCR_CURRENCY_AMBIGUOUS, 5);
        assert_eq!(OCR_CURRENCY_MISMATCH, 10);
        assert_eq!(
            parse_error_code(&OcrParseError::CurrencyAmbiguous),
            OCR_CURRENCY_AMBIGUOUS
        );
        assert_eq!(
            store_error_code(&OcrStoreError::CurrencyMismatch),
            OCR_CURRENCY_MISMATCH
        );
        assert_eq!(
            OCR_RESULT_CODE_NAMES
                .iter()
                .find(|(_, code)| *code == 5)
                .map(|(name, _)| *name),
            Some("OCR_CURRENCY_AMBIGUOUS")
        );
        assert_eq!(
            OCR_RESULT_CODE_NAMES
                .iter()
                .find(|(_, code)| *code == 10)
                .map(|(name, _)| *name),
            Some("OCR_CURRENCY_MISMATCH")
        );
    }

    #[test]
    fn native_confirm_early_failures_return_nonzero() {
        assert_eq!(CONFIRM_OK, 0);
        assert_ne!(confirm_early_failure_code(), CONFIRM_OK);
        assert_ne!(CONFIRM_FAILED, CONFIRM_OK);
        assert_ne!(CONFIRM_BOOK_CURRENCY_MISMATCH, CONFIRM_OK);
        assert_ne!(CONFIRM_CURRENCY_UNAVAILABLE, CONFIRM_OK);
        let photo_error = ConfirmError::<ConfirmDraftError>::Photo(
            crate::panel_photo::PhotoError::Param("synthetic".into()),
        );
        assert_ne!(confirm_error_code(&photo_error), CONFIRM_OK);
    }

    #[test]
    fn auto_panel_confirm_code_mapping() {
        let photo_error = ConfirmError::<ConfirmDraftError>::Photo(
            crate::panel_photo::PhotoError::Param("synthetic".into()),
        );
        assert_eq!(confirm_error_code(&photo_error), 1);
        assert_eq!(
            confirm_error_code(&ConfirmError::Core(ConfirmDraftError::Storage(
                StorageError::Invalid("synthetic".into())
            ))),
            1
        );
        assert_eq!(
            confirm_error_code(&ConfirmError::Core(ConfirmDraftError::LegacyAuditPending(
                "synthetic".into()
            ))),
            1
        );
        assert_eq!(
            confirm_error_code(&ConfirmError::Core(
                ConfirmDraftError::BookCurrencyMismatch("synthetic".into())
            )),
            2
        );
        assert_eq!(
            confirm_error_code(&ConfirmError::Core(ConfirmDraftError::CurrencyUnavailable(
                "synthetic".into()
            ))),
            3
        );
    }

    #[test]
    fn confirm_draft_codes_and_toast_copy_stable() {
        assert_eq!(CONFIRM_OK, 0);
        assert_eq!(CONFIRM_FAILED, 1);
        assert_eq!(CONFIRM_BOOK_CURRENCY_MISMATCH, 2);
        assert_eq!(CONFIRM_CURRENCY_UNAVAILABLE, 3);
        for lang in [Lang::Zh, Lang::En] {
            let s = strings(lang);
            assert!(!s.ocr_confirm_book_currency_mismatch.is_empty());
            assert!(!s.ocr_confirm_currency_unavailable.is_empty());
            assert!(!s.ocr_confirm_book_currency_mismatch.contains("FX_ERR:"));
            assert!(!s.ocr_confirm_currency_unavailable.contains("FX_ERR:"));
        }
        assert_eq!(
            strings(Lang::Zh).ocr_confirm_book_currency_mismatch,
            "草稿所属账本或币种已变更，未入账，草稿已保留"
        );
        assert_eq!(
            strings(Lang::En).ocr_confirm_book_currency_mismatch,
            "Draft book or currency changed; not saved. Draft kept."
        );
        assert_eq!(
            strings(Lang::Zh).ocr_confirm_currency_unavailable,
            "草稿币种信息不可用，未入账，草稿已保留"
        );
        assert_eq!(
            strings(Lang::En).ocr_confirm_currency_unavailable,
            "Draft currency info unavailable; not saved. Draft kept."
        );
    }
}
