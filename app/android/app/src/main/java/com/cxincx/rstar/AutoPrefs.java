package com.cxincx.rstar;

import android.content.Context;
import android.content.SharedPreferences;

/**
 * 通知栏入口/暂停/自动态镜像的设备本地偏好（ADR-0069）。
 *
 * <p>文件单独命名为 {@code auto_prefs}，并在系统备份规则里排除：入口与暂停是
 * 本机通知状态，被自动备份带到新设备会出现「新设备默认暂停/入口关闭」的意外。
 * 自动记账真正是否生效只由 Rust {@code configs.auto_bookkeeping} 决定，
 * {@link #KEY_AUTO_MIRROR} 只是给卡片显示用的三态镜像，永不参与门控。
 */
final class AutoPrefs {

    private static final String NAME = "auto_prefs";
    private static final String KEY_ENTRY = "entry_enabled";
    private static final String KEY_PAUSED = "paused";
    private static final String KEY_AUTO_MIRROR = "auto_enabled";
    private static final String KEY_NOTIF_ASKED = "notif_asked";

    /** 镜像未知：还没从 Rust 同步过，卡片只显示中性标题。 */
    static final int AUTO_UNKNOWN = -1;
    /** 镜像：自动记账关闭。 */
    static final int AUTO_OFF = 0;
    /** 镜像：自动记账开启。 */
    static final int AUTO_ON = 1;

    private AutoPrefs() {}

    private static SharedPreferences prefs(Context ctx) {
        return ctx.getApplicationContext()
                .getSharedPreferences(NAME, Context.MODE_PRIVATE);
    }

    /** 入口缺失按开：老用户升级后卡片与「+」不能凭空消失。 */
    static boolean entryEnabled(Context ctx) {
        return prefs(ctx).getBoolean(KEY_ENTRY, true);
    }

    static void setEntryEnabled(Context ctx, boolean enabled) {
        prefs(ctx).edit().putBoolean(KEY_ENTRY, enabled).apply();
    }

    static boolean paused(Context ctx) {
        return prefs(ctx).getBoolean(KEY_PAUSED, false);
    }

    static void setPaused(Context ctx, boolean paused) {
        prefs(ctx).edit().putBoolean(KEY_PAUSED, paused).apply();
    }

    static int autoEnabled(Context ctx) {
        int value = prefs(ctx).getInt(KEY_AUTO_MIRROR, AUTO_UNKNOWN);
        // 越界值（旧版本/损坏）按未知处理，卡片显示中性标题。
        return value == AUTO_OFF || value == AUTO_ON ? value : AUTO_UNKNOWN;
    }

    static void setAutoEnabled(Context ctx, int value) {
        int safe = value == AUTO_OFF || value == AUTO_ON ? value : AUTO_UNKNOWN;
        prefs(ctx).edit().putInt(KEY_AUTO_MIRROR, safe).apply();
    }

    static boolean notifAsked(Context ctx) {
        return prefs(ctx).getBoolean(KEY_NOTIF_ASKED, false);
    }

    static void setNotifAsked(Context ctx, boolean asked) {
        prefs(ctx).edit().putBoolean(KEY_NOTIF_ASKED, asked).apply();
    }
}
