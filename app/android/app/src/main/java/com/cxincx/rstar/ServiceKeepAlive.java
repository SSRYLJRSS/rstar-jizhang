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

    private ServiceKeepAlive() {}

    static void start(Service svc) {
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
            DiagLog.line(svc, "foreground started");
        } catch (RuntimeException e) {
            DiagLog.line(svc, "foreground failed: " + e);
        }
    }
}
