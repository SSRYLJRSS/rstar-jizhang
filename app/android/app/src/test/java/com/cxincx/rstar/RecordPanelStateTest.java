package com.cxincx.rstar;

/** 纯 Java 主类测试：直接驱动生产 RecordPanelState，手动 javac/java 运行。 */
public final class RecordPanelStateTest {
    private static int checks = 0;

    private RecordPanelStateTest() {}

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

    private static void eqStr(String actual, String expected, String label) {
        checks += 1;
        if (expected == null ? actual != null : !expected.equals(actual)) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    private static RecordPanelState.SaveSnapshot snapshot(long categoryId, boolean explicit) {
        return new RecordPanelState.SaveSnapshot(
                1L, 1234L, categoryId, 10L, 0L, "synthetic remark",
                new long[] {1L, 2L}, 1_760_000_000_000L, "2025-10-09", 7L,
                "[{\"photoId\":1}]", explicit);
    }

    private static RecordPanelState.CommandRequest saveReq(long sid, long reqId) {
        return new RecordPanelState.CommandRequest(
                sid, reqId, "save", snapshot(5L, true), null);
    }

    private static RecordPanelState.Effects startLoading(RecordPanelState s, long draftId,
            boolean quick, long requestedAt) {
        RecordPanelState.Effects e = s.startSession(draftId, quick, requestedAt, requestedAt + 50);
        check(e.sessionStarted, "session started");
        check(s.getPhase() == RecordPanelState.Phase.LOADING, "phase loading");
        check(!e.sendOpen, "no open before shell");
        eq(e.sessionId, s.getSessionId(), "session id effect");
        return e;
    }

    private static long coldToInteractive(RecordPanelState s, long draftId, boolean quick,
            long base) {
        RecordPanelState.Effects start = s.startSession(draftId, quick, base, base + 20);
        long sid = start.sessionId;
        check(!s.canStartEngine(sid), "cannot start engine before shell");
        RecordPanelState.Effects shell = s.onShellRendered(sid, base + 50);
        check(shell.startEngine, "shell render requests engine");
        check(s.isShellRendered(), "shell flag");
        eq(s.getLoadingVisibleAtMs(), base + 50, "loading metrics");
        check(s.canStartEngine(sid), "can start engine after shell");
        check(!s.onShellRendered(sid, base + 51).startEngine, "shell rendered once");
        RecordPanelState.Effects attached = s.onEngineAttached(sid, true, base + 60);
        eq(attached.sessionId, sid, "attached session");
        check(!attached.sendOpen, "no open before overlayReady");
        check(s.isEngineCreated(), "engine created");
        check(!s.isEngineReady(), "cold not ready");
        RecordPanelState.Effects ready = s.onOverlayReady(base + 100);
        check(ready.sendOpen, "overlay ready sends open");
        eq(ready.sessionId, sid, "open session");
        eq(s.getEngineReadyAtMs(), base + 100, "engine ready metric");
        eq(s.getOpenSentAtMs(), base + 100, "open sent metric");
        check(s.isOpenSent(), "open sent");
        RecordPanelState.Effects dupReady = s.onOverlayReady(base + 101);
        check(!dupReady.sendOpen, "overlay ready once");
        RecordPanelState.Effects interactive = s.onInteractive(sid, base + 180);
        check(interactive.removeLoadingShell, "interactive removes loading shell");
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE, "interactive phase");
        eq(s.getInteractiveAtMs(), base + 180, "interactive metric");
        return sid;
    }

    private static void testColdFirstFrameOrderAndMetrics() {
        RecordPanelState s = new RecordPanelState();
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "initial hidden");
        check(!s.canStartEngine(0L), "no engine without session");

        RecordPanelState.Effects start = s.startSession(101L, false, 1_000L, 1_040L);
        long sid = start.sessionId;
        eq(sid, 1L, "first session id");
        eq(s.getDraftId(), 101L, "draft id");
        check(!s.isQuick(), "auto mode");
        check(!s.canStartEngine(sid), "shell not rendered yet");
        check(!s.onShellRendered(sid + 1L, 1_050L).startEngine, "stale shell ignored");
        check(!s.onEngineAttached(sid, true, 1_050L).sendOpen, "attach before shell ignored");
        check(s.getLoadingVisibleAtMs() == 0L, "loading not recorded yet");

        RecordPanelState.Effects shell = s.onShellRendered(sid, 1_100L);
        check(shell.startEngine, "shell first frame starts engine");
        check(shell.sessionId == sid, "shell session id");
        eq(s.getLoadingVisibleAtMs(), 1_100L, "loadingVisible recorded");
        check(s.canStartEngine(sid), "engine allowed after shell");
        check(s.getEngineReadyAtMs() == 0L, "engine not ready yet");
        check(!s.isOpenSent(), "open not sent yet");
        check(!s.onInteractive(sid, 1_120L).removeLoadingShell, "interactive before open dropped");
        check(s.getPhase() == RecordPanelState.Phase.LOADING, "still loading");
        check(!s.onOverlayReady(1_120L).sendOpen, "overlayReady before attach dropped");

        check(!s.onEngineAttached(sid, true, 1_150L).sendOpen, "attach does not send open cold");
        check(s.isEngineCreated(), "engine created");
        check(!s.isEngineReady(), "cold engine not ready");
        check(!s.isEngineUsable(), "cold unattached engine not usable");
        check(!s.takeOpenToSend(sid, 1_160L).sendOpen, "takeOpen not ready before overlayReady");
        check(!s.canStartEngine(sid), "engine already created cannot start twice");
        RecordPanelState s2 = new RecordPanelState();
        long sid2 = s2.startSession(101L, false, 1_000L, 0L).sessionId;
        s2.onShellRendered(sid2, 1_100L);
        s2.onEngineAttached(sid2, true, 1_150L);
        RecordPanelState.Effects ready = s2.onOverlayReady(1_170L);
        check(ready.sendOpen, "overlayReady triggers open once");
        eq(ready.sessionId, sid2, "open carries session");
        eq(s2.getEngineReadyAtMs(), 1_170L, "engineReady metric");
        eq(s2.getOpenSentAtMs(), 1_170L, "openSent metric");
        check(s2.isOpenSent(), "openSent flag");
        check(!s2.onOverlayReady(1_180L).sendOpen, "duplicate overlayReady dropped");
        check(!s2.onInteractive(sid2 + 5L, 1_300L).removeLoadingShell, "stale interactive dropped");
        RecordPanelState.Effects firstFrame = s2.onInteractive(sid2, 1_380L);
        check(firstFrame.removeLoadingShell, "first real frame accepted");
        check(!s2.onInteractive(sid2, 1_400L).removeLoadingShell, "second interactive dropped");
        eq(s2.getInteractiveAtMs(), 1_380L, "interactive metric");
        eq(s2.getLoadingVisibleAtMs() - s2.getPanelRequestedAtMs(), 100L,
                "loadingVisible - panelRequested separated");
        eq(s2.getInteractiveAtMs() - s2.getLoadingVisibleAtMs(), 280L,
                "interactive - loadingVisible separated");
        eq(s2.getEngineReadyAtMs() - s2.getLoadingVisibleAtMs(), 70L,
                "engineReady - loadingVisible");
        check(s2.isEngineUsable(), "engine usable after interactive");
        check(s2.canSendAppearanceChanged(), "appearance allowed in interactive");
        s2.markPayloadReady(sid2, 1_045L);
        eq(s2.getPayloadReadyAtMs(), 1_045L, "payload ready recorded");
        s2.markPayloadReady(sid2, 1_099L);
        eq(s2.getPayloadReadyAtMs(), 1_045L, "payload ready recorded once");
        s2.markPayloadReady(sid2 + 1L, 1_099L);
        eq(s2.getPayloadReadyAtMs(), 1_045L, "stale payload ready ignored");
    }

    private static void testWarmReuseHandshake() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 10L, false, 1_000L);
        RecordPanelState.CommandDecision dismiss =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 1L, "dismiss"), 2_000L);
        check(dismiss.accepted && dismiss.effects.sendClose, "dismiss graceful close");
        check(s.getPhase() == RecordPanelState.Phase.CLOSING, "closing phase");
        s.onCloseAck(sid, 2_050L);
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after ack");
        check(s.isEngineReady(), "healthy engine stays ready for warm reuse");

        RecordPanelState.Effects start = s.startSession(20L, true, 3_000L, 3_020L);
        long sid2 = start.sessionId;
        check(sid2 > sid, "new session id");
        check(s.isQuick(), "quick mode");
        check(s.isEngineReady(), "warm ready inherited");
        check(!s.canStartEngine(sid2), "warm still waits shell first");
        RecordPanelState.Effects shell = s.onShellRendered(sid2, 3_050L);
        check(shell.startEngine, "engine reuse requested after shell");
        RecordPanelState.Effects attached = s.onEngineAttached(sid2, false, 3_060L);
        check(!attached.sendOpen, "warm attach waits explicit open");
        eq(s.getEngineReadyAtMs(), 3_060L, "warm engineReady timestamp");
        check(!s.onOverlayReady(3_070L).sendOpen, "warm engine does not need overlayReady");
        RecordPanelState.Effects open = s.takeOpenToSend(sid2, 3_070L);
        check(open.sendOpen, "warm engine sends open directly");
        eq(s.getOpenSentAtMs(), 3_070L, "warm open timestamp");
        check(!s.takeOpenToSend(sid2, 3_080L).sendOpen, "open only once");
        check(s.onInteractive(sid2, 3_200L).removeLoadingShell, "warm interactive");
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE, "warm interactive phase");
    }

    private static void testLoadingCancelTimerAndNotify() {
        RecordPanelState s = new RecordPanelState();
        long sid = startLoading(s, 55L, false, 100L).sessionId;
        RecordPanelState.Effects showCancel =
                s.onTimer(RecordPanelState.TimerKind.LOADING_CANCEL, sid, 1_600L);
        check(showCancel.showLoadingCancel, "cancel shown after 1500ms");
        check(s.isCancelVisible(), "cancel visible flag");
        check(!s.onTimer(RecordPanelState.TimerKind.LOADING_CANCEL, sid, 1_600L)
                .showLoadingCancel, "cancel shown once");
        check(!s.onTimer(RecordPanelState.TimerKind.LOADING_CANCEL, sid + 9L, 1_600L)
                .showLoadingCancel, "stale session timer ignored");
        RecordPanelState.A11ySpec loading = s.getA11ySpec();
        check(loading.loadingCancelVisible, "a11y cancel visible");
        check(loading.loadingCancel == RecordPanelState.A11yImportance.YES,
                "a11y cancel YES");
        check(loading.loadingShell == RecordPanelState.A11yImportance.NO,
                "a11y loading container NO");
        check(loading.root == RecordPanelState.A11yImportance.NO, "a11y root NO loading");
        check(loading.scrim == RecordPanelState.A11yImportance.NO, "a11y scrim NO loading");

        RecordPanelState.Effects cancel = s.cancelLoading(1_700L);
        check(cancel.releaseFull, "loading cancel full release");
        check(cancel.cleanupStaging, "loading cancel cleans staging");
        check(cancel.notifyDraftPending, "auto draft notified on loading cancel");
        check(!cancel.sendClose, "loading cancel no close message");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after loading cancel");
        eq(s.getFullReleaseCount(), 1L, "one full release");
        check(s.cancelLoading(1_800L).isEmpty(), "cancel loading idempotent");
        check(s.hardRelease("again", 1_900L).isEmpty(), "hard release after hidden empty");

        RecordPanelState quick = new RecordPanelState();
        long qsid = startLoading(quick, 0L, true, 100L).sessionId;
        RecordPanelState.Effects qcancel = quick.cancelLoading(500L);
        check(qcancel.releaseFull, "quick loading cancel full");
        check(!qcancel.notifyDraftPending, "quick draft no notify");
        check(qcancel.cleanupStaging, "quick cleanup staging");

        RecordPanelState noDraft = new RecordPanelState();
        long nsid = startLoading(noDraft, 0L, false, 100L).sessionId;
        check(!noDraft.cancelLoading(500L).notifyDraftPending,
                "auto draft id 0 no notify");
        check(nsid > 0L, "session id positive");
    }

    private static void testBackSemantics() {
        RecordPanelState s = new RecordPanelState();
        long sid = startLoading(s, 77L, false, 100L).sessionId;
        RecordPanelState.BackDecision loadingBack = s.dispatchBack(200L);
        check(loadingBack.action == RecordPanelState.BackAction.CLOSE_LOADING,
                "back in loading closes loading");
        check(loadingBack.effects.releaseFull, "loading back full release");
        check(loadingBack.effects.notifyDraftPending, "loading back notifies auto draft");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "back hidden");
        check(s.dispatchBack(300L).action == RecordPanelState.BackAction.NONE,
                "back hidden none");

        long sid2 = coldToInteractive(s, 88L, false, 1_000L);
        RecordPanelState.BackDecision back1 = s.dispatchBack(2_000L);
        check(back1.action == RecordPanelState.BackAction.SEND_BACK, "interactive back sends");
        check(back1.effects.sendBack, "sendBack effect");
        eq(back1.effects.sessionId, sid2, "back session");
        check(back1.backToken > 0L, "back token generated");
        eq(s.getPendingBackToken(), back1.backToken, "pending back token stored");
        RecordPanelState.BackDecision backDup = s.dispatchBack(2_010L);
        check(backDup.action == RecordPanelState.BackAction.IGNORE, "duplicate back ignored");
        check(!s.onBackHandled(sid2, back1.backToken + 99L), "wrong token rejected");
        check(!s.onBackHandled(sid2 + 1L, back1.backToken), "wrong session back rejected");
        check(s.onBackHandled(sid2, back1.backToken), "back handled accepted");
        check(!s.hasPendingBack(), "back pending cleared");
        check(!s.onBackHandled(sid2, back1.backToken), "back handled once");

        RecordPanelState.BackDecision back2 = s.dispatchBack(2_100L);
        check(back2.action == RecordPanelState.BackAction.SEND_BACK, "second back new token");
        check(back2.backToken != back1.backToken, "back token monotonic");
        RecordPanelState.Effects timeout =
                s.onTimer(RecordPanelState.TimerKind.BACK_ACK, sid2, 3_600L);
        check(timeout.releasePartial, "back ack timeout partial release");
        check(timeout.destroyBadEngine, "back timeout kills engine");
        check(timeout.abortSessionId == sid2, "back timeout abort current session");
        check(timeout.errorKind == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "back timeout error kind");
        check(s.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "back timeout error shell");
        check(!s.hasPendingBack(), "pending back cleared on timeout");
        RecordPanelState.Effects close = s.closeErrorShell(3_700L);
        check(close.notifyDraftPending, "error close notifies auto draft");
        check(close.releaseFull, "error close full releases");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after error close");
    }

    private static void testBackClearedByDismissAndDiscard() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 12L, false, 1_000L);
        RecordPanelState.BackDecision back = s.dispatchBack(2_000L);
        check(back.action == RecordPanelState.BackAction.SEND_BACK, "back sent");
        RecordPanelState.CommandDecision dismiss =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 2L, "dismiss"), 2_010L);
        check(dismiss.accepted, "dismiss accepted clears pending back");
        check(!s.hasPendingBack(), "pending back cleared by dismiss");
        check(!s.onBackHandled(sid, back.backToken), "stale backHandled after dismiss rejected");
        check(s.getPhase() == RecordPanelState.Phase.CLOSING, "closing");
        s.onCloseAck(sid, 2_100L);
        // During CLOSING back is ignored.
        RecordPanelState s2 = new RecordPanelState();
        long sid2 = coldToInteractive(s2, 13L, false, 1_000L);
        s2.dispatchBack(2_000L);
        RecordPanelState.CommandDecision discard =
                s2.onCommand(RecordPanelState.CommandRequest.simple(sid2, 3L, "discardAndClose"),
                        2_010L);
        check(discard.accepted && discard.startDiscard, "discard accepted async");
        check(!s2.hasPendingBack(), "pending back cleared by discard");
        check(s2.isDiscardInFlight(), "discard in flight");
        RecordPanelState.CommandDecision second =
                s2.onCommand(RecordPanelState.CommandRequest.simple(sid2, 4L, "dismiss"), 2_020L);
        check(!second.accepted, "dismiss rejected while discard in flight");
        eqStr(second.rejectCode, "busy_discard", "busy discard reject code");
        check(s2.dispatchBack(2_030L).action == RecordPanelState.BackAction.IGNORE,
                "back ignored while discarding");
        RecordPanelState.Effects closed = s2.onDiscardFinished(sid2, 2_200L);
        check(closed.sendClose, "discard finish graceful close");
        check(!closed.notifyDraftPending, "discard close no draft notify");
        check(s2.getPhase() == RecordPanelState.Phase.CLOSING, "closing after discard");
        check(!s2.isDiscardInFlight(), "discard flag cleared");
        check(s2.onDiscardFinished(sid2, 2_250L).isEmpty(), "discard finished once");
        s2.onCloseAck(sid2, 2_300L);

        RecordPanelState q = new RecordPanelState();
        long qsid = coldToInteractive(q, 0L, true, 1_000L);
        RecordPanelState.CommandDecision qdiscard =
                q.onCommand(RecordPanelState.CommandRequest.simple(qsid, 5L, "discardAndClose"),
                        2_000L);
        check(qdiscard.accepted, "quick discard accepted");
        check(!qdiscard.startDiscard, "quick discard skips native discard");
        check(qdiscard.effects.sendClose, "quick discard closes gracefully");
        check(!q.isDiscardInFlight(), "quick discard not marked in flight");
    }

    private static void testDiscardEngineLostHardCloses() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 31L, false, 1_000L);
        RecordPanelState.CommandDecision discard =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 6L, "discardAndClose"),
                        2_000L);
        check(discard.accepted && discard.startDiscard, "discard started");
        RecordPanelState.Effects lost = s.onEngineLost(sid, 2_050L);
        check(lost.releaseFull, "engine lost while discarding hard releases");
        check(!lost.notifyDraftPending, "discard engine lost does not notify draft");
        check(lost.destroyBadEngine, "bad engine destroyed");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after discard engine lost");
        check(lost.cleanupStaging, "discard engine lost cleanup staging");
        check(s.onDiscardFinished(sid, 2_100L).isEmpty(), "late discard finish dropped");
        check(s.getFullReleaseCount() == 1L, "one full release");
    }

    private static void testOpenTimeoutPartialRetryAndClose() {
        RecordPanelState s = new RecordPanelState();
        long sid = startLoading(s, 91L, false, 1_000L).sessionId;
        s.onShellRendered(sid, 1_050L);
        s.onEngineAttached(sid, true, 1_060L);
        check(s.onOverlayReady(1_070L).sendOpen, "open sent");
        RecordPanelState.Effects timeout =
                s.onTimer(RecordPanelState.TimerKind.OPEN_INTERACTIVE, sid, 4_070L);
        check(timeout.releasePartial, "open timeout partial");
        check(timeout.showErrorShell, "open timeout error shell");
        check(timeout.destroyBadEngine, "open timeout destroys engine");
        check(timeout.abortSessionId == sid, "open timeout abort attempted");
        check(timeout.errorKind == RecordPanelState.ErrorKind.OPEN_FAILED, "open failed kind");
        check(!timeout.notifyDraftPending, "notify deferred until error close");
        check(s.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "error shell phase");
        eq(s.getPartialReleaseCount(), 1L, "one partial release");
        eq(s.getAbortCount(), 1L, "one abort");
        RecordPanelState.A11ySpec err = s.getA11ySpec();
        check(err.errorShellVisible && err.errorTitleLiveRegion && err.focusErrorTitle,
                "error a11y visible/live/focus");
        check(err.flutterView == RecordPanelState.A11yImportance.REMOVED,
                "error a11y flutter removed");
        check(err.errorTitle == RecordPanelState.A11yImportance.YES
                        && err.errorMessage == RecordPanelState.A11yImportance.YES
                        && err.errorButtons == RecordPanelState.A11yImportance.YES,
                "error a11y texts and buttons YES");
        check(err.scrim == RecordPanelState.A11yImportance.NO
                        && err.root == RecordPanelState.A11yImportance.NO,
                "error a11y scrim/root NO");
        check(!s.canSendAppearanceChanged(), "no appearance in error shell");
        check(s.releaseUiPartial(RecordPanelState.ErrorKind.INTERACTIVE_LOST, 4_080L)
                .updateErrorOnly, "repeat partial only updates error");
        eq(s.getPartialReleaseCount(), 1L, "partial release idempotent");
        check(s.getErrorKind() == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "partial updates error kind");
        check(!s.onTimer(RecordPanelState.TimerKind.OPEN_INTERACTIVE, sid, 4_090L)
                .releasePartial, "late open timeout dropped");

        RecordPanelState.Effects retry = s.retryFromErrorShell(5_000L, 5_000L);
        check(retry.retryStarted, "retry starts new session");
        long sid2 = retry.sessionId;
        check(sid2 > sid, "retry new session id");
        eq(s.getDraftId(), 91L, "retry keeps draft id");
        check(s.getPhase() == RecordPanelState.Phase.LOADING, "retry loading");
        check(s.getErrorKind() == RecordPanelState.ErrorKind.NONE, "retry clears error");
        check(!s.isShellRendered() && !s.isEngineCreated(), "retry resets shell/engine flags");
        eq(s.getPartialReleaseCount(), 1L, "retry does not add partial release");
        eq(s.getLoadingVisibleAtMs(), 0L, "retry resets metrics");
        check(!s.onInteractive(sid, 5_050L).removeLoadingShell, "old session interactive dropped");
        RecordPanelState.Effects render = s.onShellRendered(sid2, 5_050L);
        check(render.startEngine, "retry shell requests engine");
        s.onEngineAttached(sid2, true, 5_060L);
        check(s.onOverlayReady(5_070L).sendOpen, "retry open");
        check(s.onInteractive(sid2, 5_150L).removeLoadingShell, "retry interactive");
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE, "retry interactive phase");
        RecordPanelState.CommandDecision dismiss =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid2, 7L, "dismiss"), 5_200L);
        check(dismiss.effects.sendClose, "retry dismiss closes");
        s.onCloseAck(sid2, 5_600L);
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after retry close");
        eq(s.getFullReleaseCount(), 1L, "full release once after retry close");
        eq(s.getStagingCleanupCount(), 1L, "staging cleanup once after retry close");
        check(s.getPartialReleaseCount() == 1L, "still one partial release");

        // partial -> close path
        RecordPanelState s3 = new RecordPanelState();
        long sid3 = startLoading(s3, 92L, false, 1_000L).sessionId;
        s3.onShellRendered(sid3, 1_040L);
        s3.onEngineCreateFailed(sid3, 1_050L);
        check(s3.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "create failed error shell");
        check(s3.getErrorKind() == RecordPanelState.ErrorKind.OPEN_FAILED, "create failed kind");
        check(!s3.isEngineUsable(), "create failed engine unusable");
        RecordPanelState.Effects close = s3.closeErrorShell(1_100L);
        check(close.releaseFull && close.cleanupStaging, "partial close full cleanup");
        check(close.notifyDraftPending, "partial close notifies auto draft");
        check(s3.getPhase() == RecordPanelState.Phase.HIDDEN, "partial close hidden");
        eq(s3.getPartialReleaseCount(), 1L, "partial once");
        eq(s3.getFullReleaseCount(), 1L, "full once");
        check(s3.closeErrorShell(1_200L).isEmpty(), "close error shell idempotent");
        check(s3.hardRelease("destroy", 1_300L).isEmpty(), "hard release after close empty");
        check(s3.releaseUiPartial(RecordPanelState.ErrorKind.OPEN_FAILED, 1_400L).isEmpty(),
                "partial after hidden empty");
        check(s3.retryFromErrorShell(1_500L, 1_500L).isEmpty(), "retry after hidden empty");
    }

    private static void testErrorShellBackAndServiceDestroyUpgrade() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 40L, false, 1_000L);
        RecordPanelState.Effects lost = s.onEngineLost(sid, 2_000L);
        check(lost.releasePartial, "interactive lost partial");
        check(lost.abortSessionId == 0L, "engine lost no abort");
        check(lost.destroyBadEngine, "interactive lost destroy engine");
        check(lost.errorKind == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "interactive lost kind");
        check(!lost.notifyDraftPending, "interactive lost notify deferred");
        RecordPanelState.BackDecision back = s.dispatchBack(2_100L);
        check(back.action == RecordPanelState.BackAction.CLOSE_ERROR_SHELL,
                "back closes error shell");
        check(back.effects.releaseFull && back.effects.notifyDraftPending,
                "error back full + notify");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after error back");

        RecordPanelState s2 = new RecordPanelState();
        long sid2 = coldToInteractive(s2, 41L, false, 1_000L);
        s2.onEngineLost(sid2, 2_000L);
        RecordPanelState.Effects destroy = s2.hardRelease("service_destroy", 2_100L);
        check(destroy.releaseFull, "partial upgrade full release");
        check(destroy.cleanupStaging, "partial upgrade cleanup staging");
        check(destroy.sessionId == sid2, "destroy carries session");
        eq(s2.getFullReleaseCount(), 1L, "full release once after upgrade");
        eq(s2.getPartialReleaseCount(), 1L, "partial count unchanged on upgrade");
        check(s2.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after service destroy");
        check(s2.hardRelease("service_again", 2_200L).isEmpty(),
                "repeated service destroy empty");
        check(s2.releaseUiPartial(RecordPanelState.ErrorKind.OPEN_FAILED, 2_300L).isEmpty(),
                "partial after destroy ignored");
        check(s2.dispatchBack(2_400L).action == RecordPanelState.BackAction.NONE,
                "back after destroy none");
        check(!s2.onEngineLost(sid2, 2_500L).releasePartial, "late lost after destroy ignored");
    }

    private static void testEngineLostSubmittingOutcomes() {
        // Save succeeded while engine lost: clean close, no notify, no commandResult.
        RecordPanelState success = new RecordPanelState();
        long ssid = coldToInteractive(success, 50L, false, 1_000L);
        RecordPanelState.CommandDecision save =
                success.onCommand(saveReq(ssid, 10L), 2_000L);
        check(save.accepted && save.startSave, "save accepted");
        long sop = save.operationId;
        RecordPanelState.Effects lost = success.onEngineLost(ssid, 2_100L);
        check(success.getPhase() == RecordPanelState.Phase.ENGINE_LOST, "submitting -> engine lost");
        check(lost.destroyBadEngine, "submitting lost destroy bad engine");
        check(!lost.releasePartial && !lost.releaseFull, "submitting lost waits save result");
        check(success.hasRunningSave(), "save still running");
        check(success.getActiveSaveOperation().engineLost, "save marked engine lost");
        check(success.dispatchBack(2_200L).action == RecordPanelState.BackAction.IGNORE,
                "back ignored while submitting lost");
        check(success.onEngineLost(ssid, 2_250L).destroyBadEngine,
                "duplicate lost keeps save");
        check(success.hasRunningSave(), "duplicate lost does not clear save");
        RecordPanelState.Effects done = success.onSaveResult(sop,
                RecordPanelState.SaveOutcome.SUCCEEDED, 0, 2_500L);
        check(done.releaseFull, "engine lost save success full cleanup");
        check(done.cleanupStaging, "engine lost save success cleanup staging");
        check(!done.notifyDraftPending, "save success no draft notify");
        check(!done.sendCommandResult, "no command result without engine");
        check(done.destroyBadEngine, "bad engine still destroyed");
        check(success.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after save success");
        check(!success.hasRunningSave(), "save cleared after success");
        eq(success.getFullReleaseCount(), 1L, "full once");
        check(success.onSaveResult(sop, RecordPanelState.SaveOutcome.SUCCEEDED, 0, 2_600L)
                .isEmpty(), "late duplicate save result dropped");

        // Save failed while engine lost: error shell SAVE_FAILED, retry prefill snapshot.
        RecordPanelState fail = new RecordPanelState();
        long fsid = coldToInteractive(fail, 51L, false, 1_000L);
        RecordPanelState.CommandDecision fsave = fail.onCommand(saveReq(fsid, 11L), 2_000L);
        long fop = fsave.operationId;
        fail.onEngineLost(fsid, 2_100L);
        RecordPanelState.Effects failed = fail.onSaveResult(fop,
                RecordPanelState.SaveOutcome.FAILED, 2, 2_500L);
        check(failed.releasePartial, "save failed partial");
        check(failed.showErrorShell, "save failed error shell");
        check(failed.errorKind == RecordPanelState.ErrorKind.SAVE_FAILED,
                "save failed error kind");
        check(!failed.sendCommandResult, "no command result when engine lost");
        check(failed.destroyBadEngine, "destroy bad engine on failed");
        check(fail.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "failed error shell phase");
        check(fail.getRetrySnapshot() != null, "retry snapshot retained");
        eq(fail.getRetrySnapshot().categoryId, 5L, "retry snapshot category");
        check(fail.getRetrySnapshot().categoryExplicit, "retry snapshot explicit");
        eq(fail.getRetrySnapshot().amountCents, 1234L, "retry snapshot amount");
        check(fail.onSaveResult(fop, RecordPanelState.SaveOutcome.FAILED, 2, 2_600L)
                .isEmpty(), "late failed result ignored");
        RecordPanelState.Effects fretry = fail.retryFromErrorShell(3_000L, 3_000L);
        check(fretry.retryStarted, "save failed retry allowed");
        check(fail.getRetrySnapshot() != null, "retry snapshot survives retry session");
        long fsid2 = fretry.sessionId;
        fail.onShellRendered(fsid2, 3_040L);
        fail.onEngineAttached(fsid2, true, 3_050L);
        fail.onOverlayReady(3_060L);
        check(fail.onInteractive(fsid2, 3_150L).removeLoadingShell, "retry success interactive");
        check(fail.getPhase() == RecordPanelState.Phase.INTERACTIVE, "retry interactive");
        // Close error shell path not needed: retry succeeded; close now cleanly.
        RecordPanelState.CommandDecision fdismiss =
                fail.onCommand(RecordPanelState.CommandRequest.simple(fsid2, 12L, "dismiss"),
                        3_200L);
        check(fdismiss.effects.sendClose, "retry dismiss sends close");
        fail.onCloseAck(fsid2, 3_300L);
        check(fail.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after retry dismiss");

        // Save failed while engine lost -> user closes error shell: notify auto draft.
        RecordPanelState failClose = new RecordPanelState();
        long fcsid = coldToInteractive(failClose, 52L, false, 1_000L);
        long fcop = failClose.onCommand(saveReq(fcsid, 13L), 2_000L).operationId;
        failClose.onEngineLost(fcsid, 2_100L);
        failClose.onSaveResult(fcop, RecordPanelState.SaveOutcome.FAILED, 1, 2_500L);
        RecordPanelState.Effects fclose = failClose.closeErrorShell(2_600L);
        check(fclose.releaseFull && fclose.notifyDraftPending,
                "save failed close notifies auto draft");
        check(failClose.getRetrySnapshot() == null, "close clears retry snapshot");
        check(failClose.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after failed close");

        // Save failed while engine lost for quick: close error shell no notify.
        RecordPanelState qfail = new RecordPanelState();
        long qsid = coldToInteractive(qfail, 0L, true, 1_000L);
        long qop = qfail.onCommand(saveReq(qsid, 14L), 2_000L).operationId;
        qfail.onEngineLost(qsid, 2_100L);
        qfail.onSaveResult(qop, RecordPanelState.SaveOutcome.FAILED, 3, 2_500L);
        check(qfail.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "quick failed shell");
        check(!qfail.closeErrorShell(2_600L).notifyDraftPending, "quick failed close no notify");

        // Save unknown while engine lost: only close allowed, no notify.
        RecordPanelState unk = new RecordPanelState();
        long usid = coldToInteractive(unk, 53L, false, 1_000L);
        long uop = unk.onCommand(saveReq(usid, 15L), 2_000L).operationId;
        unk.onEngineLost(usid, 2_100L);
        RecordPanelState.Effects unknown = unk.onSaveResult(uop,
                RecordPanelState.SaveOutcome.UNKNOWN, -1, 2_500L);
        check(unknown.releasePartial, "unknown save partial");
        check(unknown.errorKind == RecordPanelState.ErrorKind.SAVE_UNKNOWN,
                "unknown save kind");
        check(unk.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "unknown error shell");
        check(unk.getRetrySnapshot() == null, "unknown no retry snapshot");
        check(!unk.retryFromErrorShell(2_600L, 2_600L).retryStarted,
                "unknown retry rejected");
        check(unk.getPhase() == RecordPanelState.Phase.ERROR_SHELL,
                "unknown stays error shell");
        RecordPanelState.Effects uclose = unk.closeErrorShell(2_700L);
        check(uclose.releaseFull && uclose.cleanupStaging, "unknown close full");
        check(!uclose.notifyDraftPending, "unknown close never notifies draft");
        check(unk.getPhase() == RecordPanelState.Phase.HIDDEN, "unknown hidden");
    }

    private static void testSaveAliveThreeOutcomesAndReentry() {
        // Success with engine alive: commandResult then graceful close.
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 60L, false, 1_000L);
        RecordPanelState.CommandDecision save1 = s.onCommand(saveReq(sid, 20L), 2_000L);
        check(save1.accepted && save1.startSave, "save accepted");
        eq(save1.effects.sessionId, sid, "save effect session");
        check(s.getPhase() == RecordPanelState.Phase.SUBMITTING, "submitting phase");
        check(s.hasRunningSave(), "running save");
        check(!s.onCommand(saveReq(sid, 21L), 2_005L).accepted,
                "second save rejected while submitting");
        eqStr(s.onCommand(saveReq(sid, 21L), 2_005L).rejectCode, "invalid_state",
                "save rejected invalid_state");
        check(s.onCommand(RecordPanelState.CommandRequest.simple(sid, 22L, "dismiss"), 2_006L)
                .accepted == false, "dismiss rejected in submitting");
        check(!s.onCommand(new RecordPanelState.CommandRequest(sid, 23L, "pickPhoto", null,
                "camera"), 2_007L).accepted, "photo rejected in submitting");
        check(s.dispatchBack(2_008L).action == RecordPanelState.BackAction.IGNORE,
                "back ignored in submitting");
        check(s.gracefulClose("user", 2_009L).isEmpty(), "graceful close ignored in submitting");
        check(!s.cancelLoading(2_010L).releaseFull, "cancel loading ignored in submitting");
        check(!s.onCommand(saveReq(sid, 20L), 2_011L).accepted, "duplicate request rejected");
        eqStr(s.onCommand(saveReq(sid, 20L), 2_011L).rejectCode, "duplicate_request",
                "duplicate request code");
        RecordPanelState.Effects ok = s.onSaveResult(save1.operationId,
                RecordPanelState.SaveOutcome.SUCCEEDED, 0, 2_500L);
        check(ok.sendCommandResult, "success sends command result");
        eqStr(ok.commandType, "save", "success command type");
        eq(ok.commandRequestId, 20L, "success command request");
        eq(ok.commandResultCode, 0L, "success code 0");
        check(ok.sendClose, "success sends close");
        check(ok.closingToken > 0L, "success closing token");
        check(s.getPhase() == RecordPanelState.Phase.CLOSING, "closing after save success");
        check(!ok.notifyDraftPending, "save success no draft notify");
        check(s.onCloseAck(sid + 1L, 2_510L).isEmpty(), "wrong session closeAck dropped");
        RecordPanelState.Effects ack = s.onCloseAck(sid, 2_520L);
        check(ack.releaseFull && ack.cleanupStaging, "close ack full cleanup");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after close ack");
        check(s.onCloseAck(sid, 2_530L).isEmpty(), "duplicate closeAck dropped");
        eq(s.getFullReleaseCount(), 1L, "full release once");
        eq(s.getStagingCleanupCount(), 1L, "staging cleanup once");
        eq(s.getLastSaveOperation().resultCode, 0L, "last save recorded");
        check(!s.onSaveResult(save1.operationId, RecordPanelState.SaveOutcome.SUCCEEDED, 0,
                2_600L).sendCommandResult, "late save result after hidden dropped");

        // Explicit failure keeps interactive state and allows retry.
        RecordPanelState f = new RecordPanelState();
        long fsid = coldToInteractive(f, 61L, false, 1_000L);
        RecordPanelState.CommandDecision fsave = f.onCommand(saveReq(fsid, 30L), 2_000L);
        RecordPanelState.Effects fail = f.onSaveResult(fsave.operationId,
                RecordPanelState.SaveOutcome.FAILED, 2, 2_500L);
        check(fail.sendCommandResult, "failure sends command result");
        eq(fail.commandResultCode, 2L, "failure code passes through");
        check(!fail.sendClose, "failure keeps panel open");
        check(!fail.releasePartial && !fail.destroyBadEngine,
                "failure does not touch engine/shell");
        check(f.getPhase() == RecordPanelState.Phase.INTERACTIVE, "back to interactive");
        check(!f.hasRunningSave(), "save cleared after failure");
        check(f.isEngineUsable(), "engine still usable after failure");
        check(f.getRetrySnapshot() == null, "alive failure no retry snapshot");
        check(f.getLastSaveOperation().resultCode == 2L, "last save failure code");
        RecordPanelState.CommandDecision saveAgain = f.onCommand(saveReq(fsid, 31L), 2_600L);
        check(saveAgain.accepted && saveAgain.startSave, "user can save again after failure");
        check(saveAgain.operationId > fsave.operationId, "operation id increments");
        RecordPanelState.Effects ok2 = f.onSaveResult(saveAgain.operationId,
                RecordPanelState.SaveOutcome.SUCCEEDED, 0, 3_000L);
        check(ok2.sendClose && ok2.sendCommandResult, "second save succeeds");
        f.onCloseAck(fsid, 3_100L);
        check(f.getPhase() == RecordPanelState.Phase.HIDDEN, "closed after second save");

        // Unknown result with engine alive: only close, abort sent once.
        RecordPanelState u = new RecordPanelState();
        long usid = coldToInteractive(u, 62L, false, 1_000L);
        RecordPanelState.CommandDecision usave = u.onCommand(saveReq(usid, 40L), 2_000L);
        RecordPanelState.Effects unknown = u.onSaveResult(usave.operationId,
                RecordPanelState.SaveOutcome.UNKNOWN, -7, 2_500L);
        check(unknown.releasePartial, "alive unknown partial");
        check(unknown.destroyBadEngine, "alive unknown destroys engine");
        check(unknown.abortSessionId == usid, "alive unknown aborts once");
        check(unknown.errorKind == RecordPanelState.ErrorKind.SAVE_UNKNOWN,
                "alive unknown error kind");
        check(!unknown.notifyDraftPending, "alive unknown no notify");
        check(u.getRetrySnapshot() == null, "alive unknown no retry snapshot");
        check(u.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "alive unknown error shell");
        check(!u.retryFromErrorShell(2_600L, 2_600L).retryStarted,
                "alive unknown retry rejected");
        check(!u.closeErrorShell(2_700L).notifyDraftPending,
                "alive unknown close no notify");
        check(u.getPhase() == RecordPanelState.Phase.HIDDEN, "alive unknown closed");
        check(u.onSaveResult(usave.operationId, RecordPanelState.SaveOutcome.FAILED, 2,
                2_800L).isEmpty(), "late save result after unknown close dropped");
    }

    private static void testSaveEngineLostDuringSuccessAndClosing() {
        // Success with engine alive -> CLOSING -> engine lost: immediate hard cleanup.
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 70L, false, 1_000L);
        RecordPanelState.CommandDecision save = s.onCommand(saveReq(sid, 50L), 2_000L);
        RecordPanelState.Effects ok = s.onSaveResult(save.operationId,
                RecordPanelState.SaveOutcome.SUCCEEDED, 0, 2_200L);
        check(ok.sendClose && ok.sendCommandResult, "save success enters closing");
        RecordPanelState.Effects lost = s.onEngineLost(sid, 2_230L);
        check(lost.releaseFull, "closing engine lost hard release");
        check(lost.cleanupStaging, "closing engine lost cleanup staging");
        check(lost.destroyBadEngine, "closing engine lost destroy engine");
        check(!lost.notifyDraftPending, "closing engine lost no notify");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after closing engine lost");
        check(s.onCloseAck(sid, 2_240L).isEmpty(), "late closeAck after engine lost dropped");
        eq(s.getFullReleaseCount(), 1L, "full once");
        check(s.onEngineLost(sid, 2_250L).isEmpty(), "late engine lost after hidden dropped");

        // Save operation running when service destroyed: staging retained until result.
        RecordPanelState d = new RecordPanelState();
        long dsid = coldToInteractive(d, 71L, false, 1_000L);
        RecordPanelState.CommandDecision dsave = d.onCommand(saveReq(dsid, 51L), 2_000L);
        check(d.hasRunningSave(), "running before destroy");
        RecordPanelState.Effects destroy = d.hardRelease("service_destroy", 2_100L);
        check(destroy.releaseFull, "destroy full release");
        check(!destroy.cleanupStaging, "staging retained while save running");
        check(d.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after destroy");
        check(d.getActiveSaveOperation() != null, "orphan save still tracked");
        check(d.hasRunningSave(), "orphan save still running globally");
        eq(d.getFullReleaseCount(), 1L, "full release once on destroy");
        RecordPanelState.Effects orphan = d.onSaveResult(dsave.operationId,
                RecordPanelState.SaveOutcome.SUCCEEDED, 0, 2_500L);
        check(orphan.cleanupOrphanOperationId == dsave.operationId,
                "orphan result cleans operation staging");
        check(!orphan.cleanupStaging, "orphan result does not double session cleanup");
        eq(d.getOrphanCleanupCount(), 1L, "orphan cleanup counted");
        eq(d.getStagingCleanupCount(), 1L, "orphan staging cleanup counted once");
        check(!orphan.notifyDraftPending, "orphan success no notify");
        check(d.getActiveSaveOperation() == null, "orphan save cleared after result");
        check(d.onSaveResult(dsave.operationId, RecordPanelState.SaveOutcome.SUCCEEDED, 0,
                2_600L).isEmpty(), "orphan result once");

        // Service destroyed during save then new session before result: new session not blocked forever.
        RecordPanelState n = new RecordPanelState();
        long nsid = coldToInteractive(n, 72L, false, 1_000L);
        RecordPanelState.CommandDecision nsave = n.onCommand(saveReq(nsid, 52L), 2_000L);
        n.hardRelease("service_destroy", 2_100L);
        long nsid2 = n.startSession(73L, true, 3_000L, 3_020L).sessionId;
        check(n.hasRunningSave(), "global save still running blocks new save");
        n.onShellRendered(nsid2, 3_050L);
        n.onEngineAttached(nsid2, true, 3_060L);
        n.onOverlayReady(3_070L);
        n.onInteractive(nsid2, 3_150L);
        RecordPanelState.CommandDecision blocked = n.onCommand(saveReq(nsid2, 53L), 3_200L);
        check(!blocked.accepted, "new session save blocked by orphan global save");
        eqStr(blocked.rejectCode, "busy_saving", "new session save rejected busy save");
        RecordPanelState.Effects late = n.onSaveResult(nsave.operationId,
                RecordPanelState.SaveOutcome.FAILED, 2, 3_250L);
        check(late.cleanupOrphanOperationId == nsave.operationId,
                "late orphan result cleaned");
        check(n.getPhase() == RecordPanelState.Phase.INTERACTIVE,
                "late orphan result does not disturb new session");
        check(!late.releasePartial && !late.releaseFull && !late.sendCommandResult,
                "late orphan result no UI effects on new session");
        RecordPanelState.CommandDecision allowed = n.onCommand(saveReq(nsid2, 54L), 3_300L);
        check(allowed.accepted && allowed.startSave, "new session can save after orphan cleared");
    }

    private static void testPhotoDetourAndFailures() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 80L, false, 1_000L);
        RecordPanelState.CommandDecision bad =
                s.onCommand(new RecordPanelState.CommandRequest(sid, 1L, "pickPhoto", null,
                        "files"), 2_000L);
        check(!bad.accepted, "bad photo source rejected");
        eqStr(bad.rejectCode, "invalid_args", "bad photo source code");
        RecordPanelState.CommandDecision valid =
                s.onCommand(new RecordPanelState.CommandRequest(sid, 2L, "pickPhoto", null,
                        "camera"), 2_010L);
        check(valid.accepted && valid.startPhoto, "photo accepted");
        eqStr(valid.photoSource, "camera", "photo source passed");
        check(s.getPhase() == RecordPanelState.Phase.PHOTO_DETOUR, "photo detour phase");
        check(s.isPhotoPending(sid, 2L), "photo pending matches");
        check(!s.isPhotoPending(sid, 3L), "photo pending wrong request");
        check(!s.onCommand(RecordPanelState.CommandRequest.simple(sid, 3L, "dismiss"), 2_020L)
                .accepted, "command rejected during photo detour");
        eqStr(s.onCommand(RecordPanelState.CommandRequest.simple(sid, 3L, "dismiss"), 2_020L)
                .rejectCode, "invalid_state", "photo detour invalid state");
        check(s.dispatchBack(2_030L).action == RecordPanelState.BackAction.IGNORE,
                "back ignored during photo detour");
        RecordPanelState.A11ySpec detour = s.getA11ySpec();
        check(detour.rootDetachedFromWindow, "photo detour root detached a11y");
        check(detour.flutterView == RecordPanelState.A11yImportance.REMOVED,
                "photo detour flutter semantics removed");
        check(detour.scrim == RecordPanelState.A11yImportance.NO
                        && detour.root == RecordPanelState.A11yImportance.NO,
                "photo detour root/scrim NO");
        check(s.onPhotoRootDetached(sid), "root detach recorded");
        check(!s.onPhotoRootDetached(sid), "root detach once");
        check(!s.onPhotoResult(sid + 1L, 2L, 0, 2_100L).sendPhotoResult,
                "stale session photo result dropped");
        check(s.onPhotoResult(sid, 99L, 0, 2_100L).isEmpty(), "wrong request photo result dropped");
        RecordPanelState.Effects picked = s.onPhotoResult(sid, 2L, 0, 2_200L);
        check(picked.sendPhotoResult, "photo result sent");
        eq(picked.photoRequestId, 2L, "photo result request");
        eq(picked.photoResultCode, 0L, "photo result ok code");
        check(picked.reattachRoot, "photo result reattaches root");
        eq(s.getReattachRootCount(), 1L, "reattach counted");
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE, "back interactive after photo");
        check(!s.isPhotoPending(), "photo pending cleared");
        check(!s.onPhotoResult(sid, 2L, 0, 2_300L).sendPhotoResult,
                "duplicate photo result dropped");
        check(!s.onPhotoResult(sid, 2L, 2, 2_300L).sendPhotoResult,
                "late failure photo result dropped");

        // Launch failure before root detach: no reattach.
        RecordPanelState f = new RecordPanelState();
        long fsid = coldToInteractive(f, 81L, false, 1_000L);
        RecordPanelState.CommandDecision fpick =
                f.onCommand(new RecordPanelState.CommandRequest(fsid, 10L, "pickPhoto", null,
                        "gallery"), 2_000L);
        check(fpick.accepted, "gallery pick accepted");
        RecordPanelState.Effects launchFail = f.onPhotoLaunchFailed(fsid, 10L,
                RecordPanelState.PHOTO_RESULT_UNAVAILABLE, 2_050L);
        check(launchFail.sendPhotoResult, "launch failure sends result");
        eq(launchFail.photoResultCode, RecordPanelState.PHOTO_RESULT_UNAVAILABLE,
                "launch failure code");
        check(!launchFail.reattachRoot, "no reattach when root never detached");
        check(f.getPhase() == RecordPanelState.Phase.INTERACTIVE, "interactive after launch fail");
        check(f.getReattachRootCount() == 0L, "no reattach counted");

        // Launch failure after root detach: reattach.
        RecordPanelState d = new RecordPanelState();
        long dsid = coldToInteractive(d, 82L, false, 1_000L);
        d.onCommand(new RecordPanelState.CommandRequest(dsid, 11L, "pickPhoto", null,
                "gallery"), 2_000L);
        check(d.onPhotoRootDetached(dsid), "root detached before startActivity");
        RecordPanelState.Effects exc = d.onPhotoLaunchFailed(dsid, 11L,
                RecordPanelState.PHOTO_RESULT_FAILED, 2_060L);
        check(exc.sendPhotoResult && exc.reattachRoot, "startActivity exception reattaches");
        eq(exc.photoResultCode, RecordPanelState.PHOTO_RESULT_FAILED, "exception code");
        check(d.getPhase() == RecordPanelState.Phase.INTERACTIVE, "interactive after exception");

        // Photo timeout: unavailable + reattach.
        RecordPanelState t = new RecordPanelState();
        long tsid = coldToInteractive(t, 83L, false, 1_000L);
        t.onCommand(new RecordPanelState.CommandRequest(tsid, 12L, "pickPhoto", null,
                "camera"), 2_000L);
        t.onPhotoRootDetached(tsid);
        RecordPanelState.Effects timeout =
                t.onTimer(RecordPanelState.TimerKind.PHOTO_TIMEOUT, tsid, 122_000L);
        check(timeout.sendPhotoResult, "photo timeout sends result");
        eq(timeout.photoResultCode, RecordPanelState.PHOTO_RESULT_UNAVAILABLE,
                "photo timeout code unavailable");
        check(timeout.reattachRoot, "photo timeout reattaches");
        check(t.getPhase() == RecordPanelState.Phase.INTERACTIVE, "interactive after timeout");
        check(!t.isPhotoPending(), "photo pending cleared on timeout");

        // Engine lost during photo detour -> error shell, cancel pending photo, reattach.
        RecordPanelState l = new RecordPanelState();
        long lsid = coldToInteractive(l, 84L, false, 1_000L);
        l.onCommand(new RecordPanelState.CommandRequest(lsid, 13L, "pickPhoto", null,
                "camera"), 2_000L);
        l.onPhotoRootDetached(lsid);
        RecordPanelState.Effects lost = l.onEngineLost(lsid, 2_100L);
        check(lost.releasePartial, "photo detour engine lost partial");
        check(lost.cancelPendingPhotoRequestId == 13L, "pending photo cancelled");
        check(lost.reattachRoot, "pending photo root reattach effect");
        check(lost.destroyBadEngine, "photo detour lost destroy engine");
        check(lost.errorKind == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "photo detour lost kind");
        check(l.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "photo detour error shell");
        check(!l.isPhotoPending(), "photo pending cleared after lost");
        check(l.onPhotoResult(lsid, 13L, 0, 2_200L).isEmpty(),
                "late photo result after error shell dropped");
        check(l.closeErrorShell(2_300L).notifyDraftPending,
                "photo detour error close notifies draft");
    }

    private static void testEngineLostVariantsAndA11y() {
        RecordPanelState s = new RecordPanelState();
        RecordPanelState.A11ySpec hidden = s.getA11ySpec();
        check(hidden.scrim == RecordPanelState.A11yImportance.REMOVED
                        && hidden.root == RecordPanelState.A11yImportance.REMOVED
                        && hidden.loadingShell == RecordPanelState.A11yImportance.REMOVED
                        && hidden.flutterView == RecordPanelState.A11yImportance.REMOVED,
                "hidden a11y all removed");
        check(!hidden.loadingShellVisible && !hidden.errorShellVisible,
                "hidden shells invisible");

        long sid = startLoading(s, 90L, false, 1_000L).sessionId;
        RecordPanelState.A11ySpec loading = s.getA11ySpec();
        check(loading.loadingShellVisible, "loading shell visible");
        check(loading.loadingShell == RecordPanelState.A11yImportance.NO,
                "loading shell NO");
        check(loading.loadingCancelVisible == false
                        && loading.loadingCancel == RecordPanelState.A11yImportance.REMOVED,
                "cancel hidden initially");
        check(loading.flutterView == RecordPanelState.A11yImportance.NO,
                "loading flutter NO");
        check(!loading.rootDetachedFromWindow, "loading root attached");
        s.onShellRendered(sid, 1_100L);
        s.onEngineAttached(sid, true, 1_150L);
        s.onOverlayReady(1_160L);
        s.onInteractive(sid, 1_250L);
        RecordPanelState.A11ySpec interactive = s.getA11ySpec();
        check(interactive.loadingShellVisible == false
                        && interactive.loadingShell == RecordPanelState.A11yImportance.REMOVED,
                "interactive loading shell removed from a11y");
        check(interactive.flutterView == RecordPanelState.A11yImportance.AUTO,
                "interactive flutter AUTO");
        check(interactive.scrim == RecordPanelState.A11yImportance.NO
                        && interactive.root == RecordPanelState.A11yImportance.NO,
                "interactive root/scrim NO");
        check(interactive.errorShellVisible == false, "interactive error hidden");

        RecordPanelState ls = new RecordPanelState();
        long lsid = startLoading(ls, 91L, false, 1_000L).sessionId;
        ls.onShellRendered(lsid, 1_100L);
        ls.onEngineAttached(lsid, true, 1_150L);
        RecordPanelState.Effects loadingLost = ls.onEngineLost(lsid, 1_250L);
        check(loadingLost.releasePartial, "loading engine lost partial");
        check(loadingLost.errorKind == RecordPanelState.ErrorKind.OPEN_FAILED,
                "loading engine lost OPEN_FAILED");
        check(loadingLost.destroyBadEngine, "loading engine lost destroy");
        check(loadingLost.abortSessionId == 0L, "loading engine lost no abort if no open");
        check(ls.getPhase() == RecordPanelState.Phase.ERROR_SHELL,
                "loading engine lost error shell");

        // Error shell + engine lost only updates destroy, no extra partial.
        long countBefore = ls.getPartialReleaseCount();
        RecordPanelState.Effects again = ls.onEngineLost(lsid, 1_300L);
        check(again.destroyBadEngine, "error shell engine lost destroy");
        check(!again.releasePartial, "error shell engine lost no extra partial");
        eq(ls.getPartialReleaseCount(), countBefore, "partial count unchanged");

        // Engine create failure after interactive delegates to engine lost.
        RecordPanelState cr = new RecordPanelState();
        long csid = coldToInteractive(cr, 92L, false, 1_000L);
        RecordPanelState.Effects createFail = cr.onEngineCreateFailed(csid, 2_000L);
        check(createFail.errorKind == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "create failed interactive -> interactive lost");
        check(createFail.destroyBadEngine, "create failed interactive destroy");
        check(cr.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "create failed error shell");
        cr.closeErrorShell(2_100L);

        // Engine lost while hidden / stale is ignored.
        cr.resetEngine();
        check(cr.onEngineLost(1L, 2_200L).isEmpty(), "engine lost hidden ignored");
    }

    private static void testReplacementAndStaleMessages() {
        RecordPanelState s = new RecordPanelState();
        long sid1 = coldToInteractive(s, 200L, false, 1_000L);
        RecordPanelState.CommandDecision save =
                s.onCommand(saveReq(sid1, 70L), 2_000L);
        check(save.accepted, "save accepted before replace");
        RecordPanelState.Effects replace = s.startSession(201L, true, 3_000L, 3_020L);
        long sid2 = replace.sessionId;
        check(sid2 > sid1, "replacement new session id");
        check(replace.sessionStarted, "replacement starts new session");
        check(replace.releaseFull, "replacement hard releases old");
        check(replace.abortSessionId == sid1, "replacement aborts old session");
        check(!replace.cleanupStaging, "replacement keeps staging for in-flight save");
        check(!replace.notifyDraftPending, "replacement does not notify old draft");
        check(!replace.sendClose, "replacement does not graceful close old");
        check(s.getDraftId() == 201L, "new draft id");
        check(s.isQuick(), "new mode quick");
        check(s.getPhase() == RecordPanelState.Phase.LOADING, "new session loading");
        check(!s.isEngineUsable(), "new session not attached yet");
        check(s.getRetrySnapshot() == null, "replacement clears retry snapshot");
        check(s.getPendingAsyncCommandCount() == 0, "replacement clears async commands");
        // Old messages dropped.
        check(!s.onInteractive(sid1, 3_050L).removeLoadingShell, "old interactive dropped");
        RecordPanelState.Effects oldSave = s.onSaveResult(save.operationId,
                RecordPanelState.SaveOutcome.FAILED, 2, 3_060L);
        check(oldSave.cleanupOrphanOperationId == save.operationId,
                "old save result only cleans orphan staging");
        check(!oldSave.releasePartial && !oldSave.sendCommandResult,
                "old save result does not disturb new session");
        check(!s.onCloseAck(sid1, 3_070L).releaseFull, "old closeAck dropped");
        check(!s.onPhotoResult(sid1, 1L, 0, 3_080L).sendPhotoResult, "old photo result dropped");
        check(s.dispatchBack(3_090L).action == RecordPanelState.BackAction.CLOSE_LOADING,
                "back closes new loading");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "new load cancelled hidden");

        // Duplicate showPanel while old interactive (auto draft): old draft not deleted.
        RecordPanelState r = new RecordPanelState();
        long rsid = coldToInteractive(r, 300L, false, 1_000L);
        r.dispatchBack(2_000L);
        RecordPanelState.Effects rep = r.startSession(301L, false, 3_000L, 3_020L);
        check(rep.releaseFull && rep.sessionId > rsid, "replace interactive hard release");
        check(rep.abortSessionId == rsid, "replace interactive aborts old session");
        check(!rep.notifyDraftPending, "replace preserves draft silently");
        check(r.getDraftId() == 301L, "replacement draft id auto");
        check(!r.isQuick(), "replacement auto mode");
        check(!r.hasPendingBack(), "replacement clears back pending");
        r.cancelLoading(3_500L);
        check(r.getPhase() == RecordPanelState.Phase.HIDDEN, "replacement cancelled");
    }

    private static void testCommandsAndCreateAsync() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 400L, false, 1_000L);
        check(!s.onCommand(null, 2_000L).accepted, "null command rejected");
        RecordPanelState.CommandDecision stale =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid + 1L, 1L, "dismiss"),
                        2_000L);
        check(!stale.accepted && "stale_session".equals(stale.rejectCode),
                "stale command rejected");
        check(!s.onCommand(RecordPanelState.CommandRequest.simple(sid, 0L, "dismiss"), 2_000L)
                .accepted, "zero request rejected");
        check(!s.onCommand(RecordPanelState.CommandRequest.simple(sid, 2L, "explode"), 2_000L)
                .accepted, "unknown command rejected");
        eqStr(s.onCommand(RecordPanelState.CommandRequest.simple(sid, 2L, "explode"), 2_000L)
                .rejectCode, "unknown_type", "unknown type code");
        RecordPanelState.CommandDecision noSnap =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 3L, "save"), 2_000L);
        check(!noSnap.accepted, "save without snapshot rejected");
        eqStr(noSnap.rejectCode, "invalid_args", "save without snapshot code");
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE,
                "rejected commands leave state interactive");

        RecordPanelState.CommandDecision group =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 4L, "createGroup"),
                        2_100L);
        check(group.accepted && group.startCreateGroup && !group.startCreateCategory,
                "createGroup accepted");
        check(s.isAsyncCommandPending(4L), "async command pending");
        eq(s.getPendingAsyncCommandCount(), 1, "one pending async");
        RecordPanelState.CommandDecision dup =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 4L, "createGroup"),
                        2_110L);
        check(!dup.accepted && "duplicate_request".equals(dup.rejectCode),
                "duplicate async request rejected");
        check(s.completeAsyncCommand(sid, 4L), "async command completed");
        check(!s.isAsyncCommandPending(4L), "async command cleared");
        check(!s.completeAsyncCommand(sid, 4L), "async command completed once");
        check(!s.completeAsyncCommand(sid + 1L, 5L), "stale async completion rejected");
        RecordPanelState.CommandDecision cat =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 5L, "createCategory"),
                        2_200L);
        check(cat.accepted && cat.startCreateCategory && !cat.startCreateGroup,
                "createCategory accepted");
        // Engine lost while async command pending clears pending async list.
        s.onEngineLost(sid, 2_300L);
        eq(s.getPendingAsyncCommandCount(), 0, "engine lost clears pending async");
        check(!s.completeAsyncCommand(sid, 5L), "stale async completion after lost rejected");

        // saveDraftClose: commandResult(0) + toast flag + graceful close.
        RecordPanelState sd = new RecordPanelState();
        long sdsid = coldToInteractive(sd, 401L, false, 1_000L);
        RecordPanelState.CommandDecision draftClose =
                sd.onCommand(RecordPanelState.CommandRequest.simple(sdsid, 6L, "saveDraftClose"),
                        2_000L);
        check(draftClose.accepted && draftClose.showDraftSavedToast,
                "saveDraftClose toast flag");
        check(draftClose.effects.showDraftSavedToast, "effects toast flag");
        check(draftClose.effects.sendCommandResult, "saveDraftClose sends command result");
        eqStr(draftClose.effects.commandType, "saveDraftClose", "saveDraftClose result type");
        eq(draftClose.effects.commandRequestId, 6L, "saveDraftClose result request");
        eq(draftClose.effects.commandResultCode, 0L, "saveDraftClose result code");
        check(draftClose.effects.sendClose, "saveDraftClose sends close");
        check(!draftClose.effects.notifyDraftPending, "saveDraftClose no draft notify");
        check(sd.getPhase() == RecordPanelState.Phase.CLOSING, "saveDraftClose closing");
        sd.onCloseAck(sdsid, 2_100L);
        check(sd.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after draft close");

        // Failure page dismiss uses 900001+ requestId and must close gracefully.
        RecordPanelState fd = new RecordPanelState();
        long fdsid = coldToInteractive(fd, 403L, false, 1_000L);
        RecordPanelState.CommandDecision failureDismiss =
                fd.onCommand(RecordPanelState.CommandRequest.simple(fdsid, 900001L, "dismiss"),
                        2_000L);
        check(failureDismiss.accepted && failureDismiss.effects.sendClose,
                "failure page dismiss closes");
        fd.onCloseAck(fdsid, 2_050L);
        check(fd.getPhase() == RecordPanelState.Phase.HIDDEN, "failure dismiss hidden");

        // Command accept ACK timer.
        RecordPanelState ca = new RecordPanelState();
        long casid = coldToInteractive(ca, 402L, false, 1_000L);
        check(ca.armCommandAccept(casid, 9L, 2_000L), "arm command accept");
        check(!ca.armCommandAccept(casid, 10L, 2_001L), "second arm rejected");
        check(ca.completeCommandAccept(casid, 9L), "complete command accept");
        check(!ca.completeCommandAccept(casid, 9L), "complete once");
        check(ca.armCommandAccept(casid, 11L, 2_050L), "arm again");
        RecordPanelState.Effects cmdTimeout =
                ca.onTimer(RecordPanelState.TimerKind.COMMAND_ACCEPT, casid, 3_050L);
        check(cmdTimeout.releasePartial && cmdTimeout.destroyBadEngine,
                "command accept timeout error shell");
        check(cmdTimeout.errorKind == RecordPanelState.ErrorKind.INTERACTIVE_LOST,
                "command accept timeout kind");
        check(ca.getPhase() == RecordPanelState.Phase.ERROR_SHELL,
                "command accept timeout phase");
        check(!ca.completeCommandAccept(casid, 11L), "late completion after timeout rejected");
    }

    private static void testCloseAckTimeoutAndTokens() {
        RecordPanelState s = new RecordPanelState();
        long sid = coldToInteractive(s, 500L, false, 1_000L);
        RecordPanelState.CommandDecision dismiss =
                s.onCommand(RecordPanelState.CommandRequest.simple(sid, 1L, "dismiss"), 2_000L);
        check(dismiss.effects.sendClose, "dismiss close");
        long token = dismiss.effects.closingToken;
        check(token > 0L, "closing token");
        check(s.getClosingToken() == token, "state closing token");
        check(s.isClosing(), "closing flag");
        check(s.onCommand(RecordPanelState.CommandRequest.simple(sid, 2L, "dismiss"), 2_050L)
                .accepted == false, "dismiss rejected while closing");
        check(s.gracefulClose("again", 2_060L).isEmpty(), "repeated graceful close ignored");
        check(s.hardRelease("user_destroy", 2_070L).releaseFull, "hard release overrides closing");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after override");
        eq(s.getFullReleaseCount(), 1L, "hard release once");
        check(s.onCloseAck(sid, 2_100L).isEmpty(), "late closeAck after override dropped");
        check(s.onTimer(RecordPanelState.TimerKind.CLOSE_ACK, sid, 2_500L).isEmpty(),
                "late close timer after override dropped");
        check(s.onCommand(RecordPanelState.CommandRequest.simple(sid, 3L, "dismiss"), 2_600L)
                .accepted == false, "late command after hidden rejected");

        RecordPanelState t = new RecordPanelState();
        long tsid = coldToInteractive(t, 501L, false, 1_000L);
        RecordPanelState.CommandDecision tdismiss =
                t.onCommand(RecordPanelState.CommandRequest.simple(tsid, 4L, "dismiss"), 2_000L);
        check(tdismiss.effects.sendClose, "timeout close sent");
        RecordPanelState.Effects forced =
                t.onTimer(RecordPanelState.TimerKind.CLOSE_ACK, tsid, 2_500L);
        check(forced.releaseFull && forced.cleanupStaging, "close ack timeout hard release");
        check(forced.abortSessionId == 0L, "close timeout no extra abort after close");
        check(t.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after close timeout");
        eq(t.getFullReleaseCount(), 1L, "forced bump once");
        check(t.onTimer(RecordPanelState.TimerKind.CLOSE_ACK, tsid, 2_600L).isEmpty(),
                "close timeout once");
        check(t.onCloseAck(tsid, 2_700L).isEmpty(), "late ack after close timeout dropped");

        // CLOSING + engine lost path
        RecordPanelState l = new RecordPanelState();
        long lsid = coldToInteractive(l, 502L, false, 1_000L);
        RecordPanelState.CommandDecision ldismiss =
                l.onCommand(RecordPanelState.CommandRequest.simple(lsid, 5L, "dismiss"), 2_000L);
        check(ldismiss.effects.sendClose, "closing before engine lost");
        RecordPanelState.Effects lost = l.onEngineLost(lsid, 2_100L);
        check(lost.releaseFull && lost.destroyBadEngine, "closing lost hard release + destroy");
        check(!lost.notifyDraftPending, "closing lost no notify");
        check(l.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after closing lost");
        check(l.onTimer(RecordPanelState.TimerKind.CLOSE_ACK, lsid, 2_500L).isEmpty(),
                "close timer cancelled after lost");
    }

    private static void testGracefulWhenNoEngineAndHardReleaseIdempotence() {
        // Dismiss before open/engine ready must hard release without sending close.
        RecordPanelState s = new RecordPanelState();
        long sid = startLoading(s, 600L, false, 1_000L).sessionId;
        s.onShellRendered(sid, 1_050L);
        RecordPanelState.Effects close = s.gracefulClose("before_engine", 1_100L);
        check(close.releaseFull, "graceful before engine hard release");
        check(!close.sendClose, "no close message before open");
        check(close.cleanupStaging, "staging cleanup");
        check(!close.notifyDraftPending, "graceful dismiss no notify");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden");
        check(s.gracefulClose("again", 1_200L).isEmpty(), "graceful once");
        check(s.hardRelease("again", 1_300L).isEmpty(), "hard release after graceful empty");
        eq(s.getFullReleaseCount(), 1L, "full release once");

        // releaseUiPartial before engine open (LOADING) should be partial error shell.
        RecordPanelState p = new RecordPanelState();
        long psid = startLoading(p, 601L, false, 1_000L).sessionId;
        RecordPanelState.Effects partial =
                p.releaseUiPartial(RecordPanelState.ErrorKind.OPEN_FAILED, 1_100L);
        check(partial.releasePartial && partial.showErrorShell, "loading partial error shell");
        check(partial.abortSessionId == 0L, "loading partial no abort before open");
        check(p.getPhase() == RecordPanelState.Phase.ERROR_SHELL, "loading partial error phase");
        check(p.releaseUiPartial(null, 1_150L).updateErrorOnly,
                "partial in error updates only");
        eq(p.getPartialReleaseCount(), 1L, "partial idempotent count");
        check(p.closeErrorShell(1_200L).notifyDraftPending, "loading error close notifies draft");
        check(p.getPhase() == RecordPanelState.Phase.HIDDEN, "hidden after loading error close");

        // Quick error shell close no notify.
        RecordPanelState q = new RecordPanelState();
        long qsid = startLoading(q, 0L, true, 1_000L).sessionId;
        q.onShellRendered(qsid, 1_050L);
        q.onEngineCreateFailed(qsid, 1_060L);
        check(!q.closeErrorShell(1_100L).notifyDraftPending, "quick error close no notify");
        check(q.getPhase() == RecordPanelState.Phase.HIDDEN, "quick hidden");
    }

    private static void testStaleUnreadyEngineResetAllowsFreshStart() {
        RecordPanelState s = new RecordPanelState();
        long sid = startLoading(s, 710L, false, 1_000L).sessionId;
        s.onShellRendered(sid, 1_050L);
        RecordPanelState.Effects attached = s.onEngineAttached(sid, true, 1_060L);
        check(!attached.sendOpen, "unready engine attach does not send open");
        check(!s.isEngineReady(), "unready engine not ready");
        RecordPanelState.Effects close = s.gracefulClose("stale_engine", 1_100L);
        check(close.releaseFull, "unready engine close full release");
        check(s.getPhase() == RecordPanelState.Phase.HIDDEN, "unready engine hidden");

        // Host destroys/resets a non-ready warm engine before starting fresh.
        s.resetEngine();
        RecordPanelState.Effects start = s.startSession(711L, true, 2_000L, 2_010L);
        long sid2 = start.sessionId;
        check(sid2 > sid, "fresh session after stale engine reset");
        RecordPanelState.Effects shell = s.onShellRendered(sid2, 2_050L);
        check(shell.startEngine, "fresh shell requests engine after stale reset");
        check(s.canStartEngine(sid2), "fresh session can start fresh engine");
        RecordPanelState.Effects freshAttach = s.onEngineAttached(sid2, true, 2_060L);
        check(freshAttach.sessionId == sid2, "fresh engine attaches to new session");
        check(s.onOverlayReady(2_070L).sendOpen, "fresh engine overlay ready sends open");
    }

    private static void testAppearanceAndEngineHelpers() {
        RecordPanelState s = new RecordPanelState();
        check(!s.canSendAppearanceChanged(), "no appearance hidden");
        long sid = startLoading(s, 700L, false, 1_000L).sessionId;
        check(!s.canSendAppearanceChanged(), "no appearance loading before open");
        s.onShellRendered(sid, 1_050L);
        s.onEngineAttached(sid, true, 1_060L);
        check(!s.canSendAppearanceChanged(), "no appearance before open");
        s.onOverlayReady(1_070L);
        check(s.canSendAppearanceChanged(), "appearance allowed after open before interactive");
        s.onInteractive(sid, 1_150L);
        check(s.canSendAppearanceChanged(), "appearance allowed interactive");
        s.onTimer(RecordPanelState.TimerKind.OPEN_INTERACTIVE, sid, 4_070L);
        check(s.getPhase() == RecordPanelState.Phase.INTERACTIVE,
                "open timer ignored after interactive");
        check(s.canSendAppearanceChanged(), "appearance still allowed after interactive");
        RecordPanelState a = new RecordPanelState();
        long asid = coldToInteractive(a, 701L, false, 1_000L);
        check(a.canSendAppearanceChanged(), "appearance allowed in interactive healthy");
        // Engine lost marks unusable and lost.
        a.onEngineLost(asid, 2_000L);
        check(!a.canSendAppearanceChanged(), "appearance disallowed error shell");
        check(a.isEngineLost(), "engine lost flag");
        check(!a.isEngineUsable(), "engine unusable after lost");

        // resetEngine clears ready flags but not session.
        RecordPanelState r = new RecordPanelState();
        long rsid = coldToInteractive(r, 702L, false, 1_000L);
        r.resetEngine();
        check(!r.isEngineReady() && !r.isEngineStarted(), "engine reset flags");
        check(r.getPhase() == RecordPanelState.Phase.INTERACTIVE, "reset engine keeps phase");
        check(r.getSessionId() == rsid, "reset engine keeps session");
        r.hardRelease("done", 2_000L);
    }

    public static void main(String[] args) {
        testColdFirstFrameOrderAndMetrics();
        testWarmReuseHandshake();
        testLoadingCancelTimerAndNotify();
        testBackSemantics();
        testBackClearedByDismissAndDiscard();
        testDiscardEngineLostHardCloses();
        testOpenTimeoutPartialRetryAndClose();
        testErrorShellBackAndServiceDestroyUpgrade();
        testEngineLostSubmittingOutcomes();
        testSaveAliveThreeOutcomesAndReentry();
        testSaveEngineLostDuringSuccessAndClosing();
        testPhotoDetourAndFailures();
        testEngineLostVariantsAndA11y();
        testReplacementAndStaleMessages();
        testCommandsAndCreateAsync();
        testCloseAckTimeoutAndTokens();
        testGracefulWhenNoEngineAndHardReleaseIdempotence();
        testStaleUnreadyEngineResetAllowsFreshStart();
        testAppearanceAndEngineHelpers();
        System.out.println("RecordPanelStateTest OK checks=" + checks);
    }
}
