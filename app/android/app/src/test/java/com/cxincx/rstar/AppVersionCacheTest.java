package com.cxincx.rstar;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * {@link AppVersionCache} 纯 JVM 回归（无 Android 运行时/JUnit 依赖）。
 *
 * <pre>
 * javac -d out AppVersionCache.java AppVersionCacheTest.java
 * java -cp out com.cxincx.rstar.AppVersionCacheTest
 * </pre>
 */
public final class AppVersionCacheTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static final class FakeClock implements AppVersionCache.Clock {
        final AtomicLong now = new AtomicLong(0L);

        @Override
        public long nowMs() {
            return now.get();
        }
    }

    private static final class CountingProbe implements AppVersionCache.Probe {
        final AtomicInteger calls = new AtomicInteger();
        final AtomicInteger perPkg = new AtomicInteger();
        volatile long code = 42L;
        volatile boolean unknown = false;
        volatile RuntimeException error;

        @Override
        public AppVersionCache.ProbeResult probe(String pkg) {
            calls.incrementAndGet();
            perPkg.incrementAndGet();
            if (error != null) {
                throw error;
            }
            if (unknown) {
                return AppVersionCache.ProbeResult.unknown();
            }
            return AppVersionCache.ProbeResult.success("1.2.3." + pkg, code);
        }
    }

    private static void testSuccessTtlBoundary() {
        FakeClock clock = new FakeClock();
        CountingProbe probe = new CountingProbe();
        AppVersionCache cache = new AppVersionCache(clock, probe);

        AppVersionCache.Version first = cache.lookup("pkg.one");
        check(probe.calls.get() == 1, "first lookup probes");
        check(!first.unknown, "first lookup known");
        check("1.2.3.pkg.one".equals(first.versionName), "versionName from probe");
        check(first.versionCode == 42L, "versionCode from probe");

        clock.now.set(4999L);
        AppVersionCache.Version hit = cache.lookup("pkg.one");
        check(probe.calls.get() == 1, "4999ms still cached");
        check("1.2.3.pkg.one".equals(hit.versionName), "cached value returned");

        clock.now.set(5000L);
        AppVersionCache.Version refreshed = cache.lookup("pkg.one");
        check(probe.calls.get() == 2, "5000ms expired -> probe");
        check(!refreshed.unknown, "refreshed known");
    }

    private static void testFailureTtlBoundary() {
        FakeClock clock = new FakeClock();
        CountingProbe probe = new CountingProbe();
        probe.unknown = true;
        AppVersionCache cache = new AppVersionCache(clock, probe);

        AppVersionCache.Version first = cache.lookup("pkg.bad");
        check(probe.calls.get() == 1, "failure probe once");
        check(first.unknown, "unknown result");
        check(first.versionName.isEmpty() && first.versionCode == -1L, "unknown shape");

        clock.now.set(1999L);
        cache.lookup("pkg.bad");
        check(probe.calls.get() == 1, "failure cached 1999ms");

        clock.now.set(2000L);
        cache.lookup("pkg.bad");
        check(probe.calls.get() == 2, "failure expires at 2000ms");

        probe.error = new IllegalStateException("boom");
        clock.now.set(5000L);
        AppVersionCache.Version errored = cache.lookup("pkg.bad");
        check(errored.unknown, "probe exception -> unknown");
        check(probe.calls.get() == 3, "exception probe");
        clock.now.set(6999L);
        cache.lookup("pkg.bad");
        check(probe.calls.get() == 3, "failure result cached 1999ms");
    }

    private static void testLruEvictsLeastRecentlyUsed() {
        FakeClock clock = new FakeClock();
        CountingProbe probe = new CountingProbe();
        AppVersionCache cache = new AppVersionCache(clock, probe);
        for (int i = 0; i < 64; i++) {
            cache.lookup("pkg." + i);
        }
        check(cache.size() == 64, "size capped at 64");
        int callsBefore = probe.calls.get();

        // 访问 pkg.0 使其成为最近使用；写入 pkg.64 应淘汰 pkg.1。
        cache.lookup("pkg.0");
        check(probe.calls.get() == callsBefore, "pkg.0 hit");
        cache.lookup("pkg.64");
        check(probe.calls.get() == callsBefore + 1, "pkg.64 inserted");
        check(cache.size() == 64, "still 64");

        cache.lookup("pkg.0");
        check(probe.calls.get() == callsBefore + 1, "pkg.0 retained as MRU");
        cache.lookup("pkg.1");
        check(probe.calls.get() == callsBefore + 2, "pkg.1 was evicted");
    }

    private static void testReentrantProbeDoesNotDeadlock() throws Exception {
        final FakeClock clock = new FakeClock();
        final AppVersionCache[] holder = new AppVersionCache[1];
        final AtomicInteger calls = new AtomicInteger();
        final java.util.concurrent.atomic.AtomicBoolean reentered =
                new java.util.concurrent.atomic.AtomicBoolean();
        AppVersionCache cache =
                new AppVersionCache(
                        clock,
                        new AppVersionCache.Probe() {
                            @Override
                            public AppVersionCache.ProbeResult probe(String pkg) {
                                calls.incrementAndGet();
                                if ("outer".equals(pkg) && reentered.compareAndSet(false, true)) {
                                    // 锁外 probe 内重入 lookup/invalidate。
                                    AppVersionCache.Version inner = holder[0].lookup("inner");
                                    check(!inner.unknown, "inner lookup ok");
                                    holder[0].invalidatePackage("inner");
                                    holder[0].invalidateAll();
                                }
                                return AppVersionCache.ProbeResult.success("v-" + pkg, 7L);
                            }
                        });
        holder[0] = cache;
        final AppVersionCache.Version[] result = new AppVersionCache.Version[1];
        Thread worker =
                new Thread(
                        () -> {
                            result[0] = cache.lookup("outer");
                        },
                        "reentrant-probe");
        worker.start();
        worker.join(3000L);
        check(!worker.isAlive(), "reentrant probe completed without deadlock");
        check(result[0] != null && !result[0].unknown, "outer returned success");
        check(calls.get() == 2, "outer+inner probes");

        // generation 在 probe 内变化：outer 结果不得缓存。
        int before = calls.get();
        cache.lookup("outer");
        check(calls.get() == before + 1, "outer result discarded after invalidation");
    }

    private static void testPackageInvalidationOnlyRemovesTargetAndDiscardsInFlight()
            throws Exception {
        final FakeClock clock = new FakeClock();
        final AtomicInteger calls = new AtomicInteger();
        final CountDownLatch entered = new CountDownLatch(1);
        final CountDownLatch release = new CountDownLatch(1);
        final AppVersionCache cache =
                new AppVersionCache(
                        clock,
                        new AppVersionCache.Probe() {
                            @Override
                            public AppVersionCache.ProbeResult probe(String pkg) {
                                calls.incrementAndGet();
                                if ("inflight".equals(pkg)) {
                                    entered.countDown();
                                    try {
                                        if (!release.await(3, TimeUnit.SECONDS)) {
                                            throw new IllegalStateException("release timeout");
                                        }
                                    } catch (InterruptedException e) {
                                        Thread.currentThread().interrupt();
                                        throw new IllegalStateException(e);
                                    }
                                }
                                return AppVersionCache.ProbeResult.success("v-" + pkg, 9L);
                            }
                        });
        cache.lookup("keep");
        cache.lookup("remove");
        check(calls.get() == 2, "two initial probes");

        final AppVersionCache.Version[] inflightResult = new AppVersionCache.Version[1];
        final Throwable[] inflightError = new Throwable[1];
        Thread thread =
                new Thread(
                        () -> {
                            try {
                                inflightResult[0] = cache.lookup("inflight");
                            } catch (Throwable t) {
                                inflightError[0] = t;
                            }
                        },
                        "inflight-probe");
        thread.start();
        check(entered.await(2, TimeUnit.SECONDS), "probe entered");

        // invalidatePackage 只移除目标；在途 probe 的 generation 变化后结果丢弃。
        cache.invalidatePackage("remove");
        release.countDown();
        thread.join(3000L);
        check(!thread.isAlive(), "inflight thread finished");
        check(inflightError[0] == null, "inflight no error");
        check(inflightResult[0] != null && !inflightResult[0].unknown, "inflight returned");

        int before = calls.get();
        cache.lookup("keep");
        check(calls.get() == before, "keep stays cached");
        cache.lookup("remove");
        check(calls.get() == before + 1, "remove invalidated");
        cache.lookup("inflight");
        check(calls.get() == before + 2, "inflight result not cached");
    }

    private static void testConcurrentLookupAndInvalidationHasNoErrors() throws Exception {
        final FakeClock clock = new FakeClock();
        final AtomicInteger probes = new AtomicInteger();
        final AppVersionCache cache =
                new AppVersionCache(
                        clock,
                        new AppVersionCache.Probe() {
                            @Override
                            public AppVersionCache.ProbeResult probe(String pkg) {
                                int n = probes.incrementAndGet();
                                if (n % 7 == 0) {
                                    return AppVersionCache.ProbeResult.unknown();
                                }
                                return AppVersionCache.ProbeResult.success("v-" + pkg + "-" + n, n);
                            }
                        });
        final List<Throwable> errors = new ArrayList<>();
        final CountDownLatch start = new CountDownLatch(1);
        final List<Thread> threads = new ArrayList<>();
        for (int t = 0; t < 4; t++) {
            final int id = t;
            Thread worker =
                    new Thread(
                            () -> {
                                try {
                                    start.await();
                                    for (int i = 0; i < 400; i++) {
                                        AppVersionCache.Version v =
                                                cache.lookup("pkg." + ((id + i) % 12));
                                        if (v == null) {
                                            throw new AssertionError("null version");
                                        }
                                    }
                                } catch (Throwable e) {
                                    synchronized (errors) {
                                        errors.add(e);
                                    }
                                }
                            },
                            "lookup-" + t);
            worker.start();
            threads.add(worker);
        }
        Thread invalidator =
                new Thread(
                        () -> {
                            try {
                                start.await();
                                for (int i = 0; i < 400; i++) {
                                    if (i % 2 == 0) {
                                        cache.invalidateAll();
                                    } else {
                                        cache.invalidatePackage("pkg." + (i % 12));
                                    }
                                    clock.now.addAndGet(1L);
                                }
                            } catch (Throwable e) {
                                synchronized (errors) {
                                    errors.add(e);
                                }
                            }
                        },
                        "invalidator");
        invalidator.start();
        threads.add(invalidator);
        start.countDown();
        for (Thread thread : threads) {
            thread.join(10_000L);
            check(!thread.isAlive(), "worker thread completed: " + thread.getName());
        }
        check(errors.isEmpty(), "no exceptions: " + errors);
        check(cache.size() <= 64, "LRU bound preserved: " + cache.size());
    }

    public static void main(String[] args) throws Exception {
        testSuccessTtlBoundary();
        System.out.println("PASS success-ttl-4999-5000");
        testFailureTtlBoundary();
        System.out.println("PASS failure-ttl-1999-2000-unknown-exception");
        testLruEvictsLeastRecentlyUsed();
        System.out.println("PASS lru-64");
        testReentrantProbeDoesNotDeadlock();
        System.out.println("PASS reentrant-probe-no-deadlock");
        testPackageInvalidationOnlyRemovesTargetAndDiscardsInFlight();
        System.out.println("PASS invalidate-package-target-only-inflight-discard");
        testConcurrentLookupAndInvalidationHasNoErrors();
        System.out.println("PASS concurrent-lookup-invalidate");
        System.out.println("ALL PASS checks=" + checks);
    }
}
