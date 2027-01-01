package com.cxincx.rstar;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.widget.Toast;

import com.cxincx.rstar_flutter.R;

/**
 * 快捷设置磁贴入口（ADR-0079；与通知卡片 OCR 按钮共用透明触发页和同一 AutoOcr 流程，
 * 入口关系见 ADR-0113）。
 *
 * <p>系统按需绑定本服务，本类只更新磁贴状态；点击通过系统
 * {@code startActivityAndCollapse} 拉起透明 {@link AutoOcrTriggerActivity}，
 * 由系统负责收起面板并恢复底层应用，不在磁贴里直接跑 OCR、不保活、不读 Rust configs 镜像。
 */
public class AutoOcrTileService extends TileService {

    @Override
    public void onStartListening() {
        super.onStartListening();
        WatchedPackages.ensureLoaded(this);
        updateTile();
    }

    @Override
    public void onTileAdded() {
        super.onTileAdded();
        WatchedPackages.ensureLoaded(this);
        updateTile();
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onClick() {
        Context app = getApplicationContext();
        WatchedPackages.ensureLoaded(app != null ? app : this);
        if (isLocked()) {
            if (app != null) {
                Toast.makeText(app, R.string.ocr_keyguard_locked, Toast.LENGTH_SHORT).show();
                try {
                    AutoEventPipeline.diagResolution(
                            app, "ocr stage=precheck reason=KeyguardLocked");
                } catch (Throwable ignored) {
                    // 诊断失败不影响锁屏拒绝。
                }
            }
            return;
        }
        Intent intent = new Intent(this, AutoOcrTriggerActivity.class);
        intent.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK
                        | Intent.FLAG_ACTIVITY_NO_HISTORY
                        | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
                        | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                launchWithPendingIntent(this, intent);
            } else {
                startActivityAndCollapse(intent);
            }
        } catch (Throwable t) {
            if (app != null) {
                try {
                    AutoEventPipeline.diagResolution(
                            app, "ocr stage=tile reason=TriggerFailed");
                } catch (Throwable ignored) {
                    // 诊断失败不影响兜底启动。
                }
            }
            try {
                startActivity(intent);
            } catch (Throwable ignored) {
                // 系统拒绝启动时无更多可用入口。
            }
        }
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private static void launchWithPendingIntent(TileService service, Intent intent) {
        PendingIntent pending = PendingIntent.getActivity(
                service,
                0,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        service.startActivityAndCollapse(pending);
    }

    private void updateTile() {
        Tile tile = getQsTile();
        if (tile == null) {
            return;
        }
        int reasonRes = AutoOcr.unavailableReasonRes(this);
        if (reasonRes != 0) {
            tile.setState(Tile.STATE_UNAVAILABLE);
            // Tile.setSubtitle 仅 API 29+ 存在；minSdk 24 上直接调用会 NoSuchMethodError。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                tile.setSubtitle(getString(reasonRes));
            }
        } else {
            tile.setState(Tile.STATE_ACTIVE);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                tile.setSubtitle(getString(R.string.ocr_tile_ready));
            }
        }
        tile.setContentDescription(getString(R.string.ocr_tile_label));
        tile.updateTile();
    }
}
