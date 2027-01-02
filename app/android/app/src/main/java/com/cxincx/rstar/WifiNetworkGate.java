package com.cxincx.rstar;

/**
 * 自动云备份的「非计费 Wi-Fi」判定（纯 Java，无 Android 运行时依赖）。
 *
 * 只有当前活动网络同时具备 Wi-Fi 传输且标记为非计费才视为允许自动云备份；
 * 未知、断网、低版本或读取异常一律视为不满足。
 */
public final class WifiNetworkGate {

    private WifiNetworkGate() {}

    /**
     * 纯判定入口。
     *
     * @param sdkInt 当前设备 API 级别（minSdk 24，低版本直接拒绝）
     * @param hasActiveNetwork 是否存在活动网络
     * @param hasWifiTransport 活动网络是否具备 Wi-Fi 传输
     * @param notMetered 活动网络是否标记为非计费
     * @return 仅四项条件同时满足时为 true
     */
    public static boolean isUnmetered(
            int sdkInt,
            boolean hasActiveNetwork,
            boolean hasWifiTransport,
            boolean notMetered) {
        if (sdkInt < 24) return false;
        if (!hasActiveNetwork) return false;
        return hasWifiTransport && notMetered;
    }
}
