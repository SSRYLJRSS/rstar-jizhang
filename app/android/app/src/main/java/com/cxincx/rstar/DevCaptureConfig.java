package com.cxincx.rstar;

/**
 * 开发者采样通道的固定参数与入参钳制（纯 Java，可 JVM 回归）。
 *
 * <p>通道默认深度高于线上普通页的 12 层，并覆盖微信红包页的 24 层；越界值一律
 * 钳制而不是报错，方便电脑端用单条 curl 直接调整深度重试。
 */
final class DevCaptureConfig {

    static final int DEFAULT_PORT = 18765;
    static final int PORT_ATTEMPTS = 32;
    static final int SCHEMA = 1;

    static final int DEFAULT_DEPTH = 24;
    static final int MIN_DEPTH = 1;
    static final int MAX_DEPTH = 64;

    static final int DEFAULT_MAX_NODES = 400;
    static final int MIN_NODES = 1;
    static final int MAX_NODES = 800;

    static final long TIME_BUDGET_MS = 800L;
    static final int RING_CAPACITY = 20;

    private DevCaptureConfig() {}

    static int clampDepth(int depth) {
        if (depth < MIN_DEPTH) {
            return MIN_DEPTH;
        }
        if (depth > MAX_DEPTH) {
            return MAX_DEPTH;
        }
        return depth;
    }

    static int parseDepth(String raw) {
        if (raw == null) {
            return DEFAULT_DEPTH;
        }
        String s = raw.trim();
        if (s.isEmpty()) {
            return DEFAULT_DEPTH;
        }
        try {
            return clampDepth(Integer.parseInt(s));
        } catch (NumberFormatException e) {
            return DEFAULT_DEPTH;
        }
    }

    static int clampMaxNodes(int maxNodes) {
        if (maxNodes < MIN_NODES) {
            return MIN_NODES;
        }
        if (maxNodes > MAX_NODES) {
            return MAX_NODES;
        }
        return maxNodes;
    }

    static int parseMaxNodes(String raw) {
        if (raw == null) {
            return DEFAULT_MAX_NODES;
        }
        String s = raw.trim();
        if (s.isEmpty()) {
            return DEFAULT_MAX_NODES;
        }
        try {
            return clampMaxNodes(Integer.parseInt(s));
        } catch (NumberFormatException e) {
            return DEFAULT_MAX_NODES;
        }
    }

    static boolean exceededTimeBudget(long elapsedMs) {
        return elapsedMs >= TIME_BUDGET_MS;
    }
}
