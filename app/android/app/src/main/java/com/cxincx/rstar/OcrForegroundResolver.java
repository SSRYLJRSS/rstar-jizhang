package com.cxincx.rstar;

/**
 * 截图 OCR 前台确认的多源纯逻辑（无 Android 依赖，可 JVM 单测）。
 *
 * <p>信号优先级：活动应用窗口根包名 > 系统浮层不活跃时的活动根包名 > 受支持应用的
 * 最近窗口状态事件。窗口/根信号为当前活跃窗口，低延迟但部分 ROM/应用拿不到根包名；
 * 事件兜底用于两者都取不到包名时，仅信任白名单包、排除系统 UI/输入法干扰，且
 * 非白名单应用的状态切换会使旧证据失效、证据过期后不再确认，避免抓到错误页面。
 */
final class OcrForegroundResolver {

    /** 最近受支持应用窗口事件的可信时长；切到其他应用会提前失效。 */
    static final long RECENT_EVENT_TTL_MS = 30_000L;
    /** 收起面板后等待弱信号稳定的最短时间，避免面板收起动画中误确认。 */
    static final long WEAK_SIGNAL_MIN_ELAPSED_MS = 1500L;

    static final int RESULT_PENDING = 0;
    static final int RESULT_CONFIRMED = 1;
    static final int RESULT_UNSUPPORTED = 2;

    static final int SOURCE_NONE = 0;
    static final int SOURCE_WINDOW = 1;
    static final int SOURCE_ROOT = 2;
    static final int SOURCE_EVENT = 3;

    private static final String[] SUPPORTED_PACKAGES = {
        "com.tencent.mm", "com.eg.android.AlipayGphone",
    };

    private String recentTrustedPkg = "";
    private long recentTrustedAtMs = 0L;
    private String lastEventPkg = "";
    private long lastEventAtMs = 0L;

    static boolean isSupportedPackage(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        for (String supported : SUPPORTED_PACKAGES) {
            if (supported.equals(pkg)) {
                return true;
            }
        }
        return false;
    }

    static String normalizePackage(String pkg) {
        return pkg == null ? "" : pkg.trim();
    }

    static String sourceName(int source) {
        switch (source) {
            case SOURCE_WINDOW:
                return "window";
            case SOURCE_ROOT:
                return "root";
            case SOURCE_EVENT:
                return "event";
            default:
                return "none";
        }
    }

    private static boolean isIgnoredSystemEventPackage(String pkg) {
        // AOSP SystemUI 与输入法不是前台业务应用；打开通知栏/输入法不改变底下的应用证据。
        return "com.android.systemui".equals(pkg) || pkg.contains("inputmethod");
    }

    /**
     * 记录一条窗口状态变化事件（调用方只传 WINDOW_STATE_CHANGED / WINDOWS_CHANGED）。
     *
     * @param pkg 事件包名，可为 null/空
     * @param stateChanged 是否 TYPE_WINDOW_STATE_CHANGED；仅该事件可用于清除旧应用证据
     * @param nowElapsedMs 单调时钟毫秒
     */
    synchronized void recordWindowEvent(
            String pkg, boolean stateChanged, long nowElapsedMs) {
        String p = normalizePackage(pkg);
        lastEventPkg = p;
        lastEventAtMs = nowElapsedMs;
        if (p.isEmpty() || isIgnoredSystemEventPackage(p)) {
            return;
        }
        if (isSupportedPackage(p)) {
            recentTrustedPkg = p;
            recentTrustedAtMs = nowElapsedMs;
            return;
        }
        if (stateChanged) {
            // 其它应用（含 launcher/未知应用/自身）成为窗口状态焦点，旧的白名单证据不再可信。
            recentTrustedPkg = "";
            recentTrustedAtMs = 0L;
        }
    }

    /**
     * 依据当前一次采样判定前台确认结果。
     *
     * @param elapsedMs 从点击磁贴起经过的单调耗时
     * @param nowElapsedMs 当前单调时钟
     * @param activeAppWindowPkg 活动 TYPE_APPLICATION 窗口根节点包名；空表示取不到
     * @param rootInActiveWindowPkg getRootInActiveWindow() 根包名；空表示取不到
     * @param systemOverlayActive 是否有活动的系统浮层窗口（通知栏/系统对话框等）
     */
    synchronized Decision resolve(
            long elapsedMs,
            long nowElapsedMs,
            String activeAppWindowPkg,
            String rootInActiveWindowPkg,
            boolean systemOverlayActive) {
        String winPkg = normalizePackage(activeAppWindowPkg);
        if (!winPkg.isEmpty()) {
            // 活动应用窗口包名是当前窗口状态中最直接的信号，优先于旧事件。
            if (isSupportedPackage(winPkg)) {
                return Decision.confirmed(winPkg, SOURCE_WINDOW);
            }
            return Decision.unsupported(winPkg, SOURCE_WINDOW);
        }
        if (systemOverlayActive) {
            // 系统浮层仍活跃时绝不确认，避免截到通知栏/对话框。
            return Decision.pending();
        }
        boolean weakReady = elapsedMs >= WEAK_SIGNAL_MIN_ELAPSED_MS;
        String rootPkg = normalizePackage(rootInActiveWindowPkg);
        if (weakReady && !rootPkg.isEmpty()) {
            if (isSupportedPackage(rootPkg)) {
                return Decision.confirmed(rootPkg, SOURCE_ROOT);
            }
            if ("com.android.systemui".equals(rootPkg)) {
                // 活动根仍是系统 UI：浮层可能以未标记为活动窗口的形式存在，继续等待。
                return Decision.pending();
            }
            return Decision.unsupported(rootPkg, SOURCE_ROOT);
        }
        if (weakReady && isSupportedPackage(recentTrustedPkg) && recentTrustedAtMs > 0L) {
            long age = nowElapsedMs - recentTrustedAtMs;
            if (age >= 0L && age <= RECENT_EVENT_TTL_MS) {
                return Decision.confirmed(recentTrustedPkg, SOURCE_EVENT);
            }
        }
        return Decision.pending();
    }

    synchronized String recentTrustedPackage(long nowElapsedMs) {
        if (!isSupportedPackage(recentTrustedPkg) || recentTrustedAtMs <= 0L) {
            return "";
        }
        long age = nowElapsedMs - recentTrustedAtMs;
        if (age < 0L || age > RECENT_EVENT_TTL_MS) {
            return "";
        }
        return recentTrustedPkg;
    }

    synchronized long recentTrustedAgeMs(long nowElapsedMs) {
        if (!isSupportedPackage(recentTrustedPkg) || recentTrustedAtMs <= 0L) {
            return -1L;
        }
        return nowElapsedMs - recentTrustedAtMs;
    }

    synchronized String lastEventPackage() {
        return lastEventPkg;
    }

    synchronized long lastEventAgeMs(long nowElapsedMs) {
        if (lastEventAtMs <= 0L) {
            return -1L;
        }
        return nowElapsedMs - lastEventAtMs;
    }

    static final class Decision {
        final int result;
        final String pkg;
        final int source;

        private Decision(int result, String pkg, int source) {
            this.result = result;
            this.pkg = pkg;
            this.source = source;
        }

        static Decision pending() {
            return new Decision(RESULT_PENDING, null, SOURCE_NONE);
        }

        static Decision confirmed(String pkg, int source) {
            return new Decision(RESULT_CONFIRMED, pkg, source);
        }

        static Decision unsupported(String pkg, int source) {
            return new Decision(RESULT_UNSUPPORTED, pkg, source);
        }
    }
}
