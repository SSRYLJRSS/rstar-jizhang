// 官方规则多镜像链拉取、自动更新调度、同意/撤回代次与失败退避（ADR-0099 / 77-A）。
//
// 纯调度数学函数与 [RulesFeedScheduler] 分离，便于单测。所有网络请求前与
// 每个 await 后复检 NetworkGate、consentDecision 与 consentGeneration；撤回
// 或总开关关闭时丢弃响应/回滚 wrapper/零状态写入。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../cloud/alipan.dart' show AlipanClient;
import '../../network_gate.dart';
import 'auto_feed_defaults.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';
import 'official_seed_bootstrap.dart';
import 'rules_update_state.dart';

/// 正常检查周期：24 小时。
const int kRulesFeedPeriodMs = 24 * 60 * 60 * 1000;

/// 错峰跨度：按 pack id fnv1a32 取模 60 分钟。
const int kRulesFeedStaggerSpanMs = 60 * 60 * 1000;

/// 单次恢复最多处理的到期订阅数。
const int kRulesFeedResumeMaxDue = 3;

/// 相邻到期检查最小间隔。
const Duration kRulesFeedMinGap = Duration(seconds: 3);

/// 失败退避序列：1h → 4h → 12h → 24h（封顶）。
const List<int> kRulesFeedBackoffMs = <int>[
  1 * 60 * 60 * 1000,
  4 * 60 * 60 * 1000,
  12 * 60 * 60 * 1000,
  24 * 60 * 60 * 1000,
];

/// 不自动重试的稳定错误码（需升级 App/新包，手动检查仍可重试）。
const Set<String> kRulesFeedNonRetryableCodes = <String>{
  'min_engine_too_new',
  'min_engine_required',
  'unsupported_schema',
};

/// 不可重试失败的到期哨兵（不自动重试，手动检查/重新同意可重试）。
const int kRulesFeedNeverDueMs = 1 << 62;

/// FNV-1a 32 位哈希（UTF-8 字节），用于确定性错峰。
int fnv1a32(String value) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(value)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// 订阅错峰偏移（0..59m59.999s）。
int rulesFeedStaggerMs(String packId) =>
    fnv1a32(packId) % kRulesFeedStaggerSpanMs;

/// 第 [failureCount] 次失败的退避时长（1h→4h→12h→24h）。
int rulesFeedBackoffMs(int failureCount) {
  if (failureCount <= 0) return 0;
  final index = (failureCount - 1).clamp(0, kRulesFeedBackoffMs.length - 1);
  return kRulesFeedBackoffMs[index];
}

/// 正常下一次检查时间：now + 24h + 错峰。
int rulesFeedNormalNextMs(int nowMs, String packId) =>
    nowMs + kRulesFeedPeriodMs + rulesFeedStaggerMs(packId);

/// 错误是否允许自动退避重试。
bool rulesFeedErrorRetryable(String code) =>
    !kRulesFeedNonRetryableCodes.contains(code);

/// 计算下一次到期时间。
///
/// - 首次导入待完成（且从未成功）无退避时为 0（立即到期）；
/// - 失败退避与正常周期取较晚者；
/// - 不可重试失败（nextRetryMs=0 且 failureCount>0）返回不可达哨兵；
/// - 时钟回拨（now 小于已记录成功/尝试时间）按 now 重新起算，避免永久不到期。
int rulesFeedNextDueMs({
  required String packId,
  required int nowMs,
  required int lastAttemptMs,
  required int lastSuccessMs,
  required int failureCount,
  required int nextRetryMs,
  bool firstImportPending = false,
}) {
  final rolledBack =
      (lastSuccessMs > 0 && nowMs < lastSuccessMs) ||
      (lastAttemptMs > 0 && nowMs < lastAttemptMs);
  if (firstImportPending && lastSuccessMs == 0) {
    if (failureCount > 0) {
      if (nextRetryMs <= 0) return kRulesFeedNeverDueMs;
      return rolledBack
          ? nowMs + rulesFeedBackoffMs(failureCount)
          : nextRetryMs;
    }
    return 0;
  }
  var normalDue = lastSuccessMs > 0
      ? lastSuccessMs + kRulesFeedPeriodMs + rulesFeedStaggerMs(packId)
      : 0;
  if (rolledBack) {
    normalDue = rulesFeedNormalNextMs(nowMs, packId);
  }
  if (failureCount > 0) {
    if (nextRetryMs <= 0) return kRulesFeedNeverDueMs;
    final retry = rolledBack
        ? nowMs + rulesFeedBackoffMs(failureCount)
        : nextRetryMs;
    return normalDue > retry ? normalDue : retry;
  }
  return normalDue;
}

/// 是否到期。
bool rulesFeedIsDue({
  required String packId,
  required int nowMs,
  required int lastAttemptMs,
  required int lastSuccessMs,
  required int failureCount,
  required int nextRetryMs,
  bool firstImportPending = false,
}) =>
    nowMs >=
    rulesFeedNextDueMs(
      packId: packId,
      nowMs: nowMs,
      lastAttemptMs: lastAttemptMs,
      lastSuccessMs: lastSuccessMs,
      failureCount: failureCount,
      nextRetryMs: nextRetryMs,
      firstImportPending: firstImportPending,
    );

/// 官方检查/更新结果。
class RulesFeedUpdateResult {
  /// 创建结果。
  const RulesFeedUpdateResult({
    required this.outcome,
    this.errorCode,
    this.version,
    this.sourceHost = '',
    this.visitedHosts = const <String>[],
  });

  /// `imported` / `updated` / `up_to_date` / `failed` / `network_disabled` /
  /// `withdrawn` / `not_agreed` / `busy`。
  final String outcome;

  /// 失败稳定错误码。
  final String? errorCode;

  /// 候选/安装版本。
  final int? version;

  /// 最终采纳最高版本的实际命中镜像 host（失败为空）。
  final String sourceHost;

  /// 本次按尝试顺序访问过的镜像 host 字符串数组。
  final List<String> visitedHosts;

  /// 是否成功类结果。
  bool get isSuccess =>
      outcome == 'imported' || outcome == 'updated' || outcome == 'up_to_date';
}

class _Candidate {
  const _Candidate({
    required this.version,
    required this.sha256,
    required this.bytes,
    required this.parsed,
    required this.host,
  });

  final int version;
  final String sha256;
  final List<int> bytes;
  final ParsedPack parsed;
  final String host;
}

class _FetchOutcome {
  const _FetchOutcome({
    this.selected,
    this.visitedHosts = const <String>[],
    this.failureCode,
    this.aborted = false,
  });

  final _Candidate? selected;
  final List<String> visitedHosts;
  final String? failureCode;
  final bool aborted;
}

/// 规则联网调度与官方更新控制器。
class RulesFeedScheduler extends ChangeNotifier {
  /// 创建调度器（默认依赖生产网关/状态文件/真实抓取器，仅测试注入替身）。
  RulesFeedScheduler({
    required this.gateway,
    RulesUpdateStateStore? store,
    SubscriptionFetcher? fetcher,
    Future<int> Function()? nowMsProvider,
    Future<void> Function(Duration)? delay,
    OfficialSeedBootstrap? seedBootstrap,
  }) : _store = store ?? RulesUpdateStateStore(),
       fetcher = fetcher ?? HttpSubscriptionFetcher(),
       _nowMsProvider =
           nowMsProvider ?? (() async => DateTime.now().millisecondsSinceEpoch),
       _delay = delay ?? Future<void>.delayed,
       _seedBootstrap = seedBootstrap ?? OfficialSeedBootstrap();

  /// 底层订阅写入边界。
  final OfficialRulesGateway gateway;

  /// 订阅抓取器。
  final SubscriptionFetcher fetcher;

  final RulesUpdateStateStore _store;
  final Future<int> Function() _nowMsProvider;
  final Future<void> Function(Duration) _delay;
  final OfficialSeedBootstrap _seedBootstrap;

  RulesUpdateState? _state;
  RulesUpdateLoadResult? _loadResult;
  bool _opBusy = false;
  int _withdrawInFlight = 0;
  Future<void> _stateQueue = Future<void>.value();
  Future<RulesUpdateState>? _ensureLoadedFuture;
  Future<OfficialSeedBootstrapResult>? _seedFuture;

  /// 当前内存状态（未载入前 null）。
  RulesUpdateState? get state => _state;

  /// 最近一次磁盘载入结果（损坏/迁移提示）。
  RulesUpdateLoadResult? get loadResult => _loadResult;

  /// 是否有检查/更新正在进行。
  bool get isBusy => _opBusy;

  Future<int> _nowMs() => _nowMsProvider();

  Future<T> _serializeState<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final next = _stateQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _stateQueue = next.catchError((_) {});
    return completer.future;
  }

  /// 载入状态（重入单飞；首次失败也回落默认，不抛出）。
  ///
  /// 并发调用共享同一 Future，避免旧磁盘结果覆盖已写入的内存态。
  Future<RulesUpdateState> ensureLoaded() {
    final existing = _state;
    if (existing != null) return Future<RulesUpdateState>.value(existing);
    final inFlight = _ensureLoadedFuture;
    if (inFlight != null) return inFlight;
    late final Future<RulesUpdateState> tracked;
    tracked = _loadInitialState().whenComplete(() {
      if (identical(_ensureLoadedFuture, tracked)) _ensureLoadedFuture = null;
    });
    _ensureLoadedFuture = tracked;
    return tracked;
  }

  Future<RulesUpdateState> _loadInitialState() async {
    try {
      final result = await _store.load();
      if (_state == null) {
        _loadResult = result;
        _state = result.state;
      }
    } catch (_) {
      if (_state == null) {
        _state = RulesUpdateState.defaults();
        _loadResult = RulesUpdateLoadResult(
          state: RulesUpdateState(),
          corrupt: true,
        );
      }
    }
    notifyListeners();
    return _state!;
  }

  Future<RulesUpdateState> _reloadFromDiskUnlocked() async {
    try {
      final result = await _store.load();
      _loadResult = result;
      _state = result.state;
    } catch (_) {
      _state = RulesUpdateState.defaults();
      _loadResult = RulesUpdateLoadResult(
        state: RulesUpdateState(),
        corrupt: true,
      );
    }
    notifyListeners();
    return _state!;
  }

  /// 强制从磁盘重新载入（经状态队列串行，避免与并发写竞争）。
  Future<RulesUpdateState> reloadFromDisk() =>
      _serializeState<RulesUpdateState>(_reloadFromDiskUnlocked);

  /// 安装随包官方 v2 种子（单飞；纯本地，不检查网络或同意）。
  ///
  /// 一次性标记 [OfficialPackState.seedBootstrapDone] 置位后直接返回
  /// `alreadyDone`（零 list/写/网络）。其它网络/归档操作占用时返回 `busy`。
  Future<OfficialSeedBootstrapResult> ensureOfficialSeedInstalled() {
    final inFlight = _seedFuture;
    if (inFlight != null) return inFlight;
    late final Future<OfficialSeedBootstrapResult> tracked;
    tracked = _runOfficialSeedBootstrap().whenComplete(() {
      if (identical(_seedFuture, tracked)) _seedFuture = null;
    });
    _seedFuture = tracked;
    return tracked;
  }

  Future<OfficialSeedBootstrapResult> _runOfficialSeedBootstrap() async {
    await ensureLoaded();
    if (_state!.official.seedBootstrapDone) {
      return const OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.alreadyDone,
      );
    }
    if (_opBusy) {
      return const OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.busy,
      );
    }
    _opBusy = true;
    notifyListeners();
    try {
      return await _installOfficialSeed();
    } finally {
      _opBusy = false;
      notifyListeners();
    }
  }

  Future<OfficialSeedBootstrapResult> _installOfficialSeed() async {
    List<SubscriptionEntry> entries;
    try {
      entries = await gateway.listSubscriptions();
    } catch (e) {
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.storageError,
        errorCode: _codeOrStorage(e),
      );
    }
    SubscriptionEntry? existing;
    for (final entry in entries) {
      if (entry.valid && entry.id == kOfficialPackId) {
        existing = entry;
        break;
      }
    }
    if (existing != null) {
      if (existing.sourceKind != 'link' ||
          !isOfficialSubscription(existing.id, existing.sourceUrl)) {
        // 合法 id 被非官方来源占用：不覆盖、不删、不写 marker，保留可重试。
        return const OfficialSeedBootstrapResult(
          OfficialSeedBootstrapOutcome.conflict,
          errorCode: 'official_id_source_conflict',
        );
      }
      return _adoptOfficial(existing);
    }
    final loaded = await _seedBootstrap.loadAndValidate();
    if (!loaded.ok) {
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.corrupt,
        errorCode: loaded.errorCode,
      );
    }
    final pack = loaded.pack!;
    List<int>? snapshot;
    try {
      snapshot = await gateway.readSubscriptionWrapperBytes(officialFileKey);
    } catch (e) {
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.storageError,
        errorCode: _codeOrStorage(e),
      );
    }
    var attemptedImport = false;
    try {
      attemptedImport = true;
      await gateway.importOfficialPack(
        packBytes: pack.bytes,
        displayName: kOfficialPackDisplayName,
        sourceUrl: officialUrl,
      );
      await gateway.reloadOfficialState();
      final after = await gateway.listSubscriptions();
      if (!_hasInstalledSeed(after, pack.parsed.version)) {
        await _rollbackSeedImport(snapshot, attemptedImport: attemptedImport);
        return const OfficialSeedBootstrapResult(
          OfficialSeedBootstrapOutcome.storageError,
          errorCode: 'seed_verify_failed',
        );
      }
    } catch (e) {
      await _rollbackSeedImport(snapshot, attemptedImport: attemptedImport);
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.storageError,
        errorCode: _codeOrStorage(e),
      );
    }
    final commitError = await _commitSeedInstalled(pack.parsed.version);
    if (commitError.isNotEmpty) {
      await _rollbackSeedImport(snapshot, attemptedImport: attemptedImport);
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.storageError,
        errorCode: commitError,
      );
    }
    return OfficialSeedBootstrapResult(
      OfficialSeedBootstrapOutcome.installed,
      version: pack.parsed.version,
    );
  }

  bool _hasInstalledSeed(List<SubscriptionEntry> entries, int version) {
    for (final entry in entries) {
      if (entry.fileKey == officialFileKey &&
          entry.valid &&
          entry.id == kOfficialPackId &&
          entry.sourceKind == 'link' &&
          isOfficialSubscription(entry.id, entry.sourceUrl) &&
          entry.version == version) {
        return true;
      }
    }
    return false;
  }

  bool _hasValidOfficial(List<SubscriptionEntry> entries) {
    for (final entry in entries) {
      if (entry.valid && entry.id == kOfficialPackId) return true;
    }
    return false;
  }

  Future<void> _rollbackSeedImport(
    List<int>? snapshot, {
    required bool attemptedImport,
  }) async {
    if (snapshot == null && !attemptedImport) return;
    try {
      if (snapshot != null) {
        await gateway.writeSubscriptionWrapperBytes(officialFileKey, snapshot);
      } else if (attemptedImport) {
        await gateway.deleteOfficialSubscription(kOfficialPackId);
      }
      await gateway.reloadOfficialState();
      if (snapshot != null) {
        final restored = await gateway.readSubscriptionWrapperBytes(
          officialFileKey,
        );
        if (restored == null || !_bytesEqual(restored, snapshot)) return;
        final entries = await gateway.listSubscriptions();
        if (_hasValidOfficial(entries)) {
          // 原快照若本身是合法官方则允许保留；本次仅在无有效官方时才导入，
          // 因此这里只作防御性检查，不要求文件不存在。
          return;
        }
      } else {
        final entries = await gateway.listSubscriptions();
        for (final entry in entries) {
          if (entry.fileKey == officialFileKey) return;
        }
        if (_hasValidOfficial(entries)) return;
      }
    } catch (_) {
      // 回滚尽力而为；下次启动见合法官方 wrapper 会 adopt，保持自愈。
    }
  }

  bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  String _codeOrStorage(Object error) {
    final code = errorCodeOf(error);
    return code.isEmpty ? 'storage_error' : code;
  }

  Future<OfficialSeedBootstrapResult> _adoptOfficial(
    SubscriptionEntry entry,
  ) async {
    final error = await _commitSeedState((RulesUpdateState latest) {
      if (latest.official.seedBootstrapDone) return null;
      final next = latest.copy();
      next.official.seedBootstrapDone = true;
      next.official.installed = true;
      next.official.firstImportPending = false;
      next.official.importedVersion = entry.version;
      return next;
    });
    if (error.isNotEmpty) {
      return OfficialSeedBootstrapResult(
        OfficialSeedBootstrapOutcome.storageError,
        errorCode: error,
      );
    }
    return OfficialSeedBootstrapResult(
      OfficialSeedBootstrapOutcome.alreadyOfficial,
      version: entry.version,
    );
  }

  Future<String> _commitSeedInstalled(int version) async {
    final now = await _nowMs();
    return _commitSeedState((RulesUpdateState latest) {
      if (latest.official.seedBootstrapDone) return null;
      final next = latest.copy();
      next.official.seedBootstrapDone = true;
      next.official.installed = true;
      next.official.firstImportPending = false;
      next.official.importedVersion = version;
      next.official.lastSuccessMs = now;
      next.official.appendHistory(
        OfficialUpdateHistoryEntry(
          atMs: now,
          result: 'imported',
          version: version,
          sourceHost: '',
        ),
      );
      return next;
    });
  }

  /// 在状态队列内基于最新 `_state` 合并种子字段并先落盘后发布。
  ///
  /// [merge] 返回 null 表示幂等无操作（不落盘）。成功返回空串，失败返回错误码；
  /// 落盘失败时内存态保持旧值，由调用方回滚 wrapper。
  Future<String> _commitSeedState(
    RulesUpdateState? Function(RulesUpdateState latest) merge,
  ) {
    final completer = Completer<String>();
    final next = _stateQueue.then((_) async {
      try {
        final latest = _state;
        if (latest == null) {
          completer.complete('storage_error');
          return;
        }
        final nextState = merge(latest);
        if (nextState == null) {
          completer.complete('');
          return;
        }
        await _store.save(nextState);
        _state = nextState;
        notifyListeners();
        completer.complete('');
      } catch (e) {
        completer.complete(_codeOrStorage(e));
      }
    });
    _stateQueue = next.catchError((_) {});
    return completer.future;
  }

  /// 串行执行官方归档恢复并重载内存态（不依赖调用方页面是否仍挂载）。
  Future<SubscriptionMutationResult> restoreOfficialArchive({
    required OfficialArchiveGateway archiveGateway,
    required int version,
  }) async {
    await ensureLoaded();
    if (_opBusy) throw const AutoSubException('busy');
    _opBusy = true;
    notifyListeners();
    try {
      return await _serializeState<SubscriptionMutationResult>(() async {
        final result = await archiveGateway.restoreOfficialSubscriptionArchive(
          packId: kOfficialPackId,
          version: version,
        );
        await _reloadFromDiskUnlocked();
        return result;
      });
    } finally {
      _opBusy = false;
      notifyListeners();
    }
  }

  Future<bool> _persist(RulesUpdateState next, {int? expectedGeneration}) =>
      _serializeState<bool>(() async {
        if (expectedGeneration != null) {
          if (_withdrawInFlight > 0) return false;
          final current = _state;
          if (current == null ||
              !current.hasCurrentConsent ||
              current.consentGeneration != expectedGeneration) {
            return false;
          }
        }
        _state = next;
        notifyListeners();
        await _store.save(next);
        return true;
      });

  bool get _gateEnabled => NetworkGate.instance.enabled;

  Future<bool> _guardNetwork() async {
    if (!_gateEnabled) return false;
    try {
      await NetworkGate.instance.guard();
      return true;
    } on NetworkDisabledException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 创建供第三方联网/更新使用的同意与代次复检守卫。
  ConsentGuard createConsentGuard({int? pinnedGeneration}) {
    final captured = pinnedGeneration ?? _state?.consentGeneration;
    return () async {
      if (!await _guardNetwork()) return 'network_disabled';
      if (_withdrawInFlight > 0) return 'withdrawn';
      final current = _state;
      if (current == null) return 'not_agreed';
      if (current.consentDecision == 'withdrawn') return 'withdrawn';
      if (!current.hasCurrentConsent) return 'not_agreed';
      if (captured != null && current.consentGeneration != captured) {
        return 'withdrawn';
      }
      return null;
    };
  }

  Future<bool> _active(int generation) async {
    if (!await _guardNetwork()) return false;
    if (_withdrawInFlight > 0) return false;
    final current = _state;
    return current != null &&
        current.hasCurrentConsent &&
        current.consentGeneration == generation;
  }

  String _inactiveOutcome() {
    if (!_gateEnabled) return 'network_disabled';
    final current = _state;
    if (current != null && current.consentDecision == 'withdrawn') {
      return 'withdrawn';
    }
    return 'not_agreed';
  }

  RulesFeedUpdateResult _inactiveResult() =>
      RulesFeedUpdateResult(outcome: _inactiveOutcome());

  String _preflightBlock() {
    if (!_gateEnabled) return 'network_disabled';
    final current = _state;
    if (current == null) return 'not_agreed';
    if (current.consentDecision == 'withdrawn') return 'withdrawn';
    if (!current.hasCurrentConsent) return 'not_agreed';
    return '';
  }

  /// 手动/同意后检查/更新官方订阅（绕过全局自动更新开关，但仍受同意/总开关约束）。
  Future<RulesFeedUpdateResult> checkOfficial({bool manual = false}) async {
    await ensureLoaded();
    try {
      final seed = await ensureOfficialSeedInstalled();
      if (seed.outcome == OfficialSeedBootstrapOutcome.busy) {
        return const RulesFeedUpdateResult(outcome: 'busy');
      }
    } catch (_) {
      return const RulesFeedUpdateResult(outcome: 'busy');
    }
    final block = _preflightBlock();
    if (block.isNotEmpty) return RulesFeedUpdateResult(outcome: block);
    if (_opBusy) return const RulesFeedUpdateResult(outcome: 'busy');
    _opBusy = true;
    notifyListeners();
    try {
      return await _executeOfficialCheck();
    } finally {
      _opBusy = false;
      notifyListeners();
    }
  }

  /// 手动检查/更新第三方订阅：串行回写 lastSuccessMs/失败退避并保留 wrapper 回滚守卫。
  Future<SubscriptionUpdateResult> checkThirdParty(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  }) async {
    await ensureLoaded();
    final id = entry.id;
    if (id == null) {
      return const SubscriptionUpdateResult.failed('invalid_pack');
    }
    final block = _preflightBlock();
    if (block.isNotEmpty) return SubscriptionUpdateResult.failed(block);
    if (_opBusy) return const SubscriptionUpdateResult.failed('busy');
    _opBusy = true;
    notifyListeners();
    try {
      final generation = _state!.consentGeneration;
      if (!await _guardNetwork()) {
        return const SubscriptionUpdateResult.failed('network_disabled');
      }
      if (!await _active(generation)) {
        return SubscriptionUpdateResult.failed(_inactiveOutcome());
      }
      List<int>? preWrapper;
      try {
        preWrapper = await gateway.readSubscriptionWrapperBytes(entry.fileKey);
      } catch (_) {
        preWrapper = null;
      }
      if (!await _active(generation)) {
        return SubscriptionUpdateResult.failed(_inactiveOutcome());
      }
      final guard = createConsentGuard(pinnedGeneration: generation);
      SubscriptionUpdateResult result;
      try {
        final raw = gateway;
        if (raw is ConsentAwareUpdateGateway) {
          final ConsentAwareUpdateGateway consentGateway =
              raw as ConsentAwareUpdateGateway;
          result = await consentGateway.updateSubscriptionWithConsent(
            entry,
            confirmAnchor: confirmAnchor,
            consentGuard: guard,
          );
        } else {
          result = await gateway.updateSubscription(
            entry,
            confirmAnchor: confirmAnchor,
          );
        }
      } catch (e) {
        final code = errorCodeOf(e);
        result = SubscriptionUpdateResult.failed(
          code.isEmpty ? 'storage_error' : code,
        );
      }
      if (!await _active(generation)) {
        await _restoreWrapper(entry.fileKey, preWrapper);
        return SubscriptionUpdateResult.failed(_inactiveOutcome());
      }
      final now = await _nowMs();
      if (!await _active(generation)) {
        await _restoreWrapper(entry.fileKey, preWrapper);
        return SubscriptionUpdateResult.failed(_inactiveOutcome());
      }
      final current = _state!;
      final sub = current.subscriptionFor(id);
      switch (result.outcome) {
        case UpdateOutcome.updated:
        case UpdateOutcome.upToDate:
          final next = current.copy();
          next.subscriptions[id] = sub.copyWith(
            autoUpdate: sub.autoUpdate,
            lastAttemptMs: now,
            lastSuccessMs: now,
            failureCount: 0,
            nextRetryMs: rulesFeedNormalNextMs(now, id),
            lastErrorCode: '',
          );
          final saved = await _persist(next, expectedGeneration: generation);
          if (!saved) {
            await _restoreWrapper(entry.fileKey, preWrapper);
            return SubscriptionUpdateResult.failed(_inactiveOutcome());
          }
          return result;
        case UpdateOutcome.cancelled:
          return result;
        case UpdateOutcome.failed:
          final code = result.errorCode ?? 'storage_error';
          if (code == 'network_disabled' ||
              code == 'withdrawn' ||
              code == 'not_agreed') {
            return result;
          }
          final next = current.copy();
          final nextCount = sub.failureCount + 1;
          next.subscriptions[id] = sub.copyWith(
            autoUpdate: sub.autoUpdate,
            lastAttemptMs: now,
            lastSuccessMs: sub.lastSuccessMs,
            failureCount: nextCount,
            nextRetryMs: rulesFeedErrorRetryable(code)
                ? now + rulesFeedBackoffMs(nextCount)
                : 0,
            lastErrorCode: code,
          );
          final saved = await _persist(next, expectedGeneration: generation);
          if (!saved) {
            return SubscriptionUpdateResult.failed(_inactiveOutcome());
          }
          return result;
      }
    } finally {
      _opBusy = false;
      notifyListeners();
    }
  }

  /// 应用启动：处理到期检查（首次待导入优先重试）。
  Future<int> onLaunch() => runDue(isResume: false);

  /// 应用回前台：处理到期检查。
  Future<int> onResume() => runDue(isResume: true);

  /// 回调当前到期的官方/第三方自动更新（最多 3 个，间隔 ≥3s）。
  Future<int> runDue({bool isResume = false}) async {
    await ensureLoaded();
    try {
      final seed = await ensureOfficialSeedInstalled();
      if (seed.outcome == OfficialSeedBootstrapOutcome.busy) return 0;
    } catch (_) {
      return 0;
    }
    if (!_gateEnabled) return 0;
    final initial = _state!;
    if (!initial.hasCurrentConsent) return 0;
    if (!initial.autoUpdate) return 0;
    if (_opBusy) return 0;
    _opBusy = true;
    notifyListeners();
    try {
      final gen = initial.consentGeneration;
      if (!await _guardNetwork()) return 0;
      if (!await _active(gen)) return 0;
      final now = await _nowMs();
      // 先读取实际订阅 wrapper 并 fail-closed：无法列出/验证时不做任何自动更新（B8）。
      List<SubscriptionEntry> entries;
      try {
        entries = await gateway.listSubscriptions();
      } catch (_) {
        return 0;
      }
      if (!await _active(gen)) return 0;
      SubscriptionEntry? officialEntry;
      for (final entry in entries) {
        if (entry.id == kOfficialPackId) {
          officialEntry = entry;
          break;
        }
      }
      final items = <_DueItem>[];
      final officialSub = initial.subscriptionFor(kOfficialPackId);
      final bool officialWrapperOk = officialEntry != null
          ? officialEntry.valid &&
                officialEntry.enabled &&
                isOfficialSubscription(
                  officialEntry.id,
                  officialEntry.sourceUrl,
                )
          : (!initial.official.installed &&
                initial.official.firstImportPending);
      final officialEligible =
          officialSub.autoUpdate &&
          officialWrapperOk &&
          (initial.official.firstImportPending || initial.official.installed);
      if (officialEligible) {
        final due = rulesFeedNextDueMs(
          packId: kOfficialPackId,
          nowMs: now,
          lastAttemptMs: initial.lastAttemptMs,
          lastSuccessMs: initial.lastSuccessMs,
          failureCount: initial.failureCount,
          nextRetryMs: initial.nextRetryMs,
          firstImportPending: initial.official.firstImportPending,
        );
        if (now >= due) {
          items.add(
            _DueItem(
              sortKey: initial.official.firstImportPending ? -1 : due,
              official: true,
              entry: null,
            ),
          );
        }
      }
      for (final entry in entries) {
        final id = entry.id;
        if (id == null ||
            id == kOfficialPackId ||
            !entry.valid ||
            !entry.enabled ||
            !entryHasUpdateAddress(entry)) {
          continue;
        }
        final sub = initial.subscriptionFor(id);
        if (!sub.autoUpdate) continue;
        final due = rulesFeedNextDueMs(
          packId: id,
          nowMs: now,
          lastAttemptMs: sub.lastAttemptMs,
          lastSuccessMs: sub.lastSuccessMs,
          failureCount: sub.failureCount,
          nextRetryMs: sub.nextRetryMs,
        );
        if (now >= due) {
          items.add(_DueItem(sortKey: due, official: false, entry: entry));
        }
      }
      items.sort((_DueItem a, _DueItem b) {
        final c = a.sortKey.compareTo(b.sortKey);
        if (c != 0) return c;
        if (a.official != b.official) return a.official ? -1 : 1;
        return 0;
      });
      final batch = items.take(kRulesFeedResumeMaxDue).toList(growable: false);
      var processed = 0;
      int? previousStartMs;
      for (final item in batch) {
        if (!await _active(gen)) break;
        final startNow = await _nowMs();
        if (previousStartMs != null) {
          final elapsed = startNow - previousStartMs;
          final waitMs = kRulesFeedMinGap.inMilliseconds - elapsed;
          if (waitMs > 0) {
            await _delay(Duration(milliseconds: waitMs));
          }
        }
        if (!await _active(gen)) break;
        previousStartMs = await _nowMs();
        if (item.official) {
          final result = await _executeOfficialCheck();
          processed++;
          if (result.outcome == 'network_disabled' ||
              result.outcome == 'withdrawn' ||
              result.outcome == 'not_agreed') {
            break;
          }
        } else if (item.entry != null) {
          await _runThirdPartyAutoUpdate(item.entry!, gen);
          processed++;
        }
      }
      return processed;
    } finally {
      _opBusy = false;
      notifyListeners();
    }
  }

  Future<void> _runThirdPartyAutoUpdate(
    SubscriptionEntry entry,
    int generation,
  ) async {
    final id = entry.id;
    if (id == null) return;
    if (!await _active(generation)) return;
    List<int>? preWrapper;
    try {
      preWrapper = await gateway.readSubscriptionWrapperBytes(entry.fileKey);
    } catch (_) {
      preWrapper = null;
    }
    if (!await _active(generation)) return;
    final guard = createConsentGuard(pinnedGeneration: generation);
    SubscriptionUpdateResult result;
    try {
      final raw = gateway;
      if (raw is ConsentAwareUpdateGateway) {
        final ConsentAwareUpdateGateway consentGateway =
            raw as ConsentAwareUpdateGateway;
        result = await consentGateway.updateSubscriptionWithConsent(
          entry,
          confirmAnchor: (UpdateAnchorPrompt _) async => false,
          consentGuard: guard,
        );
      } else {
        result = await gateway.updateSubscription(
          entry,
          confirmAnchor: (UpdateAnchorPrompt _) async => false,
        );
      }
    } catch (e) {
      result = SubscriptionUpdateResult.failed(errorCodeOf(e));
    }
    if (!await _active(generation)) {
      await _restoreWrapper(entry.fileKey, preWrapper);
      return;
    }
    final now = await _nowMs();
    if (!await _active(generation)) {
      await _restoreWrapper(entry.fileKey, preWrapper);
      return;
    }
    final current = _state!;
    final sub = current.subscriptionFor(id);
    final next = current.copy();
    switch (result.outcome) {
      case UpdateOutcome.updated:
      case UpdateOutcome.upToDate:
        next.subscriptions[id] = sub.copyWith(
          autoUpdate: sub.autoUpdate,
          lastAttemptMs: now,
          lastSuccessMs: now,
          failureCount: 0,
          nextRetryMs: rulesFeedNormalNextMs(now, id),
          lastErrorCode: '',
        );
        final saved = await _persist(next, expectedGeneration: generation);
        if (!saved) {
          await _restoreWrapper(entry.fileKey, preWrapper);
        }
      case UpdateOutcome.cancelled:
        break;
      case UpdateOutcome.failed:
        final code = result.errorCode ?? 'storage_error';
        if (code == 'network_disabled' ||
            code == 'withdrawn' ||
            code == 'not_agreed') {
          break;
        }
        final nextCount = sub.failureCount + 1;
        next.subscriptions[id] = sub.copyWith(
          autoUpdate: sub.autoUpdate,
          lastAttemptMs: now,
          lastSuccessMs: sub.lastSuccessMs,
          failureCount: nextCount,
          nextRetryMs: rulesFeedErrorRetryable(code)
              ? now + rulesFeedBackoffMs(nextCount)
              : 0,
          lastErrorCode: code,
        );
        await _persist(next, expectedGeneration: generation);
    }
  }

  Future<void> _restoreWrapper(String fileKey, List<int>? bytes) async {
    if (bytes != null) {
      try {
        await gateway.writeSubscriptionWrapperBytes(fileKey, bytes);
      } catch (_) {
        // 回滚失败不覆盖原错误；磁盘内容留待下次更新校验。
      }
    }
    try {
      await gateway.reloadOfficialState();
    } catch (_) {
      // 刷新快照失败不影响回滚语义。
    }
  }

  Future<_FetchOutcome> _fetchOfficialCandidates(int generation) async {
    final candidates = <_Candidate>[];
    final visitedHosts = <String>[];
    String? lastValidationError;
    for (final url in kOfficialFeedUrls) {
      if (!await _active(generation)) {
        return _FetchOutcome(visitedHosts: visitedHosts, aborted: true);
      }
      final host = hostOfUrl(url) ?? '';
      visitedHosts.add(host);
      FetchedBytes fetched;
      try {
        fetched = await fetcher.fetch(url);
      } catch (_) {
        fetched = const FetchedBytes(errorCode: 'network_error');
      }
      if (!await _active(generation)) {
        return _FetchOutcome(visitedHosts: visitedHosts, aborted: true);
      }
      final err = fetchErrorCode(fetched);
      if (err != null) continue;
      ParsedPack parsed;
      try {
        parsed = parseSubscriptionPack(fetched.bytes);
      } on AutoSubException catch (e) {
        lastValidationError = e.code;
        continue;
      } catch (_) {
        lastValidationError = 'invalid_json';
        continue;
      }
      if (parsed.id != kOfficialPackId) {
        lastValidationError = 'id_mismatch';
        continue;
      }
      if (parsed.version <= 0) {
        lastValidationError = 'invalid_json';
        continue;
      }
      final sha = packSha256Of(parsed.raw);
      candidates.add(
        _Candidate(
          version: parsed.version,
          sha256: sha,
          bytes: fetched.bytes,
          parsed: parsed,
          host: host,
        ),
      );
    }
    if (candidates.isEmpty) {
      return _FetchOutcome(
        visitedHosts: visitedHosts,
        failureCode: lastValidationError ?? 'official_mirrors_unreachable',
      );
    }
    final byVersion = <int, List<_Candidate>>{};
    for (final c in candidates) {
      byVersion.putIfAbsent(c.version, () => <_Candidate>[]).add(c);
    }
    for (final group in byVersion.values) {
      final shas = group.map((_Candidate c) => c.sha256).toSet();
      if (shas.length > 1) {
        return _FetchOutcome(
          visitedHosts: visitedHosts,
          failureCode: 'official_mirror_inconsistent',
        );
      }
    }
    final highestVersion = byVersion.keys.reduce(
      (int a, int b) => a > b ? a : b,
    );
    final selected = byVersion[highestVersion]!.first;
    return _FetchOutcome(selected: selected, visitedHosts: visitedHosts);
  }

  Future<RulesFeedUpdateResult> _executeOfficialCheck() async {
    final initial = _state;
    if (initial == null) {
      return const RulesFeedUpdateResult(outcome: 'not_agreed');
    }
    final generation = initial.consentGeneration;
    if (!await _guardNetwork()) {
      return const RulesFeedUpdateResult(outcome: 'network_disabled');
    }
    if (!await _active(generation)) return _inactiveResult();

    final fetched = await _fetchOfficialCandidates(generation);
    if (fetched.aborted) return _inactiveResult();
    if (fetched.failureCode != null) {
      return _recordOfficialFailure(
        generation: generation,
        code: fetched.failureCode!,
        visitedHosts: fetched.visitedHosts,
      );
    }
    final candidate = fetched.selected!;
    final visitedHosts = fetched.visitedHosts;
    if (!await _active(generation)) return _inactiveResult();

    List<SubscriptionEntry> entries;
    try {
      entries = await gateway.listSubscriptions();
    } catch (_) {
      return _recordOfficialFailure(
        generation: generation,
        code: 'storage_error',
        visitedHosts: visitedHosts,
        candidateVersion: candidate.version,
      );
    }
    if (!await _active(generation)) return _inactiveResult();

    SubscriptionEntry? existing;
    for (final entry in entries) {
      if (entry.valid && entry.id == kOfficialPackId) {
        existing = entry;
        break;
      }
    }
    if (existing != null &&
        (existing.sourceKind != 'link' ||
            !isOfficialSubscription(existing.id, existing.sourceUrl))) {
      return _recordOfficialFailure(
        generation: generation,
        code: 'official_id_source_conflict',
        visitedHosts: visitedHosts,
        candidateVersion: candidate.version,
      );
    }

    List<int>? preWrapper;
    String? localSha;
    if (existing != null) {
      try {
        preWrapper = await gateway.readSubscriptionWrapperBytes(
          existing.fileKey,
        );
      } catch (_) {
        return _recordOfficialFailure(
          generation: generation,
          code: 'storage_error',
          visitedHosts: visitedHosts,
          candidateVersion: candidate.version,
        );
      }
      if (!await _active(generation)) return _inactiveResult();
      localSha = preWrapper == null ? null : wrapperPackSha256(preWrapper);
    }
    final localVersion = existing?.version ?? 0;
    if (existing != null &&
        candidate.version == localVersion &&
        localSha != null &&
        localSha != candidate.sha256) {
      return _recordOfficialFailure(
        generation: generation,
        code: 'official_mirror_inconsistent',
        visitedHosts: visitedHosts,
        candidateVersion: candidate.version,
      );
    }

    Future<void> rollback() async {
      if (existing != null) {
        await _restoreWrapper(existing.fileKey, preWrapper);
      } else {
        try {
          await gateway.deleteOfficialSubscription(kOfficialPackId);
        } catch (_) {}
        try {
          await gateway.reloadOfficialState();
        } catch (_) {}
      }
    }

    if (existing != null && candidate.version < localVersion) {
      // 所有合法候选均低于本地版本：按成功 up_to_date，防降级、清退避、不记错误。
      return _recordOfficialSuccess(
        generation: generation,
        result: 'up_to_date',
        historyVersion: candidate.version,
        importedVersion: localVersion,
        sourceHost: candidate.host,
        visitedHosts: visitedHosts,
      );
    }

    if (existing != null && candidate.version == localVersion) {
      return _recordOfficialSuccess(
        generation: generation,
        result: 'up_to_date',
        historyVersion: candidate.version,
        importedVersion: localVersion,
        sourceHost: candidate.host,
        visitedHosts: visitedHosts,
      );
    }

    // 首次导入或严格前进更新。
    final isNew = existing == null;
    try {
      if (isNew) {
        await gateway.importOfficialPack(
          packBytes: candidate.bytes,
          displayName: kOfficialPackDisplayName,
          sourceUrl: officialUrl,
        );
      } else {
        await gateway.replaceOfficialPack(candidate.bytes);
      }
    } catch (e) {
      final code = errorCodeOf(e);
      if (!await _active(generation)) {
        await rollback();
        return _inactiveResult();
      }
      await rollback();
      return _recordOfficialFailure(
        generation: generation,
        code: code.isEmpty ? 'storage_error' : code,
        visitedHosts: visitedHosts,
        candidateVersion: candidate.version,
      );
    }
    if (!await _active(generation)) {
      await rollback();
      return _inactiveResult();
    }
    try {
      await gateway.reloadOfficialState();
    } catch (e) {
      final code = errorCodeOf(e);
      if (!await _active(generation)) {
        await rollback();
        return _inactiveResult();
      }
      await rollback();
      return _recordOfficialFailure(
        generation: generation,
        code: code.isEmpty ? 'storage_error' : code,
        visitedHosts: visitedHosts,
        candidateVersion: candidate.version,
      );
    }
    if (!await _active(generation)) {
      await rollback();
      return _inactiveResult();
    }
    final result = await _recordOfficialSuccess(
      generation: generation,
      result: isNew ? 'imported' : 'updated',
      historyVersion: candidate.version,
      importedVersion: candidate.version,
      sourceHost: candidate.host,
      visitedHosts: visitedHosts,
      rollbackOnInactive: rollback,
    );
    if (!result.isSuccess) {
      // 极窄竞态：复检时已撤回/总开关关闭；rollbackOnInactive 已恢复。
    }
    return result;
  }

  Future<RulesFeedUpdateResult> _recordOfficialSuccess({
    required int generation,
    required String result,
    required int historyVersion,
    required int importedVersion,
    required String sourceHost,
    required List<String> visitedHosts,
    Future<void> Function()? rollbackOnInactive,
  }) async {
    if (!await _active(generation)) {
      if (rollbackOnInactive != null) await rollbackOnInactive();
      return _inactiveResult();
    }
    final now = await _nowMs();
    if (!await _active(generation)) {
      if (rollbackOnInactive != null) await rollbackOnInactive();
      return _inactiveResult();
    }
    final current = _state!;
    final next = current.copy();
    next.lastAttemptMs = now;
    next.lastSuccessMs = now;
    next.failureCount = 0;
    next.nextRetryMs = rulesFeedNormalNextMs(now, kOfficialPackId);
    next.lastErrorCode = '';
    next.official.installed = true;
    next.official.firstImportPending = false;
    next.official.seedBootstrapDone = true;
    next.official.importedVersion = importedVersion;
    next.official.lastSuccessMs = now;
    next.official.appendHistory(
      OfficialUpdateHistoryEntry(
        atMs: now,
        result: result,
        version: historyVersion,
        errorCode: '',
        sourceHost: sourceHost,
        visitedHosts: List<String>.of(visitedHosts),
      ),
    );
    final sub = next.subscriptionFor(kOfficialPackId);
    next.subscriptions[kOfficialPackId] = sub.copyWith(
      autoUpdate: sub.autoUpdate,
      lastAttemptMs: now,
      lastSuccessMs: now,
      failureCount: 0,
      nextRetryMs: next.nextRetryMs,
      lastErrorCode: '',
    );
    final saved = await _persist(next, expectedGeneration: generation);
    if (!saved) {
      if (rollbackOnInactive != null) await rollbackOnInactive();
      return _inactiveResult();
    }
    return RulesFeedUpdateResult(
      outcome: result,
      version: historyVersion,
      sourceHost: sourceHost,
      visitedHosts: visitedHosts,
    );
  }

  Future<RulesFeedUpdateResult> _recordOfficialFailure({
    required int generation,
    required String code,
    required List<String> visitedHosts,
    int? candidateVersion,
  }) async {
    if (!await _active(generation)) return _inactiveResult();
    final now = await _nowMs();
    if (!await _active(generation)) return _inactiveResult();
    final current = _state!;
    final next = current.copy();
    final nextCount = current.failureCount + 1;
    next.lastAttemptMs = now;
    next.failureCount = nextCount;
    next.lastErrorCode = code;
    next.nextRetryMs = rulesFeedErrorRetryable(code)
        ? now + rulesFeedBackoffMs(nextCount)
        : 0;
    next.official.appendHistory(
      OfficialUpdateHistoryEntry(
        atMs: now,
        result: 'failed',
        version: candidateVersion,
        errorCode: code,
        sourceHost: '',
        visitedHosts: List<String>.of(visitedHosts),
      ),
    );
    if (!next.official.installed) {
      next.official.firstImportPending = true;
    }
    final sub = next.subscriptionFor(kOfficialPackId);
    next.subscriptions[kOfficialPackId] = sub.copyWith(
      autoUpdate: sub.autoUpdate,
      lastAttemptMs: now,
      lastSuccessMs: sub.lastSuccessMs,
      failureCount: sub.failureCount + 1,
      nextRetryMs: next.nextRetryMs,
      lastErrorCode: code,
    );
    final saved = await _persist(next, expectedGeneration: generation);
    if (!saved) return _inactiveResult();
    return RulesFeedUpdateResult(
      outcome: 'failed',
      errorCode: code,
      version: candidateVersion,
      sourceHost: '',
      visitedHosts: visitedHosts,
    );
  }

  /// 写入同意（先检查总开关，再原子落盘并尝试自动导入/检查）。
  ///
  /// 总开关关闭时零写入、零网络，原样返回当前状态（B5）。
  Future<RulesUpdateState> acceptConsent({bool triggerImport = true}) async {
    await ensureLoaded();
    if (!_gateEnabled) return _state!;
    final now = await _nowMs();
    if (!_gateEnabled) return _state!;
    final saved = await _serializeState<RulesUpdateState>(() async {
      if (!_gateEnabled) return _state!;
      final next = _state!.withConsentAgreed(now, kRulesFeedConsentVersion);
      _state = next;
      notifyListeners();
      await _store.save(next);
      return next;
    });
    if (triggerImport && saved.hasCurrentConsent && _gateEnabled) {
      await checkOfficial();
    }
    return _state!;
  }

  /// 写入拒绝（当前版本不再自动弹窗；总开关关闭时零写入、零网络）。
  Future<RulesUpdateState> declineConsent() async {
    await ensureLoaded();
    if (!_gateEnabled) return _state!;
    final now = await _nowMs();
    if (!_gateEnabled) return _state!;
    return _serializeState<RulesUpdateState>(() async {
      if (!_gateEnabled) return _state!;
      final next = _state!.withConsentDeclined(now, kRulesFeedConsentVersion);
      _state = next;
      notifyListeners();
      await _store.save(next);
      return next;
    });
  }

  /// 撤回规则联网同意（代次递增；不删除 last-good/历史；在途请求立即作废）。
  Future<RulesUpdateState> withdrawConsent() async {
    _withdrawInFlight++;
    try {
      await ensureLoaded();
      final now = await _nowMs();
      return await _serializeState<RulesUpdateState>(() async {
        final next = _state!.withConsentWithdrawn(now);
        _state = next;
        notifyListeners();
        await _store.save(next);
        return next;
      });
    } finally {
      _withdrawInFlight--;
    }
  }

  /// 全局自动更新开关（只影响定时检查，不影响手动检查/不撤回同意）。
  Future<void> setAutoUpdate(bool enabled) async {
    await ensureLoaded();
    await _serializeState<void>(() async {
      final next = _state!.copy()..autoUpdate = enabled;
      _state = next;
      notifyListeners();
      await _store.save(next);
    });
  }

  /// 单订阅自动更新开关。
  Future<void> setSubscriptionAutoUpdate(String packId, bool enabled) async {
    await ensureLoaded();
    await _serializeState<void>(() async {
      final next = _state!.copy();
      final sub = next.subscriptionFor(packId);
      next.subscriptions[packId] = sub.copyWith(autoUpdate: enabled);
      _state = next;
      notifyListeners();
      await _store.save(next);
    });
  }
}

class _DueItem {
  const _DueItem({
    required this.sortKey,
    required this.official,
    required this.entry,
  });

  final int sortKey;
  final bool official;
  final SubscriptionEntry? entry;
}

/// 与 Rust `subscription.rs::canonical_json` 一致的压缩 JSON 序列化
/// （保留解析顺序、无空白、\n/\r/\t 短转义、其余控制字符 \u00xx）。
String canonicalPackJson(Object? value) {
  final out = StringBuffer();
  void write(Object? v) {
    if (v == null) {
      out.write('null');
    } else if (v is bool) {
      out.write(v ? 'true' : 'false');
    } else if (v is num) {
      out.write(v.toString());
    } else if (v is String) {
      out.write('"');
      for (final rune in v.runes) {
        if (rune == 0x22) {
          out.write('\\"');
        } else if (rune == 0x5c) {
          out.write('\\\\');
        } else if (rune == 0x0a) {
          out.write('\\n');
        } else if (rune == 0x0d) {
          out.write('\\r');
        } else if (rune == 0x09) {
          out.write('\\t');
        } else if (rune < 0x20) {
          out.write('\\u');
          out.write(rune.toRadixString(16).padLeft(4, '0'));
        } else {
          out.writeCharCode(rune);
        }
      }
      out.write('"');
    } else if (v is List) {
      out.write('[');
      for (var i = 0; i < v.length; i++) {
        if (i > 0) out.write(',');
        write(v[i]);
      }
      out.write(']');
    } else if (v is Map) {
      out.write('{');
      var first = true;
      for (final entry in v.entries) {
        if (!first) out.write(',');
        first = false;
        write('${entry.key}');
        out.write(':');
        write(entry.value);
      }
      out.write('}');
    } else {
      throw ArgumentError('unsupported json value');
    }
  }

  write(value);
  return out.toString();
}

/// 规则包规范化 SHA-256（与 wrapper 顶层 `packSha256` 口径一致）。
String packSha256Of(Map<String, dynamic> raw) =>
    _sha256Hex(utf8.encode(canonicalPackJson(raw)));

RulesFeedScheduler? _sharedRulesFeedScheduler;

/// 进程共享的规则联网调度器（生产默认使用真实订阅网关与状态文件）。
RulesFeedScheduler get rulesFeedScheduler => _sharedRulesFeedScheduler ??=
    RulesFeedScheduler(gateway: BridgeAutoSubscriptionGateway());

/// 测试注入/复位共享调度器（避免真实文件/网络）。
@visibleForTesting
void overrideRulesFeedSchedulerForTest(RulesFeedScheduler? scheduler) {
  _sharedRulesFeedScheduler = scheduler;
}

String _sha256Hex(List<int> bytes) =>
    AlipanClient.sha256Bytes(bytes)
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
