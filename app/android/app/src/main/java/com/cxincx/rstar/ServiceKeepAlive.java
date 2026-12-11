package com.cxincx.rstar;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.widget.RemoteViews;

import androidx.core.app.NotificationCompat;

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
            // ADR-0066：自定义布局在通知右侧放「+」，点它打开快速记账面板。
            // 渠道/通知 id/常驻语义都不变；小图标用品牌批次统一的 ic_stat_rstar。
            // 不用 DecoratedCustomViewStyle：MIUI 的装饰模板会在自定义内容外再叠一段
            // 图标行，卡片明显高于相邻系统通知；图标改由自定义布局自己绘制。
            NotificationCompat.Builder b = new NotificationCompat.Builder(svc, CHANNEL_ID);
            b.setContentTitle(svc.getString(R.string.auto_keepalive_title))
                    .setContentText(svc.getString(R.string.auto_keepalive_text))
                    .setSmallIcon(R.drawable.ic_stat_rstar)
                    .setOngoing(true)
                    .setShowWhen(false)
                    .setPriority(NotificationCompat.PRIORITY_MIN)
                    .setCustomContentView(
                            quickViews(svc, R.layout.notification_quick_collapsed, true))
                    .setCustomBigContentView(
                            quickViews(svc, R.layout.notification_quick_expanded, false));
            PendingIntent open = openApp(svc);
            if (open != null) {
                b.setContentIntent(open);
            }
            Notification notification = b.build();
            if (Build.VERSION.SDK_INT >= 34) {
                svc.startForeground(
                        NOTIFY_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
            } else {
                svc.startForeground(NOTIFY_ID, notification);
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

    /**
     * 构建折叠/展开自定义布局的 RemoteViews。
     *
     * <p>文字色用显式颜色资源（主题属性在 RemoteViews 里会解析成禁用灰），尺寸用
     * sp/dp，字体缩放与 RTL 交给系统；加号按钮的 contentDescription 写在布局里。
     */
    private static RemoteViews quickViews(Service svc, int layout, boolean collapsed) {
        RemoteViews views = new RemoteViews(svc.getPackageName(), layout);
        // MIUI 以 AT_MOST 测量自定义 RemoteViews，match_parent/weight 撑不满，整块内容
        // 会被居中。API 31+ 显式给出内容区宽度：去掉装饰模板后内容视图就是整张卡片，
        // 扣除卡片左右各 16dp 外边距即可；右侧 16dp 的内边距由布局自己保留。
        if (Build.VERSION.SDK_INT >= 31) {
            float density = svc.getResources().getDisplayMetrics().density;
            float widthDp = svc.getResources().getDisplayMetrics().widthPixels / density - 32f;
            // 第三个参数是 TypedValue 单位，不是 MeasureSpec；传错会导致通知被拒并杀进程。
            views.setViewLayoutWidth(
                    R.id.quick_notify_root,
                    widthDp,
                    android.util.TypedValue.COMPLEX_UNIT_DIP);
        }
        // 不用装饰模板后图标要自己画：用应用自身的自适应图标资源，
        // 尺寸由布局决定（参考图里小星记账的常驻卡片图标约 24dp）。
        views.setImageViewIcon(
                R.id.quick_notify_icon,
                Icon.createWithResource(svc.getPackageName(), R.mipmap.ic_launcher));
        views.setTextViewText(
                R.id.quick_notify_title, svc.getString(R.string.auto_keepalive_title));
        if (!collapsed) {
            // 折叠布局只保留单行标题，没有说明文字视图。
            views.setTextViewText(
                    R.id.quick_notify_desc, svc.getString(R.string.auto_keepalive_text));
        }
        views.setOnClickPendingIntent(R.id.quick_notify_add, quickAdd(svc));
        return views;
    }

    /** 「+」：显式广播到本应用 receiver（exported=false，不启动 Activity）。 */
    private static PendingIntent quickAdd(Service svc) {
        Intent intent =
                new Intent(svc, QuickEntryReceiver.class)
                        .setAction(QuickEntryReceiver.ACTION_QUICK_ENTRY);
        return PendingIntent.getBroadcast(
                svc,
                2,
                intent,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /** 通知主体点击：打开应用（不改变常驻语义）。 */
    private static PendingIntent openApp(Service svc) {
        Intent launch = svc.getPackageManager().getLaunchIntentForPackage(svc.getPackageName());
        if (launch == null) {
            return null;
        }
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        return PendingIntent.getActivity(
                svc,
                3,
                launch,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }
}
