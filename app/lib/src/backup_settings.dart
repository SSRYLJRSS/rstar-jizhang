// 统一备份设置、旧设置迁移、设备身份与备份文件名（B3b）。
//
// 本地与云端共用一套设置；旧本地/阿里云盘键只做兼容读与一次性迁移，不删除。
// 设备身份里的 `install4` 存 `backup_install_id`（Excluded 前缀，不入设置包），
// 只作为本机安装短标识参与文件名与 manifest `install_id`；设备名默认取原生
// `PlatformChannel.deviceLabel()`，允许 `backup_device_name` 覆盖。
library;

import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'platform/channel.dart';
import 'rust/api.dart';

/// 自动备份总开关（本地与云端共用）。
const String kAutoBackupKey = 'auto_backup';

/// 自动备份间隔（小时；可选 6/12/24/72/168）。
const String kAutoBackupIntervalKey = 'auto_backup_interval_hours';

/// 保留策略：按份数还是按天数。
const String kBackupRetentionModeKey = 'backup_retention_mode';

/// 按天保留的天数（可选 7/30/90）。
const String kBackupRetentionDaysKey = 'backup_retention_days';

/// 按份数保留的份数键（沿用旧本地键 `auto_backup_keep`；新设置保存可选
/// 5/10/20/50，旧值的正整数兼容读原样保留）。
const String kAutoBackupKeepKey = 'auto_backup_keep';

/// 仅非计费 Wi-Fi 时自动云备份/照片同步。
const String kBackupWifiOnlyKey = 'backup_wifi_only';

/// 快速同步（默认关）。
const String kBackupQuickSyncKey = 'backup_quick_sync';

/// 备份包含的域（JSON 字符串数组，规范序）。
const String kBackupDomainsKey = 'backup_domains';

/// 本机设备名覆盖（空/缺失时取 `PlatformChannel.deviceLabel()`）。
const String kBackupDeviceNameKey = 'backup_device_name';

/// 每安装 4 位 hex 短标识（Excluded 前缀，不随设置恢复/备份）。
const String kBackupInstallIdKey = 'backup_install_id';

/// 旧阿里云盘自动上传开关（兼容读与一次性迁移来源，不删除）。
const String kLegacyAlipanAutoKey = 'alipan_auto';

/// 旧阿里云盘保留份数（兼容读与一次性迁移来源，不删除）。
const String kLegacyAlipanKeepKey = 'alipan_keep';

/// 旧阿里云盘上传节奏（`instant` / `daily`；兼容读与一次性迁移来源，不删除）。
const String kLegacyAlipanUploadModeKey = 'alipan_upload_mode';

/// 自动备份间隔可选项（小时）。
const List<int> kBackupIntervalHourOptions = <int>[6, 12, 24, 72, 168];

/// 自动备份默认间隔（小时）。
const int kBackupDefaultIntervalHours = 24;

/// 自动备份最小防抖（5 分钟）。
const Duration kBackupMinAutoDebounce = Duration(minutes: 5);

/// 自动备份最小防抖毫秒数。
const int kBackupMinAutoDebounceMs = 5 * 60 * 1000;

/// 按份数保留可选项。
const List<int> kBackupRetentionCountOptions = <int>[5, 10, 20, 50];

/// 按份数保留默认值。
const int kBackupRetentionDefaultCount = 10;

/// 按天数保留可选项。
const List<int> kBackupRetentionDayOptions = <int>[7, 30, 90];

/// 按天数保留默认值。
const int kBackupRetentionDefaultDays = 30;

/// 自动池保底份数（不拿手动/锁定/存量文件充数）。
const int kBackupRetentionFloorCount = 3;

/// 备份域规范顺序（与 v5 manifest `domains` 线值一致）。
const List<String> kBackupDomainOrder = <String>[
  'ledger',
  'settings',
  'rules',
  'photos',
];

/// 保留策略模式。
enum BackupRetentionMode {
  /// 按份数保留（默认 10 份，保底 3 份）。
  count,

  /// 按天数保留（7/30/90 天，保底 3 份）。
  days,
}

/// 备份设置快照。
class BackupSettings {
  /// 创建设置快照；默认值即新装默认策略。
  const BackupSettings({
    this.autoBackup = true,
    this.autoBackupIntervalHours = kBackupDefaultIntervalHours,
    this.retentionMode = BackupRetentionMode.count,
    this.retentionCount = kBackupRetentionDefaultCount,
    this.retentionDays = kBackupRetentionDefaultDays,
    this.wifiOnly = true,
    this.quickSync = false,
    this.domains = kBackupDomainOrder,
  });

  /// 进入 App 自动备份（默认开）。
  final bool autoBackup;

  /// 自动备份间隔（小时，允许值见 [kBackupIntervalHourOptions]）。
  final int autoBackupIntervalHours;

  /// 保留策略模式。
  final BackupRetentionMode retentionMode;

  /// 按份数保留份数（允许值见 [kBackupRetentionCountOptions]）。
  final int retentionCount;

  /// 按天数保留天数（允许值见 [kBackupRetentionDayOptions]）。
  final int retentionDays;

  /// 仅非计费 Wi-Fi 时执行自动云备份/照片同步（默认开）。
  final bool wifiOnly;

  /// 快速同步（默认关）。
  final bool quickSync;

  /// 参与备份的域（规范序子集，非空）。
  final List<String> domains;

  /// 拷贝并覆盖指定字段。
  BackupSettings copyWith({
    bool? autoBackup,
    int? autoBackupIntervalHours,
    BackupRetentionMode? retentionMode,
    int? retentionCount,
    int? retentionDays,
    bool? wifiOnly,
    bool? quickSync,
    List<String>? domains,
  }) {
    return BackupSettings(
      autoBackup: autoBackup ?? this.autoBackup,
      autoBackupIntervalHours:
          autoBackupIntervalHours ?? this.autoBackupIntervalHours,
      retentionMode: retentionMode ?? this.retentionMode,
      retentionCount: retentionCount ?? this.retentionCount,
      retentionDays: retentionDays ?? this.retentionDays,
      wifiOnly: wifiOnly ?? this.wifiOnly,
      quickSync: quickSync ?? this.quickSync,
      domains: domains ?? this.domains,
    );
  }
}

bool _parseBool(String raw, {required bool fallback}) {
  final value = raw.trim().toLowerCase();
  if (value.isEmpty) return fallback;
  if (value == '1' || value == 'true' || value == 'on' || value == 'yes') {
    return true;
  }
  if (value == '0' || value == 'false' || value == 'off' || value == 'no') {
    return false;
  }
  return fallback;
}

/// 归一化自动备份间隔小时数；非法/缺失回落默认 24。
int normalizeBackupIntervalHours(int? raw) {
  if (raw != null && kBackupIntervalHourOptions.contains(raw)) return raw;
  return kBackupDefaultIntervalHours;
}

/// 归一化新设置保存时的按份数保留份数；非法/缺失回落默认 10。
///
/// 旧键兼容读/迁移走 [parseLegacyBackupRetentionCount]，避免旧版合法的 3
/// 被放大成默认 10；新 UI 未修改保留份数时，[BackupSettingsStore.save]
/// 可通过 `preserveLegacyRetentionCount` 按原值写回。
int normalizeBackupRetentionCount(int? raw) {
  if (raw != null && kBackupRetentionCountOptions.contains(raw)) return raw;
  return kBackupRetentionDefaultCount;
}

/// 兼容解析旧保留份数：正整数原样保留（含旧 UI 的 3），其余回落默认 10。
int parseLegacyBackupRetentionCount(int? raw) {
  if (raw != null && raw > 0) return raw;
  return kBackupRetentionDefaultCount;
}

/// 归一化按天数保留天数；非法/缺失回落默认 30。
int normalizeBackupRetentionDays(int? raw) {
  if (raw != null && kBackupRetentionDayOptions.contains(raw)) return raw;
  return kBackupRetentionDefaultDays;
}

/// 归一化保留策略模式；只接受 `count` / `days`，其余回落 `count`。
BackupRetentionMode parseBackupRetentionMode(String raw) {
  return raw.trim().toLowerCase() == 'days'
      ? BackupRetentionMode.days
      : BackupRetentionMode.count;
}

/// 解析 `backup_domains`：JSON 字符串数组优先，兼容逗号分隔；去重并按规范序
/// 输出非空子集，空/非法回落全部四域。
List<String> parseBackupDomains(String raw) {
  final trimmed = raw.trim();
  final picked = <String>{};
  if (trimmed.isNotEmpty) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is String && kBackupDomainOrder.contains(item)) {
            picked.add(item);
          }
        }
      }
    } on FormatException {
      // 回退逗号分隔。
    }
    if (picked.isEmpty) {
      for (final part in trimmed.split(',')) {
        final token = part.trim();
        if (kBackupDomainOrder.contains(token)) picked.add(token);
      }
    }
  }
  if (picked.isEmpty) return List<String>.of(kBackupDomainOrder);
  return kBackupDomainOrder.where(picked.contains).toList(growable: false);
}

/// 编码 `backup_domains` 为确定性 JSON 数组（规范序、去重、非空）。
String encodeBackupDomains(Iterable<String> domains) {
  final picked = domains.where(kBackupDomainOrder.contains).toSet();
  final ordered = picked.isEmpty
      ? kBackupDomainOrder
      : kBackupDomainOrder.where(picked.contains).toList(growable: false);
  return jsonEncode(ordered);
}

/// 距上次成功是否已满足自动备份间隔（含最小 5 分钟防抖）。
///
/// [lastMs] <= 0 视为从未成功；[nowMs] 回拨/小于 [lastMs] 时保守跳过。
bool shouldRunAutoBackup({
  required int nowMs,
  required int lastMs,
  required int intervalHours,
  int lastAttemptMs = 0,
}) {
  if (isAutoBackupDebounced(nowMs: nowMs, lastAttemptMs: lastAttemptMs)) {
    return false;
  }
  if (lastMs <= 0) return true;
  if (nowMs < lastMs) return false;
  final hours = normalizeBackupIntervalHours(intervalHours);
  final intervalMs = max(hours * 3600 * 1000, kBackupMinAutoDebounceMs);
  return nowMs - lastMs >= intervalMs;
}

/// 是否处于最小 5 分钟防抖窗口内（针对上次尝试时间）。
bool isAutoBackupDebounced({required int nowMs, required int lastAttemptMs}) {
  if (lastAttemptMs <= 0) return false;
  // 系统时间回拨时无法判断真实间隔：保守跳过，等时钟恢复到窗口外再跑。
  if (nowMs < lastAttemptMs) return true;
  return nowMs - lastAttemptMs < kBackupMinAutoDebounceMs;
}

/// 统一备份设置读写与一次性迁移。
class BackupSettingsStore {
  BackupSettingsStore._();

  static bool _migratedInProcess = false;

  /// 测试用：清除进程内迁移标记。
  @visibleForTesting
  static void resetForTest() {
    _migratedInProcess = false;
  }

  static Future<String> _read(String key) async {
    try {
      return await getConfig(key: key);
    } catch (_) {
      return '';
    }
  }

  static Future<String> _readLegacyAlipanAuto() async {
    try {
      return await getConfig(key: kLegacyAlipanAutoKey);
    } catch (_) {
      return '';
    }
  }

  static Future<void> _write(String key, String value) async {
    await setConfig(key: key, value: value);
  }

  /// 读取统一设置（缺失键回落旧键兼容值与默认值）。
  static Future<BackupSettings> load() async {
    var autoRaw = await _read(kAutoBackupKey);
    if (autoRaw.isEmpty) autoRaw = await _readLegacyAlipanAuto();
    final autoBackup = _parseBool(autoRaw, fallback: true);

    final intervalRaw = await _read(kAutoBackupIntervalKey);
    final intervalHours = normalizeBackupIntervalHours(
      int.tryParse(intervalRaw.trim()),
    );

    final modeRaw = await _read(kBackupRetentionModeKey);
    final retentionMode = parseBackupRetentionMode(modeRaw);

    var keepRaw = await _read(kAutoBackupKeepKey);
    if (keepRaw.isEmpty) keepRaw = await _read(kLegacyAlipanKeepKey);
    final retentionCount = parseLegacyBackupRetentionCount(
      int.tryParse(keepRaw.trim()),
    );

    final daysRaw = await _read(kBackupRetentionDaysKey);
    final retentionDays = normalizeBackupRetentionDays(
      int.tryParse(daysRaw.trim()),
    );

    final wifiRaw = await _read(kBackupWifiOnlyKey);
    final wifiOnly = _parseBool(wifiRaw, fallback: true);

    var quickRaw = await _read(kBackupQuickSyncKey);
    if (quickRaw.isEmpty) {
      final legacyMode = await _read(kLegacyAlipanUploadModeKey);
      quickRaw = legacyMode.trim() == 'instant' ? '1' : '0';
    }
    final quickSync = _parseBool(quickRaw, fallback: false);

    final domains = parseBackupDomains(await _read(kBackupDomainsKey));

    return BackupSettings(
      autoBackup: autoBackup,
      autoBackupIntervalHours: intervalHours,
      retentionMode: retentionMode,
      retentionCount: retentionCount,
      retentionDays: retentionDays,
      wifiOnly: wifiOnly,
      quickSync: quickSync,
      domains: domains,
    );
  }

  /// 写回统一设置（只写已登记新键；旧键保持不动以便兼容读）。
  ///
  /// [preserveLegacyRetentionCount] 为 true 且保留份数为正时按原值写回，
  /// 供设置页在本次未修改保留份数时保留旧版兼容值；其余调用仍走归一化。
  static Future<void> save(
    BackupSettings settings, {
    bool preserveLegacyRetentionCount = false,
  }) async {
    final interval = normalizeBackupIntervalHours(
      settings.autoBackupIntervalHours,
    );
    final count = preserveLegacyRetentionCount && settings.retentionCount > 0
        ? settings.retentionCount
        : normalizeBackupRetentionCount(settings.retentionCount);
    final days = normalizeBackupRetentionDays(settings.retentionDays);
    await _write(kAutoBackupKey, settings.autoBackup ? '1' : '0');
    await _write(kAutoBackupIntervalKey, '$interval');
    await _write(kBackupRetentionModeKey, settings.retentionMode.name);
    await _write(kBackupRetentionDaysKey, '$days');
    await _write(kAutoBackupKeepKey, '$count');
    await _write(kBackupWifiOnlyKey, settings.wifiOnly ? '1' : '0');
    await _write(kBackupQuickSyncKey, settings.quickSync ? '1' : '0');
    await _write(kBackupDomainsKey, encodeBackupDomains(settings.domains));
  }

  /// 一次性迁移旧本地/阿里云盘两套设置到新键（幂等；只补缺失的新键）。
  ///
  /// 已存在的新键不覆盖，旧键（`alipan_auto`/`alipan_keep`/`alipan_upload_mode`
  /// 等）保留供旧路径兼容读。返回本次是否发生写入。
  static Future<bool> migrateLegacyIfNeeded() async {
    var changed = false;

    if ((await _read(kAutoBackupKey)).isEmpty) {
      final legacyAuto = await _readLegacyAlipanAuto();
      await _write(
        kAutoBackupKey,
        legacyAuto.trim().isEmpty ? '1' : legacyAuto.trim(),
      );
      changed = true;
    }

    if ((await _read(kAutoBackupIntervalKey)).isEmpty) {
      await _write(kAutoBackupIntervalKey, '$kBackupDefaultIntervalHours');
      changed = true;
    }

    final legacyKeepLocal = await _read(kAutoBackupKeepKey);
    final legacyKeepCloud = await _read(kLegacyAlipanKeepKey);
    final hasLegacyCount =
        int.tryParse(legacyKeepLocal.trim()) != null ||
        int.tryParse(legacyKeepCloud.trim()) != null;
    if (legacyKeepLocal.isEmpty) {
      final raw = int.tryParse(legacyKeepCloud.trim());
      final count = parseLegacyBackupRetentionCount(raw);
      await _write(kAutoBackupKeepKey, '$count');
      changed = true;
    }

    if ((await _read(kBackupRetentionModeKey)).isEmpty) {
      final hasDaysRaw =
          int.tryParse((await _read(kBackupRetentionDaysKey)).trim()) != null;
      final mode = (!hasLegacyCount && hasDaysRaw) ? 'days' : 'count';
      await _write(kBackupRetentionModeKey, mode);
      changed = true;
    }

    if ((await _read(kBackupRetentionDaysKey)).isEmpty) {
      await _write(kBackupRetentionDaysKey, '$kBackupRetentionDefaultDays');
      changed = true;
    }

    if ((await _read(kBackupWifiOnlyKey)).isEmpty) {
      await _write(kBackupWifiOnlyKey, '1');
      changed = true;
    }

    if ((await _read(kBackupQuickSyncKey)).isEmpty) {
      final legacyMode = await _read(kLegacyAlipanUploadModeKey);
      await _write(
        kBackupQuickSyncKey,
        legacyMode.trim() == 'instant' ? '1' : '0',
      );
      changed = true;
    }

    if ((await _read(kBackupDomainsKey)).isEmpty) {
      await _write(kBackupDomainsKey, encodeBackupDomains(kBackupDomainOrder));
      changed = true;
    }

    return changed;
  }

  /// App 启动/回前台调用：本进程内只尝试一次迁移，失败不抛出（下次再试）。
  static Future<void> ensureMigratedOnce() async {
    if (_migratedInProcess) return;
    try {
      await migrateLegacyIfNeeded();
      _migratedInProcess = true;
    } catch (_) {
      // 迁移失败保留旧键兼容读；下次启动重试。
    }
  }
}

// ---- 设备身份与命名 ----

final RegExp _deviceUnsafeRunPattern = RegExp(
  r'[^\p{L}\p{N}_-]+',
  unicode: true,
);
final RegExp _install4Pattern = RegExp(r'^[0-9a-f]{4}$');
final RegExp _rstarBackupNamePattern = RegExp(
  r'^rstar-(?<device>.+)-(?<install>[0-9a-f]{4})-(?<stamp>\d{8}-\d{6})-(?<kind>auto|manual)(?:-(?<collision>\d+))?\.rstar$',
);

/// 规范化设备名：trim → 空格与非法字符逐个转 '-' → 空回退 `phone` →
/// 按字符（rune）截断到 ≤24。
String normalizeBackupDeviceName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return 'phone';
  final replaced = trimmed.replaceAll(_deviceUnsafeRunPattern, '-');
  final trimmedDashes = replaced.replaceAll(RegExp(r'^-+|-+$'), '');
  if (trimmedDashes.isEmpty) return 'phone';
  final runes = trimmedDashes.runes.toList(growable: false);
  if (runes.length <= 24) return trimmedDashes;
  var truncated = String.fromCharCodes(runes.take(24));
  truncated = truncated.replaceAll(RegExp(r'-+$'), '');
  return truncated.isEmpty ? 'phone' : truncated;
}

/// 是否为合法 4 位小写 hex `install4`。
bool isValidInstall4(String value) => _install4Pattern.hasMatch(value);

/// 生成 4 位小写 hex `install4`；与 [avoid] 中既有值碰撞时继续重新生成。
String generateInstall4({
  Random? random,
  Set<String> avoid = const <String>{},
}) {
  final rng = random ?? Random.secure();
  var candidate = '';
  for (var attempt = 0; attempt < 64; attempt++) {
    candidate = rng.nextInt(0x10000).toRadixString(16).padLeft(4, '0');
    if (!avoid.contains(candidate)) return candidate;
  }
  // 随机源异常连续碰撞时，从最后候选起线性探测可用值（最多遍历 65536 个）。
  var value = int.parse(candidate, radix: 16);
  for (var step = 0; step < 0x10000; step++) {
    value = (value + 1) & 0xffff;
    final probe = value.toRadixString(16).padLeft(4, '0');
    if (!avoid.contains(probe)) return probe;
  }
  return candidate;
}

/// 读取或创建本机 `install4`：已存合法值直接复用；缺失/非法时生成并落
/// [kBackupInstallIdKey]，生成时避开 [existingInstallIds] 中的既有值。
Future<String> ensureBackupInstallId({
  Set<String> existingInstallIds = const <String>{},
  Random? random,
}) async {
  var saved = '';
  try {
    saved = (await getConfig(key: kBackupInstallIdKey)).trim();
  } catch (_) {
    saved = '';
  }
  if (isValidInstall4(saved)) return saved;
  final generated = generateInstall4(random: random, avoid: existingInstallIds);
  await setConfig(key: kBackupInstallIdKey, value: generated);
  return generated;
}

/// 本机备份身份。
class BackupIdentity {
  /// 创建身份。
  const BackupIdentity({required this.deviceName, required this.installId});

  /// 规范化设备名（≤24 字符）。
  final String deviceName;

  /// 4 位小写 hex 安装短标识。
  final String installId;
}

/// 解析设备名：显式 [configured] > `backup_device_name` > 原生 `deviceLabel()`；
/// 读取失败回退空串并规范化为 `phone`。
Future<String> resolveBackupDeviceName({String? configured}) async {
  var raw = configured ?? '';
  if (raw.trim().isEmpty) {
    try {
      raw = await getConfig(key: kBackupDeviceNameKey);
    } catch (_) {
      raw = '';
    }
  }
  if (raw.trim().isEmpty) {
    try {
      raw = await PlatformChannel.deviceLabel();
    } catch (_) {
      raw = '';
    }
  }
  return normalizeBackupDeviceName(raw);
}

/// 取得（并按需创建）本机备份身份：真实设备名 + `install4`。
Future<BackupIdentity> resolveBackupIdentity({
  Set<String> existingInstallIds = const <String>{},
  Random? random,
}) async {
  final deviceName = await resolveBackupDeviceName();
  final installId = await ensureBackupInstallId(
    existingInstallIds: existingInstallIds,
    random: random,
  );
  return BackupIdentity(deviceName: deviceName, installId: installId);
}

/// 将 UTC 毫秒格式化为文件名时间戳 `YYYYMMDD-HHmmss`。
String formatBackupUtcStamp(int nowMs) {
  final utc = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  String two(int value) => value.toString().padLeft(2, '0');
  final year = utc.year.toString().padLeft(4, '0');
  return '$year${two(utc.month)}${two(utc.day)}-'
      '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}';
}

/// 生成不含扩展名的备份文件基名：
/// `rstar-<device>-<install4>-<YYYYMMDD-HHmmss>-<auto|manual>`。
String buildRstarBackupBaseName({
  required String deviceName,
  required String installId,
  required int nowMs,
  required bool auto,
}) {
  final device = normalizeBackupDeviceName(deviceName);
  final install = isValidInstall4(installId) ? installId : generateInstall4();
  final kind = auto ? 'auto' : 'manual';
  return 'rstar-$device-$install-${formatBackupUtcStamp(nowMs)}-$kind';
}

/// 生成完整备份文件名（含 `.rstar`）。
String buildRstarBackupFileName({
  required String deviceName,
  required String installId,
  required int nowMs,
  required bool auto,
}) {
  return '${buildRstarBackupBaseName(deviceName: deviceName, installId: installId, nowMs: nowMs, auto: auto)}.rstar';
}

/// 同名冲突候选名：首次 `base.rstar`，冲突依次追 `-1`、`-2`…
String rstarBackupCandidateName(String baseName, int collisionIndex) {
  if (collisionIndex <= 0) return '$baseName.rstar';
  return '$baseName-$collisionIndex.rstar';
}

/// 在给定目录/集合中解析不冲突的备份文件名（纯函数，存在性由 [exists] 注入）。
String resolveUniqueRstarBackupName(
  String baseName, {
  required bool Function(String candidate) exists,
  int maxAttempts = 10000,
}) {
  for (var i = 0; i < maxAttempts; i++) {
    final candidate = rstarBackupCandidateName(baseName, i);
    if (!exists(candidate)) return candidate;
  }
  throw StateError('备份文件名冲突次数超过上限');
}

/// 解析后的备份文件名组成部分。
class RstarBackupFileName {
  /// 创建解析结果。
  const RstarBackupFileName({
    required this.deviceName,
    required this.installId,
    required this.stamp,
    required this.auto,
    required this.collisionIndex,
  });

  /// 设备名段（可能包含 `-`）。
  final String deviceName;

  /// 4 位 hex `install4`。
  final String installId;

  /// `YYYYMMDD-HHmmss`（UTC）。
  final String stamp;

  /// 是否自动备份（`auto`）还是手动（`manual`）。
  final bool auto;

  /// 同名冲突序号（无后缀为 0，`-1` 为 1）。
  final int collisionIndex;
}

/// 解析 `rstar-<device>-<install4>-<stamp>-<auto|manual>[-N].rstar`。
RstarBackupFileName? parseRstarBackupName(String name) {
  final match = _rstarBackupNamePattern.firstMatch(name);
  if (match == null) return null;
  final stamp = match.namedGroup('stamp')!;
  final month = int.parse(stamp.substring(4, 6));
  final day = int.parse(stamp.substring(6, 8));
  final hour = int.parse(stamp.substring(9, 11));
  final minute = int.parse(stamp.substring(11, 13));
  final second = int.parse(stamp.substring(13, 15));
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour > 23 ||
      minute > 59 ||
      second > 59) {
    return null;
  }
  final collisionRaw = match.namedGroup('collision');
  return RstarBackupFileName(
    deviceName: match.namedGroup('device')!,
    installId: match.namedGroup('install')!,
    stamp: stamp,
    auto: match.namedGroup('kind') == 'auto',
    collisionIndex: collisionRaw == null ? 0 : int.parse(collisionRaw),
  );
}

/// 把文件名中的 `YYYYMMDD-HHmmss`（UTC）解析为毫秒；非法返回 null。
int? parseRstarBackupStampMs(String stamp) {
  if (!RegExp(r'^\d{8}-\d{6}$').hasMatch(stamp)) return null;
  final year = int.tryParse(stamp.substring(0, 4));
  final month = int.tryParse(stamp.substring(4, 6));
  final day = int.tryParse(stamp.substring(6, 8));
  final hour = int.tryParse(stamp.substring(9, 11));
  final minute = int.tryParse(stamp.substring(11, 13));
  final second = int.tryParse(stamp.substring(13, 15));
  if (year == null ||
      month == null ||
      day == null ||
      hour == null ||
      minute == null ||
      second == null) {
    return null;
  }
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

/// 文件名内嵌 UTC 时间戳（优先 B3b 规范名，旧名回退首个时间戳）。
int? parseBackupFileNameMs(String name) {
  final parsed = parseRstarBackupName(name);
  if (parsed != null) return parseRstarBackupStampMs(parsed.stamp);
  final match = RegExp(r'(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})')
      .firstMatch(name);
  if (match == null) return null;
  return parseRstarBackupStampMs(
    '${match.group(1)}${match.group(2)}${match.group(3)}-'
    '${match.group(4)}${match.group(5)}${match.group(6)}',
  );
}

/// 去重排序：按文件名内嵌 UTC 时间戳倒序，同秒按冲突序号倒序
/// （`-1` 比无后缀新；同序号再按完整名倒序），非规范名回退时间/名称。
int compareRstarBackupNamesNewestFirst(String a, String b) {
  final pa = parseRstarBackupName(a);
  final pb = parseRstarBackupName(b);
  if (pa != null && pb != null) {
    final byStamp = pb.stamp.compareTo(pa.stamp);
    if (byStamp != 0) return byStamp;
    final byCollision = pb.collisionIndex.compareTo(pa.collisionIndex);
    if (byCollision != 0) return byCollision;
    return b.compareTo(a);
  }
  final ta = parseBackupFileNameMs(a) ?? 0;
  final tb = parseBackupFileNameMs(b) ?? 0;
  final byTime = tb.compareTo(ta);
  if (byTime != 0) return byTime;
  return b.compareTo(a);
}

/// 校验文件名是否符合 B3b 命名规范。
bool isValidRstarBackupName(String name) => parseRstarBackupName(name) != null;

/// 从一组备份文件名中提取相同设备名段的 `install4` 集合（用于新安装碰撞避开）。
Set<String> collectInstallIdsForDevice(
  Iterable<String> names, {
  required String deviceName,
}) {
  final device = normalizeBackupDeviceName(deviceName);
  final out = <String>{};
  for (final name in names) {
    final parsed = parseRstarBackupName(name);
    if (parsed != null && parsed.deviceName == device) {
      out.add(parsed.installId);
    }
  }
  return out;
}

/// WebDAV 路径段百分号编码（空格/中文/保留字符按 UTF-8 百分号编码）。
String percentEncodeWebDavSegment(String segment) =>
    Uri.encodeComponent(segment);

/// WebDAV 路径百分号编码：按 `/` 分段编码，保留路径分隔符。
String percentEncodeWebDavPath(String path) {
  final trimmed = path.startsWith('/') ? path.substring(1) : path;
  if (trimmed.isEmpty) return '';
  return trimmed.split('/').map(percentEncodeWebDavSegment).join('/');
}
