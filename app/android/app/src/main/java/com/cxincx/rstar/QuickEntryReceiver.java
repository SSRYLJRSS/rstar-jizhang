package com.cxincx.rstar;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.widget.Toast;

import com.cxincx.rstar_flutter.R;

/**
 * 通知常驻栏的广播入口（ADR-0066 / ADR-0069）。
 *
 * <p>「+」走 {@link #ACTION_QUICK_ENTRY}；标题热区走暂停/恢复。三类动作都只接受
 * 应用自己 {@code PendingIntent} 的显式广播（{@code exported=false}、无
 * intent-filter）。广播主线程不做任何 SQLite/偏好写，统一经 {@link #IO} 串行执行；
 * {@code goAsync()} 保证进程在请求完成前不被系统回收。暂停/恢复完成后在主线程
 * Toast，避免用户点了标题却以为没反应。
 */
public final class QuickEntryReceiver extends BroadcastReceiver {

    /** 与 ServiceKeepAlive 的 PendingIntent 同值。 */
    static final String ACTION_QUICK_ENTRY = "com.cxincx.rstar.action.QUICK_ENTRY";
    static final String ACTION_AUTO_PAUSE = "com.cxincx.rstar.action.AUTO_PAUSE";
    static final String ACTION_AUTO_RESUME = "com.cxincx.rstar.action.AUTO_RESUME";

    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private static final java.util.concurrent.ExecutorService IO =
            java.util.concurrent.Executors.newSingleThreadExecutor(
                    r -> {
                        Thread t = new Thread(r, "rstar-quick-entry");
                        t.setDaemon(true);
                        return t;
                    });

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) {
            return;
        }
        String action = intent.getAction();
        if (ACTION_QUICK_ENTRY.equals(action)) {
            quickEntry(context);
        } else if (ACTION_AUTO_PAUSE.equals(action) || ACTION_AUTO_RESUME.equals(action)) {
            setPaused(context, ACTION_AUTO_PAUSE.equals(action));
        }
    }

    private void quickEntry(Context context) {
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

    private void setPaused(Context context, boolean paused) {
        final PendingResult pending = goAsync();
        final Context app = context.getApplicationContext();
        try {
            IO.execute(
                    () -> {
                        try {
                            AutoStateBridge.setPaused(app, paused);
                            MAIN.post(
                                    () ->
                                            Toast.makeText(
                                                            app,
                                                            paused
                                                                    ? R.string.auto_pause_toast
                                                                    : R.string.auto_resume_toast,
                                                            Toast.LENGTH_SHORT)
                                                    .show());
                        } catch (Throwable t) {
                            Log.w("RstarAutoDiag", "pause toggle failed", t);
                        } finally {
                            pending.finish();
                        }
                    });
        } catch (java.util.concurrent.RejectedExecutionException e) {
            pending.finish();
        }
    }
}
