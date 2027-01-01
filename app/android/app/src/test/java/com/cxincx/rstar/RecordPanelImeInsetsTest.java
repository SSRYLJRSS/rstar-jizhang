package com.cxincx.rstar;

/** 纯 Java 单测：API<30 ADJUST_NOTHING 下用 IME 窗口/节点几何计算抬升量。 */
public final class RecordPanelImeInsetsTest {
    private static int checks = 0;

    private RecordPanelImeInsetsTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    private static void eq(int actual, int expected, String label) {
        checks += 1;
        if (actual != expected) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    public static void main(String[] args) {
        // 根窗口 [0,1464]，IME 可见区域 [1054,1560]：重叠为 1464-1054=410。
        check(RecordPanelImeInsets.isUsableImeBounds(0, 1464, 1054, 1560),
                "keyboard bounds smaller than root");
        eq(RecordPanelImeInsets.overlapBottomPx(0, 1464, 1054, 1560), 410,
                "IME overlaps root bottom");
        // IME 已完全在根窗口下方/上方时不抬升。
        eq(RecordPanelImeInsets.overlapBottomPx(0, 1464, 1464, 1560), 0,
                "IME below root");
        eq(RecordPanelImeInsets.overlapBottomPx(0, 1464, 0, 0), 0,
                "empty IME bounds");
        // 全屏 IME frame（Android 9 InputMethod 窗口）不是键盘高度，必须拒绝。
        check(!RecordPanelImeInsets.isUsableImeBounds(0, 1464, 48, 1560),
                "full screen IME frame rejected");
        // 根窗口无效或 IME 覆盖整屏时拒绝。
        check(!RecordPanelImeInsets.isUsableImeBounds(100, 100, 0, 500),
                "zero root height rejected");
        check(!RecordPanelImeInsets.isUsableImeBounds(0, 1464, 0, 1464),
                "IME equal to root rejected");
        // 根窗口位于屏幕底部（导航栏之上）时仍按重叠计算。
        eq(RecordPanelImeInsets.overlapBottomPx(96, 1560, 1050, 1560), 510,
                "root with status offset");

        // 节点树回退：整屏根节点被忽略，键盘控件最小 top 作为键盘上沿。
        int[] tops = {48, 48, 1054, 1160, 1320};
        int[] bottoms = {1560, 1560, 1464, 1464, 1464};
        eq(RecordPanelImeInsets.keyboardTopFromNodes(0, 1464, tops, bottoms), 1054,
                "keyboard top from visible nodes");
        // 上半屏的零散可见节点（如悬浮提示）不得把键盘上沿抬高到屏幕顶部。
        int[] strayTops = {60, 1054};
        int[] strayBottoms = {120, 1464};
        eq(RecordPanelImeInsets.keyboardTopFromNodes(0, 1464, strayTops, strayBottoms), 1054,
                "top-half stray node ignored");
        // 只有整屏节点时无可用几何。
        int[] fullTops = {48};
        int[] fullBottoms = {1560};
        eq(RecordPanelImeInsets.keyboardTopFromNodes(0, 1464, fullTops, fullBottoms), -1,
                "full screen nodes rejected");
        eq(RecordPanelImeInsets.keyboardTopFromNodes(0, 1464, null, null), -1,
                "null nodes rejected");
        System.out.println("RecordPanelImeInsetsTest OK checks=" + checks);
    }
}
