package com.cxincx.rstar;

import android.app.KeyguardManager;
import android.content.Context;

import com.cxincx.rstar_flutter.R;

/**
 * 通知常驻栏「+」快速记账（ADR-0066）。
 *
 * <p>无草稿：点击通知右侧小加号直接弹快速面板，保存时经本类 JNI 以
 * {@code from_src=MANUAL} 记到当前活动账本；不发「已记账」通知、不写幂等键。
 * 面板备注/照片（ADR-0078）随确认参数传入：{@code photosJson} 是 staging 清单
 * （无照片传空串），最终落盘与 {@code img_json} 由 Rust 在确认事务内完成。
 *
 * <p>本类不是 Android 组件（拿不到 Service/Context），所以库路径由调用方传入；
 * 面板入口由 {@link RstarAccessibilityService} 静态方法提供，服务未连接时不弹、
 * 也不发「待确认」通知（quick 没有草稿可提醒）。
 */
final class QuickEntry {

    static {
        System.loadLibrary("rstar_bridge");
    }

    /** 与 Rust {@code crate::auto::quick_result} 逐值一致；数值是跨语言契约，改值前先改 ADR。 */
    static final int OK = 0;
    static final int ERR_AMOUNT = 1;
    static final int ERR_BOOK = 2;
    static final int ERR_REFS = 3;
    static final int ERR_CATEGORY = 4;
    static final int ERR_TRANSFER = 5;
    static final int ERR_STORAGE = 6;
    static final int ERR_PARAM = 7;

    /**
     * 面板新建分类结果码（ADR-0073）：返回值为正即新分类 id，负值为下列错误码。
     *
     * <p>数值是跨语言契约，与 Rust {@code auto_jni::category_result} 逐值一致。
     */
    static final long CAT_ERR_NAME = -1;
    static final long CAT_ERR_DUPLICATE = -2;
    static final long CAT_ERR_PARENT = -3;
    static final long CAT_ERR_STORAGE = -4;

    private QuickEntry() {}

    /**
     * 手工入库（Rust 侧校验：仍在当前账本、RMB、引用归属、分类与类型一致、照片清单合法）。
     *
     * <p>{@code photosJson} 为 staging 清单（无照片传空串）；照片/IO 错误复用
     * {@link #ERR_PARAM}/{@link #ERR_STORAGE} 结果码，不新增跨语言数值。
     *
     * @return {@link #OK} 或结果码；详情用 {@link #reason(Context, int)} 转用户文案。
     */
    static native int nativeQuickConfirm(
            String dbPath,
            long bookId,
            int kind,
            long amountCents,
            long categoryId,
            long accountId,
            long targetAccountId,
            String remark,
            String photosJson,
            long occurredAtMs,
            String localDate);

    /**
     * 面板内新建一级分类（ADR-0073）。
     *
     * @return 新分类 id（&gt;0），或 {@link #CAT_ERR_NAME}/{@link #CAT_ERR_DUPLICATE}/
     *         {@link #CAT_ERR_PARENT}/{@link #CAT_ERR_STORAGE}。
     */
    static native long nativeCreateGroup(
            String dbPath, long bookId, int detailType, String name);

    /**
     * 面板内新建二级分类（ADR-0073）。
     *
     * @return 新分类 id（&gt;0），或 {@link #CAT_ERR_NAME}/{@link #CAT_ERR_DUPLICATE}/
     *         {@link #CAT_ERR_PARENT}/{@link #CAT_ERR_STORAGE}。
     */
    static native long nativeCreateCategory(
            String dbPath, long bookId, long groupId, String name);

    /** 通知栏「+」入口：锁屏不弹；服务未连接/面板拒绝只记日志。 */
    static void request(Context ctx) {
        if (ctx == null) {
            return;
        }
        if (!AutoPrefs.entryEnabled(ctx)) {
            // 防御：入口关闭时「+」本不应存在；旧 PendingIntent 迟到也不再拉面板。
            DiagLog.line(ctx, "quick entry skipped: entry off");
            return;
        }
        KeyguardManager km = (KeyguardManager) ctx.getSystemService(Context.KEYGUARD_SERVICE);
        if (km != null && km.isKeyguardLocked()) {
            DiagLog.line(ctx, "quick entry skipped: keyguard locked");
            return;
        }
        if (!RstarAccessibilityService.isRunning()) {
            DiagLog.line(ctx, "quick entry skipped: service not connected");
            return;
        }
        if (!RstarAccessibilityService.showPanelForDraft(0)) {
            DiagLog.line(ctx, "quick entry skipped: panel refused");
            return;
        }
        DiagLog.line(ctx, "quick entry panel requested");
    }

    /** 结果码转用户可见原因（文案集中在各语言目录的 strings.xml）。 */
    static String reason(Context ctx, int code) {
        switch (code) {
            case ERR_AMOUNT:
                return ctx.getString(R.string.quick_err_amount);
            case ERR_BOOK:
                return ctx.getString(R.string.quick_err_book);
            case ERR_REFS:
                return ctx.getString(R.string.quick_err_refs);
            case ERR_CATEGORY:
                return ctx.getString(R.string.quick_err_category);
            case ERR_TRANSFER:
                return ctx.getString(R.string.quick_err_transfer);
            case ERR_PARAM:
                return ctx.getString(R.string.quick_err_param);
            default:
                return ctx.getString(R.string.quick_err_storage);
        }
    }
}
