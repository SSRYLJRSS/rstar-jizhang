package com.cxincx.rstar;

import android.content.Context;
import android.service.notification.StatusBarNotification;
import android.view.accessibility.AccessibilityEvent;
import com.cxincx.rstar_flutter.R;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Calendar;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TimeZone;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.Callable;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/**
 * 开发者真机采样通道（纯内存、仅回环）。
 *
 * <p>总开关关闭时不起线程/端口、不显示胶囊；开启后在 {@code 127.0.0.1:18765}
 * 起 HTTP/NDJSON 服务（端口占用则顺延），无 Token、不联网、不落盘。开关不持久化，
 * App 重启或无障碍服务断开自动关闭并清空缓存/事件队列。页面文本只在内存里组装成
 * JSON，供本机 {@code adb forward} 调试规则使用。
 */
public final class DevCaptureBridge {

    private static final Object LOCK = new Object();
    private static final Object EVENT_LOCK = new Object();
    private static final Object ACTIVITY_LOCK = new Object();

    private static final DevChannelSwitch SWITCH = new DevChannelSwitch();
    private static final DevEventRing RING = new DevEventRing(DevCaptureConfig.RING_CAPACITY);
    private static final AtomicLong SEQ = new AtomicLong(0L);
    private static final AtomicInteger STREAM_DEPTH_TOKENS = new AtomicInteger(0);
    private static final CopyOnWriteArrayList<BlockingQueue<String>> SUBSCRIBERS =
            new CopyOnWriteArrayList<>();
    private static final Set<Socket> CLIENTS =
            Collections.newSetFromMap(new ConcurrentHashMap<Socket, Boolean>());

    private static final ExecutorService CAPTURE_EXECUTOR =
            Executors.newSingleThreadExecutor(daemonFactory("rstar-dev-capture"));
    private static final ExecutorService CLIENT_EXECUTOR =
            Executors.newCachedThreadPool(daemonFactory("rstar-dev-http"));
    private static final ScheduledExecutorService WATCHDOG =
            Executors.newSingleThreadScheduledExecutor(daemonFactory("rstar-dev-watch"));

    private static volatile ServerSocket sServer;
    private static volatile int sPort;
    private static volatile LatestCache sLatest;
    private static volatile Context sApp;
    private static volatile boolean sWatchStarted;
    private static volatile String sLastPkg = "";
    private static volatile String sLastActivity = "";

    private DevCaptureBridge() {}

    /** 最新快照的不可变发布单元，避免 JSON 与模式/深度分字段读取时错配。 */
    private static final class LatestCache {
        final String json;
        final String mode;
        final int depthUsed;
        final int maxNodes;

        LatestCache(String json, String mode, int depthUsed, int maxNodes) {
            this.json = json;
            this.mode = mode == null ? "" : mode;
            this.depthUsed = depthUsed;
            this.maxNodes = maxNodes;
        }
    }

    private static ThreadFactory daemonFactory(final String name) {
        return r -> {
            Thread t = new Thread(r, name);
            t.setDaemon(true);
            return t;
        };
    }

    /** Flutter 设置页读取的只读状态；开关默认关闭，端口为 0 表示未监听。 */
    public static Map<String, Object> status(Context ctx) {
        Context app = resolveApp(ctx);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("enabled", SWITCH.isEnabled());
        out.put("port", sPort);
        out.put("noticeEnabled", SWITCH.isNoticeEnabled());
        out.put("accessibilityRunning", RstarAccessibilityService.isRunning());
        out.put("notificationListenerConnected", RstarNotificationListener.isConnected());
        String ocrReason;
        try {
            ocrReason = AutoOcr.devOcrUnavailableReason();
        } catch (Throwable t) {
            ocrReason = DevOcrErrors.ENGINE_UNAVAILABLE;
        }
        out.put("ocrSupported", ocrReason == null);
        out.put("ocrUnavailableReason", ocrReason);
        return out;
    }

    /** 启停通道：开启时起回环服务并显示胶囊；关闭时停服务、清队列与缓存、移除胶囊。 */
    public static Map<String, Object> setEnabled(Context ctx, boolean enabled) {
        Context app = resolveApp(ctx);
        if (app != null) {
            sApp = app;
        }
        if (enabled) {
            boolean started;
            synchronized (LOCK) {
                if (!SWITCH.isEnabled()) {
                    resetMemoryLocked();
                    SWITCH.setEnabled(true);
                    startServerLocked();
                    started = sPort > 0;
                    if (!started) {
                        SWITCH.setEnabled(false);
                        stopServerLocked();
                    }
                } else {
                    started = true;
                }
            }
            if (started) {
                if (RstarAccessibilityService.isRunning()) {
                    SWITCH.markSawServiceRunning();
                }
                ensureWatchdog();
                DevCaptureOverlay.show(app);
            }
        } else {
            synchronized (LOCK) {
                SWITCH.setEnabled(false);
                resetMemoryLocked();
                stopServerLocked();
            }
            DevCaptureOverlay.dismiss();
        }
        return status(app);
    }

    /** 通知旁路子开关；总通道关闭时保持关闭。 */
    public static Map<String, Object> setNoticeEnabled(Context ctx, boolean enabled) {
        Context app = resolveApp(ctx);
        SWITCH.setNoticeEnabled(enabled && SWITCH.isEnabled());
        return status(app);
    }

    public static boolean isEnabled() {
        return SWITCH.isEnabled();
    }

    public static boolean isNoticeCaptureActive() {
        return SWITCH.isEnabled() && SWITCH.isNoticeEnabled();
    }

    private static void resetMemoryLocked() {
        SWITCH.clearClickDepthOverride();
        STREAM_DEPTH_TOKENS.set(0);
        synchronized (EVENT_LOCK) {
            RING.clear();
            SUBSCRIBERS.clear();
        }
        synchronized (ACTIVITY_LOCK) {
            sLastPkg = "";
            sLastActivity = "";
        }
        sLatest = null;
    }

    private static void startServerLocked() {
        if (sServer != null) {
            return;
        }
        for (int i = 0; i < DevCaptureConfig.PORT_ATTEMPTS; i++) {
            int port = DevCaptureConfig.DEFAULT_PORT + i;
            ServerSocket server = null;
            try {
                server = new ServerSocket();
                server.setReuseAddress(true);
                server.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), port), 16);
                sServer = server;
                sPort = port;
                final ServerSocket accepting = server;
                Thread thread = new Thread(() -> acceptLoop(accepting), "rstar-dev-bridge");
                thread.setDaemon(true);
                thread.start();
                return;
            } catch (IOException e) {
                closeQuietly(server);
            }
        }
        sPort = 0;
    }

    private static void stopServerLocked() {
        ServerSocket server = sServer;
        sServer = null;
        sPort = 0;
        closeQuietly(server);
        ArrayList<Socket> clients = new ArrayList<>(CLIENTS);
        CLIENTS.clear();
        for (Socket socket : clients) {
            closeQuietly(socket);
        }
    }

    private static void acceptLoop(ServerSocket server) {
        while (server == sServer && !server.isClosed()) {
            try {
                final Socket socket = server.accept();
                CLIENTS.add(socket);
                try {
                    CLIENT_EXECUTOR.execute(() -> handleClient(socket));
                } catch (Throwable t) {
                    CLIENTS.remove(socket);
                    closeQuietly(socket);
                }
            } catch (IOException e) {
                if (server != sServer || server.isClosed()) {
                    break;
                }
            } catch (Throwable t) {
                // 单个 accept 异常不终止监听。
            }
        }
    }

    private static void ensureWatchdog() {
        if (sWatchStarted) {
            return;
        }
        synchronized (LOCK) {
            if (sWatchStarted) {
                return;
            }
            sWatchStarted = true;
            try {
                WATCHDOG.scheduleWithFixedDelay(
                        DevCaptureBridge::watchdogTick, 1000L, 1000L, TimeUnit.MILLISECONDS);
            } catch (Throwable ignored) {
                sWatchStarted = false;
            }
        }
    }

    private static void watchdogTick() {
        if (!SWITCH.isEnabled()) {
            return;
        }
        Context app = sApp;
        if (app == null) {
            return;
        }
        if (RstarAccessibilityService.isRunning()) {
            SWITCH.markSawServiceRunning();
            if (!DevCaptureOverlay.isAttached()) {
                DevCaptureOverlay.show(app);
            }
        } else if (SWITCH.sawServiceRunning()) {
            // 无障碍服务断开：回到默认关闭并清空缓存/队列，避免通道在无人值守时滞留。
            setEnabled(app, false);
        }
    }

    /** 无障碍窗口状态事件旁路：通道关闭时调用方只付一次 volatile 读。 */
    static void noteAccessibilityEvent(String pkg, String selfPkg, AccessibilityEvent ev) {
        if (!SWITCH.isEnabled() || ev == null) {
            return;
        }
        int type;
        try {
            type = ev.getEventType();
        } catch (RuntimeException e) {
            return;
        }
        if (type != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            return;
        }
        if (pkg == null || pkg.isEmpty()) {
            return;
        }
        if (selfPkg != null && pkg.equals(selfPkg)) {
            return;
        }
        if (isSystemUi(pkg)) {
            return;
        }
        CharSequence clsCs;
        try {
            clsCs = ev.getClassName();
        } catch (RuntimeException e) {
            return;
        }
        if (clsCs == null) {
            return;
        }
        String cls = clsCs.toString().trim();
        if (cls.isEmpty() || !AutoEventPipeline.looksLikeActivity(cls)) {
            return;
        }
        synchronized (ACTIVITY_LOCK) {
            sLastPkg = pkg;
            sLastActivity = cls;
        }
    }

    static String activityFor(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return "";
        }
        synchronized (ACTIVITY_LOCK) {
            return pkg.equals(sLastPkg) ? sLastActivity : "";
        }
    }

    static String currentPackage() {
        synchronized (ACTIVITY_LOCK) {
            return sLastPkg;
        }
    }

    private static String activityForPkg(String pkg) {
        String activity = activityFor(pkg);
        if (activity == null || activity.isEmpty()) {
            activity = AutoEventPipeline.activityFor(pkg);
        }
        return activity == null ? "" : activity;
    }

    static void onNotificationPosted(Context ctx, StatusBarNotification sbn) {
        if (!isNoticeCaptureActive() || sbn == null) {
            return;
        }
        Context app = resolveApp(ctx);
        if (app == null) {
            return;
        }
        NotificationPayload.DevNotice notice;
        try {
            notice = NotificationPayload.devFrom(sbn, app.getPackageName());
        } catch (RuntimeException e) {
            return;
        }
        if (notice == null) {
            return;
        }
        try {
            CAPTURE_EXECUTOR.execute(
                    () -> {
                        if (!isNoticeCaptureActive()) {
                            return;
                        }
                        try {
                            String json = buildNoticeJson(app, notice, SEQ.incrementAndGet());
                            publishEvent(json);
                        } catch (Throwable ignored) {
                            // 调试旁路失败不影响生产通知路径。
                        }
                    });
        } catch (Throwable ignored) {
            // 执行器不可用时忽略。
        }
    }

    static void captureFromOverlay(Context ctx, boolean ocr) {
        if (!SWITCH.isEnabled()) {
            return;
        }
        final Context app = resolveApp(ctx);
        if (app == null) {
            return;
        }
        if (ocr) {
            try {
                AutoOcr.captureForDev(
                        app,
                        result -> {
                            if (!SWITCH.isEnabled()) {
                                return;
                            }
                            CaptureOutcome outcome = buildOcrOutcome(app, result, true, true);
                            if (outcome.ok) {
                                DevCaptureOverlay.flashSuccess(
                                        app.getString(
                                                R.string.dev_capsule_ocr_ok, outcome.count));
                            } else {
                                DevCaptureOverlay.flashError(
                                        app.getString(
                                                R.string.dev_capsule_failed, outcome.message));
                            }
                        });
            } catch (Throwable t) {
                DevCaptureOverlay.flashError(
                        app.getString(
                                R.string.dev_capsule_failed,
                                msg(app, R.string.ocr_capture_failed)));
            }
            return;
        }
        final int depth = SWITCH.clickDepth();
        try {
            CAPTURE_EXECUTOR.execute(
                    () -> {
                        if (!SWITCH.isEnabled()) {
                            return;
                        }
                        CaptureOutcome outcome =
                                runA11yCapture(
                                        app,
                                        depth,
                                        DevCaptureConfig.DEFAULT_MAX_NODES,
                                        true,
                                        true);
                        if (outcome.ok) {
                            DevCaptureOverlay.flashSuccess(
                                    app.getString(
                                            R.string.dev_capsule_captured, outcome.count));
                        } else {
                            DevCaptureOverlay.flashError(
                                    app.getString(
                                            R.string.dev_capsule_failed, outcome.message));
                        }
                    });
        } catch (Throwable ignored) {
            // 执行器不可用时忽略。
        }
    }

    private static void publishEvent(String json) {
        if (json == null) {
            return;
        }
        synchronized (EVENT_LOCK) {
            RING.add(json);
            for (BlockingQueue<String> queue : SUBSCRIBERS) {
                if (!queue.offer(json)) {
                    queue.poll();
                    queue.offer(json);
                }
            }
        }
    }

    private static String buildNoticeJson(
            Context app, NotificationPayload.DevNotice notice, long seq) {
        WatchedPackages.ensureLoaded(app);
        long now = System.currentTimeMillis();
        AppVersion.Version version = AppVersion.lookup(app, notice.pkg);
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("ok", true);
        root.put("schema", DevCaptureConfig.SCHEMA);
        root.put("seq", seq);
        root.put("mode", "notice");
        root.put("capturedAtMs", now);
        root.put("package", notice.pkg);
        root.put("activity", "");
        root.put("versionName", version.versionName);
        root.put("versionCode", version.versionCode);
        root.put("hour", hourOf(now));
        root.put("utcOffsetMs", utcOffsetOf(now));
        root.put("rstarTexts", notice.rstarTexts);
        Map<String, Object> notification = new LinkedHashMap<>();
        notification.put("key", notice.key);
        notification.put("postedAtMs", notice.postedAtMs);
        notification.put("title", notice.title);
        notification.put("text", notice.text);
        notification.put("bigText", notice.bigText);
        notification.put("subText", notice.subText);
        notification.put("textLines", notice.textLines);
        notification.put("body", notice.body);
        root.put("notification", notification);
        Map<String, Object> meta = new LinkedHashMap<>();
        meta.put("watched", WatchedPackages.isNoticeWatched(notice.pkg));
        root.put("meta", meta);
        return DevJson.stringify(root);
    }

    private static CaptureOutcome runA11yCapture(
            Context app, int depth, int maxNodes, boolean publish, boolean updateLatest) {
        if (!SWITCH.isEnabled()) {
            return CaptureOutcome.fail(
                    "service_disconnected", msg(app, R.string.ocr_service_disconnected));
        }
        DevAccessibilityDump.Snapshot snap = DevAccessibilityDump.capture(app, depth, maxNodes);
        if (!snap.ok) {
            return CaptureOutcome.fail(snap.error, snap.message);
        }
        long seq = SEQ.incrementAndGet();
        Map<String, Object> root = buildA11yMap(app, snap, seq);
        String json = DevJson.stringify(root);
        if (updateLatest && SWITCH.isEnabled()) {
            sLatest = new LatestCache(json, "a11y", snap.depthUsed, snap.maxNodes);
        }
        if (publish && SWITCH.isEnabled()) {
            publishEvent(json);
        }
        return CaptureOutcome.ok(json, "a11y", snap.nodes.size());
    }

    private static Map<String, Object> buildA11yMap(
            Context app, DevAccessibilityDump.Snapshot snap, long seq) {
        AppVersion.Version version =
                app == null ? AppVersion.unknown() : AppVersion.lookup(app, snap.pkg);
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("ok", true);
        root.put("schema", DevCaptureConfig.SCHEMA);
        root.put("seq", seq);
        root.put("mode", "a11y");
        root.put("capturedAtMs", snap.capturedAtMs);
        root.put("package", snap.pkg);
        root.put("activity", snap.activity);
        root.put("versionName", version.versionName);
        root.put("versionCode", version.versionCode);
        root.put("hour", hourOf(snap.capturedAtMs));
        root.put("utcOffsetMs", utcOffsetOf(snap.capturedAtMs));
        root.put("rstarTexts", snap.rstarTexts);
        List<Map<String, Object>> nodes = new ArrayList<>(snap.nodes.size());
        for (DevAccessibilityDump.Node node : snap.nodes) {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("depth", node.depth);
            item.put("text", node.text);
            item.put("contentDescription", node.contentDescription);
            item.put("hint", node.hint);
            item.put("viewId", node.viewId);
            item.put("className", node.className);
            item.put("bounds", node.bounds);
            item.put("visible", node.visible);
            nodes.add(item);
        }
        root.put("nodes", nodes);
        Map<String, Object> meta = new LinkedHashMap<>();
        meta.put("rootKind", snap.rootKind);
        meta.put("depthUsed", snap.depthUsed);
        meta.put("maxDepth", snap.maxDepth);
        meta.put("maxDepthReached", snap.maxDepthReached);
        meta.put("rstarDepthLimit", snap.rstarDepthLimit);
        meta.put("rstarTruncated", snap.rstarTruncated);
        meta.put("truncated", snap.truncated);
        meta.put("nodesTruncated", snap.nodesTruncated);
        meta.put("reason", snap.reason);
        meta.put("watched", snap.watched);
        meta.put("serviceClass", snap.serviceClass);
        meta.put("isAccessibilityTool", snap.isAccessibilityTool);
        root.put("meta", meta);
        return root;
    }

    private static AutoOcr.DevOcrResult awaitDevOcr(Context app) {
        final CountDownLatch latch = new CountDownLatch(1);
        final AtomicReference<AutoOcr.DevOcrResult> holder = new AtomicReference<>();
        try {
            AutoOcr.captureForDev(
                    app,
                    result -> {
                        holder.set(result);
                        latch.countDown();
                    });
        } catch (Throwable t) {
            return AutoOcr.DevOcrResult.failure(app, DevOcrErrors.CAPTURE_FAILED);
        }
        try {
            if (!latch.await(20L, TimeUnit.SECONDS)) {
                return AutoOcr.DevOcrResult.failure(app, DevOcrErrors.CAPTURE_FAILED);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return AutoOcr.DevOcrResult.failure(app, DevOcrErrors.CAPTURE_FAILED);
        }
        AutoOcr.DevOcrResult result = holder.get();
        return result == null
                ? AutoOcr.DevOcrResult.failure(app, DevOcrErrors.CAPTURE_FAILED)
                : result;
    }

    private static CaptureOutcome buildOcrOutcome(
            Context app, AutoOcr.DevOcrResult result, boolean publish, boolean updateLatest) {
        if (result == null) {
            return CaptureOutcome.fail(
                    DevOcrErrors.CAPTURE_FAILED, msg(app, R.string.ocr_capture_failed));
        }
        if (!result.ok) {
            return CaptureOutcome.fail(result.error, result.message);
        }
        WatchedPackages.ensureLoaded(app);
        String pkg = result.pkg == null ? "" : result.pkg;
        long seq = SEQ.incrementAndGet();
        AppVersion.Version version =
                app == null ? AppVersion.unknown() : AppVersion.lookup(app, pkg);
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("ok", true);
        root.put("schema", DevCaptureConfig.SCHEMA);
        root.put("seq", seq);
        root.put("mode", "ocr");
        root.put("capturedAtMs", result.capturedAtMs);
        root.put("package", pkg);
        root.put("activity", activityForPkg(pkg));
        root.put("versionName", version.versionName);
        root.put("versionCode", version.versionCode);
        root.put("hour", hourOf(result.capturedAtMs));
        root.put("utcOffsetMs", utcOffsetOf(result.capturedAtMs));
        root.put("imageWidth", result.imageWidth);
        root.put("imageHeight", result.imageHeight);
        List<Map<String, Object>> lines = new ArrayList<>(result.lines.size());
        for (AutoOcr.DevOcrLine line : result.lines) {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("text", line.text);
            item.put("left", line.left);
            item.put("top", line.top);
            item.put("right", line.right);
            item.put("bottom", line.bottom);
            item.put("confPermille", line.confPermille);
            lines.add(item);
        }
        root.put("lines", lines);
        Map<String, Object> meta = new LinkedHashMap<>();
        meta.put("captureMs", result.captureMs);
        meta.put("ocrMs", result.ocrMs);
        meta.put("watched", WatchedPackages.isOcrSupported(pkg));
        root.put("meta", meta);
        String json = DevJson.stringify(root);
        if (updateLatest && SWITCH.isEnabled()) {
            sLatest = new LatestCache(json, "ocr", 0, 0);
        }
        if (publish && SWITCH.isEnabled()) {
            publishEvent(json);
        }
        return CaptureOutcome.ok(json, "ocr", result.lines.size());
    }

    private static CaptureOutcome submitCapture(Callable<CaptureOutcome> task) {
        Future<CaptureOutcome> future;
        try {
            future = CAPTURE_EXECUTOR.submit(task);
        } catch (Throwable t) {
            return CaptureOutcome.fail(
                    DevOcrErrors.CAPTURE_FAILED, msg(sApp, R.string.dev_err_capture_failed));
        }
        try {
            return future.get(15L, TimeUnit.SECONDS);
        } catch (TimeoutException e) {
            future.cancel(true);
            return CaptureOutcome.fail("timeout", msg(sApp, R.string.dev_err_timeout));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            future.cancel(true);
            return CaptureOutcome.fail(
                    DevOcrErrors.CAPTURE_FAILED, msg(sApp, R.string.dev_err_capture_failed));
        } catch (ExecutionException e) {
            return CaptureOutcome.fail(
                    DevOcrErrors.CAPTURE_FAILED, msg(sApp, R.string.dev_err_capture_failed));
        }
    }

    private static final class CaptureOutcome {
        final boolean ok;
        final String json;
        final String error;
        final String message;
        final String mode;
        final int count;

        private CaptureOutcome(
                boolean ok,
                String json,
                String error,
                String message,
                String mode,
                int count) {
            this.ok = ok;
            this.json = json;
            this.error = error;
            this.message = message;
            this.mode = mode;
            this.count = count;
        }

        static CaptureOutcome ok(String json, String mode, int count) {
            return new CaptureOutcome(true, json, null, "", mode, count);
        }

        static CaptureOutcome fail(String error, String message) {
            return new CaptureOutcome(
                    false,
                    errorJson(error, message),
                    error == null ? DevOcrErrors.CAPTURE_FAILED : error,
                    message == null ? "" : message,
                    "",
                    0);
        }
    }

    // ---- HTTP / NDJSON ----

    private static final class HttpRequest {
        String method = "";
        String path = "";
        Map<String, String> params = new LinkedHashMap<>();
        boolean acceptNdjson;
    }

    private static void handleClient(Socket socket) {
        try {
            socket.setSoTimeout(5000);
            socket.setTcpNoDelay(true);
            InputStream in = socket.getInputStream();
            OutputStream out = socket.getOutputStream();
            byte[] headerBytes = readHeaderBlock(in);
            if (headerBytes == null) {
                return;
            }
            HttpRequest request = parseRequest(headerBytes, in);
            if (request == null) {
                sendJson(
                        out,
                        400,
                        errorJson("bad_request", msg(sApp, R.string.dev_err_bad_request)));
                return;
            }
            Context app = sApp != null ? sApp : resolveApp(null);
            String method = request.method;
            String path = request.path;
            if ("/latest".equals(path)) {
                if (!"GET".equals(method)) {
                    sendJson(
                            out,
                            405,
                            errorJson(
                                    "method_not_allowed",
                                    msg(app, R.string.dev_err_method_not_allowed)));
                    return;
                }
                handleLatest(out, app, request.params);
            } else if ("/events".equals(path)) {
                if (!"GET".equals(method)) {
                    sendJson(
                            out,
                            405,
                            errorJson(
                                    "method_not_allowed",
                                    msg(app, R.string.dev_err_method_not_allowed)));
                    return;
                }
                handleEvents(out, in, socket, app, request.params, request.acceptNdjson);
            } else if ("/capture".equals(path)) {
                if (!"POST".equals(method)) {
                    sendJson(
                            out,
                            405,
                            errorJson(
                                    "method_not_allowed",
                                    msg(app, R.string.dev_err_method_not_allowed)));
                    return;
                }
                handleCapture(out, app, request.params);
            } else if ("/".equals(path) && "GET".equals(method)) {
                Map<String, Object> root = new LinkedHashMap<>();
                root.put("ok", true);
                root.put("service", "rstar-dev-capture");
                root.put("port", sPort);
                List<String> endpoints = new ArrayList<>();
                endpoints.add("POST /capture?mode=a11y|ocr&depth=1..64&maxNodes=1..800");
                endpoints.add("GET /latest?depth=1..64");
                endpoints.add("GET /events[?stream=1][&depth=1..64]");
                root.put("endpoints", endpoints);
                sendJson(out, 200, DevJson.stringify(root));
            } else {
                sendJson(
                        out,
                        404,
                        errorJson("not_found", msg(app, R.string.dev_err_not_found)));
            }
        } catch (Throwable ignored) {
            // 客户端提前断开/超时/解析失败：只关闭本连接。
        } finally {
            CLIENTS.remove(socket);
            closeQuietly(socket);
        }
    }

    private static HttpRequest parseRequest(byte[] headerBytes, InputStream in)
            throws IOException {
        String headerText = new String(headerBytes, StandardCharsets.ISO_8859_1);
        String[] lines = headerText.split("\r?\n");
        if (lines.length == 0 || lines[0].trim().isEmpty()) {
            return null;
        }
        String[] parts = lines[0].trim().split(" ");
        if (parts.length < 2) {
            return null;
        }
        HttpRequest request = new HttpRequest();
        request.method = parts[0].toUpperCase(Locale.ROOT);
        String target = parts[1];
        int contentLength = 0;
        for (int i = 1; i < lines.length; i++) {
            int colon = lines[i].indexOf(':');
            if (colon <= 0) {
                continue;
            }
            String name = lines[i].substring(0, colon).trim().toLowerCase(Locale.ROOT);
            String value = lines[i].substring(colon + 1).trim();
            if ("content-length".equals(name)) {
                try {
                    contentLength = Integer.parseInt(value);
                } catch (NumberFormatException e) {
                    contentLength = 0;
                }
            } else if ("accept".equals(name)
                    && value.toLowerCase(Locale.ROOT).contains("application/x-ndjson")) {
                request.acceptNdjson = true;
            }
        }
        if (contentLength < 0 || contentLength > 8192) {
            return null;
        }
        byte[] body = contentLength > 0 ? readFully(in, contentLength) : new byte[0];

        int q = target.indexOf('?');
        request.path = q >= 0 ? target.substring(0, q) : target;
        if (q >= 0 && q + 1 < target.length()) {
            parseForm(target.substring(q + 1), request.params);
        }
        if (body.length > 0) {
            Map<String, String> bodyParams = new LinkedHashMap<>();
            parseForm(new String(body, StandardCharsets.UTF_8), bodyParams);
            for (Map.Entry<String, String> entry : bodyParams.entrySet()) {
                if (!request.params.containsKey(entry.getKey())) {
                    request.params.put(entry.getKey(), entry.getValue());
                }
            }
        }
        return request;
    }

    private static byte[] readHeaderBlock(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream(512);
        int total = 0;
        int p0 = -1;
        int p1 = -1;
        int p2 = -1;
        int p3 = -1;
        int b;
        while ((b = in.read()) != -1) {
            total++;
            if (total > 16384) {
                return null;
            }
            out.write(b);
            p3 = p2;
            p2 = p1;
            p1 = p0;
            p0 = b;
            if (p0 == '\n' && p1 == '\n') {
                break;
            }
            if (p3 == '\r' && p2 == '\n' && p1 == '\r' && p0 == '\n') {
                break;
            }
        }
        if (total == 0) {
            return null;
        }
        return out.toByteArray();
    }

    private static byte[] readFully(InputStream in, int length) throws IOException {
        byte[] out = new byte[length];
        int offset = 0;
        while (offset < length) {
            int n = in.read(out, offset, length - offset);
            if (n < 0) {
                break;
            }
            offset += n;
        }
        if (offset == length) {
            return out;
        }
        byte[] shorter = new byte[offset];
        System.arraycopy(out, 0, shorter, 0, offset);
        return shorter;
    }

    private static void parseForm(String raw, Map<String, String> out) {
        if (raw == null || raw.isEmpty()) {
            return;
        }
        String[] pairs = raw.split("&");
        for (String pair : pairs) {
            if (pair.isEmpty()) {
                continue;
            }
            int eq = pair.indexOf('=');
            String key = eq >= 0 ? pair.substring(0, eq) : pair;
            String value = eq >= 0 ? pair.substring(eq + 1) : "";
            String decodedKey = urlDecode(key);
            String decodedValue = urlDecode(value);
            if (!decodedKey.isEmpty()) {
                out.put(decodedKey, decodedValue);
            }
        }
    }

    private static String urlDecode(String value) {
        try {
            return URLDecoder.decode(value, "UTF-8");
        } catch (Exception e) {
            return value;
        }
    }

    private static void handleLatest(
            OutputStream out, Context app, Map<String, String> params) throws IOException {
        LatestCache latest = sLatest;
        String depthRaw = params.get("depth");
        if (depthRaw == null) {
            if (latest == null) {
                sendJson(
                        out,
                        200,
                        errorJson("no_snapshot", msg(app, R.string.dev_err_no_snapshot)));
            } else {
                sendJson(out, 200, latest.json);
            }
            return;
        }
        int requested = DevCaptureConfig.parseDepth(depthRaw);
        if (latest != null && "a11y".equals(latest.mode) && requested <= latest.depthUsed) {
            sendJson(out, 200, latest.json);
            return;
        }
        final int maxNodes =
                latest != null && latest.maxNodes > 0
                        ? latest.maxNodes
                        : DevCaptureConfig.DEFAULT_MAX_NODES;
        final Context appRef = app;
        CaptureOutcome outcome =
                submitCapture(
                        () -> runA11yCapture(appRef, requested, maxNodes, false, true));
        sendJson(out, 200, outcome.json);
    }

    private static void handleCapture(
            OutputStream out, Context app, Map<String, String> params) throws IOException {
        String mode = params.get("mode");
        if (mode == null || mode.trim().isEmpty()) {
            mode = "a11y";
        }
        mode = mode.trim().toLowerCase(Locale.ROOT);
        if ("a11y".equals(mode)) {
            final int depth = DevCaptureConfig.parseDepth(params.get("depth"));
            final int maxNodes = DevCaptureConfig.parseMaxNodes(params.get("maxNodes"));
            final Context appRef = app;
            CaptureOutcome outcome =
                    submitCapture(
                            () -> runA11yCapture(appRef, depth, maxNodes, false, true));
            sendJson(out, 200, outcome.json);
        } else if ("ocr".equals(mode)) {
            AutoOcr.DevOcrResult result = awaitDevOcr(app);
            CaptureOutcome outcome = buildOcrOutcome(app, result, false, true);
            sendJson(out, 200, outcome.json);
        } else {
            sendJson(
                    out,
                    200,
                    errorJson("bad_mode", msg(app, R.string.dev_err_bad_mode)));
        }
    }

    private static void handleEvents(
            OutputStream out,
            InputStream in,
            Socket socket,
            Context app,
            Map<String, String> params,
            boolean acceptNdjson)
            throws IOException {
        String streamParam = params.get("stream");
        String followParam = params.get("follow");
        boolean stream =
                acceptNdjson
                        || "1".equals(streamParam)
                        || "true".equalsIgnoreCase(streamParam)
                        || "1".equals(followParam)
                        || "true".equalsIgnoreCase(followParam)
                        || "ndjson".equalsIgnoreCase(params.get("format"))
                        || params.containsKey("depth");
        if (!stream) {
            List<String> events = RING.snapshot();
            StringBuilder sb = new StringBuilder();
            sb.append("{\"ok\":true,\"schema\":")
                    .append(DevCaptureConfig.SCHEMA)
                    .append(",\"count\":")
                    .append(events.size())
                    .append(",\"events\":[");
            for (int i = 0; i < events.size(); i++) {
                if (i > 0) {
                    sb.append(',');
                }
                sb.append(events.get(i));
            }
            sb.append("]}");
            sendJson(out, 200, sb.toString());
            return;
        }
        writeNdjsonStream(socket, out, in, params);
    }

    private static void writeNdjsonStream(
            Socket socket, OutputStream out, InputStream in, Map<String, String> params)
            throws IOException {
        boolean heldDepth = false;
        if (params.containsKey("depth")) {
            int depth = DevCaptureConfig.parseDepth(params.get("depth"));
            synchronized (LOCK) {
                if (SWITCH.isEnabled()) {
                    SWITCH.setClickDepthOverride(depth);
                    STREAM_DEPTH_TOKENS.incrementAndGet();
                    heldDepth = true;
                }
            }
        }
        BlockingQueue<String> queue = new LinkedBlockingQueue<>(64);
        List<String> initial;
        synchronized (EVENT_LOCK) {
            SUBSCRIBERS.add(queue);
            initial = RING.snapshot();
        }
        try {
            String head =
                    "HTTP/1.1 200 OK\r\n"
                            + "Content-Type: application/x-ndjson; charset=utf-8\r\n"
                            + "Cache-Control: no-store\r\n"
                            + "Connection: close\r\n\r\n";
            out.write(head.getBytes(StandardCharsets.US_ASCII));
            out.flush();
            for (String line : initial) {
                writeNdjsonLine(out, line);
            }
            socket.setSoTimeout(200);
            while (SWITCH.isEnabled() && !socket.isClosed()) {
                String next = queue.poll(100L, TimeUnit.MILLISECONDS);
                if (next != null) {
                    writeNdjsonLine(out, next);
                    continue;
                }
                try {
                    int r = in.read();
                    if (r == -1) {
                        break;
                    }
                } catch (SocketTimeoutException ignored) {
                    // 没有新数据：继续等待事件或断开。
                }
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException ignored) {
            // 客户端断开或服务关闭。
        } finally {
            SUBSCRIBERS.remove(queue);
            if (heldDepth) {
                releaseStreamDepth();
            }
        }
    }

    private static void writeNdjsonLine(OutputStream out, String line) throws IOException {
        out.write(line.getBytes(StandardCharsets.UTF_8));
        out.write('\n');
        out.flush();
    }

    private static void releaseStreamDepth() {
        synchronized (LOCK) {
            if (!SWITCH.isEnabled()) {
                return;
            }
            int left = STREAM_DEPTH_TOKENS.decrementAndGet();
            if (left <= 0) {
                STREAM_DEPTH_TOKENS.set(0);
                SWITCH.clearClickDepthOverride();
            }
        }
    }

    private static void sendJson(OutputStream out, int status, String json) throws IOException {
        byte[] body = (json == null ? "{}" : json).getBytes(StandardCharsets.UTF_8);
        String reason;
        if (status == 200) {
            reason = "OK";
        } else if (status == 400) {
            reason = "Bad Request";
        } else if (status == 404) {
            reason = "Not Found";
        } else if (status == 405) {
            reason = "Method Not Allowed";
        } else {
            reason = "Error";
        }
        String head =
                "HTTP/1.1 "
                        + status
                        + " "
                        + reason
                        + "\r\nContent-Type: application/json; charset=utf-8\r\n"
                        + "Content-Length: "
                        + body.length
                        + "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
        out.write(head.getBytes(StandardCharsets.US_ASCII));
        out.write(body);
        out.flush();
    }

    private static String errorJson(String error, String message) {
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("ok", false);
        root.put("schema", DevCaptureConfig.SCHEMA);
        root.put("error", error == null ? DevOcrErrors.CAPTURE_FAILED : error);
        root.put("message", message == null ? "" : message);
        return DevJson.stringify(root);
    }

    private static String msg(Context app, int resId) {
        if (app == null) {
            return "";
        }
        try {
            return app.getString(resId);
        } catch (Throwable t) {
            return "";
        }
    }

    private static int hourOf(long ms) {
        Calendar c = Calendar.getInstance();
        c.setTimeInMillis(ms);
        return c.get(Calendar.HOUR_OF_DAY);
    }

    private static long utcOffsetOf(long ms) {
        return TimeZone.getDefault().getOffset(ms);
    }

    private static boolean isSystemUi(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        String lower = pkg.toLowerCase(Locale.ROOT);
        return lower.contains("systemui") || lower.contains("inputmethod");
    }

    private static Context resolveApp(Context ctx) {
        if (ctx == null) {
            return null;
        }
        Context app = ctx.getApplicationContext();
        return app == null ? ctx : app;
    }

    private static void closeQuietly(ServerSocket server) {
        if (server == null) {
            return;
        }
        try {
            server.close();
        } catch (IOException ignored) {
            // 已关闭：忽略。
        }
    }

    private static void closeQuietly(Socket socket) {
        if (socket == null) {
            return;
        }
        try {
            socket.close();
        } catch (IOException ignored) {
            // 已关闭：忽略。
        }
    }
}
