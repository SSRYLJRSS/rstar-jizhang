package com.cxincx.rstar;

/** DevNoticeFilter 纯 JVM 回归：自身/ongoing/group summary 排除。 */
public final class DevNoticeFilterTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    public static void main(String[] args) {
        check(
                DevNoticeFilter.shouldCapture("com.self", "com.bank", false, false),
                "normal third-party notification captured");
        check(
                !DevNoticeFilter.shouldCapture("com.self", "com.self", false, false),
                "self notification excluded");
        check(
                !DevNoticeFilter.shouldCapture("com.self", "com.bank", true, false),
                "ongoing notification excluded");
        check(
                !DevNoticeFilter.shouldCapture("com.self", "com.bank", false, true),
                "group summary excluded");
        check(
                !DevNoticeFilter.shouldCapture("com.self", "com.bank", true, true),
                "ongoing group summary excluded");
        check(
                !DevNoticeFilter.shouldCapture("com.self", null, false, false),
                "null package excluded");
        check(
                !DevNoticeFilter.shouldCapture("com.self", "", false, false),
                "empty package excluded");
        System.out.println("DevNoticeFilterTest PASS (" + checks + " checks)");
    }
}
