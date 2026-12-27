package com.cxincx.rstar;

import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * 应用版本查询缓存（ADR-0084，纯 Java 无 Android 依赖）。
 *
 * <p>单锁保护所有读写/淘汰/失效；probe 必须在锁外调用。probe 前记录全局
 * generation，返回后若 generation 已变则丢弃不缓存（避免失效后的在途结果
 * 回写陈旧值）。成功 TTL 5000ms、失败/未知 TTL 2000ms，accessOrder LRU 上限 64。
 */
public final class AppVersionCache {

    /** 时间源（毫秒；测试注入）。 */
    public interface Clock {
        long nowMs();
    }

    /** 版本探测（锁外调用；测试注入）。 */
    public interface Probe {
        ProbeResult probe(String pkg);
    }

    /** probe 结果：known=false 表示未知/失败（短 TTL）。 */
    public static final class ProbeResult {
        public final String versionName;
        public final long versionCode;
        public final boolean known;

        private ProbeResult(String versionName, long versionCode, boolean known) {
            this.versionName = versionName == null ? "" : versionName;
            this.versionCode = versionCode;
            this.known = known;
        }

        public static ProbeResult success(String versionName, long versionCode) {
            return new ProbeResult(versionName, versionCode, true);
        }

        public static ProbeResult unknown() {
            return new ProbeResult("", -1L, false);
        }
    }

    /** 对外返回值：unknown=true 时 versionName 为空、versionCode 为 -1。 */
    public static final class Version {
        public final String versionName;
        public final long versionCode;
        public final boolean unknown;

        private Version(String versionName, long versionCode, boolean unknown) {
            this.versionName = versionName;
            this.versionCode = versionCode;
            this.unknown = unknown;
        }
    }

    private static final class CacheEntry {
        final String versionName;
        final long versionCode;
        final boolean unknown;
        final long storedAtMs;

        CacheEntry(String versionName, long versionCode, boolean unknown, long storedAtMs) {
            this.versionName = versionName;
            this.versionCode = versionCode;
            this.unknown = unknown;
            this.storedAtMs = storedAtMs;
        }

        Version toVersion() {
            return new Version(versionName, versionCode, unknown);
        }
    }

    private static final int MAX_ENTRIES = 64;
    private static final long SUCCESS_TTL_MS = 5000L;
    private static final long FAILURE_TTL_MS = 2000L;

    private final Object lock = new Object();
    private final LinkedHashMap<String, CacheEntry> entries =
            new LinkedHashMap<>(16, 0.75f, true);
    private final Clock clock;
    private final Probe probe;
    private long generation;

    public AppVersionCache(Clock clock, Probe probe) {
        if (clock == null || probe == null) {
            throw new NullPointerException("clock/probe");
        }
        this.clock = clock;
        this.probe = probe;
    }

    /** 查询：命中 TTL 内返回；过期/缺失时锁外 probe，按 generation 决定是否缓存。 */
    public Version lookup(String pkg) {
        final String key = pkg == null ? "" : pkg;
        final long now = clock.nowMs();
        final long observedGeneration;
        synchronized (lock) {
            CacheEntry hit = entries.get(key);
            if (hit != null) {
                long ttl = hit.unknown ? FAILURE_TTL_MS : SUCCESS_TTL_MS;
                if (now - hit.storedAtMs < ttl) {
                    return hit.toVersion();
                }
                entries.remove(key);
            }
            observedGeneration = generation;
        }
        ProbeResult result;
        try {
            result = probe.probe(key);
        } catch (Throwable ignored) {
            result = ProbeResult.unknown();
        }
        if (result == null) {
            result = ProbeResult.unknown();
        }
        final long storedAt = clock.nowMs();
        final CacheEntry entry =
                new CacheEntry(
                        result.versionName,
                        result.versionCode,
                        !result.known,
                        storedAt);
        synchronized (lock) {
            if (generation == observedGeneration) {
                entries.put(key, entry);
                Iterator<Map.Entry<String, CacheEntry>> iterator =
                        entries.entrySet().iterator();
                while (entries.size() > MAX_ENTRIES && iterator.hasNext()) {
                    iterator.next();
                    iterator.remove();
                }
            }
        }
        return entry.toVersion();
    }

    /** 清空全部缓存并推进 generation（作废所有在途 probe）。 */
    public void invalidateAll() {
        synchronized (lock) {
            generation++;
            entries.clear();
        }
    }

    /** 移除指定包并推进 generation（在途旧 probe 全部作废，不回写）。 */
    public void invalidatePackage(String pkg) {
        final String key = pkg == null ? "" : pkg;
        synchronized (lock) {
            generation++;
            entries.remove(key);
        }
    }

    /** 当前缓存条目数（测试/诊断）。 */
    public int size() {
        synchronized (lock) {
            return entries.size();
        }
    }
}
