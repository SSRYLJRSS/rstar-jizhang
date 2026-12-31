package com.cxincx.rstar;

import android.content.Context;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.WindowManager;
import android.widget.TextView;
import android.widget.Toast;
import com.cxincx.rstar_flutter.R;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * 开发者采样通道的免权悬浮胶囊。
 *
 * <p>挂在无障碍服务的 {@code TYPE_ACCESSIBILITY_OVERLAY} 上（不申请
 * {@code SYSTEM_ALERT_WINDOW}）：单击采 a11y、长按采 OCR、拖动后贴边。
 * 无障碍服务未连接时只给 Toast 提示，不崩溃；OCR 截屏前先隐藏胶囊，避免把自己
 * 采进画面。
 */
final class DevCaptureOverlay {

    private static final int COLOR_BG = 0x99000000;
    private static final int COLOR_OK = 0xCC1B7F3B;
    private static final int COLOR_ERR = 0xCCB3261E;
    private static final long FLASH_MS = 1600L;
    private static final long LONG_PRESS_MS = 500L;
    private static final long CLEAR_WAIT_MS = 500L;

    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private static volatile TextView sView;
    private static WindowManager sWindowManager;
    private static WindowManager.LayoutParams sParams;
    private static boolean sHiddenForCapture;
    private static Runnable sResetRunnable;
    private static Runnable sLongPressRunnable;

    private DevCaptureOverlay() {}

    static boolean isAttached() {
        return sView != null;
    }

    static void show(final Context app) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            showOnMain(app);
        } else {
            MAIN.post(() -> showOnMain(app));
        }
    }

    private static void showOnMain(Context app) {
        if (!DevCaptureBridge.isEnabled()) {
            return;
        }
        RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null || !RstarAccessibilityService.isRunning()) {
            toast(app, R.string.dev_capsule_no_accessibility);
            return;
        }
        if (sView != null) {
            if (!sHiddenForCapture && sView.getVisibility() != View.VISIBLE) {
                sView.setVisibility(View.VISIBLE);
            }
            return;
        }
        try {
            WindowManager wm = (WindowManager) svc.getSystemService(Context.WINDOW_SERVICE);
            if (wm == null) {
                toast(app, R.string.dev_capsule_no_accessibility);
                return;
            }
            TextView view = new TextView(svc);
            view.setText(R.string.dev_capsule_label);
            view.setContentDescription(svc.getString(R.string.dev_capsule_label));
            view.setTextColor(0xFFFFFFFF);
            view.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f);
            view.setGravity(Gravity.CENTER);
            view.setPadding(dp(svc, 16), dp(svc, 8), dp(svc, 16), dp(svc, 8));
            view.setBackground(pill(svc, COLOR_BG));
            view.setElevation(dp(svc, 6));

            WindowManager.LayoutParams params =
                    new WindowManager.LayoutParams(
                            WindowManager.LayoutParams.WRAP_CONTENT,
                            WindowManager.LayoutParams.WRAP_CONTENT,
                            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                                    | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                                    | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
                            PixelFormat.TRANSLUCENT);
            params.gravity = Gravity.TOP | Gravity.START;
            params.x = dp(svc, 12);
            params.y = dp(svc, 160);
            sParams = params;

            final int slop = ViewConfiguration.get(svc).getScaledTouchSlop();
            final float[] down = new float[2];
            final int[] start = new int[2];
            final boolean[] dragging = new boolean[1];
            final boolean[] longFired = new boolean[1];
            view.setOnTouchListener(
                    (v, ev) -> {
                        if (sParams == null) {
                            return false;
                        }
                        switch (ev.getActionMasked()) {
                            case MotionEvent.ACTION_DOWN:
                                down[0] = ev.getRawX();
                                down[1] = ev.getRawY();
                                start[0] = sParams.x;
                                start[1] = sParams.y;
                                dragging[0] = false;
                                longFired[0] = false;
                                cancelLongPress();
                                sLongPressRunnable =
                                        () -> {
                                            if (dragging[0]) {
                                                return;
                                            }
                                            longFired[0] = true;
                                            v.performHapticFeedback(
                                                    HapticFeedbackConstants.LONG_PRESS);
                                            DevCaptureBridge.captureFromOverlay(
                                                    v.getContext(), true);
                                        };
                                MAIN.postDelayed(sLongPressRunnable, LONG_PRESS_MS);
                                return true;
                            case MotionEvent.ACTION_MOVE:
                                float dx = ev.getRawX() - down[0];
                                float dy = ev.getRawY() - down[1];
                                if (!dragging[0]
                                        && (Math.abs(dx) > slop || Math.abs(dy) > slop)) {
                                    dragging[0] = true;
                                    cancelLongPress();
                                }
                                if (dragging[0]) {
                                    sParams.x = start[0] + Math.round(dx);
                                    sParams.y = start[1] + Math.round(dy);
                                    clampParams(svc, sParams, v);
                                    try {
                                        sWindowManager.updateViewLayout(v, sParams);
                                    } catch (Throwable ignored) {
                                        // 视图已被移除：忽略拖动更新。
                                    }
                                }
                                return true;
                            case MotionEvent.ACTION_UP:
                                cancelLongPress();
                                if (dragging[0]) {
                                    snapToEdge(svc, v);
                                } else if (!longFired[0]) {
                                    v.performClick();
                                }
                                return true;
                            case MotionEvent.ACTION_CANCEL:
                                cancelLongPress();
                                return true;
                            default:
                                return false;
                        }
                    });
            view.setOnClickListener(
                    v -> DevCaptureBridge.captureFromOverlay(v.getContext(), false));

            wm.addView(view, params);
            sWindowManager = wm;
            sView = view;
            sHiddenForCapture = false;
        } catch (Throwable t) {
            toast(app, R.string.dev_capsule_no_accessibility);
        }
    }

    static void dismiss() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            dismissOnMain();
        } else {
            MAIN.post(DevCaptureOverlay::dismissOnMain);
        }
    }

    private static void dismissOnMain() {
        cancelLongPress();
        if (sResetRunnable != null) {
            MAIN.removeCallbacks(sResetRunnable);
            sResetRunnable = null;
        }
        TextView view = sView;
        WindowManager wm = sWindowManager;
        boolean attached = view != null && !sHiddenForCapture;
        sView = null;
        sWindowManager = null;
        sParams = null;
        sHiddenForCapture = false;
        if (attached && view != null && wm != null) {
            try {
                wm.removeViewImmediate(view);
            } catch (Throwable ignored) {
                // 服务已销毁或窗口已移除：忽略。
            }
        }
    }

    static void hideForCaptureBlocking() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            hideOnMain();
            return;
        }
        final CountDownLatch latch = new CountDownLatch(1);
        MAIN.post(
                () -> {
                    hideOnMain();
                    latch.countDown();
                });
        try {
            latch.await(CLEAR_WAIT_MS, TimeUnit.MILLISECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private static void hideOnMain() {
        cancelLongPress();
        TextView view = sView;
        WindowManager wm = sWindowManager;
        if (view != null && wm != null && !sHiddenForCapture) {
            sHiddenForCapture = true;
            try {
                wm.removeViewImmediate(view);
            } catch (Throwable ignored) {
                // 窗口已移除：继续按已隐藏处理。
            }
        }
    }

    static void restoreAfterCapture() {
        MAIN.post(
                () -> {
                    TextView view = sView;
                    if (view != null && sHiddenForCapture && DevCaptureBridge.isEnabled()) {
                        reattachOnMain();
                    }
                });
    }

    private static void reattachOnMain() {
        TextView view = sView;
        WindowManager wm = sWindowManager;
        if (view == null || wm == null) {
            sHiddenForCapture = false;
            return;
        }
        if (sHiddenForCapture) {
            try {
                if (sParams != null) {
                    wm.addView(view, sParams);
                }
            } catch (Throwable ignored) {
                // 无障碍服务已断开：胶囊随服务销毁，不在这里崩溃。
            }
            sHiddenForCapture = false;
        }
    }

    static void flashSuccess(String text) {
        flash(false, text);
    }

    static void flashError(String text) {
        flash(true, text);
    }

    private static void flash(boolean error, final String text) {
        if (text == null || text.isEmpty()) {
            return;
        }
        MAIN.post(() -> flashOnMain(error, text));
    }

    private static void flashOnMain(boolean error, String text) {
        final TextView view = sView;
        if (view == null) {
            return;
        }
        if (sResetRunnable != null) {
            MAIN.removeCallbacks(sResetRunnable);
            sResetRunnable = null;
        }
        if (sHiddenForCapture) {
            reattachOnMain();
        }
        view.setText(text);
        view.setBackground(pill(view.getContext(), error ? COLOR_ERR : COLOR_OK));
        sResetRunnable =
                () -> {
                    if (sView == view) {
                        resetAppearance(view);
                    }
                };
        MAIN.postDelayed(sResetRunnable, FLASH_MS);
    }

    private static void resetAppearance(TextView view) {
        if (view == null) {
            return;
        }
        view.setText(R.string.dev_capsule_label);
        view.setBackground(pill(view.getContext(), COLOR_BG));
    }

    private static void cancelLongPress() {
        if (sLongPressRunnable != null) {
            MAIN.removeCallbacks(sLongPressRunnable);
            sLongPressRunnable = null;
        }
    }

    private static void clampParams(
            Context ctx, WindowManager.LayoutParams params, View view) {
        int screenW = ctx.getResources().getDisplayMetrics().widthPixels;
        int screenH = ctx.getResources().getDisplayMetrics().heightPixels;
        int width = view.getWidth() > 0 ? view.getWidth() : dp(ctx, 72);
        int height = view.getHeight() > 0 ? view.getHeight() : dp(ctx, 40);
        int margin = dp(ctx, 4);
        params.x = Math.max(margin, Math.min(params.x, Math.max(margin, screenW - width - margin)));
        params.y = Math.max(margin, Math.min(params.y, Math.max(margin, screenH - height - margin)));
    }

    private static void snapToEdge(Context ctx, View view) {
        if (sParams == null || sWindowManager == null) {
            return;
        }
        int screenW = ctx.getResources().getDisplayMetrics().widthPixels;
        int width = view.getWidth() > 0 ? view.getWidth() : dp(ctx, 72);
        int margin = dp(ctx, 4);
        if (sParams.x + width / 2 < screenW / 2) {
            sParams.x = margin;
        } else {
            sParams.x = Math.max(margin, screenW - width - margin);
        }
        clampParams(ctx, sParams, view);
        try {
            sWindowManager.updateViewLayout(view, sParams);
        } catch (Throwable ignored) {
            // 视图已移除：忽略贴边更新。
        }
    }

    private static GradientDrawable pill(Context ctx, int color) {
        GradientDrawable background = new GradientDrawable();
        background.setColor(color);
        background.setCornerRadius(dp(ctx, 18));
        return background;
    }

    private static void toast(Context ctx, int resId) {
        if (ctx == null) {
            return;
        }
        try {
            Context app = ctx.getApplicationContext();
            Toast.makeText(app == null ? ctx : app, resId, Toast.LENGTH_SHORT).show();
        } catch (Throwable ignored) {
            // 无法提示不影响主流程。
        }
    }

    private static int dp(Context ctx, int value) {
        return Math.round(value * ctx.getResources().getDisplayMetrics().density);
    }
}
