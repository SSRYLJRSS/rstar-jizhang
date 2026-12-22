package com.cxincx.rstar;

import android.content.Context;
import android.content.res.Configuration;
import android.content.res.Resources;
import android.os.Build;
import java.util.Locale;
import java.util.function.Supplier;

/**
 * 面板宿主与原生日志/错误壳共用的外观解析。
 *
 * <p>系统主色读取不能依赖 Activity 的 theme；Service/application context 与主页
 * `dynamicAccentColor` 走同一套资源路径（Android 12+ 的 `system_accent1_500`），
 * 失败或旧系统返回 null，由 Dart 回退自选 seed/默认主题。
 */
public final class PlatformAppearance {
    public static final int API_DYNAMIC_ACCENT = Build.VERSION_CODES.S;
    public static final String LANG_ZH = "zh";
    public static final String LANG_EN = "en";
    public static final String APP_LANGUAGE_SYSTEM = "system";
    public static final String THEME_MODE_SYSTEM = "system";

    private static final String SYSTEM_ACCENT_COLOR_NAME = "system_accent1_500";

    private PlatformAppearance() {}

    /** 与 Dart `normalizeEffectiveLangTag` 同口径：支持 en、en- 前缀、en_ 前缀，其余一律 zh。 */
    public static String normalizeEffectiveLangTag(String raw) {
        String tag = raw == null ? "" : raw.trim().toLowerCase(Locale.ROOT);
        if (LANG_EN.equals(tag) || tag.startsWith("en-") || tag.startsWith("en_")) {
            return LANG_EN;
        }
        return LANG_ZH;
    }

    /**
     * 面板有效语言：显式 zh/en 优先；appLanguage=system 或非法值跟随系统语言，
     * 系统语言缺失时退回 payload 已有的有效 lang。
     */
    public static String effectiveLangFor(String appLanguage, String fallbackLang,
            String systemLanguageTag) {
        String app = appLanguage == null ? "" : appLanguage.trim().toLowerCase(Locale.ROOT);
        if (LANG_ZH.equals(app)) {
            return LANG_ZH;
        }
        if (LANG_EN.equals(app)) {
            return LANG_EN;
        }
        if (systemLanguageTag != null && !systemLanguageTag.trim().isEmpty()) {
            return normalizeEffectiveLangTag(systemLanguageTag);
        }
        return normalizeEffectiveLangTag(fallbackLang);
    }

    /** themeMode=dark/light 固定，其余（含 system/非法值）跟随系统 uiMode。 */
    public static boolean resolveDark(String themeMode, boolean systemDark) {
        String mode = themeMode == null ? "" : themeMode.trim().toLowerCase(Locale.ROOT);
        if ("dark".equals(mode)) {
            return true;
        }
        if ("light".equals(mode)) {
            return false;
        }
        return systemDark;
    }

    /** 纯逻辑入口：便于无 Android 运行时单测，0/异常一律视为不可用。 */
    public static Integer resolveSystemAccentColor(boolean apiSupported,
            Supplier<Integer> loader) {
        if (!apiSupported || loader == null) {
            return null;
        }
        try {
            Integer color = loader.get();
            return color == null || color == 0 ? null : color;
        } catch (RuntimeException | LinkageError ignored) {
            return null;
        }
    }

    /** Service/application context 取系统主色；不读取 Activity theme。 */
    public static Integer systemAccentColor(Context context) {
        if (Build.VERSION.SDK_INT < API_DYNAMIC_ACCENT) {
            return null;
        }
        return resolveSystemAccentColor(true, () -> {
            Integer fromContext = readAccentColor(context == null ? null : context.getResources());
            if (fromContext != null) {
                return fromContext;
            }
            return readAccentColor(Resources.getSystem());
        });
    }

    private static Integer readAccentColor(Resources resources) {
        if (resources == null) {
            return null;
        }
        int id = resources.getIdentifier(SYSTEM_ACCENT_COLOR_NAME, "color", "android");
        if (id == 0) {
            return null;
        }
        // 传 null theme，避免把 Activity/Service 主题当作取色依赖。
        return resources.getColor(id, null);
    }

    public static boolean systemDark(Context context) {
        if (context == null || context.getResources() == null) {
            return false;
        }
        Configuration config = context.getResources().getConfiguration();
        return (config.uiMode & Configuration.UI_MODE_NIGHT_MASK)
                == Configuration.UI_MODE_NIGHT_YES;
    }

    public static float systemFontScale(Context context) {
        if (context == null || context.getResources() == null) {
            return 1f;
        }
        float scale = context.getResources().getConfiguration().fontScale;
        return scale > 0f ? scale : 1f;
    }

    public static String systemLanguageTag() {
        Locale locale = Locale.getDefault();
        if (locale == null) {
            return null;
        }
        String tag = locale.toLanguageTag();
        if (tag == null || tag.isEmpty() || "und".equals(tag)) {
            return locale.getLanguage();
        }
        return tag;
    }

    public static String effectiveLang(Context context, String appLanguage, String fallbackLang) {
        return effectiveLangFor(appLanguage, fallbackLang, systemLanguageTag());
    }

    /** 原生 loading/error 壳的 UI-12 色 token（与 Flutter Tokens/AutoPanelTheme 同值）。 */
    public static final class ShellColors {
        public final boolean dark;
        public final int surface;
        public final int fill;
        public final int textPrimary;
        public final int textSecondary;
        public final int textTertiary;
        public final int accent;
        public final int onAccent;
        public final int accentSoft;
        public final int scrim;

        private ShellColors(boolean dark) {
            this.dark = dark;
            this.surface = dark ? 0xFF191C20 : 0xFFFFFFFF;
            this.fill = dark ? 0xFF22262B : 0xFFF5F5F7;
            this.textPrimary = dark ? 0xFFECEEF1 : 0xFF1D1D1F;
            this.textSecondary = dark ? 0xFFB7BDC5 : 0xFF6E6E73;
            this.textTertiary = dark ? 0xFF9AA1A9 : 0xFF86868B;
            this.accent = dark ? 0xFF7FB5EC : 0xFF2C7AD9;
            this.onAccent = dark ? 0xFF0B1D2E : 0xFFFFFFFF;
            this.accentSoft = argb(41, accent);
            this.scrim = 0x52000000;
        }

        public static ShellColors of(boolean dark) {
            return new ShellColors(dark);
        }

        private static int argb(int alpha, int color) {
            return (alpha << 24)
                    | (color & 0x00FFFFFF);
        }
    }
}
