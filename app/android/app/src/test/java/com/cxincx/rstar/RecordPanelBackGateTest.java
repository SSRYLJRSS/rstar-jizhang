package com.cxincx.rstar;

/** 纯 Java 单测：IME 隐藏但编辑框仍 accepting 时不得吞掉面板 BACK。 */
public final class RecordPanelBackGateTest {
    private static int checks = 0;

    private RecordPanelBackGateTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    public static void main(String[] args) {
        check(!RecordPanelBackGate.isImeVisible(false, 0), "hidden IME is not visible");
        check(RecordPanelBackGate.isImeVisible(true, 0), "API30 visible IME");
        check(RecordPanelBackGate.isImeVisible(false, 96), "legacy bottom inset means visible");
        check(!RecordPanelBackGate.shouldConsumeBackForIme(false),
                "keyboard hidden leaves BACK to overlay");
        check(RecordPanelBackGate.shouldConsumeBackForIme(true),
                "visible keyboard consumes first BACK");
        System.out.println("RecordPanelBackGateTest OK checks=" + checks);
    }
}
