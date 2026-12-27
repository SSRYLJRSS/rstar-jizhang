package com.cxincx.rstar;

import android.os.Build;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;

/**
 * 无障碍节点文本采集（ADR-0021 / ADR-0038）。
 *
 * <p>只做「整棵子树 → 文本/描述列表」的抽取，不含任何解析或业务判断（解析在 Rust）。
 * 独立成类是为了守住「无障碍服务 ≤200 行、只做系统接口胶水」的约束。
 *
 * <p>上限用于限制单次事件在主线程之外的遍历成本；改动上限会改变页面指纹，
 * 进而影响自动记账的事件身份，调整前需要用真机快照证明取舍是必要的。
 */
final class AccessibilityTexts {

    /** 单次采集文本上限：支付页关键文本都在前几层，超出的截断。 */
    static final int MAX_TEXTS = 80;
    /** 子树遍历最大深度。 */
    static final int MAX_DEPTH = 12;

    private AccessibilityTexts() {}

    /**
     * 按默认深度采集整棵子树的文本。
     *
     * @return true = 因条数/深度上限丢弃了仍有内容的子树（调用方据此打截断信号）
     */
    static boolean collect(AccessibilityNodeInfo node, ArrayList<String> out, int depth) {
        return collect(node, out, depth, MAX_DEPTH);
    }

    /**
     * 按指定最大深度采集整棵子树的文本。
     *
     * <p>微信红包详情页的金额/状态节点在默认深度之外，按默认层数采集必丢；
     * 只在红包页面用更深的 {@code maxDepth}，避免改变其它页面的指纹。
     *
     * @return true = 因条数/深度上限丢弃了仍有内容的子树（调用方据此打截断信号）
     */
    static boolean collect(
            AccessibilityNodeInfo node, ArrayList<String> out, int depth, int maxDepth) {
        if (node == null) {
            return false;
        }
        if (out.size() >= MAX_TEXTS) {
            return true;
        }
        boolean truncated = false;
        try {
            append(node, out);
            final int count = node.getChildCount();
            if (depth >= maxDepth) {
                // 有子节点但已到深度上限：确实有内容没采
                return count > 0;
            }
            for (int i = 0; i < count; i++) {
                AccessibilityNodeInfo child = null;
                try {
                    child = node.getChild(i);
                } catch (RuntimeException e) {
                    break; // 节点在遍历中被回收：保留已采到的部分
                }
                if (child == null) {
                    continue;
                }
                try {
                    truncated |= collect(child, out, depth + 1, maxDepth);
                } finally {
                    child.recycle();
                }
            }
        } catch (RuntimeException e) {
            // 节点失效（getText/getChildCount/getHintText 均可能抛）：不拖垮整棵树
        }
        return truncated;
    }

    /** text → contentDescription → hintText（互斥回退，避免每节点多次 IPC）。 */
    private static void append(AccessibilityNodeInfo node, ArrayList<String> out) {
        CharSequence t = node.getText();
        if (t == null) {
            t = node.getContentDescription();
        }
        if (t == null && Build.VERSION.SDK_INT >= 26) {
            t = node.getHintText();
        }
        if (t == null) {
            return;
        }
        String s = t.toString().trim();
        if (s.isEmpty()) {
            return;
        }
        // 连续重复文本只留一条（WebView 常见），降低指纹噪声
        if (!out.isEmpty() && s.equals(out.get(out.size() - 1))) {
            return;
        }
        out.add(s);
    }
}
