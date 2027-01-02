// 备份记录统一模型：本地 `.rstar` / 本地 `.db` / 云端 `.rstar` / 云端 `.db`。
//
// 页面只消费这一份排序结果，避免「本地按 mtime、云端按服务器字符串」两套口径。
// 时间优先解析文件名里的 UTC 时间戳（Rust 生成 `rstar-YYYYMMDD-HHmmss` /
// `rstar-backup-...`），失败回退文件 mtime / 服务器 `created_at`。
library;

import '../backup_service.dart';
import '../backup_settings.dart';
import '../rust/api.dart';
import 'alipan.dart';
import 'photo_sync.dart' show CloudFile;

/// 记录来源。
enum BackupRecordSource {
  /// 本机 `.rstar` 备份包。
  localRstar,

  /// 本机 `.db` 快照（含旧目录）。
  localDb,

  /// 云端 `.rstar` 备份包。
  cloudRstar,

  /// 云端 `.db` 快照（含旧目录）。
  cloudDb,

  /// WebDAV `.rstar` 备份包。
  webdavRstar,

  /// WebDAV `.db` 快照。
  webdavDb,
}

/// 一条统一备份记录。
class BackupRecord {
  /// 创建。
  const BackupRecord({
    required this.source,
    required this.name,
    required this.createdMs,
    required this.sizeBytes,
    required this.legacy,
    this.encrypted,
    this.detailCount,
    this.valid = true,
    this.path = '',
    this.fileId = '',
    this.hasMeta = false,
    this.isLocked = false,
    this.etag = '',
  });

  /// 来源。
  final BackupRecordSource source;

  /// 文件名（确认弹窗/另存使用）。
  final String name;

  /// 解析出的创建时间（毫秒 UTC；0 = 未知）。
  final int createdMs;

  /// 字节数。
  final int sizeBytes;

  /// 是否旧品牌目录（只读，不提供删除）。
  final bool legacy;

  /// 是否加密（仅本机 `.rstar` 可低成本探测；null = 未知）。
  final bool? encrypted;

  /// 未删明细数（本地 `.db` 有；云端已知 meta 时才有）。
  final int? detailCount;

  /// 是否可恢复（本地 `.db` 的轻量校验结果；云端文件默认 true）。
  final bool valid;

  /// 本机绝对路径（云端为空）。
  final String path;

  /// 云端 file_id（本机为空）。
  final String fileId;

  /// 云端 `.db` 是否有 meta（决定配对恢复能力；未探测 = false）。
  final bool hasMeta;

  /// 是否存在跨端锁定 sidecar。
  final bool isLocked;

  /// 云端 ETag（WebDAV；阿里云盘为空）。
  final String etag;

  /// 是否云端记录。
  bool get isCloud =>
      source == BackupRecordSource.cloudRstar ||
      source == BackupRecordSource.cloudDb ||
      source == BackupRecordSource.webdavRstar ||
      source == BackupRecordSource.webdavDb;

  /// 是否 WebDAV 记录。
  bool get isWebDav =>
      source == BackupRecordSource.webdavRstar ||
      source == BackupRecordSource.webdavDb;

  /// 是否阿里云盘记录。
  bool get isAlipan =>
      source == BackupRecordSource.cloudRstar ||
      source == BackupRecordSource.cloudDb;

  /// 是否 `.rstar` 包。
  bool get isRstar =>
      source == BackupRecordSource.localRstar ||
      source == BackupRecordSource.cloudRstar ||
      source == BackupRecordSource.webdavRstar;

  /// 是否 `.db` 快照。
  bool get isDb => !isRstar;

  /// 是否可删除（旧目录只读）。
  bool get deletable => !legacy;

  /// 复制并覆盖展示态字段（锁状态重算用）。
  BackupRecord copyWith({bool? isLocked}) => BackupRecord(
    source: source,
    name: name,
    createdMs: createdMs,
    sizeBytes: sizeBytes,
    legacy: legacy,
    encrypted: encrypted,
    detailCount: detailCount,
    valid: valid,
    path: path,
    fileId: fileId,
    hasMeta: hasMeta,
    isLocked: isLocked ?? this.isLocked,
    etag: etag,
  );
}

/// 解析文件名里的 `YYYYMMDD-HHmmss`（按 UTC），无/非法返回 null。
int? parseBackupNameMs(String name) {
  // 先按 B3b 规范名解析，避免设备名/install 段里恰好出现日期样式时
  // 被首个正则匹配误当时间戳；旧 `rstar-...` 名再走通用回退。
  final modern = parseBackupFileNameMs(name);
  if (modern != null) return modern;
  final match = RegExp(r'(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})')
      .firstMatch(name);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  final month = int.tryParse(match.group(2)!);
  final day = int.tryParse(match.group(3)!);
  final hour = int.tryParse(match.group(4)!);
  final minute = int.tryParse(match.group(5)!);
  final second = int.tryParse(match.group(6)!);
  if (year == null || month == null || day == null) return null;
  if (hour == null || minute == null || second == null) return null;
  final parsed = DateTime.utc(year, month, day, hour, minute, second);
  if (parsed.year != year ||
      parsed.month != month ||
      parsed.day != day ||
      parsed.hour != hour ||
      parsed.minute != minute ||
      parsed.second != second) {
    return null;
  }
  return parsed.millisecondsSinceEpoch;
}

/// 云端 `created_at`（RFC3339 或 `yyyy-MM-dd HH:mm[:ss]`）→ 毫秒；失败 0。
int parseCloudCreatedMs(String createdAt) {
  final text = createdAt.trim();
  if (text.isEmpty) return 0;
  final normalized = text.contains('T') ? text : text.replaceFirst(' ', 'T');
  return DateTime.tryParse(normalized)?.millisecondsSinceEpoch ?? 0;
}

/// 组装本地 + 云端记录，按解析时间倒序（同时间按名称倒序）。
List<BackupRecord> buildBackupRecords({
  required List<RstarFileInfo> localBundles,
  required List<BackupFileDto> localDbs,
  required List<AlipanFile> cloudFiles,
  List<CloudFile> webdavFiles = const <CloudFile>[],
  Set<String> lockedNames = const <String>{},
}) {
  bool isLocked(String name) {
    if (lockedNames.contains(name)) return true;
    final lower = name.toLowerCase();
    if (lower.endsWith('.rstar')) {
      return lockedNames.contains(name.substring(0, name.length - 6));
    }
    if (lower.endsWith('.db')) {
      return lockedNames.contains(name.substring(0, name.length - 3));
    }
    return false;
  }

  final records = <BackupRecord>[];
  for (final bundle in localBundles) {
    records.add(
      BackupRecord(
        source: BackupRecordSource.localRstar,
        name: bundle.name,
        createdMs: parseBackupNameMs(bundle.name) ?? bundle.createdMs,
        sizeBytes: bundle.sizeBytes,
        legacy: false,
        encrypted: bundle.encrypted,
        path: bundle.path,
        isLocked: isLocked(bundle.name),
      ),
    );
  }
  for (final db in localDbs) {
    records.add(
      BackupRecord(
        source: BackupRecordSource.localDb,
        name: db.name,
        createdMs: parseBackupNameMs(db.name) ?? db.createdMs,
        sizeBytes: db.sizeBytes,
        legacy: db.legacy,
        detailCount: db.detailCount.toInt(),
        valid: db.valid,
        path: db.path,
        isLocked: isLocked(db.name),
      ),
    );
  }
  for (final file in cloudFiles) {
    final lower = file.name.toLowerCase();
    if (!lower.endsWith('.db') && !lower.endsWith('.rstar')) continue;
    records.add(
      BackupRecord(
        source: lower.endsWith('.rstar')
            ? BackupRecordSource.cloudRstar
            : BackupRecordSource.cloudDb,
        name: file.name,
        createdMs:
            parseBackupNameMs(file.name) ?? parseCloudCreatedMs(file.createdAt),
        sizeBytes: file.size,
        legacy: false,
        fileId: file.fileId,
        isLocked: isLocked(file.name),
      ),
    );
  }
  for (final file in webdavFiles) {
    final lower = file.name.toLowerCase();
    if (!lower.endsWith('.db') && !lower.endsWith('.rstar')) continue;
    records.add(
      BackupRecord(
        source: lower.endsWith('.rstar')
            ? BackupRecordSource.webdavRstar
            : BackupRecordSource.webdavDb,
        name: file.name,
        createdMs:
            parseBackupNameMs(file.name) ?? parseCloudCreatedMs(file.createdAt),
        sizeBytes: file.size,
        legacy: false,
        fileId: file.fileId,
        isLocked: isLocked(file.name),
        path: file.fileId,
        etag: file.etag,
      ),
    );
  }
  records.sort((a, b) {
    final byTime = b.createdMs.compareTo(a.createdMs);
    if (byTime != 0) return byTime;
    final pa = parseRstarBackupName(a.name);
    final pb = parseRstarBackupName(b.name);
    if (pa != null && pb != null) {
      final byCollision = pb.collisionIndex.compareTo(pa.collisionIndex);
      if (byCollision != 0) return byCollision;
    }
    return b.name.compareTo(a.name);
  });
  return records;
}
