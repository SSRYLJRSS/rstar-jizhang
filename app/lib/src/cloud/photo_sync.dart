// 云盘照片同步引擎（ADR-0068，批次 2）。
//
// 本轮只做本地可验证的编排：快照扫描结果 + 本地索引 → 上传计划 → 上传 →
// manifest → 消费显式删除日志。网络层通过 [PhotoCloud] 抽象注入，批次 3 再
// 接真实阿里云盘；本文件不发起任何真实请求。
//
// 顺序（ADR-0068 / 方案 §3.1）：上传新增 → 写 manifest → 最后删墓碑。
// manifest 是完成标记：上传有任何失败或本轮中止时不写，避免把半成品当成
// 完整版本；删除失败只记墓碑重试，不影响下一次同步。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show PlatformDispatcher;

import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart' show PhotoScanDto;
import 'photo_sync_index.dart';

/// manifest 格式标识。
const String photoManifestFormat = 'rstar-photo-manifest/v1';

/// manifest 文件名前缀（不可变、版本递增）。
const String photoManifestPrefix = 'manifest-';

/// 云端照片目录名（扁平形式：`photos/<book>__<name>`）。
const String photoCloudFolderName = 'photos';

/// 读取云盘照片快照（`photo_snapshot_scan` 的 Dart 侧模型）。
class PhotoScanSnapshot {
  /// 创建。
  const PhotoScanSnapshot({
    required this.generation,
    required this.keySetSha256,
    required this.photos,
  });

  /// 由 bridge 返回的 DTO 转换；不触发任何 Rust 调用。
  factory PhotoScanSnapshot.fromBridge(PhotoScanDto dto) => PhotoScanSnapshot(
    generation: dto.generation,
    keySetSha256: dto.keySetSha256,
    photos: <PhotoScanItem>[
      for (final photo in dto.photos)
        PhotoScanItem(
          key: photo.key,
          refCount: photo.refCount.toInt(),
          path: photo.path,
          sha256: photo.sha256,
          size: photo.size.toInt(),
          mtimeMs: photo.mtimeMs.toInt(),
          missing: photo.missing,
        ),
    ],
  );

  /// 当前照片代名。
  final String generation;

  /// 只对排序键集合求的哈希（meta 配对用）。
  final String keySetSha256;

  /// 被账本引用的照片（含软删行）。
  final List<PhotoScanItem> photos;
}

/// 一张被引用的照片（快照扫描结果）。
class PhotoScanItem {
  /// 创建。
  const PhotoScanItem({
    required this.key,
    required this.refCount,
    required this.path,
    required this.sha256,
    required this.size,
    required this.mtimeMs,
    required this.missing,
  });

  /// 规范化键。
  final String key;

  /// 全表引用次数。
  final int refCount;

  /// 本地绝对路径（无 `CURRENT` 时为空串）。
  final String path;

  /// 内容 SHA-256（缺失时为空串）。
  final String sha256;

  /// 字节数。
  final int size;

  /// 修改时间（毫秒 UTC）。
  final int mtimeMs;

  /// 本地文件是否缺失。
  final bool missing;
}

/// 云端文件（照片或 manifest）。
class CloudFile {
  /// 创建。
  const CloudFile({
    required this.fileId,
    required this.name,
    required this.size,
    this.createdAt = '',
    this.etag = '',
  });

  /// 云端 id。
  final String fileId;

  /// 文件名。
  final String name;

  /// 字节数。
  final int size;

  /// 服务器创建时间原文（仅展示/解析兜底）。
  final String createdAt;

  /// 服务端 ETag（可为空/弱；WebDAV 提供，阿里云盘通常为空）。
  final String etag;
}

/// 同名文件已存在（`check_name_mode: refuse` 的约定）。
class CloudNameConflict implements Exception {
  /// 创建。
  const CloudNameConflict(this.name);

  /// 冲突的文件名。
  final String name;

  @override
  String toString() => '云端已存在同名文件：$name';
}

/// 云端限流/临时拒绝（429/403 等，可退避重试）。
class CloudThrottled implements Exception {
  /// 创建。
  const CloudThrottled(this.message);

  /// 原因。
  final String message;

  @override
  String toString() => '云端限流：$message';
}

/// 云端文件不存在（删除按成功处理）。
class CloudNotFound implements Exception {
  /// 创建。
  const CloudNotFound(this.name);

  /// 文件名或 id。
  final String name;

  @override
  String toString() => '云端文件不存在：$name';
}

/// 云盘最小接口（生产实现由批次 3 接到阿里云盘）。
///
/// 约定：`uploadFile` / `writeText` 必须使用 `check_name_mode: 'refuse'`，
/// 不允许 `auto_rename`；同名时抛 [CloudNameConflict]。
abstract class PhotoCloud {
  /// 确保并返回 `photos/` 目录 id。
  Future<String> ensurePhotosFolder();

  /// 列出目录内全部文件（不含子目录）。
  Future<List<CloudFile>> listFolder(String folderId);

  /// 上传本地照片，返回云端文件。
  Future<CloudFile> uploadFile({
    required String folderId,
    required String name,
    required File file,
  });

  /// 写一个不可变文本文件（manifest），同名冲突抛 [CloudNameConflict]。
  Future<CloudFile> writeText({
    required String folderId,
    required String name,
    required String content,
  });

  /// 读取文本文件内容；不存在返回 null。
  Future<String?> readText({required String folderId, required String name});

  /// 删除文件；不存在抛 [CloudNotFound]。
  Future<void> deleteFile(String fileId);
}

/// 上传进度（`done`/`bytesDone` 单调递增）。
class PhotoSyncProgress {
  /// 创建。
  const PhotoSyncProgress({
    required this.phase,
    required this.done,
    required this.total,
    required this.bytesDone,
    required this.bytesTotal,
  });

  /// `uploading` / `deleting`。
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

/// 进度回调。
typedef PhotoSyncProgressCallback = void Function(PhotoSyncProgress progress);

/// 删除前引用复查：返回 true 表示库内仍被引用，必须取消删除。
typedef PhotoReferenceCheck = bool Function(String key);

/// 批量删除确认（`count` 张 / 已同步 `syncedTotal` 张）。
class PhotoDeleteBatch {
  /// 创建。
  const PhotoDeleteBatch({required this.keys, required this.syncedTotal});

  /// 待删除的键（按键排序，便于 UI 预览）。
  final List<String> keys;

  /// 当前已同步照片数（算占比用）。
  final int syncedTotal;

  /// 占比；`syncedTotal <= 0` 时为 1.0。
  double get ratio => syncedTotal <= 0 ? 1.0 : keys.length / syncedTotal;
}

/// 批量删除确认回调；返回 false 取消本轮删除。
typedef PhotoDeleteConfirm = Future<bool> Function(PhotoDeleteBatch batch);

/// 同步配置（测试可把节拍/退避调成 0）。
class PhotoSyncConfig {
  /// 创建。
  const PhotoSyncConfig({
    this.maxConcurrentUploads = 2,
    this.maxFileAttempts = 3,
    this.retryBase = const Duration(seconds: 1),
    this.retryMax = const Duration(seconds: 60),
    this.consecutiveFailureLimit = 5,
    this.flushEvery = 20,
    this.confirmDeleteCount = 10,
    this.confirmDeleteRatio = 0.2,
    this.keepManifests = 20,
    this.rateLimit = const Duration(milliseconds: 350),
    this.maxCalls = 1000,
  });

  /// 上传并发上限（方案：串行/最多 2）。
  final int maxConcurrentUploads;

  /// 单个文件（上传/删除）的最大尝试次数。
  final int maxFileAttempts;

  /// 指数退避基数。
  final Duration retryBase;

  /// 退避上限。
  final Duration retryMax;

  /// 连续失败多少个文件后中止本轮（不写 manifest、不删除）。
  final int consecutiveFailureLimit;

  /// 每 N 个成功/失败后落一次索引（断点续传）。
  final int flushEvery;

  /// 单轮删除 ≥ 此数量需二次确认。
  final int confirmDeleteCount;

  /// 单轮删除占已同步比例 ≥ 此值需二次确认。
  final double confirmDeleteRatio;

  /// 云端保留 manifest 份数下限。
  final int keepManifests;

  /// 任意请求最小间隔（批次 2 未联网，测试设 0）。
  final Duration rateLimit;

  /// 单轮最大请求数，超过即中止且不删除。
  final int maxCalls;
}

/// 一轮同步结果。
class PhotoSyncResult {
  /// 创建。
  PhotoSyncResult();

  /// 成功上传数。
  int uploaded = 0;

  /// 因已同步而跳过数。
  int skipped = 0;

  /// 上传失败数。
  int failed = 0;

  /// 成功删除数。
  int deleted = 0;

  /// 删除失败数（保留墓碑，下次重试）。
  int deleteFailed = 0;

  /// 本轮写出的 manifest 版本（0 = 未写）。
  int manifestVersion = 0;

  /// 是否写出 manifest（完成标记）。
  bool manifestWritten = false;

  /// 是否因连续失败/请求上限中止。
  bool aborted = false;

  /// 人读错误（不抛给上层的中断原因）。
  final List<String> warnings = <String>[];
}

/// 云端扁平文件名：`book_1/a b.jpg` → `book_1__a%20b.jpg`。
///
/// 只允许 `[A-Za-z0-9._~-]`，其余按 UTF-8 百分号编码，保证可反解且不产生
/// 路径分隔符/空段。
String photoRemoteNameForKey(String key) {
  final slash = key.indexOf('/');
  final book = slash < 0 ? '' : key.substring(0, slash);
  final name = slash < 0 ? key : key.substring(slash + 1);
  return '${_percentEncode(book)}__${_percentEncode(name)}';
}

/// manifest 文件名：`manifest-000042.json`。
String photoManifestFileName(int version) =>
    '$photoManifestPrefix${version.toString().padLeft(6, '0')}.json';

int? _manifestVersionOf(String name) {
  if (!name.startsWith(photoManifestPrefix) || !name.endsWith('.json')) {
    return null;
  }
  final raw = name.substring(
    photoManifestPrefix.length,
    name.length - '.json'.length,
  );
  return int.tryParse(raw);
}

String _percentEncode(String value) {
  final out = StringBuffer();
  for (final byte in utf8.encode(value)) {
    final isSafe =
        (byte >= 0x30 && byte <= 0x39) ||
        (byte >= 0x41 && byte <= 0x5a) ||
        (byte >= 0x61 && byte <= 0x7a) ||
        byte == 0x2e || // .
        byte == 0x5f || // _
        byte == 0x7e || // ~
        byte == 0x2d; // -
    if (isSafe) {
      out.writeCharCode(byte);
    } else {
      out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

/// 一轮同步的上下文（引擎本身无状态，可重复调用）。
class PhotoSyncEngine {
  /// 创建。
  PhotoSyncEngine({
    required this.store,
    required this.cloud,
    this.config = const PhotoSyncConfig(),
    this.shouldAbort,
    Future<void> Function(Duration)? wait,
    int Function()? now,
  }) : _wait = wait ?? ((duration) => Future<void>.delayed(duration)),
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// 本地索引/日志。
  final PhotoSyncStore store;

  /// 云盘接口（批次 2 由测试注入 fake）。
  final PhotoCloud cloud;

  /// 配置。
  final PhotoSyncConfig config;

  /// 外部中止信号（恢复进行中返回 true）：只在文件之间检查，当前文件做完即停。
  final bool Function()? shouldAbort;

  final Future<void> Function(Duration) _wait;
  final int Function() _now;

  /// 执行一轮同步。
  ///
  /// `stillReferenced` 必须在库内复查（含软删行）；`confirmDeletes` 仅在
  /// 达到阈值时调用，未提供则本轮不删除（安全侧）。
  Future<PhotoSyncResult> run({
    required PhotoScanSnapshot snapshot,
    required PhotoReferenceCheck stillReferenced,
    PhotoDeleteConfirm? confirmDeletes,
    PhotoSyncProgressCallback? onProgress,
  }) {
    final run = _PhotoSyncRun(
      engine: this,
      snapshot: snapshot,
      stillReferenced: stillReferenced,
      confirmDeletes: confirmDeletes,
      onProgress: onProgress,
    );
    return run.execute();
  }
}

class _UploadItem {
  _UploadItem({
    required this.item,
    required this.key,
    required this.remoteName,
  });

  final PhotoScanItem item;
  final String key;
  final String remoteName;
}

class _RoundAbort implements Exception {
  const _RoundAbort(this.message);
  final String message;
}

class _PhotoSyncRun {
  _PhotoSyncRun({
    required this.engine,
    required this.snapshot,
    required this.stillReferenced,
    required this.confirmDeletes,
    required this.onProgress,
  });

  final PhotoSyncEngine engine;
  final PhotoScanSnapshot snapshot;
  final PhotoReferenceCheck stillReferenced;
  final PhotoDeleteConfirm? confirmDeletes;
  final PhotoSyncProgressCallback? onProgress;

  PhotoSyncConfig get config => engine.config;
  PhotoCloud get cloud => engine.cloud;
  PhotoSyncStore get store => engine.store;

  late PhotoSyncIndex index;
  final PhotoSyncResult result = PhotoSyncResult();
  String folderId = '';
  Map<String, CloudFile> remote = <String, CloudFile>{};
  Map<int, CloudFile> manifests = <int, CloudFile>{};
  int calls = 0;
  int lastCallMs = 0;
  int consecutiveFailures = 0;
  bool aborted = false;
  int sinceFlush = 0;
  Future<void> _saveTail = Future<void>.value();

  bool _stopRequested() => engine.shouldAbort?.call() ?? false;

  Future<PhotoSyncResult> execute() async {
    final epoch = await store.readEpoch();
    index = await store.loadIndex(
      fallbackEpoch: epoch?.epoch ?? 0,
      generation: snapshot.generation,
    );
    if (epoch != null && index.dbEpoch != epoch.epoch) {
      index = await store.rebase(
        epoch: epoch.epoch,
        epochAtMs: epoch.atMs,
        referencedKeys: snapshot.photos.map((photo) => photo.key),
        generation: snapshot.generation,
      );
    }
    // 先把显式操作日志并进墓碑；是否真的删除由后面的抑制/确认决定。
    await store.consumeDeleteOps(index, stillReferenced: stillReferenced);

    folderId = await _call(cloud.ensurePhotosFolder);
    index.folderIds['photos'] = folderId;
    final listed = await _call(() => cloud.listFolder(folderId));
    remote = <String, CloudFile>{for (final file in listed) file.name: file};
    manifests = <int, CloudFile>{};
    for (final file in listed) {
      final version = _manifestVersionOf(file.name);
      if (version != null) manifests[version] = file;
    }

    await _uploadPhase();
    if (!aborted && result.failed == 0) {
      await _writeManifest();
    } else if (aborted) {
      result.warnings.add('本轮已中止：不写 manifest、不删除');
    } else {
      result.warnings.add('有 ${result.failed} 张上传失败：不写 manifest、不删除');
    }

    if (result.manifestWritten && index.deletesAllowedThisRound()) {
      await _deletePhase();
    } else if (result.manifestWritten) {
      result.warnings.add('换库后的首轮只上传：删除留到下一轮');
    }

    // 上传轮正常完成才清除 rebase 抑制；失败时保留，下一轮继续只上传。
    if (result.manifestWritten) index.endRound();
    await _saveIndex();
    result.aborted = aborted;
    return result;
  }

  Future<void> _uploadPhase() async {
    final plan = <_UploadItem>[];
    var totalBytes = 0;
    for (final item in snapshot.photos) {
      final key = normalizePhotoKey(item.key);
      if (key == null) continue;
      final remoteName = photoRemoteNameForKey(key);
      var entry = index.photos[key];
      if (item.missing) {
        entry ??= PhotoIndexEntry();
        entry
          ..sha256 = item.sha256
          ..size = item.size
          ..mtimeMs = item.mtimeMs
          ..remoteName = remoteName
          ..state = photoStateLocalMissing
          ..lastError = '本地文件缺失';
        index.photos[key] = entry;
        continue;
      }
      final existing = remote[remoteName];
      if (entry != null &&
          entry.sha256 == item.sha256 &&
          entry.size == item.size &&
          entry.remoteName == remoteName &&
          entry.state == photoStateSynced &&
          existing != null &&
          existing.size == item.size) {
        entry.fileId = existing.fileId;
        result.skipped++;
        continue;
      }
      // 索引丢过但云端已有同键同大小、且索引仍记得同哈希：直接复用，避免重传。
      if (entry != null &&
          entry.sha256 == item.sha256 &&
          entry.size == item.size &&
          existing != null &&
          existing.size == item.size) {
        entry
          ..fileId = existing.fileId
          ..remoteName = remoteName
          ..state = photoStateSynced
          ..syncedMs = engine._now()
          ..lastError = '';
        result.skipped++;
        continue;
      }
      entry ??= PhotoIndexEntry();
      entry
        ..sha256 = item.sha256
        ..size = item.size
        ..mtimeMs = item.mtimeMs
        ..remoteName = remoteName
        ..state = photoStatePending;
      index.photos[key] = entry;
      plan.add(_UploadItem(item: item, key: key, remoteName: remoteName));
      totalBytes += item.size;
    }

    var next = 0;
    var done = 0;
    var bytesDone = 0;
    void emit() => onProgress?.call(
      PhotoSyncProgress(
        phase: 'uploading',
        done: done,
        total: plan.length,
        bytesDone: bytesDone,
        bytesTotal: totalBytes,
      ),
    );
    emit();
    if (plan.isEmpty) return;

    final concurrency = config.maxConcurrentUploads.clamp(1, 8);
    final workers = min(concurrency, plan.length);
    Future<void> worker() async {
      while (!aborted) {
        // 恢复在文件之间介入：本轮不写 manifest、不删除，避免旧快照覆盖 rebase。
        if (_stopRequested()) {
          aborted = true;
          result.warnings.add('恢复进行中：本轮已中止（不写 manifest、不删除）');
          return;
        }
        final at = next;
        if (at >= plan.length) return;
        next++;
        final upload = plan[at];
        try {
          final uploaded = await _uploadOne(upload);
          final entry = index.photos[upload.key];
          if (entry != null) {
            entry
              ..sha256 = upload.item.sha256
              ..size = upload.item.size
              ..mtimeMs = upload.item.mtimeMs
              ..fileId = uploaded.fileId
              ..remoteName = upload.remoteName
              ..state = photoStateSynced
              ..syncedMs = engine._now()
              ..lastError = '';
            remote[upload.remoteName] = uploaded;
          }
          result.uploaded++;
          bytesDone += upload.item.size;
          consecutiveFailures = 0;
        } on _RoundAbort catch (e) {
          aborted = true;
          result.warnings.add(e.message);
        } catch (e) {
          final s = RstarStrings.fromTag(
            PlatformDispatcher.instance.locale.languageCode,
          );
          final entry = index.photos[upload.key];
          if (entry != null) {
            entry
              ..state = photoStateError
              ..lastError = userError(e, s, fallback: s.photoSyncFailed);
          }
          result.failed++;
          consecutiveFailures++;
          result.warnings.add(
            '上传失败 ${upload.key}: '
            '${userError(e, s, fallback: s.photoSyncFailed)}',
          );
          if (consecutiveFailures >= config.consecutiveFailureLimit) {
            aborted = true;
            result.warnings.add(
              '连续失败达到 ${config.consecutiveFailureLimit}，本轮中止',
            );
          }
        }
        done++;
        emit();
        await _maybeFlush();
      }
    }

    await Future.wait(<Future<void>>[
      for (var i = 0; i < workers; i++) worker(),
    ]);
    await _saveIndex();
  }

  Future<CloudFile> _uploadOne(_UploadItem upload) async {
    final existing = remote[upload.remoteName];
    if (existing != null) {
      // 同键不同内容（或索引丢失）：合法键允许「删旧→传新」，绝不 auto_rename。
      await _retrying(
        () => _call(() => cloud.deleteFile(existing.fileId)),
        attempts: config.maxFileAttempts,
      );
      remote.remove(upload.remoteName);
    }
    final file = File(upload.item.path);
    if (!await file.exists()) {
      throw StateError('本地照片不存在：${upload.key}');
    }
    try {
      return await _retrying(
        () => _call(
          () => cloud.uploadFile(
            folderId: folderId,
            name: upload.remoteName,
            file: file,
          ),
        ),
        attempts: config.maxFileAttempts,
      );
    } on CloudNameConflict {
      // 查询与上传之间出现同名（其他设备/重试）：只删除本键旧文件再传一次。
      final listed = await _call(() => cloud.listFolder(folderId));
      final conflicted = listed.where((f) => f.name == upload.remoteName);
      for (final file in conflicted) {
        await _call(() => cloud.deleteFile(file.fileId));
      }
      remote.remove(upload.remoteName);
      return _retrying(
        () => _call(
          () => cloud.uploadFile(
            folderId: folderId,
            name: upload.remoteName,
            file: file,
          ),
        ),
        attempts: config.maxFileAttempts,
      );
    }
  }

  Future<void> _writeManifest() async {
    var version = max(index.manifestVersion, manifests.keys.fold<int>(0, max));
    final photos = <Map<String, dynamic>>[
      for (final entry in index.photos.entries)
        if (entry.value.state == photoStateSynced &&
            entry.value.fileId.isNotEmpty &&
            remote.containsKey(entry.value.remoteName))
          <String, dynamic>{
            'key': entry.key,
            'sha256': entry.value.sha256,
            'size': entry.value.size,
            'file_id': entry.value.fileId,
          },
    ]..sort((a, b) => '${a['key']}'.compareTo('${b['key']}'));

    for (var attempt = 0; attempt < 3; attempt++) {
      version += 1;
      final name = photoManifestFileName(version);
      final content = jsonEncode(<String, dynamic>{
        'format': photoManifestFormat,
        'manifest_version': version,
        'created_ms': engine._now(),
        'device_id': index.deviceId,
        'photos': photos,
      });
      try {
        final written = await _retrying(
          () => _call(
            () => cloud.writeText(
              folderId: folderId,
              name: name,
              content: content,
            ),
          ),
          attempts: config.maxFileAttempts,
        );
        manifests[version] = written;
        index.manifestVersion = version;
        result.manifestVersion = version;
        result.manifestWritten = true;
        await _saveIndex();
        await _pruneManifests();
        return;
      } on CloudNameConflict {
        // 版本号被占：内容不同就递增；相同则视为已写入（幂等重试）。
        final existing = await _call(
          () => cloud.readText(folderId: folderId, name: name),
        );
        if (existing == content) {
          index.manifestVersion = version;
          result.manifestVersion = version;
          result.manifestWritten = true;
          await _saveIndex();
          return;
        }
      } on _RoundAbort catch (e) {
        aborted = true;
        result.warnings.add(e.message);
        return;
      } catch (e) {
        final s = RstarStrings.fromTag(
          PlatformDispatcher.instance.locale.languageCode,
        );
        result.warnings.add('写 manifest 失败：${userError(e, s)}');
        return;
      }
    }
    result.warnings.add('manifest 版本冲突超过重试上限，本轮不删除');
  }

  Future<void> _pruneManifests() async {
    final versions = manifests.keys.toList()..sort();
    if (versions.length <= config.keepManifests) return;
    for (final version in versions.take(
      versions.length - config.keepManifests,
    )) {
      final file = manifests[version];
      if (file == null) continue;
      try {
        await _call(() => cloud.deleteFile(file.fileId));
        manifests.remove(version);
      } on _RoundAbort catch (e) {
        aborted = true;
        result.warnings.add(e.message);
        return;
      } catch (_) {
        // 清理失败不影响本轮；下次再试。
      }
    }
  }

  Future<void> _deletePhase() async {
    final deletable =
        index.tombstones.where((tombstone) => !tombstone.synced).toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    if (deletable.isEmpty) {
      await _saveIndex();
      return;
    }
    final syncedTotal = index.photos.values
        .where((entry) => entry.state == photoStateSynced)
        .length;
    final requiresConfirm =
        deletable.length >= config.confirmDeleteCount ||
        (syncedTotal > 0 &&
            deletable.length / syncedTotal >= config.confirmDeleteRatio);
    if (requiresConfirm) {
      final confirm = confirmDeletes;
      if (confirm == null) {
        result.warnings.add('本轮删除 ${deletable.length} 张，需要二次确认；已跳过');
        return;
      }
      bool confirmed;
      try {
        confirmed = await confirm(
          PhotoDeleteBatch(
            keys: <String>[for (final t in deletable) t.key],
            syncedTotal: syncedTotal,
          ),
        );
      } catch (e) {
        final s = RstarStrings.fromTag(
          PlatformDispatcher.instance.locale.languageCode,
        );
        result.warnings.add('删除确认回调失败：${userError(e, s)}');
        return;
      }
      if (!confirmed) {
        result.warnings.add('用户取消本轮删除');
        return;
      }
    }

    for (final tombstone in deletable) {
      // 恢复进行中：停止继续删除（已执行的删除已落索引，未执行的保留墓碑）。
      if (_stopRequested()) {
        aborted = true;
        result.warnings.add('恢复进行中：停止继续删除');
        break;
      }
      if (stillReferenced(tombstone.key)) {
        // 删除前复查：库内又被引用 → 取消墓碑，不删云端。
        index.tombstones.remove(tombstone);
        await _maybeFlush(force: true);
        continue;
      }
      final entry = index.photos[tombstone.key];
      final remoteName =
          entry?.remoteName ?? photoRemoteNameForKey(tombstone.key);
      final fileId = (entry != null && entry.fileId.isNotEmpty)
          ? entry.fileId
          : remote[remoteName]?.fileId;
      if (fileId == null || fileId.isEmpty) {
        // 列表里已不存在：按 404 成功处理，避免墓碑永久卡住。
        tombstone
          ..synced = true
          ..lastError = '';
        index.photos.remove(tombstone.key);
        await _maybeFlush(force: true);
        continue;
      }
      try {
        await _retrying(
          () => _call(() => cloud.deleteFile(fileId)),
          attempts: config.maxFileAttempts,
        );
        tombstone
          ..synced = true
          ..lastError = '';
        index.photos.remove(tombstone.key);
        remote.remove(remoteName);
        result.deleted++;
      } on CloudNotFound {
        tombstone
          ..synced = true
          ..lastError = '';
        index.photos.remove(tombstone.key);
        remote.remove(remoteName);
        result.deleted++;
      } catch (e) {
        // 删除失败不阻塞下一次同步：保留墓碑、记次数与原因。
        final s = RstarStrings.fromTag(
          PlatformDispatcher.instance.locale.languageCode,
        );
        final message = userError(e, s, fallback: s.photoSyncFailed);
        tombstone
          ..synced = false
          ..attempts = tombstone.attempts + 1
          ..lastError = message;
        result.deleteFailed++;
        result.warnings.add('删除失败 ${tombstone.key}: $message');
      }
      await _maybeFlush();
    }
    await _saveIndex();
  }

  Future<void> _maybeFlush({bool force = false}) async {
    sinceFlush++;
    if (force || sinceFlush >= config.flushEvery) {
      sinceFlush = 0;
      await _saveIndex();
    }
  }

  /// 串行化索引落盘：并发上传 worker 不能同时写 index.json/index.json.bak。
  Future<void> _saveIndex() {
    final next = _saveTail.then((_) => store.saveIndex(index));
    _saveTail = next.catchError((Object _) {});
    return next;
  }

  Future<T> _call<T>(Future<T> Function() action) async {
    calls++;
    if (calls > config.maxCalls) {
      throw const _RoundAbort('请求次数超过本轮上限，已中止且不删除');
    }
    if (config.rateLimit > Duration.zero) {
      final elapsed = engine._now() - lastCallMs;
      final waitMs = config.rateLimit.inMilliseconds - elapsed;
      if (waitMs > 0) {
        await engine._wait(Duration(milliseconds: waitMs));
      }
    }
    lastCallMs = engine._now();
    return action();
  }

  Future<T> _retrying<T>(
    Future<T> Function() action, {
    required int attempts,
  }) async {
    Object? last;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        return await action();
      } on _RoundAbort {
        rethrow;
      } on CloudNameConflict {
        rethrow;
      } on CloudNotFound {
        rethrow;
      } catch (e) {
        last = e;
        if (attempt >= attempts) {
          throw last;
        }
        await engine._wait(_backoff(attempt));
      }
    }
    throw last ?? StateError('重试未执行');
  }

  Duration _backoff(int attempt) {
    final base = config.retryBase.inMilliseconds;
    final maxMs = config.retryMax.inMilliseconds;
    if (base <= 0 || maxMs <= 0) return Duration.zero;
    final factor = 1 << (attempt - 1).clamp(0, 20);
    final ms = (base * factor).clamp(0, maxMs);
    return Duration(milliseconds: ms);
  }
}
