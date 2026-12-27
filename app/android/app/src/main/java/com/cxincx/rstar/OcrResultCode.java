package com.cxincx.rstar;

import com.cxincx.rstar_flutter.R;

/**
 * 截图 OCR JNI 专用结果码（ADR-0079）。
 *
 * <p>与 Rust {@code crate::ocr_result} 逐值一致；数值是跨语言契约，改值前先改 ADR。
 * 与旧 {@link AutoResult} 0–5 顺序不同，不能混用；类名也刻意避开 AAR 的
 * {@code com.equationl.ncnnandroidppocr.bean.OcrResult}。只按码映射文案资源，
 * 不承载金额/商户/页面文本。
 */
final class OcrResultCode {

    /** 未识别到可记账支付页（含防御性 SkippedTransfer）。 */
    static final int OCR_NOT_RECOGNIZED = 0;
    /** 已存为草稿（草稿模式或低置信度强制草稿）。 */
    static final int OCR_DRAFTED = 1;
    /** 已入库。 */
    static final int OCR_STORED = 2;
    /** 重复页面/重复订单/跨通道重复。 */
    static final int OCR_DUPLICATE = 3;
    /** 自动记账关闭/应用禁用/当前账本不可写。 */
    static final int OCR_DISABLED = 4;
    /** 无法确定页面币种（裸 $、冲突、无模板无显式标记）。 */
    static final int OCR_CURRENCY_AMBIGUOUS = 5;
    /** 无法确认收支方向。 */
    static final int OCR_DIRECTION_AMBIGUOUS = 6;
    /** 未识别到文字（空数组由 Rust 判定，Java 不本地短路）。 */
    static final int OCR_NO_TEXT = 7;
    /** 存储/IO/参数失败。 */
    static final int OCR_STORAGE_ERROR = 8;
    /** 内部异常兜底。 */
    static final int OCR_INTERNAL_ERROR = 9;
    /** 页面币种与目标账本主币不一致。 */
    static final int OCR_CURRENCY_MISMATCH = 10;

    private OcrResultCode() {}

    /** 结果码 → 稳定枚举名（仅用于脱敏诊断，不进入用户文案）。 */
    static String name(int code) {
        switch (code) {
            case OCR_NOT_RECOGNIZED:
                return "OCR_NOT_RECOGNIZED";
            case OCR_DRAFTED:
                return "OCR_DRAFTED";
            case OCR_STORED:
                return "OCR_STORED";
            case OCR_DUPLICATE:
                return "OCR_DUPLICATE";
            case OCR_DISABLED:
                return "OCR_DISABLED";
            case OCR_CURRENCY_AMBIGUOUS:
                return "OCR_CURRENCY_AMBIGUOUS";
            case OCR_DIRECTION_AMBIGUOUS:
                return "OCR_DIRECTION_AMBIGUOUS";
            case OCR_NO_TEXT:
                return "OCR_NO_TEXT";
            case OCR_STORAGE_ERROR:
                return "OCR_STORAGE_ERROR";
            case OCR_CURRENCY_MISMATCH:
                return "OCR_CURRENCY_MISMATCH";
            case OCR_INTERNAL_ERROR:
            default:
                return "OCR_INTERNAL_ERROR";
        }
    }

    /** 结果码 → 用户文案资源；未知码按内部错误兜底，不显示原始错误。 */
    static int messageRes(int code) {
        switch (code) {
            case OCR_NOT_RECOGNIZED:
                return R.string.ocr_not_recognized;
            case OCR_DRAFTED:
                return R.string.ocr_drafted_saved;
            case OCR_STORED:
                return R.string.ocr_stored;
            case OCR_DUPLICATE:
                return R.string.ocr_duplicate;
            case OCR_DISABLED:
                return R.string.ocr_disabled;
            case OCR_CURRENCY_AMBIGUOUS:
                return R.string.ocr_currency_ambiguous;
            case OCR_DIRECTION_AMBIGUOUS:
                return R.string.ocr_direction_ambiguous;
            case OCR_NO_TEXT:
                return R.string.ocr_no_text;
            case OCR_STORAGE_ERROR:
                return R.string.ocr_storage_error;
            case OCR_CURRENCY_MISMATCH:
                return R.string.ocr_currency_mismatch;
            case OCR_INTERNAL_ERROR:
            default:
                return R.string.ocr_internal_error;
        }
    }
}
