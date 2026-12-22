package com.cxincx.rstar;

/**
 * 记录面板 BACK 键的 IME 门控判定。
 *
 * <p>Android 在软键盘收起后仍可能让 InputMethodManager.isAcceptingText 保持 true；
 * 它只表示输入连接/编辑框仍可接收文本，不代表 IME 可见。因此这里只按真实 IME
 * 可见性决定是否消费 BACK 去收键盘，隐藏状态必须交给状态机的 backHandled 路径。
 */
public final class RecordPanelBackGate {

    private RecordPanelBackGate() {}

    /** API 30+ 取 WindowInsets.Type.ime；旧版取根窗口可见帧的底部 IME 高度。 */
    public static boolean isImeVisible(boolean modernImeVisible, int legacyImeBottomPx) {
        return modernImeVisible || legacyImeBottomPx > 0;
    }

    /** 仅真实可见时消费本次 BACK；键盘已收起时必须放行给 overlay。 */
    public static boolean shouldConsumeBackForIme(boolean imeVisible) {
        return imeVisible;
    }
}
