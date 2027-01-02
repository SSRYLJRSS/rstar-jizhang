// 自动备份保留策略（B3b）：每目标独立，只从新命名的自动池清理；
// 手动、跨端锁定与存量旧文件（旧 rstar-backup-*.rstar / .db）永不自动删除。
library;

import 'dart:convert';
import 'dart:io';

import '../backup_settings.dart';
import 'alipan.dart';
import 'webdav_backend.dart';

/// v5 meta 目录名（阿里云盘/WebDAV 都为 `v5/meta/`）。
const String kRetentionMetaFolderName = 'meta';

/// 跨端锁定 sidecar 后缀。
const String kRetentionLockSuffix = '.lock';

/// v5 `<base>.meta.json` 后缀。
const String kRetentionMetaSuffix = '.meta.json';

/// 最低可用版本文件名。
const String kBackupMinAppVersionFileName = 'min-app-version.json';

/// 一条参与保留判定（或仅用于展示保护状态）的备份记录。
class RetentionEntry {
  /// 创建。
  const RetentionEntry({
    required this.name,
    required this.isAuto,
    required this.isLocked,
    required this.isLegacy,
    this.sizeBytes = 0,
    this.createdAt = '',
    this.reference = '',
    this.etag = '',
  });

  /// 文件名（含 `.rstar` / `.db`）。
  final String name;

  /// 是否新命名的自动备份（`-auto`）。
  final bool isAuto;

  /// 是否存在跨端锁定 sidecar。
  final bool isLocked;

  /// 是否存量旧文件（无 auto/manual 标记或旧根目录文件）。
  final bool isLegacy;

  /// 字节数（展示）。
  final int sizeBytes;

  /// 服务端创建时间原文。
  final String createdAt;

  /// 后端引用（本机路径 / 云 file_id / WebDAV 相对路径）。
  final String reference;

  /// 服务端 ETag（WebDAV）。
  final String etag;

  /// 去掉 `.rstar`/`.db` 的基名（sidecar 名锚点）。
  String get baseName {
    final lower = name.toLowerCase();
    if (lower.endsWith('.rstar')) return name.substring(0, name.length - 6);
    if (lower.endsWith('.db')) return name.substring(0, name.length - 3);
    return name;
  }

  /// 是否属于可自动清理候选池：自动且未锁定且非存量。
  bool get eligibleForCleanup => isAuto && !isLocked && !isLegacy;
}

/// 保留清理计划（纯结果，不触发 IO）。
class RetentionPlan {
  /// 创建。
  const RetentionPlan({
    required this.autoPool,
    required this.keep,
    required this.delete,
  });

  /// 清理候选池（已按时间戳/完整名倒序）。
  final List<RetentionEntry> autoPool;

  /// 保留记录（含手动/锁定/存量与自动池内保留项）。
  final List<RetentionEntry> keep;

  /// 将自动清理的记录（只会来自自动池）。
  final List<RetentionEntry> delete;

  /// 删除文件名集合。
  Set<String> get deleteNames => delete.map((e) => e.name).toSet();
}

/// 一次目标清理的执行结果。
class RetentionSweepResult {
  /// 创建。
  const RetentionSweepResult({
    required this.targetId,
    required this.plan,
    required this.deleted,
  });

  /// 目标标识。
  final String targetId;

  /// 清理计划。
  final RetentionPlan plan;

  /// 已执行删除的文件名。
  final List<String> deleted;
}

int? _entryTimestampMs(RetentionEntry entry) {
  final parsed = parseRstarBackupName(entry.name);
  if (parsed != null) return parseRstarBackupStampMs(parsed.stamp);
  return parseBackupFileNameMs(entry.name);
}

int _compareNewestFirst(RetentionEntry a, RetentionEntry b) {
  final pa = parseRstarBackupName(a.name);
  final pb = parseRstarBackupName(b.name);
  if (pa != null && pb != null) {
    final byStamp = pb.stamp.compareTo(pa.stamp);
    if (byStamp != 0) return byStamp;
    return b.name.compareTo(a.name);
  }
  final ta = _entryTimestampMs(a) ?? 0;
  final tb = _entryTimestampMs(b) ?? 0;
  final byTime = tb.compareTo(ta);
  if (byTime != 0) return byTime;
  return b.name.compareTo(a.name);
}

/// 从 [entries] 计算保留/删除集合。
///
/// 只有 `isAuto && !isLocked && !isLegacy` 进入自动池 `A`：
/// - 按份数 `N`：保留 `A[:N]`；
/// - 按天数 `D`：保留 `{x in A | nowMs - ts <= D}` 再并入 `A[:3]`（保底 3 份
///   仅计自动池，不拿手动/锁定/存量充数）。
RetentionPlan planBackupRetention({
  required List<RetentionEntry> entries,
  required BackupRetentionMode mode,
  required int count,
  required int days,
  required int nowMs,
}) {
  final autoPool = entries.where((e) => e.eligibleForCleanup).toList()
    ..sort(_compareNewestFirst);
  final keepNames = <String>{};
  if (mode == BackupRetentionMode.count) {
    final n = count > 0 ? count : kBackupRetentionDefaultCount;
    for (final entry in autoPool.take(n)) {
      keepNames.add(entry.name);
    }
  } else {
    final d = days > 0 ? days : kBackupRetentionDefaultDays;
    final windowMs = d * 24 * 3600 * 1000;
    for (final entry in autoPool) {
      final ts = _entryTimestampMs(entry);
      if (ts != null && nowMs - ts <= windowMs) {
        keepNames.add(entry.name);
      }
    }
    // 保底 3 份只从自动池补齐，手动/锁定/存量不占名额也不被顶替。
    for (final entry in autoPool.take(kBackupRetentionFloorCount)) {
      keepNames.add(entry.name);
    }
  }
  final delete = <RetentionEntry>[];
  final keep = <RetentionEntry>[];
  for (final entry in entries) {
    if (entry.eligibleForCleanup && !keepNames.contains(entry.name)) {
      delete.add(entry);
    } else {
      keep.add(entry);
    }
  }
  delete.sort(_compareNewestFirst);
  keep.sort(_compareNewestFirst);
  return RetentionPlan(autoPool: autoPool, keep: keep, delete: delete);
}

/// 每个备份目标的清理接口。
abstract class RetentionTarget {
  /// 稳定目标标识（`local` / `alipan` / `webdav`）。
  String get targetId;

  /// 列出参与保留判定的全部记录（含存量保护项）。
  Future<List<RetentionEntry>> listEntries();

  /// 删除一条备份并同步清理其 sidecar（lock/meta）。
  Future<void> deleteEntry(RetentionEntry entry);

  /// 写入/删除跨端锁定 sidecar。
  Future<void> setLocked(RetentionEntry entry, bool locked);

  /// 确保 `v5/meta/min-app-version.json` 存在（已有则不覆盖）。
  Future<void> writeMinAppVersionIfAbsent(String appVersion);
}

/// 统一保留清理器。
class RetentionEngine {
  RetentionEngine._();

  /// 读取设置中的策略并清理 [target]。
  static Future<RetentionSweepResult> sweep({
    required RetentionTarget target,
    required BackupSettings settings,
    required int nowMs,
    List<RetentionEntry>? entries,
  }) async {
    final list = entries ?? await target.listEntries();
    final plan = planBackupRetention(
      entries: list,
      mode: settings.retentionMode,
      count: settings.retentionCount,
      days: settings.retentionDays,
      nowMs: nowMs,
    );
    final deleted = <String>[];
    for (final entry in plan.delete) {
      await target.deleteEntry(entry);
      deleted.add(entry.name);
    }
    return RetentionSweepResult(
      targetId: target.targetId,
      plan: plan,
      deleted: deleted,
    );
  }

  /// 直接按显式策略清理（供旧 `prune(keep)` 兼容入口）。
  static Future<RetentionSweepResult> sweepWithPolicy({
    required RetentionTarget target,
    required BackupRetentionMode mode,
    int count = kBackupRetentionDefaultCount,
    int days = kBackupRetentionDefaultDays,
    required int nowMs,
  }) {
    return sweep(
      target: target,
      settings: BackupSettings(
        retentionMode: mode,
        retentionCount: count,
        retentionDays: days,
      ),
      nowMs: nowMs,
    );
  }
}

Set<String> _lockBasesFromNames(Iterable<String> names) {
  final out = <String>{};
  for (final name in names) {
    if (name.endsWith(kRetentionLockSuffix)) {
      out.add(name.substring(0, name.length - kRetentionLockSuffix.length));
    }
  }
  return out;
}

String _lockNameFor(RetentionEntry entry) =>
    '${entry.baseName}$kRetentionLockSuffix';

String _metaNameFor(RetentionEntry entry) =>
    '${entry.baseName}$kRetentionMetaSuffix';

String _lockContent(int nowMs) =>
    jsonEncode(<String, dynamic>{'locked': true, 'at_ms': nowMs});

String _minAppVersionContent(String appVersion) =>
    jsonEncode(<String, dynamic>{'min_app_version': appVersion});

/// 本机备份目录目标（只清理 `.rstar`；旧 `.db` 列入保护项，永不自动删）。
class LocalRetentionTarget implements RetentionTarget {
  /// 创建。
  const LocalRetentionTarget(this.dir, {this.clock});

  /// 备份目录绝对路径。
  final String dir;

  /// 测试注入时钟（写入 lock 内容用）。
  final int Function()? clock;

  @override
  String get targetId => 'local';

  @override
  Future<List<RetentionEntry>> listEntries() async {
    final directory = Directory(dir);
    if (!await directory.exists()) return const <RetentionEntry>[];
    final metaDir = Directory(
      '$dir${Platform.pathSeparator}$kRetentionMetaFolderName',
    );
    final lockBases = <String>{};
    if (await metaDir.exists()) {
      await for (final item in metaDir.list(followLinks: false)) {
        if (item is! File) continue;
        final name = item.uri.pathSegments.last;
        if (name.endsWith(kRetentionLockSuffix)) {
          lockBases.add(
            name.substring(0, name.length - kRetentionLockSuffix.length),
          );
        }
      }
    }
    final out = <RetentionEntry>[];
    await for (final item in directory.list(followLinks: false)) {
      if (item is! File) continue;
      final name = item.uri.pathSegments.last;
      final lower = name.toLowerCase();
      if (!lower.endsWith('.rstar') && !lower.endsWith('.db')) continue;
      final stat = await item.stat();
      final parsed = parseRstarBackupName(name);
      final base = lower.endsWith('.rstar')
          ? name.substring(0, name.length - 6)
          : name.substring(0, name.length - 3);
      out.add(
        RetentionEntry(
          name: name,
          isAuto: parsed?.auto ?? false,
          isLocked: lockBases.contains(base),
          isLegacy: parsed == null,
          sizeBytes: stat.size,
          createdAt: '${stat.modified.millisecondsSinceEpoch}',
          reference: item.path,
        ),
      );
    }
    return out;
  }

  @override
  Future<void> deleteEntry(RetentionEntry entry) async {
    if (entry.isLegacy || entry.isLocked || !entry.isAuto) {
      throw StateError('拒绝自动删除受保护备份：${entry.name}');
    }
    final file = File(entry.reference);
    if (await file.exists()) await file.delete();
    final metaDir = '$dir${Platform.pathSeparator}$kRetentionMetaFolderName';
    for (final suffix in const <String>['.lock', '.meta.json']) {
      final sidecar = File(
        '$metaDir${Platform.pathSeparator}${entry.baseName}$suffix',
      );
      if (await sidecar.exists()) await sidecar.delete();
    }
  }

  @override
  Future<void> setLocked(RetentionEntry entry, bool locked) async {
    final metaDir = Directory(
      '$dir${Platform.pathSeparator}$kRetentionMetaFolderName',
    );
    if (!await metaDir.exists()) await metaDir.create(recursive: true);
    final file = File(
      '${metaDir.path}${Platform.pathSeparator}${_lockNameFor(entry)}',
    );
    if (locked) {
      await file.writeAsString(
        _lockContent((clock ?? () => DateTime.now().millisecondsSinceEpoch)()),
        flush: true,
      );
    } else if (await file.exists()) {
      await file.delete();
    }
  }

  @override
  Future<void> writeMinAppVersionIfAbsent(String appVersion) async {
    final metaDir = Directory(
      '$dir${Platform.pathSeparator}$kRetentionMetaFolderName',
    );
    if (!await metaDir.exists()) await metaDir.create(recursive: true);
    final file = File(
      '${metaDir.path}${Platform.pathSeparator}$kBackupMinAppVersionFileName',
    );
    if (!await file.exists()) {
      await file.writeAsString(_minAppVersionContent(appVersion), flush: true);
    }
  }
}

/// 阿里云盘目标：只自动清理 `v5/` 自动池；旧根目录 `.db`/`.rstar` 仅作存量保护。
class AlipanRetentionTarget implements RetentionTarget {
  /// 创建。
  const AlipanRetentionTarget({
    this.transport,
    this.token,
    this.drive,
    this.clock,
  });

  /// 测试注入传输层。
  final AlipanTransport? transport;
  final String? token;
  final String? drive;
  final int Function()? clock;

  @override
  String get targetId => 'alipan';

  @override
  Future<List<RetentionEntry>> listEntries() async {
    final root = await AlipanClient.listFiles(transport: transport);
    final v5 = await AlipanClient.listV5Files(
      transport: transport,
      token: token,
      drive: drive,
    );
    final meta = await AlipanClient.listV5MetaFiles(
      transport: transport,
      token: token,
      drive: drive,
    );
    final lockBases = _lockBasesFromNames(meta.map((f) => f.name));
    final out = <RetentionEntry>[];
    for (final file in root) {
      final lower = file.name.toLowerCase();
      if (!lower.endsWith('.db') && !lower.endsWith('.rstar')) continue;
      out.add(
        RetentionEntry(
          name: file.name,
          isAuto: false,
          isLocked: lockBases.contains(
            lower.endsWith('.rstar')
                ? file.name.substring(0, file.name.length - 6)
                : file.name.substring(0, file.name.length - 3),
          ),
          isLegacy: true,
          sizeBytes: file.size,
          createdAt: file.createdAt,
          reference: file.fileId,
        ),
      );
    }
    for (final file in v5) {
      if (!file.name.toLowerCase().endsWith('.rstar')) continue;
      final parsed = parseRstarBackupName(file.name);
      final base = file.name.substring(0, file.name.length - 6);
      out.add(
        RetentionEntry(
          name: file.name,
          isAuto: parsed?.auto ?? false,
          isLocked: lockBases.contains(base),
          isLegacy: parsed == null,
          sizeBytes: file.size,
          createdAt: file.createdAt,
          reference: file.fileId,
        ),
      );
    }
    return out;
  }

  @override
  Future<void> deleteEntry(RetentionEntry entry) async {
    if (entry.isLegacy || entry.isLocked || !entry.isAuto) {
      throw StateError('拒绝自动删除受保护云端备份：${entry.name}');
    }
    await AlipanClient.delete(
      entry.reference,
      transport: transport,
      token: token,
      drive: drive,
    );
    for (final name in <String>[_lockNameFor(entry), _metaNameFor(entry)]) {
      try {
        await AlipanClient.deleteV5MetaFile(
          name,
          transport: transport,
          token: token,
          drive: drive,
        );
      } catch (_) {
        // sidecar 清理失败不阻断主文件删除结果。
      }
    }
  }

  @override
  Future<void> setLocked(RetentionEntry entry, bool locked) async {
    if (locked) {
      await AlipanClient.writeV5MetaText(
        name: _lockNameFor(entry),
        content: _lockContent(
          (clock ?? () => DateTime.now().millisecondsSinceEpoch)(),
        ),
        transport: transport,
        token: token,
        drive: drive,
      );
    } else {
      await AlipanClient.deleteV5MetaFile(
        _lockNameFor(entry),
        transport: transport,
        token: token,
        drive: drive,
      );
    }
  }

  @override
  Future<void> writeMinAppVersionIfAbsent(String appVersion) async {
    final meta = await AlipanClient.listV5MetaFiles(
      transport: transport,
      token: token,
      drive: drive,
    );
    if (meta.any((f) => f.name == kBackupMinAppVersionFileName)) return;
    await AlipanClient.writeV5MetaText(
      name: kBackupMinAppVersionFileName,
      content: _minAppVersionContent(appVersion),
      transport: transport,
      token: token,
      drive: drive,
    );
  }
}

/// WebDAV 目标：`v5/` 自动池 + 旧根目录存量保护。
class WebDavRetentionTarget implements RetentionTarget {
  /// 创建。
  const WebDavRetentionTarget(this.backend, {this.clock});

  /// WebDAV 后端。
  final WebDavBackend backend;
  final int Function()? clock;

  @override
  String get targetId => 'webdav';

  @override
  Future<List<RetentionEntry>> listEntries() async {
    final root = await _safeList(backend.listBackupFiles);
    final v5 = await _safeList(backend.listV5BackupFiles);
    final meta = await _safeList(backend.listV5MetaFiles);
    final lockBases = _lockBasesFromNames(meta.map((f) => f.name));
    final out = <RetentionEntry>[];
    for (final file in root) {
      out.add(
        RetentionEntry(
          name: file.name,
          isAuto: false,
          isLocked: false,
          isLegacy: true,
          sizeBytes: file.size,
          createdAt: file.createdAt,
          reference: file.fileId,
          etag: file.etag,
        ),
      );
    }
    for (final file in v5) {
      final parsed = parseRstarBackupName(file.name);
      out.add(
        RetentionEntry(
          name: file.name,
          isAuto: parsed?.auto ?? false,
          isLocked: lockBases.contains(
            file.name.endsWith('.rstar')
                ? file.name.substring(0, file.name.length - 6)
                : file.name,
          ),
          isLegacy: parsed == null,
          sizeBytes: file.size,
          createdAt: file.createdAt,
          reference: file.fileId,
          etag: file.etag,
        ),
      );
    }
    return out;
  }

  Future<List<T>> _safeList<T>(Future<List<T>> Function() load) async {
    try {
      return await load();
    } catch (_) {
      return <T>[];
    }
  }

  @override
  Future<void> deleteEntry(RetentionEntry entry) async {
    if (entry.isLegacy || entry.isLocked || !entry.isAuto) {
      throw StateError('拒绝自动删除受保护云端备份：${entry.name}');
    }
    await backend.deleteFile(entry.reference);
    for (final name in <String>[_lockNameFor(entry), _metaNameFor(entry)]) {
      try {
        await backend.deleteV5MetaFile(name);
      } catch (_) {
        // sidecar 缺失/清理失败不阻断主文件删除。
      }
    }
  }

  @override
  Future<void> setLocked(RetentionEntry entry, bool locked) async {
    if (locked) {
      await backend.writeV5MetaText(
        name: _lockNameFor(entry),
        content: _lockContent(
          (clock ?? () => DateTime.now().millisecondsSinceEpoch)(),
        ),
      );
    } else {
      await backend.deleteV5MetaFile(_lockNameFor(entry));
    }
  }

  @override
  Future<void> writeMinAppVersionIfAbsent(String appVersion) async {
    final meta = await _safeList(backend.listV5MetaFiles);
    if (meta.any((f) => f.name == kBackupMinAppVersionFileName)) return;
    await backend.writeV5MetaText(
      name: kBackupMinAppVersionFileName,
      content: _minAppVersionContent(appVersion),
    );
  }
}
