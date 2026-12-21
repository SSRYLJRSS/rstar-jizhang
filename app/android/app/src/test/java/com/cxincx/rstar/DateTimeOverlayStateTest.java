package com.cxincx.rstar;

/** 纯 Java 主类测试：直接驱动生产 DateTimeOverlayState，手动 javac/java 运行。 */
public final class DateTimeOverlayStateTest {
    private static int checks = 0;

    private DateTimeOverlayStateTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    private static void eq(long actual, long expected, String label) {
        checks += 1;
        if (actual != expected) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    private static DateTimeOverlayState.SessionParams params() {
        return new DateTimeOverlayState.SessionParams(
                1_760_000_000_000L, "zh", true, false, 0d, 24d, 0d, 0d);
    }

    private static void testColdHandshakeAndPick() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        long id = state.beginSession(params());
        eq(id, 1L, "first id");
        check(state.isActive(), "active");
        check(state.hasPendingOpen(), "pending open");
        check(!state.isOpenSent(), "not sent yet");
        check(state.getPhase() == DateTimeOverlayState.Phase.LOADING, "loading");
        eq(state.takeOpenToSend(), 0L, "cold not ready");
        state.markDartStarted();
        eq(state.onOverlayReady(), 1L, "ready sends open");
        check(state.isOpenSent(), "open sent");
        check(!state.hasPendingOpen(), "pending cleared");
        eq(state.onOverlayReady(), 0L, "no duplicate replay");
        check(state.onInteractive(1L), "interactive accepted");
        check(!state.onInteractive(1L), "interactive duplicate ignored");
        check(state.getPhase() == DateTimeOverlayState.Phase.SHEET_INTERACTIVE, "interactive phase");
        check(state.onShown(1L), "shown accepted");
        check(!state.onShown(1L), "shown duplicate ignored");
        check(state.onClosing(1L), "closing accepted");
        check(!state.onClosing(1L), "closing duplicate ignored");
        check(state.getPhase() == DateTimeOverlayState.Phase.CLOSING, "closing phase");
        DateTimeOverlayState.Cleanup cleanup = state.onPicked(1L);
        check(cleanup != null, "picked cleanup");
        check(cleanup.reason == DateTimeOverlayState.CleanupReason.PICKED, "picked reason");
        eq(cleanup.abortSessionId, 0L, "normal picked no abort");
        check(!cleanup.startupFailed, "not startup failed");
        check(cleanup.phaseBeforeCleanup == DateTimeOverlayState.Phase.CLOSING, "cleanup phase");
        check(cleanup.openSentBeforeCleanup, "cleanup openSent");
        check(cleanup.dartReadyBeforeCleanup, "cleanup dartReady");
        eq(cleanup.token, 1L, "cleanup token");
        check(state.onPicked(1L) == null, "second picked ignored");
        check(!state.isActive(), "idle after picked");
        check(state.getPhase() == DateTimeOverlayState.Phase.IDLE, "idle phase");
        check(state.dispatchBack().action == DateTimeOverlayState.BackAction.NONE, "back idle");
    }

    private static void testBusyBeginIgnored() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        long id = state.beginSession(params());
        eq(id, 1L, "first");
        eq(state.beginSession(params()), 0L, "second begin ignored");
        eq(state.getActiveSessionId(), 1L, "active stays 1");
    }

    private static void testWarmOpenAndNewSessionId() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.markDartStarted();
        eq(state.onOverlayReady(), 0L, "ready without session");
        long id = state.beginSession(params());
        eq(id, 1L, "id 1");
        eq(state.takeOpenToSend(), 1L, "warm open sends immediately");
        check(state.isOpenSent(), "sent");
        eq(state.onOverlayReady(), 0L, "no replay");
        check(state.onClosing(1L), "closing");
        DateTimeOverlayState.Cleanup c = state.onCancelled(1L);
        check(c != null && c.reason == DateTimeOverlayState.CleanupReason.CANCELLED, "cancel cleanup");
        eq(state.beginSession(params()), 2L, "next session id increments");
    }

    private static void testDirectCancelBeforeAndAfterOpenSent() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        long id = state.beginSession(params());
        eq(id, 1L, "id");
        DateTimeOverlayState.Cleanup before = state.cancelDirect();
        check(before != null, "cancel before sent cleanup");
        check(before.reason == DateTimeOverlayState.CleanupReason.DIRECT_CANCEL, "direct reason");
        eq(before.abortSessionId, 0L, "no abort before open sent");
        check(!before.openSentBeforeCleanup, "cleanup saw unsent");
        check(state.cancelDirect() == null, "idempotent cancel");
        eq(state.onOverlayReady(), 0L, "late ready must not replay cancelled session");

        DateTimeOverlayState state2 = new DateTimeOverlayState();
        state2.beginSession(params());
        state2.markDartStarted();
        eq(state2.onOverlayReady(), 1L, "cold open sent");
        DateTimeOverlayState.Cleanup after = state2.cancelDirect();
        check(after != null, "cancel after sent cleanup");
        eq(after.abortSessionId, 1L, "abort session before removal");
        check(after.openSentBeforeCleanup, "cleanup saw sent");
        check(state2.cancelDirect() == null, "second cancel ignored");
    }

    private static void testDispatchBackMatrix() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        check(state.dispatchBack().action == DateTimeOverlayState.BackAction.NONE, "idle back none");

        state.beginSession(params());
        DateTimeOverlayState.BackDecision pendingBack = state.dispatchBack();
        check(
                pendingBack.action == DateTimeOverlayState.BackAction.DIRECT_CANCEL,
                "back before open sent cancels locally");
        check(pendingBack.cleanup != null, "local cancel cleanup");
        eq(pendingBack.cleanup.abortSessionId, 0L, "no dart abort for unsent open");
        check(!state.isActive(), "idle after unsent back cancel");

        state.beginSession(params());
        state.markDartStarted();
        eq(state.onOverlayReady(), 2L, "session 2 open sent");
        DateTimeOverlayState.BackDecision sentBack = state.dispatchBack();
        check(
                sentBack.action == DateTimeOverlayState.BackAction.SEND_BACK,
                "back with open sent forwards to dart");
        eq(sentBack.sessionId, 2L, "back session id");
        check(sentBack.cleanup == null, "no cleanup before dart responds");
        check(state.getPhase() == DateTimeOverlayState.Phase.LOADING, "phase unchanged");
        check(state.onClosing(2L), "dart closing");
        DateTimeOverlayState.BackDecision closingBack = state.dispatchBack();
        check(
                closingBack.action == DateTimeOverlayState.BackAction.IGNORE,
                "back in closing ignored");
        check(closingBack.cleanup == null, "closing back does not cleanup");
        check(state.isActive(), "stays active while closing");
        check(state.onCancelled(2L) != null, "dart cancelled cleans");

        state.beginSession(params());
        eq(state.takeOpenToSend(), 3L, "warm session 3 send");
        check(state.onInteractive(3L), "interactive");
        check(
                state.dispatchBack().action == DateTimeOverlayState.BackAction.SEND_BACK,
                "interactive back forwards");
    }

    private static void testStartupTimeout() {
        DateTimeOverlayState cold = new DateTimeOverlayState();
        cold.beginSession(params());
        cold.markDartStarted();
        DateTimeOverlayState.Cleanup coldTimeout = cold.timeoutStartup(1L);
        check(coldTimeout != null, "cold timeout cleanup");
        check(coldTimeout.reason == DateTimeOverlayState.CleanupReason.START_TIMEOUT, "reason");
        check(coldTimeout.startupFailed, "startup failed toast");
        eq(coldTimeout.abortSessionId, 0L, "no abort for openSent=false");
        check(coldTimeout.engineUnhealthy, "cold not ready engine unhealthy");
        check(cold.isEngineUnhealthy() && cold.needsEngineRebuild(), "needs rebuild");
        check(cold.timeoutStartup(1L) == null, "timeout idempotent");
        eq(cold.onOverlayReady(), 0L, "late ready no replay");
        cold.resetEngine();
        check(!cold.isDartStarted() && !cold.isDartReady() && !cold.isEngineUnhealthy(), "reset");
        eq(cold.beginSession(params()), 2L, "retry new session id");

        DateTimeOverlayState interactive = new DateTimeOverlayState();
        interactive.beginSession(params());
        interactive.markDartStarted();
        eq(interactive.onOverlayReady(), 1L, "open sent");
        check(interactive.onInteractive(1L), "interactive");
        check(interactive.timeoutStartup(1L) == null, "startup timeout disabled after interactive");
        check(interactive.isActive(), "still active");

        DateTimeOverlayState warm = new DateTimeOverlayState();
        warm.markDartStarted();
        warm.onOverlayReady();
        warm.beginSession(params());
        eq(warm.takeOpenToSend(), 1L, "warm open");
        DateTimeOverlayState.Cleanup warmTimeout = warm.timeoutStartup(1L);
        check(warmTimeout != null, "warm timeout cleanup");
        eq(warmTimeout.abortSessionId, 1L, "warm timeout aborts openSent session");
        check(warmTimeout.startupFailed, "warm timeout toast");
        check(!warmTimeout.engineUnhealthy, "ready engine stays healthy");
        check(!warm.needsEngineRebuild(), "no rebuild for healthy engine");
        eq(warm.takeOpenToSend(), 0L, "late take does not replay timed-out session");
        eq(warm.beginSession(params()), 2L, "immediate retry gets new session");
        eq(warm.takeOpenToSend(), 2L, "warm retry sends only new session");
        check(warm.onInteractive(2L), "new session interactive once");
    }

    private static void testCloseTimeout() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.beginSession(params());
        state.markDartStarted();
        eq(state.onOverlayReady(), 1L, "open sent");
        check(state.timeoutClosing(1L) == null, "close timeout only in closing");
        check(state.onInteractive(1L), "interactive");
        check(state.onClosing(1L), "closing");
        DateTimeOverlayState.Cleanup c = state.timeoutClosing(1L);
        check(c != null && c.reason == DateTimeOverlayState.CleanupReason.CLOSE_TIMEOUT, "close timeout");
        eq(c.abortSessionId, 1L, "close timeout aborts before removal");
        check(!c.startupFailed, "close timeout no toast");
        check(state.timeoutClosing(1L) == null, "close timeout once");
        check(state.onPicked(1L) == null, "late picked ignored");
    }

    private static void testTerminalPhaseRules() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.beginSession(params());
        state.markDartStarted();
        eq(state.onOverlayReady(), 1L, "open sent");
        check(state.onPicked(1L) == null, "picked requires closing");
        check(state.onInteractive(1L), "interactive");
        check(state.onPicked(1L) == null, "picked requires closing in interactive");
        check(state.onCancelled(1L) == null, "cancelled requires closing in interactive");
        // No-route launching cancel is allowed: new session in LOADING with openSent.
        DateTimeOverlayState noRoute = new DateTimeOverlayState();
        noRoute.beginSession(params());
        noRoute.markDartStarted();
        eq(noRoute.onOverlayReady(), 1L, "open sent");
        DateTimeOverlayState.Cleanup c = noRoute.onCancelled(1L);
        check(c != null && c.reason == DateTimeOverlayState.CleanupReason.CANCELLED, "launching cancel");

        DateTimeOverlayState interactive = new DateTimeOverlayState();
        interactive.beginSession(params());
        interactive.markDartStarted();
        eq(interactive.onOverlayReady(), 1L, "open");
        check(interactive.onInteractive(1L), "interactive");
        check(interactive.onCancelled(1L) == null, "interactive cancel without closing rejected");
        check(interactive.onClosing(1L), "closing");
        check(interactive.onPicked(99L) == null, "stale picked ignored");
        check(interactive.onCancelled(99L) == null, "stale cancelled ignored");
        check(interactive.onClosing(99L) == false, "stale closing ignored");
        DateTimeOverlayState.Cleanup picked = interactive.onPicked(1L);
        check(picked != null && picked.reason == DateTimeOverlayState.CleanupReason.PICKED, "picked");
        check(interactive.onCancelled(1L) == null, "duplicate terminal ignored");
    }

    private static void testShownAndStaleEvents() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.beginSession(params());
        check(state.onShown(1L), "shown allowed in launching");
        check(!state.onShown(1L), "shown once");
        state.markDartStarted();
        eq(state.onOverlayReady(), 1L, "open");
        check(state.onClosing(1L), "closing");
        eq(state.beginSession(params()), 0L, "cannot start while closing");
        DateTimeOverlayState.Cleanup c = state.cancelDirect();
        check(c != null, "closing direct cancel");
        eq(c.abortSessionId, 1L, "closing direct cancel aborts openSent");
        eq(state.beginSession(params()), 2L, "new session id after cleanup");
        check(!state.onInteractive(1L), "old interactive ignored");
        check(!state.onShown(1L), "old shown ignored");
        check(!state.onClosing(1L), "old closing ignored");
        check(state.onPicked(1L) == null, "old picked ignored");
        check(state.onCancelled(1L) == null, "old cancelled ignored");
        check(state.onInteractive(2L), "new interactive accepted");
        check(state.onShown(2L), "shown allowed in interactive");
    }

    private static void testShownInInteractiveAndClosing() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.beginSession(params());
        state.markDartStarted();
        eq(state.onOverlayReady(), 1L, "open");
        check(state.onInteractive(1L), "interactive");
        check(state.onShown(1L), "shown allowed in interactive");
        check(state.onClosing(1L), "closing");
        check(!state.onShown(1L), "shown rejected in closing");
    }

    private static void testEngineUnhealthyOnError() {
        DateTimeOverlayState state = new DateTimeOverlayState();
        state.markDartStarted();
        state.markEngineUnhealthy();
        check(state.needsEngineRebuild(), "execute error needs rebuild");
        state.resetEngine();
        check(!state.isDartStarted() && !state.isDartReady(), "reset flags");
        check(!state.needsEngineRebuild(), "reset unhealthy");
    }

    public static void main(String[] args) {
        testColdHandshakeAndPick();
        testBusyBeginIgnored();
        testWarmOpenAndNewSessionId();
        testDirectCancelBeforeAndAfterOpenSent();
        testDispatchBackMatrix();
        testStartupTimeout();
        testCloseTimeout();
        testTerminalPhaseRules();
        testShownAndStaleEvents();
        testShownInInteractiveAndClosing();
        testEngineUnhealthyOnError();
        System.out.println("DateTimeOverlayStateTest: PASS (" + checks + " checks)");
    }
}
