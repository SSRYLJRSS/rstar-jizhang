package com.cxincx.rstar;

import android.content.Context;
import android.graphics.Rect;
import android.os.Build;
import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import com.cxincx.rstar_flutter.R;
import java.util.ArrayList;
import java.util.List;

/**
 * 开发者采样通道的无障碍完整树快照（后台线程执行）。
 *
 * <p>同一 root 上先按线上规则产 {@code rstarTexts[]}（12 层普通页/24 层红包页、
 * 最多 80 条），再按调用方指定的深度与节点上限收集完整 {@code nodes[]}，便于对照
 * 「完整节点」与「线上真实可见」。遍历受 800ms 软限时保护，节点失效不拖垮整棵树；
 * 页面文本只在内存中组装成快照，不落盘。
 */
final class DevAccessibilityDump {

    static final String ROOT_ACTIVE_WINDOW = "active_window";
    static final String ROOT_APPLICATION_WINDOW = "application_window";
    static final String ROOT_NONE = "none";

    private DevAccessibilityDump() {}

    static final class Node {
        final int depth;
        final String text;
        final String contentDescription;
        final String hint;
        final String viewId;
        final String className;
        final int[] bounds;
        final boolean visible;

        Node(
                int depth,
                String text,
                String contentDescription,
                String hint,
                String viewId,
                String className,
                int[] bounds,
                boolean visible) {
            this.depth = depth;
            this.text = text;
            this.contentDescription = contentDescription;
            this.hint = hint;
            this.viewId = viewId;
            this.className = className;
            this.bounds = bounds;
            this.visible = visible;
        }
    }

    static final class Snapshot {
        boolean ok;
        String error;
        String message;
        long capturedAtMs;
        String pkg = "";
        String activity = "";
        String rootKind = ROOT_NONE;
        int depthUsed = DevCaptureConfig.DEFAULT_DEPTH;
        int maxDepth = DevCaptureConfig.MAX_DEPTH;
        int maxDepthReached;
        int maxNodes = DevCaptureConfig.DEFAULT_MAX_NODES;
        int rstarDepthLimit = AccessibilityTexts.MAX_DEPTH;
        boolean rstarTruncated;
        boolean truncated;
        boolean nodesTruncated;
        String reason = DevDumpPolicy.REASON_OK;
        boolean watched;
        String serviceClass = "";
        boolean isAccessibilityTool;
        ArrayList<String> rstarTexts = new ArrayList<>();
        ArrayList<Node> nodes = new ArrayList<>();
    }

    private static final class WalkState {
        final long startMs;
        final int maxDepth;
        final int maxNodes;
        final ArrayList<Node> nodes = new ArrayList<>();
        int maxDepthReached;
        boolean nodesTruncated;
        boolean depthLimit;
        boolean timeBudget;

        WalkState(long startMs, int maxDepth, int maxNodes) {
            this.startMs = startMs;
            this.maxDepth = maxDepth;
            this.maxNodes = maxNodes;
        }
    }

    static Snapshot capture(Context ctx, int depth, int maxNodes) {
        Snapshot out = new Snapshot();
        out.ok = true;
        out.capturedAtMs = System.currentTimeMillis();
        out.depthUsed = DevCaptureConfig.clampDepth(depth);
        out.maxDepth = DevCaptureConfig.MAX_DEPTH;
        out.maxNodes = DevCaptureConfig.clampMaxNodes(maxNodes);
        out.serviceClass = "";
        out.isAccessibilityTool = false;

        RstarAccessibilityService svc = RstarAccessibilityService.sInstance;
        if (svc == null || !RstarAccessibilityService.isRunning()) {
            out.ok = false;
            out.error = "service_disconnected";
            out.message = ctx == null ? "" : ctx.getString(R.string.ocr_service_disconnected);
            return out;
        }
        if (ctx != null) {
            WatchedPackages.ensureLoaded(ctx);
        }
        out.serviceClass = svc.getClass().getSimpleName();
        out.isAccessibilityTool = isAccessibilityTool(svc);

        long startMs = SystemClock.uptimeMillis();
        AccessibilityNodeInfo root = null;
        String rootKind = ROOT_NONE;
        WalkState state = null;
        try {
            root = svc.getRootInActiveWindow();
            rootKind = ROOT_ACTIVE_WINDOW;
            if (!usableRoot(root)) {
                recycle(root);
                root = activeApplicationRoot(svc);
                rootKind = root == null ? ROOT_NONE : ROOT_APPLICATION_WINDOW;
            }
            out.rootKind = rootKind;
            if (root == null) {
                out.reason = DevDumpPolicy.REASON_EMPTY_TREE;
                return out;
            }

            String pkg = null;
            try {
                pkg = str(root.getPackageName());
            } catch (RuntimeException e) {
                pkg = null;
            }
            out.pkg = pkg == null ? "" : pkg;
            String selfPkg = ctx == null ? "" : ctx.getPackageName();
            if (!out.pkg.isEmpty() && (out.pkg.equals(selfPkg) || isSystemUi(out.pkg))) {
                out.reason = DevDumpPolicy.REASON_SELF_OR_SYSTEM_UI;
                return out;
            }

            out.activity = activityFor(out.pkg);
            out.rstarDepthLimit =
                    AutoEventPipeline.isWechatLuckyMoney(out.pkg, out.activity)
                            ? AutoEventPipeline.RP_MAX_DEPTH
                            : AccessibilityTexts.MAX_DEPTH;
            out.rstarTruncated =
                    AccessibilityTexts.collect(root, out.rstarTexts, 0, out.rstarDepthLimit);
            out.watched = WatchedPackages.isWatched(out.pkg);

            state = new WalkState(startMs, out.depthUsed, out.maxNodes);
            out.nodes = state.nodes;
            walk(root, 0, state);
            finishWalk(out, state);
            return out;
        } catch (RuntimeException e) {
            // 节点/窗口在遍历中被回收：保留已采到的部分，并如实回报 meta，不伪装成功。
            if (state != null) {
                finishWalk(out, state);
            } else {
                out.reason = DevDumpPolicy.REASON_EMPTY_TREE;
            }
            return out;
        } finally {
            recycle(root);
        }
    }

    private static void finishWalk(Snapshot out, WalkState state) {
        out.nodes = state.nodes;
        out.maxDepthReached = state.maxDepthReached;
        out.nodesTruncated = state.nodesTruncated;
        out.truncated =
                DevDumpPolicy.isTruncated(
                        state.timeBudget, state.nodesTruncated, state.depthLimit);
        out.reason =
                DevDumpPolicy.resolve(
                        false,
                        false,
                        state.timeBudget,
                        state.nodesTruncated,
                        state.depthLimit);
    }

    private static boolean walk(AccessibilityNodeInfo node, int depth, WalkState state) {
        if (DevCaptureConfig.exceededTimeBudget(SystemClock.uptimeMillis() - state.startMs)) {
            state.timeBudget = true;
            return false;
        }
        if (depth > state.maxDepthReached) {
            state.maxDepthReached = depth;
        }
        Node extracted = extractNode(node, depth);
        if (extracted != null) {
            if (state.nodes.size() >= state.maxNodes) {
                state.nodesTruncated = true;
                return false;
            }
            state.nodes.add(extracted);
        }

        int childCount;
        try {
            childCount = node.getChildCount();
        } catch (RuntimeException e) {
            return true;
        }
        if (depth >= state.maxDepth) {
            if (childCount > 0) {
                state.depthLimit = true;
            }
            return true;
        }
        for (int i = 0; i < childCount; i++) {
            if (DevCaptureConfig.exceededTimeBudget(SystemClock.uptimeMillis() - state.startMs)) {
                state.timeBudget = true;
                return false;
            }
            AccessibilityNodeInfo child = null;
            try {
                child = node.getChild(i);
            } catch (RuntimeException e) {
                break;
            }
            if (child == null) {
                continue;
            }
            try {
                if (!walk(child, depth + 1, state)) {
                    return false;
                }
            } finally {
                recycle(child);
            }
        }
        return true;
    }

    private static Node extractNode(AccessibilityNodeInfo node, int depth) {
        String text = null;
        try {
            text = str(node.getText());
        } catch (RuntimeException e) {
            text = null;
        }
        String contentDescription = null;
        try {
            contentDescription = str(node.getContentDescription());
        } catch (RuntimeException e) {
            contentDescription = null;
        }
        String hint = null;
        if (Build.VERSION.SDK_INT >= 26) {
            try {
                hint = str(node.getHintText());
            } catch (RuntimeException e) {
                hint = null;
            }
        }
        String viewId = null;
        try {
            viewId = str(node.getViewIdResourceName());
        } catch (RuntimeException e) {
            viewId = null;
        }
        if (text == null && contentDescription == null && hint == null && viewId == null) {
            return null;
        }
        String className = null;
        try {
            className = str(node.getClassName());
        } catch (RuntimeException e) {
            className = null;
        }
        int[] bounds = {0, 0, 0, 0};
        try {
            Rect rect = new Rect();
            node.getBoundsInScreen(rect);
            bounds[0] = rect.left;
            bounds[1] = rect.top;
            bounds[2] = rect.right;
            bounds[3] = rect.bottom;
        } catch (RuntimeException e) {
            // 节点失效时保留零矩形，字段结构不变。
        }
        boolean visible = false;
        try {
            visible = node.isVisibleToUser();
        } catch (RuntimeException e) {
            visible = false;
        }
        return new Node(
                depth, text, contentDescription, hint, viewId, className, bounds, visible);
    }

    private static boolean usableRoot(AccessibilityNodeInfo node) {
        if (node == null) {
            return false;
        }
        try {
            return node.getChildCount() > 0
                    || node.getText() != null
                    || node.getContentDescription() != null;
        } catch (RuntimeException e) {
            return false;
        }
    }

    private static AccessibilityNodeInfo activeApplicationRoot(RstarAccessibilityService svc) {
        List<AccessibilityWindowInfo> windows;
        try {
            windows = svc.getWindows();
        } catch (RuntimeException e) {
            return null;
        }
        if (windows == null) {
            return null;
        }
        AccessibilityNodeInfo found = null;
        for (AccessibilityWindowInfo w : windows) {
            if (w == null) {
                continue;
            }
            try {
                if (found == null
                        && w.getType() == AccessibilityWindowInfo.TYPE_APPLICATION
                        && w.isActive()) {
                    AccessibilityNodeInfo r = w.getRoot();
                    if (usableRoot(r)) {
                        found = r;
                    } else {
                        recycle(r);
                    }
                }
            } catch (RuntimeException e) {
                // 窗口已销毁：换下一个
            } finally {
                recycleWindow(w);
            }
        }
        return found;
    }

    private static String activityFor(String pkg) {
        String activity = DevCaptureBridge.activityFor(pkg);
        if (activity == null || activity.isEmpty()) {
            activity = AutoEventPipeline.activityFor(pkg);
        }
        return activity == null ? "" : activity;
    }

    private static boolean isSystemUi(String pkg) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        String lower = pkg.toLowerCase(java.util.Locale.ROOT);
        return lower.contains("systemui") || lower.contains("inputmethod");
    }

    private static boolean isAccessibilityTool(RstarAccessibilityService svc) {
        if (Build.VERSION.SDK_INT < 31) {
            return true;
        }
        try {
            android.accessibilityservice.AccessibilityServiceInfo info = svc.getServiceInfo();
            return info != null && info.isAccessibilityTool();
        } catch (RuntimeException e) {
            return false;
        }
    }

    private static String str(CharSequence value) {
        if (value == null) {
            return null;
        }
        String s = value.toString().trim();
        return s.isEmpty() ? null : s;
    }

    @SuppressWarnings("deprecation")
    private static void recycle(AccessibilityNodeInfo node) {
        if (node == null) {
            return;
        }
        try {
            node.recycle();
        } catch (RuntimeException e) {
            // 已回收/失效：忽略
        }
    }

    @SuppressWarnings("deprecation")
    private static void recycleWindow(AccessibilityWindowInfo window) {
        if (window == null) {
            return;
        }
        try {
            window.recycle();
        } catch (RuntimeException e) {
            // 已回收/失效：忽略
        }
    }
}
