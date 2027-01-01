package com.cxincx.rstar;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.res.ColorStateList;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.widget.RemoteViews;

import androidx.core.app.NotificationCompat;
import androidx.core.content.ContextCompat;

import com.cxincx.rstar_flutter.R;

/**
 * 无障碍服务保活前台通知（ADR-0057；ADR-0069 增加入口/暂停状态；ADR-0113 增加
 * 截图识别入口与周期刷新）。
 *
 * <p>对自身调用 {@code startForeground}（不是 {@code startForegroundService}）：
 * 服务已被系统 bind，不需要再“启动”，可规避 Android 12+ 后台启动前台服务的限制。
 * 失败只记诊断，不阻断无障碍。
 *
 * <p>入口关闭时不再 {@code startForeground}，改为
 * {@code stopForeground(STOP_FOREGROUND_REMOVE)}，卡片真正消失；服务本身仍被
 * 系统绑定，自动记账与「+」之外的手工记账不受影响。
 */
final class ServiceKeepAlive {

    static final String CHANNEL_ID = "auto_keepalive";
    private static final int NOTIFY_ID = 2;
    private static final long REFRESH_INTERVAL_MS = 60_000L;

    // 诊断页只读：最近一次 startForeground 是否成功，以及服务被系统重新连接了几次。
    // 进程内状态即可，失败细节仍只进 DiagLog。
    private static volatile boolean sForegroundAttempted;
    private static volatile boolean sForegroundStarted;
    private static volatile int sStartCalls;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static Service sRefreshService;
    private static boolean sRefreshScheduled;
    private static final Runnable REFRESH_TICK =
            new Runnable() {
                @Override
                public void run() {
                    Service svc = sRefreshService;
                    if (svc == null || !sForegroundStarted) {
                        sRefreshScheduled = false;
                        sRefreshService = null;
                        return;
                    }
                    refreshForeground(svc);
                    if (sForegroundStarted && sRefreshService == svc) {
                        MAIN.postDelayed(this, REFRESH_INTERVAL_MS);
                    } else {
                        sRefreshScheduled = false;
                    }
                }
            };

    private ServiceKeepAlive() {}

    /** 卡片五态：入口关 / 镜像未知 / 自动关 / 运行 / 暂停（ADR-0069）。 */
    enum CardState {
        HIDDEN,
        SYNCING,
        AUTO_OFF,
        RUNNING,
        PAUSED
    }

    static CardState resolveState(Context ctx) {
        if (!AutoPrefs.entryEnabled(ctx)) {
            return CardState.HIDDEN;
        }
        int auto = AutoPrefs.autoEnabled(ctx);
        if (auto == AutoPrefs.AUTO_UNKNOWN) {
            return CardState.SYNCING;
        }
        if (auto == AutoPrefs.AUTO_OFF) {
            return CardState.AUTO_OFF;
        }
        return AutoPrefs.paused(ctx) ? CardState.PAUSED : CardState.RUNNING;
    }

    /** 系统重新绑定服务时调用：计入 reconnect 诊断。 */
    static void start(Service svc) {
        sStartCalls++;
        apply(svc);
    }

    /** 状态变化后的刷新：不算一次重连，避免诊断页把设置页刷新当系统重绑。 */
    static void refresh(Service svc) {
        apply(svc);
    }

    private static void apply(Service svc) {
        sForegroundAttempted = true;
        // 每次调用都重新判定：上一次成功不代表这次系统仍允许
        sForegroundStarted = false;
        CardState state = resolveState(svc);
        if (state == CardState.HIDDEN) {
            stop(svc);
            DiagLog.line(svc, "foreground skipped: entry off");
            return;
        }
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
            Notification notification = buildNotification(svc, state);
            if (Build.VERSION.SDK_INT >= 34) {
                svc.startForeground(
                        NOTIFY_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
            } else {
                svc.startForeground(NOTIFY_ID, notification);
            }
            sForegroundStarted = true;
            scheduleRefresh(svc);
            DiagLog.line(svc, "foreground started state=" + state);
        } catch (RuntimeException e) {
            DiagLog.line(svc, "foreground failed: " + e);
        }
    }

    private static Notification buildNotification(Service svc, CardState state) {
        String title = svc.getString(titleRes(state));
        String desc = svc.getString(descRes(state));
        // AOSP 折叠行右侧叠系统展开箭头，会盖住最右侧的「+」；非 MIUI 用末端
        // 多 48dp 的独立布局让位。MIUI 仍用原布局，加号贴右不变（ADR-0069）。
        int collapsedLayout =
                isMiui()
                        ? R.layout.notification_quick_collapsed
                        : R.layout.notification_quick_collapsed_aosp;
        NotificationCompat.Builder b = new NotificationCompat.Builder(svc, CHANNEL_ID);
        b.setContentTitle(title)
                .setContentText(desc)
                .setSmallIcon(R.drawable.ic_stat_rstar)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setPriority(NotificationCompat.PRIORITY_MIN)
                .setCustomContentView(quickViews(svc, collapsedLayout, true, state))
                .setCustomBigContentView(
                        quickViews(svc, R.layout.notification_quick_expanded, false, state));
        if (Build.VERSION.SDK_INT >= 31) {
            // 只缩短服务连上后卡片的出现延迟；不改变通知排序（ADR-0069）。
            b.setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE);
        }
        return b.build();
    }

    /** 约 60s 的同一 id 复查：重建当前状态卡片，置灰/可用状态也随之同步。 */
    private static void refreshForeground(Service svc) {
        try {
            CardState state = resolveState(svc);
            if (state == CardState.HIDDEN) {
                stop(svc);
                return;
            }
            NotificationManager nm =
                    (NotificationManager) svc.getSystemService(Service.NOTIFICATION_SERVICE);
            if (nm == null) {
                return;
            }
            nm.notify(NOTIFY_ID, buildNotification(svc, state));
        } catch (RuntimeException e) {
            DiagLog.line(svc, "foreground refresh failed: " + e);
        }
    }

    private static void scheduleRefresh(Service svc) {
        runOnMain(
                () -> {
                    sRefreshService = svc;
                    if (sRefreshScheduled) {
                        return;
                    }
                    sRefreshScheduled = true;
                    MAIN.removeCallbacks(REFRESH_TICK);
                    MAIN.postDelayed(REFRESH_TICK, REFRESH_INTERVAL_MS);
                });
    }

    private static void cancelRefresh() {
        runOnMain(
                () -> {
                    sRefreshScheduled = false;
                    sRefreshService = null;
                    MAIN.removeCallbacks(REFRESH_TICK);
                });
    }

    private static void runOnMain(Runnable action) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action.run();
        } else {
            MAIN.post(action);
        }
    }

    /** 入口关闭：移除前台通知，但不 stopSelf；无障碍仍需被系统绑定。 */
    @SuppressWarnings("deprecation")
    static void stop(Service svc) {
        sForegroundStarted = false;
        cancelRefresh();
        try {
            if (Build.VERSION.SDK_INT >= 24) {
                svc.stopForeground(Service.STOP_FOREGROUND_REMOVE);
            } else {
                svc.stopForeground(true);
            }
        } catch (RuntimeException e) {
            DiagLog.line(svc, "stopForeground failed: " + e);
        }
    }

    /** 是否尝试过前台保活（服务从未连接时为 false）。 */
    static boolean foregroundAttempted() {
        return sForegroundAttempted;
    }

    /** 最近一次前台保活是否成功（入口关闭/卡片隐藏时为 false）。 */
    static boolean foregroundStarted() {
        return sForegroundStarted;
    }

    /** 服务被系统重新连接的次数（首次连接不计）。 */
    static int reconnectCount() {
        return Math.max(0, sStartCalls - 1);
    }

    /** MIUI/HyperOS 的自定义通知内容不保留 AOSP 的左侧图标列。 */
    private static boolean isMiui() {
        String brand = (Build.MANUFACTURER + " " + Build.BRAND).toLowerCase();
        return brand.contains("xiaomi") || brand.contains("redmi") || brand.contains("poco");
    }

    private static int titleRes(CardState state) {
        switch (state) {
            case SYNCING:
                return R.string.auto_card_syncing_title;
            case AUTO_OFF:
                return R.string.auto_card_off_title;
            case PAUSED:
                return R.string.auto_card_paused_title;
            default:
                return R.string.auto_keepalive_title;
        }
    }

    private static int descRes(CardState state) {
        switch (state) {
            case SYNCING:
                return R.string.auto_card_syncing_text;
            case AUTO_OFF:
                return R.string.auto_card_off_text;
            case PAUSED:
                return R.string.auto_card_paused_text;
            default:
                return R.string.auto_keepalive_text;
        }
    }

    /**
     * 构建折叠/展开自定义布局的 RemoteViews。
     *
     * <p>文字色用显式颜色资源（主题属性在 RemoteViews 里会解析成禁用灰），尺寸用
     * sp/dp，字体缩放与 RTL 交给系统；加号、截图识别与暂停提示的 contentDescription
     * 写在 RemoteViews 上，TalkBack 不会读到旧语义。
     */
    private static RemoteViews quickViews(
            Service svc, int layout, boolean collapsed, CardState state) {
        RemoteViews views = new RemoteViews(svc.getPackageName(), layout);
        // MIUI 以 AT_MOST 测量自定义 RemoteViews，match_parent/weight 撑不满，整块内容
        // 会被居中。API 31+ 显式给出内容区宽度：去掉装饰模板后内容视图就是整张卡片，
        // 扣除卡片左右各 16dp 外边距即可；右侧 16dp 的内边距由布局自己保留。
        if (Build.VERSION.SDK_INT >= 31) {
            float density = svc.getResources().getDisplayMetrics().density;
            float widthDp = svc.getResources().getDisplayMetrics().widthPixels / density - 32f;
            if (!isMiui()) {
                // AOSP SystemUI 把自定义内容放在标准通知内容列里（左侧约 48dp 的图标列），
                // 再按整卡宽度设置会把右侧「+」裁掉或压到展开箭头下；MIUI 不保留该列，
                // 维持整卡宽度。折叠态同样要减，否则 320dp 屏「+」会被箭头盖住。
                widthDp -= 48f;
            }
            // 第三个参数是 TypedValue 单位，不是 MeasureSpec；传错会导致通知被拒并杀进程。
            views.setViewLayoutWidth(
                    R.id.quick_notify_root,
                    widthDp,
                    android.util.TypedValue.COMPLEX_UNIT_DIP);
        }
        // 不用装饰模板后图标要自己画：用应用自身的自适应图标资源，
        // 尺寸由布局决定（ADR-0069：28dp）。
        views.setImageViewIcon(
                R.id.quick_notify_icon,
                Icon.createWithResource(svc.getPackageName(), R.mipmap.ic_launcher));
        // 非 MIUI 折叠态要同时扣内容列与末端让位，320dp 屏标题只剩约 78dp：
        // 暂停时用短文案，完整「点此恢复」留在展开态说明行；contentTitle 仍用
        // 完整标题供 TalkBack。
        String title = svc.getString(
                collapsed && state == CardState.PAUSED
                        ? R.string.auto_card_paused_short
                        : titleRes(state));
        String desc = svc.getString(descRes(state));
        views.setTextViewText(R.id.quick_notify_title, title);
        views.setTextColor(
                R.id.quick_notify_title,
                ContextCompat.getColor(
                        svc,
                        state == CardState.PAUSED
                                ? R.color.quick_notify_title_paused
                                : R.color.quick_notify_title));
        int dotBg;
        if (state == CardState.RUNNING) {
            dotBg = R.drawable.bg_notification_quick_dot_run;
        } else if (state == CardState.PAUSED) {
            dotBg = R.drawable.bg_notification_quick_dot_paused;
        } else {
            dotBg = R.drawable.bg_notification_quick_dot_off;
        }
        views.setInt(R.id.quick_notify_dot, "setBackgroundResource", dotBg);
        if (!collapsed) {
            // 折叠布局只保留单行标题，没有说明文字视图。
            views.setTextViewText(R.id.quick_notify_desc, desc);
        }
        PendingIntent open = openApp(svc);
        if (open != null) {
            // 左侧图标是唯一打开 App 的热区；空白与说明行不点击（ADR-0069）。
            views.setOnClickPendingIntent(R.id.quick_notify_icon, open);
        }
        if (state == CardState.RUNNING || state == CardState.PAUSED) {
            boolean paused = state == CardState.PAUSED;
            views.setOnClickPendingIntent(
                    R.id.quick_notify_title, pauseResume(svc, paused));
            views.setContentDescription(
                    R.id.quick_notify_title,
                    svc.getString(
                            paused ? R.string.auto_resume_cd : R.string.auto_pause_cd));
        } else {
            views.setContentDescription(R.id.quick_notify_title, title);
        }
        int ocrReason = AutoOcr.unavailableReasonRes(svc);
        if (ocrReason == 0) {
            views.setOnClickPendingIntent(R.id.quick_notify_ocr, ocrTrigger(svc));
            views.setContentDescription(
                    R.id.quick_notify_ocr, svc.getString(R.string.ocr_tile_label));
        } else {
            // 不可用只置灰、不绑定点击：RemoteViews 没有 PendingIntent 时点按无动作，
            // 也不会弹提示（owner 定案）。
            if (ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(
                    Build.VERSION.SDK_INT)) {
                views.setInt(
                        R.id.quick_notify_ocr,
                        "setBackgroundResource",
                        R.drawable.bg_notification_quick_add_disabled);
                if (ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(
                        Build.VERSION.SDK_INT)) {
                    views.setColorStateList(
                            R.id.quick_notify_ocr,
                            "setImageTintList",
                            ColorStateList.valueOf(
                                    ContextCompat.getColor(
                                            svc, R.color.quick_add_plus_disabled)));
                }
                views.setFloat(R.id.quick_notify_ocr, "setAlpha", 0.45f);
            } else {
                // API<31 的 View.setAlpha(float) 不是可反射的 RemoteViews 方法，且没有
                // setColorStateList；改用预混 0.45 透明度的底色与 setImageAlpha 安全降级。
                views.setInt(
                        R.id.quick_notify_ocr,
                        "setBackgroundResource",
                        R.drawable.bg_notification_quick_add_disabled_legacy);
                views.setInt(
                        R.id.quick_notify_ocr,
                        "setImageAlpha",
                        ServiceKeepAliveCompat.legacyDisabledImageAlpha());
            }
            views.setContentDescription(
                    R.id.quick_notify_ocr,
                    svc.getString(
                            R.string.ocr_tile_unavailable_cd, svc.getString(ocrReason)));
        }
        views.setOnClickPendingIntent(R.id.quick_notify_add, quickAdd(svc));
        return views;
    }

    /** 截图识别：与快捷设置磁贴共用透明触发页，收起面板和 OCR 流程由既有 AutoOcr 处理。 */
    private static PendingIntent ocrTrigger(Service svc) {
        Intent intent = new Intent(svc, AutoOcrTriggerActivity.class);
        intent.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK
                        | Intent.FLAG_ACTIVITY_NO_HISTORY
                        | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
                        | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        return PendingIntent.getActivity(
                svc,
                6,
                intent,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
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

    /** 标题热区：暂停/恢复（接收器写偏好、Toast 并刷新卡片）。 */
    private static PendingIntent pauseResume(Service svc, boolean paused) {
        Intent intent =
                new Intent(svc, QuickEntryReceiver.class)
                        .setAction(
                                paused
                                        ? QuickEntryReceiver.ACTION_AUTO_RESUME
                                        : QuickEntryReceiver.ACTION_AUTO_PAUSE);
        return PendingIntent.getBroadcast(
                svc,
                paused ? 5 : 4,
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
