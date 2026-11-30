package com.cxincx.xxjzrs;

import android.accessibilityservice.AccessibilityService;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.os.Build;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;

/**
 * 自动记账无障碍桩（≤150 行，改动需走 ADR，见 AGENTS.md §7）。
 * 采集叶子节点文本后整体交给 Rust（libxxjz_android.so），Java 侧不做任何解析；
 * Rust 入库成功后回调 {@link #notifyAdded} 发系统通知（文案由 Rust 传入）。
 */
public class XxjzAccessibilityService extends AccessibilityService {

    static {
        System.loadLibrary("xxjz_android");
    }

    private static final int MAX_TEXTS = 200;
    private static final int MAX_DEPTH = 40;
    /** 通知渠道 id（ASCII 标识，非用户可见文案；显示名由 Rust 传入）。 */
    private static final String CHANNEL_ID = "auto_bill";
    /** 通知 id（单一自动记账通知，后到覆盖）。 */
    private static final int NOTIFY_ID = 1;

    @Override
    public void onAccessibilityEvent(AccessibilityEvent ev) {
        if (ev == null) {
            return;
        }
        CharSequence pkgCs = ev.getPackageName();
        CharSequence clsCs = ev.getClassName();
        String pkg = pkgCs == null ? "" : pkgCs.toString();
        String cls = clsCs == null ? "" : clsCs.toString();

        ArrayList<String> texts = new ArrayList<>();
        AccessibilityNodeInfo root = ev.getSource();
        if (root != null) {
            collect(root, texts, 0);
            root.recycle();
        }
        long nowMs = System.currentTimeMillis();
        int hour = java.util.Calendar.getInstance().get(java.util.Calendar.HOUR_OF_DAY);
        nativeOnEvent(pkg, cls, nowMs, hour, texts.toArray(new String[0]));
    }

    private static void collect(AccessibilityNodeInfo node, ArrayList<String> out, int depth) {
        if (node == null || depth > MAX_DEPTH || out.size() >= MAX_TEXTS) {
            return;
        }
        CharSequence t = node.getText();
        if (t == null) {
            t = node.getContentDescription();
        }
        if (t != null && t.length() > 0) {
            String s = t.toString().trim();
            if (!s.isEmpty()) {
                out.add(s);
            }
        }
        for (int i = 0; i < node.getChildCount(); i++) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child != null) {
                collect(child, out, depth + 1);
                child.recycle();
            }
        }
    }

    /** 由 Rust 实现（实例方法：Rust 侧经 this 取 filesDir 并回调 notifyAdded）。
     * 返回 true 表示本次页面已消费（用于调试与日志）。 */
    private native boolean nativeOnEvent(String pkg, String activity, long nowMs, int hour,
            String[] texts);

    /** Rust 入库成功（或转账跳过）后回调：发系统通知。
     * 渠道在 API 26+ 按需创建；标题/正文均由 Rust 传入，Java 侧不写死文案。 */
    @SuppressWarnings("deprecation") // API < 26 分支的 Notification.Builder(Context)
    public void notifyAdded(String title, String text) {
        if (title == null || text == null) {
            return;
        }
        NotificationManager nm =
                (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm == null) {
            return;
        }
        Notification.Builder b;
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel ch = new NotificationChannel(CHANNEL_ID, title,
                    NotificationManager.IMPORTANCE_DEFAULT);
            nm.createNotificationChannel(ch);
            b = new Notification.Builder(this, CHANNEL_ID);
        } else {
            b = new Notification.Builder(this);
        }
        b.setContentTitle(title)
                .setContentText(text)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setAutoCancel(true);
        try {
            nm.notify(NOTIFY_ID, b.build());
        } catch (RuntimeException e) {
            android.util.Log.w("XxjzAuto", "notify failed", e);
        }
    }

    @Override
    public void onInterrupt() {
        // no-op
    }
}
