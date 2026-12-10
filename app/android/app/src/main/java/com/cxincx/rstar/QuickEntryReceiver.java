package com.cxincx.rstar;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * 通知常驻栏「+」的广播入口（ADR-0066）。
 *
 * <p>{@code exported=false}：只有应用自己的 {@code PendingIntent} 能触发，外部应用
 * 无法借此拉面板。广播主线程不做任何 SQLite 操作，统一经 {@link #IO} 串行执行；
 * {@code goAsync()} 保证进程在请求完成前不被系统回收。
 */
public final class QuickEntryReceiver extends BroadcastReceiver {

    /** 与 ServiceKeepAlive 的 PendingIntent 同值。 */
    static final String ACTION_QUICK_ENTRY = "com.cxincx.rstar.action.QUICK_ENTRY";

    private static final java.util.concurrent.ExecutorService IO =
            java.util.concurrent.Executors.newSingleThreadExecutor(
                    r -> {
                        Thread t = new Thread(r, "rstar-quick-entry");
                        t.setDaemon(true);
                        return t;
                    });

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null || !ACTION_QUICK_ENTRY.equals(intent.getAction())) {
            return;
        }
        final PendingResult pending = goAsync();
        final Context app = context.getApplicationContext();
        try {
            IO.execute(
                    () -> {
                        try {
                            QuickEntry.request(app);
                        } catch (Throwable t) {
                            // Error（NoSuchMethodError/UnsatisfiedLinkError）不能带崩广播
                            Log.w("RstarAutoDiag", "quick entry request failed", t);
                        } finally {
                            pending.finish();
                        }
                    });
        } catch (java.util.concurrent.RejectedExecutionException e) {
            pending.finish();
        }
    }
}
