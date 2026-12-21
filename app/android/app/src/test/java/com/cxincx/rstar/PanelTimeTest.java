package com.cxincx.rstar;

import java.time.Instant;
import java.util.TimeZone;

/** 纯 Java 主类测试：手动 javac/java 运行，不依赖 Android/JUnit。 */
public final class PanelTimeTest {
    private static int checks = 0;

    private PanelTimeTest() {}

    private static void eq(String actual, String expected, String label) {
        checks += 1;
        if (!expected.equals(actual)) {
            throw new AssertionError(label + ": expected <" + expected + "> got <" + actual + ">");
        }
    }

    private static void eq(long actual, long expected, String label) {
        checks += 1;
        if (actual != expected) {
            throw new AssertionError(label + ": expected " + expected + " got " + actual);
        }
    }

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    public static void main(String[] args) {
        TimeZone shanghai = TimeZone.getTimeZone("Asia/Shanghai");
        TimeZone newYork = TimeZone.getTimeZone("America/New_York");
        TimeZone utc = TimeZone.getTimeZone("UTC");

        long fixed = Instant.parse("2026-06-15T12:34:56.789Z").toEpochMilli();
        eq(PanelTime.formatDateTime(fixed, shanghai), "2026-06-15 20:34", "shanghai format");
        eq(PanelTime.localDate(fixed, shanghai), "2026-06-15", "shanghai localDate");

        // DST 固定时区 + 已知 epoch（非不存在的本地时刻）：跨过 2026-03-08 春季跳变。
        long beforeDst = Instant.parse("2026-03-08T06:30:00Z").toEpochMilli();
        long afterDst = Instant.parse("2026-03-08T07:30:00Z").toEpochMilli();
        eq(PanelTime.formatDateTime(beforeDst, newYork), "2026-03-08 01:30", "ny est");
        eq(PanelTime.formatDateTime(afterDst, newYork), "2026-03-08 03:30", "ny edt");
        eq(PanelTime.localDate(beforeDst, newYork), "2026-03-08", "ny date est");
        eq(PanelTime.localDate(afterDst, newYork), "2026-03-08", "ny date edt");

        // 本地日历跨 UTC 日期边界。
        long shanghaiNewYear = Instant.parse("2025-12-31T16:30:00Z").toEpochMilli();
        eq(PanelTime.localDate(shanghaiNewYear, shanghai), "2026-01-01", "shanghai new year");
        long nyNewYearEve = Instant.parse("2026-01-01T04:30:00Z").toEpochMilli();
        eq(PanelTime.localDate(nyNewYearEve, newYork), "2025-12-31", "ny new year eve");
        eq(PanelTime.localDate(nyNewYearEve, utc), "2026-01-01", "utc new year");

        // 严格日历校验：闰年/平年/大小月/格式。
        check(PanelTime.isValidLocalDate("2024-02-29"), "leap day valid");
        check(PanelTime.isValidLocalDate("2000-02-29"), "400-year leap valid");
        check(!PanelTime.isValidLocalDate("2023-02-29"), "non-leap day invalid");
        check(!PanelTime.isValidLocalDate("1900-02-29"), "100-year non-leap invalid");
        check(!PanelTime.isValidLocalDate("2024-02-30"), "feb 30 invalid");
        check(!PanelTime.isValidLocalDate("2024-04-31"), "apr 31 invalid");
        check(!PanelTime.isValidLocalDate("2024-13-01"), "month 13 invalid");
        check(!PanelTime.isValidLocalDate("2024-00-10"), "month 0 invalid");
        check(!PanelTime.isValidLocalDate("2024-01-00"), "day 0 invalid");
        check(!PanelTime.isValidLocalDate("2024-1-01"), "bad format invalid");
        check(!PanelTime.isValidLocalDate("2024-01-01x"), "trailing char invalid");
        check(!PanelTime.isValidLocalDate("0000-01-01"), "year zero invalid");
        check(!PanelTime.isValidLocalDate(""), "empty invalid");
        check(!PanelTime.isValidLocalDate(null), "null invalid");
        eq(
                PanelTime.parseLocalDate("2024-02-29", utc),
                Instant.parse("2024-02-29T00:00:00Z").toEpochMilli(),
                "parse leap");
        boolean threw = false;
        try {
            PanelTime.parseLocalDate("2023-02-29", utc);
        } catch (IllegalArgumentException expected) {
            threw = true;
        }
        check(threw, "parse invalid throws");

        // 语言归一：空→zh、zh*→zh、其它→en。
        eq(PanelTime.normalizeLang(null), "zh", "lang null");
        eq(PanelTime.normalizeLang(""), "zh", "lang empty");
        eq(PanelTime.normalizeLang("   "), "zh", "lang blank");
        eq(PanelTime.normalizeLang("zh"), "zh", "lang zh");
        eq(PanelTime.normalizeLang("zh-CN"), "zh", "lang zh-CN");
        eq(PanelTime.normalizeLang("ZH-tw"), "zh", "lang ZH-tw");
        eq(PanelTime.normalizeLang("en"), "en", "lang en");
        eq(PanelTime.normalizeLang("en-US"), "en", "lang en-US");
        eq(PanelTime.normalizeLang("fr"), "en", "lang unknown");

        System.out.println("PanelTimeTest: PASS (" + checks + " checks)");
    }
}
