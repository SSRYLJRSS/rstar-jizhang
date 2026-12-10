package com.cxincx.rstar;

import android.content.Context;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.FileWriter;
import java.util.function.BiConsumer;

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

    // 导出结果码：成功时 path 非空，失败时 path 为空、这里给出原因。
    static final String EXPORT_OK = "ok";
    static final String EXPORT_NO_LOG = "no_log";
    static final String EXPORT_NO_DIR = "no_external_dir";
    static final String EXPORT_COPY_FAILED = "copy_failed";
    static final String EXPORT_UNAVAILABLE = "unavailable";
    private static final String EXPORT_FILE = "rstar_diag_export.log";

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

    /**
     * 把日志复制到应用 cache，供 SAF 另存（不申请存储权限）。
     *
     * <p>复制排在写线程队列末尾：调用前已排队的日志先落盘，导出的内容包含
     * 刚发生的事件。结果经 [cb] 回传——成功时 path 非空且错误码为
     * {@link #EXPORT_OK}，失败时 path 为空并带明确错误码，绝不抛给调用方。
     */
    static void export(Context ctx, BiConsumer<String, String> cb) {
        if (cb == null) {
            return;
        }
        Context app = ctx == null ? null : ctx.getApplicationContext();
        if (app == null) {
            cb.accept(null, EXPORT_UNAVAILABLE);
            return;
        }
        final Context target = app;
        try {
            WRITER.execute(
                    () -> {
                        String path = null;
                        String error;
                        File dest = null;
                        try {
                            File dir = target.getExternalFilesDir(null);
                            File cache = target.getCacheDir();
                            dest = cache == null ? null : new File(cache, EXPORT_FILE);
                            if (dir == null) {
                                error = EXPORT_NO_DIR;
                            } else {
                                File src = new File(dir, FILE);
                                if (!src.isFile() || src.length() == 0) {
                                    // 不导出空壳文件，避免「导出成功」却打不开
                                    if (dest != null) {
                                        //noinspection ResultOfMethodCallIgnored
                                        dest.delete();
                                    }
                                    error = EXPORT_NO_LOG;
                                } else if (dest == null) {
                                    error = EXPORT_COPY_FAILED;
                                } else {
                                    copy(src, dest);
                                    path = dest.getAbsolutePath();
                                    error = EXPORT_OK;
                                }
                            }
                        } catch (Exception e) {
                            if (dest != null) {
                                //noinspection ResultOfMethodCallIgnored
                                dest.delete();
                            }
                            path = null;
                            error = EXPORT_COPY_FAILED;
                        }
                        cb.accept(path, error);
                    });
        } catch (java.util.concurrent.RejectedExecutionException e) {
            // 进程正在退出：明确回错误码，不让调用方一直等结果
            cb.accept(null, EXPORT_UNAVAILABLE);
        }
    }

    private static void copy(File src, File dest) throws java.io.IOException {
        try (FileInputStream in = new FileInputStream(src);
                FileOutputStream out = new FileOutputStream(dest)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) != -1) {
                out.write(buf, 0, n);
            }
            out.flush();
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
