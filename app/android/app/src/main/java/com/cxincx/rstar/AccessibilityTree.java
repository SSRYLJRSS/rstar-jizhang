package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.util.List;

/**
 * 取树兜底：事件源 → 活动窗口根 → 活动应用窗口根。
 *
 * <p>原实现只用 {@code ev.getSource()}，事件源为 null/不完整时整页丢失；
 * 这里先尝试事件源，再退回活动窗口根，并校验根节点包名，避免读到输入法/系统窗口。
 *
 * <p>所有权：传入的 {@code src} 由本类接管；返回的根由调用方 {@code recycle()}。
 * 所有系统调用都包 {@code RuntimeException}，防止节点失效/窗口销毁把服务打崩。
 */
final class AccessibilityTree {

    private AccessibilityTree() {}

    static AccessibilityNodeInfo resolve(
            AccessibilityService svc,
            AccessibilityNodeInfo src,
            String expectedPkg) {
        return resolve(svc, src, expectedPkg, null);
    }

    /**
     * 同上；`usedSource[0]` 回填是否直接采用了事件源（而非活动窗口根）。
     * 调用方据此判断“事件源太小”时是否需要再补一次窗口根。
     */
    static AccessibilityNodeInfo resolve(
            AccessibilityService svc,
            AccessibilityNodeInfo src,
            String expectedPkg,
            boolean[] usedSource) {
        if (usedSource != null) {
            usedSource[0] = false;
        }
        // 事件源通常离内容最近（例如 RecyclerView），层级浅、文本全；
        // 改用窗口根会多出 DecorView 包装层，可能撞上采集深度上限、只剩少量文本。
        if (usable(src, expectedPkg)) {
            if (usedSource != null) {
                usedSource[0] = true;
            }
            return src;
        }
        recycle(src);

        AccessibilityNodeInfo root = activeRoot(svc, expectedPkg);
        if (root != null) {
            return root;
        }

        List<AccessibilityWindowInfo> windows = null;
        try {
            // 连接未建立/服务销毁时 AOSP 可能返回 null
            windows = svc.getWindows();
        } catch (RuntimeException e) {
            windows = null;
        }
        if (windows == null) {
            return null;
        }
        for (AccessibilityWindowInfo w : windows) {
            if (w == null) {
                continue;
            }
            try {
                if (w.getType() == AccessibilityWindowInfo.TYPE_APPLICATION && w.isActive()) {
                    AccessibilityNodeInfo r = w.getRoot();
                    if (usable(r, expectedPkg)) {
                        return r;
                    }
                    recycle(r);
                }
            } catch (RuntimeException e) {
                // 窗口已销毁：换下一个
            } finally {
                try {
                    w.recycle();
                } catch (RuntimeException e) {
                    // API 33+ no-op；低版本池化对象，回收失败不影响结果
                }
            }
        }
        return null;
    }

    /** 活动窗口根（包名校验通过才返回）；失败返回 null。所有权归调用方。 */
    static AccessibilityNodeInfo activeRoot(AccessibilityService svc, String expectedPkg) {
        AccessibilityNodeInfo root = null;
        try {
            root = svc.getRootInActiveWindow();
        } catch (RuntimeException e) {
            root = null;
        }
        if (usable(root, expectedPkg)) {
            return root;
        }
        recycle(root);
        return null;
    }

    private static boolean usable(AccessibilityNodeInfo n, String expectedPkg) {
        if (n == null) {
            return false;
        }
        try {
            CharSequence p = n.getPackageName();
            if (p != null && !expectedPkg.contentEquals(p)) {
                return false;
            }
            return n.getChildCount() > 0
                    || n.getText() != null
                    || n.getContentDescription() != null;
        } catch (RuntimeException e) {
            return false;
        }
    }

    private static void recycle(AccessibilityNodeInfo n) {
        if (n == null) {
            return;
        }
        try {
            n.recycle();
        } catch (RuntimeException e) {
            // 已回收/失效：忽略
        }
    }
}
