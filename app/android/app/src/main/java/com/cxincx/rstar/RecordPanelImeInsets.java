package com.cxincx.rstar;

/**
 * API < 30 且窗口 ADJUST_NOTHING 时，从无障碍窗口几何计算 IME 遮挡高度。
 *
 * <p>纯数学部分独立成 Java 便于本地单测；读取系统窗口留在宿主。
 */
public final class RecordPanelImeInsets {
    private RecordPanelImeInsets() {}

    /**
     * 返回 IME 窗口与根窗口的垂直重叠像素（即面板需要上移的高度）。
     * 输入为屏幕坐标；根窗口无效或 IME 未覆盖根窗口时返回 0。
     */
    public static int overlapBottomPx(int rootTop, int rootBottom, int imeTop, int imeBottom) {
        if (rootBottom <= rootTop) return 0;
        if (imeBottom <= imeTop) return 0;
        int top = Math.max(rootTop, imeTop);
        int bottom = Math.min(rootBottom, imeBottom);
        if (bottom <= top) return 0;
        return bottom - top;
    }

    /** 全屏 IME 窗口 frame 不能代表键盘实际高度，视为无效几何。 */
    public static boolean isUsableImeBounds(int rootTop, int rootBottom, int imeTop, int imeBottom) {
        int rootHeight = rootBottom - rootTop;
        if (rootHeight <= 0 || imeBottom <= imeTop) return false;
        return (imeBottom - imeTop) < rootHeight;
    }

    /**
     * 从 IME 无障碍节点边界中挑选键盘上沿。
     *
     * <p>Android 9 的 InputMethod 窗口 frame 可能覆盖整屏，但键盘控件节点只在屏幕下部；
     * 忽略全屏尺寸与上半屏节点，取根窗口下四分之三区域内可用节点最小 top。
     * 无可用节点返回 -1。
     */
    public static int keyboardTopFromNodes(
            int rootTop, int rootBottom, int[] tops, int[] bottoms) {
        if (rootBottom <= rootTop || tops == null || bottoms == null) return -1;
        int rootHeight = rootBottom - rootTop;
        int n = Math.min(tops.length, bottoms.length);
        int minTop = Integer.MAX_VALUE;
        for (int i = 0; i < n; i++) {
            int top = tops[i];
            int bottom = bottoms[i];
            if (bottom <= top) continue;
            if (!isUsableImeBounds(rootTop, rootBottom, top, bottom)) continue;
            if (top < rootTop || top < rootTop + rootHeight / 4) continue;
            if (bottom <= rootTop + rootHeight / 2) continue;
            if (top < minTop) minTop = top;
        }
        return minTop == Integer.MAX_VALUE ? -1 : minTop;
    }
}
