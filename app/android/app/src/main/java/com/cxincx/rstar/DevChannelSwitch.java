package com.cxincx.rstar;

/**
 * 开发者通道的开关状态（纯 Java、纯内存）。
 *
 * <p>刻意不接 SharedPreferences：重启 App 或服务重建后重新构造/重置即默认关闭，
 * 避免调试通道在用户不知情时自动恢复。
 */
final class DevChannelSwitch {

    private volatile boolean enabled;
    private volatile boolean noticeEnabled;
    /** 0 表示未临时覆盖；有效覆盖值始终在 [1,64]。 */
    private volatile int clickDepthOverride;
    private volatile boolean sawServiceRunning;

    boolean isEnabled() {
        return enabled;
    }

    void setEnabled(boolean value) {
        this.enabled = value;
        if (!value) {
            this.noticeEnabled = false;
            this.clickDepthOverride = 0;
            this.sawServiceRunning = false;
        }
    }

    boolean isNoticeEnabled() {
        return enabled && noticeEnabled;
    }

    void setNoticeEnabled(boolean value) {
        this.noticeEnabled = value && this.enabled;
    }

    int clickDepth() {
        int override = clickDepthOverride;
        return override > 0 ? DevCaptureConfig.clampDepth(override) : DevCaptureConfig.DEFAULT_DEPTH;
    }

    void setClickDepthOverride(int depth) {
        this.clickDepthOverride = depth <= 0 ? 0 : DevCaptureConfig.clampDepth(depth);
    }

    void clearClickDepthOverride() {
        this.clickDepthOverride = 0;
    }

    void markSawServiceRunning() {
        this.sawServiceRunning = true;
    }

    boolean sawServiceRunning() {
        return sawServiceRunning;
    }

    /** 模拟 App 重启/全量停用：所有开关回到默认关闭。 */
    void reset() {
        this.enabled = false;
        this.noticeEnabled = false;
        this.clickDepthOverride = 0;
        this.sawServiceRunning = false;
    }
}
