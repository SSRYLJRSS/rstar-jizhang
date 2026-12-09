package com.cxincx.rstar;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.AccessibilityServiceInfo;
import android.os.Build;
import android.view.accessibility.AccessibilityManager;

/**
 * 无障碍服务配置与能力诊断（独立成类，服务只做回调胶水）。
 *
 * <p>诊断只落 {@link DiagLog}（计数/标志位，不含页面文本）：真机排查时用来确认
 * 系统是否真的把本服务当 accessibility tool、是否授予了取窗口内容的能力。
 * 每段各自兜住 {@link RuntimeException}，一处失败不影响其余日志。
 */
final class ServiceDiagnostics {

    private ServiceDiagnostics() {}

    /** 上报 viewId（后续规则可用）；不设 notificationTimeout=0（只会放大事件量）。 */
    static void configure(AccessibilityService svc) {
        AccessibilityServiceInfo info = svc.getServiceInfo();
        if (info == null) {
            return;
        }
        info.flags |= AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS;
        if (Build.VERSION.SDK_INT >= 26) {
            // WebView 在 API 26+ 本身已暴露语义树，这里只是显式请求，不当作能力提升
            info.flags |= AccessibilityServiceInfo.FLAG_REQUEST_ENHANCED_WEB_ACCESSIBILITY;
        }
        svc.setServiceInfo(info);
    }

    /** 运行时能力快照：确认系统是否真的把本服务当 accessibility tool（Android 14+ 关键）。 */
    static void log(AccessibilityService svc) {
        logCapabilities(svc);
        logSystemView(svc);
    }

    private static void logCapabilities(AccessibilityService svc) {
        try {
            AccessibilityServiceInfo si = svc.getServiceInfo();
            if (si == null) {
                DiagLog.line(svc, "svc cap info=null");
                return;
            }
            String tool =
                    Build.VERSION.SDK_INT >= 31 ? String.valueOf(si.isAccessibilityTool()) : "na";
            DiagLog.line(
                    svc,
                    "svc cap sdk="
                            + Build.VERSION.SDK_INT
                            + " tool="
                            + tool
                            + " flags=0x"
                            + Integer.toHexString(si.flags)
                            + " evt=0x"
                            + Integer.toHexString(si.eventTypes)
                            + " retrieve="
                            + ((si.getCapabilities()
                                            & AccessibilityServiceInfo
                                                    .CAPABILITY_CAN_RETRIEVE_WINDOW_CONTENT)
                                    != 0)
                            + " cls="
                            + svc.getClass().getName());
        } catch (RuntimeException e) {
            DiagLog.line(svc, "svc cap failed: " + e);
        }
    }

    /** 系统侧视角：AccessibilityManager 返回的服务信息才是过滤窗口/敏感数据时真正用的。 */
    private static void logSystemView(AccessibilityService svc) {
        try {
            AccessibilityManager am =
                    (AccessibilityManager) svc.getSystemService(AccessibilityService.ACCESSIBILITY_SERVICE);
            if (am == null) {
                DiagLog.line(svc, "svc sys am=null");
                return;
            }
            java.util.List<AccessibilityServiceInfo> list =
                    am.getEnabledAccessibilityServiceList(
                            AccessibilityServiceInfo.FEEDBACK_ALL_MASK);
            int n = list == null ? -1 : list.size();
            String self = "absent";
            if (list != null) {
                for (AccessibilityServiceInfo i : list) {
                    String id = i.getId();
                    if (id != null && id.startsWith(svc.getPackageName() + "/")) {
                        self =
                                "tool="
                                        + (Build.VERSION.SDK_INT >= 31
                                                ? i.isAccessibilityTool()
                                                : "na")
                                        + ",flags=0x"
                                        + Integer.toHexString(i.flags)
                                        + ",evt=0x"
                                        + Integer.toHexString(i.eventTypes);
                        break;
                    }
                }
            }
            DiagLog.line(svc, "svc sys list=" + n + " self=" + self);
        } catch (RuntimeException e) {
            DiagLog.line(svc, "svc sys failed: " + e);
        }
    }
}
