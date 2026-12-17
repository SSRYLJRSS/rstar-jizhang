package com.cxincx.rstar;

/**
 * 截图 OCR 自动收起快捷设置面板的确定性状态机（纯 Java，无 Android 依赖）。
 *
 * <p>磁贴入口本身在快捷设置/控制中心里，系统通过 {@code startActivityAndCollapse}
 * 收起面板；这里只按单调时钟安排重复的 {@code DISMISS_NOTIFICATION_SHADE} 请求，
 * 绝不发出系统返回动作，避免误退当前支付/账单页面。动作由调用方执行，便于单测覆盖
 * 时间与重试顺序。
 */
final class OcrShadeGate {

    /** 收起面板并等待前台恢复的上限；覆盖慢速收起动画与多次收起重试。 */
    static final long TIMEOUT_MS = 3000L;

    static final int ACTION_NONE = 0;
    static final int ACTION_DISMISS_SHADE = 1;

    /** 收起请求时间表；间隔前密后疏，兼顾首次点击被系统吞掉与慢动画。 */
    private static final long[] DISMISS_AT_MS = {0L, 180L, 420L, 750L, 1150L, 1650L, 2300L};

    private int dismissIndex;

    /**
     * 每个轮询采样调用一次。
     *
     * @param elapsedMs 从点击磁贴发起到本次采样的单调耗时
     * @return 需要执行的 {@link #ACTION_DISMISS_SHADE} 位掩码（仅收起请求）
     */
    int onSample(long elapsedMs) {
        int actions = ACTION_NONE;
        // 收起请求对已收起的面板是无害空操作；即便已有活动应用窗口也保留重试。
        if (dismissIndex < DISMISS_AT_MS.length && elapsedMs >= DISMISS_AT_MS[dismissIndex]) {
            while (dismissIndex < DISMISS_AT_MS.length && elapsedMs >= DISMISS_AT_MS[dismissIndex]) {
                dismissIndex++;
            }
            actions |= ACTION_DISMISS_SHADE;
        }
        return actions;
    }

    static boolean timedOut(long elapsedMs) {
        return elapsedMs >= TIMEOUT_MS;
    }
}
