package com.cxincx.rstar;

/**
 * 截图 OCR 自动收起快捷设置面板的确定性状态机（纯 Java，无 Android 依赖）。
 *
 * <p>磁贴入口本身就在快捷设置/控制中心里，点击时面板必然展开；这里按单调时钟
 * 安排多次收起请求，并在仍无活动应用窗口且系统浮层仍占焦点（或窗口列表可读但
 * 没有任何活动窗口）时补发一次返回键。返回键只在没有活动应用窗口时发出，避免
 * 面板已收起时误退前台页面；动作由调用方执行，便于单测覆盖时间与重试顺序。
 */
final class OcrShadeGate {

    /** 收起面板并等待前台恢复的上限；覆盖慢速收起动画与多次收起重试。 */
    static final long TIMEOUT_MS = 3000L;
    /** 多次收起仍未恢复活动应用后，才考虑返回键兜底的最早时间。 */
    static final long BACK_AFTER_MS = 900L;

    static final int ACTION_NONE = 0;
    static final int ACTION_DISMISS_SHADE = 1;
    static final int ACTION_BACK = 1 << 1;

    /** 收起请求时间表；间隔前密后疏，兼顾首次点击被系统吞掉与慢动画。 */
    private static final long[] DISMISS_AT_MS = {0L, 180L, 420L, 750L, 1150L, 1650L, 2300L};

    private int dismissIndex;
    private boolean backSent;

    /**
     * 每个轮询采样调用一次。
     *
     * @param elapsedMs 从点击磁贴发起到本次采样的单调耗时
     * @param appWindowActive 是否已有活动的 TYPE_APPLICATION 窗口（即便根包名暂不可读）
     * @param overlayEvidence 是否有证据表明快捷设置/系统浮层仍占焦点
     * @return 需要执行的 {@link #ACTION_DISMISS_SHADE}/{@link #ACTION_BACK} 位掩码
     */
    int onSample(long elapsedMs, boolean appWindowActive, boolean overlayEvidence) {
        int actions = ACTION_NONE;
        // 收起请求对已收起的面板是无害空操作；即便已有活动应用窗口但包名暂不可读也保留重试。
        if (dismissIndex < DISMISS_AT_MS.length && elapsedMs >= DISMISS_AT_MS[dismissIndex]) {
            while (dismissIndex < DISMISS_AT_MS.length && elapsedMs >= DISMISS_AT_MS[dismissIndex]) {
                dismissIndex++;
            }
            actions |= ACTION_DISMISS_SHADE;
        }
        // 返回键只在没有任何活动应用窗口时兜底，避免把前台页面后退。
        if (!appWindowActive && !backSent && overlayEvidence && elapsedMs >= BACK_AFTER_MS) {
            backSent = true;
            actions |= ACTION_BACK;
        }
        return actions;
    }

    boolean isBackSent() {
        return backSent;
    }

    static boolean timedOut(long elapsedMs) {
        return elapsedMs >= TIMEOUT_MS;
    }
}
