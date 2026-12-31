package com.cxincx.rstar;

/**
 * 开发者 OCR 旁路的错误码与门控顺序（纯 Java，可 JVM 回归）。
 */
final class DevOcrErrors {

    static final String API_BELOW_31 = "api_below_31";
    static final String NO_ARM64 = "no_arm64";
    static final String SECURE_WINDOW = "secure_window";
    static final String KEYGUARD_LOCKED = "keyguard_locked";
    static final String BUSY = "busy";
    static final String SERVICE_DISCONNECTED = "service_disconnected";
    static final String ENGINE_UNAVAILABLE = "engine_unavailable";
    static final String CAPTURE_FAILED = "capture_failed";

    private static final String[] ALL = {
        API_BELOW_31,
        NO_ARM64,
        SECURE_WINDOW,
        KEYGUARD_LOCKED,
        BUSY,
        SERVICE_DISCONNECTED,
        ENGINE_UNAVAILABLE,
        CAPTURE_FAILED,
    };

    private DevOcrErrors() {}

    static boolean isKnown(String error) {
        if (error == null) {
            return false;
        }
        for (String known : ALL) {
            if (known.equals(error)) {
                return true;
            }
        }
        return false;
    }

    static String[] all() {
        return ALL.clone();
    }

    /** 抢单飞锁前的硬能力门控：低版本/非 arm64 必须优先于 busy 返回。 */
    static String preBusyGate(int sdkInt, boolean arm64) {
        if (sdkInt < 31) {
            return API_BELOW_31;
        }
        if (!arm64) {
            return NO_ARM64;
        }
        return null;
    }

    /**
     * 与生产 OCR 门控同序：先看系统能力，再看引擎/服务/锁屏/单飞锁。
     *
     * @return 错误码；全部通过返回 null
     */
    static String precheck(
            int sdkInt,
            boolean arm64,
            boolean engineUnavailable,
            boolean serviceRunning,
            boolean keyguardLocked,
            boolean busy) {
        String gate = preBusyGate(sdkInt, arm64);
        if (gate != null) {
            return gate;
        }
        if (engineUnavailable) {
            return ENGINE_UNAVAILABLE;
        }
        if (!serviceRunning) {
            return SERVICE_DISCONNECTED;
        }
        if (keyguardLocked) {
            return KEYGUARD_LOCKED;
        }
        if (busy) {
            return BUSY;
        }
        return null;
    }

    /** 截图失败码收敛到对外错误码，避免把系统内部码泄露成未定义值。 */
    static String captureFailure(
            boolean secureWindow, boolean noAccessibilityAccess, boolean intervalShort) {
        if (secureWindow) {
            return SECURE_WINDOW;
        }
        if (noAccessibilityAccess) {
            return SERVICE_DISCONNECTED;
        }
        if (intervalShort) {
            return BUSY;
        }
        return CAPTURE_FAILED;
    }
}
