package com.cxincx.rstar;

/**
 * 自动记账 JNI 结果码（ADR-0065）。
 *
 * <p>Rust 侧 {@code crate::auto_result} 与这里逐值一致；数值是跨语言契约，
 * 改值前先改 ADR。结果码只描述处置结果，不含金额/商户/页面文本。
 */
final class AutoResult {

    /** 未识别：自身 UI、忽略页、解析无草稿、取目录失败、入库异常。 */
    static final int NOT_RECOGNIZED = 0;

    /** 已入账。 */
    static final int STORED = 1;

    /** 已建待确认草稿。 */
    static final int DRAFTED = 2;

    /** 判重（含同通道与跨通道）。 */
    static final int DUPLICATE = 3;

    /** 自动记账总开关关闭、该应用被禁用，或场景/方式被用户关闭。 */
    static final int DISABLED = 4;

    /** 识别为转账但目标账户缺失，故意不记。 */
    static final int SKIPPED_TRANSFER = 5;

    private AutoResult() {}
}
