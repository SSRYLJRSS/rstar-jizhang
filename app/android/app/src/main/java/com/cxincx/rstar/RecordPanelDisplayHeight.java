package com.cxincx.rstar;

/**
 * 面板整屏逻辑高计算：按 API 分支选择整屏像素高并换算 dp。
 *
 * <p>纯 Java 便于单测 API 分支与兜底；Android 侧取值逻辑在 RecordPanelHost。
 */
public final class RecordPanelDisplayHeight {
    private RecordPanelDisplayHeight() {}

    /** API >= 30 取 modernHeightPx，API < 30 取 legacyHeightPx；非法输入回退/返回 0。 */
    public static double dp(int apiLevel, int modernHeightPx, int legacyHeightPx, float density) {
        if (!(density > 0f)) return 0.0;
        int px = apiLevel >= 30 ? modernHeightPx : legacyHeightPx;
        if (px <= 0) {
            px = legacyHeightPx > 0 ? legacyHeightPx : modernHeightPx;
        }
        if (px <= 0) return 0.0;
        return px / (double) density;
    }
}
