package com.cxincx.rstar;

/** 纯 Java 主类测试：面板整屏逻辑高 API 分支与兜底。 */
public final class RecordPanelDisplayHeightTest {
    private static int checks = 0;

    private RecordPanelDisplayHeightTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    private static void near(double actual, double expected, String label) {
        checks += 1;
        if (Math.abs(actual - expected) > 0.0001) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    public static void main(String[] args) {
        near(RecordPanelDisplayHeight.dp(30, 2400, 1800, 2.5f), 960.0, "API30 modern");
        near(RecordPanelDisplayHeight.dp(34, 2400, 1800, 2.5f), 960.0, "API34 modern");
        near(RecordPanelDisplayHeight.dp(29, 2400, 1800, 2.0f), 900.0, "API29 legacy");
        near(RecordPanelDisplayHeight.dp(28, 0, 1920, 3.0f), 640.0, "API28 legacy");
        near(RecordPanelDisplayHeight.dp(30, 0, 1800, 2.0f), 900.0, "API30 modern fallback");
        near(RecordPanelDisplayHeight.dp(29, 0, 0, 2.0f), 0.0, "missing px");
        near(RecordPanelDisplayHeight.dp(30, 2400, 1800, 0f), 0.0, "zero density");
        near(RecordPanelDisplayHeight.dp(30, 2400, 1800, -1f), 0.0, "negative density");
        System.out.println("RecordPanelDisplayHeightTest OK checks=" + checks);
    }
}
