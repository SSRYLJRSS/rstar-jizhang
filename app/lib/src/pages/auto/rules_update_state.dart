// 规则联网同意与自动更新设备本机状态（ADR-0099 / Item 77-A）。
//
// 路径 `<application support dir>/rules_update_state.json`，不进 SQLite/configs、
// 不进 .rstar 备份、不上传云；原子写（临时文件+rename）。读取失败/JSON 损坏/
// 未知 schemaVersion 时尽力改名 `.corrupt` 并回落安全默认（consentDecision=none）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'auto_feed_defaults.dart';
import 'auto_subscription_models.dart' show subscriptionErrorText;
import '../../l10n.dart';

/// 状态文件名。
const String kRulesUpdateStateFileName = 'rules_update_state.json';

/// 当前状态 schema 版本。
const int kRulesUpdateStateSchemaVersion = 1;

/// 官方更新历史最多保留条数。
const int kMaxOfficialUpdateHistory = 20;

/// 合法同意决定值。
const Set<String> kConsentDecisions = <String>{
  'none',
  'agreed',
  'declined',
  'withdrawn',
};

/// 官方更新历史条目（最近 20 条；字段语义分离）。
class OfficialUpdateHistoryEntry {
  /// 创建历史条目。
  const OfficialUpdateHistoryEntry({
    required this.atMs,
    required this.result,
    this.version,
    this.errorCode = '',
    this.sourceHost = '',
    this.visitedHosts = const <String>[],
  });

  /// 尝试时间（UTC ms）。
  final int atMs;

  /// 结果：`imported` / `updated` / `up_to_date` / `failed` / `restored`。
  final String result;

  /// 候选/安装版本（未知为 null）。
  final int? version;

  /// 失败稳定错误码（成功为空串）。
  final String errorCode;

  /// 最终采纳最高版本的实际命中镜像 host（失败为空串）。
  final String sourceHost;

  /// 本次按尝试顺序访问过的镜像 host 字符串数组（仅诊断）。
  final List<String> visitedHosts;

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'atMs': atMs,
    'result': result,
    'version': version,
    'errorCode': errorCode,
    'sourceHost': sourceHost,
    'visitedHosts': visitedHosts,
  };

  /// 反序列化（字段缺失走安全默认）。
  factory OfficialUpdateHistoryEntry.fromJson(Map<String, dynamic> json) {
    return OfficialUpdateHistoryEntry(
      atMs: _intOf(json['atMs']),
      result: _stringOf(json['result']),
      version: json['version'] is num ? (json['version'] as num).toInt() : null,
      errorCode: _stringOf(json['errorCode']),
      sourceHost: _stringOf(json['sourceHost']),
      visitedHosts: json['visitedHosts'] is List
          ? (json['visitedHosts'] as List<dynamic>).whereType<String>().toList(
              growable: false,
            )
          : const <String>[],
    );
  }
}

/// 官方订阅状态段。
class OfficialPackState {
  /// 创建官方状态。
  OfficialPackState({
    this.installed = false,
    this.firstImportPending = false,
    this.importedVersion = 0,
    this.lastSuccessMs = 0,
    List<OfficialUpdateHistoryEntry>? updateHistory,
  }) : updateHistory = updateHistory ?? <OfficialUpdateHistoryEntry>[];

  /// 是否已安装官方订阅（wrapper 存在且有效）。
  bool installed;

  /// 首次导入待完成/待重试。
  bool firstImportPending;

  /// 最近已安装版本。
  int importedVersion;

  /// 最近成功检查/更新时间。
  int lastSuccessMs;

  /// 更新历史（追加顺序，最旧在前，最多 20 条）。
  List<OfficialUpdateHistoryEntry> updateHistory;

  /// 深拷贝。
  OfficialPackState copy() => OfficialPackState(
    installed: installed,
    firstImportPending: firstImportPending,
    importedVersion: importedVersion,
    lastSuccessMs: lastSuccessMs,
    updateHistory: List<OfficialUpdateHistoryEntry>.of(updateHistory),
  );

  /// 追加历史并裁剪到 20 条。
  void appendHistory(OfficialUpdateHistoryEntry entry) {
    updateHistory.add(entry);
    if (updateHistory.length > kMaxOfficialUpdateHistory) {
      updateHistory.removeRange(
        0,
        updateHistory.length - kMaxOfficialUpdateHistory,
      );
    }
  }

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'installed': installed,
    'firstImportPending': firstImportPending,
    'importedVersion': importedVersion,
    'lastSuccessMs': lastSuccessMs,
    'updateHistory': updateHistory
        .map((OfficialUpdateHistoryEntry e) => e.toJson())
        .toList(growable: false),
  };

  /// 反序列化。
  factory OfficialPackState.fromJson(Map<String, dynamic> json) {
    final history = <OfficialUpdateHistoryEntry>[];
    final raw = json['updateHistory'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          history.add(
            OfficialUpdateHistoryEntry.fromJson(
              item.map((dynamic k, dynamic v) => MapEntry('$k', v)),
            ),
          );
        }
      }
    }
    while (history.length > kMaxOfficialUpdateHistory) {
      history.removeAt(0);
    }
    return OfficialPackState(
      installed: _boolOf(json['installed'], fallback: false),
      firstImportPending: _boolOf(json['firstImportPending'], fallback: false),
      importedVersion: _intOf(json['importedVersion']),
      lastSuccessMs: _intOf(json['lastSuccessMs']),
      updateHistory: history,
    );
  }
}

/// 单个订阅（第三方或官方）的自动更新状态。
class SubscriptionUpdateState {
  /// 创建订阅状态。
  const SubscriptionUpdateState({
    this.autoUpdate = true,
    this.lastAttemptMs = 0,
    this.lastSuccessMs = 0,
    this.failureCount = 0,
    this.nextRetryMs = 0,
    this.lastErrorCode = '',
  });

  /// 是否自动更新（默认 true）。
  final bool autoUpdate;

  /// 最近尝试时间。
  final int lastAttemptMs;

  /// 最近成功时间。
  final int lastSuccessMs;

  /// 连续失败次数。
  final int failureCount;

  /// 下次退避重试时间（0 = 无）。
  final int nextRetryMs;

  /// 最近失败错误码。
  final String lastErrorCode;

  /// 拷贝修改。
  SubscriptionUpdateState copyWith({
    bool? autoUpdate,
    int? lastAttemptMs,
    int? lastSuccessMs,
    int? failureCount,
    int? nextRetryMs,
    String? lastErrorCode,
  }) => SubscriptionUpdateState(
    autoUpdate: autoUpdate ?? this.autoUpdate,
    lastAttemptMs: lastAttemptMs ?? this.lastAttemptMs,
    lastSuccessMs: lastSuccessMs ?? this.lastSuccessMs,
    failureCount: failureCount ?? this.failureCount,
    nextRetryMs: nextRetryMs ?? this.nextRetryMs,
    lastErrorCode: lastErrorCode ?? this.lastErrorCode,
  );

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'autoUpdate': autoUpdate,
    'lastAttemptMs': lastAttemptMs,
    'lastSuccessMs': lastSuccessMs,
    'failureCount': failureCount,
    'nextRetryMs': nextRetryMs,
    'lastErrorCode': lastErrorCode,
  };

  /// 反序列化。
  factory SubscriptionUpdateState.fromJson(Map<String, dynamic> json) =>
      SubscriptionUpdateState(
        autoUpdate: _boolOf(json['autoUpdate'], fallback: true),
        lastAttemptMs: _intOf(json['lastAttemptMs']),
        lastSuccessMs: _intOf(json['lastSuccessMs']),
        failureCount: _intOf(json['failureCount']),
        nextRetryMs: _intOf(json['nextRetryMs']),
        lastErrorCode: _stringOf(json['lastErrorCode']),
      );
}

/// 规则联网与自动更新设备本机状态。
class RulesUpdateState {
  /// 创建状态。
  RulesUpdateState({
    this.schemaVersion = kRulesUpdateStateSchemaVersion,
    this.consentVersion = 0,
    this.consentDecision = 'none',
    this.consentDecidedAtMs = 0,
    this.consentWithdrawnAtMs = 0,
    this.consentGeneration = 0,
    this.autoUpdate = true,
    this.lastAttemptMs = 0,
    this.lastSuccessMs = 0,
    this.failureCount = 0,
    this.nextRetryMs = 0,
    this.lastErrorCode = '',
    OfficialPackState? official,
    Map<String, SubscriptionUpdateState>? subscriptions,
  }) : official = official ?? OfficialPackState(),
       subscriptions = subscriptions ?? <String, SubscriptionUpdateState>{};

  /// 默认状态（安全：未同意 -> 零网络）。
  factory RulesUpdateState.defaults() => RulesUpdateState();

  /// schema 版本。
  int schemaVersion;

  /// 已决定的同意说明版本（0 = 未决定）。
  int consentVersion;

  /// `none|agreed|declined|withdrawn`。
  String consentDecision;

  /// 决定时间。
  int consentDecidedAtMs;

  /// 撤回时间。
  int consentWithdrawnAtMs;

  /// 同意代次（每次 agreed/withdrawn 递增；declined 不变）。
  int consentGeneration;

  /// 全局规则订阅自动更新开关（默认 true）。
  bool autoUpdate;

  /// 全局最近尝试时间。
  int lastAttemptMs;

  /// 全局最近成功时间。
  int lastSuccessMs;

  /// 官方连续失败次数。
  int failureCount;

  /// 官方下次退避重试时间。
  int nextRetryMs;

  /// 官方最近失败错误码。
  String lastErrorCode;

  /// 官方状态。
  OfficialPackState official;

  /// 每订阅状态（pack id -> state）。
  Map<String, SubscriptionUpdateState> subscriptions;

  /// 是否已同意当前版本说明。
  bool get hasCurrentConsent =>
      consentDecision == 'agreed' && consentVersion >= kRulesFeedConsentVersion;

  /// 取订阅状态；缺省默认 autoUpdate=true。
  SubscriptionUpdateState subscriptionFor(String packId) =>
      subscriptions[packId] ?? const SubscriptionUpdateState();

  /// 深拷贝。
  RulesUpdateState copy() => RulesUpdateState(
    schemaVersion: schemaVersion,
    consentVersion: consentVersion,
    consentDecision: consentDecision,
    consentDecidedAtMs: consentDecidedAtMs,
    consentWithdrawnAtMs: consentWithdrawnAtMs,
    consentGeneration: consentGeneration,
    autoUpdate: autoUpdate,
    lastAttemptMs: lastAttemptMs,
    lastSuccessMs: lastSuccessMs,
    failureCount: failureCount,
    nextRetryMs: nextRetryMs,
    lastErrorCode: lastErrorCode,
    official: official.copy(),
    subscriptions: subscriptions.map(
      (String k, SubscriptionUpdateState v) =>
          MapEntry<String, SubscriptionUpdateState>(k, v),
    ),
  );

  /// 写入同意：代次递增，记录版本/时间，清撤回时间；未安装则进入首次待导入。
  RulesUpdateState withConsentAgreed(int nowMs, int consentVersionNow) {
    final next = copy();
    next.consentDecision = 'agreed';
    next.consentVersion = consentVersionNow;
    next.consentDecidedAtMs = nowMs;
    next.consentWithdrawnAtMs = 0;
    next.consentGeneration = consentGeneration + 1;
    next.official.firstImportPending = !next.official.installed;
    return next;
  }

  /// 写入拒绝：记录当前版本与时间，代次不变（本版本不再自动弹窗）。
  RulesUpdateState withConsentDeclined(int nowMs, int consentVersionNow) {
    final next = copy();
    next.consentDecision = 'declined';
    next.consentVersion = consentVersionNow;
    next.consentDecidedAtMs = nowMs;
    next.consentGeneration = consentGeneration;
    return next;
  }

  /// 撤回同意：代次递增，记录撤回时间；保留 last-good/历史/覆盖。
  RulesUpdateState withConsentWithdrawn(int nowMs) {
    final next = copy();
    next.consentDecision = 'withdrawn';
    next.consentDecidedAtMs = nowMs;
    next.consentWithdrawnAtMs = nowMs;
    next.consentGeneration = consentGeneration + 1;
    return next;
  }

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'schemaVersion': schemaVersion,
    'consentVersion': consentVersion,
    'consentDecision': consentDecision,
    'consentDecidedAtMs': consentDecidedAtMs,
    'consentWithdrawnAtMs': consentWithdrawnAtMs,
    'consentGeneration': consentGeneration,
    'autoUpdate': autoUpdate,
    'lastAttemptMs': lastAttemptMs,
    'lastSuccessMs': lastSuccessMs,
    'failureCount': failureCount,
    'nextRetryMs': nextRetryMs,
    'lastErrorCode': lastErrorCode,
    'official': official.toJson(),
    'subscriptions': subscriptions.map(
      (String k, SubscriptionUpdateState v) =>
          MapEntry<String, dynamic>(k, v.toJson()),
    ),
  };

  /// 反序列化（schemaVersion 1；缺失字段走默认值）。
  factory RulesUpdateState.fromJson(Map<String, dynamic> json) {
    final decisionRaw = _stringOf(json['consentDecision']);
    final decision = kConsentDecisions.contains(decisionRaw)
        ? decisionRaw
        : 'none';
    final subs = <String, SubscriptionUpdateState>{};
    final rawSubs = json['subscriptions'];
    if (rawSubs is Map) {
      for (final entry in rawSubs.entries) {
        if (entry.value is Map) {
          subs['${entry.key}'] = SubscriptionUpdateState.fromJson(
            (entry.value as Map).map(
              (dynamic k, dynamic v) => MapEntry('$k', v),
            ),
          );
        }
      }
    }
    final rawOfficial = json['official'];
    final official = rawOfficial is Map
        ? OfficialPackState.fromJson(
            rawOfficial.map((dynamic k, dynamic v) => MapEntry('$k', v)),
          )
        : OfficialPackState();
    final generation = _intOf(json['consentGeneration']);
    return RulesUpdateState(
      schemaVersion: kRulesUpdateStateSchemaVersion,
      consentVersion: _intOf(json['consentVersion']),
      consentDecision: decision,
      consentDecidedAtMs: _intOf(json['consentDecidedAtMs']),
      consentWithdrawnAtMs: _intOf(json['consentWithdrawnAtMs']),
      consentGeneration: generation < 0 ? 0 : generation,
      autoUpdate: _boolOf(json['autoUpdate'], fallback: true),
      lastAttemptMs: _intOf(json['lastAttemptMs']),
      lastSuccessMs: _intOf(json['lastSuccessMs']),
      failureCount: _intOf(json['failureCount']),
      nextRetryMs: _intOf(json['nextRetryMs']),
      lastErrorCode: _stringOf(json['lastErrorCode']),
      official: official,
      subscriptions: subs,
    );
  }
}

/// 状态载入结果。
class RulesUpdateLoadResult {
  /// 创建载入结果。
  const RulesUpdateLoadResult({
    required this.state,
    this.corrupt = false,
    this.migrated = false,
  });

  /// 载入后的状态。
  final RulesUpdateState state;

  /// 文件损坏已回落默认（已尽力改名 `.corrupt`）。
  final bool corrupt;

  /// 已从旧 schema / 缺字段迁移并写回。
  final bool migrated;
}

/// 状态文件读写（原子写 + 损坏回落）。
class RulesUpdateStateStore {
  /// 创建存储；[filePathProvider] 仅测试注入（null 用应用 support 目录）。
  RulesUpdateStateStore({this.filePathProvider});

  /// 状态文件路径提供器（仅测试注入；null 用应用 support 目录）。
  final Future<String> Function()? filePathProvider;

  Future<void> _saveQueue = Future<void>.value();
  static int _saveSeq = 0;

  /// 取状态文件路径。
  Future<String> stateFilePath() async {
    final custom = filePathProvider;
    if (custom != null) return custom();
    final dir = await getApplicationSupportDirectory();
    return '${dir.path}${Platform.pathSeparator}$kRulesUpdateStateFileName';
  }

  /// 读取状态；缺失返回默认，损坏回落默认并改名 `.corrupt`。
  Future<RulesUpdateLoadResult> load() async {
    File file;
    try {
      file = File(await stateFilePath());
    } catch (_) {
      return RulesUpdateLoadResult(state: RulesUpdateState.defaults());
    }
    if (!await file.exists()) {
      return RulesUpdateLoadResult(state: RulesUpdateState.defaults());
    }
    try {
      final bytes = await file.readAsBytes();
      if (bytes.length > 1024 * 1024) throw const FormatException('too_large');
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
      if (decoded is! Map) throw const FormatException('not_object');
      final map = decoded.map(
        (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
      );
      final rawSchema = map['schemaVersion'];
      final schema = rawSchema is num ? rawSchema.toInt() : null;
      if (rawSchema == null || schema == 0) {
        final state = _migrateLegacy(map);
        await save(state);
        return RulesUpdateLoadResult(state: state, migrated: true);
      }
      if (schema != kRulesUpdateStateSchemaVersion) {
        throw const FormatException('unknown_schema');
      }
      final hadGeneration = map.containsKey('consentGeneration');
      final state = RulesUpdateState.fromJson(map);
      if (!hadGeneration) {
        await save(state);
        return RulesUpdateLoadResult(state: state, migrated: true);
      }
      return RulesUpdateLoadResult(state: state);
    } catch (_) {
      await _renameCorrupt(file);
      return RulesUpdateLoadResult(
        state: RulesUpdateState.defaults(),
        corrupt: true,
      );
    }
  }

  RulesUpdateState _migrateLegacy(Map<String, dynamic> map) {
    final migrated = <String, dynamic>{
      ...map,
      'schemaVersion': kRulesUpdateStateSchemaVersion,
      'consentVersion': 0,
      'consentDecision': 'none',
      'consentDecidedAtMs': 0,
      'consentWithdrawnAtMs': 0,
      'consentGeneration': 0,
      'autoUpdate': true,
      'official': <String, dynamic>{
        'installed': false,
        'firstImportPending': false,
        'importedVersion': 0,
        'lastSuccessMs': 0,
        'updateHistory': <dynamic>[],
      },
    };
    final rawSubs = map['subscriptions'];
    if (rawSubs is Map) {
      final subs = <String, dynamic>{};
      for (final entry in rawSubs.entries) {
        if (entry.value is Map) {
          final sub = (entry.value as Map).map(
            (dynamic k, dynamic v) => MapEntry<String, dynamic>('$k', v),
          );
          sub['autoUpdate'] = true;
          subs['${entry.key}'] = sub;
        }
      }
      migrated['subscriptions'] = subs;
    } else {
      migrated['subscriptions'] = <String, dynamic>{};
    }
    return RulesUpdateState.fromJson(migrated);
  }

  Future<void> _renameCorrupt(File file) async {
    try {
      final corrupt = File('${file.path}.corrupt');
      if (await corrupt.exists()) {
        try {
          await corrupt.delete();
        } catch (_) {}
      }
      await file.rename(corrupt.path);
    } catch (_) {
      // 尽力而为；失败不阻断回落默认。
    }
  }

  /// 原子写状态：串行队列 + 唯一临时文件 + rename；失败保留旧文件。
  Future<void> save(RulesUpdateState state) {
    final run = _saveQueue.then((_) => _saveUnsafe(state));
    _saveQueue = run.catchError((_) {});
    return run;
  }

  Future<void> _saveUnsafe(RulesUpdateState state) async {
    final path = await stateFilePath();
    final target = File(path);
    final parent = target.parent;
    await parent.create(recursive: true);
    final tmp = File(
      '$path.${DateTime.now().microsecondsSinceEpoch}.${_saveSeq++}.tmp',
    );
    final payload = utf8.encode(
      '${const JsonEncoder.withIndent('  ').convert(state.toJson())}\n',
    );
    await tmp.writeAsBytes(payload, flush: true);
    final hadOld = await target.exists();
    if (!hadOld) {
      await tmp.rename(target.path);
      return;
    }
    final bak = File(
      '$path.${DateTime.now().microsecondsSinceEpoch}.${_saveSeq++}.bak',
    );
    await target.rename(bak.path);
    try {
      await tmp.rename(target.path);
    } on FileSystemException {
      try {
        await bak.rename(target.path);
      } on FileSystemException {
        // 旧文件留在 bak，避免丢数据。
      }
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
    try {
      if (await bak.exists()) await bak.delete();
    } catch (_) {}
  }
}

/// 官方更新历史行日常语言文案（主界面不显示原始错误码/host）。
String rulesHistoryDailyText(
  OfficialUpdateHistoryEntry entry,
  int currentVersion,
  RstarStrings s,
) {
  final version = entry.version;
  switch (entry.result) {
    case 'imported':
      return version == null
          ? s.rulesHistoryImportedNoVersion
          : s.rulesHistoryImported('$version');
    case 'updated':
      return version == null
          ? s.rulesHistoryUpdatedNoVersion
          : s.rulesHistoryUpdated('$version');
    case 'up_to_date':
      if (version != null && version < currentVersion) {
        return s.rulesOfficialMirrorStaleNotice;
      }
      return s.autoSubCheckUpdateUpToDate;
    case 'restored':
      return version == null
          ? s.rulesHistoryRestoredNoVersion
          : s.rulesHistoryRestored('$version');
    case 'failed':
      return s.rulesHistoryFailed(rulesFeedErrorText(entry.errorCode, s));
    default:
      return rulesFeedErrorText('', s);
  }
}

/// 规则联网日常语言失败说明（稳定码只进可展开诊断信息）。
String rulesFeedErrorText(String? code, RstarStrings s) {
  final key = (code ?? '').trim();
  switch (key) {
    case 'official_mirror_inconsistent':
      return s.rulesErrorMirrorInconsistent;
    case 'official_mirrors_unreachable':
    case 'network_error':
    case 'timeout':
      return s.rulesErrorNetwork;
    case 'official_id_source_conflict':
      return s.rulesErrorIdSourceConflict;
    case 'min_engine_required':
    case 'min_engine_too_new':
    case 'unsupported_schema':
      return s.rulesErrorUnsupportedPack;
    case 'network_disabled':
      return s.autoSubErrorNetworkDisabled;
    case 'file_too_large':
      return subscriptionErrorText('file_too_large', s);
    case 'invalid_json':
    case 'invalid_utf8':
    case 'json5_unsupported':
    case 'unsupported_rule_feature':
    case 'invalid_scene':
    case 'too_many_rules':
    case 'zip_unsupported':
      return s.rulesErrorInvalidPack;
    case 'storage_error':
      return s.rulesErrorStorage;
    case 'version_not_advanced':
    case 'id_mismatch':
      return s.rulesErrorInvalidPack;
    default:
      return s.rulesErrorGeneric;
  }
}

int _intOf(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return 0;
}

bool _boolOf(dynamic value, {required bool fallback}) {
  if (value is bool) return value;
  return fallback;
}

String _stringOf(dynamic value) => value is String ? value : '';
