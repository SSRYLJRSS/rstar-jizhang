package com.cxincx.rstar;

import android.app.PendingIntent;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.widget.Toast;

import com.cxincx.rstar_flutter.R;

/**
 * 快捷设置磁贴「通知栏记账」（ADR-0069）。
 *
 * <p>磁贴是入口/开关，不是保活：它只能快速把卡片与前台服务重新打开，不能阻止
 * 系统回收无障碍服务。无障碍未连接时只提示并打开 App，不调用
 * {@code startForegroundService}（Android 12+ 后台启动限制）。
 */
public class RstarQuickTileService extends TileService {

    /** 设置页/磁贴写状态后让系统重新回调 {@link #onStartListening()}。 */
    static void requestTileUpdate(Context ctx) {
        if (ctx == null || Build.VERSION.SDK_INT < 24) {
            return;
        }
        try {
            TileService.requestListeningState(
                    ctx, new ComponentName(ctx, RstarQuickTileService.class));
        } catch (RuntimeException e) {
            // 磁贴未添加/系统不支持：静默，页面与卡片本身不受影响。
        }
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        updateTile();
    }

    private void updateTile() {
        Tile tile = getQsTile();
        if (tile == null) {
            return;
        }
        boolean entry = AutoPrefs.entryEnabled(this);
        boolean running = RstarAccessibilityService.isRunning();
        boolean permission = AutoStateBridge.notificationPermissionGranted(this);
        boolean channel = AutoStateBridge.keepaliveChannelEnabled(this);
        tile.setState(entry ? Tile.STATE_ACTIVE : Tile.STATE_INACTIVE);
        tile.setLabel(getString(R.string.tile_label));
        tile.setIcon(Icon.createWithResource(this, R.drawable.ic_tile_rstar));
        if (Build.VERSION.SDK_INT >= 29) {
            String subtitle = null;
            if (entry && !running) {
                subtitle = getString(R.string.tile_subtitle_no_service);
            } else if (entry && !permission) {
                subtitle = getString(R.string.tile_subtitle_no_permission);
            } else if (entry && !channel) {
                subtitle = getString(R.string.tile_subtitle_channel_off);
            }
            tile.setSubtitle(subtitle);
        }
        tile.updateTile();
    }

    @Override
    public void onClick() {
        super.onClick();
        boolean target = !AutoPrefs.entryEnabled(this);
        if (target && !RstarAccessibilityService.isRunning()) {
            // 磁贴不能把无障碍服务拉起来：只提示并打开 App 让用户去授权。
            toast(R.string.tile_need_service);
            openApp();
            return;
        }
        if (target) {
            AutoStateBridge.setEntryEnabled(this, true);
            if (!AutoStateBridge.notificationPermissionGranted(this)) {
                toast(R.string.tile_no_permission);
            } else if (!ServiceKeepAlive.foregroundStarted()) {
                toast(R.string.tile_failed);
                openApp();
            } else {
                toast(R.string.tile_on);
            }
        } else {
            AutoStateBridge.setEntryEnabled(this, false);
            toast(R.string.tile_off);
        }
        updateTile();
    }

    private void toast(int res) {
        Toast.makeText(this, res, Toast.LENGTH_SHORT).show();
    }

    @SuppressWarnings("deprecation")
    private void openApp() {
        Intent launch = getPackageManager().getLaunchIntentForPackage(getPackageName());
        if (launch == null) {
            return;
        }
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                // API 34 起旧的 Intent 重载被废弃；PendingIntent 版本对所有版本可用。
                startActivityAndCollapse(
                        PendingIntent.getActivity(
                                this,
                                0,
                                launch,
                                PendingIntent.FLAG_IMMUTABLE
                                        | PendingIntent.FLAG_UPDATE_CURRENT));
            } else {
                startActivityAndCollapse(launch);
            }
        } catch (RuntimeException e) {
            DiagLog.line(this, "tile open app failed: " + e);
        }
    }
}
