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

    private static void systemUiVariantsAndInputMethodKeepTrustedEvidence() {
        check(OcrForegroundResolver.isSystemDecorationPackage("com.android.systemui"),
                "aosp systemui is system decoration");
        check(OcrForegroundResolver.isSystemDecorationPackage("miui.systemui.plugin"),
                "oem systemui plugin is system decoration");
        check(OcrForegroundResolver.isSystemDecorationPackage("com.samsung.android.systemui"),
                "other oem systemui is system decoration");
        check(OcrForegroundResolver.isSystemDecorationPackage("MIUI.SystemUI.Plugin"),
                "systemui match is case-insensitive");
        check(OcrForegroundResolver.isSystemDecorationPackage("com.sohu.inputmethod.sogou"),
                "input method is system decoration");
        check(!OcrForegroundResolver.isSystemDecorationPackage(ALIPAY),
                "supported app is not decoration");
        check(!OcrForegroundResolver.isSystemDecorationPackage("com.example.other"),
                "unknown app is not decoration");

        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        resolver.recordWindowEvent("miui.systemui.plugin", true, 1100L);
        resolver.recordWindowEvent("com.android.systemui", true, 1200L);
        resolver.recordWindowEvent("com.samsung.android.systemui", true, 1300L);
        resolver.recordWindowEvent("MIUI.SystemUI.Plugin", true, 1400L);
        resolver.recordWindowEvent("com.sohu.inputmethod.sogou", true, 1500L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1600L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                "oem systemui state changes must not clear trusted app evidence");
        check(ALIPAY.equals(d.pkg), "alipay remains trusted");
        check(d.source == OcrForegroundResolver.SOURCE_EVENT, "event source");

        // 只有系统 UI/输入法事件时也不能把它们当可信应用。
        resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent("miui.systemui.plugin", true, 1000L);
        resolver.recordWindowEvent("com.android.systemui", true, 1100L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "systemui events never create trusted evidence");
    }

    private static void selfPackageDoesNotUpdateOrClearTrustedEvidence() {
        String self = "com.cxincx.rstar_flutter";
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        resolver.recordWindowEvent(self, self, true, 1100L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "self state change must not clear trusted app evidence");

        resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(self, self, true, 1000L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "self state change never creates trusted evidence");
    }

    private static void bootstrapAndSupportEventDiagnostics() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.onServiceConnected();
        resolver.recordBootstrap("com.example.other", 5000L);
        check(resolver.bootPackage().isEmpty(), "unsupported bootstrap ignored");
        resolver.recordBootstrap("miui.systemui.plugin", 5000L);
        check(resolver.bootPackage().isEmpty(), "systemui bootstrap ignored");

        resolver.recordBootstrap(ALIPAY, 5000L);
        check(ALIPAY.equals(resolver.bootPackage()), "supported bootstrap recorded");
        check(resolver.bootAgeMs(5100L) == 100L, "bootstrap age");
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                5100L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED
                        && d.source == OcrForegroundResolver.SOURCE_BOOTSTRAP,
                "bootstrap can confirm when live signals/events are unavailable");

        resolver.onServiceConnected();
        check(resolver.bootPackage().isEmpty(), "service connect clears previous bootstrap diag");
        check(ALIPAY.equals(resolver.recentTrustedPackage(6000L)),
                "service connect keeps previous trusted evidence");
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                6000L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED
                        && ALIPAY.equals(d.pkg)
                        && d.source == OcrForegroundResolver.SOURCE_BOOTSTRAP,
                "reconnect keeps trusted bootstrap until TTL/app switch");

        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        resolver.recordWindowEvent("miui.systemui.plugin", true, 1500L);
        d = resolver.resolve(OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1600L, "", "", false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "trusted event survives oem systemui event");
        resolver.recordWindowEvent("com.example.other", true, 2000L);
        d = resolver.resolve(OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                2100L, "", "", false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "unknown app state change still clears trust");
        check(ALIPAY.equals(resolver.firstSupportedPackage()),
                "first supported package kept for diagnostics");
        check(resolver.firstSupportedAgeMs(2100L) == 1100L,
                "first supported event age");
        check(ALIPAY.equals(resolver.lastSupportedPackage()),
                "last supported package kept after invalidation");
        check(resolver.lastSupportedAgeMs(2100L) == 1100L,
                "last supported event age");
        check("com.example.other".equals(resolver.lastEventPackage()),
                "last observed event package");
        check(resolver.recentTrustedAgeMs(2100L) == -1L,
                "invalidated trust has no age");
    }

    private static void systemDecorRootIsPendingNotUnsupported() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        String[] decor = {
            "com.android.systemui", "miui.systemui.plugin", "com.sohu.inputmethod.sogou",
        };
        for (String pkg : decor) {
            OcrForegroundResolver.Decision d = resolver.resolve(
                    OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                    1200L,
                    "",
                    pkg,
                    false);
            check(d.result == OcrForegroundResolver.RESULT_PENDING,
                    "system decoration root stays pending: " + pkg);
        }
    }

    private static void eventEvidenceLongLivedBeyondOldTtl() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        long eventAt = 1000L;
        resolver.recordWindowEvent(ALIPAY, true, eventAt);
        for (long delta : new long[] {31_000L, 5L * 60_000L}) {
            long now = eventAt + delta;
            OcrForegroundResolver.Decision d = resolver.resolve(
                    OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                    now,
                    "",
                    "",
                    false);
            check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                    "event beyond old 30s TTL still confirms at " + delta);
            check(ALIPAY.equals(d.pkg), "event pkg stays alipay");
            check(d.source == OcrForegroundResolver.SOURCE_EVENT, "event source");
            check(ALIPAY.equals(resolver.recentTrustedPackage(now)),
                    "trusted package remains available at " + delta);
        }

        // 超过旧 30s 后，systemui / 输入法 / 自身事件仍不更新也不清除可信证据。
        long now = eventAt + 5L * 60_000L;
        resolver.recordWindowEvent("com.android.systemui", true, now + 1L);
        resolver.recordWindowEvent("com.sohu.inputmethod.sogou", true, now + 2L);
        resolver.recordWindowEvent(
                "com.cxincx.rstar_flutter", "com.cxincx.rstar_flutter", true, now + 3L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now + 4L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "systemui/ime/self events keep long-lived trusted evidence");

        // 其它普通应用的真实 WINDOW_STATE_CHANGED 仍立即清除证据。
        resolver.recordWindowEvent("com.example.other", true, now + 5L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now + 6L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "other app state change clears long-lived trusted evidence");
        check(resolver.recentTrustedPackage(now + 6L).isEmpty(),
                "cleared trusted evidence has no package");

        // 服务重连只清诊断，保留事件可信证据；真实其它应用切换仍会清除。
        resolver.recordWindowEvent(WECHAT, true, now + 10L);
        resolver.onServiceConnected();
        check(WECHAT.equals(resolver.recentTrustedPackage(now + 11L)),
                "service reset keeps trusted event evidence");
        check(resolver.lastEventPackage().isEmpty(), "service reset clears last event diag");
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now + 11L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED
                        && WECHAT.equals(d.pkg)
                        && d.source == OcrForegroundResolver.SOURCE_EVENT,
                "reconnect keeps trusted event confirmation");
        resolver.recordWindowEvent("com.example.other", true, now + 12L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                now + 13L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "real other app still clears after reconnect");
    }

    private static void triggerAndServiceReconnectKeepTrust() {
        String self = "com.cxincx.rstar_flutter";
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.recordWindowEvent(ALIPAY, true, 1000L);
        // 透明触发页属于自身包，状态事件不得覆盖或清除底层白名单应用证据。
        resolver.recordWindowEvent(self, self, true, 1100L);
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1200L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "trigger activity self event keeps underlying app trust");

        resolver.onServiceConnected();
        check(ALIPAY.equals(resolver.recentTrustedPackage(1300L)),
                "service reconnect keeps underlying app trust");
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1300L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED && ALIPAY.equals(d.pkg),
                "service reconnect still confirms underlying app");
        check(resolver.lastEventPackage().isEmpty(),
                "service reconnect resets last event diagnostics");
        resolver.recordWindowEvent("com.example.other", true, 1400L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                1500L,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "other app state change clears after reconnect");
    }

    private static void bootstrapExpiryAndKeyguardFailClosed() {
        OcrForegroundResolver resolver = new OcrForegroundResolver();
        resolver.onServiceConnected();
        long bootAt = 5000L;
        resolver.recordBootstrap(ALIPAY, bootAt);
        for (long delta : new long[] {31_000L, 5L * 60_000L}) {
            long now = bootAt + delta;
            OcrForegroundResolver.Decision d = resolver.resolve(
                    OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                    now,
                    "",
                    "",
                    false);
            check(d.result == OcrForegroundResolver.RESULT_CONFIRMED,
                    "bootstrap beyond old 30s TTL still confirms at " + delta);
            check(d.source == OcrForegroundResolver.SOURCE_BOOTSTRAP, "bootstrap source");
            check(ALIPAY.equals(d.pkg), "bootstrap pkg");
        }
        long expired = bootAt + OcrForegroundResolver.RECENT_EVENT_TTL_MS + 1L;
        check(resolver.recentTrustedPackage(expired).isEmpty(),
                "bootstrap trusted evidence expires after long TTL");
        OcrForegroundResolver.Decision d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                expired,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "expired bootstrap must not confirm");

        // 锁屏 fail-closed：即使窗口/根/事件看似白名单或浮层不活跃，keyguard=true 也 pending。
        resolver.recordWindowEvent(ALIPAY, true, 10_000L);
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                11_000L,
                ALIPAY,
                WECHAT,
                false,
                true);
        check(d.result == OcrForegroundResolver.RESULT_PENDING, "keyguard blocks window");
        check(d.pkg == null, "keyguard does not return package");
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                11_000L,
                "",
                "",
                false,
                true);
        check(d.result == OcrForegroundResolver.RESULT_PENDING, "keyguard blocks event");

        // 系统浮层阻塞时，即使有可信事件也保持 pending。
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                11_000L,
                "",
                "",
                true,
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "system overlay blocks event fallback");

        // 服务重连保留可信证据，只重置 bootstrap/事件诊断；TTL 仍按原时间戳计算。
        resolver.onServiceConnected();
        check(resolver.bootPackage().isEmpty(), "service reset clears bootstrap diagnostics");
        check(ALIPAY.equals(resolver.recentTrustedPackage(12_000L)),
                "service reset keeps trusted evidence");
        d = resolver.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                12_000L,
                "",
                "",
                false,
                false);
        check(d.result == OcrForegroundResolver.RESULT_CONFIRMED
                        && ALIPAY.equals(d.pkg)
                        && d.source == OcrForegroundResolver.SOURCE_EVENT,
                "service reset still confirms retained event evidence");
        OcrForegroundResolver bootstrap = new OcrForegroundResolver();
        bootstrap.onServiceConnected();
        bootstrap.recordBootstrap(ALIPAY, 5000L);
        bootstrap.onServiceConnected();
        check(bootstrap.bootPackage().isEmpty(), "reconnect clears bootstrap diag");
        check(ALIPAY.equals(bootstrap.recentTrustedPackage(6000L)),
                "reconnect keeps bootstrap trust");
        long bootstrapExpired = 5000L + OcrForegroundResolver.RECENT_EVENT_TTL_MS + 1L;
        d = bootstrap.resolve(
                OcrForegroundResolver.WEAK_SIGNAL_MIN_ELAPSED_MS,
                bootstrapExpired,
                "",
                "",
                false);
        check(d.result == OcrForegroundResolver.RESULT_PENDING,
                "reconnect does not refresh bootstrap TTL");
    }

    public static void main(String[] args) {
        whitelistOnlySupportedPackages();
        windowSignalHasTopPriority();
        weakSignalsWaitForSettleAndOverlay();
        rootSignalAndSystemUiHandling();
        eventFallbackRequiresFreshTrustedEvent();
        untrustedEventsAndSystemEvents();
        untrustedWindowEventCannotCreateEvidence();
        systemUiVariantsAndInputMethodKeepTrustedEvidence();
        selfPackageDoesNotUpdateOrClearTrustedEvidence();
        bootstrapAndSupportEventDiagnostics();
        systemDecorRootIsPendingNotUnsupported();
        eventEvidenceLongLivedBeyondOldTtl();
        triggerAndServiceReconnectKeepTrust();
        bootstrapExpiryAndKeyguardFailClosed();
        System.out.println("OcrForegroundResolverTest PASS");
    }
}
