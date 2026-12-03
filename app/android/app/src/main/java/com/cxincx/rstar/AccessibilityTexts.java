package com.cxincx.rstar;

import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;

/**
 * 无障碍节点文本采集（ADR-0021 / ADR-0038）。
 *
 * <p>只做「整棵子树 → 文本/描述列表」的抽取，不含任何解析或业务判断（解析在 Rust）。
 * 独立成类是为了守住「无障碍服务 ≤200 行、只做系统接口胶水」的约束。
 */
final class AccessibilityTexts {

    /** 单次采集文本上限：支付页关键文本都在前几层，超出的截断。 */
    static final int MAX_TEXTS = 80;
    /** 子树遍历最大深度。 */
    static final int MAX_DEPTH = 12;

    private AccessibilityTexts() {}

    static void collect(AccessibilityNodeInfo node, ArrayList<String> out, int depth) {
        if (node == null || depth > MAX_DEPTH || out.size() >= MAX_TEXTS) {
            return;
        }
        CharSequence t = node.getText();
        if (t == null) {
            t = node.getContentDescription();
        }
        if (t != null && t.length() > 0) {
            String s = t.toString().trim();
            if (!s.isEmpty()) {
                out.add(s);
            }
        }
        for (int i = 0; i < node.getChildCount(); i++) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child != null) {
                collect(child, out, depth + 1);
                child.recycle();
            }
        }
    }
}
