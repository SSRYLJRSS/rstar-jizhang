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

    private static void dismissScheduleAndNoBack() {
        OcrShadeGate gate = new OcrShadeGate();
        check(gate.onSample(0L, false, false) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "t=0 should request dismiss");
        check(gate.onSample(100L, false, false) == OcrShadeGate.ACTION_NONE,
                "no action before next scheduled dismiss");
        check(gate.onSample(180L, false, false) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "second dismiss at schedule");
        check(gate.onSample(420L, false, false) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "third dismiss at schedule");
        check(gate.onSample(700L, false, false) == OcrShadeGate.ACTION_NONE,
                "no action between retries");
        int at1000 = gate.onSample(1000L, false, false);
        check(at1000 == OcrShadeGate.ACTION_DISMISS_SHADE,
                "dismiss retry due while no overlay evidence");
        check((at1000 & OcrShadeGate.ACTION_BACK) == 0,
                "no back without overlay evidence");
        check(!gate.isBackSent(), "back must not be sent without evidence");
        check(gate.onSample(1200L, false, false) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "retry continues while shade may still be open");
    }

    private static void backOnlyOnceAndOnlyWithEvidence() {
        OcrShadeGate gate = new OcrShadeGate();
        int at900 = gate.onSample(OcrShadeGate.BACK_AFTER_MS, false, true);
        check(at900 == (OcrShadeGate.ACTION_DISMISS_SHADE | OcrShadeGate.ACTION_BACK),
                "dismiss and back may fire in the same sample");
        check(gate.isBackSent(), "back flag set");
        int later = gate.onSample(1400L, false, true);
        check((later & OcrShadeGate.ACTION_BACK) == 0, "back must fire at most once");
        check(later == OcrShadeGate.ACTION_DISMISS_SHADE, "scheduled dismiss still retried");
        check(gate.onSample(2400L, false, true) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "last scheduled dismiss fires");
        check(gate.onSample(2999L, false, true) == OcrShadeGate.ACTION_NONE,
                "no action after last dismiss schedule");
    }

    private static void activeAppSuppressesBackOnly() {
        OcrShadeGate gate = new OcrShadeGate();
        check(gate.onSample(0L, true, true) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "dismiss retry is harmless even with active app window");
        check(gate.onSample(200L, true, true) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "scheduled dismiss still advances");
        check(gate.onSample(OcrShadeGate.BACK_AFTER_MS, true, true)
                        == OcrShadeGate.ACTION_DISMISS_SHADE,
                "never send back while app window is active");
        check(!gate.isBackSent(), "back stays unsent while app active");
        int withBack = gate.onSample(1000L, false, true);
        check((withBack & OcrShadeGate.ACTION_BACK) != 0,
                "back becomes available once no app window is active");
    }

    private static void activeAppAfterBackDoesNotResend() {
        OcrShadeGate gate = new OcrShadeGate();
        int actions = gate.onSample(OcrShadeGate.BACK_AFTER_MS, false, true);
        check((actions & OcrShadeGate.ACTION_BACK) != 0, "back sent once");
        check(gate.onSample(1000L, true, false) == OcrShadeGate.ACTION_NONE,
                "no due action while app active between retries");
        check(gate.onSample(1200L, false, true) == OcrShadeGate.ACTION_DISMISS_SHADE,
                "only dismiss remains after app loses focus again");
    }

    private static void foregroundSignalSuppressesNoActiveWindowBack() {
        OcrShadeGate gate = new OcrShadeGate();
        int actions = gate.onSample(OcrShadeGate.BACK_AFTER_MS, true, true);
        check(actions == OcrShadeGate.ACTION_DISMISS_SHADE,
                "no-active-window overlay evidence must not send back with foreground signal");
        check(!gate.isBackSent(), "back stays unsent");
        int later = gate.onSample(1200L, true, true);
        check(later == OcrShadeGate.ACTION_DISMISS_SHADE,
                "scheduled dismiss retry continues without back");
    }

    private static void largeGapEmitsSingleDismiss() {
        OcrShadeGate gate = new OcrShadeGate();
        int actions = gate.onSample(1700L, false, true);
        check(actions == (OcrShadeGate.ACTION_DISMISS_SHADE | OcrShadeGate.ACTION_BACK),
                "large gap coalesces due dismisses and still allows one back");
        check(gate.onSample(1701L, false, true) == OcrShadeGate.ACTION_NONE,
                "coalesced schedule advances past all due slots");
    }

    private static void timeoutBoundary() {
        check(!OcrShadeGate.timedOut(0L), "zero elapsed is not timeout");
        check(!OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS - 1L), "just before timeout");
        check(OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS), "timeout boundary inclusive");
        check(OcrShadeGate.timedOut(OcrShadeGate.TIMEOUT_MS + 100L), "past timeout");
        check(OcrShadeGate.BACK_AFTER_MS < OcrShadeGate.TIMEOUT_MS,
                "back fallback leaves time to observe foreground recovery");
    }

    public static void main(String[] args) {
        dismissScheduleAndNoBack();
        backOnlyOnceAndOnlyWithEvidence();
        activeAppSuppressesBackOnly();
        activeAppAfterBackDoesNotResend();
        foregroundSignalSuppressesNoActiveWindowBack();
        largeGapEmitsSingleDismiss();
        timeoutBoundary();
        System.out.println("OcrShadeGateTest PASS");
    }
}
