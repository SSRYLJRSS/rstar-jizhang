// 备份服务（WP-23b）：本地备份目录、自动备份判定、保留份数清理。
//
// 目录 = 应用外置私有目录（Android 10+ 免权限，可用文件管理器/数据线取走）；
// 备份/恢复本体在 Rust（`create_backup` / `restore_backup`），本文件只做编排。
//
// 云上传只走一条统一管线：在临时目录现打一份独立 v5 `external_sync` 包上传到
// 云端 `v5/`（已存口令 = AES-256；无口令须已持久化一次性明文确认 ack，口令读取
// 失败直接失败不降明文），临时目录在 `finally` 删除，不落备份记录、不碰本地
// 自动备份目录。
//
// 本地立即备份/自动备份写 v5 `embedded`；无已存口令的自动本地备份不生成明文包。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'package:path_provider/path_provider.dart';

import 'backup_network_policy.dart';
import 'backup_settings.dart';
import 'cloud/alipan.dart';
import 'cloud/backup_password_store.dart';
import 'cloud/backup_quick_sync.dart';
import 'cloud/cloud_restore_temp.dart';
import 'cloud/recovery_coordinator.dart';
import 'cloud/retention_engine.dart';
import 'cloud/sha256.dart' as shared_sha256;
import 'cloud/webdav_backend.dart';
import 'cloud/webdav_credentials.dart';
import 'db.dart';
import 'format.dart';
import 'l10n.dart';
import 'network_gate.dart';
import 'platform/channel.dart';
import 'platform/storage_space.dart';
import 'rust/api.dart';

export 'backup_settings.dart'
    show kAutoBackupKey, kAutoBackupIntervalKey, kAutoBackupKeepKey;
export 'cloud/backup_quick_sync.dart'
    show kBackupLastAttemptMsKey, kBackupLastSyncedIdKey, kBackupDbDirtySeqKey;

/// 上次备份时间（毫秒）。
const String kBackupLastMsKey = 'backup_last_ms';

/// 上次备份错误（人读，页面展示）。
const String kBackupLastErrorKey = 'backup_last_error';

/// 备份目录名（作品牌可读目录；新数据落在 R星记账 目录）。
const String kBackupDirName = 'R星记账备份';

/// 自动上传开关。
const String kAlipanUploadModeKey = 'alipan_upload_mode';

/// 自动上传节奏：`instant` = 每笔账后（节流）；`daily` = App 运行时每日一次。
const String kAlipanUploadInstant = 'instant';
const String kAlipanUploadDaily = 'daily';

/// 云端「包含加密备份包」开关。
const String kCloudIncludeBundleKey = 'cloud_include_bundle';

/// 上次已上传的加密包文件名（去重）。
const String kCloudLastBundleNameKey = 'cloud_last_bundle_name';

/// 无已存口令时手动云上传/开启自动上传的一次性明文风险确认（本机 Excluded）。
const String kCloudPlainUploadAckKey = 'cloud_plain_upload_ack';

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

/// 一次云上传的结果：上传到 `v5/` 的 `.rstar` 包名。
class CloudUploadOutcome {
  /// 创建。
  const CloudUploadOutcome({required this.rstarName});

  /// 最终上传的 `.rstar` 包名（同名冲突追加 `-N` 后的名字）。
  final String rstarName;
}

/// 自动云上传尝试的结果（供统一调度聚合，不改变旧调用面的静默语义）。
class CloudAutoOutcome {
  /// 创建。
  const CloudAutoOutcome({
    this.attempted = false,
    this.succeeded = false,
    this.skipped = true,
    this.needsWifiConfirmation = false,
    this.networkDisabled = false,
    this.error = '',
  });

  /// 是否真正发起过上传尝试。
  final bool attempted;

  /// 上传是否成功。
  final bool succeeded;

  /// 是否跳过（开关关闭/退避/未连接/等待口令等）。
  final bool skipped;

  /// 是否因 Wi-Fi 门控等待确认（自动路径一般为跳过）。
  final bool needsWifiConfirmation;

  /// 是否因联网总开关关闭跳过。
  final bool networkDisabled;

  /// 已写入配置的可读错误（空 = 无错误）。
  final String error;
}

/// 备份编排服务。
class BackupService {
  BackupService._();

  static String? _cachedDir;

  /// 测试用：覆盖真实磁盘剩余空间查询（默认走 `PlatformChannel.storageFreeBytes`）。
  @visibleForTesting
  static StorageFreeBytesFn? debugStorageFreeBytes;

  static Future<void> _ensureBackupSpace(String path) async {
    final estimate = await estimateRstarBackup();
    await ensureStorageSpace(
      path: path,
      requiredBytes: estimate.requiredFreeBytes.toInt(),
      freeBytes: debugStorageFreeBytes ?? PlatformChannel.storageFreeBytes,
    );
  }

  static Future<void> _ensureRstarSpace(
    String path,
    RstarBackupPhotosMode mode,
  ) async {
    final estimate = await estimateRstarBackupV5(photosMode: mode);
    await ensureStorageSpace(
      path: path,
      requiredBytes: estimate.requiredFreeBytes.toInt(),
      freeBytes: debugStorageFreeBytes ?? PlatformChannel.storageFreeBytes,
    );
  }

  /// 备份目录（不存在则创建）。
  static Future<String> backupDir() async {
    final cached = _cachedDir;
    if (cached != null) {
      final dir = Directory(cached);
      if (!await dir.exists()) await dir.create(recursive: true);
      return cached;
    }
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

  /// 立即备份为 `.rstar` v5 本地 `embedded` 包（含规则覆盖与受管订阅）。
  ///
  /// `password == null` 生成明文包；`password != null` 生成 AES-256 包。
  static Future<RstarBackupV5Dto> createRstarNow({String? password}) =>
      _createRstarNow(password: password, auto: false);

  static Future<RstarBackupV5Dto> _createRstarNow({
    String? password,
    required bool auto,
  }) async {
    final dir = await backupDir();
    await _ensureRstarSpace(dir, RstarBackupPhotosMode.embedded);
    final now = _nowMs();
    final identity = await _resolveIdentity(dir: dir);
    final dto = await createRstarBackupV5(
      dir: dir,
      password: password,
      nowMs: now,
      appVersion: await _resolveAppVersion(),
      photosMode: RstarBackupPhotosMode.embedded,
      deviceName: identity.deviceName,
      installId: identity.installId,
    );
    final named = await _applyRstarFileName(
      dto,
      identity: identity,
      nowMs: now,
      auto: auto,
    );
    await setConfig(key: kBackupLastMsKey, value: '$now');
    await setConfig(key: kBackupLastErrorKey, value: '');
    await _sweepLocalRetention(dir: dir, nowMs: now);
    return named;
  }

  static Future<void> _sweepLocalRetention({
    required String dir,
    required int nowMs,
  }) async {
    try {
      final settings = await BackupSettingsStore.load();
      await RetentionEngine.sweep(
        target: LocalRetentionTarget(dir),
        settings: settings,
        nowMs: nowMs,
      );
    } catch (_) {
      // 清理失败不影响备份本身；下次备份再试。
    }
  }

  /// 测试用：覆盖真实版本读取（默认走 `PlatformChannel.appVersion`）。
  @visibleForTesting
  static Future<AppVersion?> Function()? debugAppVersion;

  /// 测试用：冻结当前时间（毫秒）。
  @visibleForTesting
  static int? debugNowMs;

  static int _nowMs() => debugNowMs ?? DateTime.now().millisecondsSinceEpoch;

  static Future<BackupIdentity> _resolveIdentity({String? dir}) async {
    final deviceName = await resolveBackupDeviceName();
    var existing = <String>{};
    if (dir != null) {
      try {
        final directory = Directory(dir);
        if (await directory.exists()) {
          final names = <String>[];
          await for (final entry in directory.list(followLinks: false)) {
            if (entry is File) names.add(entry.uri.pathSegments.last);
          }
          existing = collectInstallIdsForDevice(names, deviceName: deviceName);
        }
      } catch (_) {
        // 目录不可读时仅失去既有 install4 碰撞避让，身份仍按本机值/随机生成。
      }
    }
    final installId = await ensureBackupInstallId(existingInstallIds: existing);
    return BackupIdentity(deviceName: deviceName, installId: installId);
  }

  /// 把 Rust 写出的 v5 包重命名为 B3b 命名规范：
  /// `rstar-<device>-<install4>-<YYYYMMDD-HHmmss>-<auto|manual>[-N].rstar`。
  static Future<RstarBackupV5Dto> _applyRstarFileName(
    RstarBackupV5Dto dto, {
    required BackupIdentity identity,
    required int nowMs,
    required bool auto,
  }) async {
    final source = File(dto.path);
    if (!await source.exists()) return dto;
    final dir = source.parent.path;
    final base = buildRstarBackupBaseName(
      deviceName: identity.deviceName,
      installId: identity.installId,
      nowMs: nowMs,
      auto: auto,
    );
    final targetName = resolveUniqueRstarBackupName(
      base,
      exists: (candidate) =>
          candidate != dto.name &&
          File('$dir${Platform.pathSeparator}$candidate').existsSync(),
    );
    if (targetName == dto.name) return dto;
    final targetPath = '$dir${Platform.pathSeparator}$targetName';
    await source.rename(targetPath);
    return RstarBackupV5Dto(
      path: targetPath,
      name: targetName,
      sizeBytes: dto.sizeBytes,
      createdMs: dto.createdMs,
      photoCount: dto.photoCount,
      encrypted: dto.encrypted,
      formatVersion: dto.formatVersion,
      ruleOverrideIncluded: dto.ruleOverrideIncluded,
      ruleSubscriptionCount: dto.ruleSubscriptionCount,
      photosMode: dto.photosMode,
      photoScope: dto.photoScope,
      domains: dto.domains,
      settingsIncluded: dto.settingsIncluded,
    );
  }

  /// 真实应用版本名；原生不可用时返回 `unknown`（不再硬编码 `1.0.0`）。
  static Future<String> _resolveAppVersion() async {
    try {
      final version = await (debugAppVersion ?? PlatformChannel.appVersion)();
      final name = version?.versionName.trim() ?? '';
      return name.isEmpty ? 'unknown' : name;
    } catch (_) {
      return 'unknown';
    }
  }

  /// 轻量 `.db` 快照（旧版兼容路径；云上传只传 `.rstar`）。
  static Future<BackupFileDto> createNow({
    String? appVersion,
    String? dir,
  }) async {
    final target = dir ?? await backupDir();
    await _ensureBackupSpace(target);
    final version = appVersion ?? await _resolveAppVersion();
    return createBackup(
      dir: target,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      appVersion: version,
    );
  }

  /// 删除本地 `.rstar` 文件。
  static Future<void> deleteRstarFile(String path) async {
    final f = File(path);
    if (await f.exists()) await f.delete();
    await _deleteLocalSidecars(path);
  }

  static Future<void> _deleteLocalSidecars(String path) async {
    final name = path.split(Platform.pathSeparator).last;
    final lower = name.toLowerCase();
    String? base;
    if (lower.endsWith('.rstar')) {
      base = name.substring(0, name.length - 6);
    } else if (lower.endsWith('.db')) {
      base = name.substring(0, name.length - 3);
    }
    if (base == null) return;
    final metaDir =
        '${File(path).parent.path}${Platform.pathSeparator}'
        '$kRetentionMetaFolderName';
    for (final suffix in const <String>['.lock', '.meta.json']) {
      try {
        final sidecar = File('$metaDir${Platform.pathSeparator}$base$suffix');
        if (await sidecar.exists()) await sidecar.delete();
      } catch (_) {
        // sidecar 清理失败不影响主文件删除结果。
      }
    }
  }

  /// 删除云端 `.rstar` 并同步清理 `v5/meta` 下的 lock/meta sidecar。
  static Future<void> deleteCloudRstarFile({
    required String fileId,
    required String name,
  }) async {
    await AlipanClient.delete(fileId);
    var base = name;
    if (name.toLowerCase().endsWith('.rstar')) {
      base = name.substring(0, name.length - 6);
    }
    for (final sidecar in <String>['$base.lock', '$base.meta.json']) {
      try {
        await AlipanClient.deleteV5MetaFile(sidecar);
      } catch (_) {
        // 与主文件删除同理：sidecar 缺失/失败不掩盖删除结果。
      }
    }
  }

  static bool _uploading = false;
  static bool _webdavUploading = false;

  /// 是否有上传正在执行（页面可据此禁用按钮）。
  static bool get isUploading => _uploading;

  /// 是否有 WebDAV 上传正在执行（独立于阿里云盘上传锁）。
  static bool get isWebDavUploading => _webdavUploading;

  /// 云上传守卫：总开关关闭时抛阿里云盘专用可读异常（供页面映射专有文案）。
  static Future<void> _guardCloud() async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      throw AlipanException('联网总开关已关闭', code: NetworkDisabledException.code);
    }
  }

  static bool _isNetworkDisabled(Object e) =>
      e is NetworkDisabledException ||
      (e is AlipanException && e.code == NetworkDisabledException.code);

  static Future<bool> _networkAllowed() async {
    try {
      await NetworkGate.instance.guard();
      return true;
    } on NetworkDisabledException {
      return false;
    }
  }

  /// 自动云上传兼容入口：读取统一设置后委托 [tryAutoCloudUpload]。
  ///
  /// 快速同步开启时云上传只由 `BackupCoordinator.runQuickSyncIfEnabled()` 的
  /// 快照 ID 比较驱动，旧即时入口不再绕过该检查。
  static Future<void> maybeCloudUpload({required bool instant}) async {
    if (!await _networkAllowed()) return;
    BackupSettings settings;
    try {
      settings = await BackupSettingsStore.load();
    } catch (_) {
      return;
    }
    await tryAutoCloudUpload(settings: settings, instant: instant);
  }

  /// 自动云上传核心：统一 Wi-Fi 门控、口令/明文 ack、退避与错误落盘。
  static Future<CloudAutoOutcome> tryAutoCloudUpload({
    required BackupSettings settings,
    required bool instant,
  }) async {
    if (_uploading) return const CloudAutoOutcome();
    // 恢复期间不生成快照/不写云端。
    if (RecoveryCoordinator.instance.inProgress) {
      return const CloudAutoOutcome();
    }
    if (!await _networkAllowed()) {
      return const CloudAutoOutcome(networkDisabled: true);
    }
    if (!settings.autoBackup) return const CloudAutoOutcome();
    var wroteError = '';
    try {
      // 在途翻转：读配置后、写任何错误/时间键前再确认一次总开关。
      if (!await _networkAllowed()) {
        return const CloudAutoOutcome(networkDisabled: true);
      }
      final network = await BackupNetworkPolicy.decideWithSettings(
        settings: settings,
        manual: false,
      );
      if (network != BackupNetworkDecision.allowed) {
        return const CloudAutoOutcome();
      }
      // 快速同步开启时只能先比较云端快照 ID；旧即时触发不再直接上传。
      if (settings.quickSync || instant) return const CloudAutoOutcome();
      final s = _strings();
      if (await AlipanClient.needsReauth()) {
        wroteError = s.alipanNeedsReauth;
        await _setCloudError(wroteError);
        return CloudAutoOutcome(error: wroteError);
      }
      if (!await AlipanClient.connected()) {
        wroteError = s.backupCloudNotConnected;
        await _setCloudError(wroteError);
        return CloudAutoOutcome(error: wroteError);
      }
      // 无已存口令且未持久化一次明文确认：自动上传跳过并提示设置口令，
      // 不降级为未经确认的明文上传；密码子系统异常同样不降级。
      bool hasSavedPassword;
      try {
        hasSavedPassword = (await BackupPasswords.store.status()).has;
      } catch (_) {
        wroteError = s.backupPasswordUnavailable;
        await _setCloudError(wroteError);
        return CloudAutoOutcome(error: wroteError);
      }
      if (!hasSavedPassword) {
        final ack = await getConfig(key: kCloudPlainUploadAckKey);
        if (ack != '1') {
          wroteError = s.cloudPlainUploadNeedsPassword;
          await _setCloudError(wroteError);
          return CloudAutoOutcome(error: wroteError);
        }
      }
      final now = _nowMs();
      final lastSuccess =
          int.tryParse(await getConfig(key: kAlipanLastUploadMsKey)) ?? 0;
      final lastAttempt =
          int.tryParse(await getConfig(key: kAlipanLastAttemptMsKey)) ?? 0;
      final failedSinceSuccess = lastAttempt > lastSuccess;
      if (instant) {
        final wait = failedSinceSuccess ? 30000 : 5000;
        if (lastAttempt > 0 && now - lastAttempt < wait) {
          return const CloudAutoOutcome();
        }
      } else {
        final intervalMs = settings.autoBackupIntervalHours * 3600 * 1000;
        if (lastSuccess > 0 && now - lastSuccess < intervalMs) {
          return const CloudAutoOutcome();
        }
        if (failedSinceSuccess &&
            lastAttempt > 0 &&
            now - lastAttempt < 900000) {
          return const CloudAutoOutcome();
        }
      }
      _uploading = true;
      await uploadLatest(auto: true);
      return const CloudAutoOutcome(
        attempted: true,
        succeeded: true,
        skipped: false,
      );
    } on NetworkDisabledException {
      // 总开关在途关闭：保持 alipan_* 状态不变，静默跳过本轮。
      return const CloudAutoOutcome(networkDisabled: true);
    } catch (e) {
      if (_isNetworkDisabled(e)) {
        return const CloudAutoOutcome(networkDisabled: true);
      }
      var message = wroteError;
      try {
        final s = _strings();
        message = userError(e, s);
        await _setCloudError(message);
      } catch (_) {
        // 错误落盘失败不掩盖上传失败。
      }
      return CloudAutoOutcome(attempted: true, skipped: false, error: message);
    } finally {
      _uploading = false;
    }
  }

  /// 统一上传管线：临时目录现打 `.rstar` → 上传到云端 `v5/` → 旧根目录分池清理。
  ///
  /// 「立即上传」与自动上传共用本方法；失败时抛出，由调用方决定 toast。
  /// 只传 `.rstar`，绝不生成或上传 `.db` 快照，也不依赖本地备份目录与
  /// `cloud_include_bundle` 开关。
  static Future<CloudUploadOutcome> uploadLatest({
    bool auto = false,
    bool allowCellular = false,
  }) async {
    // 前置门控必须在写 `alipan_last_attempt_ms` 之前，关闭态零副作用。
    await _guardCloud();
    final now = _nowMs();
    final settings = await BackupSettingsStore.load();
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: !auto,
      allowCellular: allowCellular,
    );
    if (network == BackupNetworkDecision.needsWifiConfirmation ||
        network == BackupNetworkDecision.skippedWifiOnly) {
      throw const WifiConfirmationRequiredException();
    }
    Directory? work;
    var attemptRecorded = false;
    var networkDisabled = false;
    try {
      final uploadDirtySeq = await BackupQuickSync.readDirtySeq();
      final password = await _resolveCloudUploadPassword();
      final appVersion = await _resolveAppVersion();
      final identity = await _resolveIdentity();
      final temp = await getTemporaryDirectory();
      final estimate = await estimateRstarBackupV5(
        photosMode: RstarBackupPhotosMode.externalSync,
      );
      await ensureStorageSpace(
        path: temp.path,
        requiredBytes: estimate.requiredFreeBytes.toInt(),
        freeBytes: debugStorageFreeBytes ?? PlatformChannel.storageFreeBytes,
      );
      final createdWork = Directory('${temp.path}/rstar-upload-$now');
      work = createdWork;
      await createdWork.create(recursive: true);
      final pkg = await createRstarBackupV5(
        dir: createdWork.path,
        password: password,
        nowMs: now,
        appVersion: appVersion,
        photosMode: RstarBackupPhotosMode.externalSync,
        deviceName: identity.deviceName,
        installId: identity.installId,
      );
      final named = await _applyRstarFileName(
        pkg,
        identity: identity,
        nowMs: now,
        auto: auto,
      );
      await _guardCloud();
      final uploaded = await uploadRefuse(
        File(named.path),
        named.name,
        '.rstar',
      );
      await _guardCloud();
      final uploadedFile = File(named.path);
      final sha256 = shared_sha256.sha256HexOf(
        await uploadedFile.readAsBytes(),
      );
      var metaWritten = false;
      try {
        await _writeAlipanV5Meta(
          uploaded: uploaded,
          pkg: named,
          sha256: sha256,
          appVersion: appVersion,
          identity: identity,
          nowMs: now,
        );
        metaWritten = true;
      } catch (e) {
        // `.rstar` 已落盘；meta 写失败只记告警，不推翻上传与后续游标刷新。
        debugPrint('[backup] write v5 meta failed: $e');
      }
      await _guardCloud();
      try {
        await RetentionEngine.sweep(
          target: const AlipanRetentionTarget(),
          settings: settings,
          nowMs: now,
        );
      } catch (_) {
        // 保留清理失败不推翻已成功上传；下次上传再试。
      }
      await _guardCloud();
      try {
        await BackupQuickSync.recordUploaded(
          target: kBackupSyncTargetAlipan,
          name: uploaded.name,
          sha256: metaWritten ? sha256 : '',
          dirtySeq: uploadDirtySeq,
        );
      } catch (_) {
        // 同步游标落盘失败不得覆盖已成功上传。
      }
      await setConfig(key: kAlipanLastUploadMsKey, value: '$now');
      await setConfig(key: kAlipanLastUploadNameKey, value: uploaded.name);
      await setConfig(key: kAlipanLastErrorKey, value: '');
      try {
        await setConfig(key: kAlipanLastAttemptMsKey, value: '$now');
      } catch (_) {
        // 上传已成功；尝试时间落盘失败不得覆盖成功结果。
      }
      attemptRecorded = true;
      return CloudUploadOutcome(rstarName: uploaded.name);
    } on NetworkDisabledException {
      networkDisabled = true;
      rethrow;
    } catch (e) {
      if (_isNetworkDisabled(e)) networkDisabled = true;
      rethrow;
    } finally {
      if (!attemptRecorded && !networkDisabled) {
        try {
          await setConfig(key: kAlipanLastAttemptMsKey, value: '$now');
        } catch (_) {
          // 尝试时间落盘失败不覆盖本次上传/失败结果。
        }
      }
      final createdWork = work;
      if (createdWork != null) {
        try {
          await createdWork.delete(recursive: true);
        } catch (_) {
          // 临时目录清理失败不影响上传结果。
        }
      }
    }
  }

  static Future<void> _writeAlipanV5Meta({
    required AlipanFile uploaded,
    required RstarBackupV5Dto pkg,
    required String sha256,
    required String appVersion,
    required BackupIdentity identity,
    required int nowMs,
  }) async {
    final base = uploaded.name.toLowerCase().endsWith('.rstar')
        ? uploaded.name.substring(0, uploaded.name.length - 6)
        : uploaded.name;
    final target = const AlipanRetentionTarget();
    await target.writeMinAppVersionIfAbsent(appVersion);
    final meta = jsonEncode(<String, dynamic>{
      'format': 'rstar-backup-meta/v1',
      'name': uploaded.name,
      'size': uploaded.size,
      'sha256': sha256,
      'created_ms': nowMs,
      'app_version': appVersion,
      'device_name': identity.deviceName,
      'install_id': identity.installId,
      'photos_mode': pkg.photosMode.name,
      'domains': pkg.domains.map((d) => d.name).toList(growable: false),
    });
    await AlipanClient.writeV5MetaText(name: '$base.meta.json', content: meta);
  }

  /// WebDAV 云上传管线（B3b）：临时 v5 `external_sync` 包 → `v5/` →
  /// `v5/meta` → 目标独立保留清理 → 快速同步游标。
  static Future<CloudUploadOutcome> uploadLatestWebDav({
    bool auto = false,
    bool allowCellular = false,
  }) async {
    if (_webdavUploading) {
      throw const WebDavException(kWebDavErrConflict, message: 'WebDAV 上传正在进行');
    }
    _webdavUploading = true;
    try {
      return await _uploadLatestWebDavInner(
        auto: auto,
        allowCellular: allowCellular,
      );
    } finally {
      _webdavUploading = false;
    }
  }

  static Future<CloudUploadOutcome> _uploadLatestWebDavInner({
    required bool auto,
    required bool allowCellular,
  }) async {
    await _guardCloud();
    final settings = await BackupSettingsStore.load();
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: !auto,
      allowCellular: allowCellular,
    );
    if (network == BackupNetworkDecision.needsWifiConfirmation ||
        network == BackupNetworkDecision.skippedWifiOnly) {
      throw const WifiConfirmationRequiredException();
    }
    final credentials = await const WebDavCredentialStore().load();
    if (credentials == null) {
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: '未配置 WebDAV 凭据',
      );
    }
    final now = _nowMs();
    Directory? work;
    try {
      final uploadDirtySeq = await BackupQuickSync.readDirtySeq();
      final password = await _resolveCloudUploadPassword();
      final appVersion = await _resolveAppVersion();
      final identity = await _resolveIdentity();
      final temp = await getTemporaryDirectory();
      final estimate = await estimateRstarBackupV5(
        photosMode: RstarBackupPhotosMode.externalSync,
      );
      await ensureStorageSpace(
        path: temp.path,
        requiredBytes: estimate.requiredFreeBytes.toInt(),
        freeBytes: debugStorageFreeBytes ?? PlatformChannel.storageFreeBytes,
      );
      final createdWork = Directory('${temp.path}/rstar-webdav-upload-$now');
      work = createdWork;
      await createdWork.create(recursive: true);
      final pkg = await createRstarBackupV5(
        dir: createdWork.path,
        password: password,
        nowMs: now,
        appVersion: appVersion,
        photosMode: RstarBackupPhotosMode.externalSync,
        deviceName: identity.deviceName,
        installId: identity.installId,
      );
      final named = await _applyRstarFileName(
        pkg,
        identity: identity,
        nowMs: now,
        auto: auto,
      );
      await _guardCloud();
      final backend = WebDavBackend.fromCredentials(credentials);
      final uploaded = await backend.uploadV5File(
        file: File(named.path),
        name: named.name,
      );
      final sha256 = shared_sha256.sha256HexOf(
        await File(named.path).readAsBytes(),
      );
      final base = uploaded.name.toLowerCase().endsWith('.rstar')
          ? uploaded.name.substring(0, uploaded.name.length - 6)
          : uploaded.name;
      try {
        final meta = await backend.listV5MetaFiles();
        if (!meta.any((f) => f.name == kBackupMinAppVersionFileName)) {
          await backend.writeV5MetaText(
            name: kBackupMinAppVersionFileName,
            content: jsonEncode(<String, dynamic>{
              'min_app_version': appVersion,
            }),
          );
        }
      } catch (e) {
        // min-app-version 缺失不阻断已上传的快照。
        debugPrint('[backup] write v5 min-app-version failed: $e');
      }
      var metaWritten = false;
      try {
        await backend.writeV5MetaText(
          name: '$base.meta.json',
          content: jsonEncode(<String, dynamic>{
            'format': 'rstar-backup-meta/v1',
            'name': uploaded.name,
            'size': uploaded.size,
            'sha256': sha256,
            'etag': uploaded.etag,
            'created_ms': now,
            'app_version': appVersion,
            'device_name': identity.deviceName,
            'install_id': identity.installId,
            'photos_mode': named.photosMode.name,
            'domains': named.domains.map((d) => d.name).toList(growable: false),
          }),
        );
        metaWritten = true;
      } catch (e) {
        // `.rstar` 已落盘；meta 写失败只记告警，不推翻上传与后续游标刷新。
        debugPrint('[backup] write v5 meta failed: $e');
      }
      try {
        await RetentionEngine.sweep(
          target: WebDavRetentionTarget(backend),
          settings: settings,
          nowMs: now,
        );
      } catch (_) {
        // 清理失败不推翻已成功上传。
      }
      try {
        await BackupQuickSync.recordUploaded(
          target: kBackupSyncTargetWebDav,
          name: uploaded.name,
          etag: uploaded.etag,
          sha256: metaWritten ? sha256 : '',
          dirtySeq: uploadDirtySeq,
        );
      } catch (_) {
        // 游标落盘失败不推翻上传结果。
      }
      return CloudUploadOutcome(rstarName: uploaded.name);
    } finally {
      final createdWork = work;
      if (createdWork != null) {
        try {
          await createdWork.delete(recursive: true);
        } catch (_) {
          // 临时目录清理失败不影响上传结果。
        }
      }
    }
  }

  /// 读取云上传口令：已设置则必须成功读取（失败直接失败不降明文）；
  /// 未设置则要求本机一次性明文风险确认 ack，否则拒绝上传。
  static Future<String?> _resolveCloudUploadPassword() async {
    final s = _strings();
    final BackupPasswordStatus status;
    try {
      status = await BackupPasswords.store.status();
    } catch (_) {
      throw AlipanException(
        s.backupPasswordUnavailable,
        code: 'backup_password_unavailable',
      );
    }
    if (status.has) {
      final String? saved;
      try {
        saved = await BackupPasswords.store.getPassword();
      } catch (_) {
        throw AlipanException(
          s.backupPasswordUnavailable,
          code: 'backup_password_unavailable',
        );
      }
      if (saved == null || saved.isEmpty) {
        throw AlipanException(
          s.backupPasswordUnavailable,
          code: 'backup_password_unavailable',
        );
      }
      return saved;
    }
    final ack = await getConfig(key: kCloudPlainUploadAckKey);
    if (ack != '1') {
      throw AlipanException(
        s.cloudPlainUploadAckRequired,
        code: 'cloud_plain_upload_ack_required',
      );
    }
    return null;
  }

  /// 以 `refuse` 上传到 `v5/`；同名同大小视为已上传，同名不同大小用 `-N` 重试。
  ///
  /// 绝不 `auto_rename`：云端名必须等于本地最终名，记录才可复算。
  @visibleForTesting
  static Future<AlipanFile> uploadRefuse(
    File file,
    String name,
    String extension,
  ) async {
    final size = await file.length();
    var candidate = name;
    var sequence = 0;
    for (var attempt = 0; attempt < 6; attempt++) {
      try {
        return await AlipanClient.uploadToV5Folder(file: file, name: candidate);
      } on AlipanException catch (e) {
        if (!AlipanClient.isNameConflict(e)) rethrow;
        final existing = await _findInV5Folder(candidate);
        // 同名且同大小：同一文件已上传（跨设备/重试），跳过重传。
        if (existing != null && existing.size == size) return existing;
        sequence++;
        candidate = _sequencedName(name, extension, sequence);
      }
    }
    throw AlipanException('同名备份冲突重试次数超限：$name');
  }

  static Future<AlipanFile?> _findInV5Folder(String name) async {
    final items = await AlipanClient.listV5Files();
    for (final item in items) {
      if (item.name == name) return item;
    }
    return null;
  }

  static String _sequencedName(String name, String extension, int sequence) {
    if (!name.toLowerCase().endsWith(extension)) return '$name-$sequence';
    final base = name.substring(0, name.length - extension.length);
    return '$base-$sequence$extension';
  }

  static Future<void> _setCloudError(String message) async {
    await setConfig(key: kAlipanLastErrorKey, value: message);
  }

  static RstarStrings _strings() =>
      RstarStrings.fromTag(PlatformDispatcher.instance.locale.languageCode);

  /// 旧版本把云错误写进 `backup_last_error`（前缀「云盘：」），启动时清掉。
  static Future<void> migrateLegacyCloudError() async {
    try {
      final error = await getConfig(key: kBackupLastErrorKey);
      if (error.startsWith('云盘：')) {
        await setConfig(key: kBackupLastErrorKey, value: '');
      }
    } catch (_) {
      // 配置不可读时跳过迁移。
    }
  }

  /// 自动备份检查（App 启动 / 回前台时调用）。
  ///
  /// 有已存口令 → 生成 v5 `embedded` AES-256 加密包（含规则与订阅）；
  /// 无已存口令（或口令不可用）→ 跳过本轮，不生成明文包、不写/覆盖 `.rstar`、
  /// 不推进成功时间，只写提示状态；密码子系统异常同样不降级明文。
  static Future<bool> maybeAutoBackup() async {
    // 恢复期间不写备份（库/照片代正在整组替换）。
    if (RecoveryCoordinator.instance.inProgress) return false;
    // 启动清理：进程被杀留下的云端恢复副本（>1h）。
    unawaited(CloudRestoreTemp.cleanStale());
    try {
      await ensureDb();
    } catch (_) {
      // 库打不开由首页/外壳报错；这里不落「备份失败」，避免误导
      return false;
    }
    await migrateLegacyCloudError();
    await BackupSettingsStore.ensureMigratedOnce();
    // 云盘「每日」节奏与本地自动备份开关相互独立
    unawaited(maybeCloudUpload(instant: false));
    final BackupSettings settings;
    try {
      settings = await BackupSettingsStore.load();
    } catch (_) {
      return false;
    }
    if (!settings.autoBackup) return false;
    try {
      final interval = settings.autoBackupIntervalHours;
      final last = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
      final lastAttempt =
          int.tryParse(await getConfig(key: kBackupLastAttemptMsKey)) ?? 0;
      final now = _nowMs();
      if (!shouldRunAutoBackup(
        nowMs: now,
        lastMs: last,
        intervalHours: interval,
        lastAttemptMs: lastAttempt,
      )) {
        return false;
      }
      // 先持久化尝试时间，后续失败/被杀也受 5 分钟防抖保护。
      await setConfig(key: kBackupLastAttemptMsKey, value: '$now');
      return await runAutoLocalBackup();
    } catch (e) {
      try {
        await setConfig(
          key: kBackupLastErrorKey,
          value: userError(e, _strings()),
        );
      } catch (_) {
        // 忽略
      }
      return false;
    }
  }

  /// 本地自动备份单步（间隔/防抖由调用方检查）：无口令跳过不降明文。
  static Future<bool> runAutoLocalBackup() async {
    try {
      String? password;
      try {
        final status = await BackupPasswords.store.status();
        if (!status.has) {
          // 自动备份含规则与订阅：无已存口令（或密码不可用）时绝不生成明文包，
          // 跳过本轮并持久化提示，不推进成功时间、不写/覆盖 .rstar。
          await setConfig(
            key: kBackupLastErrorKey,
            value: _strings().backupAutoNeedsPasswordForRules,
          );
          return false;
        }
        password = await BackupPasswords.store.getPassword();
        if (password == null || password.isEmpty) {
          await setConfig(
            key: kBackupLastErrorKey,
            value: _strings().backupPasswordUnavailable,
          );
          return false;
        }
      } catch (_) {
        // 密码子系统异常同样不降级明文。
        await setConfig(
          key: kBackupLastErrorKey,
          value: _strings().backupPasswordUnavailable,
        );
        return false;
      }
      final dto = await _createRstarNow(password: password, auto: true);
      return dto.sizeBytes > 0;
    } catch (e) {
      try {
        await setConfig(
          key: kBackupLastErrorKey,
          value: userError(e, _strings()),
        );
      } catch (_) {
        // 错误落盘失败不掩盖本地备份失败。
      }
      return false;
    }
  }
}

/// 是否为空库打开前的瞬态错误（旧版本启动竞态留下的脏值）。
///
/// 这类错误既不该展示，也不该长期留在配置里：下次读取时清掉。
bool isTransientBackupError(String message) => message.contains('数据库未打开');
