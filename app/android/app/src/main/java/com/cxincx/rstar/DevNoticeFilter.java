package com.cxincx.rstar;

/**
 * 开发者通知旁路的过滤规则（纯 Java，可 JVM 回归）。
 *
 * <p>只排除自身、持续通知与分组摘要；是否属于通知白名单由 production 路径独立判断，
 * 这里的调试采集不受白名单限制。
 */
final class DevNoticeFilter {

    private DevNoticeFilter() {}

    static boolean shouldCapture(
            String selfPkg, String pkg, boolean ongoing, boolean groupSummary) {
        if (pkg == null || pkg.isEmpty()) {
            return false;
        }
        if (selfPkg != null && selfPkg.equals(pkg)) {
            return false;
        }
        if (ongoing || groupSummary) {
            return false;
        }
        return true;
    }
}
