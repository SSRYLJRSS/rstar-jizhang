package com.cxincx.rstar;

/** DevOcrErrors 纯 JVM 回归：错误码集合、门控顺序与截图失败映射。 */
public final class DevOcrErrorsTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void requiredCodesExist() {
        String[] required = {
            "api_below_31",
            "no_arm64",
            "secure_window",
            "keyguard_locked",
            "busy",
            "service_disconnected",
        };
        for (String code : required) {
            check(DevOcrErrors.isKnown(code), "known OCR error " + code);
        }
        check(DevOcrErrors.isKnown(DevOcrErrors.ENGINE_UNAVAILABLE), "engine error known");
        check(!DevOcrErrors.isKnown("nope"), "unknown OCR error rejected");
        check(!DevOcrErrors.isKnown(null), "null OCR error rejected");
    }

    private static void precheckOrdering() {
        check(
                "api_below_31"
                        .equals(
                                DevOcrErrors.precheck(
                                        30, false, true, false, true, true)),
                "API below 31 wins first");
        check(
                "no_arm64"
                        .equals(
                                DevOcrErrors.precheck(
                                        31, false, true, false, true, true)),
                "arm64 gate before engine/service");
        check(
                "engine_unavailable"
                        .equals(
                                DevOcrErrors.precheck(
                                        31, true, true, false, true, true)),
                "engine gate before service");
        check(
                "service_disconnected"
                        .equals(
                                DevOcrErrors.precheck(
                                        31, true, false, false, true, true)),
                "service gate before keyguard");
        check(
                "keyguard_locked"
                        .equals(
                                DevOcrErrors.precheck(
                                        31, true, false, true, true, true)),
                "keyguard gate before busy");
        check(
                "busy"
                        .equals(
                                DevOcrErrors.precheck(
                                        31, true, false, true, false, true)),
                "busy is last gate");
        check(
                DevOcrErrors.precheck(31, true, false, true, false, false) == null,
                "all gates pass returns null");
        check(
                DevOcrErrors.precheck(34, true, false, true, false, false) == null,
                "newer API passes");
    }

    private static void captureFailureMapping() {
        check(
                "secure_window"
                        .equals(DevOcrErrors.captureFailure(true, true, true)),
                "secure window outranks others");
        check(
                "service_disconnected"
                        .equals(DevOcrErrors.captureFailure(false, true, true)),
                "no access maps to service disconnected");
        check(
                "busy".equals(DevOcrErrors.captureFailure(false, false, true)),
                "interval short maps to busy");
        check(
                "capture_failed"
                        .equals(DevOcrErrors.captureFailure(false, false, false)),
                "unknown failure maps to capture_failed");
    }

    private static void preBusyGateOrdering() {
        check(
                "api_below_31".equals(DevOcrErrors.preBusyGate(30, false)),
                "pre-busy API gate wins first");
        check(
                "no_arm64".equals(DevOcrErrors.preBusyGate(31, false)),
                "pre-busy ABI gate");
        check(
                DevOcrErrors.preBusyGate(31, true) == null,
                "pre-busy gate passes on supported device");
    }

    public static void main(String[] args) {
        requiredCodesExist();
        precheckOrdering();
        captureFailureMapping();
        preBusyGateOrdering();
        System.out.println("DevOcrErrorsTest PASS (" + checks + " checks)");
    }
}
