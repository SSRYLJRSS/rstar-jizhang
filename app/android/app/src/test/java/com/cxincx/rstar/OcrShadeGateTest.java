package com.cxincx.rstar;

/**
 * {@link OcrShadeGate} 的纯逻辑回归，可在任意 JDK 上直接运行（无 Android/JUnit 依赖）：
 *
 * <pre>
 * javac -d out \
 *   app/android/app/src/main/java/com/cxincx/rstar/OcrShadeGate.java \
 *   app/android/app/src/test/java/com/cxincx/rstar/OcrShadeGateTest.java
 * java -cp out com.cxincx.rstar.OcrShadeGateTest
 * </pre>
 */
public final class OcrShadeGateTest {

    private static void check(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void dismissScheduleOnly() {
        OcrShadeGate gate = new OcrShadeGate();
        check(gate.onSample(0L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "t=0 should request dismiss");
        check(gate.onSample(100L) == OcrShadeGate.ACTION_NONE,
                "no action before next scheduled dismiss");
        check(gate.onSample(180L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "second dismiss at schedule");
        check(gate.onSample(420L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "third dismiss at schedule");
        check(gate.onSample(700L) == OcrShadeGate.ACTION_NONE,
                "no action between retries");
        check(gate.onSample(1000L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "dismiss retry due later in the schedule");
        check(gate.onSample(1200L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "retry continues while shade may still be open");
        check(gate.onSample(1700L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "later scheduled dismiss fires");
        check(gate.onSample(2400L) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "last scheduled dismiss fires");
        check(gate.onSample(2999L) == OcrShadeGate.ACTION_NONE,
                "no action after last dismiss schedule");
    }

    private static void largeGapEmitsSingleDismiss() {
        OcrShadeGate gate = new OcrShadeGate();
        int actions = gate.onSample(1700L);
        check(actions == OcrShadeGate.ACTION_DISMISS_SHADE,
                "large gap coalesces due dismisses");
        check(gate.onSample(1701L) == OcrShadeGate.ACTION_NONE,
                "coalesced schedule advances past all due slots");
    }

    private static void onlyDismissActionsEver() {
        OcrShadeGate gate = new OcrShadeGate();
        for (long t = 0L; t <= OcrShadeGate.TIMEOUT_MS + 500L; t += 50L) {
            int actions = gate.onSample(t);
            check((actions & ~OcrShadeGate.ACTION_DISMISS_SHADE) == 0,
                    "shade gate must only ever request dismiss at t=" + t);
        }
    }

    private static void timeoutBoundary() {
        check(!OcrShadeGate.timedOut(0L), "zero elapsed is not timeout");
        check(!OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS - 1L), "just before timeout");
        check(OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS), "timeout boundary inclusive");
        check(OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS + 100L), "past timeout");
    }

    public static void main(String[] args) {
        dismissScheduleOnly();
        largeGapEmitsSingleDismiss();
        onlyDismissActionsEver();
        timeoutBoundary();
        System.out.println("OcrShadeGateTest PASS");
    }
}
