// 云端恢复候选的列表与提交入口（ADR-0068，批次 4；B1b1 扩 v5 混合列表）。
//
// 列表只读：`v5/` 新 `.rstar` 包 + 旧根目录 `.db`（配 `meta/<base>.meta.json`
// 与 manifest 元数据）+ 旧根目录 `.rstar`，统一按新→旧排序；旧 `.db` 的
// 下载/哈希校验/原子换库仍由 [LedgerRestoreService] 完成（流程不变）。
// `.rstar` 候选交给现有 `.rstar` 恢复管线处理，绝不当 `.db` 解析。
library;

import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../backup_settings.dart';
import '../format.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../rust/api.dart';
import 'alipan.dart';
import 'alipan_cloud.dart';
import 'backup_records.dart';
import 'cloud_restore.dart';
import 'photo_sync.dart';
import 'photo_sync_index.dart';

/// 云恢复列表/下载前的统一守卫（转成阿里云盘专用可读异常）。
Future<void> _guardRestoreNetwork() async {
  try {
    await NetworkGate.instance.guard();
  } on NetworkDisabledException {
    throw AlipanException('联网总开关已关闭', code: NetworkDisabledException.code);
  }
}

/// 云端恢复候选的格式/来源分类。
enum CloudRestoreKind {
  /// `v5/` 目录下的新版 `.rstar` 备份包。
  v5Rstar,

  /// 旧根目录下的 `.rstar` 备份包（只读兼容）。
  legacyRstar,

  /// 旧根目录 `.db` 快照（配对恢复；原有流程不变）。
  legacyDb,
}

/// 云端可恢复项（`.db` 配对恢复候选或 `.rstar` 备份包候选）。
class CloudRestoreCandidate {
  /// 创建。
  const CloudRestoreCandidate({
    required this.ledger,
    required this.meta,
    required this.metaMissing,
    required this.detailCount,
    required this.photoCount,
    required this.totalBytes,
    this.kind = CloudRestoreKind.legacyDb,
    this.warning = '',
  });

  /// 云端文件（旧 `.db` 或 `.rstar` 包）。
  final CloudFile ledger;

  /// meta（缺失/非法 = null；`.rstar` 候选恒为 null）。
  final LedgerMeta? meta;

  /// 是否没有可用 meta（仅旧 `.db` 有意义；`.rstar` 恒为 false）。
  final bool metaMissing;

  /// 未删明细笔数（meta 缺失/`.rstar` = 0）。
  final int detailCount;

  /// 引用照片数（meta 缺失/`.rstar` = 0）。
  final int photoCount;

  /// 预计恢复数据量（账本 + manifest 照片字节；`v5Rstar` = 包大小 + 共享照片）。
  final int totalBytes;

  /// 候选分类（决定走配对恢复还是 `.rstar` 恢复管线）。
  final CloudRestoreKind kind;

  /// 非致命提示（如 meta 格式非法）。
  final String warning;

  /// 是否旧根目录 `.db` 配对恢复候选。
  bool get isLegacyDb => kind == CloudRestoreKind.legacyDb;

  /// 是否 `.rstar` 备份包候选（v5 新包或旧根目录旧包）。
  bool get isRstar => !isLegacyDb;
}

/// 云盘页可注入的恢复控制器（生产 = [PhotoRestoreService.instance]）。
abstract class PhotoRestoreController {
  /// 列出可配对恢复的账本。
  Future<List<CloudRestoreCandidate>> listCandidates();

  /// 下载并校验暂存数据；缺图在返回值的 `missingPhotoKeys` 中。
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  });

  /// 原子提交；`allowMissing` 必须由用户显式确认。
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  });

  /// 取消/清理暂存。
  Future<void> cancel(LedgerRestorePreview preview);
}

/// 可选的 external_sync 共享照片挂载能力（生产由 [PhotoRestoreService] 提供）。
abstract class PhotoExternalAttachController {
  /// 把云端共享照片下载到票据私有暂存并按冻结布局挂载。
  ///
  /// 缺图且 `allowMissingPhotos=false` 时由 bridge 返回可重试的 `photo_missing`，
  /// 票据与已下载的暂存保持不变。
  Future<RstarExternalAttachDto> attachExternalPhotos({
    required String ticket,
    required RstarRestorePreviewDto preview,
    required bool allowMissingPhotos,
  });
}

/// 生产实现。
class PhotoRestoreService
    implements PhotoRestoreController, PhotoExternalAttachController {
  PhotoRestoreService._();

  /// 全局单例。
  static final PhotoRestoreService instance = PhotoRestoreService._();

  /// 测试用：覆盖云端数据源（默认生产 [AlipanCloud]）。
  @visibleForTesting
  static CloudRestoreSource? debugSource;

  CloudRestoreSource? _source;

  CloudRestoreSource get _cloud => debugSource ?? (_source ??= AlipanCloud());

  Future<LedgerRestoreService> _restore() async {
    final support = await getApplicationSupportDirectory();
    return LedgerRestoreService(
      source: _cloud,
      bridge: const RustLedgerRestoreBridge(),
      store: PhotoSyncStore.forSupportDir(support),
      stagingRoot: Directory('${support.path}/rstar-restore-staging'),
    );
  }

  @override
  Future<List<CloudRestoreCandidate>> listCandidates() async {
    await _guardRestoreNetwork();
    final s = RstarStrings.fromTag(
      PlatformDispatcher.instance.locale.languageCode,
    );
    final files = await _cloud.listBackupFiles();
    final v5Files = await _cloud.listV5BackupFiles();
    final manifests = await _cloud.listManifestFiles();
    final manifestByVersion = <int, CloudFile>{
      for (final file in manifests) ?_manifestVersion(file.name): file,
    };
    final out = <CloudRestoreCandidate>[];
    var sharedPhotoBytesLoaded = false;
    var sharedPhotoBytes = 0;
    Future<int> resolveSharedPhotoBytes() async {
      if (sharedPhotoBytesLoaded) return sharedPhotoBytes;
      sharedPhotoBytesLoaded = true;
      var declaredBytes = 0;
      var parsed = false;
      final versions = manifestByVersion.keys.toList()..sort();
      for (final version in versions.reversed) {
        final text = await _cloud.readCloudText(manifestByVersion[version]!);
        if (text == null) continue;
        try {
          final manifest = PhotoManifest.parse(text, version: version);
          for (final photo in manifest.photos.values) {
            declaredBytes += photo.size > 0 ? photo.size : 0;
          }
          parsed = true;
          break;
        } catch (_) {
          // 继续尝试更旧的 manifest；全部不可解析时回退远端照片大小。
        }
      }
      if (parsed) {
        sharedPhotoBytes = declaredBytes;
        return sharedPhotoBytes;
      }
      var remoteBytes = 0;
      try {
        for (final file in await _cloud.listPhotoFiles()) {
          remoteBytes += file.size > 0 ? file.size : 0;
        }
      } catch (_) {
        remoteBytes = 0;
      }
      sharedPhotoBytes = remoteBytes;
      return sharedPhotoBytes;
    }

    for (final ledger in files) {
      final lower = ledger.name.toLowerCase();
      if (lower.endsWith('.rstar')) {
        out.add(
          CloudRestoreCandidate(
            ledger: ledger,
            meta: null,
            metaMissing: false,
            detailCount: 0,
            photoCount: 0,
            totalBytes: ledger.size,
            kind: CloudRestoreKind.legacyRstar,
          ),
        );
        continue;
      }
      if (!lower.endsWith('.db')) continue;
      final base = ledger.name.substring(0, ledger.name.length - 3);
      LedgerMeta? meta;
      var metaMissing = true;
      var warning = '';
      final metaFile = await _cloud.findMeta(base);
      if (metaFile != null) {
        final text = await _cloud.readCloudText(metaFile);
        if (text != null) {
          try {
            meta = LedgerMeta.parse(text);
            metaMissing = false;
          } catch (e) {
            warning = userError(e, s);
          }
        }
      }
      var photoBytes = 0;
      if (meta != null && meta.photoManifestVersion > 0) {
        final manifestFile = manifestByVersion[meta.photoManifestVersion];
        if (manifestFile != null) {
          final text = await _cloud.readCloudText(manifestFile);
          if (text != null) {
            try {
              final manifest = PhotoManifest.parse(
                text,
                version: meta.photoManifestVersion,
              );
              for (final photo in manifest.photos.values) {
                photoBytes += photo.size;
              }
            } catch (e) {
              warning = warning.isEmpty ? userError(e, s) : warning;
            }
          }
        }
      }
      out.add(
        CloudRestoreCandidate(
          ledger: ledger,
          meta: meta,
          metaMissing: metaMissing,
          detailCount: meta?.detailCount ?? 0,
          photoCount: meta?.photoCount ?? 0,
          totalBytes: ledger.size + photoBytes,
          kind: CloudRestoreKind.legacyDb,
          warning: warning,
        ),
      );
    }
    for (final bundle in v5Files) {
      if (!bundle.name.toLowerCase().endsWith('.rstar')) continue;
      final photoBytes = await resolveSharedPhotoBytes();
      out.add(
        CloudRestoreCandidate(
          ledger: bundle,
          meta: null,
          metaMissing: false,
          detailCount: 0,
          photoCount: 0,
          totalBytes: bundle.size + photoBytes,
          kind: CloudRestoreKind.v5Rstar,
        ),
      );
    }
    out.sort((a, b) {
      final byTime = _candidateTimeMs(b.ledger)
          .compareTo(_candidateTimeMs(a.ledger));
      if (byTime != 0) return byTime;
      final pa = parseRstarBackupName(a.ledger.name);
      final pb = parseRstarBackupName(b.ledger.name);
      if (pa != null && pb != null) {
        final byCollision = pb.collisionIndex.compareTo(pa.collisionIndex);
        if (byCollision != 0) return byCollision;
      }
      return b.ledger.name.compareTo(a.ledger.name);
    });
    return out;
  }

  @override
  Future<LedgerRestorePreview> prepare(
    CloudFile ledger, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    await _guardRestoreNetwork();
    return (await _restore()).prepare(ledger, onProgress: onProgress);
  }

  @override
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    required bool allowMissing,
  }) async => (await _restore()).commit(preview, allowMissing: allowMissing);

  @override
  Future<void> cancel(LedgerRestorePreview preview) async {
    await (await _restore()).cancel(preview);
  }

  @override
  Future<RstarExternalAttachDto> attachExternalPhotos({
    required String ticket,
    required RstarRestorePreviewDto preview,
    required bool allowMissingPhotos,
  }) async {
    await _guardRestoreNetwork();
    final staging = preview.externalStagingDir;
    if (staging == null || staging.isEmpty) {
      throw const BridgeError(
        message: 'invalid_photos_mode: 票据没有 external_sync 暂存目录',
      );
    }
    final sep = Platform.pathSeparator;
    final stagingDir = Directory(staging);
    await _rejectStagingLink(staging);
    await stagingDir.create(recursive: true);
    final manifests = await _cloud.listManifestFiles();
    CloudFile? manifestFile;
    final wantVersion = preview.photoManifestVersion.toInt();
    for (final file in manifests) {
      if (_manifestVersion(file.name) == wantVersion) {
        manifestFile = file;
        break;
      }
    }
    if (manifestFile == null) {
      throw const BridgeError(
        message: 'invalid_photo_manifest: 共享照片 manifest 缺失',
      );
    }
    final manifestText = await _cloud.readCloudText(manifestFile);
    if (manifestText == null) {
      throw const BridgeError(
        message: 'invalid_photo_manifest: 共享照片 manifest 缺失',
      );
    }
    final manifestPath = '$staging${sep}manifest.json';
    await _rejectStagingLink(manifestPath);
    await File(manifestPath).writeAsString(manifestText, flush: true);
    final keys = await rstarExternalPhotoKeys(ticket: ticket);
    final photosDirPath = '$staging${sep}photos';
    await _rejectStagingLink(photosDirPath);
    await Directory(photosDirPath).create(recursive: true);
    final remoteByName = <String, CloudFile>{
      for (final file in await _cloud.listPhotoFiles()) file.name: file,
    };
    for (final key in keys) {
      final segments = _stagingKeySegments(key);
      if (segments == null) continue;
      final cloud = remoteByName[photoRemoteNameForKey(key)];
      if (cloud == null) continue;
      var current = photosDirPath;
      var linked = false;
      for (final segment in segments) {
        current = '$current$sep$segment';
        if (await FileSystemEntity.isLink(current)) {
          linked = true;
          break;
        }
      }
      if (linked) {
        throw const BridgeError(message: 'unsafe_path: 暂存照片路径不得为符号链接');
      }
      final dest = current;
      await Directory(dest).parent.create(recursive: true);
      await _cloud.download(cloud, dest);
    }
    return attachRstarExternalPhotos(
      ticket: ticket,
      photosDir: photosDirPath,
      manifestPath: manifestPath,
      allowMissingPhotos: allowMissingPhotos,
    );
  }
}

Future<void> _rejectStagingLink(String path) async {
  if (await FileSystemEntity.isLink(path)) {
    throw const BridgeError(message: 'unsafe_path: 暂存路径不得为符号链接');
  }
}

List<String>? _stagingKeySegments(String key) {
  if (key.isEmpty ||
      key.length > 256 ||
      key.contains('\\') ||
      key.contains(':') ||
      key.startsWith('/')) {
    return null;
  }
  final parts = key.split('/');
  for (final part in parts) {
    if (part.isEmpty || part == '.' || part == '..') return null;
    for (final rune in part.runes) {
      if (rune < 0x20 || (rune >= 0x7f && rune <= 0x9f)) return null;
    }
  }
  return parts;
}

int? _manifestVersion(String name) {
  if (!name.startsWith(photoManifestPrefix) || !name.endsWith('.json')) {
    return null;
  }
  return int.tryParse(
    name.substring(photoManifestPrefix.length, name.length - '.json'.length),
  );
}

int _candidateTimeMs(CloudFile file) =>
    parseBackupNameMs(file.name) ?? parseCloudCreatedMs(file.createdAt);
