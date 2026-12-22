package com.cxincx.rstar;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * 悬浮记账面板的纯 Java 会话状态机（无 Android/IO/日志依赖，可 javac/java 直接驱动）。
 *
 * <p>唯一会话 owner：维护当前 sessionId/phase、engine 就绪/丢失、`open`/`interactive`
 * 握手、ACK 超时、不可重入 {@link SaveOperation}、取图 detour 与三条释放路径
 * （gracefulClose / releaseUiPartial / hardRelease）的幂等计数。宿主只按返回的
 * {@link Effects}/{@link CommandDecision} 做窗口、engine、JNI、通道等系统副作用。
 *
 * <p>所有方法通过 synchronized 串行化；宿主在 Android 主线程调用即可。数据/观测字段
 * 只含匿名阶段、耗时、结果码与 ID，不含账务/备注/路径。
 */
public final class RecordPanelState {

    public static final long LOADING_CANCEL_DELAY_MS = 1_500L;
    public static final long OPEN_INTERACTIVE_TIMEOUT_MS = 3_000L;
    public static final long BACK_ACK_TIMEOUT_MS = 1_500L;
    public static final long CLOSE_ACK_TIMEOUT_MS = 500L;
    public static final long COMMAND_ACCEPT_TIMEOUT_MS = 1_000L;
    public static final long PHOTO_RESULT_TIMEOUT_MS = 120_000L;

    /** photoResult 稳定结果码（宿主与 Dart 共用契约；0 成功携带 photoId/path）。 */
    public static final int PHOTO_RESULT_OK = 0;
    public static final int PHOTO_RESULT_CANCELED = 1;
    public static final int PHOTO_RESULT_UNAVAILABLE = 2;
    public static final int PHOTO_RESULT_EMPTY = 3;
    public static final int PHOTO_RESULT_TOO_LARGE = 4;
    public static final int PHOTO_RESULT_FAILED = 5;

    public enum Phase {
        HIDDEN,
        LOADING,
        INTERACTIVE,
        PHOTO_DETOUR,
        SUBMITTING,
        CLOSING,
        ERROR_SHELL,
        ENGINE_LOST
    }

    public enum ErrorKind {
        NONE,
        OPEN_FAILED,
        INTERACTIVE_LOST,
        SAVE_FAILED,
        SAVE_UNKNOWN
    }

    public enum TimerKind {
        LOADING_CANCEL,
        OPEN_INTERACTIVE,
        BACK_ACK,
        CLOSE_ACK,
        COMMAND_ACCEPT,
        PHOTO_TIMEOUT
    }

    public enum SaveOutcome {
        RUNNING,
        SUCCEEDED,
        FAILED,
        UNKNOWN
    }

    public enum BackAction {
        NONE,
        IGNORE,
        SEND_BACK,
        CLOSE_LOADING,
        CLOSE_ERROR_SHELL
    }

    /** 映射到 Android View.IMPORTANT_FOR_ACCESSIBILITY_*；REMOVED 表示视图已移除/不在树中。 */
    public enum A11yImportance {
        NO,
        YES,
        AUTO,
        REMOVED
    }

    /** 一次 save 命令的不可变提交快照（不含日志/PII 输出；仅内存与会话重试预填使用）。 */
    public static final class SaveSnapshot {
        public final long kind;
        public final long amountCents;
        public final long categoryId;
        public final long accountId;
        public final long targetAccountId;
        public final String remark;
        public final long[] photoIds;
        public final long occurredAtMs;
        public final String localDate;
        public final long bookId;
        public final String photosJson;
        public final boolean categoryExplicit;

        public SaveSnapshot(
                long kind,
                long amountCents,
                long categoryId,
                long accountId,
                long targetAccountId,
                String remark,
                long[] photoIds,
                long occurredAtMs,
                String localDate,
                long bookId,
                String photosJson,
                boolean categoryExplicit) {
            this.kind = kind;
            this.amountCents = amountCents;
            this.categoryId = categoryId;
            this.accountId = accountId;
            this.targetAccountId = targetAccountId;
            this.remark = remark == null ? "" : remark;
            this.photoIds = photoIds == null ? new long[0] : photoIds.clone();
            this.occurredAtMs = occurredAtMs;
            this.localDate = localDate == null ? "" : localDate;
            this.bookId = bookId;
            this.photosJson = photosJson == null ? "" : photosJson;
            this.categoryExplicit = categoryExplicit;
        }
    }

    public static final class SaveOperation {
        public final long operationId;
        public final long sessionId;
        public final long requestId;
        public final long draftId;
        public final boolean quick;
        public final SaveSnapshot snapshot;
        public SaveOutcome state = SaveOutcome.RUNNING;
        public int resultCode;
        public boolean engineLost;
        public boolean orphan;

        SaveOperation(long operationId, long sessionId, long requestId, long draftId,
                boolean quick, SaveSnapshot snapshot) {
            this.operationId = operationId;
            this.sessionId = sessionId;
            this.requestId = requestId;
            this.draftId = draftId;
            this.quick = quick;
            this.snapshot = snapshot;
        }
    }

    public static final class CommandRequest {
        public final long sessionId;
        public final long requestId;
        public final String type;
        public final SaveSnapshot saveSnapshot;
        public final String photoSource;

        public CommandRequest(long sessionId, long requestId, String type,
                SaveSnapshot saveSnapshot, String photoSource) {
            this.sessionId = sessionId;
            this.requestId = requestId;
            this.type = type;
            this.saveSnapshot = saveSnapshot;
            this.photoSource = photoSource;
        }

        public static CommandRequest simple(long sessionId, long requestId, String type) {
            return new CommandRequest(sessionId, requestId, type, null, null);
        }
    }

    /** 宿主按字段执行副作用；所有计数字段由状态机维护，宿主不重复计数。 */
    public static final class Effects {
        public long sessionId;
        public boolean sessionStarted;
        public boolean retryStarted;
        public boolean startEngine;
        public boolean sendOpen;
        public boolean sendClose;
        public long closingToken;
        public boolean sendBack;
        public long backToken;
        public long abortSessionId;
        public boolean showLoadingCancel;
        public boolean removeLoadingShell;
        public boolean releasePartial;
        public boolean updateErrorOnly;
        public boolean showErrorShell;
        public ErrorKind errorKind = ErrorKind.NONE;
        public boolean releaseFull;
        public boolean cleanupStaging;
        public long cleanupOrphanOperationId;
        public long cancelPendingPhotoRequestId;
        public boolean reattachRoot;
        public boolean destroyBadEngine;
        public boolean notifyDraftPending;
        public boolean sendCommandResult;
        public String commandType;
        public long commandRequestId;
        public int commandResultCode;
        public boolean sendPhotoResult;
        public long photoRequestId;
        public int photoResultCode;
        public boolean showDraftSavedToast;

        public boolean isEmpty() {
            return !sessionStarted && !retryStarted && !startEngine && !sendOpen && !sendClose
                    && !sendBack && abortSessionId == 0L && !showLoadingCancel
                    && !removeLoadingShell && !releasePartial && !updateErrorOnly
                    && !showErrorShell && !releaseFull && !cleanupStaging
                    && cleanupOrphanOperationId == 0L && cancelPendingPhotoRequestId == 0L
                    && !reattachRoot && !destroyBadEngine && !notifyDraftPending
                    && !sendCommandResult && !sendPhotoResult && !showDraftSavedToast;
        }
    }

    public static final class CommandDecision {
        public boolean accepted;
        public String rejectCode;
        public String type;
        public long requestId;
        public long sessionId;
        public long operationId;
        public boolean startSave;
        public boolean startDiscard;
        public boolean startPhoto;
        public String photoSource;
        public boolean startCreateGroup;
        public boolean startCreateCategory;
        public boolean showDraftSavedToast;
        public Effects effects = new Effects();
    }

    public static final class BackDecision {
        public BackAction action = BackAction.NONE;
        public long sessionId;
        public long backToken;
        public Effects effects = new Effects();
    }

    public static final class A11ySpec {
        public final A11yImportance scrim;
        public final A11yImportance root;
        public final A11yImportance loadingShell;
        public final A11yImportance loadingCancel;
        public final A11yImportance errorShell;
        public final A11yImportance errorTitle;
        public final A11yImportance errorMessage;
        public final A11yImportance errorButtons;
        public final A11yImportance flutterView;
        public final boolean loadingShellVisible;
        public final boolean loadingCancelVisible;
        public final boolean errorShellVisible;
        public final boolean errorTitleLiveRegion;
        public final boolean focusErrorTitle;
        public final boolean rootDetachedFromWindow;

        A11ySpec(A11yImportance scrim, A11yImportance root, A11yImportance loadingShell,
                A11yImportance loadingCancel, A11yImportance errorShell,
                A11yImportance errorTitle, A11yImportance errorMessage,
                A11yImportance errorButtons, A11yImportance flutterView,
                boolean loadingShellVisible, boolean loadingCancelVisible,
                boolean errorShellVisible, boolean errorTitleLiveRegion,
                boolean focusErrorTitle, boolean rootDetachedFromWindow) {
            this.scrim = scrim;
            this.root = root;
            this.loadingShell = loadingShell;
            this.loadingCancel = loadingCancel;
            this.errorShell = errorShell;
            this.errorTitle = errorTitle;
            this.errorMessage = errorMessage;
            this.errorButtons = errorButtons;
            this.flutterView = flutterView;
            this.loadingShellVisible = loadingShellVisible;
            this.loadingCancelVisible = loadingCancelVisible;
            this.errorShellVisible = errorShellVisible;
            this.errorTitleLiveRegion = errorTitleLiveRegion;
            this.focusErrorTitle = focusErrorTitle;
            this.rootDetachedFromWindow = rootDetachedFromWindow;
        }
    }

    private static final class PhotoRequest {
        final long requestId;
        final String source;

        PhotoRequest(long requestId, String source) {
            this.requestId = requestId;
            this.source = source;
        }
    }

    private long nextSessionId = 0L;
    private long nextOperationId = 0L;
    private long nextBackToken = 0L;
    private long nextClosingToken = 0L;

    private long activeSessionId = 0L;
    private long draftId = 0L;
    private boolean quick = false;
    private Phase phase = Phase.HIDDEN;
    private ErrorKind errorKind = ErrorKind.NONE;

    private boolean shellRendered = false;
    private boolean engineCreated = false;
    private boolean engineReady = false;
    private boolean engineUnhealthy = false;
    private boolean engineStarted = false;
    private boolean openSent = false;
    private boolean interactiveReceived = false;
    private boolean engineLost = false;
    private boolean cancelVisible = false;
    private boolean partialReleased = false;
    private boolean cleaned = true;
    private boolean abortSent = false;
    private boolean rootDetached = false;
    private boolean discardInFlight = false;
    private boolean backPending = false;
    private long pendingBackToken = 0L;
    private long closingToken = 0L;
    private boolean closingAckDone = false;
    private String closeReason = null;
    private long pendingCommandRequestId = 0L;
    private String pendingCommandType = null;
    private final Map<Long, String> pendingAsyncCommands = new LinkedHashMap<>();
    private SaveOperation activeSave = null;
    private SaveOperation lastSave = null;
    private SaveSnapshot retrySnapshot = null;
    private PhotoRequest pendingPhoto = null;
    private boolean stagingCleanedForContext = false;

    private long panelRequestedAtMs = 0L;
    private long payloadReadyAtMs = 0L;
    private long loadingVisibleAtMs = 0L;
    private long engineReadyAtMs = 0L;
    private long openSentAtMs = 0L;
    private long interactiveAtMs = 0L;

    private long partialReleaseCount = 0L;
    private long fullReleaseCount = 0L;
    private long stagingCleanupCount = 0L;
    private long orphanCleanupCount = 0L;
    private long abortCount = 0L;
    private long reattachRootCount = 0L;

    // ---- 只读视图/观测 ----

    public synchronized long getSessionId() {
        return activeSessionId;
    }

    public synchronized long getDraftId() {
        return draftId;
    }

    public synchronized boolean isQuick() {
        return quick;
    }

    public synchronized Phase getPhase() {
        return phase;
    }

    public synchronized ErrorKind getErrorKind() {
        return errorKind;
    }

    public synchronized boolean isShellRendered() {
        return shellRendered;
    }

    public synchronized boolean isEngineCreated() {
        return engineCreated;
    }

    public synchronized boolean isEngineReady() {
        return engineReady;
    }

    public synchronized boolean isEngineStarted() {
        return engineStarted;
    }

    public synchronized boolean isEngineUnhealthy() {
        return engineUnhealthy;
    }

    public synchronized boolean isEngineLost() {
        return engineLost || phase == Phase.ENGINE_LOST;
    }

    public synchronized boolean isEngineUsable() {
        return engineCreated && engineReady && engineStarted && !engineUnhealthy && !engineLost;
    }

    public synchronized boolean isOpenSent() {
        return openSent;
    }

    public synchronized boolean isInteractiveReceived() {
        return interactiveReceived;
    }

    public synchronized boolean isCancelVisible() {
        return cancelVisible;
    }

    public synchronized boolean isPartialReleased() {
        return partialReleased;
    }

    public synchronized boolean isClosing() {
        return phase == Phase.CLOSING;
    }

    /** 当前 gracefulClose 的原因，仅在 CLOSING 阶段非空。 */
    public synchronized String getCloseReason() {
        return closeReason;
    }

    public synchronized boolean isDiscardInFlight() {
        return discardInFlight;
    }

    public synchronized boolean isPhotoPending() {
        return pendingPhoto != null;
    }

    public synchronized boolean isPhotoPending(long sessionId, long requestId) {
        return sessionId != 0L && sessionId == activeSessionId && pendingPhoto != null
                && pendingPhoto.requestId == requestId;
    }

    public synchronized long getPendingPhotoRequestId() {
        return pendingPhoto == null ? 0L : pendingPhoto.requestId;
    }

    public synchronized String getPendingPhotoSource() {
        return pendingPhoto == null ? null : pendingPhoto.source;
    }

    public synchronized long getClosingToken() {
        return closingToken;
    }

    public synchronized long getPendingBackToken() {
        return backPending ? pendingBackToken : 0L;
    }

    public synchronized boolean hasPendingBack() {
        return backPending;
    }

    public synchronized SaveOperation getActiveSaveOperation() {
        return activeSave != null && activeSave.state == SaveOutcome.RUNNING ? activeSave : null;
    }

    public synchronized SaveOperation getLastSaveOperation() {
        return lastSave;
    }

    public synchronized boolean hasRunningSave() {
        return activeSave != null && activeSave.state == SaveOutcome.RUNNING;
    }

    public synchronized SaveSnapshot getRetrySnapshot() {
        return retrySnapshot;
    }

    public synchronized int getPendingAsyncCommandCount() {
        return pendingAsyncCommands.size();
    }

    public synchronized boolean isAsyncCommandPending(long requestId) {
        return pendingAsyncCommands.containsKey(requestId);
    }

    public synchronized boolean canSendAppearanceChanged() {
        return activeSessionId != 0L && openSent && engineReady && !engineUnhealthy && !engineLost
                && (phase == Phase.LOADING || phase == Phase.INTERACTIVE);
    }

    public synchronized long getPanelRequestedAtMs() {
        return panelRequestedAtMs;
    }

    public synchronized long getPayloadReadyAtMs() {
        return payloadReadyAtMs;
    }

    public synchronized long getLoadingVisibleAtMs() {
        return loadingVisibleAtMs;
    }

    public synchronized long getEngineReadyAtMs() {
        return engineReadyAtMs;
    }

    public synchronized long getOpenSentAtMs() {
        return openSentAtMs;
    }

    public synchronized long getInteractiveAtMs() {
        return interactiveAtMs;
    }

    public synchronized long getPartialReleaseCount() {
        return partialReleaseCount;
    }

    public synchronized long getFullReleaseCount() {
        return fullReleaseCount;
    }

    public synchronized long getStagingCleanupCount() {
        return stagingCleanupCount;
    }

    public synchronized long getOrphanCleanupCount() {
        return orphanCleanupCount;
    }

    public synchronized long getAbortCount() {
        return abortCount;
    }

    public synchronized long getReattachRootCount() {
        return reattachRootCount;
    }

    // ---- A11y 四态表 ----

    public synchronized A11ySpec getA11ySpec() {
        switch (phase) {
            case HIDDEN:
                return new A11ySpec(
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        false, false, false, false, false, false);
            case LOADING:
                return new A11ySpec(
                        A11yImportance.NO, A11yImportance.NO, A11yImportance.NO,
                        cancelVisible ? A11yImportance.YES : A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.NO,
                        true, cancelVisible, false, false, false, false);
            case INTERACTIVE:
            case SUBMITTING:
            case CLOSING:
                return new A11ySpec(
                        A11yImportance.NO, A11yImportance.NO, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.AUTO,
                        false, false, false, false, false, false);
            case PHOTO_DETOUR:
                return new A11ySpec(
                        A11yImportance.NO, A11yImportance.NO, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED,
                        false, false, false, false, false, true);
            case ERROR_SHELL:
                return new A11ySpec(
                        A11yImportance.NO, A11yImportance.NO, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.NO, A11yImportance.YES,
                        A11yImportance.YES, A11yImportance.YES, A11yImportance.REMOVED,
                        false, false, true, true, true, false);
            case ENGINE_LOST:
                return new A11ySpec(
                        A11yImportance.NO, A11yImportance.NO, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED, A11yImportance.REMOVED,
                        A11yImportance.REMOVED,
                        false, false, false, false, false, false);
            default:
                return getA11ySpec();
        }
    }

    // ---- 会话开始 / 重试 ----

    /** 新会话入口；若旧会话仍活动则先完整清理（abort 一次、不删旧草稿）再开始新 sessionId。 */
    public synchronized Effects startSession(long draftIdIn, boolean quickIn,
            long requestedAtMs, long payloadReadyMs) {
        Effects e = new Effects();
        if (phase != Phase.HIDDEN) {
            Effects old = hardReleaseInternal("replaced", payloadReadyMs, true);
            mergeInto(e, old);
        }
        if (engineUnhealthy) {
            engineReady = false;
            engineUnhealthy = false;
            engineStarted = false;
        }
        nextSessionId += 1L;
        activeSessionId = nextSessionId;
        draftId = draftIdIn;
        quick = quickIn;
        phase = Phase.LOADING;
        errorKind = ErrorKind.NONE;
        shellRendered = false;
        engineCreated = false;
        openSent = false;
        interactiveReceived = false;
        engineLost = false;
        cancelVisible = false;
        partialReleased = false;
        cleaned = false;
        abortSent = false;
        rootDetached = false;
        discardInFlight = false;
        backPending = false;
        pendingBackToken = 0L;
        closingToken = 0L;
        closingAckDone = false;
        closeReason = null;
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        pendingAsyncCommands.clear();
        pendingPhoto = null;
        retrySnapshot = null;
        stagingCleanedForContext = false;
        panelRequestedAtMs = requestedAtMs;
        payloadReadyAtMs = payloadReadyMs;
        loadingVisibleAtMs = 0L;
        engineReadyAtMs = 0L;
        openSentAtMs = 0L;
        interactiveAtMs = 0L;
        e.sessionId = activeSessionId;
        e.sessionStarted = true;
        return e;
    }

    public synchronized void markPayloadReady(long sessionId, long nowMs) {
        if (sessionId == activeSessionId && activeSessionId != 0L && payloadReadyAtMs == 0L) {
            payloadReadyAtMs = nowMs;
        }
    }

    /** ERROR_SHELL 重试：新 sessionId 回到 LOADING，保留草稿/失败快照/staging；SAVE_UNKNOWN 禁止重试。 */
    public synchronized Effects retryFromErrorShell(long requestedAtMs, long nowMs) {
        Effects e = new Effects();
        if (phase != Phase.ERROR_SHELL || errorKind == ErrorKind.SAVE_UNKNOWN
                || activeSave != null) {
            return e;
        }
        nextSessionId += 1L;
        activeSessionId = nextSessionId;
        phase = Phase.LOADING;
        errorKind = ErrorKind.NONE;
        shellRendered = false;
        engineCreated = false;
        engineReady = false;
        engineUnhealthy = false;
        engineStarted = false;
        engineLost = false;
        cancelVisible = false;
        partialReleased = false;
        cleaned = false;
        abortSent = false;
        rootDetached = false;
        discardInFlight = false;
        backPending = false;
        pendingBackToken = 0L;
        closingToken = 0L;
        closingAckDone = false;
        closeReason = null;
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        pendingAsyncCommands.clear();
        pendingPhoto = null;
        openSent = false;
        interactiveReceived = false;
        panelRequestedAtMs = requestedAtMs;
        payloadReadyAtMs = 0L;
        loadingVisibleAtMs = 0L;
        engineReadyAtMs = 0L;
        openSentAtMs = 0L;
        interactiveAtMs = 0L;
        e.sessionId = activeSessionId;
        e.sessionStarted = true;
        e.retryStarted = true;
        return e;
    }

    // ---- 首帧与 engine 生命周期 ----

    public synchronized boolean canStartEngine(long sessionId) {
        return sessionId == activeSessionId && activeSessionId != 0L && phase == Phase.LOADING
                && shellRendered && !engineCreated && !engineLost && !engineUnhealthy;
    }

    public synchronized Effects onShellRendered(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.LOADING
                || shellRendered) {
            return e;
        }
        shellRendered = true;
        loadingVisibleAtMs = nowMs;
        e.sessionId = sessionId;
        e.startEngine = true;
        return e;
    }

    /** 宿主在 engine 构造并 attach 后调用；freshEngine=false 表示复用已 ready 的暖 engine。 */
    public synchronized Effects onEngineAttached(long sessionId, boolean freshEngine, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.LOADING
                || !shellRendered || engineCreated) {
            return e;
        }
        if (freshEngine) {
            engineReady = false;
            engineReadyAtMs = 0L;
            engineStarted = true;
        } else {
            engineStarted = true;
            if (engineReady) {
                engineReadyAtMs = nowMs;
            }
        }
        engineUnhealthy = false;
        engineLost = false;
        engineCreated = true;
        e.sessionId = sessionId;
        return e;
    }

    public synchronized Effects onOverlayReady(long nowMs) {
        Effects e = new Effects();
        // 只接受当前会话 LOADING 中已 attach 的 engine；超时/坏 engine 迟到的 overlayReady 不得复活它。
        if (phase != Phase.LOADING || !engineCreated || engineUnhealthy || engineLost
                || engineReady) {
            return e;
        }
        engineReady = true;
        engineStarted = true;
        engineUnhealthy = false;
        engineReadyAtMs = nowMs;
        if (activeSessionId != 0L && shellRendered && !openSent) {
            openSent = true;
            openSentAtMs = nowMs;
            e.sessionId = activeSessionId;
            e.sendOpen = true;
        }
        return e;
    }

    public synchronized Effects takeOpenToSend(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.LOADING
                || !shellRendered || !engineCreated || !engineReady || openSent || engineLost) {
            return e;
        }
        openSent = true;
        openSentAtMs = nowMs;
        e.sessionId = sessionId;
        e.sendOpen = true;
        return e;
    }

    public synchronized Effects onInteractive(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.LOADING
                || !openSent || interactiveReceived || engineLost) {
            return e;
        }
        interactiveReceived = true;
        interactiveAtMs = nowMs;
        phase = Phase.INTERACTIVE;
        cancelVisible = false;
        e.sessionId = sessionId;
        e.removeLoadingShell = true;
        return e;
    }

    public synchronized Effects onEngineCreateFailed(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase == Phase.HIDDEN) {
            return e;
        }
        if (phase != Phase.LOADING) {
            return onEngineLost(sessionId, nowMs);
        }
        engineUnhealthy = true;
        engineReady = false;
        engineStarted = false;
        engineLost = true;
        return releasePartialInternal(ErrorKind.OPEN_FAILED, nowMs, false, true);
    }

    public synchronized Effects onEngineLost(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase == Phase.HIDDEN) {
            return e;
        }
        engineUnhealthy = true;
        engineReady = false;
        engineStarted = false;
        engineLost = true;
        switch (phase) {
            case SUBMITTING:
                phase = Phase.ENGINE_LOST;
                if (activeSave != null) {
                    activeSave.engineLost = true;
                }
                e.sessionId = sessionId;
                e.destroyBadEngine = true;
                return e;
            case ENGINE_LOST:
                if (activeSave != null) {
                    activeSave.engineLost = true;
                }
                e.sessionId = sessionId;
                e.destroyBadEngine = true;
                return e;
            case CLOSING: {
                Effects release = hardReleaseInternal("engine_lost_closing", nowMs, false);
                release.destroyBadEngine = true;
                return release;
            }
            case ERROR_SHELL:
                e.sessionId = sessionId;
                e.destroyBadEngine = true;
                return e;
            case PHOTO_DETOUR: {
                Effects partial = releasePartialInternal(
                        ErrorKind.INTERACTIVE_LOST, nowMs, false, true);
                partial.destroyBadEngine = true;
                return partial;
            }
            case LOADING:
            case INTERACTIVE:
            default: {
                if (phase == Phase.INTERACTIVE && discardInFlight) {
                    // 用户已点“取消”（删草稿后关闭），engine 丢失不应再弹错误壳。
                    Effects release = hardReleaseInternal(
                            "engine_lost_discarding", nowMs, false);
                    release.destroyBadEngine = true;
                    return release;
                }
                ErrorKind kind = phase == Phase.LOADING
                        ? ErrorKind.OPEN_FAILED : ErrorKind.INTERACTIVE_LOST;
                Effects partial = releasePartialInternal(kind, nowMs, false, true);
                partial.destroyBadEngine = true;
                return partial;
            }
        }
    }

    public synchronized void resetEngine() {
        engineReady = false;
        engineUnhealthy = false;
        engineStarted = false;
        engineReadyAtMs = 0L;
    }

    // ---- 超时 ----

    public synchronized Effects onTimer(TimerKind kind, long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase == Phase.HIDDEN
                || kind == null) {
            return e;
        }
        switch (kind) {
            case LOADING_CANCEL:
                if (phase == Phase.LOADING && !interactiveReceived && !cancelVisible) {
                    cancelVisible = true;
                    e.sessionId = sessionId;
                    e.showLoadingCancel = true;
                }
                return e;
            case OPEN_INTERACTIVE:
                if (phase == Phase.LOADING && openSent && !interactiveReceived && !engineLost) {
                    boolean attemptAbort = openSent && engineReady && !engineUnhealthy
                            && !engineLost && !abortSent;
                    Effects partial = releasePartialInternal(
                            ErrorKind.OPEN_FAILED, nowMs, attemptAbort, true);
                    partial.destroyBadEngine = true;
                    return partial;
                }
                return e;
            case BACK_ACK:
                if (phase == Phase.INTERACTIVE && backPending) {
                    backPending = false;
                    pendingBackToken = 0L;
                    boolean attemptAbort = openSent && engineReady && !engineUnhealthy
                            && !engineLost && !abortSent;
                    Effects partial = releasePartialInternal(
                            ErrorKind.INTERACTIVE_LOST, nowMs, attemptAbort, true);
                    partial.destroyBadEngine = true;
                    return partial;
                }
                return e;
            case CLOSE_ACK:
                if (phase == Phase.CLOSING) {
                    return hardReleaseInternal("close_timeout", nowMs, false);
                }
                return e;
            case COMMAND_ACCEPT:
                if (pendingCommandRequestId != 0L && phase == Phase.INTERACTIVE) {
                    pendingCommandRequestId = 0L;
                    pendingCommandType = null;
                    boolean attemptAbort = openSent && engineReady && !engineUnhealthy
                            && !engineLost && !abortSent;
                    Effects partial = releasePartialInternal(
                            ErrorKind.INTERACTIVE_LOST, nowMs, attemptAbort, true);
                    partial.destroyBadEngine = true;
                    return partial;
                }
                if (phase != Phase.INTERACTIVE) {
                    pendingCommandRequestId = 0L;
                    pendingCommandType = null;
                }
                return e;
            case PHOTO_TIMEOUT:
                if (phase == Phase.PHOTO_DETOUR && pendingPhoto != null) {
                    PhotoRequest request = pendingPhoto;
                    return finishPhoto(request.requestId, PHOTO_RESULT_UNAVAILABLE);
                }
                return e;
            default:
                return e;
        }
    }

    // ---- BACK ----

    public synchronized BackDecision dispatchBack(long nowMs) {
        BackDecision decision = new BackDecision();
        if (phase == Phase.HIDDEN || activeSessionId == 0L) {
            return decision;
        }
        decision.sessionId = activeSessionId;
        switch (phase) {
            case LOADING:
                decision.action = BackAction.CLOSE_LOADING;
                decision.effects = cancelLoadingInternal(nowMs);
                return decision;
            case INTERACTIVE:
                if (discardInFlight || backPending) {
                    decision.action = BackAction.IGNORE;
                    return decision;
                }
                nextBackToken += 1L;
                pendingBackToken = nextBackToken;
                backPending = true;
                decision.action = BackAction.SEND_BACK;
                decision.backToken = pendingBackToken;
                decision.effects.sessionId = activeSessionId;
                decision.effects.sendBack = true;
                decision.effects.backToken = pendingBackToken;
                return decision;
            case ERROR_SHELL:
                decision.action = BackAction.CLOSE_ERROR_SHELL;
                decision.effects = closeErrorShellInternal(nowMs);
                return decision;
            case PHOTO_DETOUR:
            case SUBMITTING:
            case ENGINE_LOST:
            case CLOSING:
            default:
                decision.action = BackAction.IGNORE;
                return decision;
        }
    }

    public synchronized boolean onBackHandled(long sessionId, long backToken) {
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.INTERACTIVE
                || !backPending || backToken != pendingBackToken) {
            return false;
        }
        backPending = false;
        pendingBackToken = 0L;
        return true;
    }

    // ---- 命令 ----

    public synchronized boolean armCommandAccept(long sessionId, long requestId, long nowMs) {
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.INTERACTIVE
                || requestId == 0L || pendingCommandRequestId != 0L) {
            return false;
        }
        pendingCommandRequestId = requestId;
        pendingCommandType = "command";
        return true;
    }

    public synchronized boolean completeCommandAccept(long sessionId, long requestId) {
        if (sessionId == 0L || sessionId != activeSessionId || requestId == 0L
                || pendingCommandRequestId != requestId) {
            return false;
        }
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        return true;
    }

    public synchronized CommandDecision onCommand(CommandRequest request, long nowMs) {
        CommandDecision decision = new CommandDecision();
        if (request == null || request.type == null) {
            decision.rejectCode = "invalid_args";
            return decision;
        }
        decision.type = request.type;
        decision.requestId = request.requestId;
        decision.sessionId = activeSessionId;
        if (request.sessionId == 0L || request.sessionId != activeSessionId) {
            decision.rejectCode = "stale_session";
            return decision;
        }
        if (request.requestId == 0L) {
            decision.rejectCode = "invalid_args";
            return decision;
        }
        if (isDuplicateRequestId(request.requestId)) {
            decision.rejectCode = "duplicate_request";
            return decision;
        }
        if (phase != Phase.INTERACTIVE) {
            decision.rejectCode = "invalid_state";
            return decision;
        }
        if (discardInFlight) {
            decision.rejectCode = "busy_discard";
            return decision;
        }
        if (pendingPhoto != null) {
            decision.rejectCode = "busy_photo";
            return decision;
        }
        String type = request.type;
        if ("save".equals(type)) {
            if (request.saveSnapshot == null) {
                decision.rejectCode = "invalid_args";
                return decision;
            }
            if (hasRunningSave()) {
                decision.rejectCode = "busy_saving";
                return decision;
            }
            clearPendingBack();
            nextOperationId += 1L;
            SaveOperation op = new SaveOperation(
                    nextOperationId, activeSessionId, request.requestId, draftId, quick,
                    request.saveSnapshot);
            activeSave = op;
            lastSave = null;
            retrySnapshot = null;
            phase = Phase.SUBMITTING;
            decision.accepted = true;
            decision.operationId = op.operationId;
            decision.startSave = true;
            decision.effects.sessionId = activeSessionId;
            return decision;
        }
        if ("discardAndClose".equals(type)) {
            clearPendingBack();
            decision.accepted = true;
            if (quick) {
                decision.effects = gracefulCloseInternal("discard", nowMs);
                return decision;
            }
            discardInFlight = true;
            decision.startDiscard = true;
            decision.effects.sessionId = activeSessionId;
            return decision;
        }
        if ("dismiss".equals(type)) {
            clearPendingBack();
            decision.accepted = true;
            decision.effects = gracefulCloseInternal("dismiss", nowMs);
            return decision;
        }
        if ("saveDraftClose".equals(type)) {
            clearPendingBack();
            decision.accepted = true;
            decision.showDraftSavedToast = true;
            decision.effects = gracefulCloseInternal("save_draft", nowMs);
            decision.effects.showDraftSavedToast = true;
            decision.effects.sendCommandResult = true;
            decision.effects.commandType = "saveDraftClose";
            decision.effects.commandRequestId = request.requestId;
            decision.effects.commandResultCode = 0;
            return decision;
        }
        if ("createGroup".equals(type) || "createCategory".equals(type)) {
            pendingAsyncCommands.put(request.requestId, type);
            decision.accepted = true;
            decision.startCreateGroup = "createGroup".equals(type);
            decision.startCreateCategory = "createCategory".equals(type);
            decision.effects.sessionId = activeSessionId;
            return decision;
        }
        if ("pickPhoto".equals(type)) {
            String source = request.photoSource;
            if (source == null || !(PanelPhotoSources.CAMERA.equals(source)
                    || PanelPhotoSources.GALLERY.equals(source))) {
                decision.rejectCode = "invalid_args";
                return decision;
            }
            clearPendingBack();
            pendingPhoto = new PhotoRequest(request.requestId, source);
            rootDetached = false;
            phase = Phase.PHOTO_DETOUR;
            decision.accepted = true;
            decision.startPhoto = true;
            decision.photoSource = source;
            decision.effects.sessionId = activeSessionId;
            return decision;
        }
        decision.rejectCode = "unknown_type";
        return decision;
    }

    private boolean isDuplicateRequestId(long requestId) {
        if (activeSave != null && activeSave.state == SaveOutcome.RUNNING
                && activeSave.requestId == requestId) {
            return true;
        }
        if (pendingAsyncCommands.containsKey(requestId)) {
            return true;
        }
        return pendingPhoto != null && pendingPhoto.requestId == requestId;
    }

    private void clearPendingBack() {
        backPending = false;
        pendingBackToken = 0L;
    }

    public synchronized Effects onDiscardFinished(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.INTERACTIVE
                || !discardInFlight) {
            return e;
        }
        discardInFlight = false;
        return gracefulCloseInternal("discard", nowMs);
    }

    public synchronized boolean completeAsyncCommand(long sessionId, long requestId) {
        if (sessionId == 0L || sessionId != activeSessionId) {
            return false;
        }
        String type = pendingAsyncCommands.remove(requestId);
        if (type == null || phase != Phase.INTERACTIVE) {
            return false;
        }
        return true;
    }

    // ---- 照片 detour ----

    public synchronized boolean onPhotoRootDetached(long sessionId) {
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.PHOTO_DETOUR
                || pendingPhoto == null || rootDetached) {
            return false;
        }
        rootDetached = true;
        return true;
    }

    public synchronized Effects onPhotoResult(long sessionId, long requestId, int code,
            long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.PHOTO_DETOUR
                || pendingPhoto == null || pendingPhoto.requestId != requestId) {
            return e;
        }
        return finishPhoto(requestId, code);
    }

    public synchronized Effects onPhotoLaunchFailed(long sessionId, long requestId, int code,
            long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.PHOTO_DETOUR
                || pendingPhoto == null || pendingPhoto.requestId != requestId) {
            return e;
        }
        return finishPhoto(requestId, code);
    }

    private Effects finishPhoto(long requestId, int code) {
        Effects e = new Effects();
        e.sessionId = activeSessionId;
        e.photoRequestId = requestId;
        e.photoResultCode = code;
        e.sendPhotoResult = true;
        pendingPhoto = null;
        phase = Phase.INTERACTIVE;
        if (rootDetached) {
            rootDetached = false;
            e.reattachRoot = true;
            reattachRootCount += 1L;
        }
        return e;
    }

    // ---- SaveOperation 三终态 ----

    public synchronized Effects onSaveResult(long operationId, SaveOutcome outcome, int code,
            long nowMs) {
        Effects e = new Effects();
        if (outcome == null || outcome == SaveOutcome.RUNNING || operationId == 0L
                || activeSave == null || activeSave.operationId != operationId
                || activeSave.state != SaveOutcome.RUNNING) {
            return e;
        }
        SaveOperation op = activeSave;
        op.state = outcome;
        op.resultCode = code;
        lastSave = op;
        e.sessionId = op.sessionId;
        if (phase == Phase.HIDDEN || op.sessionId != activeSessionId) {
            // 服务销毁/替换后迟到的保存结果：UI 已清理，只按结果清理保留的 staging。
            op.orphan = true;
            activeSave = null;
            e.cleanupOrphanOperationId = op.operationId;
            orphanCleanupCount += 1L;
            stagingCleanupCount += 1L;
            return e;
        }
        if (phase == Phase.SUBMITTING) {
            activeSave = null;
            if (outcome == SaveOutcome.SUCCEEDED) {
                // 先放回可关闭态，再由 gracefulCloseInternal 发 close/走强制清理。
                phase = Phase.INTERACTIVE;
                Effects close = gracefulCloseInternal("save_success", nowMs);
                mergeInto(e, close);
                e.sendCommandResult = true;
                e.commandType = "save";
                e.commandRequestId = op.requestId;
                e.commandResultCode = 0;
                return e;
            }
            if (outcome == SaveOutcome.FAILED) {
                phase = Phase.INTERACTIVE;
                clearPendingBack();
                e.sendCommandResult = true;
                e.commandType = "save";
                e.commandRequestId = op.requestId;
                e.commandResultCode = code;
                return e;
            }
            // UNKNOWN：engine 存活也切到只可关闭的原生错误壳，不自动重试/不补通知。
            retrySnapshot = null;
            Effects partial = releasePartialInternal(
                    ErrorKind.SAVE_UNKNOWN, nowMs, canAttemptAbort(), true);
            partial.destroyBadEngine = true;
            return partial;
        }
        if (phase == Phase.ENGINE_LOST) {
            activeSave = null;
            if (outcome == SaveOutcome.SUCCEEDED) {
                Effects release = hardReleaseInternal(
                        "save_success_engine_lost", nowMs, false);
                release.destroyBadEngine = true;
                return release;
            }
            if (outcome == SaveOutcome.FAILED) {
                retrySnapshot = op.snapshot;
                Effects partial = releasePartialInternal(
                        ErrorKind.SAVE_FAILED, nowMs, false, true);
                partial.destroyBadEngine = true;
                return partial;
            }
            retrySnapshot = null;
            Effects partial = releasePartialInternal(
                    ErrorKind.SAVE_UNKNOWN, nowMs, false, true);
            partial.destroyBadEngine = true;
            return partial;
        }
        if (phase == Phase.ERROR_SHELL) {
            activeSave = null;
            if (outcome == SaveOutcome.SUCCEEDED) {
                Effects release = hardReleaseInternal(
                        "save_success_after_error", nowMs, false);
                release.destroyBadEngine = true;
                return release;
            }
            retrySnapshot = outcome == SaveOutcome.FAILED ? op.snapshot : null;
            errorKind = outcome == SaveOutcome.FAILED
                    ? ErrorKind.SAVE_FAILED : ErrorKind.SAVE_UNKNOWN;
            e.updateErrorOnly = true;
            e.showErrorShell = true;
            e.errorKind = errorKind;
            return e;
        }
        // 其他状态（不应出现）：仅清理活动保存标记，迟到结果丢弃。
        activeSave = null;
        return e;
    }

    private boolean canAttemptAbort() {
        return openSent && engineReady && !engineUnhealthy && !engineLost && !abortSent;
    }

    // ---- 释放三入口 ----

    public synchronized Effects gracefulClose(String reason, long nowMs) {
        return gracefulCloseInternal(reason == null ? "close" : reason, nowMs);
    }

    private Effects gracefulCloseInternal(String reason, long nowMs) {
        Effects e = new Effects();
        if (phase == Phase.HIDDEN || activeSessionId == 0L) {
            return e;
        }
        if (phase == Phase.CLOSING) {
            return e;
        }
        if (phase == Phase.ERROR_SHELL) {
            return closeErrorShellInternal(nowMs);
        }
        if (phase == Phase.SUBMITTING || phase == Phase.ENGINE_LOST) {
            return e;
        }
        if (discardInFlight) {
            return e;
        }
        if (phase == Phase.PHOTO_DETOUR) {
            return hardReleaseInternal("close_photo_detour", nowMs, true);
        }
        if (phase != Phase.LOADING && phase != Phase.INTERACTIVE) {
            return e;
        }
        clearPendingBack();
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        if (openSent && engineCreated && engineReady && !engineLost && !engineUnhealthy) {
            phase = Phase.CLOSING;
            closingToken += 1L;
            nextClosingToken = closingToken;
            closingAckDone = false;
            closeReason = reason;
            e.sessionId = activeSessionId;
            e.sendClose = true;
            e.closingToken = closingToken;
            return e;
        }
        return hardReleaseInternal("graceful_no_engine", nowMs, true);
    }

    public synchronized Effects onCloseAck(long sessionId, long nowMs) {
        Effects e = new Effects();
        if (sessionId == 0L || sessionId != activeSessionId || phase != Phase.CLOSING
                || closingAckDone) {
            return e;
        }
        closingAckDone = true;
        return hardReleaseInternal("close_ack", nowMs, false);
    }

    public synchronized Effects releaseUiPartial(ErrorKind kind, long nowMs) {
        Effects e = new Effects();
        if (phase == Phase.HIDDEN || activeSessionId == 0L) {
            return e;
        }
        if (phase == Phase.CLOSING) {
            return e;
        }
        if (phase == Phase.ERROR_SHELL) {
            if (kind != null && kind != ErrorKind.NONE) {
                errorKind = kind;
            }
            e.sessionId = activeSessionId;
            e.updateErrorOnly = true;
            e.showErrorShell = true;
            e.errorKind = errorKind;
            return e;
        }
        boolean attemptAbort = phase != Phase.ENGINE_LOST && canAttemptAbort();
        return releasePartialInternal(kind, nowMs, attemptAbort, true);
    }

    private Effects releasePartialInternal(ErrorKind kind, long nowMs,
            boolean attemptAbort, boolean markBad) {
        Effects e = new Effects();
        if (phase == Phase.HIDDEN || activeSessionId == 0L) {
            return e;
        }
        long sid = activeSessionId;
        e.sessionId = sid;
        if (attemptAbort && openSent && !abortSent) {
            e.abortSessionId = sid;
            abortSent = true;
            abortCount += 1L;
        }
        if (pendingPhoto != null) {
            e.cancelPendingPhotoRequestId = pendingPhoto.requestId;
            pendingPhoto = null;
        }
        if (rootDetached) {
            rootDetached = false;
            e.reattachRoot = true;
            reattachRootCount += 1L;
        }
        clearPendingBack();
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        pendingAsyncCommands.clear();
        if (markBad) {
            engineUnhealthy = true;
            engineReady = false;
            engineStarted = false;
            engineLost = true;
        }
        phase = Phase.ERROR_SHELL;
        errorKind = kind == null || kind == ErrorKind.NONE ? ErrorKind.OPEN_FAILED : kind;
        partialReleased = true;
        cleaned = false;
        cancelVisible = false;
        e.releasePartial = true;
        e.showErrorShell = true;
        e.errorKind = errorKind;
        if (markBad) {
            e.destroyBadEngine = true;
        }
        partialReleaseCount += 1L;
        e.updateErrorOnly = false;
        return e;
    }

    public synchronized Effects hardRelease(String reason, long nowMs) {
        return hardReleaseInternal(reason == null ? "hard_release" : reason, nowMs, true);
    }

    private Effects hardReleaseInternal(String reason, long nowMs, boolean allowAbort) {
        Effects e = new Effects();
        if (phase == Phase.HIDDEN || activeSessionId == 0L) {
            return e;
        }
        long sid = activeSessionId;
        e.sessionId = sid;
        if (allowAbort && openSent && engineReady && !engineUnhealthy && !engineLost
                && !abortSent) {
            e.abortSessionId = sid;
            abortSent = true;
            abortCount += 1L;
        }
        if (pendingPhoto != null) {
            e.cancelPendingPhotoRequestId = pendingPhoto.requestId;
            pendingPhoto = null;
        }
        e.releaseFull = true;
        fullReleaseCount += 1L;
        boolean saveRunning = activeSave != null && activeSave.state == SaveOutcome.RUNNING;
        if (saveRunning) {
            // 在途 SaveOperation 不打断；staging 保留到结果返回或下次 purge。
            activeSave.orphan = true;
            activeSave.engineLost = activeSave.engineLost || engineLost || engineUnhealthy;
        } else if (!stagingCleanedForContext) {
            e.cleanupStaging = true;
            stagingCleanedForContext = true;
            stagingCleanupCount += 1L;
        }
        if (activeSave == null || !saveRunning) {
            retrySnapshot = null;
        }
        phase = Phase.HIDDEN;
        cleaned = true;
        resetSessionContextPreserveSaves();
        return e;
    }

    private void resetSessionContextPreserveSaves() {
        activeSessionId = 0L;
        draftId = 0L;
        quick = false;
        errorKind = ErrorKind.NONE;
        shellRendered = false;
        engineCreated = false;
        openSent = false;
        interactiveReceived = false;
        engineLost = false;
        cancelVisible = false;
        partialReleased = false;
        abortSent = false;
        rootDetached = false;
        discardInFlight = false;
        backPending = false;
        pendingBackToken = 0L;
        closingToken = 0L;
        closingAckDone = false;
        closeReason = null;
        pendingCommandRequestId = 0L;
        pendingCommandType = null;
        pendingAsyncCommands.clear();
        pendingPhoto = null;
    }

    public synchronized Effects cancelLoading(long nowMs) {
        return cancelLoadingInternal(nowMs);
    }

    private Effects cancelLoadingInternal(long nowMs) {
        Effects e = new Effects();
        if (phase != Phase.LOADING || activeSessionId == 0L) {
            return e;
        }
        boolean autoDraft = !quick && draftId != 0L;
        Effects release = hardReleaseInternal("loading_cancel", nowMs, true);
        release.notifyDraftPending = autoDraft;
        return release;
    }

    public synchronized Effects closeErrorShell(long nowMs) {
        return closeErrorShellInternal(nowMs);
    }

    private Effects closeErrorShellInternal(long nowMs) {
        Effects e = new Effects();
        if (phase != Phase.ERROR_SHELL || activeSessionId == 0L) {
            return e;
        }
        boolean autoDraft = !quick && draftId != 0L;
        boolean notify = autoDraft && errorKind != ErrorKind.SAVE_UNKNOWN;
        Effects release = hardReleaseInternal("error_close", nowMs, true);
        release.notifyDraftPending = notify;
        return release;
    }

    private static void mergeInto(Effects target, Effects source) {
        if (source == null) {
            return;
        }
        target.abortSessionId = source.abortSessionId != 0L
                ? source.abortSessionId : target.abortSessionId;
        target.sendOpen = target.sendOpen || source.sendOpen;
        target.sendClose = target.sendClose || source.sendClose;
        if (source.closingToken != 0L) {
            target.closingToken = source.closingToken;
        }
        target.sendBack = target.sendBack || source.sendBack;
        if (source.backToken != 0L) {
            target.backToken = source.backToken;
        }
        target.showLoadingCancel = target.showLoadingCancel || source.showLoadingCancel;
        target.removeLoadingShell = target.removeLoadingShell || source.removeLoadingShell;
        target.releasePartial = target.releasePartial || source.releasePartial;
        target.updateErrorOnly = target.updateErrorOnly || source.updateErrorOnly;
        target.showErrorShell = target.showErrorShell || source.showErrorShell;
        if (source.errorKind != ErrorKind.NONE) {
            target.errorKind = source.errorKind;
        }
        target.releaseFull = target.releaseFull || source.releaseFull;
        target.cleanupStaging = target.cleanupStaging || source.cleanupStaging;
        if (source.cleanupOrphanOperationId != 0L) {
            target.cleanupOrphanOperationId = source.cleanupOrphanOperationId;
        }
        if (source.cancelPendingPhotoRequestId != 0L) {
            target.cancelPendingPhotoRequestId = source.cancelPendingPhotoRequestId;
        }
        target.reattachRoot = target.reattachRoot || source.reattachRoot;
        target.destroyBadEngine = target.destroyBadEngine || source.destroyBadEngine;
        target.notifyDraftPending = target.notifyDraftPending || source.notifyDraftPending;
        target.sendCommandResult = target.sendCommandResult || source.sendCommandResult;
        if (source.commandType != null) {
            target.commandType = source.commandType;
        }
        if (source.commandRequestId != 0L) {
            target.commandRequestId = source.commandRequestId;
        }
        if (source.commandResultCode != 0) {
            target.commandResultCode = source.commandResultCode;
        }
        target.sendPhotoResult = target.sendPhotoResult || source.sendPhotoResult;
        if (source.photoRequestId != 0L) {
            target.photoRequestId = source.photoRequestId;
        }
        if (source.photoResultCode != 0) {
            target.photoResultCode = source.photoResultCode;
        }
        target.showDraftSavedToast = target.showDraftSavedToast || source.showDraftSavedToast;
        target.sessionStarted = target.sessionStarted || source.sessionStarted;
        target.retryStarted = target.retryStarted || source.retryStarted;
        target.startEngine = target.startEngine || source.startEngine;
    }

    /** photo source 字符串与 {@link PanelPhotoActivity} 常量一致。 */
    public static final class PanelPhotoSources {
        public static final String CAMERA = "camera";
        public static final String GALLERY = "gallery";

        private PanelPhotoSources() {}
    }
}
