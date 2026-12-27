package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.content.Context;
import android.os.Build;
import android.provider.Settings;
import android.view.accessibility.AccessibilityManager;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 自动记账运行时诊断快照（只读）。
 *
 * <p>汇总系统授权、通知监听连接、前台保活与每个包的事件统计，供设置页诊断入口
 * 直接展示。只输出包名、计数、时间戳与 {@link AutoResult} 枚举，不读页面文本、
 * 通知正文或账单内容。各项分别兜住 {@link RuntimeException}：一项失败不影响其余，
 * 诊断本身不能让服务或页面出问题。
 */
public final class AutoDiagnostics {

    private AutoDiagnostics() {}

    /** 诊断日志导出结果：path 非空即成功，否则 errorCode 说明原因。 */
    public interface ExportCallback {
        /** 导出结束（只回调一次）。 */
        void onResult(String path, String errorCode);
    }

    /**
     * 汇总快照。
     *
     * @param ctx 任意 Context（内部取 application context）
     * @param accessibilityServiceClass Manifest 中登记的无障碍组件类名
     */
    public static Map<String, Object> snapshot(Context ctx, String accessibilityServiceClass) {
        Map<String, Object> out = new LinkedHashMap<>();
        String pkg = ctx == null ? "" : ctx.getPackageName();
        out.put("accessibility", accessibility(ctx, pkg, accessibilityServiceClass));
        out.put("notification", notification(ctx, pkg));
        out.put("keepalive", keepalive());
        out.put("apps", apps());
        return out;
    }

    /** 追加一行诊断日志到 `rstar_diag.log`（异步落盘；失败静默）。 */
    public static void writeDiagLog(Context ctx, String msg) {
        if (msg == null || msg.isEmpty()) {
            return;
        }
        DiagLog.line(ctx, msg);
    }

    /** 把诊断日志复制到 cache（供 SAF 另存）；错误码见 {@link DiagLog}。 */
    public static void exportDiagLog(Context ctx, ExportCallback cb) {
        if (cb == null) {
            return;
        }
        DiagLog.export(ctx, (path, error) -> cb.onResult(path, error));
    }

    private static Map<String, Object> accessibility(
            Context ctx, String pkg, String serviceClass) {
        Map<String, Object> m = new LinkedHashMap<>();
        boolean enabled =
                ctx != null
                        && serviceClass != null
                        && !serviceClass.isEmpty()
                        && settingContains(
                                ctx,
                                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                                pkg + "/" + serviceClass);
        m.put("enabled", enabled);
        m.put("running", RstarAccessibilityService.isRunning());
        Boolean tool = accessibilityTool(ctx, pkg);
        if (tool != null) {
            // API 30 及以下没有 accessibility tool 语义，缺少该键表示「未知」
            m.put("tool", tool);
        }
        return m;
    }

    private static Map<String, Object> notification(Context ctx, String pkg) {
        Map<String, Object> m = new LinkedHashMap<>();
        String expected = pkg + "/" + RstarNotificationListener.class.getName();
        m.put(
                "enabled",
                ctx != null
                        && settingContains(
                                ctx, "enabled_notification_listeners", expected));
        m.put("connected", RstarNotificationListener.isConnected());
        return m;
    }

    private static Map<String, Object> keepalive() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("attempted", ServiceKeepAlive.foregroundAttempted());
        m.put("started", ServiceKeepAlive.foregroundStarted());
        m.put("reconnects", ServiceKeepAlive.reconnectCount());
        return m;
    }

    private static List<Map<String, Object>> apps() {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map.Entry<String, AutoEventPipeline.Stats> e :
                AutoEventPipeline.snapshot().entrySet()) {
            AutoEventPipeline.Stats s = e.getValue();
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("pkg", e.getKey());
            m.put("count", s.events);
            m.put("lastEventMs", s.lastEventMs);
            m.put("lastResult", s.lastResult);
            out.add(m);
        }
        return out;
    }

    private static boolean settingContains(Context ctx, String key, String expected) {
        try {
            String value = Settings.Secure.getString(ctx.getContentResolver(), key);
            if (value == null || value.isEmpty()) {
                return false;
            }
            for (String item : value.split(":")) {
                if (item.equalsIgnoreCase(expected)) {
                    return true;
                }
            }
        } catch (RuntimeException e) {
            // 读系统设置失败按未授权展示；实际服务是否可用仍由运行中状态回答
        }
        return false;
    }

    /**
     * 系统是否把本服务当作 accessibility tool（Android 12+）。
     *
     * <p>返回 null 表示系统不提供该信息；false 表示已授权但不是工具位。
     * 伪装类名意味着不能按应用包名判断，只能遍历已启用列表按组件前缀匹配。
     */
    private static Boolean accessibilityTool(Context ctx, String pkg) {
        if (Build.VERSION.SDK_INT < 31 || ctx == null || pkg.isEmpty()) {
            return null;
        }
        try {
            AccessibilityManager am =
                    (AccessibilityManager)
                            ctx.getSystemService(Context.ACCESSIBILITY_SERVICE);
            if (am == null) {
                return null;
            }
            List<AccessibilityServiceInfo> list =
                    am.getEnabledAccessibilityServiceList(
                            AccessibilityServiceInfo.FEEDBACK_ALL_MASK);
            if (list == null) {
                return null;
            }
            String prefix = pkg + "/";
            for (AccessibilityServiceInfo info : list) {
                String id = info.getId();
                if (id != null && id.startsWith(prefix)) {
                    return info.isAccessibilityTool();
                }
            }
            return false;
        } catch (RuntimeException e) {
            return null;
        }
    }
}
