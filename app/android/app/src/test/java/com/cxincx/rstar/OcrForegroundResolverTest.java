package com.cxincx.rstar;

/**
 * {@link OcrForegroundResolver} 的纯逻辑回归，可在任意 JDK 上直接运行（无 Android/JUnit 依赖）：
 *
 * <pre>
 * javac -d out \
 *   app/android/app/src/main/java/com/cxincx/rstar/OcrForegroundResolver.java \
 *   app/android/app/src/test/java/com/cxincx/rstar/OcrForegroundResolverTest.java
 * java -cp out com.cxincx.rstar.OcrForegroundResolverTest
 * </pre>
 */
public final class OcrForegroundResolverTest {

    private static final String WECHAT = "com.tencent.mm";
    private static final String ALIPAY = "com.eg.android.AlipayGphone";

    private static void check(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void whitelistOnlySupportedPackages() {
        check(OcrForegroundResolver.isSupportedPackage(WECHAT), "wechat supported");
        check(OcrForegroundResolver.isSupportedPackage(ALIPAY), "alipay supported");
        check(!OcrForegroundResolver.isSupportedPackage("com.android.systemui"),
                "systemui not supported");
        check(!OcrForegroundResolver.isSupportedPackage("com.example.other"),
                "unknown app not supported");
        check(!OcrForegroundResolver.isSupportedPackage(""), "empty not supported");
        check(!OcrForegroundResolver.isSupportedPackage(null), "null not supported");
    }

    private static void windowSignalHasTopPriority() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                2000L,
                WECHAT,
                ALIPAY,
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED, "window confirms");
        check(WECHAT.equals(d.pkg), "window pkg wins over root/event");
        check(d.source == OcrForegroundResolver.SOURCE_WINDOW, "window source");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                2000L,
                "com.example.other",
                ALIPAY,
                false);
        check(d.result == OcrForegroundResolver.RESULT_UNSUPPORTED,
                "unsupported active window fails closed");
        check("com.example.other".equals(d.pkg), "unsupported window pkg reported");
        check(d.source == OcrForegroundResolver.SOURCE_WINDOW, "unsupported window source");
    }

    private static void weakSignalsWaitForSettleAndOverlay() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS - 1L,
                1100L,
                "",
                ALIPAY,
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "root fallback waits for weak settle time");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                ALIPAY,
                true);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "active system overlay blocks fallback");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                ALIPAY,
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                "root confirms after overlay cleared and settle passed");
        check(ALIPAY.equals(d.pkg), "root pkg");
        check(d.source == OcrForegroundResolver.SOURCE_ROOT, "root source");
    }

    private static void rootSignalAndSystemUiHandling() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);

        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                ALIPAY,
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED
                        && d.source == OcrForegroundResolver.SOURCE_ROOT,
                "live root beats recent event");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                "com.android.systemui",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "systemui root is pending, not event fallback");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                "com.example.other",
                false);
        check(d.result == OcrForegroundResolver.RESULT_UNSUPPORTED,
                "unsupported active root fails closed");
        check(d.source == OcrForegroundResolver.SOURCE_ROOT, "root source unsupported");
    }

    private static void eventFallbackRequiresFreshTrustedEvent() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(WECHAT, true, 1000L);
        long now = 1000L + OcrForegroundResolver.RECENT_EVENT_TTL_MS;
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                "fresh trusted event confirms when window/root packages are empty");
        check(WECHAT.equals(d.pkg), "event pkg");
        check(d.source == OcrForegroundResolver.SOURCE_EVENT, "event source");

        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now + 1L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "expired event evidence must not confirm");

        resolver.recordWindowEvent(ALIPAY, true, 5000L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS - 1L,
                5000L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "event fallback waits for weak settle time");
    }

    private static void untrustedEventsAndSystemEvents() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        // 系统 UI / 输入法 / 空包名事件不更新也不清除可信证据。
        resolver.recordWindowEvent("com.android.systemui", true, 1100L);
        resolver.recordWindowEvent("com.sohu.inputmethod.sogou", true, 1200L);
        resolver.recordWindowEvent("", true, 1300L);
        resolver.recordWindowEvent(null, false, 1400L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "system/ime/empty events keep trusted app evidence");

        // 非白名单应用仅 window changed 不清除；真正 state changed 才视为应用切换。
        resolver.recordWindowEvent("com.example.other", false, 2000L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                2100L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                "window-only untrusted event does not clear trusted evidence");

        resolver.recordWindowEvent("com.example.other", true, 3000L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                3100L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "other app state change invalidates old trusted evidence");
        check("com.example.other".equals(resolver.lastEventPackage()),
                "last observed package kept for diagnostics");
        check(resolver.recentTrustedAgeMs(3100L) == -1L,
                "no recent trusted event after invalidation");
    }

    private static void untrustedWindowEventCannotCreateEvidence() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent("com.example.other", true, 1000L);
        resolver.recordWindowEvent("com.android.systemui", true, 1100L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "non-whitelisted/system packages never confirm");
        check(resolver.recentTrustedPackage(1500L).isEmpty(),
                "no trusted package");
    }

    public static void main(String[] args) {
        whitelistOnlySupportedPackages();
        windowSignalHasTopPriority();
        weakSignalsWaitForSettleAndOverlay();
        rootSignalAndSystemUiHandling();
        eventFallbackRequiresFreshTrustedEvent();
        untrustedEventsAndSystemEvents();
        untrustedWindowEventCannotCreateEvidence();
        System.out.println("OcrForegroundResolverTest PASS");
    }
}
