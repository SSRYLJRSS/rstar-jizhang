package com.cxincx.rstar;

import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import java.util.Calendar;

/**
 * 通知监听兜底（C4 / ADR-0059）。
 *
 * <p>先按白名单过滤包名，再读通知标题与正文（text/bigText/subText/textLines 合并）；
 * 不读 RemoteViews/图片。识别交给 Rust（`parse_notification`），入库/跨通道去重
 * 与无障碍共用同一套逻辑。用户需在系统“通知使用权限”里授权。
 *
 * <p>线程模型：系统回调只做廉价过滤并取出字符串，真正的 JNI/入库全部投递到
 * `rstar-notif` 线程；主线程不做逐条磁盘 IO。过滤刻意“少而宽”——宁可重复
 * 交给 Rust 的持久事件键判断，也不能在这里按时间窗误杀真实交易。
 */
public class RstarNotificationListener extends NotificationListenerService {

    static {
        System.loadLibrary("rstar_bridge");
    }

    /** 断线重绑退避（毫秒）；重试 3 次仍失败就等系统自己重绑，避免 bind 循环。 */
    private static final long[] REBIND_BACKOFF_MS = {5_000L, 20_000L, 60_000L};

    private static volatile boolean sConnected;

    private final NotifThread worker = new NotifThread("rstar-notif");
    private volatile boolean mDestroyed;
    private long mConnectedAtMs;
    private int mRebindAttempts;

    /** 供 Dart 区分“已授权但未连接”和“已连接”（系统勾选 ≠ 服务已绑定）。 */
    public static boolean isConnected() {
        return sConnected;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        worker.start();
    }

    @Override
    public void onListenerConnected() {
        sConnected = true;
        mConnectedAtMs = System.currentTimeMillis();
        mRebindAttempts = 0;
        worker.start();
        DiagLog.line(this, "listener connected");
        WatchedPackages.ensureLoaded(this);
        replayActive();
    }

    /**
     * 连接时系统不会补发已经存在的通知：主动重放当前 active 通知。
     *
     * <p>枚举本身是跨进程 binder 调用，放到 worker 上做，避免通知多时卡住系统
     * 回调线程；重放受 {@link NotificationPayload#MAX_AGE_MS} /
     * {@link NotificationPayload#REPLAY_MAX_AGE_MS} 约束，且身份用通知 key，
     * 重复重放不会重复入账。只读通知文本，不读 RemoteViews。
     */
    private void replayActive() {
        worker.post(
                () -> {
                    if (mDestroyed) {
                        return;
                    }
                    final StatusBarNotification[] active;
                    try {
                        active = getActiveNotifications();
                    } catch (RuntimeException e) {
                        return;
                    }
                    if (active == null) {
                        return;
                    }
                    for (StatusBarNotification sbn : active) {
                        collect(sbn, true);
                    }
                });
    }

    @Override
    public void onListenerDisconnected() {
        sConnected = false;
        DiagLog.line(this, "listener disconnected");
        // 有界退避重绑：系统通常会自动重绑，但部分 ROM 在进程被冻结/降权后不再
        // 回调；重试 3 次仍失败就停手，避免 bind→disconnect→rebind 循环。
        scheduleRebind();
    }

    private void scheduleRebind() {
        if (mDestroyed) {
            return;
        }
        int attempt = mRebindAttempts;
        if (attempt >= REBIND_BACKOFF_MS.length) {
            return;
        }
        mRebindAttempts = attempt + 1;
        worker.postDelayed(
                () -> {
                    if (mDestroyed || sConnected) {
                        return;
                    }
                    try {
                        requestRebind(
                                new android.content.ComponentName(
                                        this, RstarNotificationListener.class));
                    } catch (RuntimeException e) {
                        android.util.Log.w("RstarAutoDiag", "requestRebind failed", e);
                    }
                },
                REBIND_BACKOFF_MS[attempt]);
    }

    @Override
    public void onDestroy() {
        mDestroyed = true;
        sConnected = false;
        worker.quit();
        super.onDestroy();
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        if (DevCaptureBridge.isNoticeCaptureActive()) {
            try {
                DevCaptureBridge.onNotificationPosted(this, sbn);
            } catch (Throwable ignored) {
                // 调试旁路任何异常都不能影响生产通知记账路径。
            }
        }
        collect(sbn, false);
    }

    /**
     * 统一过滤入口：实时回调与连接重放共用；过滤与取文本的细节在
     * {@link NotificationPayload}，这里只做线程投递。
     *
     * @param replay true = 连接时重放 active 通知，套用更短的陈年上限
     */
    private void collect(StatusBarNotification sbn, boolean replay) {
        if (sbn == null || mDestroyed) {
            return;
        }
        NotificationPayload p =
                NotificationPayload.from(sbn, getPackageName(), replay, mConnectedAtMs);
        if (p == null) {
            return;
        }
        // 只把字符串与 long 投给 worker，不跨线程持有 StatusBarNotification。
        worker.post(() -> handle(p.pkg, p.key, p.title, p.body, p.postedAt));
    }

    private void handle(String pkg, String key, String title, String body, long postedAt) {
        try {
            if (mDestroyed) {
                return;
            }
            if (AutoPrefs.paused(this)) {
                // 暂停与无障碍入口同义：只挡新识别，不调 JNI、不入库，也不影响已有草稿。
                DiagLog.line(this, "notif paused, skip pkg=" + pkg);
                return;
            }
            // 通知白名单判断可能在版本变化时重读快照，放在 worker 上避免占用回调线程。
            if (!WatchedPackages.isNoticeWatched(pkg)) {
                return;
            }
            AppVersion.Version version = AppVersion.lookup(this, pkg);
            int code = nativeOnNotification(
                    pkg, key, title, body,
                    version.versionName, version.versionCode,
                    postedAt, hourOf(postedAt));
            // logcat 在部分 ROM 是空的，诊断文件是唯一可观测通道；DiagLog 已异步写盘，
            // 只记包名与结果码，不落正文。
            android.util.Log.d("RstarAutoDiag", "notif pkg=" + pkg + " result=" + code);
            DiagLog.line(this, "notif pkg=" + pkg + " result=" + code);
        } catch (Throwable t) {
            // Error（NoSuchMethodError/UnsatisfiedLinkError）只杀线程，必须自己兜住。
            android.util.Log.e("RstarAutoDiag", "notif failed pkg=" + pkg, t);
        }
    }

    /**
     * Rust 入库后回调：优先复用无障碍服务的悬浮窗；无障碍未开启时退化为系统通知，
     * 否则通知通道识别出的草稿对用户完全不可见（2026-12-09 审查 S0）。
     */
    void showPanel(long draftId) {
        if (RstarAccessibilityService.isRunning()) {
            RstarAccessibilityService.showPanelForDraft(draftId);
        } else {
            RstarNotifier.notifyDraftPending(this);
        }
    }

    /** Rust 入库后回调：发系统通知。 */
    void notifyAdded(String title, String text) {
        RstarNotifier.notifyAdded(this, title, text);
    }

    private static int hourOf(long ms) {
        Calendar c = Calendar.getInstance();
        c.setTimeInMillis(ms);
        return c.get(Calendar.HOUR_OF_DAY);
    }

    private native int nativeOnNotification(
            String pkg, String key, String title, String body,
            String versionName, long versionCode, long nowMs, int hour);
}
