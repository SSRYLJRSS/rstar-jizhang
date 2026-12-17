package com.cxincx.rstar;

import java.util.Locale;

/**
 * 截图 OCR 前台确认的多源纯逻辑（无 Android 依赖，可 JVM 单测）。
 *
 * <p>信号优先级：活动应用窗口根包名 > 系统浮层不活跃时的活动根包名 > 受支持应用的
 * 最近窗口状态事件（含服务连接时由可用根/窗口得到的 bootstrap 观察）。窗口/根信号为
 * 当前活跃窗口，低延迟但部分 ROM/应用拿不到根包名；事件/连接 bootstrap 兜底用于两者
 * 都取不到包名时，仅信任白名单包、排除系统 UI/输入法/自身干扰。证据长期有效（10 分钟），
 * 不因同页停留超过 30 秒而失效；其它真实应用的状态切换会使其失效，服务重连保留证据，
 * 锁屏/系统浮层阻塞时只等待，避免抓到错误页面。
 */
final class OcrForegroundResolver {

    /**
     * 受支持应用窗口状态事件与连接 bootstrap 的长期可信时长；切到其他真实应用会提前
     * 清除，服务重连保留原时间戳不刷新，锁屏/系统浮层阻塞时只 pending 不确认。
     */
    static final long RECENT_EVENT_TTL_MS = 10L * 60L * 1000L;
    /** 收起面板后等待弱信号稳定的最短时间，避免面板收起动画中误确认。 */
    static final long WEAK_SIGNAL_MIN_ELAPSED_MS = 1500L;

    static final int RESULT_PENDING = 0;
    static final int RESULT_CONFIRMED = 1;
    static final int RESULT_UNSUPPORTED = 2;

    static final int SOURCE_NONE = 0;
    static final int SOURCE_WINDOW = 1;
    static final int SOURCE_ROOT = 2;
    static final int SOURCE_EVENT = 3;
    static final int SOURCE_BOOTSTRAP = 4;

    private static final String[] SUPPORTED_PACKAGES = {
        "com.tencent.mm", "com.eg.android.AlipayGphone",
    };

    private String recentTrustedPkg = "";
    private long recentTrustedAtMs = 0L;
    private int recentTrustedSource = SOURCE_NONE;
    private String lastEventPkg = "";
    private long lastEventAtMs = 0L;
    private String firstSupportedPkg = "";
    private long firstSupportedAtMs = 0L;
    private String lastSupportedPkg = "";
    private long lastSupportedAtMs = 0L;
    private String bootPkg = "";
    private long bootAtMs = 0L;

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
            case SOURCE_BOOTSTRAP:
                return "bootstrap";
            default:
                return "none";
        }
    }

    /**
     * 系统装饰包：各 OEM/AOSP SystemUI 变体与输入法。它们的事件不改变底下应用证据。
     * 用通用包名子串判断，不写死任何 ROM 专属包名。
     */
    static boolean isSystemDecorationPackage(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        String lower = pkg.toLowerCase(Locale.ROOT);
        return lower.contains("systemui") || lower.contains("inputmethod");
    }

    /**
     * 服务重连只重置本次连接的诊断字段，不清已观察到的白名单前台证据：
     * 部分 ROM/应用前台页拿不到窗口/根包名，重连后若清空证据会永远无法确认；
     * 真实其它应用的状态切换仍会清除证据，TTL 仍按原时间戳计算。
     */
    synchronized void onServiceConnected() {
        lastEventPkg = "";
        lastEventAtMs = 0L;
        firstSupportedPkg = "";
        firstSupportedAtMs = 0L;
        lastSupportedPkg = "";
        lastSupportedAtMs = 0L;
        bootPkg = "";
        bootAtMs = 0L;
    }

    /** 服务连接时由可用信号得到的白名单前台观察；仅接受受支持包，绝不猜包名。 */
    synchronized void recordBootstrap(String pkg, long nowElapsedMs) {
        String p = normalizePackage(pkg);
        if (!isSupportedPackage(p)) {
            return;
        }
        bootPkg = p;
        bootAtMs = nowElapsedMs;
        recentTrustedPkg = p;
        recentTrustedAtMs = nowElapsedMs;
        recentTrustedSource = SOURCE_BOOTSTRAP;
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
        recordWindowEvent(pkg, "", stateChanged, nowElapsedMs);
    }

    synchronized void recordWindowEvent(
            String pkg, String selfPkg, boolean stateChanged, long nowElapsedMs) {
        String p = normalizePackage(pkg);
        lastEventPkg = p;
        lastEventAtMs = nowElapsedMs;
        if (p.isEmpty()
                || p.equals(normalizePackage(selfPkg))
                || isSystemDecorationPackage(p)) {
            return;
        }
        if (isSupportedPackage(p)) {
            if (firstSupportedAtMs <= 0L) {
                firstSupportedPkg = p;
                firstSupportedAtMs = nowElapsedMs;
            }
            lastSupportedPkg = p;
            lastSupportedAtMs = nowElapsedMs;
            recentTrustedPkg = p;
            recentTrustedAtMs = nowElapsedMs;
            recentTrustedSource = SOURCE_EVENT;
            return;
        }
        if (stateChanged) {
            // 其它普通应用（含 launcher/未知应用）成为窗口状态焦点，旧的白名单证据不再可信。
            recentTrustedPkg = "";
            recentTrustedAtMs = 0L;
            recentTrustedSource = SOURCE_NONE;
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
        return resolve(
                elapsedMs,
                nowElapsedMs,
                activeAppWindowPkg,
                rootInActiveWindowPkg,
                systemOverlayActive,
                false);
    }

    /**
     * 同上，并带上锁屏门控：锁屏时即使窗口/根/事件看似白名单也绝不确认，返回 pending。
     */
    synchronized Decision resolve(
            long elapsedMs,
            long nowElapsedMs,
            String activeAppWindowPkg,
            String rootInActiveWindowPkg,
            boolean systemOverlayActive,
            boolean keyguardLocked) {
        if (keyguardLocked) {
            // 锁屏/系统浮层阻塞时 fail-closed，不读取旧证据确认。
            return Decision.pending();
        }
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
            if (isSystemDecorationPackage(rootPkg)) {
                // 活动根仍是系统 UI/输入法：浮层可能以未标记为活动窗口的形式存在，继续等待。
                return Decision.pending();
            }
            return Decision.unsupported(rootPkg, SOURCE_ROOT);
        }
        if (weakReady
                && isSupportedPackage(recentTrustedPkg)
                && recentTrustedAtMs > 0L) {
            long age = nowElapsedMs - recentTrustedAtMs;
            if (age >= 0L && age <= RECENT_EVENT_TTL_MS) {
                return Decision.confirmed(recentTrustedPkg, recentTrustedSource);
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

    synchronized String firstSupportedPackage() {
        return firstSupportedPkg;
    }

    synchronized long firstSupportedAgeMs(long nowElapsedMs) {
        if (firstSupportedAtMs <= 0L) {
            return -1L;
        }
        return nowElapsedMs - firstSupportedAtMs;
    }

    synchronized String lastSupportedPackage() {
        return lastSupportedPkg;
    }

    synchronized long lastSupportedAgeMs(long nowElapsedMs) {
        if (lastSupportedAtMs <= 0L) {
            return -1L;
        }
        return nowElapsedMs - lastSupportedAtMs;
    }

    synchronized String bootPackage() {
        return bootPkg;
    }

    synchronized long bootAgeMs(long nowElapsedMs) {
        if (bootAtMs <= 0L) {
            return -1L;
        }
        return nowElapsedMs - bootAtMs;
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
