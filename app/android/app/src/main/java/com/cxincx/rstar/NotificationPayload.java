package com.cxincx.rstar;

import android.app.Notification;
import android.os.Bundle;
import android.service.notification.StatusBarNotification;
import java.util.ArrayList;
import java.util.LinkedHashSet;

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

    /** 开发者通道的完整通知字段（只在内存里组快照，不落盘）。 */
    static final class DevNotice {
        final String pkg;
        final String key;
        final long postedAtMs;
        final String title;
        final String text;
        final String bigText;
        final String subText;
        final String[] textLines;
        final String body;
        final String[] rstarTexts;

        DevNotice(
                String pkg,
                String key,
                long postedAtMs,
                String title,
                String text,
                String bigText,
                String subText,
                String[] textLines,
                String body,
                String[] rstarTexts) {
            this.pkg = pkg;
            this.key = key;
            this.postedAtMs = postedAtMs;
            this.title = title;
            this.text = text;
            this.bigText = bigText;
            this.subText = subText;
            this.textLines = textLines;
            this.body = body;
            this.rstarTexts = rstarTexts;
        }
    }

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
            // 隐私：非通知白名单包连标题/正文都不读（WatchedPackages 只读版本化快照）。
            if (!WatchedPackages.isNoticeWatched(pkg)) {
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
     * 开发者通知旁路：不套白名单与陈年上限，只排除自身/ongoing/group summary，
     * 并保留 text/bigText/subText/textLines 原始字段与线上同口径的合并正文。
     */
    static DevNotice devFrom(StatusBarNotification sbn, String selfPkg) {
        if (sbn == null) {
            return null;
        }
        try {
            String pkg = sbn.getPackageName();
            Notification n = sbn.getNotification();
            boolean groupSummary =
                    n != null && (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0;
            if (!DevNoticeFilter.shouldCapture(selfPkg, pkg, sbn.isOngoing(), groupSummary)) {
                return null;
            }
            Bundle ex = n == null ? null : n.extras;
            String title = ex == null ? "" : str(ex.getCharSequence(Notification.EXTRA_TITLE));
            String text = ex == null ? "" : str(ex.getCharSequence(Notification.EXTRA_TEXT));
            String bigText = ex == null ? "" : str(ex.getCharSequence(Notification.EXTRA_BIG_TEXT));
            String subText = ex == null ? "" : str(ex.getCharSequence(Notification.EXTRA_SUB_TEXT));
            ArrayList<String> lines = new ArrayList<>();
            if (ex != null) {
                CharSequence[] rawLines =
                        ex.getCharSequenceArray(Notification.EXTRA_TEXT_LINES);
                if (rawLines != null) {
                    for (CharSequence raw : rawLines) {
                        if (raw == null) {
                            continue;
                        }
                        for (String line : raw.toString().split("\n")) {
                            String trimmed = line.trim();
                            if (!trimmed.isEmpty()) {
                                lines.add(trimmed);
                            }
                        }
                    }
                }
            }
            String body = ex == null ? "" : bodyOf(ex);
            LinkedHashSet<String> textSet = new LinkedHashSet<>();
            if (!title.isEmpty()) {
                textSet.add(title);
            }
            if (!body.isEmpty()) {
                for (String line : body.split("\n")) {
                    String trimmed = line.trim();
                    if (!trimmed.isEmpty()) {
                        textSet.add(trimmed);
                    }
                }
            }
            long post = sbn.getPostTime();
            if (post <= 0) {
                post = System.currentTimeMillis();
            }
            String key = sbn.getKey();
            return new DevNotice(
                    pkg,
                    key == null ? "" : key,
                    post,
                    title,
                    text,
                    bigText,
                    subText,
                    lines.toArray(new String[0]),
                    body,
                    textSet.toArray(new String[0]));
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
