package com.cxincx.rstar;

/** DevCaptureConfig 纯 JVM 回归：深度/节点钳制、默认值与 800ms 软限时。 */
public final class DevCaptureConfigTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void depthClampAndDefault() {
        check(
                DevCaptureConfig.DEFAULT_DEPTH == 24,
                "default depth must be 24");
        check(DevCaptureConfig.MAX_DEPTH == 64, "max depth must be 64");
        check(DevCaptureConfig.parseDepth(null) == 24, "null depth -> default 24");
        check(DevCaptureConfig.parseDepth("") == 24, "empty depth -> default 24");
        check(DevCaptureConfig.parseDepth("abc") == 24, "non-numeric -> default 24");
        check(DevCaptureConfig.parseDepth("24") == 24, "explicit 24");
        check(DevCaptureConfig.parseDepth("1") == 1, "min depth 1");
        check(DevCaptureConfig.parseDepth("64") == 64, "max depth 64");
        check(DevCaptureConfig.parseDepth("0") == 1, "0 clamps to 1");
        check(DevCaptureConfig.parseDepth("-12") == 1, "-12 clamps to 1");
        check(DevCaptureConfig.parseDepth("65") == 64, "65 clamps to 64");
        check(DevCaptureConfig.parseDepth("9999") == 64, "9999 clamps to 64");
        check(DevCaptureConfig.clampDepth(24) == 24, "clamp keeps 24");
    }

    private static void maxNodesClampAndDefault() {
        check(
                DevCaptureConfig.DEFAULT_MAX_NODES == 400,
                "default maxNodes must be 400");
        check(DevCaptureConfig.MAX_NODES == 800, "max maxNodes must be 800");
        check(DevCaptureConfig.parseMaxNodes(null) == 400, "null maxNodes -> 400");
        check(DevCaptureConfig.parseMaxNodes("") == 400, "empty maxNodes -> 400");
        check(DevCaptureConfig.parseMaxNodes("x") == 400, "non-numeric maxNodes -> 400");
        check(DevCaptureConfig.parseMaxNodes("400") == 400, "explicit 400");
        check(DevCaptureConfig.parseMaxNodes("800") == 800, "explicit 800");
        check(DevCaptureConfig.parseMaxNodes("0") == 1, "0 maxNodes clamps to 1");
        check(DevCaptureConfig.parseMaxNodes("-5") == 1, "-5 maxNodes clamps to 1");
        check(DevCaptureConfig.parseMaxNodes("801") == 800, "801 clamps to 800");
        check(DevCaptureConfig.parseMaxNodes("99999") == 800, "99999 clamps to 800");
    }

    private static void timeBudgetBoundary() {
        check(DevCaptureConfig.TIME_BUDGET_MS == 800L, "time budget must be 800ms");
        check(!DevCaptureConfig.exceededTimeBudget(0L), "0ms within budget");
        check(!DevCaptureConfig.exceededTimeBudget(799L), "799ms within budget");
        check(DevCaptureConfig.exceededTimeBudget(800L), "800ms hits budget");
        check(DevCaptureConfig.exceededTimeBudget(801L), "801ms exceeds budget");
    }

    public static void main(String[] args) {
        depthClampAndDefault();
        maxNodesClampAndDefault();
        timeBudgetBoundary();
        System.out.println("DevCaptureConfigTest PASS (" + checks + " checks)");
    }
}
