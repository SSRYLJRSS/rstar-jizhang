package com.cxincx.rstar;

import android.content.Context;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.widget.Toast;

import com.cxincx.rstar_flutter.R;

/**
 * 快捷设置磁贴入口（ADR-0079，P3 唯一 OCR 触发入口）。
 *
 * <p>系统按需绑定本服务，本类只更新磁贴状态并把点击转交 {@link AutoOcr}；
 * 不在磁贴里做 OCR、不保活、不读 Rust configs 镜像。
 */
public class AutoOcrTileService extends TileService {

    @Override
    public void onStartListening() {
        super.onStartListening();
        updateTile();
    }

    @Override
    public void onTileAdded() {
        super.onTileAdded();
        updateTile();
    }

    @Override
    public void onClick() {
        Context app = getApplicationContext();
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
        AutoOcr.request(this);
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
