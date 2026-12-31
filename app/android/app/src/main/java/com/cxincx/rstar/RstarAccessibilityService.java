package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.os.Handler;
import android.os.Looper;
import android.view.accessibility.AccessibilityEvent;

/**
 * 自动记账无障碍桩（系统胶水；改动需走 ADR，见 AGENTS.md『公共边界』）。
 *
 * <p>只做系统接口胶水：包名/事件过滤、服务配置、面板/通知回调。悬浮面板宿主
 * 已迁到 {@link RecordPanelHost}，本类只保留委托、静态入口与全部 JNI 声明。
 * 取树、采集、支付宝延迟、JNI 调用在 {@link AutoEventPipeline}；
 * 文本解析/入库全部在 Rust（librstar_bridge.so）。
 */
public class RstarAccessibilityService extends AccessibilityService {

    static {
        System.loadLibrary("rstar_bridge");
    }

    /** 当前服务实例（应用进程内唯一；供「预览悬浮窗」静态入口使用）。 */
    static volatile RstarAccessibilityService sInstance;

    /** 服务是否已实际连接（仅「系统里已启用」不够，需等系统绑定后才算运行中）。 */
    public static boolean isRunning() {
        return sInstance != null;
    }

    private final Handler mMain = new Handler(Looper.getMainLooper());
    private AutoEventPipeline mPipeline;

    @Override
    protected void onServiceConnected() {
        super.onServiceConnected();
        sInstance = this;
        RecordPanelHost.onServiceConnected(this);
        if (mPipeline == null) {
            mPipeline = new AutoEventPipeline(this);
        }
        mPipeline.start();
        DiagLog.line(this, "service connected");
        try {
            ServiceDiagnostics.configure(this);
        } catch (RuntimeException e) {
            DiagLog.line(this, "configure failed: " + e);
        }
        try {
            DiagLog.line(this, "rules " + nativeRulesInfo());
        } catch (RuntimeException e) {
            DiagLog.line(this, "rules info failed: " + e);
        }
        ServiceDiagnostics.log(this);
        ServiceKeepAlive.start(this);
        AutoOcr.onForegroundServiceConnected(this);
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent ev) {
        if (ev == null) {
            return;
        }
        CharSequence pkgCs = ev.getPackageName();
        String pkg = pkgCs == null ? "" : pkgCs.toString();
        AutoOcr.noteForegroundAccessibilityEvent(pkg, getPackageName(), ev); // 前台确认兜底证据，仅记录状态事件包名/时间
        // ① 自身 UI/输入法/系统 UI 忽略：遍历 Flutter 语义树会占住主线程（曾 ANR）。
        if (pkg.isEmpty()
                || pkg.equals(getPackageName())
                || pkg.contains("inputmethod")
                || pkg.equals("com.android.systemui")) {
            return;
        }
        // ② 只处理监听白名单（Rust 动态 watch 快照；非目标应用零遍历）。
        if (!WatchedPackages.isWatched(pkg)) {
            return;
        }
        // ③ 只关心窗口状态/内容变化。
        int type = ev.getEventType();
        if (type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
                && type != AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED) {
            return;
        }
        AutoEventPipeline p = mPipeline;
        if (p == null) {
            return;
        }
        try {
            p.onEvent(this, ev, pkg, type);
        } catch (RuntimeException e) {
            DiagLog.line(this, "onEvent failed pkg=" + pkg + " err=" + e);
            android.util.Log.w("RstarAutoDiag", "onEvent failed pkg=" + pkg, e);
        }
    }

    @Override
    public void onInterrupt() {
        DiagLog.line(this, "service interrupt");
        if (mPipeline != null) {
            mPipeline.clearPending();
        }
    }

    @Override
    public void onDestroy() {
        DiagLog.line(this, "service destroy");
        sInstance = null;
        mMain.removeCallbacksAndMessages(null);
        try {
            stopForeground(true);
        } catch (RuntimeException e) {
            // 未成功 startForeground 时忽略
        }
        RecordPanelHost.release(this);
        AutoOcr.clearFeedback();
        AutoOcr.releaseIfIdle(this, "ServiceDestroy");
        if (mPipeline != null) {
            mPipeline.shutdown();
            mPipeline = null;
        }
        super.onDestroy();
    }

    /** 由 Rust 实现（实例方法：Rust 侧经 this 取 filesDir 并回调 notifyAdded）。
     * 返回 {@link AutoResult} 结果码。包级可见：同包流水线直接调用。 */
    native int nativeOnEvent(String pkg, String activity, String versionName, long versionCode, long nowMs, int hour, String[] texts);

    /** 兼容保留：内置监听范围查询（守卫已改用 {@link WatchedPackages} 动态快照）。 */
    static native boolean nativeIsWatchedPackage(String pkg);

    /** 当前规则条数（诊断用：`extra=N categories=M`）。 */
    private native String nativeRulesInfo();

    /** 悬浮窗数据（JSON）：草稿面板；draftId=0 为快速记账面板（均由 Rust 组装）。 */
    native String nativePanelData(long draftId);

    /** 悬浮窗「保存」：确认草稿入库（Rust 负责映射/余额/通知；photosJson 为 staging 清单，空串=无照片）。 */
    native int nativeConfirmDraft(long draftId, int kind, long amountCents,
            long categoryId, long accountId, long targetAccountId, String remark, String photosJson, long occurredAtMs);

    /** 悬浮窗「取消」：删除草稿。 */
    native void nativeDiscardDraft(long draftId);

    /** Rust 存下草稿后回调：后台读面板数据，再回主线程弹悬浮窗（WP-23a2）。 */
    public void showPanel(long draftId) {
        RecordPanelHost.show(this, draftId);
    }

    /** 静态入口：应用侧「预览悬浮窗」。返回 false = 服务未连接，调用方应提示用户启用。 */
    public static boolean showPanelForDraft(long draftId) {
        RstarAccessibilityService svc = sInstance;
        if (svc == null) {
            android.util.Log.w("RstarAutoDiag", "showPanelForDraft: service instance is null");
            return false;
        }
        svc.showPanel(draftId);
        return true;
    }

    /** 关闭悬浮窗（旧 OCR 流程进入前调用）；面板自身释放由宿主按会话幂等处理。 */
    void dismissPanel() {
        RecordPanelHost.dismiss(this);
    }

    /** Rust 入库成功后回调：发系统通知（文案由 Rust 传入）。 */
    public void notifyAdded(String title, String text) {
        RstarNotifier.notifyAdded(this, title, text);
    }
}
