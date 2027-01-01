package com.cxincx.rstar;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/** 回归：API<31 不得调用 RemoteViews.setColorStateList 或 setAlpha(float)。 */
public final class ServiceKeepAliveCompatTest {
    private static int checks = 0;

    private ServiceKeepAliveCompatTest() {}

    private static void check(boolean value, String label) {
        checks += 1;
        if (!value) {
            throw new AssertionError(label);
        }
    }

    private static File find(String relative) {
        File dir = new File(".").getAbsoluteFile();
        for (int i = 0; i < 6 && dir != null; i++) {
            File candidate = new File(dir, relative);
            if (candidate.isFile()) {
                return candidate;
            }
            dir = dir.getParentFile();
        }
        throw new IllegalStateException("cannot locate " + relative);
    }

    private static String read(String relative) throws Exception {
        return new String(
                Files.readAllBytes(find(relative).toPath()), StandardCharsets.UTF_8);
    }

    public static void main(String[] args) throws Exception {
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(24), "color API24");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(28), "color API28");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(30), "color API30");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(31), "color API31");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(34), "color API34");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(36), "color API36");

        check(!ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(24), "alpha API24");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(28), "alpha API28");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(30), "alpha API30");
        check(ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(31), "alpha API31");
        check(ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(34), "alpha API34");
        check(ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(36), "alpha API36");
        check(ServiceKeepAliveCompat.legacyDisabledImageAlpha() == 115, "legacy image alpha");

        String src =
                read(
                        "app/android/app/src/main/java/com/cxincx/rstar/ServiceKeepAlive.java");
        int colorCall = src.indexOf("views.setColorStateList(");
        check(colorCall > 0, "disabled OCR tint call present");
        check(
                src.indexOf("views.setColorStateList(", colorCall + 1) < 0,
                "only one RemoteViews.setColorStateList call");
        int colorGuard =
                src.lastIndexOf(
                        "ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(",
                        colorCall);
        check(colorGuard > 0, "setColorStateList has API31 guard");
        check(
                src.substring(colorGuard, colorCall).contains("Build.VERSION.SDK_INT"),
                "color guard reads Build.VERSION.SDK_INT");
        check(
                !src.substring(colorGuard, colorCall).contains("} else {"),
                "setColorStateList sits in API31 branch");

        int alphaCall = src.indexOf("views.setFloat(");
        check(alphaCall > 0, "disabled OCR alpha call present");
        check(
                src.indexOf("views.setFloat(", alphaCall + 1) < 0,
                "only one RemoteViews.setFloat call");
        int alphaGuard =
                src.lastIndexOf(
                        "ServiceKeepAliveCompat.supportsRemoteViewsSetAlpha(",
                        alphaCall);
        check(alphaGuard > 0, "setAlpha has API31 guard");
        check(
                src.substring(alphaGuard, alphaCall).contains("Build.VERSION.SDK_INT"),
                "alpha guard reads Build.VERSION.SDK_INT");
        check(
                !src.substring(alphaGuard, alphaCall).contains("} else {"),
                "setAlpha sits in API31 branch");

        int legacyAlphaCall = src.indexOf("\"setImageAlpha\"");
        check(legacyAlphaCall > 0, "legacy setImageAlpha call present");
        int legacyElse = src.indexOf("} else {", alphaGuard);
        check(
                legacyElse > 0 && legacyElse < legacyAlphaCall,
                "setImageAlpha sits in API<31 branch");
        check(
                src.contains("R.drawable.bg_notification_quick_add_disabled_legacy"),
                "legacy disabled background used");

        String legacyDrawable =
                read(
                        "app/android/app/src/main/res/drawable/"
                                + "bg_notification_quick_add_disabled_legacy.xml");
        check(
                legacyDrawable.contains("@color/quick_add_bg_disabled_legacy"),
                "legacy drawable uses premixed color");
        String colors = read("app/android/app/src/main/res/values/colors.xml");
        check(
                colors.contains("name=\"quick_add_bg_disabled_legacy\">#73"),
                "light legacy color premixes 0.45 alpha");
        String nightColors = read("app/android/app/src/main/res/values-night/colors.xml");
        check(
                nightColors.contains("name=\"quick_add_bg_disabled_legacy\">#73"),
                "night legacy color premixes 0.45 alpha");

        int layoutCall = src.indexOf("views.setViewLayoutWidth(");
        check(layoutCall > 0, "layout width call present");
        int layoutGuard = src.lastIndexOf("Build.VERSION.SDK_INT >= 31", layoutCall);
        check(layoutGuard > 0, "setViewLayoutWidth has API31 guard");
        check(layoutCall - layoutGuard < 700, "setViewLayoutWidth sits in guarded block");

        System.out.println("ServiceKeepAliveCompatTest OK checks=" + checks);
    }
}
