// 备份服务（WP-23b）：本地备份目录、自动备份判定、保留份数清理。
//
// 目录 = 应用外置私有目录（Android 10+ 免权限，可用文件管理器/数据线取走）；
// 备份/恢复本体在 Rust（`create_backup` / `restore_backup`），本文件只做编排。
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'cloud/alipan.dart';
import 'db.dart';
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

/// 自动上传开关。
const String kAlipanUploadModeKey = 'alipan_upload_mode';

/// 自动上传节奏：`instant` = 每笔账后（节流）；`daily` = App 运行时每日一次。
const String kAlipanUploadInstant = 'instant';
const String kAlipanUploadDaily = 'daily';

/// 上次自动上传时间（毫秒）。
const String kAlipanLastUploadMsKey = 'alipan_last_upload_ms';

/// 本地 `.rstar` 备份文件（不解密，仅文件元数据）。
class RstarFileInfo {
  /// 创建。
  const RstarFileInfo({
    required this.path,
    required this.name,
    required this.sizeBytes,
    required this.createdMs,
    this.encrypted,
  });

  /// 绝对路径。
  final String path;

  /// 文件名。
  final String name;

  /// 字节数。
  final int sizeBytes;

  /// 修改时间（毫秒 UTC）。
  final int createdMs;

  /// 是否加密；`null` = 尚未探测/探测失败。
  final bool? encrypted;
}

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

  /// 扫描目录内 `.rstar` 文件（只读中央目录探测加密态，不解密内容）。
  static Future<List<RstarFileInfo>> listRstarFiles(String dir) async {
    final d = Directory(dir);
    if (!await d.exists()) return const <RstarFileInfo>[];
    final out = <RstarFileInfo>[];
    await for (final e in d.list(followLinks: false)) {
      if (e is! File || !e.path.toLowerCase().endsWith('.rstar')) continue;
      final st = await e.stat();
      bool? encrypted;
      try {
        encrypted = await rstarPackageEncrypted(path: e.path);
      } catch (_) {
        encrypted = null;
      }
      out.add(
        RstarFileInfo(
          path: e.path,
          name: e.uri.pathSegments.last,
          sizeBytes: st.size,
          createdMs: st.modified.millisecondsSinceEpoch,
          encrypted: encrypted,
        ),
      );
    }
    out.sort((a, b) => b.createdMs.compareTo(a.createdMs));
    return out;
  }

  /// 立即备份为 `.rstar`；`password == null` 生成 v2 未加密包。
  static Future<RstarBackupDto> createRstarNow({String? password}) async {
    final dir = await backupDir();
    final dto = await createRstarBackup(
      dir: dir,
      password: password,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    await setConfig(
      key: kBackupLastMsKey,
      value: '${DateTime.now().millisecondsSinceEpoch}',
    );
    await setConfig(key: kBackupLastErrorKey, value: '');
    final keep = int.tryParse(await getConfig(key: kAutoBackupKeepKey)) ?? 5;
    await _pruneRstar(keep);
    return dto;
  }

  /// 轻量 `.db` 快照（仅自动云上传使用）。
  static Future<BackupFileDto> createNow({String appVersion = '1.0.0'}) async {
    final dir = await backupDir();
    return createBackup(
      dir: dir,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      appVersion: appVersion,
    );
  }

  /// 删除本地 `.rstar` 文件。
  static Future<void> deleteRstarFile(String path) async {
    final f = File(path);
    if (await f.exists()) await f.delete();
  }

  /// 自动云上传统一入口：按 `alipan_upload_mode` 决定节奏。
  ///
  /// - `instant`：每笔账后调用，5 秒节流合并连续记账；
  /// - `daily`：App 启动/回前台调用，距上次 ≥ 24h 才传；
  /// - 两种模式都只上传轻量 `.db` 快照（ADR-0050）。
  static Future<void> maybeCloudUpload({required bool instant}) async {
    if (_uploading) return;
    try {
      if (await getConfig(key: kAlipanAuto) != '1') return;
      if (!await AlipanClient.connected()) return;
      final mode =
          await getConfig(key: kAlipanUploadModeKey) == kAlipanUploadDaily
          ? kAlipanUploadDaily
          : kAlipanUploadInstant;
      if (instant && mode != kAlipanUploadInstant) return;
      if (!instant && mode != kAlipanUploadDaily) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final last =
          int.tryParse(await getConfig(key: kAlipanLastUploadMsKey)) ?? 0;
      final wait = instant ? 5000 : 24 * 3600 * 1000;
      if (last > 0 && now - last < wait) return;
      _uploading = true;
      final file = await createNow();
      await AlipanClient.upload(file.path, name: file.name);
      await setConfig(key: kAlipanLastUploadMsKey, value: '$now');
      final keep = int.tryParse(await getConfig(key: kAlipanKeep)) ?? 5;
      await AlipanClient.prune(keep);
    } catch (e) {
      try {
        await setConfig(key: kBackupLastErrorKey, value: '云盘：${errorText(e)}');
      } catch (_) {}
    } finally {
      _uploading = false;
    }
  }

  static bool _uploading = false;

  /// 按保留份数删除最旧的 `.rstar`（旧 `.db` 不动）。
  static Future<void> _pruneRstar(int keep) async {
    try {
      final list = await listRstarFiles(await backupDir());
      if (list.length <= keep) return;
      for (final f in list.sublist(keep)) {
        await deleteRstarFile(f.path);
      }
    } catch (_) {
      // 清理失败不影响备份本身
    }
  }

  /// 自动备份检查（App 启动 / 回前台时调用）：
  /// 开关打开、距上次 ≥ 间隔 → 静默生成 v2 未加密 `.rstar` + 清理。
  static Future<bool> maybeAutoBackup() async {
    try {
      await ensureDb();
    } catch (_) {
      // 库打不开由首页/外壳报错；这里不落「备份失败」，避免误导
      return false;
    }
    // 云盘「每日」节奏与本地自动备份开关相互独立
    unawaited(maybeCloudUpload(instant: false));
    String? enabled;
    try {
      enabled = await getConfig(key: kAutoBackupKey);
    } catch (_) {
      return false;
    }
    if (enabled != '1') return false;
    try {
      final interval =
          int.tryParse(await getConfig(key: kAutoBackupIntervalKey)) ?? 24;
      final keepRaw = int.tryParse(await getConfig(key: kAutoBackupKeepKey));
      final keep = (keepRaw == null || keepRaw <= 0) ? 5 : keepRaw;
      final last = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (last > 0 && now - last < interval * 3600 * 1000) {
        return false;
      }
      final dto = await createRstarNow();
      await _pruneRstar(keep);
      return dto.sizeBytes > 0;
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

/// 是否为空库打开前的瞬态错误（旧版本启动竞态留下的脏值）。
///
/// 这类错误既不该展示，也不该长期留在配置里：下次读取时清掉。
bool isTransientBackupError(String message) => message.contains('数据库未打开');
