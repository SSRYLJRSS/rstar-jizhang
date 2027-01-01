package com.cxincx.rstar;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/** 回归：API<31 不得调用 RemoteViews.setColorStateList（API 31+ 方法）。 */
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
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(24), "API24");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(28), "API28");
        check(!ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(30), "API30");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(31), "API31");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(34), "API34");
        check(ServiceKeepAliveCompat.supportsRemoteViewsColorStateList(36), "API36");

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
                "guard reads Build.VERSION.SDK_INT");
        check(colorCall - colorGuard < 260, "setColorStateList sits in guarded block");

        int layoutCall = src.indexOf("views.setViewLayoutWidth(");
        check(layoutCall > 0, "layout width call present");
        int layoutGuard = src.lastIndexOf("Build.VERSION.SDK_INT >= 31", layoutCall);
        check(layoutGuard > 0, "setViewLayoutWidth has API31 guard");
        check(layoutCall - layoutGuard < 700, "setViewLayoutWidth sits in guarded block");

        System.out.println("ServiceKeepAliveCompatTest OK checks=" + checks);
    }
}
