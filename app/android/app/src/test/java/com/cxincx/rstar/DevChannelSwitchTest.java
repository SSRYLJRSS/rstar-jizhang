package com.cxincx.rstar;

/** DevChannelSwitch 纯 JVM 回归：默认关、重启回关、子开关与单击深度覆盖。 */
public final class DevChannelSwitchTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void defaultsAreOff() {
        DevChannelSwitch sw = new DevChannelSwitch();
        check(!sw.isEnabled(), "channel defaults off");
        check(!sw.isNoticeEnabled(), "notice sub-switch defaults off");
        check(!sw.sawServiceRunning(), "service running flag defaults off");
        check(sw.clickDepth() == 24, "click depth defaults to 24");
    }

    private static void resetSimulatesRestart() {
        DevChannelSwitch sw = new DevChannelSwitch();
        sw.setEnabled(true);
        sw.setNoticeEnabled(true);
        sw.setClickDepthOverride(40);
        sw.markSawServiceRunning();
        check(sw.isEnabled(), "enabled after set");
        check(sw.isNoticeEnabled(), "notice active when channel on");
        check(sw.clickDepth() == 40, "click depth override");

        // 新实例等价于 App 进程重启：没有任何持久化状态可恢复。
        DevChannelSwitch restarted = new DevChannelSwitch();
        check(!restarted.isEnabled(), "restart starts disabled");
        check(!restarted.isNoticeEnabled(), "restart notice off");
        check(restarted.clickDepth() == 24, "restart click depth 24");

        sw.reset();
        check(!sw.isEnabled(), "reset disables channel");
        check(!sw.isNoticeEnabled(), "reset disables notice");
        check(sw.clickDepth() == 24, "reset restores click depth 24");
        check(!sw.sawServiceRunning(), "reset clears service flag");
    }

    private static void disableClearsSubState() {
        DevChannelSwitch sw = new DevChannelSwitch();
        sw.setEnabled(true);
        sw.setNoticeEnabled(true);
        sw.setClickDepthOverride(64);
        sw.setEnabled(false);
        check(!sw.isEnabled(), "disabled");
        check(!sw.isNoticeEnabled(), "notice cleared by master off");
        check(sw.clickDepth() == 24, "depth override cleared by master off");
    }

    private static void noticeRequiresMaster() {
        DevChannelSwitch sw = new DevChannelSwitch();
        sw.setNoticeEnabled(true);
        check(!sw.isNoticeEnabled(), "notice cannot be active while master off");
        sw.setEnabled(true);
        check(!sw.isNoticeEnabled(), "master on does not auto-enable notice");
        sw.setNoticeEnabled(true);
        check(sw.isNoticeEnabled(), "notice active with master on");
    }

    private static void clickDepthClamped() {
        DevChannelSwitch sw = new DevChannelSwitch();
        sw.setEnabled(true);
        sw.setClickDepthOverride(0);
        check(sw.clickDepth() == 24, "0 override falls back to 24");
        sw.setClickDepthOverride(65);
        check(sw.clickDepth() == 64, "override clamps to 64");
        sw.clearClickDepthOverride();
        check(sw.clickDepth() == 24, "clear override restores 24");
    }

    public static void main(String[] args) {
        defaultsAreOff();
        resetSimulatesRestart();
        disableClearsSubState();
        noticeRequiresMaster();
        clickDepthClamped();
        System.out.println("DevChannelSwitchTest PASS (" + checks + " checks)");
    }
}
