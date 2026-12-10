package com.cxincx.rstar;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.pm.ServiceInfo;
import android.os.Build;

import com.cxincx.rstar_flutter.R;

/**
 * 无障碍服务保活前台通知（ADR-0057；独立成类，服务只做回调胶水）。
 *
 * <p>对自身调用 {@code startForeground}（不是 {@code startForegroundService}）：
 * 服务已被系统 bind，不需要再“启动”，可规避 Android 12+ 后台启动前台服务的限制。
 * 失败只记诊断，不阻断无障碍。
 */
final class ServiceKeepAlive {

    private static final String CHANNEL_ID = "auto_keepalive";
    private static final int NOTIFY_ID = 2;

    // 诊断页只读：最近一次 startForeground 是否成功，以及服务被系统重新连接了几次。
    // 进程内状态即可，失败细节仍只进 DiagLog。
    private static volatile boolean sForegroundAttempted;
    private static volatile boolean sForegroundStarted;
    private static volatile int sStartCalls;

    private ServiceKeepAlive() {}

    static void start(Service svc) {
        sForegroundAttempted = true;
        sStartCalls++;
        // 每次连接都重新判定：上一次成功不代表这次系统仍允许
        sForegroundStarted = false;
        try {
            NotificationManager nm =
                    (NotificationManager) svc.getSystemService(Service.NOTIFICATION_SERVICE);
            if (nm == null) {
                return;
            }
            if (Build.VERSION.SDK_INT >= 26) {
                // 渠道名用应用名：保活通知不代表某一类账单，不应占用业务渠道名。
                NotificationChannel ch =
                        new NotificationChannel(
                                CHANNEL_ID,
                                svc.getPackageManager().getApplicationLabel(svc.getApplicationInfo()),
                                NotificationManager.IMPORTANCE_MIN);
                ch.setShowBadge(false);
                nm.createNotificationChannel(ch);
            }
            Notification.Builder b;
            if (Build.VERSION.SDK_INT >= 26) {
                b = new Notification.Builder(svc, CHANNEL_ID);
            } else {
                b = new Notification.Builder(svc);
            }
            b.setContentTitle(svc.getString(R.string.auto_keepalive_title))
                    .setContentText(svc.getString(R.string.auto_keepalive_text))
                    .setSmallIcon(android.R.drawable.ic_dialog_info)
                    .setOngoing(true)
                    .setShowWhen(false);
            if (Build.VERSION.SDK_INT >= 34) {
                svc.startForeground(
                        NOTIFY_ID, b.build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
            } else {
                svc.startForeground(NOTIFY_ID, b.build());
            }
            sForegroundStarted = true;
            DiagLog.line(svc, "foreground started");
        } catch (RuntimeException e) {
            DiagLog.line(svc, "foreground failed: " + e);
        }
    }

    /** 是否尝试过前台保活（服务从未连接时为 false）。 */
    static boolean foregroundAttempted() {
        return sForegroundAttempted;
    }

    /** 最近一次前台保活是否成功。 */
    static boolean foregroundStarted() {
        return sForegroundStarted;
    }

    /** 服务被系统重新连接的次数（首次连接不计）。 */
    static int reconnectCount() {
        return Math.max(0, sStartCalls - 1);
    }
}
