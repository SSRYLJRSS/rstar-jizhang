package com.cxincx.rstar;

import java.text.ParsePosition;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;

/**
 * 悬浮窗时间显示/本地日期/语言归一的纯 Java 工具（minSdk 24 兼容）。
 *
 * <p>所有时间格式都显式接收调用方快照的 {@link TimeZone}，避免显示、快速记账的
 * 汇率日期与保存路径在时区切换时各自取到不同默认时区。日期解析使用非宽松
 * {@link SimpleDateFormat} 并 round-trip 校验，拒绝月末/闰年/非法字符。
 */
public final class PanelTime {
    private PanelTime() {}

    /** 本地时间 `yyyy-MM-dd HH:mm`。 */
    public static String formatDateTime(long epochMs, TimeZone zone) {
        return formatStrict(epochMs, zone, "yyyy-MM-dd HH:mm");
    }

    /** 本地日历日 `yyyy-MM-dd`。 */
    public static String localDate(long epochMs, TimeZone zone) {
        return formatStrict(epochMs, zone, "yyyy-MM-dd");
    }

    /** 校验并解析严格的本地日期 `YYYY-MM-DD` 为当日 00:00 的 epoch 毫秒。 */
    public static long parseLocalDate(String value, TimeZone zone) {
        if (value == null) {
            throw new IllegalArgumentException("local date is null");
        }
        if (zone == null) {
            throw new IllegalArgumentException("time zone is null");
        }
        return parseStrict(value, zone, "yyyy-MM-dd").getTime();
    }

    /** 严格校验 `YYYY-MM-DD` 是否为合法公历日（含闰年/大小月/月末）。 */
    public static boolean isValidLocalDate(String value) {
        if (value == null) {
            return false;
        }
        try {
            parseLocalDate(value, TimeZone.getTimeZone("UTC"));
            return true;
        } catch (IllegalArgumentException error) {
            return false;
        }
    }

    /**
     * 语言归一：null/空串（trim 后）→ zh，小写以 zh 开头 → zh，其它（含 en* 与未知）→ en。
     * 与 Dart `normalizeLang` 及 `RstarStrings.fromTag` 的规则保持同源。
     */
    public static String normalizeLang(String lang) {
        if (lang == null) {
            return "zh";
        }
        String trimmed = lang.trim();
        if (trimmed.isEmpty()) {
            return "zh";
        }
        return trimmed.toLowerCase(Locale.ROOT).startsWith("zh") ? "zh" : "en";
    }

    private static String formatStrict(long epochMs, TimeZone zone, String pattern) {
        if (zone == null) {
            throw new IllegalArgumentException("time zone is null");
        }
        SimpleDateFormat formatter = new SimpleDateFormat(pattern, Locale.US);
        formatter.setLenient(false);
        formatter.setTimeZone(zone);
        String formatted = formatter.format(new Date(epochMs));
        // 输出再解析一次：防止时区/日历实现异常时把非法日期写进展示与 JNI。
        parseStrict(formatted, zone, pattern);
        return formatted;
    }

    private static Date parseStrict(String value, TimeZone zone, String pattern) {
        SimpleDateFormat formatter = new SimpleDateFormat(pattern, Locale.US);
        formatter.setLenient(false);
        formatter.setTimeZone(zone);
        ParsePosition position = new ParsePosition(0);
        Date parsed = formatter.parse(value, position);
        if (parsed == null || position.getIndex() != value.length()) {
            throw new IllegalArgumentException("invalid local date: " + value);
        }
        if (!formatter.format(parsed).equals(value)) {
            throw new IllegalArgumentException("invalid local date: " + value);
        }
        return parsed;
    }
}
