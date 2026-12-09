package com.cxincx.rstar;

import android.content.Context;
import java.io.File;
import java.io.FileWriter;

/**
 * 本地诊断日志：logcat 被 ROM 关闭时的兜底通道。
 *
 * <p>只写计数/命中/异常类型，不写账单原文；落在应用外部私有目录
 * （/sdcard/Android/data/<pkg>/files/rstar_diag.log），可用 adb pull 读取。
 *
 * <p>写盘在单线程里串行做：调用点包括无障碍 onServiceConnected 这类主线程回调，
 * 同步写外部存储会 jank，甚至在外置存储慢/未挂载时 ANR。
 */
final class DiagLog {

    private static final String FILE = "rstar_diag.log";
    private static final long MAX_BYTES = 256 * 1024;

    private static final java.util.concurrent.ExecutorService WRITER =
            java.util.concurrent.Executors.newSingleThreadExecutor(
                    r -> {
                        Thread t = new Thread(r, "rstar-diag");
                        t.setDaemon(true);
                        return t;
                    });

    private DiagLog() {}

    static void line(Context ctx, String msg) {
        if (ctx == null || msg == null) {
            return;
        }
        Context app = ctx.getApplicationContext();
        if (app == null) {
            return;
        }
        try {
            WRITER.execute(() -> write(app, msg));
        } catch (java.util.concurrent.RejectedExecutionException ignored) {
            // 进程正在退出：诊断丢失可接受
        }
    }

    private static void write(Context ctx, String msg) {
        try {
            File dir = ctx.getExternalFilesDir(null);
            if (dir == null) {
                return;
            }
            File f = new File(dir, FILE);
            if (f.length() > MAX_BYTES) {
                // 简单轮转：超限就清空，诊断不需要历史
                //noinspection ResultOfMethodCallIgnored
                f.delete();
            }
            try (FileWriter w = new FileWriter(f, true)) {
                w.write(System.currentTimeMillis() + " " + msg + "\n");
            }
        } catch (Exception ignored) {
            // 诊断失败不影响业务
        }
    }
}
