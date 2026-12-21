package com.cxincx.rstar;

/**
 * 悬浮窗时间选择器的纯 Java 会话状态机（生产状态由宿主委托，不写平行 Kotlin 逻辑）。
 *
 * <p>所有方法均须在主线程调用；同步仅用于防重入与单测直接驱动。状态机只描述
 * 会话/引擎/通道阶段与一次性 cleanup token，具体 engine/view/通道副作用由宿主执行。
 */
public final class DateTimeOverlayState {
    /** 会话阶段：IDLE → LOADING → SHEET_INTERACTIVE → CLOSING → IDLE。 */
    public enum Phase {
        IDLE,
        LOADING,
        SHEET_INTERACTIVE,
        CLOSING
    }

    /** 系统 BACK 的宿主决策。 */
    public enum BackAction {
        /** 当前无活动会话；交回 AutoPanel 既有返回逻辑。 */
        NONE,
        /** CLOSING 中重复 BACK：吞掉，不转发 Dart，不重复 pop。 */
        IGNORE,
        /** 已向 Dart 发 open：转发 `back {sessionId}`。 */
        SEND_BACK,
        /** open 尚未发给 Dart（仍等 overlayReady）：宿主直接本地取消。 */
        DIRECT_CANCEL
    }

    /** 会话结束原因。 */
    public enum CleanupReason {
        PICKED,
        CANCELLED,
        START_TIMEOUT,
        CLOSE_TIMEOUT,
        DIRECT_CANCEL
    }

    /** 一次会话的不可变参数（由宿主从 AutoPanel 采集后传入）。 */
    public static final class SessionParams {
        public final long initialMs;
        public final String lang;
        public final boolean swapAmountColors;
        public final boolean dark;
        public final double insetLeftDp;
        public final double insetTopDp;
        public final double insetRightDp;
        public final double insetBottomDp;

        public SessionParams(
                long initialMs,
                String lang,
                boolean swapAmountColors,
                boolean dark,
                double insetLeftDp,
                double insetTopDp,
                double insetRightDp,
                double insetBottomDp) {
            this.initialMs = initialMs;
            this.lang = lang;
            this.swapAmountColors = swapAmountColors;
            this.dark = dark;
            this.insetLeftDp = insetLeftDp;
            this.insetTopDp = insetTopDp;
            this.insetRightDp = insetRightDp;
            this.insetBottomDp = insetBottomDp;
        }
    }

    /** 一次性清理决定；宿主按 token 去重执行 abort → 移除视图 → 恢复背景 → 回调。 */
    public static final class Cleanup {
        public final long sessionId;
        public final CleanupReason reason;
        public final long abortSessionId;
        public final long token;
        public final boolean startupFailed;
        public final boolean engineUnhealthy;
        public final Phase phaseBeforeCleanup;
        public final boolean openSentBeforeCleanup;
        public final boolean dartReadyBeforeCleanup;

        Cleanup(
                long sessionId,
                CleanupReason reason,
                long abortSessionId,
                long token,
                boolean startupFailed,
                boolean engineUnhealthy,
                Phase phaseBeforeCleanup,
                boolean openSentBeforeCleanup,
                boolean dartReadyBeforeCleanup) {
            this.sessionId = sessionId;
            this.reason = reason;
            this.abortSessionId = abortSessionId;
            this.token = token;
            this.startupFailed = startupFailed;
            this.engineUnhealthy = engineUnhealthy;
            this.phaseBeforeCleanup = phaseBeforeCleanup;
            this.openSentBeforeCleanup = openSentBeforeCleanup;
            this.dartReadyBeforeCleanup = dartReadyBeforeCleanup;
        }
    }

    /** BACK 决策与可能的直接清理结果。 */
    public static final class BackDecision {
        public final BackAction action;
        public final long sessionId;
        public final Cleanup cleanup;

        BackDecision(BackAction action, long sessionId, Cleanup cleanup) {
            this.action = action;
            this.sessionId = sessionId;
            this.cleanup = cleanup;
        }
    }

    private long nextSessionId = 0L;
    private long activeSessionId = 0L;
    private boolean dartStarted = false;
    private boolean dartReady = false;
    private boolean openSent = false;
    private boolean pendingOpen = false;
    private Phase phase = Phase.IDLE;
    private boolean engineUnhealthy = false;
    private boolean shownRecorded = false;
    private SessionParams currentParams;
    private long cleanupToken = 0L;

    public synchronized boolean isActive() {
        return activeSessionId != 0L;
    }

    public synchronized long getActiveSessionId() {
        return activeSessionId;
    }

    public synchronized Phase getPhase() {
        return phase;
    }

    public synchronized boolean isDartStarted() {
        return dartStarted;
    }

    public synchronized boolean isDartReady() {
        return dartReady;
    }

    public synchronized boolean isOpenSent() {
        return openSent;
    }

    public synchronized boolean hasPendingOpen() {
        return pendingOpen;
    }

    public synchronized boolean isEngineUnhealthy() {
        return engineUnhealthy;
    }

    public synchronized boolean needsEngineRebuild() {
        return engineUnhealthy;
    }

    public synchronized SessionParams getCurrentParams() {
        return currentParams;
    }

    public synchronized long getCleanupToken() {
        return cleanupToken;
    }

    /** 宿主标记已对当前 engine 调用一次 executeDartEntrypoint。 */
    public synchronized void markDartStarted() {
        dartStarted = true;
    }

    /** 宿主标记 engine 启动抛错/冷启动未 ready 超时，下一次 open 前必须重建。 */
    public synchronized void markEngineUnhealthy() {
        engineUnhealthy = true;
    }

    /** 宿主销毁旧 engine 后清零引擎级状态。 */
    public synchronized void resetEngine() {
        dartStarted = false;
        dartReady = false;
        engineUnhealthy = false;
    }

    /**
     * Dart `overlayReady` 到达：置 ready，若有等待中的 pendingOpen 则返回要发送的
     * sessionId（并同步置 openSent/pendingOpen），供宿主发唯一一次 `open`。
     */
    public synchronized long onOverlayReady() {
        dartReady = true;
        return takeOpenToSend();
    }

    /** 暖引擎复用或冷启动 ready 后，取出待发送的 open；无待发返回 0。 */
    public synchronized long takeOpenToSend() {
        if (activeSessionId == 0L || !dartReady || !pendingOpen || openSent) {
            return 0L;
        }
        pendingOpen = false;
        openSent = true;
        return activeSessionId;
    }

    /** 开始新会话；已有活动会话（含 CLOSING）时忽略并返回 0。 */
    public synchronized long beginSession(SessionParams params) {
        if (activeSessionId != 0L) {
            return 0L;
        }
        nextSessionId += 1L;
        activeSessionId = nextSessionId;
        currentParams = params;
        phase = Phase.LOADING;
        pendingOpen = true;
        openSent = false;
        shownRecorded = false;
        return activeSessionId;
    }

    /** Dart `interactive`：当前会话首次由 LOADING 转 SHEET_INTERACTIVE。 */
    public synchronized boolean onInteractive(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId) {
            return false;
        }
        if (phase != Phase.LOADING) {
            return false;
        }
        phase = Phase.SHEET_INTERACTIVE;
        return true;
    }

    /** Dart `shown`：仅 launching/interactive 首次记录，不改变遮罩/阶段。 */
    public synchronized boolean onShown(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId || shownRecorded) {
            return false;
        }
        if (phase != Phase.LOADING && phase != Phase.SHEET_INTERACTIVE) {
            return false;
        }
        shownRecorded = true;
        return true;
    }

    /** Dart `closing`：当前会话首次进入 CLOSING；已 CLOSING 幂等忽略。 */
    public synchronized boolean onClosing(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId) {
            return false;
        }
        if (phase != Phase.LOADING && phase != Phase.SHEET_INTERACTIVE) {
            return false;
        }
        phase = Phase.CLOSING;
        return true;
    }

    /** Dart `picked`：仅 CLOSING 的当前会话生效，返回一次性 cleanup。 */
    public synchronized Cleanup onPicked(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId) {
            return null;
        }
        if (phase != Phase.CLOSING) {
            return null;
        }
        return cleanup(CleanupReason.PICKED, false, false);
    }

    /** Dart `cancelled`：CLOSING 或已发 open 的 LOADING 无 route 取消路径生效。 */
    public synchronized Cleanup onCancelled(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId) {
            return null;
        }
        if (phase != Phase.CLOSING && !(phase == Phase.LOADING && openSent)) {
            return null;
        }
        return cleanup(CleanupReason.CANCELLED, false, false);
    }

    /** 启动 5 秒超时：只覆盖 LOADING；超时未 ready 的 engine 标记不健康。 */
    public synchronized Cleanup timeoutStartup(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.LOADING) {
            return null;
        }
        boolean unhealthy = dartStarted && !dartReady;
        if (unhealthy) {
            engineUnhealthy = true;
        }
        return cleanup(CleanupReason.START_TIMEOUT, openSent, true);
    }

    /** 关闭 3 秒超时：只覆盖 CLOSING；openSent 时先 abort 再清理。 */
    public synchronized Cleanup timeoutClosing(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.CLOSING) {
            return null;
        }
        return cleanup(CleanupReason.CLOSE_TIMEOUT, openSent, false);
    }

    /**
     * 系统 BACK 决策：CLOSING 立即 IGNORE；open 未发出则本地取消；open 已发则转发 Dart。
     * 无活动会话返回 NONE 交回 AutoPanel。
     */
    public synchronized BackDecision dispatchBack() {
        if (activeSessionId == 0L) {
            return new BackDecision(BackAction.NONE, 0L, null);
        }
        long sessionId = activeSessionId;
        if (phase == Phase.CLOSING) {
            return new BackDecision(BackAction.IGNORE, sessionId, null);
        }
        if (!openSent) {
            Cleanup decision = cleanup(CleanupReason.DIRECT_CANCEL, false, false);
            return new BackDecision(BackAction.DIRECT_CANCEL, sessionId, decision);
        }
        return new BackDecision(BackAction.SEND_BACK, sessionId, null);
    }

    /** 宿主直接清理（加载触摸层点击/dismiss/detach/release）：幂等返回一次性 cleanup。 */
    public synchronized Cleanup cancelDirect() {
        if (activeSessionId == 0L) {
            return null;
        }
        return cleanup(CleanupReason.DIRECT_CANCEL, openSent, false);
    }

    /** release() 用：结束活动会话（若有）并彻底清空引擎/会话状态。 */
    public synchronized Cleanup resetAll() {
        Cleanup pending = cancelDirect();
        dartStarted = false;
        dartReady = false;
        engineUnhealthy = false;
        pendingOpen = false;
        activeSessionId = 0L;
        phase = Phase.IDLE;
        currentParams = null;
        return pending;
    }

    private Cleanup cleanup(
            CleanupReason reason, boolean abortSentSession, boolean startupFailed) {
        long sessionId = activeSessionId;
        Phase phaseAtCleanup = phase;
        boolean openSentAtCleanup = openSent;
        boolean dartReadyAtCleanup = dartReady;
        cleanupToken += 1L;
        long abortSessionId = abortSentSession ? sessionId : 0L;
        activeSessionId = 0L;
        pendingOpen = false;
        openSent = false;
        phase = Phase.IDLE;
        currentParams = null;
        shownRecorded = false;
        return new Cleanup(
                sessionId,
                reason,
                abortSessionId,
                cleanupToken,
                startupFailed,
                engineUnhealthy,
                phaseAtCleanup,
                openSentAtCleanup,
                dartReadyAtCleanup);
    }
}
