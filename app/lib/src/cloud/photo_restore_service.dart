// 云端配对恢复的列表与提交入口（ADR-0068，批次 4）。
//
// 列表只读 `.db` + `meta/<base>.meta.json` + manifest 的元数据；真正的
// 下载/哈希校验/原子换库由 [LedgerRestoreService] 完成。
library;

import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:path_provider/path_provider.dart';

import '../format.dart';
import '../l10n.dart';
import '../network_gate.dart';
import 'alipan.dart';
import 'alipan_cloud.dart';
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

/// 云端可配对恢复的账本。
class CloudRestoreCandidate {
  /// 创建。
  const CloudRestoreCandidate({
    required this.ledger,
    required this.meta,
    required this.metaMissing,
    required this.detailCount,
    required this.photoCount,
    required this.totalBytes,
    this.warning = '',
  });

  /// 云端 `.db`。
  final CloudFile ledger;

  /// meta（缺失/非法 = null）。
  final LedgerMeta? meta;

  /// 是否没有可用 meta。
  final bool metaMissing;

  /// 未删明细笔数（meta 缺失 = 0）。
  final int detailCount;

  /// 引用照片数（meta 缺失 = 0）。
  final int photoCount;

  /// 预计恢复数据量（账本 + manifest 照片字节）。
  final int totalBytes;

  /// 非致命提示（如 meta 格式非法）。
  final String warning;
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

/// 生产实现。
class PhotoRestoreService implements PhotoRestoreController {
  PhotoRestoreService._();

  /// 全局单例。
  static final PhotoRestoreService instance = PhotoRestoreService._();

  AlipanCloud? _source;

  AlipanCloud get _cloud => _source ??= AlipanCloud();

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
    final manifests = await _cloud.listManifestFiles();
    final manifestByVersion = <int, CloudFile>{
      for (final file in manifests) ?_manifestVersion(file.name): file,
    };
    final out = <CloudRestoreCandidate>[];
    for (final ledger in files) {
      if (!ledger.name.endsWith('.db')) continue;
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
          warning: warning,
        ),
      );
    }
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
}

int? _manifestVersion(String name) {
  if (!name.startsWith(photoManifestPrefix) || !name.endsWith('.json')) {
    return null;
  }
  return int.tryParse(
    name.substring(photoManifestPrefix.length, name.length - '.json'.length),
  );
}
