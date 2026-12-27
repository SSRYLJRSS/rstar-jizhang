package com.cxincx.rstar;

import android.content.Context;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.TextView;
import android.widget.Toast;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * 截图 OCR 结果反馈小横幅（ADR-0079）。
 *
 * <p>HyperOS 等系统对后台/无障碍服务的 Toast 可能不展示，结果改用无障碍服务的
 * {@code TYPE_ACCESSIBILITY_OVERLAY} 小横幅；只在无障碍服务未连接时退回 Toast。
 * 文案只取结果资源键，不带金额/商户/单号；每次开始新识别、截图前、服务销毁时移除，
 * 避免旧横幅被截进下一次 OCR。
 */
final class OcrFeedback {

    private static final long HIDE_DELAY_MS = 2500L;
    private static final long CLEAR_WAIT_MS = 400L;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private static WindowManager sWindowManager;
    private static View sView;
    private static Runnable sHideTask;
    private static long sGeneration;

    private OcrFeedback() {}

    /** 主线程立即移除；其它线程投递到主线程移除。 */
    static void clear() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            clearOnMain();
        } else {
            MAIN.post(OcrFeedback::clearOnMain);
        }
    }

    /** 截图/OCR 工作线程用：等主线程确认旧横幅已移除，避免旧反馈进入截图。 */
    static void clearBlocking() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            clearOnMain();
            return;
        }
        final CountDownLatch latch = new CountDownLatch(1);
        MAIN.post(
                () -> {
                    clearOnMain();
                    latch.countDown();
                });
        try {
            latch.await(CLEAR_WAIT_MS, TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /** 显示结果小横幅；无障碍服务不可用或加窗失败时退回 Toast。 */
    static void show(Context app, int resId) {
        if (app == null || resId == 0) {
            return;
        }
        final Context target = app.getApplicationContext() == null
                ? app
                : app.getApplicationContext();
        final String text;
        try {
            text = target.getString(resId);
        } catch (Throwable ignored) {
            return;
        }
        if (text == null || text.isEmpty()) {
            return;
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            showOnMain(target, text);
        } else {
            MAIN.post(() -> showOnMain(target, text));
        }
    }

    private static void showOnMain(Context app, String text) {
        clearOnMain();
        RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null) {
            showToastFallback(app, text);
            return;
        }
        try {
            WindowManager wm = (WindowManager) svc.getSystemService(Context.WINDOW_SERVICE);
            if (wm == null) {
                showToastFallback(app, text);
                return;
            }
            TextView view = new TextView(svc);
            view.setText(text);
            view.setTextColor(0xFFFFFFFF);
            view.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
            view.setGravity(Gravity.CENTER);
            view.setMaxLines(2);
            view.setEllipsize(TextUtils.TruncateAt.END);
            int padH = dp(svc, 18);
            int padV = dp(svc, 10);
            view.setPadding(padH, padV, padH, padV);
            GradientDrawable background = new GradientDrawable();
            background.setColor(0xE61F2329);
            background.setCornerRadius(dp(svc, 22));
            view.setBackground(background);
            view.setElevation(dp(svc, 6));

            WindowManager.LayoutParams params = new WindowManager.LayoutParams(
                    WindowManager.LayoutParams.WRAP_CONTENT,
                    WindowManager.LayoutParams.WRAP_CONTENT,
                    WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                            | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                            | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                    PixelFormat.TRANSLUCENT);
            params.gravity = Gravity.TOP | Gravity.CENTER_HORIZONTAL;
            params.y = dp(svc, 72);
            wm.addView(view, params);
            sWindowManager = wm;
            sView = view;
            final long generation = ++sGeneration;
            sHideTask = () -> {
                if (generation == sGeneration) {
                    clearOnMain();
                }
            };
            MAIN.postDelayed(sHideTask, HIDE_DELAY_MS);
        } catch (Throwable ignored) {
            showToastFallback(app, text);
        }
    }

    private static void clearOnMain() {
        ++sGeneration;
        if (sHideTask != null) {
            MAIN.removeCallbacks(sHideTask);
            sHideTask = null;
        }
        View view = sView;
        WindowManager wm = sWindowManager;
        sView = null;
        sWindowManager = null;
        if (view != null && wm != null) {
            try {
                wm.removeViewImmediate(view);
            } catch (Throwable ignored) {
                // 服务已销毁或窗口已移除：忽略。
            }
        }
    }

    private static void showToastFallback(Context app, String text) {
        if (app == null || text == null || text.isEmpty()) {
            return;
        }
        try {
            Toast.makeText(app, text, Toast.LENGTH_SHORT).show();
        } catch (Throwable ignored) {
            // 无法反馈不影响记账链路。
        }
    }

    private static int dp(Context ctx, int value) {
        return Math.round(
                value * ctx.getResources().getDisplayMetrics().density);
    }
}
