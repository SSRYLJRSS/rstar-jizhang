package com.cxincx.rstar;

/**
 * 无障碍完整树采集的截断原因判定（纯 Java，可 JVM 回归）。
 */
final class DevDumpPolicy {

    static final String REASON_OK = "ok";
    static final String REASON_DEPTH_LIMIT = "depth_limit";
    static final String REASON_NODE_LIMIT = "node_limit";
    static final String REASON_TIME_BUDGET = "time_budget";
    static final String REASON_EMPTY_TREE = "empty_tree";
    static final String REASON_SELF_OR_SYSTEM_UI = "self_or_system_ui";

    private static final String[] ALL_REASONS = {
        REASON_OK,
        REASON_DEPTH_LIMIT,
        REASON_NODE_LIMIT,
        REASON_TIME_BUDGET,
        REASON_EMPTY_TREE,
        REASON_SELF_OR_SYSTEM_UI,
    };

    private DevDumpPolicy() {}

    static boolean isKnownReason(String reason) {
        if (reason == null) {
            return false;
        }
        for (String known : ALL_REASONS) {
            if (known.equals(reason)) {
                return true;
            }
        }
        return false;
    }

    static String[] allReasons() {
        return ALL_REASONS.clone();
    }

    /**
     * 多原因同时出现时按「没树 → 停得太早」优先级收敛，保证 meta.reason 只有一个值。
     */
    static String resolve(
            boolean selfOrSystemUi,
            boolean emptyTree,
            boolean timeBudget,
            boolean nodesTruncated,
            boolean depthLimit) {
        if (selfOrSystemUi) {
            return REASON_SELF_OR_SYSTEM_UI;
        }
        if (emptyTree) {
            return REASON_EMPTY_TREE;
        }
        if (timeBudget) {
            return REASON_TIME_BUDGET;
        }
        if (nodesTruncated) {
            return REASON_NODE_LIMIT;
        }
        if (depthLimit) {
            return REASON_DEPTH_LIMIT;
        }
        return REASON_OK;
    }

    static boolean isTruncated(boolean timeBudget, boolean nodesTruncated, boolean depthLimit) {
        return timeBudget || nodesTruncated || depthLimit;
    }
}
