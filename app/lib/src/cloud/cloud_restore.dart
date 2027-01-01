// 云端配对恢复（ADR-0068，批次 3）：账本 + meta/manifest + 照片。
//
// 流程：下载 `.db` 与 meta → Rust `create_ledger_meta` 重算账本哈希/键集并与
// meta 比对 → 按扁平远端名下载照片 → Rust `photo_snapshot_scan` 复核每张照片
// 的 size/哈希 → 交给 Rust `commit_ledger_restore` 原子换库/换代 → 强制
// rebase（首轮只上传，不删除）。
//
// 同步哈希一律由 Rust 流式 `sha2` 计算（ADR-0068 M3）；本文件的 Dart SHA-256
// 只用于测试/构造对照值，不参与生产校验。
//
// 云盘通过 [CloudRestoreSource] 注入；本文件不发起真实请求。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../rust/api.dart'
    show
        LedgerRestoreInspectDto,
        MigrationPreviewDto,
        commitLedgerRestore,
        createLedgerMeta,
        inspectLedgerRestore,
        photoSnapshotScan;
import '../network_gate.dart' show NetworkDisabledException;
import '../platform/channel.dart' show PlatformChannel;
import '../platform/storage_space.dart';
import 'alipan.dart' show AlipanClient, AlipanException;
import 'photo_sync.dart';
import 'photo_sync_index.dart';

export '../platform/storage_space.dart'
    show InsufficientStorageException, ensureStorageSpace;

/// 配对恢复的可读错误（消息直接面向用户/日志）。
class LedgerRestoreException implements Exception {
  /// 创建。
  const LedgerRestoreException(this.message);

  /// 原因。
  final String message;

  @override
  String toString() => message;
}

/// 小写十六进制 SHA-256。
///
/// 只用于测试构造/对照；生产校验走 Rust 流式哈希（ADR-0068 M3）。
String sha256Hex(List<int> bytes) =>
    AlipanClient.sha256Bytes(bytes)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

/// 与 Rust `photo_sync::key_set_sha256` 同口径：排序键各追加 `\n` 后求哈希。
///
/// 只用于测试构造 meta；生产键集哈希由 Rust 扫描返回。
String photoKeySetSha256(Iterable<String> keys) {
  final sorted = keys.toList()..sort();
  final buffer = StringBuffer();
  for (final key in sorted) {
    buffer
      ..write(key)
      ..write('\n');
  }
  return sha256Hex(utf8.encode(buffer.toString()));
}

/// `.db` 快照的照片引用预检（只读，用于恢复确认弹窗）。
class SnapshotPhotoPrecheck {
  /// 创建。
  const SnapshotPhotoPrecheck({
    required this.referenced,
    required this.missing,
  });

  /// 库引用的照片数。
  final int referenced;

  /// 当前照片代里缺失的照片数。
  final int missing;
}

/// 扫描一个 `.db` 快照对**当前**照片代的引用/缺失数。
///
/// 只读：不切代、不补齐、不阻断恢复；调用方负责把缺失数写进确认文案。
Future<SnapshotPhotoPrecheck> precheckSnapshotPhotos({
  required String dbPath,
  required String photoRoot,
}) async {
  final snapshot = PhotoScanSnapshot.fromBridge(
    await photoSnapshotScan(dbPath: dbPath, photoRoot: photoRoot),
  );
  var missing = 0;
  for (final photo in snapshot.photos) {
    if (photo.missing) missing++;
  }
  return SnapshotPhotoPrecheck(
    referenced: snapshot.photos.length,
    missing: missing,
  );
}

/// `meta/<base>.meta.json`。
class LedgerMeta {
  /// 创建。
  const LedgerMeta({
    required this.ledgerName,
    required this.ledgerSha256,
    required this.createdMs,
    required this.schemaVersion,
    required this.detailCount,
    required this.amountSumCents,
    required this.photoManifestVersion,
    required this.photoKeySetSha256,
    required this.photoCount,
  });

  /// 解析并校验格式；格式非法直接拒绝整份 meta。
  factory LedgerMeta.parse(String text) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const LedgerRestoreException('meta 不是 JSON 对象');
    }
    final json = Map<String, dynamic>.from(decoded);
    if (json['format'] != 'rstar-ledger-meta/v1') {
      throw const LedgerRestoreException('meta 格式不支持');
    }
    return LedgerMeta(
      ledgerName: _str(json['ledger_name']),
      ledgerSha256: _str(json['ledger_sha256']),
      createdMs: _int(json['created_ms']),
      schemaVersion: _int(json['schema_version']),
      detailCount: _int(json['detail_count']),
      amountSumCents: _int(json['amount_sum_cents']),
      photoManifestVersion: _int(json['photo_manifest_version']),
      photoKeySetSha256: _str(json['photo_key_set_sha256']),
      photoCount: _int(json['photo_count']),
    );
  }

  /// 账本文件名。
  final String ledgerName;

  /// 账本 SHA-256。
  final String ledgerSha256;

  /// meta 生成时间（毫秒 UTC）。
  final int createdMs;

  /// 快照 schema 版本。
  final int schemaVersion;

  /// 未删明细笔数。
  final int detailCount;

  /// 未删明细金额合计（分）。
  final int amountSumCents;

  /// 精确锁定的 manifest 版本（0 = 无）。
  final int photoManifestVersion;

  /// 只对排序键集合求的哈希。
  final String photoKeySetSha256;

  /// 被引用照片数。
  final int photoCount;
}

/// manifest 里的一条照片。
class ManifestPhoto {
  /// 创建。
  const ManifestPhoto({
    required this.key,
    required this.sha256,
    required this.size,
    required this.fileId,
  });

  /// 规范化键。
  final String key;

  /// 内容 SHA-256。
  final String sha256;

  /// 字节数。
  final int size;

  /// 云端文件 id。
  final String fileId;
}

/// `photos/manifest-<v>.json`（不可变）。
class PhotoManifest {
  /// 创建。
  const PhotoManifest({required this.version, required this.photos});

  /// 解析；非法键/记录丢弃，格式非法拒绝整份。
  factory PhotoManifest.parse(String text, {required int version}) {
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const LedgerRestoreException('manifest 不是 JSON 对象');
    }
    final json = Map<String, dynamic>.from(decoded);
    if (json['format'] != 'rstar-photo-manifest/v1') {
      throw const LedgerRestoreException('manifest 格式不支持');
    }
    final photos = <String, ManifestPhoto>{};
    final raw = json['photos'];
    if (raw is List) {
      for (final item in raw) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final key = normalizePhotoKey(_str(map['key']));
        if (key == null) continue;
        photos[key] = ManifestPhoto(
          key: key,
          sha256: _str(map['sha256']),
          size: _int(map['size']),
          fileId: _str(map['file_id']),
        );
      }
    }
    return PhotoManifest(version: version, photos: photos);
  }

  /// 版本号。
  final int version;

  /// 键 → 照片。
  final Map<String, ManifestPhoto> photos;
}

/// 云端配对恢复的数据源（生产实现见 `alipan_cloud.dart`）。
abstract class CloudRestoreSource {
  /// 旧根目录下的 `.db` / `.rstar`（不含 meta；只读兼容）。
  Future<List<CloudFile>> listBackupFiles();

  /// `v5/` 目录下的 `.rstar` 新包（目录不存在返回空列表）。
  Future<List<CloudFile>> listV5BackupFiles();

  /// `meta/<base>.meta.json`；不存在返回 null。
  Future<CloudFile?> findMeta(String ledgerBaseName);

  /// `photos/manifest-*.json`。
  Future<List<CloudFile>> listManifestFiles();

  /// `photos/` 下的照片文件（不含 manifest）。
  Future<List<CloudFile>> listPhotoFiles();

  /// 下载到 `destPath`；`startAt` 为断点续传起始字节。
  Future<void> download(CloudFile file, String destPath, {int startAt = 0});

  /// 读取文本文件内容；不存在返回 null。
  Future<String?> readCloudText(CloudFile file);

  /// 旧 `.db` 一次性 meta 回填上传：上传 `<base>.meta.json`，成功返回云端文件。
  ///
  /// 默认返回 null（不执行上传）；测试 fake 不实现时保持缺 meta 的旧路径。
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async =>
      null;
}

/// Rust 对暂存库重算的账本哈希与键集哈希。
class LedgerMetaScan {
  /// 创建。
  const LedgerMetaScan({
    required this.ledgerSha256,
    required this.keySetSha256,
  });

  /// 暂存库内容 SHA-256（Rust 流式）。
  final String ledgerSha256;

  /// 引用键集哈希（Rust 只对排序键求哈希）。
  final String keySetSha256;
}

/// 配对恢复用到的 Rust 能力（测试可注入 fake）。
abstract class LedgerRestoreBridge {
  /// 扫描暂存库的引用键/键集哈希/照片代。
  Future<PhotoScanSnapshot> scanStaged({
    required String dbPath,
    required String photoRoot,
  });

  /// 用 Rust `create_ledger_meta` 重算暂存库的账本哈希与键集哈希。
  Future<LedgerMetaScan> metaStaged({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  });

  /// 为目标 `.db` 快照生成 `rstar-ledger-meta/v1` JSON（旧 `.db` meta 回填用）。
  ///
  /// 默认未实现：旧 fake 不提供时回填按失败处理并回退缺 meta 警告路径。
  Future<String> buildMetaJson({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  }) async {
    throw UnimplementedError('buildMetaJson');
  }

  /// 预检暂存库（沙箱，不原地迁移）并返回迁移预览/令牌。
  Future<LedgerRestoreInspectDto> inspectStaged({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
  });

  /// 原子提交暂存库与照片，返回 epoch/代/缺失键。
  Future<LedgerRestoreCommit> commit({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
    String? confirmToken,
  });
}

/// Rust 配对恢复结果。
class LedgerRestoreCommit {
  /// 创建。
  const LedgerRestoreCommit({
    required this.epoch,
    required this.atMs,
    required this.generation,
    required this.missingPhotoKeys,
    required this.safetyCopy,
    required this.replaced,
  });

  /// 恢复后写入的 db-epoch。
  final int epoch;

  /// epoch 写入时间。
  final int atMs;

  /// 新照片代名。
  final String generation;

  /// 提交时仍缺失的照片键。
  final List<String> missingPhotoKeys;

  /// 安全副本路径（空 = 无旧库）。
  final String safetyCopy;

  /// 是否替换了既有库。
  final bool replaced;
}

/// 生产桥：调用现有 `photo_snapshot_scan` 与新增 `commit_ledger_restore`。
class RustLedgerRestoreBridge implements LedgerRestoreBridge {
  /// 创建。
  const RustLedgerRestoreBridge();

  @override
  Future<PhotoScanSnapshot> scanStaged({
    required String dbPath,
    required String photoRoot,
  }) async => PhotoScanSnapshot.fromBridge(
    await photoSnapshotScan(dbPath: dbPath, photoRoot: photoRoot),
  );

  @override
  Future<LedgerMetaScan> metaStaged({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  }) async {
    final dto = await createLedgerMeta(
      dbPath: dbPath,
      photoRoot: photoRoot,
      manifestVersion: manifestVersion,
    );
    return LedgerMetaScan(
      ledgerSha256: dto.ledgerSha256,
      keySetSha256: dto.photoKeySetSha256,
    );
  }

  @override
  Future<String> buildMetaJson({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  }) async {
    final dto = await createLedgerMeta(
      dbPath: dbPath,
      photoRoot: photoRoot,
      manifestVersion: manifestVersion,
    );
    try {
      final file = File(dto.path);
      if (dto.path.isNotEmpty && await file.exists()) {
        return await file.readAsString();
      }
    } catch (_) {
      // 读取落盘 JSON 失败时按 DTO 字段序列化同一 v1 格式。
    }
    return jsonEncode(<String, dynamic>{
      'format': 'rstar-ledger-meta/v1',
      'ledger_name': dto.ledgerName,
      'ledger_sha256': dto.ledgerSha256,
      'created_ms': dto.createdMs.toInt(),
      'schema_version': dto.schemaVersion.toInt(),
      'detail_count': dto.detailCount.toInt(),
      'amount_sum_cents': dto.amountSumCents.toInt(),
      'photo_manifest_version': dto.photoManifestVersion.toInt(),
      'photo_key_set_sha256': dto.photoKeySetSha256,
      'photo_count': dto.photoCount.toInt(),
      'missing_photo_keys': dto.missingPhotoKeys,
    });
  }

  @override
  Future<LedgerRestoreInspectDto> inspectStaged({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
  }) => inspectLedgerRestore(
    stagedDbPath: stagedDbPath,
    stagedPhotosDir: stagedPhotosDir,
    nowMs: nowMs,
    allowMissing: allowMissing,
  );

  @override
  Future<LedgerRestoreCommit> commit({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
    String? confirmToken,
  }) async {
    final dto = await commitLedgerRestore(
      stagedDbPath: stagedDbPath,
      stagedPhotosDir: stagedPhotosDir,
      nowMs: nowMs,
      allowMissing: allowMissing,
      confirmToken: confirmToken,
    );
    return LedgerRestoreCommit(
      epoch: dto.epoch.toInt(),
      atMs: dto.atMs.toInt(),
      generation: dto.photosGeneration,
      missingPhotoKeys: dto.missingPhotoKeys,
      safetyCopy: dto.safetyCopy,
      replaced: dto.replaced,
    );
  }
}

/// 配对恢复预览（提交前展示；缺图必须让用户看到）。
class LedgerRestorePreview {
  /// 创建。
  const LedgerRestorePreview({
    required this.ledgerName,
    required this.ledgerFile,
    required this.metaFile,
    required this.meta,
    required this.metaMissing,
    required this.detailCount,
    required this.amountSumCents,
    required this.schemaVersion,
    required this.photoCount,
    required this.missingPhotoKeys,
    required this.warnings,
    required this.stagingDir,
    required this.stagedDbPath,
    required this.stagedPhotosDir,
    required this.generation,
    required this.keySetSha256,
    required this.scan,
    this.migrationRequired = false,
    this.migrationPreview,
    this.confirmToken,
    this.sourceDigest = '',
    this.targetDigest = '',
    this.previewDigest = '',
  });

  /// 账本文件名。
  final String ledgerName;

  /// 云端账本文件。
  final CloudFile ledgerFile;

  /// meta 文件（缺失 = null）。
  final CloudFile? metaFile;

  /// meta 内容（缺失 = null）。
  final LedgerMeta? meta;

  /// 是否没有 meta（照片状态未知，仍允许恢复）。
  final bool metaMissing;

  /// 明细笔数（meta 缺失 = 0/未知）。
  final int detailCount;

  /// 金额合计（分；meta 缺失 = 0/未知）。
  final int amountSumCents;

  /// schema 版本（meta 缺失 = 0/未知）。
  final int schemaVersion;

  /// 库引用照片数。
  final int photoCount;

  /// 云端找不到的照片键。
  final List<String> missingPhotoKeys;

  /// 提示（缺 meta、无哈希线索等）。
  final List<String> warnings;

  /// 暂存目录。
  final String stagingDir;

  /// 暂存库路径。
  final String stagedDbPath;

  /// 暂存照片目录（`photos/<key>`）。
  final String stagedPhotosDir;

  /// 暂存扫描得到的照片代名。
  final String generation;

  /// 库引用键集哈希。
  final String keySetSha256;

  /// 扫描结果（键/引用数）。
  final PhotoScanSnapshot scan;

  /// 是否需要 v12 迁移确认。
  final bool migrationRequired;

  /// v12 迁移预览（仅旧 schema）。
  final MigrationPreviewDto? migrationPreview;

  /// 迁移确认令牌（仅旧 schema）。
  final String? confirmToken;

  /// 暂存库文件 sha256。
  final String sourceDigest;

  /// 目标当前逻辑摘要。
  final String targetDigest;

  /// 预览摘要。
  final String previewDigest;

  /// 是否有缺图。
  bool get hasMissingPhotos => missingPhotoKeys.isNotEmpty;
}

/// 配对恢复提交结果。
class LedgerRestoreResult {
  /// 创建。
  const LedgerRestoreResult({
    required this.preview,
    required this.commit,
    required this.index,
  });

  /// 预览。
  final LedgerRestorePreview preview;

  /// Rust 提交结果。
  final LedgerRestoreCommit commit;

  /// rebase 后的索引（`suppressDeletes` 应为 true）。
  final PhotoSyncIndex index;

  /// 恢复后的首轮是否只上传。
  bool get deletesSuppressed => !index.deletesAllowedThisRound();
}

/// 配对恢复进度（`ledger` / `meta` / `photos`）。
class PhotoRestoreProgress {
  /// 创建。
  const PhotoRestoreProgress({
    required this.phase,
    required this.done,
    required this.total,
    required this.bytesDone,
    required this.bytesTotal,
  });

  /// 阶段：`ledger` / `meta` / `photos`。
  final String phase;

  /// 已完成文件数。
  final int done;

  /// 总文件数。
  final int total;

  /// 已完成字节数。
  final int bytesDone;

  /// 总字节数。
  final int bytesTotal;
}

/// 恢复进度回调。
typedef PhotoRestoreProgressCallback = void Function(
  PhotoRestoreProgress progress,
);

/// 配对恢复编排。
class LedgerRestoreService {
  /// 创建。
  LedgerRestoreService({
    required this.source,
    required this.bridge,
    required this.store,
    required this.stagingRoot,
    this.maxDownloadAttempts = 3,
    this.retryBase = const Duration(milliseconds: 500),
    Future<void> Function(Duration)? wait,
    int Function()? now,
    Future<int?> Function(String path)? freeBytes,
  }) : _wait = wait ?? ((duration) => Future<void>.delayed(duration)),
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _freeBytes = freeBytes ?? PlatformChannel.storageFreeBytes;

  /// 云端数据源。
  final CloudRestoreSource source;

  /// Rust 桥。
  final LedgerRestoreBridge bridge;

  /// 同步索引（恢复后 rebase）。
  final PhotoSyncStore store;

  /// 暂存根目录：必须是 `<app support>/rstar-restore-staging`（Rust 提交入口
  /// 会校验 `db.sqlite` 与 `photos/` 同属该根内的同一个暂存目录）。
  final Directory stagingRoot;

  /// 单文件下载最大尝试次数。
  final int maxDownloadAttempts;

  /// 指数退避基数。
  final Duration retryBase;

  final Future<void> Function(Duration) _wait;
  final int Function() _now;
  final Future<int?> Function(String path) _freeBytes;

  /// 下载账本 + meta，扫描暂存库，下载并校验照片，返回预览。
  Future<LedgerRestorePreview> prepare(
    CloudFile ledgerFile, {
    PhotoRestoreProgressCallback? onProgress,
  }) async {
    if (!ledgerFile.name.endsWith('.db')) {
      throw const LedgerRestoreException('账本与照片恢复只接受 .db 账本');
    }
    void emit(
      String phase,
      int done,
      int total, [
      int bytesDone = 0,
      int bytesTotal = 0,
    ]) {
      onProgress?.call(
        PhotoRestoreProgress(
          phase: phase,
          done: done,
          total: total,
          bytesDone: bytesDone,
          bytesTotal: bytesTotal,
        ),
      );
    }

    const missingMetaWarning = '缺少 meta：照片状态未知，恢复后首轮只上传、不删除';
    final base = ledgerFile.name.substring(0, ledgerFile.name.length - 3);
    final staging = Directory(
      '${stagingRoot.path}/pair-${_now()}-${_randomHex(4)}',
    );
    await staging.create(recursive: true);
    try {
      final warnings = <String>[];

      // meta 先读：写盘前空间预检需要它锁定 manifest 版本，也避免下载后才知
      // 道 meta 损坏。
      CloudFile? metaFile = await source.findMeta(base);
      LedgerMeta? meta;
      if (metaFile != null) {
        emit('meta', 0, 1, 0, metaFile.size);
        final text = await source.readCloudText(metaFile);
        if (text != null) {
          try {
            meta = LedgerMeta.parse(text);
          } catch (_) {
            // 已有 meta 损坏时按无 meta 处理，但不回填覆盖它。
            warnings.add('meta 无法解析：仅按无 meta 处理');
          }
        }
        emit('meta', 1, 1, metaFile.size, metaFile.size);
      }

      final manifestFiles = await source.listManifestFiles();
      final remotePhotos = <String, CloudFile>{
        for (final file in await source.listPhotoFiles()) file.name: file,
      };
      final photoBytesEstimate = await _estimatePhotoBytes(
        meta: meta,
        manifestFiles: manifestFiles,
        remotePhotos: remotePhotos,
      );
      await ensureStorageSpace(
        path: staging.path,
        requiredBytes: ledgerFile.size + photoBytesEstimate,
        freeBytes: _freeBytes,
      );

      final stagedDb = File('${staging.path}/db.sqlite');
      emit('ledger', 0, 1, 0, ledgerFile.size);
      await _downloadResumable(ledgerFile, stagedDb.path);
      emit('ledger', 1, 1, ledgerFile.size, ledgerFile.size);

      final scanRoot = Directory('${staging.path}/scan');
      final generation = 'gen-pair';
      final photosDir = Directory('${scanRoot.path}/$generation/photos');
      await photosDir.create(recursive: true);
      await File('${scanRoot.path}/CURRENT')
          .writeAsString(generation, flush: true);
      final scan = await bridge.scanStaged(
        dbPath: stagedDb.path,
        photoRoot: scanRoot.path,
      );
      var keySetSha = scan.keySetSha256;
      if (meta != null) {
        // 账本哈希/键集哈希都由 Rust 重算，Dart 不参与同步哈希。
        final rustMeta = await bridge.metaStaged(
          dbPath: stagedDb.path,
          photoRoot: scanRoot.path,
          manifestVersion: meta.photoManifestVersion,
        );
        try {
          // create_ledger_meta 会在暂存库旁写 meta/；提交只用 db.sqlite + photos/。
          await Directory('${staging.path}/meta').delete(recursive: true);
        } catch (_) {
          // 没有生成或清理失败都不影响后续校验。
        }
        if (meta.ledgerSha256.isNotEmpty &&
            meta.ledgerSha256 != rustMeta.ledgerSha256) {
          throw const LedgerRestoreException('账本哈希不符：meta 与下载文件不一致');
        }
        if (meta.photoKeySetSha256.isNotEmpty &&
            meta.photoKeySetSha256 != rustMeta.keySetSha256) {
          throw const LedgerRestoreException('库引用集合与 meta 不一致，拒绝恢复');
        }
        keySetSha = rustMeta.keySetSha256;
      }

      final lookup = _ManifestLookup(
        source: source,
        files: manifestFiles,
        preferredVersion: meta?.photoManifestVersion ?? 0,
      );
      final missing = <String>[];
      if (meta == null) warnings.add(missingMetaWarning);
      var totalPhotos = 0;
      var photoBytesTotal = 0;
      for (final photo in scan.photos) {
        final key = normalizePhotoKey(photo.key);
        if (key == null) continue;
        totalPhotos++;
        photoBytesTotal += remotePhotos[photoRemoteNameForKey(key)]?.size ?? 0;
      }
      var photoDone = 0;
      var photoBytesDone = 0;
      emit('photos', 0, totalPhotos, 0, photoBytesTotal);
      for (final photo in scan.photos) {
        final key = normalizePhotoKey(photo.key);
        if (key == null) continue;
        final remoteName = photoRemoteNameForKey(key);
        final remote = remotePhotos[remoteName];
        if (remote == null) {
          missing.add(key);
          photoDone++;
          emit(
            'photos',
            photoDone,
            totalPhotos,
            photoBytesDone,
            photoBytesTotal,
          );
          continue;
        }
        final dest = File('${photosDir.path}/$key');
        await dest.parent.create(recursive: true);
        await _downloadResumable(remote, dest.path);
        photoDone++;
        photoBytesDone += remote.size;
        emit('photos', photoDone, totalPhotos, photoBytesDone, photoBytesTotal);
      }

      // 下载完成后由 Rust 重新扫描并流式哈希；manifest 只提供对照线索。
      final verified = await bridge.scanStaged(
        dbPath: stagedDb.path,
        photoRoot: scanRoot.path,
      );
      final verifiedByKey = <String, PhotoScanItem>{
        for (final item in verified.photos) ?normalizePhotoKey(item.key): item,
      };
      for (final photo in scan.photos) {
        final key = normalizePhotoKey(photo.key);
        if (key == null || missing.contains(key)) continue;
        final item = verifiedByKey[key];
        if (item == null || item.missing || item.sha256.isEmpty) {
          throw LedgerRestoreException('照片缺失或无法校验：$key');
        }
        final hint = await lookup.hashFor(key);
        if (hint == null) {
          warnings.add('照片 $key 没有 manifest 哈希线索');
          continue;
        }
        if (hint.size > 0 && item.size != hint.size) {
          throw LedgerRestoreException('照片大小不符：$key');
        }
        if (hint.sha256.isNotEmpty && item.sha256 != hint.sha256) {
          throw LedgerRestoreException('照片哈希不符：$key');
        }
      }

      // 旧 `.db` 没有 meta 时一次性回填；已有 meta（即使损坏）绝不覆盖。
      if (metaFile == null && meta == null) {
        final backfillRoot = Directory('${staging.path}/backfill');
        try {
          await backfillRoot.create(recursive: true);
          final original = File('${backfillRoot.path}/${ledgerFile.name}');
          await stagedDb.copy(original.path);
          final maxManifestVersion = manifestFiles
              .map((file) => _manifestVersion(file.name))
              .whereType<int>()
              .fold<int>(0, (a, b) => a > b ? a : b);
          final content = await bridge.buildMetaJson(
            dbPath: original.path,
            photoRoot: scanRoot.path,
            manifestVersion: maxManifestVersion,
          );
          final uploaded = await source.uploadMeta(base, content);
          if (uploaded != null) {
            final parsed = LedgerMeta.parse(content);
            meta = parsed;
            metaFile = uploaded;
            warnings.remove(missingMetaWarning);
          }
        } catch (_) {
          // 回填任何一步失败都保持缺 meta 的旧路径（仍允许恢复，首轮只上传）。
        } finally {
          try {
            if (await backfillRoot.exists()) {
              await backfillRoot.delete(recursive: true);
            }
          } catch (_) {
            // 临时副本清理失败不阻断恢复。
          }
        }
      }

      final stagedPhotos = Directory('${staging.path}/photos');
      await photosDir.rename(stagedPhotos.path);
      try {
        await scanRoot.delete(recursive: true);
      } catch (_) {
        // 扫描目录清理失败不影响提交（提交只用 db.sqlite 与 photos/）。
      }

      final inspect = await bridge.inspectStaged(
        stagedDbPath: stagedDb.path,
        stagedPhotosDir: stagedPhotos.path,
        nowMs: _now(),
        allowMissing: missing.isNotEmpty,
      );
      return LedgerRestorePreview(
        ledgerName: ledgerFile.name,
        ledgerFile: ledgerFile,
        metaFile: metaFile,
        meta: meta,
        metaMissing: meta == null,
        detailCount: meta?.detailCount ?? inspect.detailCount.toInt(),
        amountSumCents: meta?.amountSumCents ?? inspect.amountSumCents.toInt(),
        schemaVersion: meta?.schemaVersion ?? inspect.schemaVersion.toInt(),
        photoCount: scan.photos.length,
        missingPhotoKeys: missing,
        warnings: warnings,
        stagingDir: staging.path,
        stagedDbPath: stagedDb.path,
        stagedPhotosDir: stagedPhotos.path,
        generation: scan.generation,
        keySetSha256: keySetSha,
        scan: scan,
        migrationRequired: inspect.migrationRequired,
        migrationPreview: inspect.migrationPreview,
        confirmToken: inspect.confirmToken,
        sourceDigest: inspect.sourceDigest,
        targetDigest: inspect.targetDigest,
        previewDigest: inspect.previewDigest,
      );
    } catch (_) {
      try {
        await staging.delete(recursive: true);
      } catch (_) {
        // 清理失败不掩盖原始错误。
      }
      rethrow;
    }
  }

  /// 写盘前估算照片占用：有 meta 且锁定 manifest 可解析时按 manifest 大小，
  /// 否则按远端全部照片文件求和（保守，避免漏算待下载照片）。
  Future<int> _estimatePhotoBytes({
    required LedgerMeta? meta,
    required List<CloudFile> manifestFiles,
    required Map<String, CloudFile> remotePhotos,
  }) async {
    final preferred = meta?.photoManifestVersion ?? 0;
    if (preferred > 0) {
      CloudFile? preferredFile;
      for (final file in manifestFiles) {
        if (_manifestVersion(file.name) == preferred) {
          preferredFile = file;
          break;
        }
      }
      if (preferredFile != null) {
        try {
          final text = await source.readCloudText(preferredFile);
          if (text != null) {
            final manifest = PhotoManifest.parse(text, version: preferred);
            return manifest.photos.values.fold<int>(
              0,
              (sum, photo) => sum + (photo.size > 0 ? photo.size : 0),
            );
          }
        } catch (_) {
          // manifest 缺失/损坏时退回保守求和。
        }
      }
    }
    return remotePhotos.values.fold<int>(
      0,
      (sum, file) => sum + (file.size > 0 ? file.size : 0),
    );
  }

  /// 提交恢复；有缺图时必须显式 `allowMissing=true`。
  Future<LedgerRestoreResult> commit(
    LedgerRestorePreview preview, {
    bool allowMissing = false,
  }) async {
    if (preview.missingPhotoKeys.isNotEmpty && !allowMissing) {
      final sample = preview.missingPhotoKeys.take(5).join(', ');
      throw LedgerRestoreException(
        '缺少 ${preview.missingPhotoKeys.length} 张照片，未提交：$sample',
      );
    }
    final commit = await bridge.commit(
      stagedDbPath: preview.stagedDbPath,
      stagedPhotosDir: preview.stagedPhotosDir,
      nowMs: _now(),
      allowMissing: allowMissing,
      confirmToken: preview.confirmToken,
    );
    // 恢复是换库：强制 rebase，首轮只上传、不删除。
    final index = await store.rebase(
      epoch: commit.epoch,
      epochAtMs: commit.atMs,
      referencedKeys: preview.scan.photos.map((photo) => photo.key),
      generation: commit.generation,
    );
    return LedgerRestoreResult(preview: preview, commit: commit, index: index);
  }

  /// 取消/放弃预览（删除暂存）。
  Future<void> cancel(LedgerRestorePreview preview) async {
    final dir = Directory(preview.stagingDir);
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // 忽略清理失败。
    }
  }

  Future<void> _downloadResumable(CloudFile file, String destPath) async {
    final dest = File(destPath);
    var attempt = 0;
    while (true) {
      var start = await dest.exists() ? await dest.length() : 0;
      if (file.size > 0 && start > file.size) {
        await dest.delete();
        start = 0;
      }
      if (file.size > 0 && start == file.size) return;
      try {
        await source.download(file, destPath, startAt: start);
        if (file.size > 0 && await dest.length() != file.size) {
          throw LedgerRestoreException(
            '下载大小不符：${file.name}（${await dest.length()}/${file.size}）',
          );
        }
        return;
      } catch (e) {
        // 总开关关闭不是瞬时网络故障：不重试、不写任何状态，直接上抛。
        if (e is NetworkDisabledException ||
            (e is AlipanException && e.code == NetworkDisabledException.code)) {
          rethrow;
        }
        attempt++;
        if (attempt >= maxDownloadAttempts) rethrow;
        await _wait(_backoff(attempt));
      }
    }
  }

  Duration _backoff(int attempt) {
    final base = retryBase.inMilliseconds;
    if (base <= 0) return Duration.zero;
    final factor = 1 << (attempt - 1).clamp(0, 20);
    return Duration(milliseconds: base * factor);
  }
}

class _ManifestLookup {
  _ManifestLookup({
    required this.source,
    required this.files,
    required this.preferredVersion,
  }) {
    for (final file in files) {
      final version = _manifestVersion(file.name);
      if (version != null) byVersion[version] = file;
    }
  }

  final CloudRestoreSource source;
  final List<CloudFile> files;
  final int preferredVersion;
  final Map<int, CloudFile> byVersion = <int, CloudFile>{};
  final Map<int, PhotoManifest?> _cache = <int, PhotoManifest?>{};

  Future<ManifestPhoto?> hashFor(String key) async {
    if (preferredVersion > 0) {
      final preferred = await _load(preferredVersion);
      final hit = preferred?.photos[key];
      if (hit != null) return hit;
    }
    // 指定版本缺失/无该键时，仍可按任何含该键的 manifest 作哈希线索。
    final versions = byVersion.keys.toList()..sort((a, b) => b.compareTo(a));
    for (final version in versions) {
      if (version == preferredVersion) continue;
      final manifest = await _load(version);
      final hit = manifest?.photos[key];
      if (hit != null) return hit;
    }
    return null;
  }

  Future<PhotoManifest?> _load(int version) async {
    if (_cache.containsKey(version)) return _cache[version];
    final file = byVersion[version];
    if (file == null) {
      _cache[version] = null;
      return null;
    }
    final text = await source.readCloudText(file);
    final manifest = text == null
        ? null
        : PhotoManifest.parse(text, version: version);
    _cache[version] = manifest;
    return manifest;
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

String _str(Object? value) => value is String ? value : '';

int _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

String _randomHex(int bytes) {
  final random = Random.secure();
  return List<int>.generate(
    bytes,
    (_) => random.nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
