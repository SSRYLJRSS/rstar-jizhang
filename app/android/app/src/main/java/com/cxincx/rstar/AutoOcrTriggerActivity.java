package com.cxincx.rstar;

import android.app.Activity;
import android.content.Context;
import android.os.Bundle;

/**
 * 截图 OCR 的透明触发页（ADR-0079 磁贴入口；ADR-0113 通知卡片入口共用本页）。
 *
 * <p>{@code TileService.startActivityAndCollapse} 与通知卡片的 Activity PendingIntent
 * 都需要 Activity 作为收起面板并恢复底层应用焦点的落点；本页不设置界面、不进入最近
 * 任务，发起 OCR 后立即结束，后续 350ms 稳定期由 {@link AutoOcr} 等待底层窗口状态
 * 恢复，避免被截进画面或滞留。
 */
public final class AutoOcrTriggerActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        overridePendingTransition(0, 0);
        Context app = getApplicationContext();
        if (app != null) {
            AutoOcr.request(app);
        }
        finish();
        overridePendingTransition(0, 0);
    }
}
