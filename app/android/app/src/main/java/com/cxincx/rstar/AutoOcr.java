package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.app.KeyguardManager;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.ColorSpace;
import android.graphics.Point;
import android.hardware.HardwareBuffer;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Display;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import com.cxincx.rstar_flutter.R;
import com.equationl.ncnnandroidppocr.OCR;
import com.equationl.ncnnandroidppocr.bean.Device;
import com.equationl.ncnnandroidppocr.bean.DrawModel;
import com.equationl.ncnnandroidppocr.bean.ImageSize;
import com.equationl.ncnnandroidppocr.bean.ModelType;
import com.equationl.ncnnandroidppocr.bean.OcrResult;
import com.equationl.ncnnandroidppocr.bean.OcrTextLineResult;

import java.util.ArrayList;
import java.util.Calendar;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 截图 OCR 的服务胶水（ADR-0079）。
 *
 * <p>只负责：前置门控、收起通知栏并确认前台白名单包、无障碍 takeScreenshot、
 * HardwareBuffer → 软件 Bitmap 生命周期、ncnn OCR 检测、按行组装 bbox/置信度并调用
 * Rust JNI、结果小横幅与脱敏诊断。规则/币种/入库/草稿全部在 Rust；截图与位图只在
 * 内存里处理，不落盘、不缓存。
 */
final class AutoOcr {

    private static final String TAG = "RstarAutoDiag";
    /** 覆盖系统最低截屏间隔，减少连点触发 ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT。 */
    private static final long MIN_INTERVAL_MS = 1200L;
    /** 截屏发起后的看门狗：覆盖冷启动模型、截屏回调、OCR 与 JNI，超时释放单飞。 */
    private static final long WATCHDOG_MS = 5000L;
    /** 最后一次识别后闲置释放模型，避免长期占用 native 内存。 */
    private static final long IDLE_RELEASE_MS = 5L * 60L * 1000L;
    private static final long FOREGROUND_POLL_MS = 80L;
    /** 透明触发页 finish 后等待系统把焦点/窗口状态还给底层应用，再开始前台确认。 */
    private static final long TRIGGER_SETTLE_MS = 350L;
    private static final int MAX_DIAG_WINDOWS = 8;

    private static final AtomicBoolean BUSY = new AtomicBoolean(false);
    private static final AtomicLong REQUEST_SEQ = new AtomicLong(0L);
    private static final AtomicLong ACTIVE_SEQ = new AtomicLong(0L);
    private static final AtomicLong LAST_ATTEMPT_ELAPSED_MS = new AtomicLong(0L);
    private static final AtomicLong RELEASE_GEN = new AtomicLong(0L);

    private static final ScheduledExecutorService OCR_EXECUTOR =
            Executors.newSingleThreadScheduledExecutor(
                    r -> daemonThread(r, "rstar-ocr"));
    private static final ExecutorService CAPTURE_EXECUTOR =
            Executors.newSingleThreadExecutor(
                    r -> daemonThread(r, "rstar-ocr-capture"));
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    /** OCR 实例只在 OCR_EXECUTOR 线程创建/使用/release。 */
    private static OCR sOcr;
    private static long sLastInitMs = 0L;
    private static volatile boolean sEngineReady = false;
    private static volatile boolean sEngineUnavailable = false;
    /** 多源前台确认与最近受支持应用窗口事件证据。 */
    private static final OcrForegroundResolver FOREGROUND_RESOLVER = new OcrForegroundResolver();

    private AutoOcr() {}

    static {
        System.loadLibrary("rstar_bridge");
    }

    /**
     * JNI 入口：静态方法第一参在 Rust 侧是 JClass，服务实例 svc 单独传入；
     * 数组并行传递 OCR 行文本/bbox/置信度千分位，避免 Rust 手写 JSON。
     */
    static native int nativeOnOcr(
            RstarAccessibilityService svc,
            String pkg,
            String versionName,
            long versionCode,
            long nowMs,
            int hour,
            String[] texts,
            int[] left,
            int[] top,
            int[] right,
            int[] bottom,
            int[] confPermille,
            int imageWidth,
            int imageHeight);

    private static Thread daemonThread(Runnable r, String name) {
        Thread t = new Thread(r, name);
        t.setDaemon(true);
        return t;
    }

    /** 无障碍服务主回调记录窗口状态事件，供前台确认兜底（仅保存包名/时间）。 */
    static void noteForegroundAccessibilityEvent(
            String pkg, String selfPkg, AccessibilityEvent ev) {
        if (ev == null) {
            return;
        }
        int eventType = ev.getEventType();
        if (eventType != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
                && eventType != AccessibilityEvent.TYPE_WINDOWS_CHANGED) {
            return;
        }
        if (DevCaptureBridge.isEnabled()) {
            DevCaptureBridge.noteAccessibilityEvent(pkg, selfPkg, ev);
        }
        FOREGROUND_RESOLVER.recordWindowEvent(
                pkg,
                selfPkg,
                eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED,
                SystemClock.elapsedRealtime());
    }

    /** 服务连接时重置证据并用可用的窗口/活动根初始化白名单前台 bootstrap。 */
    static void onForegroundServiceConnected(RstarAccessibilityService svc) {
        long now = SystemClock.elapsedRealtime();
        FOREGROUND_RESOLVER.onServiceConnected();
        if (svc == null) {
            return;
        }
        WindowScan scan = scanWindows(svc);
        RootProbe root = probeRootInActiveWindow(svc);
        String pkg = scan.activeAppPkg;
        if (!OcrForegroundResolver.isSupportedPackage(pkg)) {
            pkg = root.pkg;
        }
        if (OcrForegroundResolver.isSupportedPackage(pkg)) {
            FOREGROUND_RESOLVER.recordBootstrap(pkg, now);
        }
    }

    /**
     * 磁贴/通知卡片入口触发：所有前置检查通过后异步执行截屏 → OCR → JNI。
     * 所有路径（成功、前置失败、忙、异常）都会给用户可见反馈。
     */
    static void request(Context ctx) {
        if (ctx == null) {
            return;
        }
        Context rawApp = ctx.getApplicationContext();
        final Context app = rawApp == null ? ctx : rawApp;
        WatchedPackages.ensureLoaded(app);
        // 新请求开始先清掉旧结果横幅与旧草稿面板，避免被下一次截屏带进画面。
        OcrFeedback.clear();
        dismissExistingPanel();
        if (Build.VERSION.SDK_INT < 31) {
            precheckFail(app, R.string.ocr_requires_android12, "ApiBelow31");
            return;
        }
        if (!hasArm64Abi()) {
            precheckFail(app, R.string.ocr_unsupported_abi, "Arm64Unavailable");
            return;
        }
        if (sEngineUnavailable) {
            precheckFail(app, R.string.ocr_engine_unavailable, "EngineUnavailable");
            return;
        }
        final RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null || !RstarAccessibilityService.isRunning()) {
            precheckFail(app, R.string.ocr_service_disconnected, "ServiceDisconnected");
            return;
        }
        if (AutoPrefs.paused(app)) {
            precheckFail(app, R.string.ocr_paused, "Paused");
            return;
        }
        if (isKeyguardLocked(app)) {
            precheckFail(app, R.string.ocr_keyguard_locked, "KeyguardLocked");
            return;
        }
        long now = SystemClock.elapsedRealtime();
        long last = LAST_ATTEMPT_ELAPSED_MS.get();
        if (!BUSY.compareAndSet(false, true)) {
            diag(app, "ocr stage=precheck reason=Busy result=9");
            showFeedback(app, R.string.ocr_busy);
            return;
        }
        if (last > 0 && now - last < MIN_INTERVAL_MS) {
            BUSY.set(false);
            precheckFail(app, R.string.ocr_rate_limited, "RateLimited");
            return;
        }
        LAST_ATTEMPT_ELAPSED_MS.set(now);
        RELEASE_GEN.incrementAndGet();
        final long seq = REQUEST_SEQ.incrementAndGet();
        ACTIVE_SEQ.set(seq);
        if (!sEngineReady) {
            showFeedback(app, R.string.ocr_recognizing);
        }
        try {
            OCR_EXECUTOR.execute(() -> runOcrTask(seq, app, svc));
        } catch (Throwable t) {
            finishRequest(seq, app, R.string.ocr_internal_error,
                    "ocr stage=schedule reason=Rejected result=9");
        }
    }

    /** 磁贴状态副标题资源；返回 0 表示可用。只读 Java 侧稳定事实，不读 Rust configs 镜像。 */
    static int unavailableReasonRes(Context ctx) {
        if (Build.VERSION.SDK_INT < 31) {
            return R.string.ocr_tile_state_api_low;
        }
        if (!hasArm64Abi()) {
            return R.string.ocr_tile_state_no_arm64;
        }
        if (sEngineUnavailable) {
            return R.string.ocr_tile_state_engine_unavailable;
        }
        RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null || !RstarAccessibilityService.isRunning()) {
            return R.string.ocr_tile_state_service_off;
        }
        if (ctx != null) {
            Context app = ctx.getApplicationContext();
            if (app != null && AutoPrefs.paused(app)) {
                return R.string.ocr_tile_state_paused;
            }
        }
        return 0;
    }

    static final class DevOcrLine {
        final String text;
        final int left;
        final int top;
        final int right;
        final int bottom;
        final int confPermille;

        DevOcrLine(
                String text,
                int left,
                int top,
                int right,
                int bottom,
                int confPermille) {
            this.text = text;
            this.left = left;
            this.top = top;
            this.right = right;
            this.bottom = bottom;
            this.confPermille = confPermille;
        }
    }

    static final class DevOcrResult {
        final boolean ok;
        final String error;
        final String message;
        final String pkg;
        final int imageWidth;
        final int imageHeight;
        final ArrayList<DevOcrLine> lines;
        final long captureMs;
        final long ocrMs;
        final long capturedAtMs;

        private DevOcrResult(
                boolean ok,
                String error,
                String message,
                String pkg,
                int imageWidth,
                int imageHeight,
                ArrayList<DevOcrLine> lines,
                long captureMs,
                long ocrMs,
                long capturedAtMs) {
            this.ok = ok;
            this.error = error;
            this.message = message;
            this.pkg = pkg;
            this.imageWidth = imageWidth;
            this.imageHeight = imageHeight;
            this.lines = lines;
            this.captureMs = captureMs;
            this.ocrMs = ocrMs;
            this.capturedAtMs = capturedAtMs;
        }

        static DevOcrResult failure(Context app, String error) {
            return new DevOcrResult(
                    false,
                    error,
                    devErrorMessage(app, error),
                    "",
                    0,
                    0,
                    new ArrayList<DevOcrLine>(),
                    0L,
                    0L,
                    System.currentTimeMillis());
        }

        static DevOcrResult success(
                String pkg,
                int imageWidth,
                int imageHeight,
                ArrayList<DevOcrLine> lines,
                long captureMs,
                long ocrMs,
                long capturedAtMs) {
            return new DevOcrResult(
                    true,
                    null,
                    "",
                    pkg == null ? "" : pkg,
                    imageWidth,
                    imageHeight,
                    lines == null ? new ArrayList<DevOcrLine>() : lines,
                    captureMs,
                    ocrMs,
                    capturedAtMs);
        }
    }

    static interface DevOcrCallback {
        void onResult(DevOcrResult result);
    }

    private static final class DevRequest {
        final long seq;
        final Context app;
        final DevOcrCallback callback;
        final AtomicBoolean done = new AtomicBoolean(false);

        DevRequest(long seq, Context app, DevOcrCallback callback) {
            this.seq = seq;
            this.app = app;
            this.callback = callback;
        }
    }

    /** 本机 OCR 能力预检；返回错误码，可用返回 null。 */
    static String devOcrUnavailableReason() {
        if (Build.VERSION.SDK_INT < 31) {
            return DevOcrErrors.API_BELOW_31;
        }
        if (!hasArm64Abi()) {
            return DevOcrErrors.NO_ARM64;
        }
        if (sEngineUnavailable) {
            return DevOcrErrors.ENGINE_UNAVAILABLE;
        }
        return null;
    }

    /**
     * 开发者 OCR 旁路：复用生产引擎、单飞锁与 API 31+/arm64 门控，截屏前隐藏胶囊；
     * 不经过白名单前台确认，也不调用 nativeOnOcr 写库/弹面板。
     */
    static void captureForDev(Context ctx, final DevOcrCallback callback) {
        if (callback == null) {
            return;
        }
        Context rawApp = ctx == null ? null : ctx.getApplicationContext();
        final Context app = rawApp == null ? ctx : rawApp;
        if (app == null) {
            callback.onResult(DevOcrResult.failure(null, DevOcrErrors.SERVICE_DISCONNECTED));
            return;
        }
        String gate = DevOcrErrors.preBusyGate(Build.VERSION.SDK_INT, hasArm64Abi());
        if (gate != null) {
            callback.onResult(DevOcrResult.failure(app, gate));
            return;
        }
        if (!BUSY.compareAndSet(false, true)) {
            callback.onResult(DevOcrResult.failure(app, DevOcrErrors.BUSY));
            return;
        }
        LAST_ATTEMPT_ELAPSED_MS.set(SystemClock.elapsedRealtime());
        RELEASE_GEN.incrementAndGet();
        final long seq = REQUEST_SEQ.incrementAndGet();
        ACTIVE_SEQ.set(seq);
        final DevRequest req = new DevRequest(seq, app, callback);
        try {
            OCR_EXECUTOR.execute(() -> runDevOcrTask(req));
        } catch (Throwable t) {
            finishDev(req, DevOcrResult.failure(app, DevOcrErrors.CAPTURE_FAILED));
        }
    }

    private static void runDevOcrTask(final DevRequest req) {
        if (req.done.get() || ACTIVE_SEQ.get() != req.seq) {
            return;
        }
        WatchedPackages.ensureLoaded(req.app);
        final RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        boolean serviceRunning = svc != null && RstarAccessibilityService.isRunning();
        String pre =
                DevOcrErrors.precheck(
                        Build.VERSION.SDK_INT,
                        hasArm64Abi(),
                        sEngineUnavailable,
                        serviceRunning,
                        isKeyguardLocked(req.app),
                        false);
        if (pre != null) {
            finishDev(req, DevOcrResult.failure(req.app, pre));
            return;
        }
        if (req.done.get() || ACTIVE_SEQ.get() != req.seq || svc == null) {
            finishDev(req, DevOcrResult.failure(req.app, DevOcrErrors.SERVICE_DISCONNECTED));
            return;
        }
        DevCaptureOverlay.hideForCaptureBlocking();
        OcrFeedback.clearBlocking();
        if (req.done.get() || ACTIVE_SEQ.get() != req.seq) {
            DevCaptureOverlay.restoreAfterCapture();
            return;
        }
        String pkg = "";
        AccessibilityNodeInfo root = null;
        try {
            root = svc.getRootInActiveWindow();
            if (root != null) {
                CharSequence name = root.getPackageName();
                pkg = name == null ? "" : name.toString().trim();
            }
        } catch (Throwable ignored) {
            pkg = "";
        } finally {
            if (root != null) {
                try {
                    root.recycle();
                } catch (Throwable ignored) {
                    // 已回收或平台不提供时忽略。
                }
            }
        }
        if (pkg.isEmpty()) {
            pkg = DevCaptureBridge.currentPackage();
        }
        final String foregroundPkg = pkg == null ? "" : pkg;
        final long taskStart = SystemClock.elapsedRealtime();
        final long capturedAtMs = System.currentTimeMillis();
        MAIN.postDelayed(
                () -> {
                    if (req.done.get()) {
                        return;
                    }
                    if (ACTIVE_SEQ.compareAndSet(req.seq, 0L)) {
                        BUSY.set(false);
                    }
                    finishDev(req, DevOcrResult.failure(req.app, DevOcrErrors.CAPTURE_FAILED));
                },
                WATCHDOG_MS);
        try {
            ScreenshotApi31.captureDev(req, svc, foregroundPkg, taskStart, capturedAtMs);
        } catch (Throwable t) {
            DevCaptureOverlay.restoreAfterCapture();
            finishDev(req, DevOcrResult.failure(req.app, DevOcrErrors.CAPTURE_FAILED));
        }
    }

    private static void runDevOcrOnBitmap(
            final DevRequest req,
            final String pkg,
            final Bitmap bitmap,
            final long captureMs,
            final long capturedAtMs) {
        long ocrStart = SystemClock.elapsedRealtime();
        try {
            if (req.done.get() || ACTIVE_SEQ.get() != req.seq) {
                return;
            }
            if (ensureEngine(req.app) < 0L) {
                finishDev(req, DevOcrResult.failure(req.app, DevOcrErrors.ENGINE_UNAVAILABLE));
                return;
            }
            OcrResult result;
            try {
                result = sOcr.detectBitmap(bitmap, DrawModel.None);
            } catch (Throwable t) {
                finishDev(req, DevOcrResult.failure(req.app, DevOcrErrors.CAPTURE_FAILED));
                return;
            }
            long ocrMs = SystemClock.elapsedRealtime() - ocrStart;
            ArrayList<DevOcrLine> lines = new ArrayList<>();
            if (result != null) {
                List<OcrTextLineResult> rawLines = result.getTextLines();
                if (rawLines != null) {
                    for (OcrTextLineResult line : rawLines) {
                        if (line == null) {
                            continue;
                        }
                        String text = line.getText();
                        if (text == null) {
                            text = "";
                        }
                        int left = 0;
                        int top = 0;
                        int right = 0;
                        int bottom = 0;
                        List<Point> points = line.getPoints();
                        if (points != null && !points.isEmpty()) {
                            int minX = Integer.MAX_VALUE;
                            int minY = Integer.MAX_VALUE;
                            int maxX = Integer.MIN_VALUE;
                            int maxY = Integer.MIN_VALUE;
                            int valid = 0;
                            for (Point p : points) {
                                if (p == null) {
                                    continue;
                                }
                                valid++;
                                if (p.x < minX) {
                                    minX = p.x;
                                }
                                if (p.y < minY) {
                                    minY = p.y;
                                }
                                if (p.x > maxX) {
                                    maxX = p.x;
                                }
                                if (p.y > maxY) {
                                    maxY = p.y;
                                }
                            }
                            if (valid > 0) {
                                left = minX;
                                top = minY;
                                right = maxX;
                                bottom = maxY;
                            }
                        }
                        int conf =
                                Math.max(
                                        0,
                                        Math.min(
                                                1000,
                                                Math.round(line.getConfidence() * 1000f)));
                        lines.add(new DevOcrLine(text, left, top, right, bottom, conf));
                    }
                }
            }
            int imageWidth = bitmap.getWidth();
            int imageHeight = bitmap.getHeight();
            finishDev(
                    req,
                    DevOcrResult.success(
                            pkg,
                            imageWidth,
                            imageHeight,
                            lines,
                            captureMs,
                            ocrMs,
                            capturedAtMs));
        } finally {
            recycleQuietly(bitmap);
        }
    }

    private static void finishDev(DevRequest req, DevOcrResult result) {
        if (req == null || !req.done.compareAndSet(false, true)) {
            return;
        }
        DevCaptureOverlay.restoreAfterCapture();
        if (ACTIVE_SEQ.compareAndSet(req.seq, 0L)) {
            BUSY.set(false);
        }
        try {
            req.callback.onResult(result);
        } catch (Throwable ignored) {
            // 调用方异常不得影响 OCR 线程。
        }
        scheduleIdleRelease(req.app);
    }

    private static String devCaptureFailureError(int errorCode) {
        return DevOcrErrors.captureFailure(
                errorCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_SECURE_WINDOW,
                errorCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS,
                errorCode == AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT);
    }

    private static String devErrorMessage(Context app, String error) {
        int resId;
        if (DevOcrErrors.API_BELOW_31.equals(error)) {
            resId = R.string.ocr_requires_android12;
        } else if (DevOcrErrors.NO_ARM64.equals(error)) {
            resId = R.string.ocr_unsupported_abi;
        } else if (DevOcrErrors.SECURE_WINDOW.equals(error)) {
            resId = R.string.ocr_capture_secure;
        } else if (DevOcrErrors.KEYGUARD_LOCKED.equals(error)) {
            resId = R.string.ocr_keyguard_locked;
        } else if (DevOcrErrors.BUSY.equals(error)) {
            resId = R.string.ocr_busy;
        } else if (DevOcrErrors.SERVICE_DISCONNECTED.equals(error)) {
            resId = R.string.ocr_service_disconnected;
        } else if (DevOcrErrors.ENGINE_UNAVAILABLE.equals(error)) {
            resId = R.string.ocr_engine_unavailable;
        } else {
            resId = R.string.ocr_capture_failed;
        }
        if (app == null) {
            return "";
        }
        try {
            return app.getString(resId);
        } catch (Throwable t) {
            return "";
        }
    }

    private static boolean hasArm64Abi() {
        try {
            String[] abis = Build.SUPPORTED_ABIS;
            if (abis == null) {
                return false;
            }
            for (String abi : abis) {
                if ("arm64-v8a".equals(abi)) {
                    return true;
                }
            }
        } catch (Throwable ignored) {
            // 读取 ABI 失败按不支持处理，避免在无 OCR .so 的设备上触发截屏。
        }
        return false;
    }

    private static boolean isKeyguardLocked(Context app) {
        try {
            KeyguardManager km =
                    (KeyguardManager) app.getSystemService(Context.KEYGUARD_SERVICE);
            return km != null && km.isKeyguardLocked();
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static void precheckFail(Context app, int resId, String reason) {
        diag(app, "ocr stage=precheck reason=" + reason);
        showFeedback(app, resId);
    }

    private static void runOcrTask(final long seq, final Context app, final RstarAccessibilityService svc) {
        if (ACTIVE_SEQ.get() != seq) {
            return;
        }
        waitForTriggerSettle(seq);
        if (ACTIVE_SEQ.get() != seq) {
            return;
        }
        ForegroundResult fg = confirmForeground(seq, app, svc);
        if (fg.pkg == null) {
            finishRequest(
                    seq, app, fg.errorRes,
                    "ocr stage=foreground reason=" + fg.reason + fg.diag);
            return;
        }
        diag(app,
                "ocr stage=foreground reason=Ok pkg=" + fg.pkg
                        + " fg_src=" + OcrForegroundResolver.sourceName(fg.source)
                        + " waited_ms=" + fg.waitedMs);
        long taskStart = SystemClock.elapsedRealtime();
        try {
            // 截屏前再次确认旧横幅已从窗口移除，并复核请求仍有效。
            OcrFeedback.clearBlocking();
            if (ACTIVE_SEQ.get() != seq) {
                return;
            }
            ScreenshotApi31.capture(seq, app, svc, fg.pkg, taskStart);
            // 前台确认不计入看门狗；截屏发起后才开始计时，避免收起通知栏/冷启动误超时。
            MAIN.postDelayed(() -> onWatchdog(seq, app), WATCHDOG_MS);
        } catch (Throwable t) {
            finishRequest(seq, app, R.string.ocr_capture_failed,
                    "ocr stage=capture reason=CaptureFailed");
        }
    }

    /** 透明触发页已触发 request 并立即 finish；给系统 350ms 把前台窗口状态还给底层应用。 */
    private static void waitForTriggerSettle(long seq) {
        long deadline = SystemClock.elapsedRealtime() + TRIGGER_SETTLE_MS;
        while (ACTIVE_SEQ.get() == seq) {
            long remaining = deadline - SystemClock.elapsedRealtime();
            if (remaining <= 0L) {
                break;
            }
            SystemClock.sleep(Math.min(remaining, 40L));
        }
    }

    private static void dismissExistingPanel() {
        final RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null) {
            return;
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            svc.dismissPanel();
        } else {
            MAIN.post(svc::dismissPanel);
        }
    }

    /** 无障碍服务销毁时移除结果横幅；由 {@link RstarAccessibilityService#onDestroy()} 调用。 */
    static void clearFeedback() {
        OcrFeedback.clear();
    }

    private static ForegroundResult confirmForeground(
            final long seq, final Context app, final RstarAccessibilityService svc) {
        // 磁贴入口本身就在快捷设置/控制中心里，点击时面板必然展开：
        // 在主线程按状态机反复请求收起，并用窗口/活动根/最近事件多源确认白名单前台。
        final long start = SystemClock.elapsedRealtime();
        final OcrShadeGate gate = new OcrShadeGate();
        final AtomicInteger dismissTry = new AtomicInteger(0);
        final AtomicInteger dismissOk = new AtomicInteger(0);
        WindowScan lastScan = new WindowScan();
        lastScan.windowCount = -1;
        RootProbe lastRoot = new RootProbe();
        int noActiveWindowStreak = 0;
        boolean systemOverlaySeen = false;
        while (true) {
            long now = SystemClock.elapsedRealtime();
            long elapsed = now - start;
            boolean keyguardLocked = isKeyguardLocked(app);
            if (ACTIVE_SEQ.get() != seq) {
                return ForegroundResult.failure(
                        R.string.ocr_foreground_unknown,
                        "Aborted",
                        foregroundDiag(now, elapsed, "none", svc, dismissTry, dismissOk,
                                lastScan, lastRoot, keyguardLocked,
                                systemOverlaySeen, noActiveWindowStreak));
            }
            if (keyguardLocked) {
                return ForegroundResult.failure(
                        R.string.ocr_keyguard_locked,
                        "KeyguardLocked",
                        foregroundDiag(now, elapsed, "none", svc, dismissTry, dismissOk,
                                lastScan, lastRoot, true,
                                systemOverlaySeen, noActiveWindowStreak));
            }
            WindowScan scan = scanWindows(svc);
            RootProbe root = probeRootInActiveWindow(svc);
            lastScan = scan;
            lastRoot = root;
            if (scan.systemOverlayActive) {
                systemOverlaySeen = true;
            }
            if (scan.windowCount > 0 && !scan.anyActiveWindow && !scan.hadActiveAppWindow) {
                noActiveWindowStreak++;
            } else {
                noActiveWindowStreak = 0;
            }
            OcrForegroundResolver.Decision decision = FOREGROUND_RESOLVER.resolve(
                    elapsed, now, scan.activeAppPkg, root.pkg, scan.systemOverlayActive,
                    keyguardLocked);
            if (decision.result == OcrForegroundResolver.RESULT_CONFIRMED) {
                return ForegroundResult.ok(decision.pkg, decision.source, elapsed);
            }
            if (decision.result == OcrForegroundResolver.RESULT_UNSUPPORTED) {
                return ForegroundResult.failure(
                        R.string.ocr_foreground_unsupported,
                        "ForegroundUnsupported",
                        foregroundDiag(
                                now,
                                elapsed,
                                OcrForegroundResolver.sourceName(decision.source),
                                svc,
                                dismissTry,
                                dismissOk,
                                scan,
                                root,
                                keyguardLocked,
                                systemOverlaySeen,
                                noActiveWindowStreak));
            }
            if (OcrShadeGate.timedOut(elapsed)) {
                return ForegroundResult.failure(
                        R.string.ocr_foreground_unknown,
                        "ForegroundUnknown",
                        foregroundDiag(now, elapsed, "none", svc, dismissTry, dismissOk,
                                scan, root, keyguardLocked,
                                systemOverlaySeen, noActiveWindowStreak));
            }
            int actions = gate.onSample(elapsed);
            if ((actions & OcrShadeGate.ACTION_DISMISS_SHADE) != 0) {
                postGlobalAction(
                        svc,
                        AccessibilityService.GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE,
                        dismissTry,
                        dismissOk);
            }
            long remaining = OcrShadeGate.TIMEOUT_MS - (SystemClock.elapsedRealtime() - start);
            if (remaining > 0L) {
                SystemClock.sleep(Math.min(FOREGROUND_POLL_MS, remaining));
            }
        }
    }

    /** 读取一次窗口列表；回收全部窗口后返回当前活动应用/系统浮层状态。 */
    private static WindowScan scanWindows(RstarAccessibilityService svc) {
        WindowScan out = new WindowScan();
        List<AccessibilityWindowInfo> windows;
        try {
            windows = svc.getWindows();
        } catch (Throwable ignored) {
            windows = null;
        }
        if (windows == null) {
            out.windowCount = -1;
            return out;
        }
        out.windowCount = windows.size();
        for (AccessibilityWindowInfo w : windows) {
            if (w == null) {
                continue;
            }
            try {
                int type;
                try {
                    type = w.getType();
                } catch (Throwable ignored) {
                    continue;
                }
                boolean active;
                try {
                    active = w.isActive();
                    if (!active) {
                        active = w.isFocused();
                    }
                } catch (Throwable ignored) {
                    active = false;
                }
                if (!active) {
                    continue;
                }
                out.anyActiveWindow = true;
                if (type == AccessibilityWindowInfo.TYPE_APPLICATION) {
                    out.hadActiveAppWindow = true;
                    String pkg = activeWindowPackage(w);
                    if (!pkg.isEmpty() && out.activeAppPkg == null) {
                        out.activeAppPkg = pkg;
                    }
                } else if (type == AccessibilityWindowInfo.TYPE_SYSTEM) {
                    out.systemOverlayActive = true;
                }
            } finally {
                recycleWindow(w);
            }
        }
        return out;
    }

    /** 读取活动窗口根节点包名；与 {@code getWindows()} 的窗口根互为独立兜底。 */
    @SuppressWarnings("deprecation")
    private static RootProbe probeRootInActiveWindow(RstarAccessibilityService svc) {
        RootProbe out = new RootProbe();
        AccessibilityNodeInfo root = null;
        try {
            root = svc.getRootInActiveWindow();
            if (root == null) {
                return out;
            }
            out.present = true;
            CharSequence cs = root.getPackageName();
            out.pkg = cs == null ? "" : cs.toString().trim();
            return out;
        } catch (Throwable ignored) {
            return out;
        } finally {
            if (root != null) {
                try {
                    root.recycle();
                } catch (Throwable ignored) {
                    // 已回收或平台不提供时忽略。
                }
            }
        }
    }

    /**
     * 全局动作放主线程执行：与 TileService.onClick 同线程，避免个别 ROM 在
     * 后台线程调用无障碍全局动作时静默忽略收起请求。
     */
    private static void postGlobalAction(
            final RstarAccessibilityService svc,
            final int action,
            final AtomicInteger attempts,
            final AtomicInteger oks) {
        if (svc == null) {
            return;
        }
        attempts.incrementAndGet();
        MAIN.post(
                () -> {
                    try {
                        if (svc.performGlobalAction(action)) {
                            oks.incrementAndGet();
                        }
                    } catch (Throwable ignored) {
                        // 服务已断开/系统不支持该动作：继续轮询，由后续重试或超时收敛。
                    }
                });
    }

    private static String foregroundDiag(
            long nowElapsedMs,
            long waitedMs,
            String fgSrc,
            RstarAccessibilityService svc,
            AtomicInteger dismissTry,
            AtomicInteger dismissOk,
            WindowScan scan,
            RootProbe root,
            boolean keyguardLocked,
            boolean systemOverlaySeen,
            int noActiveWindowStreak) {
        String evPkg = FOREGROUND_RESOLVER.recentTrustedPackage(nowElapsedMs);
        long evAge = FOREGROUND_RESOLVER.recentTrustedAgeMs(nowElapsedMs);
        String lastEvPkg = FOREGROUND_RESOLVER.lastEventPackage();
        long lastEvAge = FOREGROUND_RESOLVER.lastEventAgeMs(nowElapsedMs);
        boolean rootFg = root.present
                && !root.pkg.isEmpty()
                && !OcrForegroundResolver.isSystemDecorationPackage(root.pkg);
        return " waited_ms=" + waitedMs
                + " fg_src=" + fgSrc
                + " keyguard=" + (keyguardLocked ? 1 : 0)
                + " dismiss_try=" + dismissTry.get()
                + " dismiss_ok=" + dismissOk.get()
                + " sys_active=" + (scan.systemOverlayActive ? 1 : 0)
                + " sys_seen=" + (systemOverlaySeen ? 1 : 0)
                + " win_count=" + scan.windowCount
                + " app_win=" + (scan.hadActiveAppWindow ? 1 : 0)
                + " any_active=" + (scan.anyActiveWindow ? 1 : 0)
                + " no_active_streak=" + noActiveWindowStreak
                + " root_ok=" + (root.present ? 1 : 0)
                + " root_fg=" + (rootFg ? 1 : 0)
                + " root_pkg=" + diagPkg(root.pkg)
                + " ev_pkg=" + diagPkg(evPkg)
                + " ev_age_ms=" + evAge
                + " last_ev_pkg=" + diagPkg(lastEvPkg)
                + " last_ev_age_ms=" + lastEvAge
                + " sup_first_pkg=" + diagPkg(FOREGROUND_RESOLVER.firstSupportedPackage())
                + " sup_first_age_ms=" + FOREGROUND_RESOLVER.firstSupportedAgeMs(nowElapsedMs)
                + " sup_last_pkg=" + diagPkg(FOREGROUND_RESOLVER.lastSupportedPackage())
                + " sup_last_age_ms=" + FOREGROUND_RESOLVER.lastSupportedAgeMs(nowElapsedMs)
                + " boot_pkg=" + diagPkg(FOREGROUND_RESOLVER.bootPackage())
                + " boot_age_ms=" + FOREGROUND_RESOLVER.bootAgeMs(nowElapsedMs)
                + " win_detail=" + describeWindows(svc);
    }

    /** 失败快照：每窗口只输出类型/活动/焦点/根是否存在/包名/标题长度。 */
    @SuppressWarnings("deprecation")
    private static String describeWindows(RstarAccessibilityService svc) {
        List<AccessibilityWindowInfo> windows;
        try {
            windows = svc.getWindows();
        } catch (Throwable ignored) {
            windows = null;
        }
        if (windows == null) {
            return "null";
        }
        if (windows.isEmpty()) {
            return "empty";
        }
        StringBuilder sb = new StringBuilder();
        int described = 0;
        boolean truncated = false;
        for (AccessibilityWindowInfo w : windows) {
            if (w == null) {
                continue;
            }
            try {
                if (described >= MAX_DIAG_WINDOWS) {
                    truncated = true;
                    continue;
                }
                int type = -1;
                int active = 0;
                int focused = 0;
                int rootOk = 0;
                String pkg = "";
                int titleLen = 0;
                try {
                    type = w.getType();
                } catch (Throwable ignored) {
                    // 读取失败保留默认值，诊断不因单字段异常丢失整行。
                }
                try {
                    active = w.isActive() ? 1 : 0;
                } catch (Throwable ignored) {
                    // 同上。
                }
                try {
                    focused = w.isFocused() ? 1 : 0;
                } catch (Throwable ignored) {
                    // 同上。
                }
                try {
                    CharSequence title = w.getTitle();
                    // 标题正文可能含页面文字，仅记录长度保持脱敏。
                    titleLen = title == null ? 0 : title.length();
                } catch (Throwable ignored) {
                    // 同上。
                }
                AccessibilityNodeInfo root = null;
                try {
                    root = w.getRoot();
                    if (root != null) {
                        rootOk = 1;
                        CharSequence p = root.getPackageName();
                        pkg = p == null ? "" : p.toString().trim();
                    }
                } catch (Throwable ignored) {
                    // 根节点读取失败按无根处理。
                } finally {
                    if (root != null) {
                        try {
                            root.recycle();
                        } catch (Throwable ignored) {
                            // 已回收或平台不提供时忽略。
                        }
                    }
                }
                if (described > 0) {
                    sb.append('|');
                }
                sb.append("t").append(type)
                        .append("a").append(active)
                        .append("f").append(focused)
                        .append("r").append(rootOk)
                        .append("p").append(diagPkg(pkg))
                        .append("tl").append(titleLen);
                described++;
            } finally {
                recycleWindow(w);
            }
        }
        if (described == 0) {
            return "none";
        }
        if (truncated) {
            sb.append("|more");
        }
        return sb.toString();
    }

    private static String diagPkg(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return "none";
        }
        StringBuilder sb = new StringBuilder(Math.min(pkg.length(), 64));
        for (int i = 0; i < pkg.length() && sb.length() < 64; i++) {
            char c = pkg.charAt(i);
            if ((c >= 'a' && c <= 'z')
                    || (c >= 'A' && c <= 'Z')
                    || (c >= '0' && c <= '9')
                    || c == '.' || c == '_' || c == ':') {
                sb.append(c);
            }
        }
        return sb.length() == 0 ? "none" : sb.toString();
    }

    private static final class WindowScan {
        String activeAppPkg;
        boolean hadActiveAppWindow;
        boolean anyActiveWindow;
        boolean systemOverlayActive;
        int windowCount;
    }

    private static final class RootProbe {
        boolean present;
        String pkg = "";
    }

    @SuppressWarnings("deprecation")
    private static void recycleWindow(AccessibilityWindowInfo w) {
        if (w == null) {
            return;
        }
        try {
            w.recycle();
        } catch (Throwable ignored) {
            // 已回收或平台不提供时忽略。
        }
    }

    @SuppressWarnings("deprecation")
    private static String activeWindowPackage(AccessibilityWindowInfo w) {
        AccessibilityNodeInfo root = null;
        try {
            root = w.getRoot();
            if (root == null) {
                return "";
            }
            CharSequence cs = root.getPackageName();
            return cs == null ? "" : cs.toString().trim();
        } catch (Throwable ignored) {
            return "";
        } finally {
            if (root != null) {
                try {
                    root.recycle();
                } catch (Throwable ignored) {
                    // 已回收或系统不提供时忽略。
                }
            }
        }
    }

    private static void onWatchdog(long seq, Context app) {
        if (ACTIVE_SEQ.compareAndSet(seq, 0L)) {
            BUSY.set(false);
            diag(app, "ocr stage=watchdog reason=Timeout result=9");
            showFeedback(app, R.string.ocr_internal_error);
            scheduleIdleRelease(app);
        }
    }

    private static void finishRequest(long seq, Context app, int toastRes, String diagLine) {
        boolean owner = ACTIVE_SEQ.compareAndSet(seq, 0L);
        if (owner) {
            BUSY.set(false);
        }
        if (diagLine != null) {
            diag(app, diagLine);
        }
        if (owner) {
            showFeedback(app, toastRes);
            scheduleIdleRelease(app);
        }
    }

    /** 引擎首次初始化失败后不可恢复地置为不可用，同时刷新通知卡片的 OCR 按钮状态。 */
    private static void markEngineUnavailable(Context app) {
        sEngineUnavailable = true;
        sEngineReady = false;
        if (app == null) {
            return;
        }
        final Context refreshCtx = app.getApplicationContext() == null ? app : app.getApplicationContext();
        MAIN.post(() -> AutoStateBridge.refreshCard(refreshCtx));
    }

    private static long ensureEngine(Context app) {
        if (sOcr != null) {
            sLastInitMs = 0L;
            return 0L;
        }
        if (sEngineUnavailable) {
            sLastInitMs = 0L;
            return -1L;
        }
        long start = SystemClock.elapsedRealtime();
        OCR ocr = null;
        try {
            ocr = new OCR();
            boolean ok = ocr.initModelFromAssert(
                    app.getAssets(), ModelType.Mobile, ImageSize.Size720, Device.CPU);
            sLastInitMs = SystemClock.elapsedRealtime() - start;
            if (!ok) {
                releaseQuietly(ocr);
                markEngineUnavailable(app);
                diag(app, "ocr stage=init reason=InitFailed init_ms=" + sLastInitMs + " result=9");
                return -1L;
            }
            sOcr = ocr;
            sEngineReady = true;
            diag(app, "ocr stage=init reason=Ok init_ms=" + sLastInitMs + " result=0");
            return sLastInitMs;
        } catch (Throwable t) {
            sLastInitMs = SystemClock.elapsedRealtime() - start;
            releaseQuietly(ocr);
            markEngineUnavailable(app);
            diag(app, "ocr stage=init reason=InitException init_ms=" + sLastInitMs + " result=9");
            return -1L;
        }
    }

    private static void scheduleIdleRelease(final Context app) {
        final long token = RELEASE_GEN.incrementAndGet();
        try {
            OCR_EXECUTOR.schedule(
                    () -> {
                        if (RELEASE_GEN.get() != token || ACTIVE_SEQ.get() != 0L) {
                            return;
                        }
                        OCR ocr = sOcr;
                        if (ocr == null) {
                            return;
                        }
                        sOcr = null;
                        sEngineReady = false;
                        sLastInitMs = 0L;
                        releaseQuietly(ocr);
                        diag(app, "ocr stage=release reason=IdleTimeout");
                    },
                    IDLE_RELEASE_MS,
                    TimeUnit.MILLISECONDS);
        } catch (Throwable ignored) {
            // 调度失败不影响本次结果，下一次触发仍会重新初始化引擎。
        }
    }

    /** 在非识别态释放 OCR 引擎；下一次请求会沿用冷启路径重新初始化。 */
    static void releaseIfIdle(Context app, String reason) {
        if (app == null) {
            return;
        }
        Context rawApp = app.getApplicationContext();
        final Context appContext = rawApp == null ? app : rawApp;
        RELEASE_GEN.incrementAndGet();
        try {
            OCR_EXECUTOR.execute(
                    () -> {
                        if (ACTIVE_SEQ.get() != 0L) {
                            return;
                        }
                        OCR ocr = sOcr;
                        if (ocr == null) {
                            return;
                        }
                        sOcr = null;
                        sEngineReady = false;
                        sLastInitMs = 0L;
                        releaseQuietly(ocr);
                        String safeReason = reason == null ? "" : reason.trim();
                        if (safeReason.isEmpty()) {
                            safeReason = "Requested";
                        }
                        diag(appContext, "ocr stage=release reason=" + safeReason);
                    });
        } catch (Throwable ignored) {
            // 执行器已关闭时无需释放；进程退出会自行回收 native 资源。
        }
    }

    private static void releaseQuietly(OCR ocr) {
        if (ocr == null) {
            return;
        }
        try {
            ocr.release();
        } catch (Throwable ignored) {
            // 释放失败不崩溃；引擎引用已置空，下次重新初始化。
        }
    }

    private static void runOcrOnBitmap(
            final long seq,
            final Context app,
            final RstarAccessibilityService svc,
            final String pkg,
            final Bitmap bitmap,
            final long taskStart,
            final long captureMs) {
        long ocrStart = SystemClock.elapsedRealtime();
        long ocrMs = 0L;
        int code = OcrResultCode.OCR_INTERNAL_ERROR;
        String reason = null;
        int lineCount = 0;
        int pointsBounds = 0;
        int imageWidth = 0;
        int imageHeight = 0;
        int rotation = -1;
        int darkPermille = 0;
        int bboxMinX = Integer.MAX_VALUE;
        int bboxMinY = Integer.MAX_VALUE;
        int bboxMaxX = Integer.MIN_VALUE;
        int bboxMaxY = Integer.MIN_VALUE;
        try {
            if (ACTIVE_SEQ.get() != seq) {
                return;
            }
            if (ensureEngine(app) < 0L) {
                finishRequest(seq, app, R.string.ocr_engine_unavailable,
                        "ocr stage=ocr reason=EngineInitFailed init_ms=" + sLastInitMs
                                + " result=9");
                return;
            }
            imageWidth = bitmap.getWidth();
            imageHeight = bitmap.getHeight();
            rotation = displayRotation(app);
            darkPermille = sampleDarkPermille(bitmap);
            OcrResult result;
            long detectStart = SystemClock.elapsedRealtime();
            try {
                result = sOcr.detectBitmap(bitmap, DrawModel.None);
            } catch (Throwable t) {
                finishRequest(seq, app, R.string.ocr_internal_error,
                        "ocr stage=ocr reason=DetectException init_ms=" + sLastInitMs
                                + " result=9");
                return;
            }
            ocrMs = SystemClock.elapsedRealtime() - detectStart;

            String[] texts = new String[0];
            int[] left = new int[0];
            int[] top = new int[0];
            int[] right = new int[0];
            int[] bottom = new int[0];
            int[] confPermille = new int[0];
            if (result != null) {
                List<OcrTextLineResult> lines = result.getTextLines();
                if (lines != null && !lines.isEmpty()) {
                    int n = lines.size();
                    texts = new String[n];
                    left = new int[n];
                    top = new int[n];
                    right = new int[n];
                    bottom = new int[n];
                    confPermille = new int[n];
                    for (int i = 0; i < n; i++) {
                        OcrTextLineResult line = lines.get(i);
                        String text = "";
                        int l = 0;
                        int t = 0;
                        int r = 0;
                        int b = 0;
                        int conf = 0;
                        if (line != null) {
                            String raw = line.getText();
                            if (raw != null) {
                                text = raw;
                            }
                            List<Point> points = line.getPoints();
                            if (points != null && !points.isEmpty()) {
                                int minX = Integer.MAX_VALUE;
                                int minY = Integer.MAX_VALUE;
                                int maxX = Integer.MIN_VALUE;
                                int maxY = Integer.MIN_VALUE;
                                int valid = 0;
                                for (Point p : points) {
                                    if (p == null) {
                                        continue;
                                    }
                                    valid++;
                                    if (p.x < minX) {
                                        minX = p.x;
                                    }
                                    if (p.y < minY) {
                                        minY = p.y;
                                    }
                                    if (p.x > maxX) {
                                        maxX = p.x;
                                    }
                                    if (p.y > maxY) {
                                        maxY = p.y;
                                    }
                                }
                                if (valid > 0) {
                                    l = minX;
                                    t = minY;
                                    r = maxX;
                                    b = maxY;
                                    pointsBounds += valid;
                                    if (l < bboxMinX) {
                                        bboxMinX = l;
                                    }
                                    if (t < bboxMinY) {
                                        bboxMinY = t;
                                    }
                                    if (r > bboxMaxX) {
                                        bboxMaxX = r;
                                    }
                                    if (b > bboxMaxY) {
                                        bboxMaxY = b;
                                    }
                                }
                            }
                            float rawConf = line.getConfidence();
                            conf = Math.max(0, Math.min(1000, Math.round(rawConf * 1000f)));
                        }
                        texts[i] = text;
                        left[i] = l;
                        top[i] = t;
                        right[i] = r;
                        bottom[i] = b;
                        confPermille[i] = conf;
                    }
                }
            }
            lineCount = texts.length;
            long nowMs = System.currentTimeMillis();
            int hour = Calendar.getInstance().get(Calendar.HOUR_OF_DAY);
            if (ACTIVE_SEQ.get() != seq) {
                // 看门狗已超时或请求已作废：绝不调用 nativeOnOcr 写库/弹面板。
                finishRequest(seq, app, 0,
                        "ocr stage=ocr pkg=" + pkg + " reason=Aborted result=9");
                return;
            }
            AppVersion.Version version = AppVersion.lookup(app, pkg);
            try {
                code = nativeOnOcr(
                        svc,
                        pkg,
                        version.versionName,
                        version.versionCode,
                        nowMs,
                        hour,
                        texts,
                        left,
                        top,
                        right,
                        bottom,
                        confPermille,
                        imageWidth,
                        imageHeight);
            } catch (Throwable t) {
                code = OcrResultCode.OCR_INTERNAL_ERROR;
                reason = "JniException:" + OcrResultCode.name(code);
            }
            if (code < OcrResultCode.OCR_NOT_RECOGNIZED
                    || code > OcrResultCode.OCR_CURRENCY_MISMATCH) {
                code = OcrResultCode.OCR_INTERNAL_ERROR;
                reason = "InvalidCode:" + OcrResultCode.name(code);
            }
            if (reason == null) {
                reason = OcrResultCode.name(code);
            }
        } finally {
            recycleQuietly(bitmap);
        }
        long totalMs = SystemClock.elapsedRealtime() - taskStart;
        int outBboxMinX = bboxMinX == Integer.MAX_VALUE ? 0 : bboxMinX;
        int outBboxMinY = bboxMinY == Integer.MAX_VALUE ? 0 : bboxMinY;
        int outBboxMaxX = bboxMaxX == Integer.MIN_VALUE ? 0 : bboxMaxX;
        int outBboxMaxY = bboxMaxY == Integer.MIN_VALUE ? 0 : bboxMaxY;
        String line = "ocr stage=ocr pkg=" + pkg
                + " lines=" + lineCount
                + " result=" + code
                + " reason=" + reason
                + " init_ms=" + sLastInitMs
                + " capture_ms=" + captureMs
                + " ocr_ms=" + ocrMs
                + " total_ms=" + totalMs
                + " points_bounds=" + pointsBounds
                + " bmp_w=" + imageWidth
                + " bmp_h=" + imageHeight
                + " rotation=" + rotation
                + " dark_permille=" + darkPermille
                + " bbox_minx=" + outBboxMinX
                + " bbox_miny=" + outBboxMinY
                + " bbox_maxx=" + outBboxMaxX
                + " bbox_maxy=" + outBboxMaxY;
        finishRequest(seq, app, OcrResultCode.messageRes(code), line);
    }

    /** 屏幕旋转角（Surface.ROTATION_*），仅用于脱敏诊断；失败记 -1。 */
    private static int displayRotation(Context app) {
        if (app == null) {
            return -1;
        }
        try {
            DisplayManager dm =
                    (DisplayManager) app.getSystemService(Context.DISPLAY_SERVICE);
            if (dm == null) {
                return -1;
            }
            Display display = dm.getDisplay(Display.DEFAULT_DISPLAY);
            return display == null ? -1 : display.getRotation();
        } catch (Throwable ignored) {
            return -1;
        }
    }

    /** 采样黑像素占比千分比，仅数值诊断黑图；异常/空图记 0。 */
    private static int sampleDarkPermille(Bitmap bitmap) {
        if (bitmap == null) {
            return 0;
        }
        int width = bitmap.getWidth();
        int height = bitmap.getHeight();
        if (width <= 0 || height <= 0) {
            return 0;
        }
        int stepX = Math.max(1, width / 16);
        int stepY = Math.max(1, height / 16);
        int total = 0;
        int dark = 0;
        for (int y = 0; y < height; y += stepY) {
            for (int x = 0; x < width; x += stepX) {
                try {
                    int pixel = bitmap.getPixel(x, y);
                    int r = (pixel >> 16) & 0xff;
                    int g = (pixel >> 8) & 0xff;
                    int b = pixel & 0xff;
                    int luma = (r * 77 + g * 150 + b * 29) >> 8;
                    total++;
                    if (luma < 16) {
                        dark++;
                    }
                } catch (Throwable ignored) {
                    // 单点读取失败不影响其余采样。
                }
            }
        }
        return total == 0 ? 0 : (dark * 1000) / total;
    }

    private static void recycleQuietly(Bitmap bitmap) {
        if (bitmap == null) {
            return;
        }
        try {
            if (!bitmap.isRecycled()) {
                bitmap.recycle();
            }
        } catch (Throwable ignored) {
            // 系统已回收或 bitmap 无效时忽略。
        }
    }

    private static void onCaptureFailure(long seq, Context app, int errorCode, String reason) {
        int resId;
        String line;
        switch (errorCode) {
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT:
                resId = R.string.ocr_rate_limited;
                line = "ocr_capture_rate_limited stage=capture reason=RateLimited";
                break;
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_SECURE_WINDOW:
                resId = R.string.ocr_capture_secure;
                line = "ocr_capture_secure stage=capture reason=SecureWindow code=" + errorCode;
                break;
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR:
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS:
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY:
            case AccessibilityService.ERROR_TAKE_SCREENSHOT_INVALID_WINDOW:
            default:
                resId = R.string.ocr_capture_failed;
                line = "ocr_capture_failed stage=capture reason=" + reason + " code=" + errorCode;
                break;
        }
        finishRequest(seq, app, resId, line);
    }

    private static void diag(Context ctx, String msg) {
        if (ctx == null || msg == null) {
            return;
        }
        try {
            AutoEventPipeline.diagResolution(ctx.getApplicationContext(), msg);
        } catch (Throwable ignored) {
            android.util.Log.i(TAG, msg);
        }
    }

    private static void showFeedback(Context app, int resId) {
        OcrFeedback.show(app, resId);
    }

    private static final class ForegroundResult {
        final String pkg;
        final int errorRes;
        final String reason;
        final String diag;
        final int source;
        final long waitedMs;

        private ForegroundResult(
                String pkg,
                int errorRes,
                String reason,
                String diag,
                int source,
                long waitedMs) {
            this.pkg = pkg;
            this.errorRes = errorRes;
            this.reason = reason;
            this.diag = diag;
            this.source = source;
            this.waitedMs = waitedMs;
        }

        static ForegroundResult ok(String pkg, int source, long waitedMs) {
            return new ForegroundResult(pkg, 0, "Ok", "", source, waitedMs);
        }

        static ForegroundResult failure(int errorRes, String reason, String diag) {
            return new ForegroundResult(
                    null,
                    errorRes,
                    reason,
                    diag == null ? "" : diag,
                    OcrForegroundResolver.SOURCE_NONE,
                    0L);
        }
    }

    /**
     * API 31+ 截屏调用单独放在嵌套类，避免低版本设备在加载 AutoOcr 时解析
     * ScreenshotResult/HardwareBuffer 类型；只有前置门控确认 API 31+ 才加载。
     */
    @android.annotation.TargetApi(31)
    private static final class ScreenshotApi31 {

        private ScreenshotApi31() {}

        static void capture(
                final long seq,
                final Context app,
                final RstarAccessibilityService svc,
                final String pkg,
                final long taskStart) {
            final AccessibilityService.TakeScreenshotCallback callback =
                    new AccessibilityService.TakeScreenshotCallback() {
                        @Override
                        public void onSuccess(AccessibilityService.ScreenshotResult result) {
                            long captureStart = SystemClock.elapsedRealtime();
                            HardwareBuffer buffer = null;
                            Bitmap wrapped = null;
                            Bitmap software = null;
                            String failReason = null;
                            try {
                                if (result == null) {
                                    failReason = "NullResult";
                                } else {
                                    buffer = result.getHardwareBuffer();
                                    if (buffer == null) {
                                        failReason = "NullBuffer";
                                    } else {
                                        ColorSpace colorSpace = result.getColorSpace();
                                        wrapped = Bitmap.wrapHardwareBuffer(buffer, colorSpace);
                                        if (wrapped == null) {
                                            failReason = "NullBitmap";
                                        } else {
                                            software = wrapped.copy(
                                                    Bitmap.Config.ARGB_8888, false);
                                            if (software == null) {
                                                failReason = "NullCopy";
                                            }
                                        }
                                    }
                                }
                            } catch (Throwable t) {
                                failReason = "Exception";
                            } finally {
                                if (wrapped != null) {
                                    recycleQuietly(wrapped);
                                }
                                if (buffer != null) {
                                    try {
                                        buffer.close();
                                    } catch (Throwable ignored) {
                                        // HardwareBuffer 已关闭/失效时忽略。
                                    }
                                }
                            }
                            final Bitmap ready = software;
                            if (ready == null) {
                                onCaptureFailure(
                                        seq,
                                        app,
                                        -1,
                                        failReason == null ? "NullBitmap" : failReason);
                                return;
                            }
                            long captureMs = SystemClock.elapsedRealtime() - captureStart;
                            if (ACTIVE_SEQ.get() != seq) {
                                recycleQuietly(ready);
                                return;
                            }
                            try {
                                OCR_EXECUTOR.execute(
                                        () -> runOcrOnBitmap(
                                                seq,
                                                app,
                                                svc,
                                                pkg,
                                                ready,
                                                taskStart,
                                                captureMs));
                            } catch (Throwable t) {
                                recycleQuietly(ready);
                                finishRequest(seq, app, R.string.ocr_internal_error,
                                        "ocr stage=capture reason=ScheduleFailed result=9");
                            }
                        }

                        @Override
                        public void onFailure(int errorCode) {
                            onCaptureFailure(seq, app, errorCode, "CaptureFailure");
                        }
                    };
            try {
                svc.takeScreenshot(
                        Display.DEFAULT_DISPLAY, CAPTURE_EXECUTOR, callback);
            } catch (Throwable t) {
                finishRequest(seq, app, R.string.ocr_capture_failed,
                        "ocr stage=capture reason=CaptureFailed");
            }
        }

        static void captureDev(
                final DevRequest req,
                final RstarAccessibilityService svc,
                final String pkg,
                final long taskStart,
                final long capturedAtMs) {
            final AccessibilityService.TakeScreenshotCallback callback =
                    new AccessibilityService.TakeScreenshotCallback() {
                        @Override
                        public void onSuccess(AccessibilityService.ScreenshotResult result) {
                            HardwareBuffer buffer = null;
                            Bitmap wrapped = null;
                            Bitmap software = null;
                            try {
                                if (result != null) {
                                    buffer = result.getHardwareBuffer();
                                    if (buffer != null) {
                                        ColorSpace colorSpace = result.getColorSpace();
                                        wrapped = Bitmap.wrapHardwareBuffer(buffer, colorSpace);
                                        if (wrapped != null) {
                                            software = wrapped.copy(
                                                    Bitmap.Config.ARGB_8888, false);
                                        }
                                    }
                                }
                            } catch (Throwable t) {
                                software = null;
                            } finally {
                                if (wrapped != null) {
                                    recycleQuietly(wrapped);
                                }
                                if (buffer != null) {
                                    try {
                                        buffer.close();
                                    } catch (Throwable ignored) {
                                        // HardwareBuffer 已关闭/失效时忽略。
                                    }
                                }
                            }
                            DevCaptureOverlay.restoreAfterCapture();
                            final Bitmap ready = software;
                            if (ready == null) {
                                finishDev(
                                        req,
                                        DevOcrResult.failure(
                                                req.app, DevOcrErrors.CAPTURE_FAILED));
                                return;
                            }
                            final long captureMs = SystemClock.elapsedRealtime() - taskStart;
                            if (req.done.get() || ACTIVE_SEQ.get() != req.seq) {
                                recycleQuietly(ready);
                                return;
                            }
                            try {
                                OCR_EXECUTOR.execute(
                                        () ->
                                                runDevOcrOnBitmap(
                                                        req,
                                                        pkg,
                                                        ready,
                                                        captureMs,
                                                        capturedAtMs));
                            } catch (Throwable t) {
                                recycleQuietly(ready);
                                finishDev(
                                        req,
                                        DevOcrResult.failure(
                                                req.app, DevOcrErrors.CAPTURE_FAILED));
                            }
                        }

                        @Override
                        public void onFailure(int errorCode) {
                            DevCaptureOverlay.restoreAfterCapture();
                            finishDev(
                                    req,
                                    DevOcrResult.failure(
                                            req.app, devCaptureFailureError(errorCode)));
                        }
                    };
            svc.takeScreenshot(Display.DEFAULT_DISPLAY, CAPTURE_EXECUTOR, callback);
        }
    }
}
