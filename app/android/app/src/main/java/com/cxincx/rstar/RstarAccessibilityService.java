package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;

/**
 * 自动记账无障碍桩（≤200 行，改动需走 ADR，见 AGENTS.md §7）。
 * 采集叶子节点文本后整体交给 Rust（librstar_bridge.so），Java 侧不做任何解析；
 * Rust 入库/存草稿后回调 {@link #notifyAdded} 或 {@link #showPanel}（WP-23a2 悬浮窗）。
 *
 * <p>悬浮窗绘制在 {@code AutoPanel}（Kotlin），数据/入库全部由 Rust 提供。
 */
public class RstarAccessibilityService extends AccessibilityService {

    static {
        System.loadLibrary("rstar_bridge");
    }

    /** 同一包的事件节流窗口（内容变化事件非常密集，遍历整棵树会阻塞主线程）。 */
    private static final long EVENT_THROTTLE_MS = 300;
    /** 通知渠道 id（ASCII 标识，非用户可见文案；显示名由 Rust 传入）。 */
    private static final String CHANNEL_ID = "auto_bill";
    /** 通知 id（单一自动记账通知，后到覆盖）。 */
    private static final int NOTIFY_ID = 1;

    /** 当前服务实例（应用进程内唯一；供「预览悬浮窗」静态入口使用）。 */
    private static volatile RstarAccessibilityService sInstance;

    /** 服务是否已实际连接（仅「系统里已启用」不够，需等系统绑定后才算运行中）。 */
    public static boolean isRunning() {
        return sInstance != null;
    }

    private final Handler mMain = new Handler(Looper.getMainLooper());
    /**
     * 解析/入库专用线程（ADR-0038）。
     *
     * <p>SQLite 锁冲突时 Rust 侧 busy_timeout 最长 5s，绝不能在无障碍主线程上等；
     * 采集仍在主线程完成，只把「包名 + 文本」投递到这里，事件天然串行。
     */
    private HandlerThread mWorkerThread;
    private Handler mWorker;
    private AutoPanel mPanel;
    /** 包名 → 上次处理时间（uptimeMillis）；只保留少量支付应用。 */
    private final java.util.HashMap<String, Long> mLastEventAt = new java.util.HashMap<>();
    @Override
    protected void onServiceConnected() {
        super.onServiceConnected();
        sInstance = this;
        mWorkerThread = new HandlerThread("rstar-auto");
        mWorkerThread.start();
        mWorker = new Handler(mWorkerThread.getLooper());
    }

    @Override
    public void onDestroy() {
        dismissPanel();
        if (mWorkerThread != null) {
            mWorkerThread.quitSafely();
            mWorkerThread = null;
            mWorker = null;
        }
        sInstance = null;
        super.onDestroy();
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent ev) {
        if (ev == null) {
            return;
        }
        CharSequence pkgCs = ev.getPackageName();
        String pkg = pkgCs == null ? "" : pkgCs.toString();
        // ① 自身 UI/输入法/系统 UI 忽略：遍历 Flutter 语义树会占住主线程（曾 ANR）。
        if (pkg.isEmpty() || pkg.equals(getPackageName())
                || pkg.contains("inputmethod") || pkg.equals("com.android.systemui")) {
            return;
        }
        // ② 只处理支付/购物白名单（与 Rust AUTO_APPS 同源；非目标应用零遍历）。
        if (!nativeIsWatchedPackage(pkg)) return;
        // ③ 只关心窗口状态/内容变化；内容变化高频 → 同包 300ms 节流（状态变化不节流）。
        int type = ev.getEventType();
        if (type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
                && type != AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED) return;
        if (type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            long uptime = android.os.SystemClock.uptimeMillis();
            Long last = mLastEventAt.get(pkg);
            if (last != null && uptime - last < EVENT_THROTTLE_MS) return;
            mLastEventAt.put(pkg, uptime);
        }
        CharSequence clsCs = ev.getClassName();
        String cls = clsCs == null ? "" : clsCs.toString();
        ArrayList<String> texts = new ArrayList<>();
        AccessibilityNodeInfo root = ev.getSource();
        if (root != null) {
            AccessibilityTexts.collect(root, texts, 0);
            root.recycle();
        }
        long nowMs = System.currentTimeMillis();
        int hour = java.util.Calendar.getInstance().get(java.util.Calendar.HOUR_OF_DAY);
        final String[] payload = texts.toArray(new String[0]);
        Handler worker = mWorker;
        if (worker == null) {
            // 服务连接前/销毁后的事件直接丢弃（重新连接后支付页会再发状态事件）
            return;
        }
        // ADR-0038：解析 + SQLite 入库串行跑在后台线程，主线程只负责采集。
        worker.post(() -> nativeOnEvent(pkg, cls, nowMs, hour, payload));
    }

    /** 由 Rust 实现（实例方法：Rust 侧经 this 取 filesDir 并回调 notifyAdded）。
     * 返回 true 表示本次页面已消费（用于调试与日志）。 */
    private native boolean nativeOnEvent(String pkg, String activity, long nowMs, int hour,
            String[] texts);

    /** 包名是否在自动记账监听范围（Rust `AUTO_APPS`，静态方法）。 */
    private static native boolean nativeIsWatchedPackage(String pkg);

    /** 悬浮窗数据（JSON）：草稿 + 账本/账户/分类 + 文案（由 Rust 组装）。 */
    native String nativePanelData(long draftId);

    /** 悬浮窗「保存」：确认草稿入库（Rust 负责映射/余额/通知）。 */
    native boolean nativeConfirmDraft(long draftId, int kind, long amountCents,
            long categoryId, long accountId, long targetAccountId, String remark);

    /** 悬浮窗「取消」：删除草稿。 */
    native void nativeDiscardDraft(long draftId);

    /** Rust 存下草稿后回调：在主线程弹出悬浮窗（WP-23a2）。 */
    public void showPanel(long draftId) {
        mMain.post(() -> {
            dismissPanel();
            mPanel = AutoPanel.show(this, draftId);
            android.util.Log.d("RSTAR", "showPanel posted, panel=" + (mPanel != null));
        });
    }

    /** 静态入口：应用侧「预览悬浮窗」（服务未启用时静默）。 */
    public static void showPanelForDraft(long draftId) {
        RstarAccessibilityService svc = sInstance;
        if (svc != null) {
            android.util.Log.d("RSTAR", "showPanelForDraft draft=" + draftId);
            svc.showPanel(draftId);
        } else {
            android.util.Log.w("RSTAR", "showPanelForDraft: service instance is null");
        }
    }

    /** 关闭悬浮窗（保存/取消/服务销毁时）。 */
    void dismissPanel() {
        if (mPanel != null) {
            mPanel.dismiss();
            mPanel = null;
        }
    }

    /** Rust 入库成功（或转账跳过）后回调：发系统通知。
     * 渠道在 API 26+ 按需创建；标题/正文均由 Rust 传入，Java 侧不写死文案。 */
    @SuppressWarnings("deprecation") // API < 26 分支的 Notification.Builder(Context)
    public void notifyAdded(String title, String text) {
        if (title == null || text == null) {
            return;
        }
        NotificationManager nm =
                (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm == null) {
            return;
        }
        Notification.Builder b;
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel ch = new NotificationChannel(CHANNEL_ID, title,
                    NotificationManager.IMPORTANCE_DEFAULT);
            nm.createNotificationChannel(ch);
            b = new Notification.Builder(this, CHANNEL_ID);
        } else {
            b = new Notification.Builder(this);
        }
        b.setContentTitle(title)
                .setContentText(text)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setAutoCancel(true);
        try {
            nm.notify(NOTIFY_ID, b.build());
        } catch (RuntimeException e) {
            android.util.Log.w("RstarAuto", "notify failed", e);
        }
    }

    @Override
    public void onInterrupt() {
        // no-op
    }
}
