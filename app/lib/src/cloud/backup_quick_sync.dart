// 快速同步（B3b，默认关）：只比较云端快照 ID（文件名 + ETag/SHA-256）与
// 本机递增写库序号 `backup_db_dirty_seq`，不以跨设备时钟差做决策。
library;

import 'dart:convert';

import '../backup_settings.dart';
import '../rust/api.dart';
import 'photo_sync.dart' show CloudFile;

/// 上次自动备份尝试时间（毫秒，成功/失败都写，5 分钟防抖用）。
const String kBackupLastAttemptMsKey = 'backup_last_attempt_ms';

/// 上次成功同步到云端的快照 ID（JSON：文件名 + etag/sha256 + dirty_seq）。
const String kBackupLastSyncedIdKey = 'backup_last_synced_id';

/// 阿里云盘快速同步游标标识。
const String kBackupSyncTargetAlipan = 'alipan';

/// WebDAV 快速同步游标标识。
const String kBackupSyncTargetWebDav = 'webdav';

/// 写库递增序号（Rust 写门在每次实际写账本后递增）。
const String kBackupDbDirtySeqKey = 'backup_db_dirty_seq';

/// 上次 WebDAV 自动上传失败时间（毫秒；15 分钟退避用，Excluded 前缀）。
const String kBackupLastWebDavFailMsKey = 'backup_last_webdav_fail_ms';

/// WebDAV 自动上传失败后的退避窗口。
const int kBackupWebDavRetryBackoffMs = 15 * 60 * 1000;

/// 云端快照 ID。
class BackupSyncedId {
  /// 创建。
  const BackupSyncedId({
    required this.name,
    this.etag = '',
    this.sha256 = '',
    this.dirtySeq = 0,
  });

  /// 云端文件名。
  final String name;

  /// 服务端 ETag。
  final String etag;

  /// 文件内容 SHA-256。
  final String sha256;

  /// 成功同步时本机写库序号。
  final int dirtySeq;

  /// 是否有任一强 ID（ETag/SHA-256）。
  bool get hasDigest => etag.trim().isNotEmpty || sha256.trim().isNotEmpty;

  /// 序列化。
  String encode() => jsonEncode(<String, dynamic>{
    'name': name,
    if (etag.isNotEmpty) 'etag': etag,
    if (sha256.isNotEmpty) 'sha256': sha256,
    'dirty_seq': dirtySeq,
  });

  /// 解析；空/非法返回 null。
  static BackupSyncedId? decode(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final name = (decoded['name'] ?? '').toString();
      if (name.isEmpty) return null;
      return BackupSyncedId(
        name: name,
        etag: (decoded['etag'] ?? '').toString(),
        sha256: (decoded['sha256'] ?? '').toString(),
        dirtySeq: int.tryParse('${decoded['dirty_seq'] ?? 0}') ?? 0,
      );
    } on FormatException {
      return null;
    }
  }

  /// 同快照判定：文件名一致，且可比较的 ETag/SHA-256 均一致；任一侧只有
  /// 弱/缺失摘要时不能证明是同一内容，按变化处理，交给用户二选一。
  bool sameSnapshot(BackupSyncedId other) {
    if (name != other.name) return false;
    if (etag.trim().isNotEmpty != other.etag.trim().isNotEmpty) return false;
    if (sha256.trim().isNotEmpty != other.sha256.trim().isNotEmpty) {
      return false;
    }
    if (etag.trim().isNotEmpty && etag != other.etag) return false;
    if (sha256.trim().isNotEmpty && sha256 != other.sha256) return false;
    return true;
  }
}

/// 快速同步决策。
enum QuickSyncAction {
  /// 云端与本机一致。
  upToDate,

  /// 云端未变且本机有新的写库序号：自动上传本地快照。
  uploadLocal,

  /// 云端 ID 变化：需要用户二选一（恢复云端 / 保留本机覆盖）。
  needsUserChoice,
}

/// 一次快速同步检查结果。
class QuickSyncResult {
  /// 创建。
  const QuickSyncResult({
    required this.action,
    required this.dirtySeq,
    this.remote,
    this.lastSynced,
  });

  /// 决策动作。
  final QuickSyncAction action;

  /// 当前本机写库序号。
  final int dirtySeq;

  /// 云端最新快照 ID。
  final BackupSyncedId? remote;

  /// 上次成功同步的快照 ID。
  final BackupSyncedId? lastSynced;

  /// 是否需 UI 弹出二选一（恢复云端 / 保留本机覆盖）。
  bool get needsUserChoice => action == QuickSyncAction.needsUserChoice;

  /// 是否应自动上传本机快照。
  bool get shouldUploadLocal => action == QuickSyncAction.uploadLocal;
}

/// 快速同步纯逻辑与配置读写。
class BackupQuickSync {
  BackupQuickSync._();

  /// 读取写库递增序号；缺失/非法/读取失败按 0。
  static Future<int> readDirtySeq() async {
    try {
      return int.tryParse(
            (await getConfig(key: kBackupDbDirtySeqKey)).trim(),
          ) ??
          0;
    } catch (_) {
      return 0;
    }
  }

  /// 读取指定云目标的上次同步 ID。
  ///
  /// 旧版本只写单个快照对象；兼容读把该对象作为未分目标前的游标。
  static Future<BackupSyncedId?> loadLastSyncedId({
    String target = kBackupSyncTargetAlipan,
  }) async {
    try {
      return _decodeForTarget(
        await getConfig(key: kBackupLastSyncedIdKey),
        target,
      );
    } catch (_) {
      return null;
    }
  }

  /// 上传成功后按目标记录云端快照 ID + 打包前的写库序号。
  static Future<void> recordUploaded({
    String target = kBackupSyncTargetAlipan,
    required String name,
    String etag = '',
    String sha256 = '',
    int? dirtySeq,
  }) async {
    final seq = dirtySeq ?? await readDirtySeq();
    final normalized = _normalizeTarget(target);
    final cursors = <String, dynamic>{};
    try {
      final decoded = jsonDecode(await getConfig(key: kBackupLastSyncedIdKey));
      if (decoded is Map && !decoded.containsKey('name')) {
        for (final entry in decoded.entries) {
          cursors[entry.key.toString()] = entry.value;
        }
      }
    } catch (_) {
      // 旧单对象/损坏值在首次写入时升级为目标映射。
    }
    cursors[normalized] = <String, dynamic>{
      'name': name,
      if (etag.isNotEmpty) 'etag': etag,
      if (sha256.isNotEmpty) 'sha256': sha256,
      'dirty_seq': seq,
    };
    await setConfig(key: kBackupLastSyncedIdKey, value: jsonEncode(cursors));
  }

  /// 云端恢复提交成功后按目标回写远端快照 ID 与恢复后的当前写库序号，
  /// 避免下一次快速同步把刚恢复的同一云端快照再次判为冲突。
  static Future<void> recordRestoredRemote({
    String target = kBackupSyncTargetAlipan,
    required BackupSyncedId remote,
    int? dirtySeq,
  }) async {
    await recordUploaded(
      target: target,
      name: remote.name,
      etag: remote.etag,
      sha256: remote.sha256,
      dirtySeq: dirtySeq,
    );
  }

  static String _normalizeTarget(String target) =>
      target == kBackupSyncTargetWebDav
      ? kBackupSyncTargetWebDav
      : kBackupSyncTargetAlipan;

  static BackupSyncedId? _decodeForTarget(String raw, String target) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      if (decoded.containsKey('name')) return BackupSyncedId.decode(text);
      final entry = decoded[_normalizeTarget(target)];
      if (entry == null) return null;
      if (entry is String) return BackupSyncedId.decode(entry);
      if (entry is Map) return BackupSyncedId.decode(jsonEncode(entry));
      return null;
    } on FormatException {
      return null;
    }
  }

  /// 从云端文件列表选最新快照（按文件名内嵌 UTC 时间戳，同秒按冲突序号；
  /// 不比较本机/服务端当前时钟）。
  static BackupSyncedId? latestRemote({
    required List<CloudFile> files,
    Map<String, String> metaSha256ByName = const <String, String>{},
  }) {
    final candidates = files
        .where((f) => f.name.toLowerCase().endsWith('.rstar'))
        .toList();
    if (candidates.isEmpty) return null;
    candidates.sort(
      (a, b) => compareRstarBackupNamesNewestFirst(a.name, b.name),
    );
    final latest = candidates.first;
    return BackupSyncedId(
      name: latest.name,
      etag: latest.etag,
      sha256: metaSha256ByName[latest.name] ?? '',
    );
  }

  /// 纯决策：云端为空时看本机是否有递增写库序号；云端 ID 变化返回二选一；
  /// 云端未变且 `dirtySeq` 大于上次同步序号则自动上传；其余 up-to-date。
  ///
  /// [nowMs] 仅保留给调用方观测，故意不参与判定，避免跨设备时钟漂移影响。
  static QuickSyncResult evaluate({
    required List<CloudFile> remoteFiles,
    required BackupSyncedId? lastSynced,
    required int dirtySeq,
    int nowMs = 0,
    Map<String, String> metaSha256ByName = const <String, String>{},
  }) {
    final remote = latestRemote(
      files: remoteFiles,
      metaSha256ByName: metaSha256ByName,
    );
    if (remote == null) {
      final syncedSeq = lastSynced?.dirtySeq ?? 0;
      return QuickSyncResult(
        action: dirtySeq > syncedSeq
            ? QuickSyncAction.uploadLocal
            : QuickSyncAction.upToDate,
        dirtySeq: dirtySeq,
        lastSynced: lastSynced,
      );
    }
    if (lastSynced == null) {
      return QuickSyncResult(
        action: QuickSyncAction.needsUserChoice,
        dirtySeq: dirtySeq,
        remote: remote,
      );
    }
    if (!remote.sameSnapshot(lastSynced)) {
      return QuickSyncResult(
        action: QuickSyncAction.needsUserChoice,
        dirtySeq: dirtySeq,
        remote: remote,
        lastSynced: lastSynced,
      );
    }
    return QuickSyncResult(
      action: dirtySeq > lastSynced.dirtySeq
          ? QuickSyncAction.uploadLocal
          : QuickSyncAction.upToDate,
      dirtySeq: dirtySeq,
      remote: remote,
      lastSynced: lastSynced,
    );
  }

  /// 解析 v5 `<base>.meta.json` 中的 `sha256` 字段（兼容 `checksum` 键）。
  static String parseMetaSha256(String? metaText) {
    if (metaText == null || metaText.trim().isEmpty) return '';
    try {
      final decoded = jsonDecode(metaText);
      if (decoded is! Map) return '';
      return (decoded['sha256'] ?? decoded['checksum'] ?? '').toString();
    } on FormatException {
      return '';
    }
  }
}
