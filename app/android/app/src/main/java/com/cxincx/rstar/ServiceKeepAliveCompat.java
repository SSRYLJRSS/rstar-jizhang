package com.cxincx.rstar;

/**
 * 保活通知的 RemoteViews API 兼容判断。
 *
 * <p>阈值集中在纯 Java 类中，便于 JVM 单测覆盖；API<31 调用 API 31+ 方法会在运行时抛
 * {@link NoSuchMethodError} 而非可捕获的 {@link RuntimeException}。
 */
final class ServiceKeepAliveCompat {
    private ServiceKeepAliveCompat() {}

    /** {@code RemoteViews.setColorStateList} 自 Android 12（API 31）起提供。 */
    static boolean supportsRemoteViewsColorStateList(int sdkInt) {
        return sdkInt >= 31;
    }

    /**
     * {@code RemoteViews.setFloat(id, "setAlpha", float)} 依赖 {@code View.setAlpha(float)}
     * 的 {@code @RemotableViewMethod} 注解，该注解自 Android 12（API 31）起才有；低版本
     * SystemUI 反射会抛 {@code RemoteViews$ActionException}。
     */
    static boolean supportsRemoteViewsSetAlpha(int sdkInt) {
        return sdkInt >= 31;
    }

    /** API<31 用 {@code ImageView.setImageAlpha(int)} 近似 0.45 透明度（0.45 × 255 ≈ 115）。 */
    static int legacyDisabledImageAlpha() {
        return 115;
    }
}
