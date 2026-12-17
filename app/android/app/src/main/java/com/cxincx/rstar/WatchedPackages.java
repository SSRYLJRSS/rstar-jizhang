package com.cxincx.rstar;

import android.content.Context;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.Set;

/**
 * 自动记账动态白名单的 Java 只读视图（ADR-0082）。
 *
 * <p>唯一事实源是 Rust 写入的版本化快照 {@code filesDir/rules/watched_snapshot.txt}；
 * 本类绝不解析订阅 JSON 或覆盖 INI，只读取 {@code schema=1} / {@code version=} /
 * {@code watch=} / {@code notice=} / {@code ocr=} 行并按 version 判断缓存是否失效。
 * 版本变化、失效高位（最高位置 1）、0、快照缺失/损坏或存在待救援标记时强制丢弃
 * 内存缓存并重读一次；仍失败则按集合分别回退内置集合，绝不放行订阅包，也不缓存
 * 失败结果，下一次守卫继续重试。
 *
 * <p>匹配规则与 Rust 一致：先精确包名，再无最长前缀 spec（以 {@code .} 结尾），
 * 大小写敏感。所有入口方法线程安全。
 */
final class WatchedPackages {

    private static final Object LOCK = new Object();

    private static final String SNAPSHOT_REL_PATH = "rules/watched_snapshot.txt";
    private static final String RESCUE_MARKER_REL_PATH = "rules/.rollback-incomplete";
    private static final long MAX_SNAPSHOT_BYTES = 1024L * 1024L;

    /**
     * 逐集合失败回退（与 Rust catalog 内置集合一致）：watch 为活跃采集包，
     * notice 不含淘宝与 com.sankuai.youxuan，ocr 仅微信/支付宝。
     */
    private static final Set<String> BUILTIN_WATCH =
            unmodifiableSet(
                    "com.eg.android.AlipayGphone",
                    "com.tencent.mm",
                    "com.jingdong.app.mall",
                    "com.jd.jrapp",
                    "com.jd.waimai",
                    "com.taobao.taobao",
                    "com.tmall.wireless",
                    "com.sankuai.",
                    "com.dianping.v1");

    private static final Set<String> BUILTIN_NOTICE =
            unmodifiableSet(
                    "com.tencent.mm",
                    "com.eg.android.AlipayGphone",
                    "com.jingdong.app.mall",
                    "com.jd.jrapp",
                    "com.jd.waimai",
                    "com.sankuai.meituan",
                    "com.sankuai.meituan.takeoutnew",
                    "com.dianping.v1");

    private static final Set<String> BUILTIN_OCR =
            unmodifiableSet("com.tencent.mm", "com.eg.android.AlipayGphone");

    private static long cachedVersion = 0L;
    private static boolean cacheValid = false;
    private static Set<String> watchSet = Collections.emptySet();
    private static Set<String> noticeSet = Collections.emptySet();
    private static Set<String> ocrSet = Collections.emptySet();
    /** 最近一次 ensureLoaded 的 filesDir；守卫需要重读时复用。 */
    private static String filesDir = null;

    /** 测试注入点：为空时调用真实 JNI。 */
    private static volatile NativeBridge testBridge = null;

    private static volatile boolean nativeLibReady = false;
    private static volatile boolean nativeLoadAttempted = false;

    private WatchedPackages() {}

    /** 测试用原生桥接替身。 */
    interface NativeBridge {
        long refreshWatched(String dir);

        long watchedVersion();
    }

    /**
     * 服务/监听/OCR 入口调用：取得 filesDir 后调用 {@code nativeRefreshWatched}
     * 并读取、校验、缓存快照；失败时不缓存任何值（守卫逐集合回退内置）。
     */
    static void ensureLoaded(Context context) {
        String dir;
        if (context == null) {
            dir = null;
        } else {
            try {
                File files = context.getFilesDir();
                dir = files == null ? null : files.getAbsolutePath();
            } catch (Throwable ignored) {
                dir = null;
            }
        }
        synchronized (LOCK) {
            filesDir = dir;
            clearCacheLocked();
            if (dir == null || dir.isEmpty()) {
                return;
            }
            if (!refreshAndLoadLocked(dir)) {
                clearCacheLocked();
            }
        }
    }

    /** 精确包名或最长前缀 spec 是否匹配 watch 集合。 */
    static boolean isWatched(String pkg) {
        return contains(Collection.WATCH, pkg);
    }

    /** 精确包名或最长前缀 spec 是否匹配 notice 集合（仅这些包可读通知标题/正文）。 */
    static boolean isNoticeWatched(String pkg) {
        return contains(Collection.NOTICE, pkg);
    }

    /** 精确包名或最长前缀 spec 是否匹配 ocr 集合（OCR 前台确认白名单）。 */
    static boolean isOcrSupported(String pkg) {
        return contains(Collection.OCR, pkg);
    }

    private enum Collection {
        WATCH,
        NOTICE,
        OCR
    }

    private static boolean contains(Collection collection, String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        synchronized (LOCK) {
            if (!ensureFreshLocked()) {
                return matches(pkg, fallbackSet(collection));
            }
            return matches(pkg, currentSet(collection));
        }
    }

    private static boolean ensureFreshLocked() {
        long nativeVersion = callWatchedVersion();
        if (cacheValid && isValidVersion(nativeVersion) && nativeVersion == cachedVersion) {
            return true;
        }
        clearCacheLocked();
        String dir = filesDir;
        if (dir == null || dir.isEmpty()) {
            return false;
        }
        if (!refreshAndLoadLocked(dir)) {
            clearCacheLocked();
            return false;
        }
        return true;
    }

    private static boolean refreshAndLoadLocked(String dir) {
        long refreshedVersion = callRefreshWatched(dir);
        if (!isValidVersion(refreshedVersion)) {
            return false;
        }
        if (rescueMarkerExists(dir)) {
            return false;
        }
        Snapshot snapshot = readSnapshot(dir);
        if (snapshot == null || snapshot.version != refreshedVersion) {
            return false;
        }
        cacheValid = true;
        cachedVersion = refreshedVersion;
        watchSet = snapshot.watch;
        noticeSet = snapshot.notice;
        ocrSet = snapshot.ocr;
        return true;
    }

    private static boolean isValidVersion(long version) {
        // 正常有效 version 从 1 起且最高位为 0；最高位置 1 为失效值（Long 下为负）。
        return version > 0L;
    }

    private static boolean rescueMarkerExists(String dir) {
        try {
            return new File(dir, RESCUE_MARKER_REL_PATH).exists();
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static void clearCacheLocked() {
        cacheValid = false;
        cachedVersion = 0L;
        watchSet = Collections.emptySet();
        noticeSet = Collections.emptySet();
        ocrSet = Collections.emptySet();
    }

    private static Set<String> fallbackSet(Collection collection) {
        switch (collection) {
            case NOTICE:
                return BUILTIN_NOTICE;
            case OCR:
                return BUILTIN_OCR;
            case WATCH:
            default:
                return BUILTIN_WATCH;
        }
    }

    private static Set<String> currentSet(Collection collection) {
        switch (collection) {
            case NOTICE:
                return noticeSet;
            case OCR:
                return ocrSet;
            case WATCH:
            default:
                return watchSet;
        }
    }

    /**
     * 先精确包名命中，再在剩余前缀 spec（以 {@code .} 结尾）中取最长前缀；
     * 大小写敏感，不做任何折叠。
     */
    private static boolean matches(String pkg, Set<String> patterns) {
        if (patterns.contains(pkg)) {
            return true;
        }
        int bestLen = -1;
        for (String spec : patterns) {
            if (spec != null
                    && spec.endsWith(".")
                    && pkg.startsWith(spec)
                    && spec.length() > bestLen) {
                bestLen = spec.length();
            }
        }
        return bestLen >= 0;
    }

    private static Snapshot readSnapshot(String dir) {
        File file = new File(dir, SNAPSHOT_REL_PATH);
        if (!file.isFile()) {
            return null;
        }
        byte[] bytes;
        try {
            long declaredLength = file.length();
            if (declaredLength < 0L || declaredLength > MAX_SNAPSHOT_BYTES) {
                return null;
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream((int) declaredLength);
            FileInputStream in = new FileInputStream(file);
            try {
                byte[] buffer = new byte[8192];
                int total = 0;
                while (true) {
                    int read = in.read(buffer);
                    if (read < 0) {
                        break;
                    }
                    total += read;
                    if (total > MAX_SNAPSHOT_BYTES) {
                        return null;
                    }
                    out.write(buffer, 0, read);
                }
            } finally {
                in.close();
            }
            bytes = out.toByteArray();
        } catch (Exception ignored) {
            return null;
        }
        String text;
        try {
            CharsetDecoder decoder =
                    StandardCharsets.UTF_8
                            .newDecoder()
                            .onMalformedInput(CodingErrorAction.REPORT)
                            .onUnmappableCharacter(CodingErrorAction.REPORT);
            text = decoder.decode(ByteBuffer.wrap(bytes)).toString();
        } catch (CharacterCodingException ignored) {
            return null;
        }
        return parseSnapshotText(text);
    }

    /**
     * 严格按行解析快照：必含唯一 {@code schema=1} 与唯一 {@code version=<u64>}；
     * 未知键行忽略，已知键行格式/取值非法即整文件作废（不部分信任）。
     */
    private static Snapshot parseSnapshotText(String text) {
        if (text == null || text.indexOf('\r') >= 0) {
            return null;
        }
        boolean schemaSeen = false;
        boolean versionSeen = false;
        long version = 0L;
        Set<String> watch = new LinkedHashSet<>();
        Set<String> notice = new LinkedHashSet<>();
        Set<String> ocr = new LinkedHashSet<>();
        String[] lines = text.split("\n", -1);
        int lineCount = lines.length;
        if (lineCount > 0 && lines[lineCount - 1].isEmpty()) {
            lineCount--;
        }
        for (int i = 0; i < lineCount; i++) {
            String line = lines[i];
            if (line.isEmpty()) {
                continue;
            }
            int eq = line.indexOf('=');
            if (eq <= 0) {
                return null;
            }
            String key = line.substring(0, eq);
            String value = line.substring(eq + 1);
            if ("schema".equals(key)) {
                if (schemaSeen || !"1".equals(value)) {
                    return null;
                }
                schemaSeen = true;
            } else if ("version".equals(key)) {
                long parsed = parseVersion(value);
                if (versionSeen || parsed <= 0L) {
                    return null;
                }
                version = parsed;
                versionSeen = true;
            } else if ("watch".equals(key)) {
                if (!isValidPkgSpec(value)) {
                    return null;
                }
                watch.add(value);
            } else if ("notice".equals(key)) {
                if (!isValidPkgSpec(value)) {
                    return null;
                }
                notice.add(value);
            } else if ("ocr".equals(key)) {
                if (!isValidPkgSpec(value)) {
                    return null;
                }
                ocr.add(value);
            }
            // 其它键视为未知行忽略。
        }
        if (!schemaSeen || !versionSeen) {
            return null;
        }
        return new Snapshot(version, watch, notice, ocr);
    }

    private static long parseVersion(String value) {
        if (value == null || value.isEmpty()) {
            return -1L;
        }
        long result = 0L;
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c < '0' || c > '9') {
                return -1L;
            }
            int digit = c - '0';
            if (result > (Long.MAX_VALUE - digit) / 10L) {
                // 超出正常有效 version 范围（最高位必须为 0）。
                return -1L;
            }
            result = result * 10L + digit;
        }
        return result;
    }

    private static boolean isValidPkgSpec(String value) {
        if (value == null || value.isEmpty() || value.length() > 128) {
            return false;
        }
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            boolean ok =
                    (c >= 'a' && c <= 'z')
                            || (c >= 'A' && c <= 'Z')
                            || (c >= '0' && c <= '9')
                            || c == '.'
                            || c == '_'
                            || c == '-';
            if (!ok) {
                return false;
            }
        }
        if (value.charAt(0) == '.' || value.contains("..")) {
            return false;
        }
        if (value.endsWith(".") && value.length() <= 1) {
            return false;
        }
        return true;
    }

    private static Set<String> unmodifiableSet(String... values) {
        return Collections.unmodifiableSet(
                new LinkedHashSet<>(Arrays.asList(values)));
    }

    private static long callRefreshWatched(String dir) {
        NativeBridge bridge = testBridge;
        if (bridge != null) {
            try {
                return bridge.refreshWatched(dir);
            } catch (Throwable ignored) {
                return 0L;
            }
        }
        if (!ensureNativeLoaded()) {
            return 0L;
        }
        try {
            return nativeRefreshWatched(dir);
        } catch (Throwable ignored) {
            return 0L;
        }
    }

    private static long callWatchedVersion() {
        NativeBridge bridge = testBridge;
        if (bridge != null) {
            try {
                return bridge.watchedVersion();
            } catch (Throwable ignored) {
                return 0L;
            }
        }
        if (!ensureNativeLoaded()) {
            return 0L;
        }
        try {
            return nativeWatchedVersion();
        } catch (Throwable ignored) {
            return 0L;
        }
    }

    private static boolean ensureNativeLoaded() {
        if (nativeLibReady) {
            return true;
        }
        synchronized (WatchedPackages.class) {
            if (nativeLibReady) {
                return true;
            }
            if (nativeLoadAttempted) {
                return false;
            }
            nativeLoadAttempted = true;
            try {
                System.loadLibrary("rstar_bridge");
                nativeLibReady = true;
            } catch (Throwable ignored) {
                nativeLibReady = false;
            }
            return nativeLibReady;
        }
    }

    // ----- 测试辅助（包内可见；生产路径不使用） -----

    static void ensureLoadedFromDirForTests(String dir) {
        synchronized (LOCK) {
            filesDir = dir;
            clearCacheLocked();
            if (dir == null || dir.isEmpty()) {
                return;
            }
            if (!refreshAndLoadLocked(dir)) {
                clearCacheLocked();
            }
        }
    }

    static void setNativeBridgeForTests(NativeBridge bridge) {
        synchronized (LOCK) {
            clearCacheLocked();
            filesDir = null;
            testBridge = bridge;
        }
    }

    static void resetForTests() {
        synchronized (LOCK) {
            clearCacheLocked();
            filesDir = null;
            testBridge = null;
        }
    }

    static long cachedVersionForTests() {
        synchronized (LOCK) {
            return cacheValid ? cachedVersion : 0L;
        }
    }

    private static native long nativeRefreshWatched(String filesDir);

    private static native long nativeWatchedVersion();

    private static final class Snapshot {
        final long version;
        final Set<String> watch;
        final Set<String> notice;
        final Set<String> ocr;

        Snapshot(long version, Set<String> watch, Set<String> notice, Set<String> ocr) {
            this.version = version;
            this.watch = Collections.unmodifiableSet(watch);
            this.notice = Collections.unmodifiableSet(notice);
            this.ocr = Collections.unmodifiableSet(ocr);
        }
    }
}
