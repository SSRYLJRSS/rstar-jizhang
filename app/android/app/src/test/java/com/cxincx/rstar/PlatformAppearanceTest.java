package com.cxincx.rstar;

/** 纯 Java 主类测试：直接驱动 PlatformAppearance 的纯解析与色 token。 */
public final class PlatformAppearanceTest {
    private static int checks = 0;

    private PlatformAppearanceTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    private static void eqStr(String actual, String expected, String label) {
        checks += 1;
        if (expected == null ? actual != null : !expected.equals(actual)) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    private static void eq(long actual, long expected, String label) {
        checks += 1;
        if (actual != expected) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    private static void testEffectiveLang() {
        eqStr(PlatformAppearance.normalizeEffectiveLangTag("en"), "en", "en");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag("EN-us"), "en", "en-US");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag(" en_GB "), "en", "en_GB");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag("zh-CN"), "zh", "zh-CN");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag("zh"), "zh", "zh");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag("fr"), "zh", "unsupported fallback zh");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag(""), "zh", "empty");
        eqStr(PlatformAppearance.normalizeEffectiveLangTag(null), "zh", "null");

        eqStr(PlatformAppearance.effectiveLangFor("zh", "en", "en-US"), "zh",
                "explicit zh wins");
        eqStr(PlatformAppearance.effectiveLangFor("en", "zh", "zh-CN"), "en",
                "explicit en wins");
        eqStr(PlatformAppearance.effectiveLangFor("system", "zh", "en-GB"), "en",
                "system follows system en");
        eqStr(PlatformAppearance.effectiveLangFor("system", "en", "zh-Hans"), "zh",
                "system follows system zh");
        eqStr(PlatformAppearance.effectiveLangFor("system", "en", null), "en",
                "system fallback payload lang");
        eqStr(PlatformAppearance.effectiveLangFor("system", "en", " "), "en",
                "blank system fallback payload lang");
        eqStr(PlatformAppearance.effectiveLangFor(null, "en", "fr"), "zh",
                "unknown app language system fallback unsupported -> zh");
    }

    private static void testResolveDark() {
        check(PlatformAppearance.resolveDark("dark", false), "dark overrides light system");
        check(!PlatformAppearance.resolveDark("light", true), "light overrides dark system");
        check(PlatformAppearance.resolveDark("system", true), "system dark");
        check(!PlatformAppearance.resolveDark("system", false), "system light");
        check(PlatformAppearance.resolveDark(null, true), "null follows system");
        check(!PlatformAppearance.resolveDark("bogus", false), "unknown follows system");
    }

    private static void testSystemAccentResolution() {
        check(PlatformAppearance.resolveSystemAccentColor(false,
                () -> 0xFF6750A4) == null, "old api null");
        check(PlatformAppearance.resolveSystemAccentColor(true, null) == null,
                "null loader");
        check(PlatformAppearance.systemAccentColor(null) == null,
                "null context returns null safely");
        Integer color = PlatformAppearance.resolveSystemAccentColor(true,
                () -> 0xFF6750A4);
        check(color != null && color == 0xFF6750A4, "api31 loads color");
        check(PlatformAppearance.resolveSystemAccentColor(true, () -> null) == null,
                "null color");
        check(PlatformAppearance.resolveSystemAccentColor(true, () -> 0) == null,
                "zero color");
        check(PlatformAppearance.resolveSystemAccentColor(true, () -> {
            throw new IllegalStateException("synthetic failure");
        }) == null, "loader exception degrades to null");
        check(PlatformAppearance.resolveSystemAccentColor(true, () -> {
            throw new NoSuchMethodError("synthetic linkage");
        }) == null, "loader linkage error degrades to null");
    }

    private static void testShellColors() {
        PlatformAppearance.ShellColors light = PlatformAppearance.ShellColors.of(false);
        check(!light.dark, "light flag");
        eq(light.surface & 0xFFFFFFFFL, 0xFFFFFFFFL, "light surface");
        eq(light.fill & 0xFFFFFFFFL, 0xFFF5F5F7L, "light fill");
        eq(light.textPrimary & 0xFFFFFFFFL, 0xFF1D1D1FL, "light text primary");
        eq(light.accent & 0xFFFFFFFFL, 0xFF2C7AD9L, "light accent");
        eq(light.onAccent & 0xFFFFFFFFL, 0xFFFFFFFFL, "light on accent");
        eq(light.scrim & 0xFFFFFFFFL, 0x52000000L, "light scrim");
        check((light.accentSoft >>> 24) == 41, "accent soft alpha 16%");
        check((light.accentSoft & 0x00FFFFFF) == (light.accent & 0x00FFFFFF),
                "accent soft keeps accent rgb");

        PlatformAppearance.ShellColors dark = PlatformAppearance.ShellColors.of(true);
        check(dark.dark, "dark flag");
        eq(dark.surface & 0xFFFFFFFFL, 0xFF191C20L, "dark surface");
        eq(dark.fill & 0xFFFFFFFFL, 0xFF22262BL, "dark fill");
        eq(dark.textPrimary & 0xFFFFFFFFL, 0xFFECEEF1L, "dark text primary");
        eq(dark.accent & 0xFFFFFFFFL, 0xFF7FB5ECL, "dark accent");
        eq(dark.onAccent & 0xFFFFFFFFL, 0xFF0B1D2EL, "dark on accent");
        check((dark.accentSoft >>> 24) == 41, "dark accent soft alpha");
    }

    public static void main(String[] args) {
        testEffectiveLang();
        testResolveDark();
        testSystemAccentResolution();
        testShellColors();
        System.out.println("PlatformAppearanceTest OK checks=" + checks);
    }
}
