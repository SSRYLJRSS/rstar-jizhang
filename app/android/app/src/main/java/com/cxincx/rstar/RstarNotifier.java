package com.cxincx.rstar;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import android.os.Build;

import com.cxincx.rstar_flutter.R;

/** 自动记账通知（从服务类抽出，保证服务 ≤200 行；文案由 Rust 传入）。 */
final class RstarNotifier {

    private static final String CHANNEL_ID = "auto_bill";
    /** 草稿提醒单独一个渠道：用户静音「已记账」时不应连带吞掉待确认提醒。 */
    private static final String CHANNEL_ID_DRAFT = "auto_draft";
    private static final int NOTIFY_ID = 1;
    /**
     * 无障碍未运行时，草稿只能靠通知提醒（同 id，避免堆积）。
     *
     * <p>必须避开保活前台服务占用的通知 id：两者同在应用的通知管理器里，
     * id 相同会互相覆盖（草稿顶掉前台服务通知，或服务刷新时吞掉草稿）。
     */
    private static final int DRAFT_NOTIFY_ID = 3;

    private RstarNotifier() {}

    /**
     * 自动记账结果通知。
     *
     * <p>金额属于财务隐私：锁屏上只显示标题，正文放在私密版本里；收起通知栏后仍可
     * 在解锁状态下看到完整内容（{@link Notification#VISIBILITY_PRIVATE}）。
     */
    @SuppressWarnings("deprecation") // API < 26 分支的 Notification.Builder(Context)
    static void notifyAdded(Context ctx, String title, String text) {
        if (title == null || text == null) {
            return;
        }
        NotificationManager nm =
                (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) {
            return;
        }
        Notification.Builder b = builder(ctx, nm, CHANNEL_ID, R.string.auto_notifier_channel);
        if (b == null) {
            return;
        }
        b.setContentTitle(title)
                .setContentText(text)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion(ctx, title, CHANNEL_ID))
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true);
        try {
            nm.notify(NOTIFY_ID, b.build());
        } catch (RuntimeException e) {
            android.util.Log.w("RstarAutoDiag", "notify failed", e);
        }
    }

    /**
     * 无障碍服务未运行时的草稿提醒：悬浮窗不可见，至少让用户能点进 App 的草稿箱。
     * 正文不显示金额/商户。
     */
    static void notifyDraftPending(Context ctx) {
        NotificationManager nm =
                (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) {
            return;
        }
        String title = ctx.getString(R.string.auto_draft_pending_title);
        String text = ctx.getString(R.string.auto_draft_pending_text);
        Notification.Builder b = builder(ctx, nm, CHANNEL_ID_DRAFT, R.string.auto_notifier_draft_channel);
        if (b == null) {
            return;
        }
        android.content.Intent open =
                createLaunchIntent(ctx);
        b.setContentTitle(title)
                .setContentText(text)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion(ctx, title, CHANNEL_ID_DRAFT))
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setAutoCancel(true)
                .setOnlyAlertOnce(true);
        if (open != null) {
            b.setContentIntent(
                    android.app.PendingIntent.getActivity(
                            ctx,
                            0,
                            open,
                            android.app.PendingIntent.FLAG_IMMUTABLE
                                    | android.app.PendingIntent.FLAG_UPDATE_CURRENT));
        }
        try {
            nm.notify(DRAFT_NOTIFY_ID, b.build());
        } catch (RuntimeException e) {
            android.util.Log.w("RstarAutoDiag", "draft notify failed", e);
        }
    }

    @SuppressWarnings("deprecation")
    private static Notification.Builder builder(
            Context ctx, NotificationManager nm, String channelId, int nameRes) {
        if (Build.VERSION.SDK_INT >= 26) {
            // 渠道名固定，不能拿单条通知标题当名字：谁先创建渠道，名就被谁定死。
            NotificationChannel ch =
                    new NotificationChannel(
                            channelId,
                            ctx.getString(nameRes),
                            NotificationManager.IMPORTANCE_DEFAULT);
            nm.createNotificationChannel(ch);
            return new Notification.Builder(ctx, channelId);
        }
        return new Notification.Builder(ctx);
    }

    /** 锁屏/未解锁时展示的公开版本：只有标题，不含金额与商户。 */
    @SuppressWarnings("deprecation")
    private static Notification publicVersion(Context ctx, String title, String channelId) {
        Notification.Builder pub;
        if (Build.VERSION.SDK_INT >= 26) {
            pub = new Notification.Builder(ctx, channelId);
        } else {
            pub = new Notification.Builder(ctx);
        }
        return pub.setContentTitle(title)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .build();
    }

    private static android.content.Intent createLaunchIntent(Context ctx) {
        android.content.Intent i = ctx.getPackageManager().getLaunchIntentForPackage(
                ctx.getPackageName());
        return i == null ? null : i.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK);
    }
}
