package com.cxincx.rstar;

import android.app.Notification;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;

/**
 * 通知文本抽取与过滤（纯数据，不含服务生命周期）。
 *
 * <p>先按白名单过滤包名，再读标题/正文：非白名单通知连字符串都不取。
 * 独立成类是为了让 {@link RstarNotificationListener} 只保留系统回调与线程胶水。
 */
final class NotificationPayload {

    /** 绝对陈年上限：首次授权时系统会重放历史通知，超过 10 分钟的不再处理。 */
    static final long MAX_AGE_MS = 10 * 60_000L;
    /**
     * 连接重放只取最近 2 分钟：支付通知通常很快被清掉；放得太宽会在无障碍
     * 已经记账、而监听刚重连时把同一笔再记一次。
     */
    static final long REPLAY_MAX_AGE_MS = 2 * 60_000L;
    /** 连接前 5 秒以前发布的通知视为连接时的重放，连接后新发的正常处理。 */
    static final long REPLAY_SLACK_MS = 5_000L;

    final String pkg;
    final String key;
    final String title;
    final String body;
    final long postedAt;

    private NotificationPayload(
            String pkg, String key, String title, String body, long postedAt) {
        this.pkg = pkg;
        this.key = key;
        this.title = title;
        this.body = body;
        this.postedAt = postedAt;
    }

    /**
     * 过滤并抽取一条通知；不满足条件返回 null。
     *
     * @param replay true = 连接时重放 active 通知，套用更短的陈年上限
     */
    static NotificationPayload from(
            StatusBarNotification sbn, String selfPkg, boolean replay, long connectedAtMs) {
        if (sbn == null) {
            return null;
        }
        try {
            String pkg = sbn.getPackageName();
            if (pkg == null || pkg.equals(selfPkg) || sbn.isOngoing()) {
                return null;
            }
            // 隐私：非白名单包连标题/正文都不读（白名单判断是内存级 JNI）。
            if (!RstarAccessibilityService.nativeIsWatchedPackage(pkg)) {
                return null;
            }
            Notification n = sbn.getNotification();
            if (n == null || (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) {
                return null;
            }
            long now = System.currentTimeMillis();
            long post = sbn.getPostTime();
            if (post <= 0) {
                post = now;
            }
            if (now - post > MAX_AGE_MS) {
                return null;
            }
            if (replay && now - post > REPLAY_MAX_AGE_MS) {
                return null;
            }
            if (!replay && connectedAtMs > 0 && post < connectedAtMs - REPLAY_SLACK_MS) {
                return null;
            }
            Bundle ex = n.extras;
            if (ex == null) {
                return null;
            }
            String title = str(ex.getCharSequence(Notification.EXTRA_TITLE));
            String body = bodyOf(ex);
            if (title.isEmpty() && body.isEmpty()) {
                return null;
            }
            String key = sbn.getKey();
            return new NotificationPayload(pkg, key == null ? "" : key, title, body, post);
        } catch (RuntimeException e) {
            // 通知在读取过程中被撤回/节点失效：跳过
            return null;
        }
    }

    /**
     * 合并通知正文：text / bigText / subText / textLines。
     *
     * <p>只取第一个非空字段会漏掉「text 是标题、bigText 才是完整金额」的通知；
     * 按行去重后以换行连接，Rust 侧再拆成多段文本。
     */
    private static String bodyOf(Bundle ex) {
        java.util.LinkedHashSet<String> lines = new java.util.LinkedHashSet<>();
        addLines(lines, ex.getCharSequence(Notification.EXTRA_TEXT));
        addLines(lines, ex.getCharSequence(Notification.EXTRA_BIG_TEXT));
        addLines(lines, ex.getCharSequence(Notification.EXTRA_SUB_TEXT));
        CharSequence[] textLines = ex.getCharSequenceArray(Notification.EXTRA_TEXT_LINES);
        if (textLines != null) {
            for (CharSequence line : textLines) {
                addLines(lines, line);
            }
        }
        return android.text.TextUtils.join("\n", lines);
    }

    private static void addLines(java.util.Set<String> out, CharSequence c) {
        if (c == null) {
            return;
        }
        for (String line : c.toString().split("\n")) {
            String t = line.trim();
            if (!t.isEmpty()) {
                out.add(t);
            }
        }
    }

    private static String str(CharSequence c) {
        return c == null ? "" : c.toString().trim();
    }
}
