// 阿里云盘备份页（WP-23c；UI-10 统一次级页面）：连接（oob + PKCE）、上传、云端列表、
// 恢复、保留份数。
//
// 网络请求全部在 `cloud/alipan.dart`（dart:io）；本地备份/恢复走 bridge。
// 凭据填应用自己的 client_id（开放平台），token 仅存本机（ADR-0019 D5）。
//
// 状态口径（UI-10）：
// - 登录/上传状态与本地备份状态分区呈现，互不代表对方已完成；
// - 不用云朵图标暗示「已同步」：连接成功只写「已连接」，最新云端备份时间来自真实列表；
// - 加载完成前不显示「未连接」，云端列表读取失败与本地读取失败各自标出。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../cloud/alipan.dart';
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/photo_restore_service.dart';
import '../cloud/photo_sync.dart';
import '../cloud/photo_sync_service.dart';
import '../cloud/recovery_coordinator.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rust/api.dart';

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
  });

  /// 是否已连接云盘。
  final bool connected;

  /// 云端备份（时间倒序；未连接 = 空）。
  final List<AlipanFile> files;

  /// 是否开启自动上传。
  final bool auto;

  /// 云端保留份数。
  final int keep;

  /// 本地备份（与云盘状态独立）。
  final List<BackupFileDto> localFiles;

  /// 本地上次备份时间（毫秒 UTC；0 = 从未备份）。
  final int localLastMs;

  /// 安装包是否内置了可用的阿里云盘应用凭据。
  final bool configured;

  /// 自动上传节奏（`instant` / `daily`）。
  final String uploadMode;

  /// 本地 `.rstar` 备份包（手动上传候选）。
  final List<RstarFileInfo> bundles;

  /// 云端列表读取失败原因（空 = 成功）。
  final String cloudListError;

  /// 本地备份读取失败原因（空 = 成功）。
  final String localError;

  /// 刷新被拒后需要用户重新登录（自动同步已暂停）。
  final bool needsReauth;

  /// 复制并覆盖本地偏好（乐观更新用）。
  CloudSnapshot copyWith({bool? auto, int? keep, String? uploadMode}) =>
      CloudSnapshot(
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
  });

  /// 快照读取（null = 生产实现）。
  final CloudSnapshotLoader? loadSnapshot;

  /// 照片同步控制器（null = 生产单例；测试注入）。
  final PhotoSyncController? photoSync;

  /// 配对恢复控制器（null = 生产单例；测试注入）。
  final PhotoRestoreController? photoRestore;

  /// 恢复提交后的刷新钩子（null = 打开库 + 刷新照片代缓存 + 重载页面）。
  final Future<void> Function()? afterRestore;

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
    _reload();
  }

  @override
  void dispose() {
    _photoSync.status.removeListener(_onSyncStatus);
    super.dispose();
  }

  void _onSyncStatus() {
    if (!mounted) return;
    setState(() => _syncStatus = _photoSync.status.value);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<CloudSnapshot> _loadFromBridge() async {
    // 历史遗留的待交换码一律丢弃：每次连接都走一次全新的授权会话，
    // 避免旧 code 配新 verifier 导致 InvalidCode（授权只有一次机会）。
    await PlatformChannel.takePendingAuthCode();
    final connected = await AlipanClient.connected();
    final needsReauth = await AlipanClient.needsReauth();
    final auto = await getConfig(key: kAlipanAuto);
    final keep = int.tryParse(await getConfig(key: kAlipanKeep)) ?? 5;
    final uploadMode =
        await getConfig(key: kAlipanUploadModeKey) == kAlipanUploadDaily
        ? kAlipanUploadDaily
        : kAlipanUploadInstant;
    var files = <AlipanFile>[];
    var cloudListError = '';
    if (connected) {
      // 已连接但列表失败：保留连接状态，只把云端列表区域标为失败
      try {
        files = await AlipanClient.listFiles();
      } catch (e) {
        cloudListError = errorText(e);
      }
    }
    // 本地备份独立读取：失败不影响云盘状态展示
    var localFiles = <BackupFileDto>[];
    var localError = '';
    try {
      localFiles = await listBackups(dir: await BackupService.backupDir());
    } catch (e) {
      localError = errorText(e);
    }
    var localLast = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
    if (localLast == 0 && localFiles.isNotEmpty) {
      localLast = localFiles.first.createdMs;
    }
    var bundles = <RstarFileInfo>[];
    try {
      bundles = await BackupService.listRstarFiles(
        await BackupService.backupDir(),
      );
    } catch (_) {}
    return CloudSnapshot(
      connected: connected,
      configured: await AlipanClient.configured(),
      files: files,
      auto: auto == '1',
      keep: keep,
      uploadMode: uploadMode,
      localFiles: localFiles,
      localLastMs: localLast,
      bundles: bundles,
      cloudListError: cloudListError,
      localError: localError,
      needsReauth: needsReauth,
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
        unawaited(_loadRestoreCandidates());
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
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
      setState(() => _restoreError = errorText(e));
    } finally {
      if (mounted) setState(() => _restoreLoading = false);
    }
  }

  Future<void> _connect() async {
    final s = stringsOf(context);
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
      if (!await PlatformChannel.startAlipanAuth(
        session.url,
        state: session.state,
      )) {
        throw AlipanException(s.cloudOpenAuthFailed);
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
      _toast('${s.backupCloudFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 手动上传：优先上传本地最新 `.rstar`，没有则让用户选文件。
  Future<void> _uploadNow() async {
    final snap = _snap;
    final bundle = snap?.bundles.isNotEmpty == true
        ? snap!.bundles.first
        : null;
    if (bundle == null) {
      await _pickBundleAndUpload();
      return;
    }
    await _uploadPath(bundle.path, bundle.name);
  }

  /// 选一个本地备份包上传（可跨目录）。
  Future<void> _pickBundleAndUpload() async {
    final s = stringsOf(context);
    final picked = await PlatformChannel.pickFile();
    if (!mounted || picked.cancelled) return;
    if (picked.path == null || !picked.path!.toLowerCase().endsWith('.rstar')) {
      _toast(s.backupFromFileInvalid);
      return;
    }
    final name = picked.name.isEmpty
        ? picked.path!.split('/').last
        : picked.name;
    await _uploadPath(picked.path!, name);
  }

  Future<void> _uploadPath(String path, String name) async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      await AlipanClient.upload(path, name: name);
      final snap = _snap;
      await AlipanClient.prune(snap?.keep ?? 5);
      await _reload();
      _toast(s.backupDone);
    } catch (e) {
      debugPrint('[alipan] upload failed: ${errorText(e)}');
      _toast('${s.backupCloudFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore(AlipanFile f) async {
    final s = stringsOf(context);
    final isBundle = f.name.toLowerCase().endsWith('.rstar');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupCloudRestore),
        content: Text('${f.name}\n\n${s.backupRestoreConfirm}'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.backupCloudRestore),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    var ticket = '';
    var dest = '';
    try {
      final backupDir = await BackupService.backupDir();
      final restoreTemp = await CloudRestoreTemp.directory();
      await runRecoveryExclusive(() async {
        final ext = isBundle ? 'rstar' : 'db';
        dest = await CloudRestoreTemp.allocate(ext);
        await AlipanClient.download(
          f.fileId,
          dest,
          expectedSize: f.size > 0 ? f.size : null,
        );
        if (isBundle) {
          final encrypted = await rstarPackageEncrypted(path: dest);
          String? password;
          if (encrypted) {
            password = await _askPassword();
            if (password == null || !mounted) return;
          }
          final preview = await inspectRstarBackup(
            path: dest,
            password: password,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          );
          ticket = preview.ticket;
          if (!mounted) {
            await cancelRstarRestore(ticket: ticket);
            ticket = '';
            return;
          }
          final confirm = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(s.rstarPreviewTitle),
              content: Text(
                '${s.rstarPreviewDetails}: ${preview.detailCount}\n'
                '${s.rstarPreviewPhotos}: ${preview.photoCount}\n'
                '${s.rstarPreviewTarget}: ${preview.targetBookCount} / '
                '${preview.targetDetailCount}',
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(s.cancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: Text(s.backupRestore),
                ),
              ],
            ),
          );
          if (confirm != true || !mounted) {
            await cancelRstarRestore(ticket: ticket);
            ticket = '';
            return;
          }
          await commitRstarRestore(
            ticket: ticket,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          );
          ticket = '';
          // 恢复提交切了照片代；并发 ensureDb 可能复用恢复前发起的请求，
          // 这里再显式刷新一次，保证缓存指向新代。
          await refreshPhotoPathCacheFromPlatform();
        } else {
          // `.db` 不含照片：恢复前预检当前照片代的引用/缺失，缺失不阻断但必须提示。
          final support = await getApplicationSupportDirectory();
          final check = await precheckSnapshotPhotos(
            dbPath: dest,
            photoRoot: '${support.path}/$photoRootName',
          );
          if (!mounted) return;
          final photoOk = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(s.backupRestore),
              content: Text(
                s.backupDbPhotoPrecheck(check.referenced, check.missing),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop<bool>(false),
                  child: Text(s.cancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop<bool>(true),
                  child: Text(s.backupRestore),
                ),
              ],
            ),
          );
          if (photoOk != true || !mounted) return;
          await restoreBackup(
            // 安全副本写第一个目录（备份目录）；临时根只用于本次下载副本。
            dirs: <String>[backupDir, restoreTemp.path],
            path: dest,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          );
        }
        await ensureDb();
      });
      await _reload();
      _toast(s.backupRestoreDone);
    } catch (e) {
      if (ticket.isNotEmpty) {
        try {
          await cancelRstarRestore(ticket: ticket);
        } catch (_) {}
      }
      _toast('${s.backupRestoreFailed}：${errorText(e)}');
    } finally {
      // 云端副本只用于本次恢复：成功/失败/取消都删（安全副本由 Rust 侧保留）。
      if (dest.isNotEmpty) {
        try {
          await File(dest).delete();
        } on FileSystemException catch (e) {
          debugPrint('[alipan] cleanup failed: $e');
        }
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 加密包口令输入（恢复用，不二次确认）。
  Future<String?> _askPassword() async {
    final s = stringsOf(context);
    final ctrl = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.rstarPasswordPrompt),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(
            labelText: s.rstarPasswordPrompt,
            helperText: s.rstarPasswordHint,
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: Text(s.backupRestore),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<void> _delete(AlipanFile f) async {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.cloudDeleteConfirmBody(f.name)),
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
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await AlipanClient.delete(f.fileId);
      await _reload();
    } catch (e) {
      _toast(errorText(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disconnect() async {
    await AlipanClient.disconnect();
    await _reload();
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
      if (!(_snap?.connected ?? false)) {
        _toast(s.photoSyncNeedConnect);
        return;
      }
      if (!await _ensurePhotoSyncExplained()) return;
    }
    try {
      await _photoSync.setEnabled(enabled);
      if (enabled) {
        unawaited(_photoSync.syncNow(confirmDeletes: _confirmPhotoDelete));
      }
    } catch (e) {
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
    }
  }

  Future<void> _syncPhotosNow() async {
    final s = stringsOf(context);
    final result = await _photoSync.syncNow(
      confirmDeletes: _confirmPhotoDelete,
    );
    if (!mounted) return;
    if (result != null) {
      _toast(s.photoSyncDone);
      return;
    }
    final status = _photoSync.status.value;
    if (status.offlineQueued) {
      _toast(s.photoSyncOfflineQueued);
    } else if (status.lastError.isNotEmpty) {
      _toast(status.lastError);
    } else {
      _toast(s.photoSyncFailed);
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
  Future<void> _afterRestore() async {
    await ensureDb();
    await refreshPhotoPathCacheFromPlatform();
    await _reload();
  }

  String _restorePhaseLabel(RstarStrings s, String phase) => switch (phase) {
    'ledger' => s.photoRestorePhaseLedger,
    'meta' => s.photoRestorePhaseMeta,
    'photos' => s.photoRestorePhasePhotos,
    'commit' => s.photoRestorePhaseCommit,
    _ => phase,
  };

  Future<void> _restorePaired(CloudRestoreCandidate candidate) async {
    final s = stringsOf(context);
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
    LedgerRestorePreview? preview;
    try {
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
      await _photoRestore.commit(preview, allowMissing: allowMissing);
      await (widget.afterRestore ?? _afterRestore)();
      _toast(s.photoRestoreDone);
    } catch (e) {
      if (preview != null) {
        try {
          await _photoRestore.cancel(preview);
        } catch (_) {}
      }
      _toast('${s.photoRestoreFailed}：${errorText(e)}');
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
          for (final n in <int>[3, 5, 10])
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
      await setConfig(key: kAlipanKeep, value: '$picked');
      await _reload();
    } catch (e) {
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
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
      await setConfig(key: kAlipanUploadModeKey, value: picked);
      await _reload();
    } catch (e) {
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
    }
  }

  String _sizeText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snap = _snap;
    if (_loading && snap == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    if (snap == null) {
      return Scaffold(
        appBar: AppBar(),
        body: _errorBody(s, _error ?? s.loadFailed),
      );
    }
    final neutral = theme.colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          Tokens.s8,
          Tokens.s8,
          Tokens.s32,
        ),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s8,
              Tokens.s8,
              Tokens.s16,
            ),
            child: Text(
              s.backupCloudTitle,
              style: theme.textTheme.headlineLarge,
            ),
          ),
          if (_error != null) ...<Widget>[
            _errorCard(s, _error!),
            const SizedBox(height: Tokens.s8),
          ],
          // ---- 本地备份状态（与云盘状态独立） ----
          SectionHeader(s.cloudLocalTitle),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: Column(
              children: <Widget>[
                if (snap.localError.isNotEmpty)
                  GroupedListTile(
                    icon: Icons.error_outline,
                    iconColor: theme.colorScheme.error,
                    title: s.loadFailed,
                    subtitle: snap.localError,
                  )
                else ...<Widget>[
                  GroupedListTile(
                    icon: Icons.save_outlined,
                    iconColor: neutral,
                    title: s.backupLastAt,
                    trailing: Text(
                      snap.localLastMs > 0
                          ? localMmddHhmm(snap.localLastMs)
                          : s.backupNever,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.inventory_2_outlined,
                    iconColor: neutral,
                    title: s.backupListTitle,
                    trailing: Text(
                      s.cloudLocalCount(
                        snap.bundles.isNotEmpty
                            ? snap.bundles.length
                            : snap.localFiles.length,
                      ),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ),
                ],
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s4,
                    Tokens.s16,
                    Tokens.s12,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      s.cloudLocalHint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          // ---- 云盘账号与上传设置 ----
          SectionHeader(s.backupCloudTitle),
          if (!snap.connected)
            AppCard(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    snap.needsReauth
                        ? s.alipanNeedsReauth
                        : snap.configured
                        ? s.backupCloudNotConnected
                        : s.backupCloudNotConfigured,
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: Tokens.s8),
                  Text(
                    snap.needsReauth
                        ? s.alipanNeedsReauthHint
                        : snap.configured
                        ? s.backupCloudBuiltinHint
                        : s.backupCloudNotConfiguredHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  if (snap.configured) ...<Widget>[
                    const SizedBox(height: Tokens.s16),
                    FilledButton(
                      onPressed: _busy ? null : _connect,
                      child: Text(
                        snap.needsReauth
                            ? s.alipanReconnect
                            : s.backupCloudConnect,
                      ),
                    ),
                  ],
                ],
              ),
            )
          else
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    icon: Icons.account_circle_outlined,
                    iconColor: neutral,
                    title: s.cloudAccountTitle,
                    subtitle: s.backupCloudConnected,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.schedule_outlined,
                    iconColor: neutral,
                    title: s.cloudLastUpload,
                    // 时间戳长度不定，放副标题避免 320dp 下右侧溢出
                    subtitle: snap.files.isEmpty
                        ? s.backupCloudEmpty
                        : snap.files.first.createdAt,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.cloud_upload_outlined,
                    iconColor: neutral,
                    title: s.backupCloudUploadNow,
                    showChevron: true,
                    onTap: _busy ? null : _uploadNow,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.folder_open_outlined,
                    iconColor: neutral,
                    title: s.backupCloudUploadBundle,
                    showChevron: true,
                    onTap: _busy ? null : _pickBundleAndUpload,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.sync_outlined,
                    iconColor: neutral,
                    title: s.backupCloudAuto,
                    subtitle: s.backupCloudAutoHint,
                    trailing: Switch(
                      value: snap.auto,
                      onChanged: (v) async {
                        final s2 = stringsOf(context);
                        setState(() => _snap = snap.copyWith(auto: v));
                        try {
                          await setConfig(
                            key: kAlipanAuto,
                            value: v ? '1' : '0',
                          );
                        } catch (e) {
                          if (!mounted) return;
                          setState(() => _snap = snap);
                          _toast('${s2.settingsSaveFailed}：${errorText(e)}');
                        }
                      },
                    ),
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.bolt_outlined,
                    iconColor: neutral,
                    title: s.backupCloudUploadMode,
                    subtitle: snap.uploadMode == kAlipanUploadDaily
                        ? s.backupCloudUploadDaily
                        : s.backupCloudUploadInstant,
                    trailing: const Icon(
                      Icons.chevron_right,
                      size: Tokens.iconSm,
                    ),
                    onTap: _pickUploadMode,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.inventory_2_outlined,
                    iconColor: neutral,
                    title: s.backupCloudKeep,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          '${snap.keep}',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: neutral,
                          ),
                        ),
                        const Icon(Icons.chevron_right, size: Tokens.iconSm),
                      ],
                    ),
                    onTap: _pickKeep,
                  ),
                  _divider(),
                  GroupedListTile(
                    icon: Icons.link_off,
                    iconColor: neutral,
                    title: s.backupCloudDisconnect,
                    onTap: _busy ? null : _disconnect,
                  ),
                ],
              ),
            ),
          // ---- 照片同步 ----
          if (snap.connected) ...<Widget>[
            SectionHeader(s.photoSyncTitle),
            _photoSyncCard(s, theme, neutral),
            SectionHeader(s.photoRestoreTitle),
            _photoRestoreSection(s, theme, neutral),
          ],
          // ---- 云端备份列表 ----
          if (snap.connected) ...<Widget>[
            SectionHeader(s.backupCloudList),
            if (snap.cloudListError.isNotEmpty)
              _errorCard(s, snap.cloudListError)
            else if (snap.files.isEmpty)
              AppCard(
                padding: EdgeInsets.zero,
                child: EmptyState(
                  compact: true,
                  message: s.backupCloudEmpty,
                  illustration: Icon(
                    Icons.save_outlined,
                    size: Tokens.iconEmpty / 2,
                    color: theme.colorScheme.outline,
                  ),
                  action: FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, Tokens.touchTarget),
                    ),
                    onPressed: _busy ? null : _uploadNow,
                    child: Text(s.backupCloudUploadNow),
                  ),
                ),
              )
            else
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    for (final f in snap.files)
                      GroupedListTile(
                        icon: Icons.save_outlined,
                        iconColor: neutral,
                        title: f.name,
                        subtitle: '${f.createdAt} · ${_sizeText(f.size)}',
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            TextButton(
                              onPressed: _busy ? null : () => _restore(f),
                              child: Text(s.backupCloudRestore),
                            ),
                            TextButton(
                              onPressed: _busy ? null : () => _delete(f),
                              child: Text(s.delete),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
          ],
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(Tokens.s24),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }

  Widget _photoSyncCard(RstarStrings s, ThemeData theme, Color neutral) {
    final st = _syncStatus;
    final progress = st.progress;
    final percent = progress != null && progress.total > 0
        ? (progress.done / progress.total).clamp(0.0, 1.0)
        : null;
    final phase = progress?.phase == 'deleting'
        ? s.photoSyncDeleting
        : s.photoSyncRunning;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.photo_library_outlined,
            iconColor: neutral,
            title: s.photoSyncTitle,
            subtitle: s.photoSyncEnableHint,
            trailing: Switch(
              key: const Key('photo-sync-switch'),
              value: st.enabled,
              onChanged: _busy || _restoring ? null : _togglePhotoSync,
            ),
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.check_circle_outline,
            iconColor: neutral,
            title: s.photoSyncStatusSynced(st.synced),
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.cloud_upload_outlined,
            iconColor: neutral,
            title: s.photoSyncStatusPending(st.pending),
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.delete_outline,
            iconColor: neutral,
            title: s.photoSyncStatusPendingDelete(st.pendingDeletes),
          ),
          _divider(),
          GroupedListTile(
            icon: Icons.schedule_outlined,
            iconColor: neutral,
            title: s.photoSyncLastAt,
            trailing: Text(
              st.lastMs > 0 ? localMmddHhmm(st.lastMs) : s.photoSyncNever,
              style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
            ),
          ),
          if (st.lastError.isNotEmpty) ...<Widget>[
            _divider(),
            GroupedListTile(
              icon: Icons.error_outline,
              iconColor: theme.colorScheme.error,
              title: s.photoSyncFailed,
              subtitle: st.lastError,
            ),
          ],
          if (st.offlineQueued) ...<Widget>[
            _divider(),
            GroupedListTile(
              icon: Icons.cloud_off_outlined,
              iconColor: neutral,
              title: s.photoSyncOfflineQueued,
            ),
          ],
          if (st.running) ...<Widget>[
            _divider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  LinearProgressIndicator(value: percent, minHeight: 6),
                  const SizedBox(height: Tokens.s8),
                  Text(
                    progress == null
                        ? s.photoSyncRunning
                        : '$phase · ${s.photoSyncProgress(progress.done, progress.total, _sizeText(progress.bytesDone))}',
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ],
              ),
            ),
          ],
          _divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s4,
              Tokens.s16,
              Tokens.s8,
            ),
            child: FilledButton.tonal(
              key: const Key('photo-sync-now'),
              onPressed: st.running || !st.enabled || _busy || _restoring
                  ? null
                  : _syncPhotosNow,
              child: Text(s.photoSyncNow),
            ),
          ),
        ],
      ),
    );
  }

  Widget _photoRestoreSection(RstarStrings s, ThemeData theme, Color neutral) {
    if (_restoring) {
      final p = _restoreProgress;
      final percent = p != null && p.total > 0
          ? (p.done / p.total).clamp(0.0, 1.0)
          : null;
      final phase = p == null
          ? s.photoRestoreCommitting
          : _restorePhaseLabel(s, p.phase);
      return AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              '${s.photoRestoreButton}：$_restoringName',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(value: percent, minHeight: 6),
            const SizedBox(height: Tokens.s8),
            Text(
              p == null
                  ? s.photoRestoreCommitting
                  : s.photoRestoreProgress(
                      phase,
                      p.done,
                      p.total,
                      _sizeText(p.bytesDone),
                    ),
              style: theme.textTheme.bodySmall?.copyWith(color: neutral),
            ),
          ],
        ),
      );
    }
    if (_restoreLoading) {
      return AppCard(
        child: Row(
          children: <Widget>[
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: Tokens.s12),
            Expanded(child: Text(s.photoRestoreLoading)),
          ],
        ),
      );
    }
    if (_restoreError.isNotEmpty) return _errorCard(s, _restoreError);
    if (_restoreCandidates.isEmpty) {
      return AppCard(
        padding: EdgeInsets.zero,
        child: EmptyState(
          compact: true,
          message: s.photoRestoreEmpty,
          illustration: Icon(
            Icons.photo_library_outlined,
            size: Tokens.iconEmpty / 2,
            color: theme.colorScheme.outline,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s8,
            0,
            Tokens.s8,
            Tokens.s8,
          ),
          child: Text(
            s.photoRestoreHint,
            style: theme.textTheme.bodySmall?.copyWith(color: neutral),
          ),
        ),
        AppCard(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
          child: Column(
            children: <Widget>[
              for (var i = 0; i < _restoreCandidates.length; i++) ...<Widget>[
                GroupedListTile(
                  icon: Icons.photo_library_outlined,
                  iconColor: neutral,
                  title: _restoreCandidates[i].ledger.name,
                  subtitle: _restoreSubtitle(s, _restoreCandidates[i]),
                  trailing: TextButton(
                    key: Key(
                      'photo-restore-${_restoreCandidates[i].ledger.fileId}',
                    ),
                    onPressed: _busy || _restoring
                        ? null
                        : () => _restorePaired(_restoreCandidates[i]),
                    child: Text(s.photoRestoreButton),
                  ),
                ),
                if (i < _restoreCandidates.length - 1) _divider(),
              ],
            ],
          ),
        ),
      ],
    );
  }

  String _restoreSubtitle(RstarStrings s, CloudRestoreCandidate candidate) {
    final parts = <String>[
      s.photoRestoreDetails(candidate.detailCount),
      s.photoRestorePhotos(candidate.photoCount),
      s.photoRestoreSize(_sizeText(candidate.totalBytes)),
    ];
    if (candidate.metaMissing) parts.add(s.photoRestoreMetaMissing);
    if (candidate.warning.isNotEmpty) parts.add(candidate.warning);
    return parts.join(' · ');
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );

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
