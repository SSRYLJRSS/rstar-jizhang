package com.cxincx.rstar;

import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.StatusBarManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.pm.PackageManager;
import android.graphics.drawable.Icon;
import android.os.Build;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * 通知栏入口/暂停/镜像的跨包公共入口（ADR-0069）。
 *
 * <p>{@code MainActivity} 在 {@code com.cxincx.rstar_flutter}，不能直接碰包私有的
 * {@link AutoPrefs} 与 {@link ServiceKeepAlive}；所有状态写入都经这里单点完成：
 * 写偏好 → 刷新 id=2 卡片 → 刷新磁贴。读路径同样只暴露这里，避免两边各写各的。
 */
public final class AutoStateBridge {

    private AutoStateBridge() {}

    /** 页面/磁贴读取的全部通知栏状态（不含任何账单内容）。 */
    public static Map<String, Object> nativeState(Context ctx) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (ctx == null) {
            return out;
        }
        Context app = ctx.getApplicationContext();
        out.put("entryEnabled", AutoPrefs.entryEnabled(app));
        out.put("paused", AutoPrefs.paused(app));
        out.put("autoEnabled", AutoPrefs.autoEnabled(app));
        out.put("notificationPermissionGranted", notificationPermissionGranted(app));
        out.put("keepaliveChannelEnabled", keepaliveChannelEnabled(app));
        out.put("notifAsked", AutoPrefs.notifAsked(app));
        return out;
    }

    /** 通知权限与卡片渠道的只读状态（页面警告用）。 */
    public static Map<String, Object> notificationState(Context ctx) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (ctx == null) {
            return out;
        }
        Context app = ctx.getApplicationContext();
        out.put("permissionGranted", notificationPermissionGranted(app));
        out.put("channelEnabled", keepaliveChannelEnabled(app));
        return out;
    }

    public static boolean entryEnabled(Context ctx) {
        return ctx != null && AutoPrefs.entryEnabled(ctx);
    }

    /** 入口开关：写偏好并立即应用；服务未连接时只保存，等下次连接再起卡片。 */
    public static void setEntryEnabled(Context ctx, boolean enabled) {
        if (ctx == null) {
            return;
        }
        Context app = ctx.getApplicationContext();
        if (AutoPrefs.entryEnabled(app) == enabled) {
            return;
        }
        AutoPrefs.setEntryEnabled(app, enabled);
        DiagLog.line(app, "entry " + (enabled ? "on" : "off"));
        refreshCard(app);
        RstarQuickTileService.requestTileUpdate(app);
    }

    /** 暂停/恢复：只挡新识别，不碰草稿、账本与「+」手工记账。 */
    public static void setPaused(Context ctx, boolean paused) {
        if (ctx == null) {
            return;
        }
        Context app = ctx.getApplicationContext();
        AutoPrefs.setPaused(app, paused);
        if (paused) {
            // 暂停广播时清掉在途的支付宝缓冲，避免恢复后补记暂停前的页面。
            AutoEventPipeline.clearActivePending();
        }
        DiagLog.line(app, paused ? "auto paused" : "auto resumed");
        refreshCard(app);
        RstarQuickTileService.requestTileUpdate(app);
    }

    public static void clearPause(Context ctx) {
        if (ctx == null) {
            return;
        }
        if (AutoPrefs.paused(ctx.getApplicationContext())) {
            setPaused(ctx, false);
        }
    }

    /**
     * 自动记账显示镜像（-1 未知 / 0 关 / 1 开）。
     *
     * <p>Rust 的 {@code configs.auto_bookkeeping} 才是门控真值；镜像只决定卡片
     * 标题，绝不影响是否识别/入库。镜像为关时同时清暂停，避免「自动关但暂停仍
     * true」的不可见状态。
     */
    public static void setAutoEnabledMirror(Context ctx, int value) {
        if (ctx == null) {
            return;
        }
        Context app = ctx.getApplicationContext();
        int safe = value == AutoPrefs.AUTO_OFF || value == AutoPrefs.AUTO_ON
                ? value
                : AutoPrefs.AUTO_UNKNOWN;
        int previous = AutoPrefs.autoEnabled(app);
        AutoPrefs.setAutoEnabled(app, safe);
        if (safe == AutoPrefs.AUTO_OFF) {
            // 自动关时清暂停，避免「自动关但暂停仍 true」的不可见状态。
            AutoPrefs.setPaused(app, false);
        }
        if (previous != safe) {
            DiagLog.line(app, "auto mirror " + safe);
        }
        // 即使镜像没变也刷新：权限从被拒改为允许后，需要重新 post 才能让卡片出现。
        refreshCard(app);
        RstarQuickTileService.requestTileUpdate(app);
    }

    /** 重新应用当前状态到卡片；服务未连接时不造卡片。 */
    public static void refreshCard(Context ctx) {
        if (ctx == null) {
            return;
        }
        RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null) {
            return;
        }
        ServiceKeepAlive.refresh(svc);
    }

    public static boolean notificationPermissionGranted(Context ctx) {
        if (Build.VERSION.SDK_INT < 33 || ctx == null) {
            return true;
        }
        return ctx.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
                == PackageManager.PERMISSION_GRANTED;
    }

    /** 渠道不存在按开启处理：卡片第一次出现时会创建。 */
    public static boolean keepaliveChannelEnabled(Context ctx) {
        if (ctx == null) {
            return true;
        }
        try {
            NotificationManager nm =
                    (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm == null) {
                return true;
            }
            NotificationChannel ch = nm.getNotificationChannel(ServiceKeepAlive.CHANNEL_ID);
            return ch == null || ch.getImportance() != NotificationManager.IMPORTANCE_NONE;
        } catch (RuntimeException e) {
            return true;
        }
    }

    public static boolean notifAsked(Context ctx) {
        return ctx != null && AutoPrefs.notifAsked(ctx);
    }

    public static void markNotifAsked(Context ctx) {
        if (ctx != null) {
            AutoPrefs.setNotifAsked(ctx.getApplicationContext(), true);
        }
    }

    /** Android 13+「添加磁贴」系统弹窗；低版本返回 false，由页面给手动说明。 */
    public static boolean requestAddTile(Context ctx) {
        if (Build.VERSION.SDK_INT < 33 || ctx == null) {
            return false;
        }
        try {
            StatusBarManager sbm = ctx.getSystemService(StatusBarManager.class);
            if (sbm == null) {
                return false;
            }
            CharSequence label =
                    ctx.getPackageManager().getApplicationLabel(ctx.getApplicationInfo());
            sbm.requestAddTileService(
                    new ComponentName(ctx, RstarQuickTileService.class),
                    label,
                    Icon.createWithResource(ctx, com.cxincx.rstar_flutter.R.drawable.ic_tile_rstar),
                    ctx.getMainExecutor(),
                    result -> {});
            return true;
        } catch (RuntimeException e) {
            DiagLog.line(ctx, "requestAddTile failed: " + e);
            return false;
        }
    }
}
