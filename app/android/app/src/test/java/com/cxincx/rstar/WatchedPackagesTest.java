package com.cxincx.rstar;

import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;

/**
 * {@link WatchedPackages} 纯 JVM 回归（无 Android 运行时/JUnit 依赖）。
 *
 * <p>使用临时目录模拟 {@code filesDir}，通过包内测试桥接替身驱动
 * {@code nativeRefreshWatched}/{@code nativeWatchedVersion} 返回值并写快照。
 *
 * <pre>
 * javac -cp &lt;android.jar&gt; -d out \
 *   app/android/app/src/main/java/com/cxincx/rstar/WatchedPackages.java \
 *   app/android/app/src/test/java/com/cxincx/rstar/WatchedPackagesTest.java
 * java -cp out:&lt;android.jar&gt; com.cxincx.rstar.WatchedPackagesTest
 * </pre>
 */
public final class WatchedPackagesTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static File newTempDir() throws Exception {
        File dir = File.createTempFile("rstar-watched-", "");
        if (!dir.delete() || !dir.mkdirs()) {
            throw new IllegalStateException("cannot create temp dir");
        }
        return dir;
    }

    private static void writeSnapshot(File filesDir, String text) throws Exception {
        File rules = new File(filesDir, "rules");
        if (!rules.isDirectory() && !rules.mkdirs()) {
            throw new IllegalStateException("cannot create rules dir");
        }
        File snapshot = new File(rules, "watched_snapshot.txt");
        try (FileOutputStream out = new FileOutputStream(snapshot)) {
            out.write(text.getBytes(StandardCharsets.UTF_8));
        }
    }

    private static String snapshot(long version, String watch, String notice, String ocr) {
        StringBuilder sb = new StringBuilder();
        sb.append("schema=1\n");
        sb.append("version=").append(version).append('\n');
        if (watch != null && !watch.isEmpty()) {
            for (String value : watch.split(",")) {
                sb.append("watch=").append(value).append('\n');
            }
        }
        if (notice != null && !notice.isEmpty()) {
            for (String value : notice.split(",")) {
                sb.append("notice=").append(value).append('\n');
            }
        }
        if (ocr != null && !ocr.isEmpty()) {
            for (String value : ocr.split(",")) {
                sb.append("ocr=").append(value).append('\n');
            }
        }
        return sb.toString();
    }

    private static final class FakeBridge implements WatchedPackages.NativeBridge {
        long version;
        long refreshReturn;
        int refreshCalls;
        int versionCalls;
        File filesDirForWrite;
        String snapshotText;

        @Override
        public long refreshWatched(String dir) {
            refreshCalls++;
            if (snapshotText != null && filesDirForWrite != null) {
                try {
                    writeSnapshot(filesDirForWrite, snapshotText);
                } catch (Exception e) {
                    throw new RuntimeException(e);
                }
            }
            version = refreshReturn;
            return refreshReturn;
        }

        @Override
        public long watchedVersion() {
            versionCalls++;
            return version;
        }
    }

    private static void testSnapshotParseAndMemoryLookup() throws Exception {
        File dir = newTempDir();
        writeSnapshot(
                dir,
                snapshot(
                        7L,
                        "com.tencent.mm,com.Example.,com.Example.App",
                        "com.tencent.mm,com.sankuai.youxuan",
                        "com.tencent.mm,com.custom.ocr"));
        FakeBridge bridge = new FakeBridge();
        bridge.version = 7L;
        bridge.refreshReturn = 7L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());

        check(bridge.refreshCalls == 1, "ensureLoaded calls nativeRefreshWatched once");
        check(WatchedPackages.cachedVersionForTests() == 7L, "snapshot version cached");

        // exact + prefix + case sensitivity
        check(WatchedPackages.isWatched("com.tencent.mm"), "exact watch");
        check(WatchedPackages.isWatched("com.Example.App"), "exact mixed-case watch");
        check(WatchedPackages.isWatched("com.Example.Other"), "prefix watch");
        check(!WatchedPackages.isWatched("com.example.other"), "case-sensitive watch");
        check(!WatchedPackages.isWatched(""), "empty pkg rejected");
        check(!WatchedPackages.isWatched(null), "null pkg rejected");
        check(WatchedPackages.isNoticeWatched("com.sankuai.youxuan"), "snapshot notice youxuan");
        check(WatchedPackages.isOcrSupported("com.custom.ocr"), "snapshot ocr custom");

        // same version must be pure memory: no extra refresh
        int refreshes = bridge.refreshCalls;
        for (int i = 0; i < 5; i++) {
            check(WatchedPackages.isWatched("com.tencent.mm"), "memory lookup");
        }
        check(bridge.refreshCalls == refreshes, "no refresh when version matches");
        WatchedPackages.resetForTests();
    }

    private static void testUnknownLineIgnored() throws Exception {
        File dir = newTempDir();
        writeSnapshot(
                dir,
                "schema=1\nversion=3\nfuture=ignored\nwatch=com.example.pay\n");
        FakeBridge bridge = new FakeBridge();
        bridge.version = 3L;
        bridge.refreshReturn = 3L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
        check(WatchedPackages.isWatched("com.example.pay"), "unknown line ignored");
        WatchedPackages.resetForTests();
    }

    private static void testCorruptSnapshotsFallbackBuiltin() throws Exception {
        String[] badSnapshots = {
            // missing schema
            "version=7\nwatch=com.tencent.mm\n",
            // wrong schema
            "schema=2\nversion=7\nwatch=com.tencent.mm\n",
            // bad version
            "schema=1\nversion=abc\nwatch=com.tencent.mm\n",
            // version overflow / high bit
            "schema=1\nversion=18446744073709551615\nwatch=com.tencent.mm\n",
            // zero version
            "schema=1\nversion=0\nwatch=com.tencent.mm\n",
            // empty watch value
            "schema=1\nversion=7\nwatch=\n",
            // illegal package spec
            "schema=1\nversion=7\nwatch=com.tencent mm\n",
            // malformed line without '='
            "schema=1\nversion=7\ngarbage\n",
            // CRLF not accepted
            "schema=1\r\nversion=7\r\nwatch=com.tencent.mm\r\n",
            // duplicate schema line
            "schema=1\nschema=1\nversion=7\nwatch=com.tencent.mm\n",
        };
        for (String bad : badSnapshots) {
            File dir = newTempDir();
            writeSnapshot(dir, bad);
            FakeBridge bridge = new FakeBridge();
            bridge.version = 7L;
            bridge.refreshReturn = 7L;
            WatchedPackages.setNativeBridgeForTests(bridge);
            WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
            check(
                    WatchedPackages.cachedVersionForTests() == 0L,
                    "corrupt snapshot not cached: " + bad);
            // fallback builtin watch / notice / ocr
            check(WatchedPackages.isWatched("com.tencent.mm"), "fallback watch wechat");
            check(WatchedPackages.isWatched("com.sankuai.foo"), "fallback watch prefix");
            check(!WatchedPackages.isWatched("com.example.pay"), "fallback rejects custom");
            check(
                    WatchedPackages.isNoticeWatched("com.sankuai.meituan"),
                    "fallback notice meituan");
            check(
                    !WatchedPackages.isNoticeWatched("com.taobao.taobao"),
                    "fallback notice excludes taobao");
            check(
                    !WatchedPackages.isNoticeWatched("com.sankuai.youxuan"),
                    "fallback notice excludes youxuan");
            check(WatchedPackages.isOcrSupported("com.eg.android.AlipayGphone"),
                    "fallback ocr alipay");
            check(!WatchedPackages.isOcrSupported("com.custom.ocr"), "fallback ocr rejects");
            WatchedPackages.resetForTests();
        }
    }

    private static void testMissingSnapshotAndMarker() throws Exception {
        File dir = newTempDir();
        FakeBridge bridge = new FakeBridge();
        bridge.version = 5L;
        bridge.refreshReturn = 5L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
        check(WatchedPackages.cachedVersionForTests() == 0L, "missing snapshot not cached");
        check(WatchedPackages.isOcrSupported("com.tencent.mm"), "missing snapshot fallback ocr");
        WatchedPackages.resetForTests();

        File dir2 = newTempDir();
        writeSnapshot(dir2, snapshot(5L, "com.example.pay", "", ""));
        File rules = new File(dir2, "rules");
        File marker = new File(rules, ".rollback-incomplete");
        try (FileOutputStream out = new FileOutputStream(marker)) {
            out.write("schema=1\n".getBytes(StandardCharsets.UTF_8));
        }
        FakeBridge bridge2 = new FakeBridge();
        bridge2.version = 5L;
        bridge2.refreshReturn = 5L;
        WatchedPackages.setNativeBridgeForTests(bridge2);
        WatchedPackages.ensureLoadedFromDirForTests(dir2.getAbsolutePath());
        check(WatchedPackages.cachedVersionForTests() == 0L, "marker blocks caching");
        check(!WatchedPackages.isWatched("com.example.pay"), "marker fallback rejects custom");
        check(WatchedPackages.isWatched("com.tencent.mm"), "marker fallback builtin");
        WatchedPackages.resetForTests();
    }

    private static void testVersionMismatchAndReload() throws Exception {
        File dir = newTempDir();
        writeSnapshot(dir, snapshot(8L, "com.example.pay", "", ""));
        FakeBridge bridge = new FakeBridge();
        bridge.version = 7L;
        bridge.refreshReturn = 7L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
        check(WatchedPackages.cachedVersionForTests() == 0L, "mismatched version not cached");
        WatchedPackages.resetForTests();

        // guard detects version change, refreshes once, reads new snapshot
        File dir2 = newTempDir();
        writeSnapshot(dir2, snapshot(1L, "com.old.pkg", "", ""));
        FakeBridge bridge2 = new FakeBridge();
        bridge2.version = 1L;
        bridge2.refreshReturn = 1L;
        WatchedPackages.setNativeBridgeForTests(bridge2);
        WatchedPackages.ensureLoadedFromDirForTests(dir2.getAbsolutePath());
        check(WatchedPackages.isWatched("com.old.pkg"), "initial pkg loaded");

        bridge2.filesDirForWrite = dir2;
        bridge2.snapshotText = snapshot(2L, "com.new.pkg", "", "");
        bridge2.version = 2L;
        bridge2.refreshReturn = 2L;
        int refreshesBefore = bridge2.refreshCalls;
        check(WatchedPackages.isWatched("com.new.pkg"), "reloads on version change");
        check(bridge2.refreshCalls == refreshesBefore + 1, "guard refreshes once");
        check(!WatchedPackages.isWatched("com.old.pkg"), "old pkg removed after reload");
        check(WatchedPackages.cachedVersionForTests() == 2L, "new version cached");
        WatchedPackages.resetForTests();
    }

    private static void testInvalidVersionsTriggerDiscardAndFallback() throws Exception {
        File dir = newTempDir();
        writeSnapshot(dir, snapshot(1L, "com.example.pay", "", ""));
        FakeBridge bridge = new FakeBridge();
        bridge.version = 1L;
        bridge.refreshReturn = 1L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
        check(WatchedPackages.isWatched("com.example.pay"), "valid cache first");

        // high-bit invalid version in snapshot + refresh -> fallback, no cache
        File dir2 = newTempDir();
        writeSnapshot(dir2, snapshot(1L, "com.example.pay", "", ""));
        long invalidVersion = Long.MIN_VALUE | 1L;
        FakeBridge bridge2 = new FakeBridge();
        bridge2.version = invalidVersion;
        bridge2.refreshReturn = invalidVersion;
        WatchedPackages.setNativeBridgeForTests(bridge2);
        WatchedPackages.ensureLoadedFromDirForTests(dir2.getAbsolutePath());
        check(WatchedPackages.cachedVersionForTests() == 0L, "high-bit version not cached");
        check(!WatchedPackages.isWatched("com.example.pay"), "high-bit fallback rejects custom");
        check(WatchedPackages.isWatched("com.tencent.mm"), "high-bit fallback builtin");
        WatchedPackages.resetForTests();

        // version 0 -> guard discards cache and refreshes
        File dir3 = newTempDir();
        writeSnapshot(dir3, snapshot(1L, "com.example.pay", "", ""));
        FakeBridge bridge3 = new FakeBridge();
        bridge3.version = 1L;
        bridge3.refreshReturn = 1L;
        WatchedPackages.setNativeBridgeForTests(bridge3);
        WatchedPackages.ensureLoadedFromDirForTests(dir3.getAbsolutePath());
        check(WatchedPackages.isWatched("com.example.pay"), "cache before zero version");
        bridge3.version = 0L;
        bridge3.filesDirForWrite = dir3;
        bridge3.snapshotText = snapshot(3L, "com.after.zero", "", "");
        bridge3.refreshReturn = 3L;
        int refreshesBefore = bridge3.refreshCalls;
        check(WatchedPackages.isWatched("com.after.zero"), "zero version refreshes");
        check(bridge3.refreshCalls == refreshesBefore + 1, "refresh once after zero version");
        WatchedPackages.resetForTests();
    }

    private static void testEnsureLoadedRefreshesBeforeRead() throws Exception {
        File dir = newTempDir();
        FakeBridge bridge = new FakeBridge();
        bridge.filesDirForWrite = dir;
        bridge.snapshotText = snapshot(4L, "com.lazy.pkg", "", "");
        bridge.refreshReturn = 4L;
        bridge.version = 4L;
        WatchedPackages.setNativeBridgeForTests(bridge);
        WatchedPackages.ensureLoadedFromDirForTests(dir.getAbsolutePath());
        check(bridge.refreshCalls == 1, "refresh called");
        check(WatchedPackages.isWatched("com.lazy.pkg"), "snapshot read after refresh");
        WatchedPackages.resetForTests();
    }

    public static void main(String[] args) throws Exception {
        testSnapshotParseAndMemoryLookup();
        testUnknownLineIgnored();
        testCorruptSnapshotsFallbackBuiltin();
        testMissingSnapshotAndMarker();
        testVersionMismatchAndReload();
        testInvalidVersionsTriggerDiscardAndFallback();
        testEnsureLoadedRefreshesBeforeRead();
        System.out.println("WatchedPackagesTest PASS (" + checks + " checks)");
    }
}
