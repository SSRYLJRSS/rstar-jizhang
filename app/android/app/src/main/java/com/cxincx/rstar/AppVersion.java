package com.cxincx.rstar;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.SystemClock;

/**
 * 已装应用 versionName/versionCode 查询（ADR-0084）。
 *
 * <p>查询失败/不可见/异常统一返回 {@link #unknown()}（`("", -1)`）；首次 lookup
 * 动态注册包变更广播（API≥33 用 RECEIVER_EXPORTED），注册失败静默降级到
 * onResume 失效 + 缓存 TTL。全部失败路径不崩溃、不写敏感日志。
 */
public final class AppVersion {

    /** 查询结果：versionName（null 归一为空串）、versionCode（未知 -1）。 */
    public static final class Version {
        public final String versionName;
        public final long versionCode;

        private Version(String versionName, long versionCode) {
            this.versionName = versionName;
            this.versionCode = versionCode;
        }
    }

    private static final Object RECEIVER_LOCK = new Object();
    private static volatile Context sAppContext;
    private static volatile boolean sReceiverTried;
    private static volatile boolean sReceiverRegistered;

    private static final AppVersionCache CACHE =
            new AppVersionCache(
                    new AppVersionCache.Clock() {
                        @Override
                        public long nowMs() {
                            return SystemClock.elapsedRealtime();
                        }
                    },
                    new AppVersionCache.Probe() {
                        @Override
                        public AppVersionCache.ProbeResult probe(String pkg) {
                            return probePackage(pkg);
                        }
                    });

    private AppVersion() {}

    /** 未知版本固定返回值。 */
    public static Version unknown() {
        return new Version("", -1L);
    }

    /** 查询应用版本；失败/不可见/异常返回 {@link #unknown()}。 */
    public static Version lookup(Context context, String pkg) {
        if (context != null) {
            Context app = context.getApplicationContext();
            Context effective = app != null ? app : context;
            sAppContext = effective;
            ensurePackageReceiver(effective);
        }
        AppVersionCache.Version cached = CACHE.lookup(pkg == null ? "" : pkg);
        if (cached == null || cached.unknown) {
            return unknown();
        }
        return new Version(cached.versionName, cached.versionCode);
    }

    /** 失效全部缓存（MainActivity.onResume 调用）。 */
    public static void invalidateAll() {
        CACHE.invalidateAll();
    }

    /** 失效指定包缓存。 */
    public static void invalidatePackage(String pkg) {
        CACHE.invalidatePackage(pkg);
    }

    /** 仅诊断/测试可见的广播注册状态。 */
    static boolean packageReceiverRegisteredForTests() {
        return sReceiverRegistered;
    }

    private static AppVersionCache.ProbeResult probePackage(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return AppVersionCache.ProbeResult.unknown();
        }
        Context context = sAppContext;
        if (context == null) {
            return AppVersionCache.ProbeResult.unknown();
        }
        try {
            PackageManager pm = context.getPackageManager();
            if (pm == null) {
                return AppVersionCache.ProbeResult.unknown();
            }
            PackageInfo info = pm.getPackageInfo(pkg, 0);
            if (info == null || info.applicationInfo == null) {
                return AppVersionCache.ProbeResult.unknown();
            }
            long versionCode;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                versionCode = info.getLongVersionCode();
            } else {
                versionCode = info.versionCode;
            }
            String versionName = info.versionName == null ? "" : info.versionName;
            return AppVersionCache.ProbeResult.success(versionName, versionCode);
        } catch (PackageManager.NameNotFoundException | SecurityException e) {
            return AppVersionCache.ProbeResult.unknown();
        } catch (Throwable ignored) {
            return AppVersionCache.ProbeResult.unknown();
        }
    }

    private static void ensurePackageReceiver(Context context) {
        if (sReceiverTried) {
            return;
        }
        synchronized (RECEIVER_LOCK) {
            if (sReceiverTried) {
                return;
            }
            try {
                IntentFilter filter = new IntentFilter();
                filter.addAction(Intent.ACTION_PACKAGE_REPLACED);
                filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
                filter.addAction(Intent.ACTION_PACKAGE_ADDED);
                filter.addDataScheme("package");
                BroadcastReceiver receiver =
                        new BroadcastReceiver() {
                            @Override
                            public void onReceive(Context ctx, Intent intent) {
                                try {
                                    if (intent == null) {
                                        return;
                                    }
                                    Uri data = intent.getData();
                                    String pkg =
                                            data == null
                                                    ? null
                                                    : data.getSchemeSpecificPart();
                                    if (pkg != null && !pkg.isEmpty()) {
                                        invalidatePackage(pkg);
                                    }
                                } catch (Throwable ignored) {
                                    // 广播处理失败不影响主流程。
                                }
                            }
                        };
                if (Build.VERSION.SDK_INT >= 33) {
                    context.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED);
                } else {
                    context.registerReceiver(receiver, filter);
                }
                sReceiverRegistered = true;
            } catch (Throwable ignored) {
                // 注册失败仅保留 onResume 失效 + TTL 兜底，不崩溃。
                sReceiverRegistered = false;
            }
            // 注册尝试结束后才置位：并发首次调用在锁上等待，不会看到 true 而跳过。
            sReceiverTried = true;
        }
    }
}
