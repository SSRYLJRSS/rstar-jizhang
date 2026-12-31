package com.cxincx.rstar;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/**
 * 开发者通道的静态不变量回归（纯 JVM，无需 Android 运行时）。
 *
 * <p>覆盖无法在 JVM 上直接实例化的边界：开关不持久化、悬浮胶囊免权类型、
 * 无障碍服务行数门禁与中英文文案键齐全。
 */
public final class DevCaptureStaticTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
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
        String base = "app/android/app/src/main/";
        String bridge = read(base + "java/com/cxincx/rstar/DevCaptureBridge.java");
        String overlay = read(base + "java/com/cxincx/rstar/DevCaptureOverlay.java");
        String service =
                read(
                        base
                                + "java/com/cxincx/rstar/RstarAccessibilityService.java");
        String zh = read(base + "res/values/strings.xml");
        String en = read(base + "res/values-en/strings.xml");
        String config = read(base + "java/com/cxincx/rstar/DevCaptureConfig.java");
        String dump =
                read(base + "java/com/cxincx/rstar/DevAccessibilityDump.java");
        String activity =
                read(base + "kotlin/com/cxincx/rstar_flutter/MainActivity.kt");
        String autoOcr = read(base + "java/com/cxincx/rstar/AutoOcr.java");

        check(
                !bridge.contains("SharedPreferences")
                        && !bridge.contains("getSharedPreferences"),
                "dev capture switch must not persist to SharedPreferences");
        check(
                config.contains("DEFAULT_PORT = 18765"),
                "loopback bridge defaults to port 18765");
        check(
                overlay.contains("TYPE_ACCESSIBILITY_OVERLAY"),
                "capsule uses accessibility overlay window type");
        check(
                overlay.contains("FLAG_NOT_FOCUSABLE"),
                "capsule is not focusable");
        check(
                !overlay.contains("TYPE_APPLICATION_OVERLAY"),
                "capsule must not use application overlay window type");
        String manifest = read(base + "AndroidManifest.xml");
        check(
                !manifest.contains("SYSTEM_ALERT_WINDOW"),
                "manifest must not declare SYSTEM_ALERT_WINDOW");
        check(
                service.split("\r?\n", -1).length - 1 <= 209,
                "RstarAccessibilityService.java stays within 209 lines");
        check(
                bridge.contains("private static volatile LatestCache sLatest;")
                        && !bridge.contains("sLatestJson")
                        && !bridge.contains("sLatestDepthUsed")
                        && !bridge.contains("sLatestMode")
                        && !bridge.contains("sLatestMaxNodes"),
                "latest snapshot is published atomically via one immutable reference");
        check(
                bridge.contains(
                                "meta.put(\"watched\", WatchedPackages.isOcrSupported(pkg))")
                        && !bridge.contains(
                                "meta.put(\"watched\", WatchedPackages.isWatched(pkg))"),
                "OCR snapshot meta.watched uses isOcrSupported");
        int destroyIdx = activity.indexOf("override fun onDestroy()");
        check(
                destroyIdx >= 0
                        && !activity.substring(destroyIdx)
                                .contains("DevCaptureBridge.setEnabled"),
                "onDestroy must not disable dev capture when leaving the app");
        check(
                dump.contains("out.pkg = pkg == null ? \"\" : pkg;"),
                "dump handles null root package without NPE");
        int stateIdx = dump.indexOf("state = new WalkState(");
        int nodesIdx = stateIdx >= 0 ? dump.indexOf("out.nodes = state.nodes;", stateIdx) : -1;
        int walkIdx = stateIdx >= 0 ? dump.indexOf("walk(root, 0, state);", stateIdx) : -1;
        check(
                nodesIdx > 0 && walkIdx > nodesIdx,
                "dump assigns partial node list before walking");
        check(
                dump.contains("finishWalk(out, state)"),
                "dump finalizes meta from partial walk state");
        int extractIdx = dump.indexOf("private static Node extractNode");
        int extractEnd = dump.indexOf("private static boolean usableRoot", extractIdx);
        check(
                extractIdx >= 0
                        && extractEnd > extractIdx
                        && !dump.substring(extractIdx, extractEnd)
                                .contains("String text = str(node.getText());")
                        && !dump.substring(extractIdx, extractEnd)
                                .contains("String contentDescription = str(node.getContentDescription());")
                        && !dump.substring(extractIdx, extractEnd)
                                .contains("String className = str(node.getClassName());"),
                "extractNode guards node getters against RuntimeException");
        int captureIdx = autoOcr.indexOf("static void captureForDev");
        int runIdx = captureIdx >= 0 ? autoOcr.indexOf("private static void runDevOcrTask", captureIdx) : -1;
        if (captureIdx >= 0 && runIdx > captureIdx) {
            String captureForDev = autoOcr.substring(captureIdx, runIdx);
            int gateIdx = captureForDev.indexOf("DevOcrErrors.preBusyGate(");
            int busyIdx = captureForDev.indexOf("BUSY.compareAndSet(false, true)");
            check(
                    gateIdx >= 0 && busyIdx > gateIdx,
                    "API/ABI gate runs before BUSY lock in captureForDev");
        } else {
            check(false, "captureForDev section located");
        }

        String[] keys = {
            "dev_capsule_label",
            "dev_capsule_no_accessibility",
            "dev_capsule_captured",
            "dev_capsule_ocr_ok",
            "dev_capsule_failed",
            "dev_err_no_snapshot",
            "dev_err_bad_mode",
            "dev_err_not_found",
            "dev_err_method_not_allowed",
            "dev_err_bad_request",
            "dev_err_capture_failed",
            "dev_err_timeout",
        };
        for (String key : keys) {
            check(zh.contains("name=\"" + key + "\""), "zh string key " + key);
            check(en.contains("name=\"" + key + "\""), "en string key " + key);
        }
        System.out.println("DevCaptureStaticTest PASS (" + checks + " checks)");
    }
}
