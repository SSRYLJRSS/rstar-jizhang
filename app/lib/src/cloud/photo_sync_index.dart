// 云盘照片同步本地索引（ADR-0068，批次 1）。
//
// 目录：`<app support>/rstar-photo-sync/`
//   index.json        ← Dart 唯一写者：照片索引 + 墓碑
//   index.json.bak    ← 上一次成功写入的索引
//   delete-ops.jsonl  ← Rust 追加：显式删除操作日志
//   db-epoch.json     ← Rust 写：每次换库/导入后 bump
//
// 墓碑**只**由显式操作日志（unbind / purge / file_delete）产生。本文件故意
// 不提供「按扫描差异生成墓碑」的入口：恢复旧账本、索引丢失或换机后，本地
// 索引与当前引用天然不一致，按差异推断删除会把云端照片批量误删。扫描结果
// 只用于上传对账与提示。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// 同步状态目录名（与 Rust `photo_sync::PHOTO_SYNC_DIR` 一致）。
const String photoSyncDirName = 'rstar-photo-sync';

/// 索引格式标识。
const String photoSyncIndexFormat = 'rstar-photo-sync/v1';

/// db-epoch 文件名（Rust 写）。
const String photoEpochFileName = 'db-epoch.json';

/// 显式删除日志文件名（Rust 追加）。
const String photoDeleteOpsFileName = 'delete-ops.jsonl';

/// 照片根前缀（历史 `img_json` 里可能带）。
const String _photoRootPrefix = 'rstar-photos/';

/// 照片索引状态：待上传。
const String photoStatePending = 'pending';

/// 照片索引状态：上传中（崩溃后一律回到 pending）。
const String photoStateUploading = 'uploading';

/// 照片索引状态：已同步。
const String photoStateSynced = 'synced';

/// 照片索引状态：云端缺失（本地仍引用）。
const String photoStateRemoteMissing = 'remote_missing';

/// 照片索引状态：本地缺失（可从云端自愈）。
const String photoStateLocalMissing = 'local_missing';

/// 照片索引状态：失败。
const String photoStateError = 'error';

/// 允许的显式删除来源（与 Rust `DeleteSource` 一致）。
const Set<String> photoDeleteSources = <String>{
  'unbind',
  'purge',
  'file_delete',
};

/// 读取到的 db-epoch。
class DbEpoch {
  /// 创建。
  const DbEpoch({required this.epoch, required this.atMs, this.reason = ''});

  /// 单调递增的换库代数。
  final int epoch;

  /// 写入时间（毫秒 UTC）。
  final int atMs;

  /// 原因（`db_restore` / `rstar_restore` / `import` / `startup_recovery`）。
  final String reason;
}

/// 一张照片的同步状态。
class PhotoIndexEntry {
  /// 创建。
  PhotoIndexEntry({
    this.sha256 = '',
    this.size = 0,
    this.mtimeMs = 0,
    this.fileId = '',
    this.remoteName = '',
    this.state = photoStatePending,
    this.syncedMs = 0,
    this.lastError = '',
  });

  /// 从 JSON 还原（字段缺失按默认值处理）。
  factory PhotoIndexEntry.fromJson(Map<String, dynamic> json) =>
      PhotoIndexEntry(
        sha256: _string(json['sha256']),
        size: _int(json['size']),
        mtimeMs: _int(json['mtime_ms']),
        fileId: _string(json['file_id']),
        remoteName: _string(json['remote_name']),
        state: _string(json['state'], photoStatePending),
        syncedMs: _int(json['synced_ms']),
        lastError: _string(json['last_error']),
      );

  /// 内容 SHA-256（小写十六进制；未知为空串）。
  String sha256;

  /// 字节数。
  int size;

  /// 本地修改时间（毫秒 UTC）。
  int mtimeMs;

  /// 云端文件 id。
  String fileId;

  /// 实际远端名（`refuse` 模式下与键的 basename 相同）。
  String remoteName;

  /// 状态（见 `photoState*` 常量）。
  String state;

  /// 同步成功时间（毫秒 UTC）。
  int syncedMs;

  /// 最近一次失败原因（人读）。
  String lastError;

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'sha256': sha256,
    'size': size,
    'mtime_ms': mtimeMs,
    'file_id': fileId,
    'remote_name': remoteName,
    'state': state,
    'synced_ms': syncedMs,
    'last_error': lastError,
  };
}

/// 一条待同步删除的墓碑。
class PhotoTombstone {
  /// 创建。
  PhotoTombstone({
    required this.key,
    this.sha256 = '',
    required this.deletedMs,
    this.synced = false,
    this.attempts = 0,
    this.lastError = '',
  });

  /// 从 JSON 还原。
  factory PhotoTombstone.fromJson(Map<String, dynamic> json) => PhotoTombstone(
    key: normalizePhotoKey(_string(json['key'])) ?? '',
    sha256: _string(json['sha256']),
    deletedMs: _int(json['deleted_ms']),
    synced: json['synced'] == true,
    attempts: _int(json['attempts']),
    lastError: _string(json['last_error']),
  );

  /// 规范化照片键。
  final String key;

  /// 删除前的内容哈希（未知为空串）。
  String sha256;

  /// 删除发生时间（毫秒 UTC）。
  int deletedMs;

  /// 是否已从云端删除。
  bool synced;

  /// 已尝试次数。
  int attempts;

  /// 最近一次失败原因。
  String lastError;

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'key': key,
    'sha256': sha256,
    'deleted_ms': deletedMs,
    'synced': synced,
    'attempts': attempts,
    'last_error': lastError,
  };
}

/// 索引文件的内存表示。
class PhotoSyncIndex {
  /// 创建。
  PhotoSyncIndex({
    required this.deviceId,
    this.dbEpoch = 0,
    this.generation = '',
    this.manifestVersion = 0,
    Map<String, String>? folderIds,
    Map<String, PhotoIndexEntry>? photos,
    List<PhotoTombstone>? tombstones,
    this.suppressDeletes = false,
    this.lastOpId = '',
    int? updatedMs,
  }) : folderIds = folderIds ?? <String, String>{},
       photos = photos ?? <String, PhotoIndexEntry>{},
       tombstones = tombstones ?? <PhotoTombstone>[],
       updatedMs = updatedMs ?? 0;

  /// 从 JSON 还原；非法键/记录被丢弃，不抛异常。
  factory PhotoSyncIndex.fromJson(Map<String, dynamic> json) {
    final photos = <String, PhotoIndexEntry>{};
    final rawPhotos = json['photos'];
    if (rawPhotos is Map) {
      rawPhotos.forEach((dynamic key, dynamic value) {
        final normalized = normalizePhotoKey('$key');
        if (normalized == null || value is! Map) return;
        photos[normalized] = PhotoIndexEntry.fromJson(
          Map<String, dynamic>.from(value),
        );
      });
    }
    final tombstones = <PhotoTombstone>[];
    final rawTombstones = json['tombstones'];
    if (rawTombstones is List) {
      for (final item in rawTombstones) {
        if (item is! Map) continue;
        final tombstone = PhotoTombstone.fromJson(
          Map<String, dynamic>.from(item),
        );
        if (tombstone.key.isNotEmpty) tombstones.add(tombstone);
      }
    }
    final folderIds = <String, String>{};
    final rawFolders = json['folder_ids'];
    if (rawFolders is Map) {
      rawFolders.forEach((dynamic key, dynamic value) {
        if (value != null) folderIds['$key'] = '$value';
      });
    }
    return PhotoSyncIndex(
      deviceId: _string(json['device_id']),
      dbEpoch: _int(json['db_epoch']),
      generation: _string(json['generation']),
      manifestVersion: _int(json['manifest_version']),
      folderIds: folderIds,
      photos: photos,
      tombstones: tombstones,
      suppressDeletes: json['suppress_deletes'] == true,
      lastOpId: _string(json['last_op_id']),
      updatedMs: _int(json['updated_ms']),
    );
  }

  /// 本机设备 id（只用于「不同设备暂停删除」，不做合并）。
  String deviceId;

  /// 索引对应的 db-epoch。
  int dbEpoch;

  /// 照片代名。
  String generation;

  /// 最近一次写入的 manifest 版本。
  int manifestVersion;

  /// 云端目录 id 缓存。
  final Map<String, String> folderIds;

  /// 照片状态（键 → 状态）。
  final Map<String, PhotoIndexEntry> photos;

  /// 显式删除墓碑。
  final List<PhotoTombstone> tombstones;

  /// rebase 后抑制删除（首轮只上传）。
  bool suppressDeletes;

  /// 已消费到的删除日志 op_id。
  String lastOpId;

  /// 最后写入时间（毫秒 UTC）。
  int updatedMs;

  /// 本轮是否允许消费墓碑（rebase 后的第一轮返回 false）。
  bool deletesAllowedThisRound() => !suppressDeletes;

  /// 结束本轮：若刚经历 rebase 抑制期，清除标记，下一轮才允许删除。
  ///
  /// 崩溃时不调用，抑制保留，下一轮继续只上传——宁可多传一轮，不能误删。
  void endRound() {
    if (suppressDeletes) suppressDeletes = false;
  }

  /// 序列化（字段名与方案/云端约定一致）。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'format': photoSyncIndexFormat,
    'device_id': deviceId,
    'db_epoch': dbEpoch,
    'generation': generation,
    'manifest_version': manifestVersion,
    'folder_ids': folderIds,
    'photos': <String, dynamic>{
      for (final entry in photos.entries) entry.key: entry.value.toJson(),
    },
    'tombstones': <Map<String, dynamic>>[
      for (final tombstone in tombstones) tombstone.toJson(),
    ],
    'suppress_deletes': suppressDeletes,
    'last_op_id': lastOpId,
    'updated_ms': updatedMs,
  };
}

/// 一行显式删除操作（Rust 写入）。
class DeleteOpLine {
  /// 创建。
  const DeleteOpLine({
    required this.opId,
    required this.key,
    required this.deletedMs,
    required this.source,
    this.sha256,
    this.detailId = 0,
  });

  /// 从 JSON 解析；键非法或来源不在白名单时返回 null（整行丢弃）。
  static DeleteOpLine? tryParse(Map<String, dynamic> json) {
    final opId = _string(json['op_id']);
    final key = normalizePhotoKey(_string(json['key']));
    final source = _string(json['source']);
    if (opId.isEmpty || key == null || !photoDeleteSources.contains(source)) {
      return null;
    }
    final rawSha = json['sha256'];
    return DeleteOpLine(
      opId: opId,
      key: key,
      deletedMs: _int(json['deleted_ms']),
      source: source,
      sha256: rawSha is String && rawSha.isNotEmpty ? rawSha : null,
      detailId: _int(json['detail_id']),
    );
  }

  /// Rust 生成的唯一 id。
  final String opId;

  /// 规范化照片键。
  final String key;

  /// 删除发生时间（毫秒 UTC）。
  final int deletedMs;

  /// `unbind | purge | file_delete`。
  final String source;

  /// 删除前哈希（可空）。
  final String? sha256;

  /// 关联明细 id（0 = 非明细入口）。
  final int detailId;
}

/// 规范化照片键：剥 `rstar-photos/`，拒绝绝对路径、`..`、反斜杠、控制字符、
/// 空段与超长键。非法返回 null。
String? normalizePhotoKey(String raw) {
  if (raw.isEmpty) return null;
  if (raw.startsWith('/')) return null;
  var key = raw;
  if (key.startsWith(_photoRootPrefix)) {
    key = key.substring(_photoRootPrefix.length);
  }
  if (key.isEmpty || key.runes.length > 256) return null;
  if (key.startsWith('/') || key.endsWith('/')) return null;
  if (key.contains('\\') || key.runes.any((r) => r < 0x20 || r == 0x7f)) {
    return null;
  }
  for (final segment in key.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') return null;
  }
  return key;
}

/// 索引与操作日志的读写入口（一个同步目录一个实例）。
class PhotoSyncStore {
  /// 创建。
  PhotoSyncStore(this.syncDir);

  /// 由应用 support 目录构造 `<support>/rstar-photo-sync`。
  factory PhotoSyncStore.forSupportDir(Directory supportDir) =>
      PhotoSyncStore(Directory('${supportDir.path}/$photoSyncDirName'));

  /// 同步状态目录。
  final Directory syncDir;

  /// `index.json`。
  File get indexFile => File('${syncDir.path}/index.json');

  /// `index.json.bak`。
  File get backupFile => File('${syncDir.path}/index.json.bak');

  /// `delete-ops.jsonl`。
  File get deleteOpsFile => File('${syncDir.path}/$photoDeleteOpsFileName');

  /// `db-epoch.json`。
  File get epochFile => File('${syncDir.path}/$photoEpochFileName');

  /// 读 db-epoch；文件缺失/损坏返回 null。
  Future<DbEpoch?> readEpoch() async {
    try {
      if (!await epochFile.exists()) return null;
      final decoded = jsonDecode(await epochFile.readAsString());
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      final epoch = _int(map['epoch']);
      if (epoch <= 0) return null;
      return DbEpoch(
        epoch: epoch,
        atMs: _int(map['at_ms']),
        reason: _string(map['reason']),
      );
    } catch (_) {
      return null;
    }
  }

  /// 读索引：优先 `index.json`，损坏时回退 `index.json.bak`，都没有则新建。
  Future<PhotoSyncIndex> loadIndex({
    int fallbackEpoch = 0,
    String generation = '',
  }) async {
    final primary = await _tryRead(indexFile);
    if (primary != null) return primary;
    final backup = await _tryRead(backupFile);
    if (backup != null) return backup;
    return PhotoSyncIndex(
      deviceId: _randomHex(16),
      dbEpoch: fallbackEpoch,
      generation: generation,
    );
  }

  /// 原子写索引：先落临时文件，再把当前文件复制为 `.bak`，最后 rename 覆盖。
  Future<void> saveIndex(PhotoSyncIndex index) async {
    await syncDir.create(recursive: true);
    if (index.deviceId.isEmpty) index.deviceId = _randomHex(16);
    index.updatedMs = DateTime.now().millisecondsSinceEpoch;
    final tmp = File('${indexFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(index.toJson()), flush: true);
    if (await indexFile.exists()) {
      await indexFile.copy(backupFile.path);
    }
    try {
      await tmp.rename(indexFile.path);
    } on FileSystemException {
      // 少数 Windows 文件系统拒绝覆盖已存在目标：先删再换（此时 .bak 已写好）。
      if (await indexFile.exists()) await indexFile.delete();
      await tmp.rename(indexFile.path);
    }
  }

  /// 读取全部删除操作；空行/损坏行/非法键跳过。
  Future<List<DeleteOpLine>> readDeleteOps() async {
    if (!await deleteOpsFile.exists()) return const <DeleteOpLine>[];
    final out = <DeleteOpLine>[];
    for (final line in await deleteOpsFile.readAsLines()) {
      final text = line.trim();
      if (text.isEmpty) continue;
      try {
        final decoded = jsonDecode(text);
        if (decoded is! Map) continue;
        final op = DeleteOpLine.tryParse(Map<String, dynamic>.from(decoded));
        if (op != null) out.add(op);
      } catch (_) {
        // Rust 追加的行若被截断/损坏，跳过而不是中断整轮同步。
      }
    }
    return out;
  }

  /// 消费显式删除日志（幂等；从 `lastOpId` 之后开始）。
  ///
  /// `stillReferenced` 由调用方用 Rust 全表引用复查（含软删行）；返回 true
  /// 时取消墓碑、不删云端。只有这里能把操作日志变成墓碑。
  Future<int> consumeDeleteOps(
    PhotoSyncIndex index, {
    required bool Function(String key) stillReferenced,
  }) async {
    final ops = await readDeleteOps();
    var start = 0;
    if (index.lastOpId.isNotEmpty) {
      final at = ops.indexWhere((op) => op.opId == index.lastOpId);
      if (at >= 0) start = at + 1;
    }
    var consumed = 0;
    for (var i = start; i < ops.length; i++) {
      final op = ops[i];
      index.lastOpId = op.opId;
      consumed++;
      if (stillReferenced(op.key)) {
        index.tombstones.removeWhere(
          (tombstone) => tombstone.key == op.key && !tombstone.synced,
        );
        continue;
      }
      final existing = index.tombstones
          .where((tombstone) => tombstone.key == op.key)
          .toList();
      if (existing.isEmpty) {
        index.tombstones.add(
          PhotoTombstone(
            key: op.key,
            sha256: op.sha256 ?? '',
            deletedMs: op.deletedMs,
          ),
        );
      } else {
        final tombstone = existing.first;
        tombstone.deletedMs = op.deletedMs;
        if (op.sha256 != null) tombstone.sha256 = op.sha256!;
        tombstone.synced = false;
        tombstone.attempts = 0;
        tombstone.lastError = '';
        index.tombstones.removeWhere(
          (other) => !identical(other, tombstone) && other.key == op.key,
        );
      }
    }
    if (consumed > 0) await saveIndex(index);
    return consumed;
  }

  /// 换库后强制 rebase。
  ///
  /// - 丢弃 `deleted_ms < epochAtMs` 的未同步墓碑（旧待删队列作废）；
  /// - 当前仍被引用的键取消墓碑；
  /// - 按当前引用补 `pending` 状态、把崩溃遗留的 `uploading` 归位；
  /// - 索引里有、当前不引用的照片**不生成墓碑**（只提示，见文件头注释）；
  /// - `suppress_deletes = true`：本轮只上传，不删除。
  Future<PhotoSyncIndex> rebase({
    required int epoch,
    required int epochAtMs,
    required Iterable<String> referencedKeys,
    required String generation,
  }) async {
    final index = await loadIndex(fallbackEpoch: epoch, generation: generation);
    final referenced = <String>{};
    for (final raw in referencedKeys) {
      final key = normalizePhotoKey(raw);
      if (key != null) referenced.add(key);
    }
    index.tombstones.removeWhere(
      (tombstone) => !tombstone.synced && tombstone.deletedMs < epochAtMs,
    );
    index.tombstones.removeWhere(
      (tombstone) => referenced.contains(tombstone.key),
    );
    // 索引丢失时 lastOpId 也会丢；旧 lineage 的操作日志同样要作废，
    // 否则 rebase 后第一次消费会把刚丢掉的旧墓碑重新加回来。
    final ops = await readDeleteOps();
    var lastOldOp = -1;
    for (var i = 0; i < ops.length; i++) {
      if (ops[i].deletedMs < epochAtMs) lastOldOp = i;
    }
    if (lastOldOp >= 0) {
      final consumedAt = ops.indexWhere((op) => op.opId == index.lastOpId);
      if (consumedAt < lastOldOp) {
        index.lastOpId = ops[lastOldOp].opId;
      }
    }
    for (final key in referenced) {
      final entry = index.photos[key];
      if (entry == null) {
        index.photos[key] = PhotoIndexEntry(state: photoStatePending);
      } else if (entry.state == photoStateUploading) {
        entry.state = photoStatePending;
      }
    }
    index.dbEpoch = epoch;
    index.generation = generation;
    index.suppressDeletes = true;
    await saveIndex(index);
    return index;
  }

  Future<PhotoSyncIndex?> _tryRead(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      if (map['format'] != photoSyncIndexFormat) return null;
      return PhotoSyncIndex.fromJson(map);
    } catch (_) {
      return null;
    }
  }
}

String _string(Object? value, [String fallback = '']) {
  if (value is String) return value;
  if (value == null) return fallback;
  return '$value';
}

int _int(Object? value, [int fallback = 0]) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}

String _randomHex(int bytes) {
  final random = Random.secure();
  return List<int>.generate(
    bytes,
    (_) => random.nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
