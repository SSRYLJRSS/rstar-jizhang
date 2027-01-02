// 统一备份调度（B3b）：单飞 + 与 RecoveryCoordinator 互斥 + NetworkGate/仅
// Wi-Fi 门控；编排本地、阿里云盘、WebDAV 目标；进 App 按统一间隔检查，
// 手动立即备份不受间隔/防抖限制。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../backup_network_policy.dart';
import '../backup_service.dart';
import '../backup_settings.dart';
import '../db.dart';
import '../network_gate.dart';
import '../rust/api.dart';
import 'alipan.dart';
import 'alipan_cloud.dart';
import 'backup_quick_sync.dart';
import 'cloud_restore_temp.dart';
import 'photo_sync.dart' show CloudFile;
import 'recovery_coordinator.dart';
import 'webdav_backend.dart';
import 'webdav_credentials.dart';

/// 备份目标类型。
enum BackupTargetKind {
  /// 本机备份目录（离线可用，不受网络限制）。
  local,

  /// 阿里云盘 `v5/`。
  alipan,

  /// WebDAV `v5/`。
  webdav,
}

/// 单个目标的自动执行结果。
class BackupTargetOutcome {
  /// 创建。
  const BackupTargetOutcome({
    required this.target,
    this.attempted = false,
    this.succeeded = false,
    this.skipped = false,
    this.needsWifiConfirmation = false,
    this.error = '',
    this.uploadedName = '',
  });

  /// 目标。
  final BackupTargetKind target;

  /// 是否实际尝试。
  final bool attempted;

  /// 是否成功。
  final bool succeeded;

  /// 是否跳过（未开启/退避/网络门控/未配置等）。
  final bool skipped;

  /// 是否等待 Wi-Fi 确认。
  final bool needsWifiConfirmation;

  /// 错误文本/码（空 = 无错误）。
  final String error;

  /// 上传成功的云端文件名。
  final String uploadedName;
}

/// 一次自动调度结果。
class BackupRunResult {
  /// 创建。
  const BackupRunResult({
    this.skippedRecovery = false,
    this.skippedDisabled = false,
    this.skippedInterval = false,
    this.skippedDebounce = false,
    this.clockRollback = false,
    this.attemptedAtMs = 0,
    this.outcomes = const <BackupTargetOutcome>[],
    this.quickSync,
  });

  /// 恢复进行中，未执行。
  final bool skippedRecovery;

  /// 自动备份关闭，未执行。
  final bool skippedDisabled;

  /// 未到统一间隔。
  final bool skippedInterval;

  /// 5 分钟防抖窗口内。
  final bool skippedDebounce;

  /// 系统时钟回拨导致保守跳过。
  final bool clockRollback;

  /// 本次记录的尝试时间（毫秒；未执行=0）。
  final int attemptedAtMs;

  /// 各目标结果。
  final List<BackupTargetOutcome> outcomes;

  /// 启动/回前台时附带的快速同步检查结果。
  final QuickSyncCheckResult? quickSync;

  /// 是否有任一目标成功（含本地）。
  bool get anySucceeded => outcomes.any((o) => o.succeeded);

  /// 是否记录了自动尝试（走过防抖/间隔门）。
  bool get didAttempt => attemptedAtMs > 0;

  /// 快速同步是否存在等待用户二选一的云端变化。
  bool get needsUserChoice => quickSync?.needsUserChoice ?? false;
}

/// 一次手动备份结果。
class ManualBackupResult {
  /// 创建。
  const ManualBackupResult({
    required this.target,
    this.succeeded = false,
    this.skipped = false,
    this.needsWifiConfirmation = false,
    this.error = '',
    this.uploadedName = '',
  });

  /// 目标。
  final BackupTargetKind target;

  /// 是否成功。
  final bool succeeded;

  /// 是否跳过。
  final bool skipped;

  /// 移动网络下是否需要显式确认（UI 弹窗后以 allowCellular=true 重试）。
  final bool needsWifiConfirmation;

  /// 错误文本。
  final String error;

  /// 上传成功文件名。
  final String uploadedName;
}

/// 快速同步单目标检查结果。
class QuickSyncTargetResult {
  /// 创建。
  const QuickSyncTargetResult({
    required this.targetId,
    required this.result,
    this.cloudEmptied = false,
  });

  /// `alipan` / `webdav`。
  final String targetId;

  /// 决策结果。
  final QuickSyncResult result;

  /// 本机仍持有旧游标、但远端快照列表为空（NB2 提示态）。
  final bool cloudEmptied;
}

/// 一次快速同步入口检查结果（可由 B4 UI 监听/读取）。
class QuickSyncCheckResult {
  /// 创建。
  const QuickSyncCheckResult({
    this.results = const <QuickSyncTargetResult>[],
    this.skipped = false,
  });

  /// 各目标决策。
  final List<QuickSyncTargetResult> results;

  /// 是否因开关/网络门控跳过。
  final bool skipped;

  /// 是否任一目标需要用户二选一。
  bool get needsUserChoice =>
      results.any((r) => r.result.action == QuickSyncAction.needsUserChoice);

  /// 是否任一目标出现「云端被清空但游标仍指向旧快照」。
  bool get hasCloudEmptied => results.any((r) => r.cloudEmptied);

  /// 需要用户选择的第一个结果。
  QuickSyncTargetResult? get firstChoice {
    for (final r in results) {
      if (r.result.action == QuickSyncAction.needsUserChoice) return r;
    }
    return null;
  }
}

/// 统一备份调度器。
class BackupCoordinator {
  BackupCoordinator._();

  /// 进程内单例。
  static final BackupCoordinator instance = BackupCoordinator._();

  static const Duration _kDefaultQuickSyncDebounce = Duration(seconds: 6);

  Future<BackupRunResult>? _autoInFlight;
  Future<QuickSyncCheckResult?>? _quickSyncInFlight;
  Timer? _quickSyncDebounceTimer;
  Completer<QuickSyncCheckResult?>? _quickSyncDebounceCompleter;

  /// 连续记账保存触发快速同步时的合并防抖窗口。
  @visibleForTesting
  Duration quickSyncDebounceWindow = _kDefaultQuickSyncDebounce;

  /// 最近一次快速同步需要用户二选一的状态（B4 UI 可监听）。
  final ValueNotifier<QuickSyncCheckResult?> quickSyncState =
      ValueNotifier<QuickSyncCheckResult?>(null);

  /// 测试缝。
  @visibleForTesting
  Future<BackupSettings> Function()? debugLoadSettings;
  @visibleForTesting
  Future<void> Function()? debugEnsureReady;
  @visibleForTesting
  int Function()? debugNowMs;
  @visibleForTesting
  Future<bool> Function()? debugLocalAuto;
  @visibleForTesting
  Future<CloudAutoOutcome> Function(BackupSettings settings, bool instant)?
  debugAlipanAuto;
  @visibleForTesting
  Future<List<CloudFile>> Function()? debugWebDavList;
  @visibleForTesting
  Future<CloudUploadOutcome> Function({required bool auto})? debugWebDavUpload;
  @visibleForTesting
  Future<void> Function()? debugQuickSyncUploadAlipan;
  @visibleForTesting
  Future<void> Function()? debugQuickSyncUploadWebDav;
  @visibleForTesting
  Future<List<CloudFile>> Function()? debugQuickSyncAlipanList;
  @visibleForTesting
  Future<String?> Function(String name)? debugAlipanMetaReader;
  @visibleForTesting
  Future<String?> Function(String name)? debugWebDavMetaReader;
  @visibleForTesting
  Future<CloudUploadOutcome> Function(BackupTargetKind target)?
  debugManualCloudUpload;

  int _nowMs() => debugNowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;

  Future<BackupSettings> _loadSettings() =>
      debugLoadSettings?.call() ?? BackupSettingsStore.load();

  Future<void> _ensureReady() async {
    final override = debugEnsureReady;
    if (override != null) {
      await override();
      return;
    }
    await ensureDb();
    await BackupService.migrateLegacyCloudError();
    await BackupSettingsStore.ensureMigratedOnce();
    unawaited(CloudRestoreTemp.cleanStale());
  }

  Future<bool> _networkAllowed() async {
    try {
      await NetworkGate.instance.guard();
      return true;
    } on NetworkDisabledException {
      return false;
    }
  }

  /// App 启动/回前台自动备份入口：按统一间隔检查；单飞 + 恢复互斥。
  ///
  /// 同一时刻重复调用返回同一个在途 Future；恢复进行中直接跳过。
  Future<BackupRunResult> runAuto({bool force = false}) {
    final existing = _autoInFlight;
    if (existing != null) return existing;
    if (RecoveryCoordinator.instance.inProgress) {
      return Future<BackupRunResult>.value(
        const BackupRunResult(skippedRecovery: true),
      );
    }
    final run = RecoveryCoordinator.instance.runExclusive(
      () => _runAutoInner(force: force),
    );
    _autoInFlight = run;
    unawaited(
      run.then<void>((_) {}, onError: (_) {}).whenComplete(() {
        if (identical(_autoInFlight, run)) _autoInFlight = null;
      }),
    );
    return run;
  }

  Future<BackupRunResult> _runAutoInner({required bool force}) async {
    await _ensureReady();
    final BackupSettings settings;
    try {
      settings = await _loadSettings();
    } catch (_) {
      return const BackupRunResult();
    }
    if (!settings.autoBackup) {
      return const BackupRunResult(skippedDisabled: true);
    }
    final now = _nowMs();
    final lastMs = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
    final lastAttemptMs =
        int.tryParse(await getConfig(key: kBackupLastAttemptMsKey)) ?? 0;
    if (!force) {
      if (isAutoBackupDebounced(nowMs: now, lastAttemptMs: lastAttemptMs)) {
        return BackupRunResult(
          skippedDebounce: true,
          clockRollback: now < lastAttemptMs,
        );
      }
      if (!shouldRunAutoBackup(
        nowMs: now,
        lastMs: lastMs,
        intervalHours: settings.autoBackupIntervalHours,
        lastAttemptMs: lastAttemptMs,
      )) {
        return const BackupRunResult(skippedInterval: true);
      }
    }
    // 自动尝试时间先落盘：失败/崩溃后同样享受 5 分钟防抖。
    await setConfig(key: kBackupLastAttemptMsKey, value: '$now');
    final outcomes = <BackupTargetOutcome>[];

    // 本地离线备份不受 NetworkGate/仅 Wi-Fi 限制。
    outcomes.add(await _runLocalAuto());

    // 任一云目标各自受总闸门/仅 Wi-Fi 约束；本地成功后仍继续云目标。
    final alipan = await _runAlipanAuto(settings);
    if (alipan != null) outcomes.add(alipan);
    final webdav = await _runWebDavAuto(settings);
    if (webdav != null) outcomes.add(webdav);

    return BackupRunResult(attemptedAtMs: now, outcomes: outcomes);
  }

  Future<BackupTargetOutcome> _runLocalAuto() async {
    try {
      final ok =
          await (debugLocalAuto?.call() ?? BackupService.runAutoLocalBackup());
      return BackupTargetOutcome(
        target: BackupTargetKind.local,
        attempted: true,
        succeeded: ok,
        skipped: !ok,
      );
    } catch (e) {
      return BackupTargetOutcome(
        target: BackupTargetKind.local,
        attempted: true,
        error: '$e',
      );
    }
  }

  Future<BackupTargetOutcome?> _runAlipanAuto(BackupSettings settings) async {
    if (settings.quickSync) {
      return const BackupTargetOutcome(
        target: BackupTargetKind.alipan,
        skipped: true,
      );
    }
    if (!await _networkAllowed()) return null;
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: false,
    );
    if (network != BackupNetworkDecision.allowed) {
      return const BackupTargetOutcome(
        target: BackupTargetKind.alipan,
        skipped: true,
      );
    }
    if (debugAlipanAuto == null) {
      // 未接入/未登录阿里云盘时静默跳过，不为纯本地用户写云端错误键。
      bool available;
      try {
        available =
            await AlipanClient.configured() && await AlipanClient.connected();
      } catch (_) {
        available = false;
      }
      if (!available) {
        return const BackupTargetOutcome(
          target: BackupTargetKind.alipan,
          skipped: true,
        );
      }
    }
    final outcome =
        await (debugAlipanAuto?.call(settings, false) ??
            BackupService.tryAutoCloudUpload(
              settings: settings,
              instant: false,
            ));
    if (outcome.networkDisabled) return null;
    if (outcome.attempted) {
      return BackupTargetOutcome(
        target: BackupTargetKind.alipan,
        attempted: true,
        succeeded: outcome.succeeded,
        error: outcome.error,
      );
    }
    return BackupTargetOutcome(
      target: BackupTargetKind.alipan,
      skipped: true,
      needsWifiConfirmation: outcome.needsWifiConfirmation,
      error: outcome.error,
    );
  }

  Future<BackupTargetOutcome?> _runWebDavAuto(BackupSettings settings) async {
    if (settings.quickSync) {
      return const BackupTargetOutcome(
        target: BackupTargetKind.webdav,
        skipped: true,
      );
    }
    if (!await _networkAllowed()) return null;
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: false,
    );
    if (network != BackupNetworkDecision.allowed) {
      return const BackupTargetOutcome(
        target: BackupTargetKind.webdav,
        skipped: true,
      );
    }
    final now = _nowMs();
    try {
      final failMs =
          int.tryParse(await getConfig(key: kBackupLastWebDavFailMsKey)) ?? 0;
      if (failMs > 0 &&
          (now < failMs || now - failMs < kBackupWebDavRetryBackoffMs)) {
        return const BackupTargetOutcome(
          target: BackupTargetKind.webdav,
          skipped: true,
        );
      }
    } catch (_) {
      // 退避时间读取失败不阻断本次尝试。
    }
    WebDavCredentials? credentials;
    try {
      credentials = await const WebDavCredentialStore().load();
    } catch (e) {
      return BackupTargetOutcome(target: BackupTargetKind.webdav, error: '$e');
    }
    if (credentials == null) return null;
    try {
      final uploaded =
          await (debugWebDavUpload?.call(auto: true) ??
              BackupService.uploadLatestWebDav(auto: true));
      try {
        await setConfig(key: kBackupLastWebDavFailMsKey, value: '');
      } catch (_) {
        // 成功结果不因退避清理失败而回滚。
      }
      return BackupTargetOutcome(
        target: BackupTargetKind.webdav,
        attempted: true,
        succeeded: true,
        uploadedName: uploaded.rstarName,
      );
    } catch (e) {
      try {
        await setConfig(key: kBackupLastWebDavFailMsKey, value: '$now');
      } catch (_) {
        // 失败时间落盘失败不掩盖本次失败。
      }
      return BackupTargetOutcome(
        target: BackupTargetKind.webdav,
        attempted: true,
        error: '$e',
      );
    }
  }

  /// 手动立即备份（不受间隔/防抖限制）；本地离线不询问网络，云目标在
  /// 移动网络下需要 `allowCellular=true`（UI 确认后重调）。
  Future<ManualBackupResult> runManual({
    required BackupTargetKind target,
    String? localPassword,
    bool allowCellular = false,
  }) {
    if (RecoveryCoordinator.instance.inProgress) {
      return Future<ManualBackupResult>.value(
        ManualBackupResult(target: target, skipped: true),
      );
    }
    return RecoveryCoordinator.instance.runExclusive(() async {
      if (target == BackupTargetKind.local) {
        try {
          final dto = await BackupService.createRstarNow(
            password: localPassword,
          );
          return ManualBackupResult(
            target: target,
            succeeded: true,
            uploadedName: dto.name,
          );
        } catch (e) {
          return ManualBackupResult(target: target, error: '$e');
        }
      }
      if (!await _networkAllowed()) {
        return ManualBackupResult(
          target: target,
          skipped: true,
          error: NetworkDisabledException.code,
        );
      }
      final settings = await _loadSettings();
      final network = await BackupNetworkPolicy.decideWithSettings(
        settings: settings,
        manual: true,
        allowCellular: allowCellular,
      );
      if (network == BackupNetworkDecision.needsWifiConfirmation) {
        return ManualBackupResult(target: target, needsWifiConfirmation: true);
      }
      if (network != BackupNetworkDecision.allowed) {
        return ManualBackupResult(target: target, skipped: true);
      }
      try {
        final uploaded =
            await (debugManualCloudUpload?.call(target) ??
                (target == BackupTargetKind.alipan
                    ? BackupService.uploadLatest(allowCellular: true)
                    : BackupService.uploadLatestWebDav(allowCellular: true)));
        return ManualBackupResult(
          target: target,
          succeeded: true,
          uploadedName: uploaded.rstarName,
        );
      } catch (e) {
        return ManualBackupResult(target: target, error: '$e');
      }
    });
  }

  /// 启动/回前台统一入口：先做快速同步检查/二选一，再决定是否走间隔自动备份。
  Future<BackupRunResult> onStartupOrResume() async {
    QuickSyncCheckResult? quick;
    try {
      final settings = await _loadSettings();
      if (settings.quickSync) {
        quick = await runQuickSyncIfEnabled();
        if (quick?.needsUserChoice ?? false) {
          return BackupRunResult(quickSync: quick);
        }
      }
    } catch (_) {
      // 快速同步失败不影响自动备份结果。
    }
    final run = await runAuto();
    if (quick == null) return run;
    return BackupRunResult(
      skippedRecovery: run.skippedRecovery,
      skippedDisabled: run.skippedDisabled,
      skippedInterval: run.skippedInterval,
      skippedDebounce: run.skippedDebounce,
      clockRollback: run.clockRollback,
      attemptedAtMs: run.attemptedAtMs,
      outcomes: run.outcomes,
      quickSync: quick,
    );
  }

  /// 记账保存后的快速同步检查入口；未开快速同步时零网络动作。
  ///
  /// 连续记账保存合并到防抖窗口后的单次检查，避免每笔账都并发列举/上传。
  Future<void> onBookkeepingSaved() async {
    try {
      await runQuickSyncIfEnabled(debounce: true);
    } catch (_) {
      // 记账后钩子不影响保存结果。
    }
  }

  /// 进首页/回前台时检查云端最新快照 ID（仅 `backup_quick_sync=1`）。
  ///
  /// 云端未变且 `backup_db_dirty_seq` 递增 → 自动上传本地；云端 ID 变化 →
  /// 写入 [quickSyncState] 供 B4 UI 弹二选一，不自行覆盖/恢复。
  ///
  /// 同一时刻的并发调用共享同一在途 Future；恢复进行中直接跳过；检查与
  /// 自动上传走 [RecoveryCoordinator.runExclusive]。[debounce] 用于高频
  /// 记账保存，连续调用合并到一次防抖窗口后的检查。
  Future<QuickSyncCheckResult?> runQuickSyncIfEnabled({bool debounce = false}) {
    if (debounce) return _runDebouncedQuickSync();
    final existing = _quickSyncInFlight;
    if (existing != null) return existing;
    if (RecoveryCoordinator.instance.inProgress) {
      return Future<QuickSyncCheckResult?>.value(null);
    }
    final run = RecoveryCoordinator.instance.runExclusive(_runQuickSyncInner);
    _quickSyncInFlight = run;
    unawaited(
      run.then<void>((_) {}, onError: (_) {}).whenComplete(() {
        if (identical(_quickSyncInFlight, run)) _quickSyncInFlight = null;
      }),
    );
    return run;
  }

  Future<QuickSyncCheckResult?> _runDebouncedQuickSync() async {
    // 未开启快速同步时不排定时器：默认关闭下记账保存不应留下悬挂的
    // 防抖任务（也避免 widget 测试因待决定时器失败）。
    try {
      if (!(await _loadSettings()).quickSync) return null;
    } catch (_) {
      return null;
    }
    _quickSyncDebounceTimer?.cancel();
    final pending = _quickSyncDebounceCompleter ??=
        Completer<QuickSyncCheckResult?>();
    _quickSyncDebounceTimer = Timer(quickSyncDebounceWindow, () {
      _quickSyncDebounceTimer = null;
      final completer = _quickSyncDebounceCompleter;
      _quickSyncDebounceCompleter = null;
      final check = runQuickSyncIfEnabled();
      if (completer == null) {
        unawaited(check);
        return;
      }
      check.then(
        (result) {
          if (!completer.isCompleted) completer.complete(result);
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) completer.completeError(error, stack);
        },
      );
    });
    return pending.future;
  }

  Future<QuickSyncCheckResult?> _runQuickSyncInner() async {
    if (!await _networkAllowed()) return null;
    final settings = await _loadSettings();
    if (!settings.quickSync) return null;
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: false,
    );
    if (network != BackupNetworkDecision.allowed) {
      return const QuickSyncCheckResult(skipped: true);
    }
    final results = <QuickSyncTargetResult>[];
    final alipan = await _checkAlipanQuickSync();
    if (alipan != null) results.add(alipan);
    final webdav = await _checkWebDavQuickSync();
    if (webdav != null) results.add(webdav);
    final result = QuickSyncCheckResult(results: results);
    quickSyncState.value = (result.needsUserChoice || result.hasCloudEmptied)
        ? result
        : null;
    return result;
  }

  /// 云端恢复提交成功后按目标回写快速同步游标（远端快照 ID + 恢复后当前
  /// 写库序号），并只清除该目标的待选择状态。
  Future<void> recordRestoredRemote({
    required String targetId,
    required BackupSyncedId remote,
    int? dirtySeq,
  }) async {
    final normalized = targetId == kBackupSyncTargetWebDav
        ? kBackupSyncTargetWebDav
        : kBackupSyncTargetAlipan;
    await BackupQuickSync.recordRestoredRemote(
      target: normalized,
      remote: remote,
      dirtySeq: dirtySeq,
    );
    _removeQuickSyncChoice(normalized);
  }

  /// 读取阿里云盘 v5 `<base>.meta.json` 中记录的包 SHA-256；meta 缺失或
  /// 不可读返回空串。口径与快速同步检查重建远端快照 ID 时一致，避免把
  /// 远端不可观察的摘要写入游标。
  Future<String> readAlipanV5MetaSha256(String rstarName) async {
    final metaName = rstarName.toLowerCase().endsWith('.rstar')
        ? '${rstarName.substring(0, rstarName.length - 6)}.meta.json'
        : '$rstarName.meta.json';
    try {
      final metaText =
          await (debugAlipanMetaReader?.call(metaName) ??
              AlipanCloud().readV5MetaText(metaName));
      return BackupQuickSync.parseMetaSha256(metaText);
    } catch (_) {
      return '';
    }
  }

  /// 读取 WebDAV `v5/meta` 中记录的包 SHA-256；meta 缺失/不可读返回空串。
  Future<String> readWebDavV5MetaSha256(String rstarName) async {
    final metaName = rstarName.toLowerCase().endsWith('.rstar')
        ? '${rstarName.substring(0, rstarName.length - 6)}.meta.json'
        : '$rstarName.meta.json';
    try {
      String? text;
      if (debugWebDavMetaReader != null) {
        text = await debugWebDavMetaReader!(metaName);
      } else {
        final credentials = await const WebDavCredentialStore().load();
        if (credentials == null) return '';
        text = await WebDavBackend.fromCredentials(credentials)
            .readV5MetaText(metaName);
      }
      return BackupQuickSync.parseMetaSha256(text);
    } catch (_) {
      return '';
    }
  }

  /// 按目标读取远端可观察 meta 摘要，构造与快速同步检查一致的快照 ID。
  Future<BackupSyncedId> remoteReadableSnapshot({
    required String targetId,
    required String name,
    String etag = '',
  }) async {
    final normalized = targetId == kBackupSyncTargetWebDav
        ? kBackupSyncTargetWebDav
        : kBackupSyncTargetAlipan;
    final sha = normalized == kBackupSyncTargetWebDav
        ? await readWebDavV5MetaSha256(name)
        : await readAlipanV5MetaSha256(name);
    return BackupSyncedId(
      name: name,
      etag: normalized == kBackupSyncTargetWebDav ? etag : '',
      sha256: sha,
    );
  }

  /// 快速同步二选一：用户选择「保留本机覆盖」时立即上传本机快照。
  ///
  /// 成功上传后由上传管线刷新对应目标游标，并只清除该目标待选择状态；
  /// 移动网络下遵循手动云备份确认口径（`allowCellular=true` 才执行）。
  Future<ManualBackupResult> keepLocalQuickSyncOverride({
    required QuickSyncTargetResult choice,
    bool allowCellular = false,
  }) async {
    final target = choice.targetId == 'webdav'
        ? BackupTargetKind.webdav
        : BackupTargetKind.alipan;
    final result = await runManual(
      target: target,
      allowCellular: allowCellular,
    );
    if (result.succeeded) _removeQuickSyncChoice(choice.targetId);
    return result;
  }

  /// 快速同步二选一：用户选择「恢复云端」后由 B4 的恢复流程接管；这里只清除
  /// 当前待选择状态，避免同一冲突反复弹窗。
  void acknowledgeRemoteRestoreChoice(QuickSyncTargetResult choice) {
    _removeQuickSyncChoice(choice.targetId);
  }

  void _removeQuickSyncChoice(String targetId) {
    final current = quickSyncState.value;
    if (current == null) return;
    final remaining = current.results
        .where((r) => r.targetId != targetId)
        .toList(growable: false);
    final next = QuickSyncCheckResult(results: remaining);
    quickSyncState.value = (next.needsUserChoice || next.hasCloudEmptied)
        ? next
        : null;
  }

  /// 快速同步单目标检查（阿里云盘/WebDAV 共用）：列出云端最新快照，空云端
  /// 也进入 [BackupQuickSync.evaluate]（`remote == null` → 有 dirty 时上传首包）。
  Future<QuickSyncTargetResult?> _checkQuickSyncTarget({
    required String targetId,
    required Future<List<CloudFile>> Function() listFiles,
    required Future<String?> Function(String metaName) readMeta,
    required Future<void> Function() upload,
  }) async {
    try {
      final files = await listFiles();
      BackupSyncedId? remote;
      var sha = '';
      if (files.isNotEmpty) {
        final latest = BackupQuickSync.latestRemote(files: files);
        if (latest != null) {
          try {
            final metaName = latest.name.toLowerCase().endsWith('.rstar')
                ? '${latest.name.substring(0, latest.name.length - 6)}.meta.json'
                : '${latest.name}.meta.json';
            sha = BackupQuickSync.parseMetaSha256(await readMeta(metaName));
          } catch (_) {
            // meta 缺失时仍以文件名/ETag 作为快照 ID。
          }
          remote = BackupSyncedId(
            name: latest.name,
            etag: latest.etag,
            sha256: sha,
          );
        }
      }
      final last = await BackupQuickSync.loadLastSyncedId(target: targetId);
      final dirty = await BackupQuickSync.readDirtySeq();
      final decision = BackupQuickSync.evaluate(
        remoteFiles: remote == null
            ? const <CloudFile>[]
            : <CloudFile>[
                CloudFile(
                  fileId: remote.name,
                  name: remote.name,
                  size: 0,
                  etag: remote.etag,
                ),
              ],
        lastSynced: last,
        dirtySeq: dirty,
        metaSha256ByName: remote == null || sha.isEmpty
            ? const <String, String>{}
            : <String, String>{remote.name: sha},
      );
      if (decision.action == QuickSyncAction.uploadLocal) {
        await upload();
      }
      return QuickSyncTargetResult(
        targetId: targetId,
        result: decision,
        cloudEmptied:
            files.isEmpty &&
            last != null &&
            decision.action == QuickSyncAction.upToDate,
      );
    } catch (_) {
      return null;
    }
  }

  Future<QuickSyncTargetResult?> _checkAlipanQuickSync() async {
    try {
      if (!await AlipanClient.configured() || !await AlipanClient.connected()) {
        return null;
      }
    } catch (_) {
      return null;
    }
    final cloud = AlipanCloud();
    return _checkQuickSyncTarget(
      targetId: kBackupSyncTargetAlipan,
      listFiles: () async =>
          await (debugQuickSyncAlipanList?.call() ?? cloud.listV5BackupFiles()),
      readMeta: (name) async =>
          await (debugAlipanMetaReader?.call(name) ??
              cloud.readV5MetaText(name)),
      upload: () async =>
          await (debugQuickSyncUploadAlipan?.call() ??
              BackupService.uploadLatest(auto: true)),
    );
  }

  Future<QuickSyncTargetResult?> _checkWebDavQuickSync() async {
    WebDavBackend? backend;
    try {
      final credentials = await const WebDavCredentialStore().load();
      if (credentials == null) return null;
      backend = WebDavBackend.fromCredentials(credentials);
    } catch (_) {
      return null;
    }
    final target = backend;
    return _checkQuickSyncTarget(
      targetId: kBackupSyncTargetWebDav,
      listFiles: () async =>
          await (debugWebDavList?.call() ?? target.listV5BackupFiles()),
      readMeta: (name) async =>
          await (debugWebDavMetaReader?.call(name) ??
              target.readV5MetaText(name)),
      upload: () async =>
          await (debugQuickSyncUploadWebDav?.call() ??
              BackupService.uploadLatestWebDav(auto: true)),
    );
  }

  /// 测试隔离：清空单飞/通知状态。
  @visibleForTesting
  void resetForTest() {
    _autoInFlight = null;
    _quickSyncInFlight = null;
    _quickSyncDebounceTimer?.cancel();
    _quickSyncDebounceTimer = null;
    final pending = _quickSyncDebounceCompleter;
    _quickSyncDebounceCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    quickSyncDebounceWindow = _kDefaultQuickSyncDebounce;
    quickSyncState.value = null;
    debugLoadSettings = null;
    debugEnsureReady = null;
    debugNowMs = null;
    debugLocalAuto = null;
    debugAlipanAuto = null;
    debugWebDavList = null;
    debugWebDavUpload = null;
    debugQuickSyncUploadAlipan = null;
    debugQuickSyncUploadWebDav = null;
    debugQuickSyncAlipanList = null;
    debugAlipanMetaReader = null;
    debugWebDavMetaReader = null;
    debugManualCloudUpload = null;
  }
}
