package com.cxincx.rstar;

/** DevDumpPolicy 纯 JVM 回归：reason 枚举与多原因优先级。 */
public final class DevDumpPolicyTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void reasonEnumIsClosed() {
        String[] expected = {
            "ok",
            "depth_limit",
            "node_limit",
            "time_budget",
            "empty_tree",
            "self_or_system_ui",
        };
        String[] actual = DevDumpPolicy.allReasons();
        check(actual.length == expected.length, "reason enum size");
        for (int i = 0; i < expected.length; i++) {
            check(expected[i].equals(actual[i]), "reason value " + expected[i]);
            check(DevDumpPolicy.isKnownReason(expected[i]), "known reason " + expected[i]);
        }
        check(!DevDumpPolicy.isKnownReason("unknown"), "unknown reason rejected");
        check(!DevDumpPolicy.isKnownReason(null), "null reason rejected");
    }

    private static void resolvePriority() {
        check(
                "self_or_system_ui"
                        .equals(
                                DevDumpPolicy.resolve(
                                        true, true, true, true, true)),
                "self/system ui outranks everything");
        check(
                "empty_tree".equals(DevDumpPolicy.resolve(false, true, true, true, true)),
                "empty tree outranks truncation");
        check(
                "time_budget".equals(DevDumpPolicy.resolve(false, false, true, true, true)),
                "time budget outranks node/depth limits");
        check(
                "node_limit".equals(DevDumpPolicy.resolve(false, false, false, true, true)),
                "node limit outranks depth limit");
        check(
                "depth_limit".equals(DevDumpPolicy.resolve(false, false, false, false, true)),
                "depth limit alone");
        check(
                "ok".equals(DevDumpPolicy.resolve(false, false, false, false, false)),
                "ok when nothing truncated");
    }

    private static void truncatedFlag() {
        check(!DevDumpPolicy.isTruncated(false, false, false), "no truncation");
        check(DevDumpPolicy.isTruncated(true, false, false), "time budget truncates");
        check(DevDumpPolicy.isTruncated(false, true, false), "node limit truncates");
        check(DevDumpPolicy.isTruncated(false, false, true), "depth limit truncates");
    }

    public static void main(String[] args) {
        reasonEnumIsClosed();
        resolvePriority();
        truncatedFlag();
        System.out.println("DevDumpPolicyTest PASS (" + checks + " checks)");
    }
}
