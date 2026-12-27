package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.util.List;

/**
 * 无障碍可达性诊断（支付宝专项）。
 *
 * <p>只记录计数、窗口类型、类名/包名，绝不记录页面文本，避免账单原文落盘。
 * 用于回答两个问题：系统是否把我们当 accessibility tool；支付宝窗口是否
 * 出现在 {@code getWindows()} 里、根节点是否为 null。
 */
final class DiagProbe {

    private static long lastAt;

    private DiagProbe() {}

    static void aliEvent(
            RstarAccessibilityService svc,
            String pkg,
            String act,
            int type,
            int evTexts,
            boolean hasCd,
            boolean srcNull,
            String rootKind,
            int n) {
        long now = android.os.SystemClock.uptimeMillis();
        if (now - lastAt < 2000) {
            return;
        }
        lastAt = now;
        DiagLog.line(
                svc,
                "ali ev pkg="
                        + pkg
                        + " act="
                        + act
                        + " type="
                        + type
                        + " evtext="
                        + evTexts
                        + " cd="
                        + (hasCd ? 1 : 0)
                        + " src="
                        + (srcNull ? 0 : 1)
                        + " root="
                        + rootKind
                        + " n="
                        + n);
        windows(svc);
    }

    /** 枚举无障碍窗口列表：数量、类型、active/focused、layer、root 是否 null。 */
    static void windows(AccessibilityService svc) {
        try {
            windowsUnsafe(svc);
        } catch (RuntimeException e) {
            DiagLog.line(svc, "ali wins err=" + e.getClass().getSimpleName());
        }
    }

    private static void windowsUnsafe(AccessibilityService svc) {
        StringBuilder sb = new StringBuilder("ali wins=");
        List<AccessibilityWindowInfo> ws = null;
        try {
            ws = svc.getWindows();
        } catch (RuntimeException e) {
            ws = null;
        }
        sb.append(ws == null ? -1 : ws.size());

        AccessibilityNodeInfo active = null;
        try {
            active = svc.getRootInActiveWindow();
        } catch (RuntimeException e) {
            active = null;
        }
        sb.append("|activeRoot=").append(active == null ? 0 : 1);
        if (active != null) {
            CharSequence p = active.getPackageName();
            sb.append(",pkg=").append(p == null ? "" : p).append(",ch=").append(active.getChildCount());
            active.recycle();
        }

        if (ws != null) {
            for (AccessibilityWindowInfo w : ws) {
                if (w == null) {
                    continue;
                }
                sb.append("|w id=")
                        .append(w.getId())
                        .append(",type=")
                        .append(w.getType())
                        .append(",act=")
                        .append(w.isActive() ? 1 : 0)
                        .append(",foc=")
                        .append(w.isFocused() ? 1 : 0)
                        .append(",layer=")
                        .append(w.getLayer());
                AccessibilityNodeInfo r = null;
                try {
                    r = w.getRoot();
                } catch (RuntimeException e) {
                    r = null;
                }
                sb.append(",root=").append(r == null ? 0 : 1);
                if (r != null) {
                    CharSequence rp = r.getPackageName();
                    sb.append(",pkg=")
                            .append(rp == null ? "" : rp)
                            .append(",ch=")
                            .append(r.getChildCount());
                    r.recycle();
                }
                w.recycle();
            }
        }
        DiagLog.line(svc, sb.toString());
    }
}
