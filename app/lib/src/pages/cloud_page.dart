// 阿里云盘页（WP-23c；备份线 P0 重排）：账号 → 云端最新备份 → 自动上传 →
// 照片同步 → 配对恢复 → 退出账号。
//
// 网络请求全部在 `cloud/alipan.dart`（dart:io）；本地备份/恢复走 bridge。
// 凭据填应用自己的 client_id（开放平台），token 仅存本机（ADR-0019 D5）。
//
// 状态口径（UI-10）：
// - 登录/上传状态与本地备份状态分区呈现，互不代表对方已完成；
// - 不用云朵图标暗示「已同步」：连接成功只写「已连接」，最新云端备份时间来自真实列表；
// - 云端列表读取失败只影响本页云端区域，本地记录在主页独立展示。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../backup_network_policy.dart';
import '../backup_settings.dart';
import '../cloud/alipan.dart';
import '../cloud/backup_coordinator.dart';
import '../cloud/backup_password_store.dart';
import '../cloud/backup_quick_sync.dart';
import '../cloud/backup_records.dart';
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/photo_restore_service.dart';
import '../cloud/photo_sync.dart';
import '../cloud/photo_sync_service.dart';
import '../cloud/recovery_coordinator.dart';
import '../cloud/restore_network_preference.dart';
import '../cloud/sha256.dart' as shared_sha256;
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../migration_preview_dialog.dart';
import '../network_gate.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rstar_restore_flow.dart';
import 'network_control_page.dart';
import 'widgets/cloud_account_section.dart';
import 'widgets/paired_restore_section.dart';
import 'widgets/photo_sync_card.dart';
import 'widgets/upload_settings_card.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 云盘页数据快照（生产由 token/网络 + 本地目录组装；测试注入合成数据）。
class CloudSnapshot {
  /// 创建快照。
  const CloudSnapshot({
    required this.connected,
    required this.files,
    required this.auto,
    required this.keep,
    required this.localFiles,
    required this.localLastMs,
    this.configured = true,
    this.uploadMode = kAlipanUploadInstant,
    this.bundles = const <RstarFileInfo>[],
    this.cloudListError = '',
    this.localError = '',
    this.needsReauth = false,
    this.includeBundle = false,
    this.lastError = '',
    this.lastUploadMs = 0,
    this.lastUploadName = '',
    this.hasPassword = false,
    this.latestBundleMs = 0,
  });

  /// 是否已连接云盘。
  final bool connected;

  /// 云端备份（时间倒序；未连接 = 空）。
  final List<AlipanFile> files;

  /// 是否开启自动上传。
  final bool auto;

  /// 云端保留份数。
  final int keep;

  /// 本地备份（保留给旧测试构造；本页不再展示）。
  final List<BackupFileDto> localFiles;

  /// 本地上次备份时间（保留给旧测试构造；本页不再展示）。
  final int localLastMs;

  /// 安装包是否内置了可用的阿里云盘应用凭据。
  final bool configured;

  /// 自动上传节奏（`instant` / `daily`）。
  final String uploadMode;

  /// 本地 `.rstar` 备份包。
  final List<RstarFileInfo> bundles;

  /// 云端列表读取失败原因（空 = 成功）。
  final String cloudListError;

  /// 本地备份读取失败原因（空 = 成功）。
  final String localError;

  /// 刷新被拒后需要用户重新登录（自动同步已暂停）。
  final bool needsReauth;

  /// 是否开启「包含加密备份包」。
  final bool includeBundle;

  /// 上次云上传错误（空 = 无）。
  final String lastError;

  /// 上次成功上传时间。
  final int lastUploadMs;

  /// 上次成功上传的文件名。
  final String lastUploadName;

  /// 是否已设置备份密码。
  final bool hasPassword;

  /// 最新本地加密包时间（0 = 无）。
  final int latestBundleMs;

  /// 复制并覆盖本地偏好（乐观更新用）。
  CloudSnapshot copyWith({
    bool? auto,
    int? keep,
    String? uploadMode,
    bool? includeBundle,
  }) => CloudSnapshot(
    connected: connected,
    files: files,
    auto: auto ?? this.auto,
    keep: keep ?? this.keep,
    localFiles: localFiles,
    localLastMs: localLastMs,
    configured: configured,
    uploadMode: uploadMode ?? this.uploadMode,
    bundles: bundles,
    cloudListError: cloudListError,
    localError: localError,
    needsReauth: needsReauth,
    includeBundle: includeBundle ?? this.includeBundle,
    lastError: lastError,
    lastUploadMs: lastUploadMs,
    lastUploadName: lastUploadName,
    hasPassword: hasPassword,
    latestBundleMs: latestBundleMs,
  );
}

/// 云盘快照读取（null = 生产实现；测试注入）。
typedef CloudSnapshotLoader = Future<CloudSnapshot> Function();

/// 阿里云盘备份页。
class CloudPage extends StatefulWidget {
  /// 创建云盘页。
  const CloudPage({
    super.key,
    this.loadSnapshot,
    this.photoSync,
    this.photoRestore,
    this.afterRestore,
    this.downloadCloud,
  });

  /// 快照读取（null = 生产实现）。
  final CloudSnapshotLoader? loadSnapshot;

  /// 照片同步控制器（null = 生产单例；测试注入）。
  final PhotoSyncController? photoSync;

  /// 配对恢复控制器（null = 生产单例；测试注入）。
  final PhotoRestoreController? photoRestore;

  /// 恢复提交后的刷新钩子（null = 打开库 + 刷新照片代缓存 + 重载页面）。
  final Future<void> Function()? afterRestore;

  /// 云端文件下载（null = `AlipanClient.download`；测试注入）。
  final Future<void> Function(
    String fileId,
    String destPath, {
    int? expectedSize,
  })?
  downloadCloud;

  @override
  State<CloudPage> createState() => _CloudPageState();
}

class _CloudPageState extends State<CloudPage> {
  CloudSnapshot? _snap;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  late final PhotoSyncController _photoSync =
      widget.photoSync ?? PhotoSyncService.instance;
  late final PhotoRestoreController _photoRestore =
      widget.photoRestore ?? PhotoRestoreService.instance;

  PhotoSyncStatus _syncStatus = const PhotoSyncStatus();
  List<CloudRestoreCandidate> _restoreCandidates =
      const <CloudRestoreCandidate>[];
  bool _restoreLoading = false;
  String _restoreError = '';
  bool _restoring = false;
  String _restoringName = '';
  PhotoRestoreProgress? _restoreProgress;

  @override
  void initState() {
    super.initState();
    _syncStatus = _photoSync.status.value;
    _photoSync.status.addListener(_onSyncStatus);
    NetworkGate.instance.addListener(_onGateChanged);
    _reload();
  }

  @override
  void dispose() {
    _photoSync.status.removeListener(_onSyncStatus);
    NetworkGate.instance.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onSyncStatus() {
    if (!mounted) return;
    setState(() => _syncStatus = _photoSync.status.value);
  }

  void _onGateChanged() {
    // 总开关翻转只刷新禁用态/banner 与清空云端候选，不触发任何网络动作。
    if (!mounted) return;
    setState(() {
      if (!NetworkGate.instance.enabled) {
        _restoreCandidates = const <CloudRestoreCandidate>[];
        _restoreLoading = false;
        _restoreError = '';
      }
    });
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 恢复前探测本机云端登录态；失败按未连接处理，避免误称登录态已保留。
  Future<bool> _cloudConnectedBeforeRestore() async {
    try {
      return await AlipanClient.connected();
    } catch (_) {
      return false;
    }
  }

  Future<CloudSnapshot> _loadFromBridge() async {
    final s = stringsOf(context);
    // 历史遗留的待交换码一律丢弃：每次连接都走一次全新的授权会话，
    // 避免旧 code 配新 verifier 导致 InvalidCode（授权只有一次机会）。
    await PlatformChannel.takePendingAuthCode();
    final connected = await AlipanClient.connected();
    final needsReauth = await AlipanClient.needsReauth();
    final settings = await BackupSettingsStore.load();
    final auto = settings.autoBackup;
    final keep = settings.retentionCount;
    final uploadMode = settings.quickSync
        ? kAlipanUploadInstant
        : kAlipanUploadDaily;
    final lastError = await getConfig(key: kAlipanLastErrorKey);
    final lastUploadMs =
        int.tryParse(await getConfig(key: kAlipanLastUploadMsKey)) ?? 0;
    final lastUploadName = await getConfig(key: kAlipanLastUploadNameKey);
    var hasPassword = false;
    try {
      hasPassword = (await BackupPasswords.store.status()).has;
    } catch (_) {
      // 密码状态读取失败按未设置处理；自动备份侧仍会拒绝降级明文。
    }
    var files = <AlipanFile>[];
    var cloudListError = '';
    // 总开关关闭：跳过自动 listFiles（零请求）；其余本地状态照常读取。
    if (connected && NetworkGate.instance.enabled) {
      // 已连接但列表失败：保留连接状态，只把云端区域标为失败。
      try {
        files = await AlipanClient.listAllBackupFiles();
      } catch (e) {
        cloudListError = userError(e, s, fallback: s.backupCloudFailed);
      }
    }
    return CloudSnapshot(
      connected: connected,
      configured: await AlipanClient.configured(),
      files: files,
      auto: auto,
      keep: keep,
      uploadMode: uploadMode,
      localFiles: const <BackupFileDto>[],
      localLastMs: 0,
      cloudListError: cloudListError,
      needsReauth: needsReauth,
      lastError: lastError,
      lastUploadMs: lastUploadMs,
      lastUploadName: lastUploadName,
      hasPassword: hasPassword,
    );
  }

  Future<void> _reload() async {
    try {
      final snap = await (widget.loadSnapshot ?? _loadFromBridge)();
      if (!mounted) return;
      setState(() {
        _snap = snap;
        _error = null;
        _loading = false;
        if (!snap.connected) {
          _restoreCandidates = const <CloudRestoreCandidate>[];
          _restoreError = '';
        }
      });
      if (snap.connected) {
        unawaited(_loadPhotoSync());
        if (NetworkGate.instance.enabled) {
          unawaited(_loadRestoreCandidates());
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, stringsOf(context));
        _loading = false;
      });
    }
  }

  Future<void> _loadPhotoSync() async {
    try {
      await _photoSync.refresh();
    } catch (_) {
      // 状态读取失败不影响云盘页其他区域。
    }
  }

  Future<void> _loadRestoreCandidates() async {
    if (!mounted) return;
    if (!NetworkGate.instance.enabled) {
      setState(() {
        _restoreCandidates = const <CloudRestoreCandidate>[];
        _restoreLoading = false;
        _restoreError = '';
      });
      return;
    }
    setState(() {
      _restoreLoading = true;
      _restoreError = '';
    });
    try {
      final list = await _photoRestore.listCandidates();
      if (!mounted) return;
      setState(() => _restoreCandidates = list);
    } catch (e) {
      if (!mounted) return;
      setState(() => _restoreError = userError(e, stringsOf(context)));
    } finally {
      if (mounted) setState(() => _restoreLoading = false);
    }
  }

  Future<void> _connect() async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    if (!await AlipanClient.configured()) {
      _toast(s.backupCloudNotConfiguredHint);
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      // 先注册回调，再打开授权页；凭据为应用内置，用户只看登录/授权页
      final wait = PlatformChannel.waitAuthCode();
      final session = await AlipanClient.beginAuth();
      final started = await PlatformChannel.startAlipanAuthResult(
        session.url,
        state: session.state,
      );
      switch (started) {
        case PlatformActionResult.networkDisabled:
          unawaited(wait.then<void>((_) {}, onError: (Object _) {}));
          PlatformChannel.cancelAuthWait();
          try {
            await AlipanClient.clearAuthSession();
          } catch (_) {
            // 清理临时授权状态失败不掩盖总开关原因。
          }
          if (mounted) _toast(s.alipanErrorNetworkDisabled);
          return;
        case PlatformActionResult.failed:
          unawaited(wait.then<void>((_) {}, onError: (Object _) {}));
          PlatformChannel.cancelAuthWait();
          try {
            await AlipanClient.clearAuthSession();
          } catch (_) {
            // 清理失败仍按启动授权页失败处理。
          }
          throw AlipanException(s.cloudOpenAuthFailed);
        case PlatformActionResult.ok:
          break;
      }
      if (mounted) _toast(s.backupCloudWaitingAuth);
      final callback = await wait;
      await AlipanClient.exchangeCode(callback.code, state: callback.state);
      await _reload();
      _toast(s.backupCloudConnected);
    } on TimeoutException {
      _toast(s.backupCloudAuthTimeout);
    } catch (e) {
      debugPrint('[alipan] connect failed: ${errorText(e)}');
      _toast(userError(e, s, fallback: s.backupCloudFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 「立即上传」与自动上传共用同一管线：临时 `.rstar` 上传到 `v5/` + 旧根目录清理。
  Future<void> _uploadLatest() async {
    final s = stringsOf(context);
    if (_busy) return;
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    setState(() => _busy = true);
    try {
      if (!await _ensurePlainUploadAck(s) || !mounted) return;
      try {
        await BackupService.uploadLatest();
      } on WifiConfirmationRequiredException {
        if (!mounted) return;
        final confirmed = await _confirmCellularUpload(s);
        if (!confirmed || !mounted) return;
        await BackupService.uploadLatest(allowCellular: true);
      }
      await _reload();
      _toast(s.backupDone);
    } catch (e) {
      debugPrint('[alipan] upload failed: ${errorText(e)}');
      _toast(userError(e, s, fallback: s.backupCloudFailed));
      await _reload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmCellularUpload(RstarStrings s) async {
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupWifiConfirmTitle),
        content: Text(s.backupWifiConfirmBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.backupWifiConfirmContinue),
          ),
        ],
      ),
    );
    return ok == true;
  }

  /// 无已存口令时要求一次性明文风险确认并持久化 ack；口令读取失败不降明文。
  Future<bool> _ensurePlainUploadAck(RstarStrings s) async {
    final BackupPasswordStatus status;
    try {
      status = await BackupPasswords.store.status();
    } catch (_) {
      if (mounted) _toast(s.backupPasswordUnavailable);
      return false;
    }
    if (status.has) return true;
    final existing = await getConfig(key: kCloudPlainUploadAckKey);
    if (existing == '1') return true;
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(s.cloudPlainUploadRiskTitle),
        content: Text(s.cloudPlainUploadRiskBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.cloudPlainUploadRiskConfirm),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return false;
    await setConfig(key: kCloudPlainUploadAckKey, value: '1');
    return true;
  }

  Future<void> _setAuto(bool value) async {
    final snap = _snap;
    if (snap == null) return;
    final s = stringsOf(context);
    if (value) {
      try {
        if (!await _ensurePlainUploadAck(s)) return;
      } catch (e) {
        if (mounted) {
          _toast(userError(e, s, fallback: s.settingsSaveFailed));
        }
        return;
      }
    }
    if (!mounted) return;
    setState(() => _snap = snap.copyWith(auto: value));
    try {
      await setConfig(key: kAutoBackupKey, value: value ? '1' : '0');
    } catch (e) {
      if (!mounted) return;
      setState(() => _snap = snap);
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _logout() async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.cloudLogout),
        content: Text(s.cloudLogoutConfirmBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.cloudLogoutConfirm),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      // 排空原生待交换授权码，再清本机登录信息；云端文件不动。
      await PlatformChannel.takePendingAuthCode();
      await AlipanClient.disconnect();
      await _reload();
      _toast(s.cloudLogout);
    } catch (e) {
      _toast(userError(e, s, fallback: s.backupCloudFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickKeep() async {
    final s = stringsOf(context);
    final snap = _snap;
    if (snap == null) return;
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.backupCloudKeep,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          for (final n in <int>{
            if (!kBackupRetentionCountOptions.contains(snap.keep)) snap.keep,
            ...kBackupRetentionCountOptions,
          })
            GroupedListTile(
              icon: Icons.inventory_2_outlined,
              title: '$n',
              trailing: n == snap.keep
                  ? const Icon(Icons.check, size: Tokens.iconSm)
                  : null,
              onTap: () => Navigator.of(context).pop<int>(n),
            ),
        ],
      ),
    );
    if (picked == null) return;
    try {
      await setConfig(key: kAutoBackupKeepKey, value: '$picked');
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _pickUploadMode() async {
    final s = stringsOf(context);
    final snap = _snap;
    if (snap == null) return;
    final picked = await PickerSheet.show<String>(
      context: context,
      title: s.backupCloudUploadMode,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          GroupedListTile(
            icon: Icons.bolt_outlined,
            title: s.backupCloudUploadInstant,
            trailing: snap.uploadMode == kAlipanUploadInstant
                ? const Icon(Icons.check, size: Tokens.iconSm)
                : null,
            onTap: () => Navigator.of(context).pop(kAlipanUploadInstant),
          ),
          GroupedListTile(
            icon: Icons.schedule_outlined,
            title: s.backupCloudUploadDaily,
            trailing: snap.uploadMode == kAlipanUploadDaily
                ? const Icon(Icons.check, size: Tokens.iconSm)
                : null,
            onTap: () => Navigator.of(context).pop(kAlipanUploadDaily),
          ),
        ],
      ),
    );
    if (picked == null) return;
    try {
      await setConfig(
        key: kBackupQuickSyncKey,
        value: picked == kAlipanUploadInstant ? '1' : '0',
      );
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  /// 首次开启照片同步的一次性说明；返回 true 表示可以继续开启。
  Future<bool> _ensurePhotoSyncExplained() async {
    if (_syncStatus.explained) return true;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoSyncFirstTitle),
        content: Text(s.photoSyncFirstBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.photoSyncFirstAgree),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return false;
    await _photoSync.markExplained();
    return true;
  }

  Future<void> _togglePhotoSync(bool enabled) async {
    final s = stringsOf(context);
    if (enabled) {
      if (!NetworkGate.instance.enabled) {
        _toast(s.alipanErrorNetworkDisabled);
        return;
      }
      if (!(_snap?.connected ?? false)) {
        _toast(s.photoSyncNeedConnect);
        return;
      }
      if (!await _ensurePhotoSyncExplained()) return;
    }
    try {
      await _photoSync.setEnabled(enabled);
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
      return;
    }
    if (enabled) await _syncPhotosNow();
  }

  Future<void> _syncPhotosNow() async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    try {
      PhotoSyncResult? result;
      final controller = _photoSync;
      if (controller is PhotoSyncService) {
        var outcome = await controller.syncNowWithNetwork(
          confirmDeletes: _confirmPhotoDelete,
        );
        if (outcome.needsWifiConfirmation) {
          if (!mounted || !await _confirmCellularUpload(s)) return;
          outcome = await controller.syncNowWithNetwork(
            confirmDeletes: _confirmPhotoDelete,
            allowCellular: true,
          );
        }
        result = outcome.result;
      } else {
        result = await controller.syncNow(confirmDeletes: _confirmPhotoDelete);
      }
      if (!mounted) return;
      if (result != null) {
        _toast(s.photoSyncDone);
        return;
      }
      final status = _photoSync.status.value;
      if (status.offlineQueued) {
        _toast(s.photoSyncOfflineQueued);
      } else if (status.lastError.isNotEmpty) {
        // 落盘值已由同步服务本地化；只对仍带机器前缀/旧版原文的旧值再映射一次，
        // 其余按原样展示，避免英文 locale 被二次兜底成通用失败。
        _toast(userError(status.lastError, s, fallback: status.lastError));
      } else {
        _toast(s.photoSyncFailed);
      }
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.photoSyncFailed));
    }
  }

  /// 批量删除确认（引擎只在 ≥10 张或 ≥20% 时调用）。
  Future<bool> _confirmPhotoDelete(PhotoDeleteBatch batch) async {
    if (!mounted) return false;
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final percent = '${(batch.ratio * 100).round()}%';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoSyncDeleteConfirmTitle),
        content: Text(
          s.photoSyncDeleteConfirmBody(
            batch.keys.length,
            batch.syncedTotal,
            percent,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.photoSyncDeleteConfirm),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// 恢复提交后的默认刷新：库已换，必须重新打开并刷新照片代缓存。
  ///
  /// Q1-C：`ensureDb()` 后只经共享 helper 刷新 gate 一次，返回可空 notice key。
  Future<String?> _afterRestore(RestoreNetworkIntent intent) async {
    await ensureDb();
    final noticeKey = await finishRestoreNetworkPreference(intent);
    await refreshPhotoPathCacheFromPlatform();
    await _reload();
    return noticeKey;
  }

  Future<void> _restorePaired(CloudRestoreCandidate candidate) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    if (candidate.isRstar) {
      await _restoreRstar(candidate);
      return;
    }
    final warning = candidate.metaMissing
        ? '\n\n${s.photoRestoreMissingMetaWarning}'
        : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.photoRestorePreviewTitle),
        content: Text(
          s.photoRestorePreviewBody(
                candidate.ledger.name,
                candidate.detailCount,
                candidate.photoCount,
                _sizeText(candidate.totalBytes),
              ) +
              warning,
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.photoRestoreButton),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _restoring = true;
      _restoringName = candidate.ledger.name;
      _restoreProgress = null;
    });
    final wasCloudConnected = await _cloudConnectedBeforeRestore();
    LedgerRestorePreview? preview;
    try {
      // 下载/校验/预览在门外；只有提交换库进入恢复临界区。
      preview = await _photoRestore.prepare(
        candidate.ledger,
        onProgress: (progress) {
          if (mounted) setState(() => _restoreProgress = progress);
        },
      );
      if (!mounted) {
        await _photoRestore.cancel(preview);
        return;
      }
      final migrationPreview = preview.migrationPreview;
      if (preview.migrationRequired && migrationPreview != null) {
        final migrated = await showMigrationPreviewDialog(
          context,
          preview: migrationPreview,
        );
        if (!migrated || !mounted) {
          await _photoRestore.cancel(preview);
          return;
        }
      }
      var allowMissing = false;
      if (preview.missingPhotoKeys.isNotEmpty) {
        final sample = preview.missingPhotoKeys.take(5).join(', ');
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(s.photoRestoreMissingTitle),
            content: Text(
              s.photoRestoreMissingBody(
                preview!.missingPhotoKeys.length,
                sample,
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(ctx).pop<bool>(false),
                child: Text(s.cancel),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: () => Navigator.of(ctx).pop<bool>(true),
                child: Text(s.photoRestoreAllowMissing),
              ),
            ],
          ),
        );
        if (proceed != true) {
          await _photoRestore.cancel(preview);
          return;
        }
        allowMissing = true;
      }
      if (!mounted) return;
      setState(
        () => _restoreProgress = const PhotoRestoreProgress(
          phase: 'commit',
          done: 0,
          total: 1,
          bytesDone: 0,
          bytesTotal: 0,
        ),
      );
      final prepared = preview;
      final intent = await captureRestoreNetworkIntent();
      final customAfterRestore = widget.afterRestore;
      final noticeKey = await runRecoveryExclusive<String?>(() async {
        await _photoRestore.commit(prepared, allowMissing: allowMissing);
        if (customAfterRestore != null) {
          await customAfterRestore();
          // 自定义 afterRestore 返回时 DB 已就绪：仍只经 helper 刷新 gate 一次。
          return finishRestoreNetworkPreference(intent);
        }
        return _afterRestore(intent);
      });
      final noticeText = restoreNetworkNoticeText(s, noticeKey);
      _toast(
        noticeText ??
            (wasCloudConnected
                ? s.backupRestoreCloudKept
                : s.backupRestoreCloudRelogin),
      );
    } catch (e) {
      if (preview != null) {
        try {
          await _photoRestore.cancel(preview);
        } catch (_) {}
      }
      _toast('${s.photoRestoreFailed}：${userError(e, s)}');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _restoring = false;
          _restoringName = '';
          _restoreProgress = null;
        });
      }
    }
  }

  /// 云端 `.rstar` 候选：下载到恢复临时根 → 共享 `.rstar` 恢复管线；副本 `finally` 删除。
  ///
  /// 绝不交给 `.db` 配对恢复解析；失败/取消清理临时副本。
  Future<void> _restoreRstar(CloudRestoreCandidate candidate) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    setState(() {
      _busy = true;
      _restoring = true;
      _restoringName = candidate.ledger.name;
      _restoreProgress = null;
    });
    final wasCloudConnected = await _cloudConnectedBeforeRestore();
    String? dest;
    try {
      final temp = await CloudRestoreTemp.directory();
      await ensureStorageSpace(
        path: temp.path,
        requiredBytes: candidate.totalBytes,
      );
      dest = await CloudRestoreTemp.allocate('rstar');
      final download =
          widget.downloadCloud ??
          (String fileId, String destPath, {int? expectedSize}) =>
              AlipanClient.download(
                fileId,
                destPath,
                expectedSize: expectedSize,
              );
      await download(
        candidate.ledger.fileId,
        dest,
        expectedSize: candidate.ledger.size > 0 ? candidate.ledger.size : null,
      );
      if (!mounted) return;
      final outcome = await commitRstarRestoreFromPath(
        context: context,
        path: dest,
        name: candidate.ledger.name,
        cloudPasswordHint: true,
        attachExternalPhotos: _photoRestore is PhotoExternalAttachController
            ? (_photoRestore as PhotoExternalAttachController)
                  .attachExternalPhotos
            : null,
        afterCommit: () async {
          final custom = widget.afterRestore;
          if (custom != null) await custom();
          if (mounted) await _reload();
        },
      );
      if (!mounted) return;
      if (outcome.committed) {
        if (candidate.kind == CloudRestoreKind.v5Rstar) {
          await _recordRestoredV5QuickSync(
            candidate: candidate,
            downloadedPath: dest,
          );
        }
        final noticeText = restoreNetworkNoticeText(s, outcome.noticeKey);
        final missingText = outcome.missingPhotoKeys.isEmpty
            ? null
            : s.rstarPhotoMissingSummary(
                outcome.missingPhotoKeys.length,
                outcome.missingPhotoKeys.take(5).join(', '),
              );
        _toast(
          noticeText ??
              missingText ??
              (wasCloudConnected
                  ? s.backupRestoreCloudKept
                  : s.backupRestoreCloudRelogin),
        );
      } else if (outcome.error.isNotEmpty) {
        _toast('${s.rstarRestoreFailed}：${outcome.error}');
      }
    } catch (e) {
      if (mounted) {
        _toast('${s.rstarRestoreFailed}：${userError(e, s)}');
      }
    } finally {
      await cleanupTempFile(dest);
      if (mounted) {
        setState(() {
          _busy = false;
          _restoring = false;
          _restoringName = '';
          _restoreProgress = null;
        });
      }
    }
  }

  /// 恢复云端 v5 快照成功后回写快速同步游标：远端快照 ID（含包内容
  /// SHA-256）与恢复后的当前写库序号，避免下次检查把同一快照再次判为冲突。
  Future<void> _recordRestoredV5QuickSync({
    required CloudRestoreCandidate candidate,
    required String downloadedPath,
  }) async {
    try {
      var sha = '';
      try {
        final file = File(downloadedPath);
        if (downloadedPath.isNotEmpty && await file.exists()) {
          sha = shared_sha256.sha256HexOf(await file.readAsBytes());
        }
      } catch (_) {
        // 摘要重算失败时仍写入文件名/ETag，游标至少指向该快照。
      }
      await BackupCoordinator.instance.recordRestoredRemote(
        targetId: kBackupSyncTargetAlipan,
        remote: BackupSyncedId(
          name: candidate.ledger.name,
          etag: candidate.ledger.etag,
          sha256: sha,
        ),
        dirtySeq: await BackupQuickSync.readDirtySeq(),
      );
    } catch (_) {
      // 游标回写失败不推翻已成功的云端恢复。
    }
  }

  String _sizeText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  String? _latestCloudLine(RstarStrings s, CloudSnapshot snap) {
    if (snap.files.isEmpty) return null;
    final file = snap.files.first;
    final time = parseBackupNameMs(file.name);
    final when = time == null ? file.createdAt : localMmddHhmm(time);
    final size = _sizeText(file.size);
    final type = file.name.toLowerCase().endsWith('.rstar')
        ? s.backupRecordBundle
        : s.cloudRecordLedgerOnly;
    return '$when · $size · $type';
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snap = _snap;
    if (_loading && snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupCloudTitle)),
        body: ResponsiveBody(
          child: const Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupCloudTitle)),
        body: ResponsiveBody(child: _errorBody(s, _error ?? s.loadFailed)),
      );
    }
    final neutral = theme.colorScheme.onSurfaceVariant;
    final latest = _latestCloudLine(s, snap);
    final networkEnabled = NetworkGate.instance.enabled;
    return Scaffold(
      appBar: AppBar(title: Text(s.backupCloudTitle)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_error != null) ...<Widget>[
              _errorCard(s, _error!),
              const SizedBox(height: Tokens.s8),
            ],
            if (!networkEnabled) ...<Widget>[
              _networkDisabledBanner(s),
              const SizedBox(height: Tokens.s8),
            ],
            SectionHeader(s.cloudAccountTitle),
            CloudAccountCard(
              connected: snap.connected,
              configured: snap.configured,
              needsReauth: snap.needsReauth,
              busy: _busy,
              enabled: networkEnabled,
              onConnect: _connect,
            ),
            if (snap.connected) ...<Widget>[
              SectionHeader(s.backupCloudTitle),
              AppCard(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      s.cloudLatestTitle,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      latest ?? s.backupCloudEmpty,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                    if (snap.lastError.isNotEmpty) ...<Widget>[
                      const SizedBox(height: Tokens.s8),
                      Text(
                        snap.lastError,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                    if (snap.cloudListError.isNotEmpty) ...<Widget>[
                      const SizedBox(height: Tokens.s8),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '${s.loadFailed}：${snap.cloudListError}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.error,
                              ),
                            ),
                          ),
                          TextButton(onPressed: _reload, child: Text(s.retry)),
                        ],
                      ),
                    ],
                    const SizedBox(height: Tokens.s12),
                    FilledButton.tonal(
                      onPressed: _busy || !networkEnabled
                          ? null
                          : _uploadLatest,
                      child: Text(s.cloudUploadLatest),
                    ),
                    const SizedBox(height: Tokens.s8),
                    Text(
                      s.cloudUploadLatestHint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ],
                ),
              ),
              SectionHeader(s.backupCloudAuto),
              UploadSettingsCard(
                auto: snap.auto,
                uploadMode: snap.uploadMode,
                keep: snap.keep,
                includeBundle: snap.includeBundle,
                hasPassword: snap.hasPassword,
                latestBundleMs: snap.latestBundleMs,
                enabled: !_busy,
                onAutoChanged: _setAuto,
                onPickUploadMode: _pickUploadMode,
                onPickKeep: _pickKeep,
                onIncludeBundleChanged: (_) {},
              ),
              SectionHeader(s.photoSyncTitle),
              PhotoSyncCard(
                status: _syncStatus,
                actionsEnabled: !_busy && !_restoring && networkEnabled,
                onToggle: _togglePhotoSync,
                onSyncNow: _syncPhotosNow,
              ),
              SectionHeader(s.photoRestoreTitle),
              PairedRestoreSection(
                restoring: _restoring,
                restoringName: _restoringName,
                progress: _restoreProgress,
                loading: _restoreLoading,
                error: _restoreError,
                candidates: _restoreCandidates,
                actionsEnabled: !_busy && !_restoring && networkEnabled,
                onRestore: _restorePaired,
                onRetry: _loadRestoreCandidates,
              ),
              const SizedBox(height: Tokens.s8),
              CloudLogoutTile(busy: _busy, onLogout: _logout),
            ],
            if (_busy)
              const Padding(
                padding: EdgeInsets.all(Tokens.s24),
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      ),
    );
  }

  /// 联网总开关关闭横幅 + 真实「去联网控制」跳转。
  Widget _networkDisabledBanner(RstarStrings s) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      key: const ValueKey<String>('cloud.networkDisabledBanner'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.wifi_off_outlined, size: Tokens.iconMd, color: neutral),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.cloudNetworkDisabledBanner,
                  style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                ),
                TextButton(
                  key: const ValueKey<String>('cloud.networkControlGo'),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, Tokens.touchTarget),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (BuildContext _) => const NetworkControlPage(),
                    ),
                  ),
                  child: Text(s.networkDisabledGo),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 内联错误（保留其余区域可用）。
  Widget _errorCard(RstarStrings s, String message) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              '${s.loadFailed}：$message',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.error),
            ),
          ),
          TextButton(
            onPressed: _reload,
            style: TextButton.styleFrom(
              minimumSize: const Size(0, Tokens.touchTarget),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(s.retry),
          ),
        ],
      ),
    );
  }

  /// 首次加载失败（无任何数据）：原因 + 重试。
  Widget _errorBody(RstarStrings s, String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Tokens.s24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text('${s.loadFailed}：$message', textAlign: TextAlign.center),
            const SizedBox(height: Tokens.s12),
            FilledButton(onPressed: _reload, child: Text(s.retry)),
          ],
        ),
      ),
    );
  }
}
