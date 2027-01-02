// 云盘照片同步的调度与状态（ADR-0068，批次 4）。
//
// 触发点：启动 / 回前台 / 记账后 5 分钟去抖。同步本身由 `PhotoSyncEngine`
// 执行；本文件只负责读索引状态、串行化、失败退避与离线排队，不直接画 UI。
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../db.dart';
import '../backup_network_policy.dart';
import '../backup_settings.dart';
import '../format.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import 'alipan.dart';
import 'alipan_cloud.dart';
import 'photo_sync.dart';
import 'photo_sync_index.dart';

/// 照片同步开关。
const String kPhotoSyncEnabledKey = 'photo_sync_enabled';

/// 首次说明是否已确认（只弹一次）。
const String kPhotoSyncExplainedKey = 'photo_sync_explained';

/// 上次成功同步时间（毫秒 UTC）。
const String kPhotoSyncLastMsKey = 'photo_sync_last_ms';

/// 上次同步错误（人读）。
const String kPhotoSyncLastErrorKey = 'photo_sync_last_error';

/// 离线/失败后待重试标记。
const String kPhotoSyncPendingKey = 'photo_sync_pending';

/// 照片同步状态快照（UI 只读）。
class PhotoSyncStatus {
  /// 创建。
  const PhotoSyncStatus({
    this.enabled = false,
    this.explained = false,
    this.running = false,
    this.synced = 0,
    this.pending = 0,
    this.pendingDeletes = 0,
    this.lastMs = 0,
    this.lastError = '',
    this.progress,
    this.offlineQueued = false,
  });

  /// 开关是否开启。
  final bool enabled;

  /// 首次说明是否已确认。
  final bool explained;

  /// 是否正在同步。
  final bool running;

  /// 已同步照片数。
  final int synced;

  /// 待上传（pending/uploading/error/remote_missing）。
  final int pending;

  /// 待删除墓碑数（未完成）。
  final int pendingDeletes;

  /// 上次成功同步时间（毫秒 UTC；0 = 从未）。
  final int lastMs;

  /// 上次错误（空 = 无）。
  final String lastError;

  /// 当前进度（running 时）。
  final PhotoSyncProgress? progress;

  /// 是否因离线/失败排队等待重试。
  final bool offlineQueued;

  /// 复制并覆盖字段；`clearProgress` 用于同步结束时清空进度。
  PhotoSyncStatus copyWith({
    bool? enabled,
    bool? explained,
    bool? running,
    int? synced,
    int? pending,
    int? pendingDeletes,
    int? lastMs,
    String? lastError,
    PhotoSyncProgress? progress,
    bool clearProgress = false,
    bool? offlineQueued,
  }) => PhotoSyncStatus(
    enabled: enabled ?? this.enabled,
    explained: explained ?? this.explained,
    running: running ?? this.running,
    synced: synced ?? this.synced,
    pending: pending ?? this.pending,
    pendingDeletes: pendingDeletes ?? this.pendingDeletes,
    lastMs: lastMs ?? this.lastMs,
    lastError: lastError ?? this.lastError,
    progress: clearProgress ? null : (progress ?? this.progress),
    offlineQueued: offlineQueued ?? this.offlineQueued,
  );
}

/// 云盘页可注入的同步控制器（生产 = [PhotoSyncService.instance]）。
abstract class PhotoSyncController {
  /// 状态通知。
  ValueListenable<PhotoSyncStatus> get status;

  /// 重新读取开关、索引计数与上次结果。
  Future<PhotoSyncStatus> refresh();

  /// 开关切换（首次说明由 UI 负责）。
  Future<void> setEnabled(bool enabled);

  /// 记录首次说明已确认。
  Future<void> markExplained();

  /// 立即同步；`confirmDeletes` 只在达到批量阈值时调用。
  Future<PhotoSyncResult?> syncNow({PhotoDeleteConfirm? confirmDeletes});

  /// 记账保存后调用：5 分钟去抖。
  void onBookkeepingSaved();

  /// 启动 / 回前台：读状态并尝试同步。
  Future<void> onStartup();

  /// 回前台（与 [onStartup] 同义，保留语义命名）。
  Future<void> onAppResume();
}

/// 生产实现：串行同步 + 指数退避 + 离线排队。
class PhotoSyncService implements PhotoSyncController {
  PhotoSyncService._();

  /// 全局单例。
  static final PhotoSyncService instance = PhotoSyncService._();

  final ValueNotifier<PhotoSyncStatus> _status = ValueNotifier<PhotoSyncStatus>(
    const PhotoSyncStatus(),
  );

  PhotoSyncStatus _last = const PhotoSyncStatus();
  bool _running = false;
  int _failures = 0;
  int _nextAttemptMs = 0;
  Timer? _debounce;
  bool _restorePaused = false;

  @override
  ValueListenable<PhotoSyncStatus> get status => _status;

  void _emit(PhotoSyncStatus next) {
    _last = next;
    _status.value = next;
  }

  @override
  Future<PhotoSyncStatus> refresh() async {
    var enabled = false;
    var explained = false;
    var lastMs = 0;
    var lastError = '';
    var pending = false;
    try {
      enabled = await getConfig(key: kPhotoSyncEnabledKey) == '1';
      explained = await getConfig(key: kPhotoSyncExplainedKey) == '1';
      lastMs = int.tryParse(await getConfig(key: kPhotoSyncLastMsKey)) ?? 0;
      lastError = await getConfig(key: kPhotoSyncLastErrorKey);
      pending = await getConfig(key: kPhotoSyncPendingKey) == '1';
    } catch (_) {
      // 配置读取失败按关闭处理，不影响页面其他区域。
    }
    var synced = 0;
    var uploading = 0;
    var deleting = 0;
    try {
      final support = await getApplicationSupportDirectory();
      final index = await PhotoSyncStore.forSupportDir(support).loadIndex();
      for (final entry in index.photos.values) {
        if (entry.state == photoStateSynced) {
          synced++;
        } else if (entry.state == photoStatePending ||
            entry.state == photoStateUploading ||
            entry.state == photoStateError ||
            entry.state == photoStateRemoteMissing) {
          uploading++;
        }
      }
      deleting = index.tombstones.where((t) => !t.synced).length;
    } catch (_) {
      // 索引不可读时计数保持 0；页面仍可展示开关与上次结果。
    }
    _emit(
      PhotoSyncStatus(
        enabled: enabled,
        explained: explained,
        running: _running,
        synced: synced,
        pending: uploading,
        pendingDeletes: deleting,
        lastMs: lastMs,
        lastError: lastError,
        progress: _running ? _last.progress : null,
        offlineQueued: pending,
      ),
    );
    return _status.value;
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    await setConfig(key: kPhotoSyncEnabledKey, value: enabled ? '1' : '0');
    if (enabled) {
      await setConfig(key: kPhotoSyncPendingKey, value: '1');
    } else {
      _debounce?.cancel();
      await setConfig(key: kPhotoSyncPendingKey, value: '');
    }
    await refresh();
  }

  @override
  Future<void> markExplained() async {
    await setConfig(key: kPhotoSyncExplainedKey, value: '1');
    await refresh();
  }

  /// 恢复前暂停照片同步：停止去抖、让当前轮在每个文件之间中止，等它退出。
  ///
  /// 不写 manifest、不进入删除，避免恢复刚写好的 rebase 被旧快照覆盖。
  Future<void> pauseForRestore() async {
    _restorePaused = true;
    _debounce?.cancel();
    // 当前网络请求最长可能等系统超时；设一个上界，避免恢复被单次卡死无限拖住。
    // 即便超时返回，Rust 恢复门仍会挡住并发的 native 照片扫描。
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (_running && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 恢复结束，恢复照片同步调度。
  void resumeAfterRestore() {
    _restorePaused = false;
  }

  /// 测试隔离：清掉暂停/运行标志与去抖定时器。
  @visibleForTesting
  void resetForTest() {
    _restorePaused = false;
    _running = false;
    _debounce?.cancel();
    _debounce = null;
  }

  @override
  void onBookkeepingSaved() {
    // 开关关闭时不挂 5 分钟定时器：既省电，也避免测试/后台留下无意义 Timer。
    if (!_last.enabled || _restorePaused) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(minutes: 5), () {
      unawaited(_maybeSync());
    });
  }

  @override
  Future<void> onStartup() async {
    await refresh();
    await _maybeSync();
  }

  @override
  Future<void> onAppResume() async {
    await refresh();
    await _maybeSync();
  }

  Future<bool> _networkAllowed() async {
    try {
      await NetworkGate.instance.guard();
      return true;
    } on NetworkDisabledException {
      return false;
    }
  }

  Future<void> _maybeSync() async {
    if (_running || _restorePaused) return;
    // 总开关关闭：自然触发（启动/回前台/去抖到点）直接跳过，不读/写同步状态。
    if (!await _networkAllowed()) return;
    await refresh();
    // refresh 含多次配置读取；翻转后不继续探测连接或写 pending。
    if (!await _networkAllowed()) return;
    if (!_status.value.enabled) return;
    // 仅 Wi-Fi 门控：自动照片增量同步只在非计费 Wi-Fi 执行，跳过时零状态写入。
    final settings = await BackupSettingsStore.load();
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: false,
    );
    if (network != BackupNetworkDecision.allowed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now < _nextAttemptMs) return;
    var connected = false;
    try {
      connected = await AlipanClient.connected();
    } catch (_) {
      connected = false;
    }
    if (!await _networkAllowed()) return;
    if (!connected) {
      var reauth = false;
      try {
        reauth = await AlipanClient.needsReauth();
      } catch (_) {
        // 状态不可读时按普通离线处理。
      }
      if (!await _networkAllowed()) return;
      try {
        await setConfig(key: kPhotoSyncPendingKey, value: '1');
      } catch (_) {}
      // 登录失效与离线是两种出口：前者要引导重新登录，而不是排队重试。
      _emit(
        _status.value.copyWith(
          offlineQueued: !reauth,
          lastError: reauth
              ? RstarStrings.fromTag(
                  PlatformDispatcher.instance.locale.languageCode,
                ).alipanNeedsReauth
              : '',
        ),
      );
      return;
    }
    await _syncNowUnchecked();
  }

  @override
  Future<PhotoSyncResult?> syncNow({
    PhotoDeleteConfirm? confirmDeletes,
    bool allowCellular = false,
  }) async {
    if (_running || _restorePaused) return null;
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return null;
    }
    final settings = await BackupSettingsStore.load();
    final network = await BackupNetworkPolicy.decideWithSettings(
      settings: settings,
      manual: true,
      allowCellular: allowCellular,
    );
    if (network == BackupNetworkDecision.needsWifiConfirmation) {
      throw const WifiConfirmationRequiredException();
    }
    if (network != BackupNetworkDecision.allowed) return null;
    return _syncNowUnchecked(confirmDeletes: confirmDeletes);
  }

  /// 手动触发的显式结果版本：移动网络下不抛异常，返回 `needsWifiConfirmation`
  /// 供 UI 弹确认框，确认后带 `allowCellular: true` 重调。
  Future<PhotoSyncManualOutcome> syncNowWithNetwork({
    PhotoDeleteConfirm? confirmDeletes,
    bool allowCellular = false,
  }) async {
    try {
      final result = await syncNow(
        confirmDeletes: confirmDeletes,
        allowCellular: allowCellular,
      );
      return PhotoSyncManualOutcome(result: result);
    } on WifiConfirmationRequiredException {
      return const PhotoSyncManualOutcome(needsWifiConfirmation: true);
    }
  }

  Future<PhotoSyncResult?> _syncNowUnchecked({
    PhotoDeleteConfirm? confirmDeletes,
  }) async {
    // 恢复中不启动新一轮：换库/换代期间的快照与索引会互相覆盖。
    if (_running || _restorePaused) return null;
    // 总开关关闭：返回 null，不置锁、不 emit、不写 last_error/last_ms/退避。
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return null;
    }
    _running = true;
    _emit(
      _status.value.copyWith(
        running: true,
        lastError: '',
        offlineQueued: false,
      ),
    );
    try {
      var connected = false;
      try {
        connected = await AlipanClient.connected();
      } catch (_) {
        await NetworkGate.instance.guard();
        rethrow;
      }
      // connected 读取期间翻转：先收尾，不写 pending 或进入同步引擎。
      await NetworkGate.instance.guard();
      if (!connected) {
        await setConfig(key: kPhotoSyncPendingKey, value: '1');
        _emit(
          _status.value.copyWith(
            running: false,
            clearProgress: true,
            offlineQueued: true,
          ),
        );
        return null;
      }
      // 在途翻转：确认连接后、进入扫描/同步引擎前再查一次。
      await NetworkGate.instance.guard();
      await ensureDb();
      final support = await getApplicationSupportDirectory();
      final store = PhotoSyncStore.forSupportDir(support);
      final snapshot = PhotoScanSnapshot.fromBridge(
        await photoSnapshotScan(
          dbPath: '${support.path}/ledger.db',
          photoRoot: '${support.path}/$photoRootName',
        ),
      );
      final referenced = <String>{
        for (final photo in snapshot.photos) ?normalizePhotoKey(photo.key),
      };
      final engine = PhotoSyncEngine(
        store: store,
        cloud: AlipanCloud(),
        config: const PhotoSyncConfig(),
        shouldAbort: () => _restorePaused || !NetworkGate.instance.enabled,
      );
      final result = await engine.run(
        snapshot: snapshot,
        stillReferenced: referenced.contains,
        confirmDeletes: confirmDeletes,
        onProgress: (progress) {
          _emit(_status.value.copyWith(progress: progress));
        },
      );
      // 在途翻转：引擎结束后、任何成功状态落盘前再查一次。
      await NetworkGate.instance.guard();
      final now = DateTime.now().millisecondsSinceEpoch;
      await setConfig(key: kPhotoSyncLastMsKey, value: '$now');
      await setConfig(key: kPhotoSyncLastErrorKey, value: '');
      await setConfig(key: kPhotoSyncPendingKey, value: '');
      _failures = 0;
      _nextAttemptMs = 0;
      await refresh();
      _emit(_status.value.copyWith(running: false, clearProgress: true));
      return result;
    } on NetworkDisabledException {
      return _abortNetworkDisabled();
    } catch (e) {
      if (e is AlipanException && e.code == NetworkDisabledException.code) {
        return _abortNetworkDisabled();
      }
      final s = RstarStrings.fromTag(
        PlatformDispatcher.instance.locale.languageCode,
      );
      final message = userError(e, s, fallback: s.photoSyncFailed);
      try {
        await setConfig(key: kPhotoSyncLastErrorKey, value: message);
      } catch (_) {
        // 错误落盘失败不掩盖本次同步失败。
      }
      _failures++;
      final backoffMs = min(
        30 * 60 * 1000,
        30 * 1000 * (1 << min(_failures - 1, 6)),
      );
      _nextAttemptMs = DateTime.now().millisecondsSinceEpoch + backoffMs;
      final offline = _looksOffline(e);
      if (offline) {
        try {
          await setConfig(key: kPhotoSyncPendingKey, value: '1');
        } catch (_) {}
      }
      _emit(
        _status.value.copyWith(
          running: false,
          clearProgress: true,
          lastError: message,
          offlineQueued: offline,
        ),
      );
      return null;
    } finally {
      _running = false;
    }
  }

  /// 在途翻转为关闭：只收尾运行态，不写 last_error/last_ms/pending/退避。
  PhotoSyncResult? _abortNetworkDisabled() {
    _emit(_status.value.copyWith(running: false, clearProgress: true));
    return null;
  }

  bool _looksOffline(Object error) {
    if (error is AlipanException) {
      final m = error.message;
      return m.contains('未连接') ||
          m.contains('网络') ||
          m.contains('超时') ||
          m.contains('Socket');
    }
    return false;
  }
}

/// 手动照片同步的网络门控结果（B4 UI 消费）。
class PhotoSyncManualOutcome {
  /// 创建。
  const PhotoSyncManualOutcome({
    this.result,
    this.needsWifiConfirmation = false,
  });

  /// 同步结果（未执行/跳过为 null）。
  final PhotoSyncResult? result;

  /// 是否在移动网络下等待用户确认。
  final bool needsWifiConfirmation;
}
