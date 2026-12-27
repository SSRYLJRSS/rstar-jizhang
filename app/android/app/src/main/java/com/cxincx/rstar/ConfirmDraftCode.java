package com.cxincx.rstar;

/**
 * 草稿确认结果码（ADR-0079 RB2）。
 *
 * <p>与 Rust {@code crate::ocr_result} 的 ConfirmDraftCode 逐值一致，
 * 经 {@code nativeConfirmDraft} 的 int 返回值传回：0 成功，非 0 失败且保留面板/草稿。
 * 旧 boolean 语义已被 ADR-0079 例外修订；数值是跨语言契约，改值前先改 ADR。
 */
final class ConfirmDraftCode {

    static final int OK = 0;
    static final int FAILED = 1;
    static final int BOOK_CURRENCY_MISMATCH = 2;
    static final int CURRENCY_UNAVAILABLE = 3;

    private ConfirmDraftCode() {}
}
