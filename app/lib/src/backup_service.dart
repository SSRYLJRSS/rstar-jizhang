// 备份服务（WP-23b）：本地备份目录、自动备份判定、保留份数清理。
//
// 目录 = 应用外置私有目录（Android 10+ 免权限，可用文件管理器/数据线取走）；
// 备份/恢复本体在 Rust（`create_backup` / `restore_backup`），本文件只做编排。
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'cloud/alipan.dart';
import 'format.dart';
import 'rust/api.dart';

/// 自动备份配置键。
const String kAutoBackupKey = 'auto_backup';
/// 自动备份间隔（小时）。
const String kAutoBackupIntervalKey = 'auto_backup_interval_hours';
/// 本地保留份数。
const String kAutoBackupKeepKey = 'auto_backup_keep';
/// 上次备份时间（毫秒）。
const String kBackupLastMsKey = 'backup_last_ms';
/// 上次备份错误（人读，页面展示）。
const String kBackupLastErrorKey = 'backup_last_error';

/// 备份目录名（作品牌可读目录；新数据落在 R星记账 目录）。
const String kBackupDirName = 'R星记账备份';
/// 旧品牌目录：只读扫描，改名前的历史备份仍可恢复（新备份不写入）。
const String kBackupLegacyDirName = '小星记账备份';

/// 备份编排服务。
class BackupService {
  BackupService._();

  static String? _cachedDir;

  /// 备份目录（不存在则创建）。
  static Future<String> backupDir() async {
    final cached = _cachedDir;
    if (cached != null) return cached;
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {
      base = null;
    }
    base ??= await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/$kBackupDirName');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cachedDir = dir.path;
    return dir.path;
  }

  /// 旧品牌备份目录（存在才返回；只读，供改名前的备份恢复/删除）。
  static Future<String> legacyBackupDir() async {
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {
      base = null;
    }
    base ??= await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/$kBackupLegacyDirName');
    return await dir.exists() ? dir.path : '';
  }

  /// 立即备份（返回备份文件）。
  static Future<BackupFileDto> createNow({String appVersion = '1.0.0'}) async {
    final dir = await backupDir();
    final file = await createBackup(
      dir: dir,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      appVersion: appVersion,
    );
    await setConfig(
      key: kBackupLastMsKey,
      value: '${DateTime.now().millisecondsSinceEpoch}',
    );
    await setConfig(key: kBackupLastErrorKey, value: '');
    final keep = int.tryParse(await getConfig(key: kAutoBackupKeepKey)) ?? 5;
    await _prune(keep);
    // WP-23c：开了「自动上传」且已连接 → 后台静默上传（失败不影响本地备份）
    unawaited(_maybeCloudUpload(file));
    return file;
  }

  /// 自动上传（失败静默；原因记到 [kBackupLastErrorKey]）。
  static Future<void> _maybeCloudUpload(BackupFileDto file) async {
    try {
      if (await getConfig(key: kAlipanAuto) != '1') return;
      if (!await AlipanClient.connected()) return;
      await AlipanClient.upload(file.path, name: file.name);
      final keep = int.tryParse(await getConfig(key: kAlipanKeep)) ?? 5;
      await AlipanClient.prune(keep);
    } catch (e) {
      try {
        await setConfig(key: kBackupLastErrorKey, value: '云盘：${errorText(e)}');
      } catch (_) {}
    }
  }

  /// 按保留份数删除最旧的备份（安全副本不受影响）。
  static Future<void> _prune(int keep) async {
    try {
      final list = await listBackups(dir: await backupDir());
      if (list.length <= keep) return;
      for (final f in list.sublist(keep)) {
        await deleteBackup(dir: await backupDir(), path: f.path);
      }
    } catch (_) {
      // 清理失败不影响备份本身
    }
  }

  /// 自动备份检查（App 启动 / 回前台时调用）：
  /// 开关打开、距上次 ≥ 间隔 → 静默备份 + 清理。
  static Future<bool> maybeAutoBackup() async {
    try {
      final enabled = await getConfig(key: kAutoBackupKey);
      if (enabled != '1') return false;
      final interval = int.tryParse(
            await getConfig(key: kAutoBackupIntervalKey),
          ) ??
          24;
      final keepRaw = int.tryParse(await getConfig(key: kAutoBackupKeepKey));
      final keep = (keepRaw == null || keepRaw <= 0) ? 5 : keepRaw;
      final last = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (last > 0 && now - last < interval * 3600 * 1000) {
        return false;
      }
      final file = await createNow();
      await _prune(keep);
      return file.valid;
    } catch (e) {
      try {
        await setConfig(key: kBackupLastErrorKey, value: errorText(e));
      } catch (_) {
        // 忽略
      }
      return false;
    }
  }
}
