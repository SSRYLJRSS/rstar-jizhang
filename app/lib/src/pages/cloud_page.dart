// 云目标与 WebDAV 配置页（B4 收敛）：阿里云盘连接/重登态 + WebDAV 表单与
// 证书指纹信任 + 精简照片同步卡 + 云端 v5 `.rstar` 恢复候选。
//
// 统一的自动间隔/保留/密码策略在「自动备份与保留」页；本页只管连接、
// 测试、证书与照片增量同步。网络请求全部在 `cloud/*`（dart:io）。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../backup_network_policy.dart';
import '../cloud/alipan.dart';
import '../cloud/backup_coordinator.dart';
import '../cloud/backup_password_store.dart';
import '../cloud/backup_quick_sync.dart';
import '../cloud/backup_remote_backend.dart' show kBackupRootFolderName;
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/photo_restore_service.dart';
import '../cloud/photo_sync.dart';
import '../cloud/photo_sync_service.dart';
import '../cloud/restore_network_preference.dart';
import '../cloud/webdav_backend.dart';
import '../cloud/webdav_credentials.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../platform/channel.dart';
import '../rstar_restore_flow.dart';
import '../rust/api.dart';
import 'network_control_page.dart';
import 'widgets/backup_confirm_dialogs.dart';
import 'widgets/cloud_account_section.dart';
import 'widgets/photo_sync_card.dart';

/// 云目标页数据快照（生产由 token/网络 + 本地目录组装；测试注入合成数据）。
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
    this.webdavConfigured = false,
    this.webdavUrl = '',
    this.webdavRootFolder = '',
    this.webdavUsername = '',
    this.webdavCertificates = const <WebDavCertificateInfo>[],
    this.webdavFiles = const <CloudFile>[],
    this.webdavError = '',
  });

  /// 阿里云盘是否已连接。
  final bool connected;

  /// 阿里云盘云端备份（时间倒序；未连接 = 空）。
  final List<AlipanFile> files;

  /// 兼容旧字段（策略配置已移至「自动备份与保留」页）。
  final bool auto;

  /// 兼容旧字段。
  final int keep;

  /// 兼容旧字段。
  final List<BackupFileDto> localFiles;

  /// 兼容旧字段。
  final int localLastMs;

  /// 安装包是否内置了可用的阿里云盘应用凭据。
  final bool configured;

  /// 兼容旧字段。
  final String uploadMode;

  /// 兼容旧字段。
  final List<RstarFileInfo> bundles;

  /// 云端列表读取失败原因（空 = 成功）。
  final String cloudListError;

  /// 兼容旧字段。
  final String localError;

  /// 刷新被拒后需要用户重新登录（自动同步已暂停）。
  final bool needsReauth;

  /// 兼容旧字段。
  final bool includeBundle;

  /// 上次云上传错误（空 = 无）。
  final String lastError;

  /// 上次成功上传时间。
  final int lastUploadMs;

  /// 上次成功上传的文件名。
  final String lastUploadName;

  /// 是否已设置备份密码。
  final bool hasPassword;

  /// 兼容旧字段。
  final int latestBundleMs;

  /// WebDAV 是否已配置凭据。
  final bool webdavConfigured;

  /// WebDAV 服务器地址。
  final String webdavUrl;

  /// WebDAV 规范化根目录。
  final String webdavRootFolder;

  /// WebDAV 用户名。
  final String webdavUsername;

  /// 已信任的自签证书指纹。
  final List<WebDavCertificateInfo> webdavCertificates;

  /// WebDAV `v5/` 备份列表。
  final List<CloudFile> webdavFiles;

  /// WebDAV 列表读取错误（空 = 成功）。
  final String webdavError;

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
    webdavConfigured: webdavConfigured,
    webdavUrl: webdavUrl,
    webdavRootFolder: webdavRootFolder,
    webdavUsername: webdavUsername,
    webdavCertificates: webdavCertificates,
    webdavFiles: webdavFiles,
    webdavError: webdavError,
  );
}

/// 云目标快照读取（null = 生产实现；测试注入）。
typedef CloudSnapshotLoader = Future<CloudSnapshot> Function();

/// 云目标与 WebDAV 配置页。
class CloudPage extends StatefulWidget {
  /// 创建云目标页。
  const CloudPage({
    super.key,
    this.loadSnapshot,
    this.photoSync,
    this.photoRestore,
    this.afterRestore,
    this.downloadCloud,
    this.webdavStore,
    this.testWebDav,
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

  /// WebDAV 凭据存储（null = 生产 Keystore 槽；测试注入）。
  final WebDavCredentialStore? webdavStore;

  /// WebDAV 连接测试（null = 生产后端 `ensureV5Folder`；测试注入）。
  final Future<void> Function(WebDavCredentials credentials)? testWebDav;

  @override
  State<CloudPage> createState() => _CloudPageState();
}

class _CloudPageState extends State<CloudPage> {
  CloudSnapshot? _snap;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  String _tab = 'alipan';
  bool _routeArgApplied = false;

  late final PhotoSyncController _photoSync =
      widget.photoSync ?? PhotoSyncService.instance;
  late final PhotoRestoreController _photoRestore =
      widget.photoRestore ?? PhotoRestoreService.instance;

  WebDavCredentialStore get _webdavStore =>
      widget.webdavStore ?? const WebDavCredentialStore();

  final TextEditingController _webdavUrlController = TextEditingController();
  final TextEditingController _webdavRootController = TextEditingController();
  final TextEditingController _webdavUserController = TextEditingController();
  final TextEditingController _webdavPassController = TextEditingController();
  String _webdavPreset = 'custom';
  bool _webdavTesting = false;
  String _webdavTestMessage = '';
  bool _webdavTestOk = false;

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
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_routeArgApplied) return;
    _routeArgApplied = true;
    final args = ModalRoute.of(context)?.settings.arguments;
    if (args is String) {
      if (args == 'webdav') {
        _tab = 'webdav';
      } else if (args == 'alipan' || args == 'photo') {
        _tab = 'alipan';
      }
    }
  }

  @override
  void dispose() {
    _photoSync.status.removeListener(_onSyncStatus);
    NetworkGate.instance.removeListener(_onGateChanged);
    _webdavUrlController.dispose();
    _webdavRootController.dispose();
    _webdavUserController.dispose();
    _webdavPassController.dispose();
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
    // 历史遗留的待交换码一律丢弃：每次连接都走一次全新的授权会话，
    // 避免旧 code 配新 verifier 导致 InvalidCode（授权只有一次机会）。
    await PlatformChannel.takePendingAuthCode();
    if (!mounted) {
      return const CloudSnapshot(
        connected: false,
        files: <AlipanFile>[],
        auto: false,
        keep: 5,
        localFiles: <BackupFileDto>[],
        localLastMs: 0,
      );
    }
    // initState 触发的首载在首个 await 前不可依赖 Localizations context，
    // 让出一次后再读取文案，并把后续失败走既有 userError 映射。
    final s = stringsOf(context);
    final connected = await AlipanClient.connected();
    final needsReauth = await AlipanClient.needsReauth();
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

    var webdavConfigured = false;
    var webdavUrlText = '';
    var webdavRoot = '';
    var webdavUsername = '';
    var webdavCertificates = const <WebDavCertificateInfo>[];
    var webdavFiles = <CloudFile>[];
    var webdavError = '';
    WebDavCredentials? credentials;
    try {
      credentials = await _webdavStore.load();
    } on WebDavException catch (e) {
      webdavError = webdavErrorText(e, s);
    } catch (_) {
      // 凭据槽暂不可用按未配置展示。
    }
    if (credentials != null) {
      webdavConfigured = true;
      webdavUrlText = credentials.serverUrl;
      webdavRoot = credentials.normalizedRootFolder;
      webdavUsername = credentials.username;
      webdavCertificates = credentials.certificates;
      if (NetworkGate.instance.enabled) {
        try {
          webdavFiles = await WebDavBackend.fromCredentials(credentials)
              .listV5BackupFiles();
        } on CloudNotFound {
          webdavFiles = <CloudFile>[];
        } catch (e) {
          webdavError = userError(e, s, fallback: s.backupCloudFailed);
        }
      }
    }
    return CloudSnapshot(
      connected: connected,
      configured: await AlipanClient.configured(),
      files: files,
      auto: false,
      keep: 5,
      uploadMode: kAlipanUploadInstant,
      localFiles: const <BackupFileDto>[],
      localLastMs: 0,
      cloudListError: cloudListError,
      needsReauth: needsReauth,
      lastError: lastError,
      lastUploadMs: lastUploadMs,
      lastUploadName: lastUploadName,
      hasPassword: hasPassword,
      webdavConfigured: webdavConfigured,
      webdavUrl: webdavUrlText,
      webdavRootFolder: webdavRoot,
      webdavUsername: webdavUsername,
      webdavCertificates: webdavCertificates,
      webdavFiles: webdavFiles,
      webdavError: webdavError,
    );
  }

  void _applyWebdavSnapshot(CloudSnapshot snap) {
    _webdavPreset =
        snap.webdavConfigured &&
            normalizeWebDavServerUrlOrEmpty(snap.webdavUrl) ==
                kWebDavNutstoreUrl
        ? 'nutstore'
        : 'custom';
    _webdavUrlController.text = snap.webdavUrl.isNotEmpty
        ? snap.webdavUrl
        : (_webdavPreset == 'nutstore' ? kWebDavNutstoreUrl : '');
    _webdavRootController.text = snap.webdavRootFolder;
    _webdavUserController.text = snap.webdavUsername;
    _webdavPassController.clear();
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
      _applyWebdavSnapshot(snap);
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
      // 状态读取失败不影响云目标页其他区域。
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

  Future<bool> _confirmCellularUpload(RstarStrings s) {
    return showMobileUploadConfirmDialog(
      context: context,
      targetName: s.backupTargetAlipan,
    );
  }

  /// 无已存口令时要求一次性明文风险确认并持久化 ack；口令读取失败不降明文。
  ///
  /// 主按钮先去设置备份密码（启用 AES-256），次按钮了解风险后明文上传并记一次 ack。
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
    final action = await showPlainUploadRiskDialog(context);
    if (!mounted) return false;
    switch (action) {
      case null:
      case PlainUploadDialogAction.cancel:
        return false;
      case PlainUploadDialogAction.acceptPlain:
        await setConfig(key: kCloudPlainUploadAckKey, value: '1');
        return true;
      case PlainUploadDialogAction.goPassword:
        final password = await showDialog<String>(
          context: context,
          builder: (_) => const RestorePasswordDialog(setMode: true),
        );
        if (password == null || !mounted) return false;
        try {
          final ok = await BackupPasswords.store.setPassword(password);
          if (!mounted) return false;
          if (!ok) {
            _toast(s.backupPasswordInvalidHint);
            return false;
          }
          _toast(s.backupPasswordSaved);
          await _reload();
          return mounted;
        } catch (e) {
          if (mounted) {
            _toast(userError(e, s, fallback: s.settingsSaveFailed));
          }
          return false;
        }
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

  // ---- WebDAV 配置 ----

  String _formatFingerprint(String hex) {
    final normalized = normalizeCertFingerprint(hex).toUpperCase();
    final parts = <String>[];
    for (var i = 0; i + 1 < normalized.length; i += 2) {
      parts.add(normalized.substring(i, i + 2));
    }
    return parts.join(':');
  }

  String _formatCertDate(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} UTC';
  }

  void _selectWebdavPreset(String preset) {
    setState(() {
      _webdavPreset = preset;
      if (preset == 'nutstore') {
        _webdavUrlController.text = kWebDavNutstoreUrl;
      }
      if (_webdavRootController.text.trim().isEmpty) {
        _webdavRootController.text = kBackupRootFolderName;
      }
      _webdavTestMessage = '';
      _webdavTestOk = false;
    });
  }

  Future<WebDavCredentials> _buildWebDavCredentials() async {
    final url = _webdavUrlController.text.trim();
    final root = _webdavRootController.text.trim();
    final user = _webdavUserController.text.trim();
    var pass = _webdavPassController.text;
    WebDavCredentials? existing;
    try {
      existing = await _webdavStore.load();
    } catch (_) {
      // 凭据不可读时按新建表单处理。
    }
    if (pass.isEmpty && existing != null) pass = existing.appPassword;
    final snap = _snap;
    final certs =
        existing?.certificates ??
        snap?.webdavCertificates ??
        const <WebDavCertificateInfo>[];
    return WebDavCredentials(
      serverUrl: url,
      username: user,
      appPassword: pass,
      rootFolder: root.isEmpty ? kBackupRootFolderName : root,
      presetId: _webdavPreset,
      certificates: certs,
    );
  }

  Future<void> _probeWebDav(WebDavCredentials credentials) async {
    final injected = widget.testWebDav;
    if (injected != null) {
      await injected(credentials);
      return;
    }
    await WebDavBackend.fromCredentials(credentials).ensureV5Folder();
  }

  Future<WebDavCredentials?> _confirmWebDavCertificate(
    WebDavCredentials credentials,
    WebDavCertificateInfo candidate, {
    required bool rotated,
  }) async {
    final s = stringsOf(context);
    final oldPins = credentials.certificates
        .where((pin) => pin.sameHostPort(candidate))
        .toList(growable: false);
    final isRotated = rotated || oldPins.isNotEmpty;
    final oldFingerprint = oldPins.isEmpty
        ? '—'
        : _formatFingerprint(oldPins.first.sha256);
    final newFingerprint = _formatFingerprint(candidate.sha256);
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final neutral = theme.colorScheme.onSurfaceVariant;
        return AlertDialog(
          key: ValueKey<String>(
            isRotated
                ? 'webdav-cert-rotate-dialog'
                : 'webdav-cert-first-dialog',
          ),
          title: Text(
            isRotated ? s.webdavCertRotateTitle : s.webdavCertFirstTitle,
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  isRotated
                      ? s.webdavCertRotateBody(candidate.hostPort)
                      : s.webdavCertFirstBody(
                          candidate.hostPort,
                          _formatCertDate(candidate.endValidityMs),
                          newFingerprint,
                        ),
                  style: theme.textTheme.bodyMedium,
                ),
                if (isRotated) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(
                    '${s.webdavCertOldFp}：$oldFingerprint',
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  const SizedBox(height: Tokens.s4),
                  Text(
                    '${s.webdavCertNewFp}：$newFingerprint',
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ],
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: ValueKey<String>(
                isRotated
                    ? 'webdav-cert-rotate-cancel'
                    : 'webdav-cert-first-cancel',
              ),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(isRotated ? s.webdavCertCancelRecommended : s.cancel),
            ),
            FilledButton(
              key: ValueKey<String>(
                isRotated
                    ? 'webdav-cert-rotate-trust'
                    : 'webdav-cert-first-trust',
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.webdavCertTrustAction),
            ),
          ],
        );
      },
    );
    if (ok != true) return null;
    return credentials.withCertificatePin(candidate);
  }

  Future<void> _testWebDav() async {
    final s = stringsOf(context);
    if (_busy || _webdavTesting) return;
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    final WebDavCredentials credentials;
    try {
      credentials = await _buildWebDavCredentials();
      credentials.validate();
    } catch (e) {
      _toast(
        e is WebDavException
            ? webdavErrorText(e, s)
            : userError(e, s, fallback: s.settingsSaveFailed),
      );
      return;
    }
    setState(() {
      _webdavTesting = true;
      _webdavTestMessage = '';
      _webdavTestOk = false;
    });
    try {
      await _probeWebDav(credentials);
      if (!mounted) return;
      setState(() {
        _webdavTestMessage = s.webdavTestOk;
        _webdavTestOk = true;
      });
      _toast(s.webdavTestOk);
    } on WebDavException catch (e) {
      final candidate = e.certificate;
      if (candidate != null &&
          (e.code == kWebDavErrCertUntrusted ||
              e.code == kWebDavErrCertRotated)) {
        if (!mounted) return;
        final confirmed = await _confirmWebDavCertificate(
          credentials,
          candidate,
          rotated: e.code == kWebDavErrCertRotated,
        );
        if (confirmed == null || !mounted) return;
        final saved = await _webdavStore.save(confirmed);
        if (!mounted) return;
        if (!saved) {
          _toast(s.webdavErrorCredentialSaveFailed);
          return;
        }
        if (!mounted) return;
        try {
          await _probeWebDav(confirmed);
          if (!mounted) return;
          setState(() {
            _webdavTestMessage = s.webdavTestOk;
            _webdavTestOk = true;
          });
          _toast(s.webdavTestOk);
        } catch (retryError) {
          if (mounted) {
            _toast(
              retryError is WebDavException
                  ? webdavErrorText(retryError, s)
                  : userError(retryError, s, fallback: s.backupCloudFailed),
            );
          }
        }
      } else if (mounted) {
        _toast(webdavErrorText(e, s));
      }
    } catch (e) {
      if (mounted) {
        _toast(userError(e, s, fallback: s.backupCloudFailed));
      }
    } finally {
      if (mounted) setState(() => _webdavTesting = false);
    }
  }

  Future<void> _saveWebDav() async {
    final s = stringsOf(context);
    if (_busy || _webdavTesting) return;
    setState(() => _busy = true);
    try {
      final credentials = await _buildWebDavCredentials();
      final ok = await _webdavStore.save(credentials);
      if (!mounted) return;
      if (!ok) {
        _toast(s.webdavErrorCredentialSaveFailed);
        return;
      }
      _toast(s.webdavSaved);
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast(
        e is WebDavException
            ? webdavErrorText(e, s)
            : userError(e, s, fallback: s.settingsSaveFailed),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showWebdavCertificates(CloudSnapshot snap) async {
    final s = stringsOf(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey<String>('webdav-cert-list-dialog'),
        title: Text(s.webdavCertTile),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (snap.webdavCertificates.isEmpty)
                Text(s.webdavCertNone)
              else
                for (final cert in snap.webdavCertificates) ...<Widget>[
                  Text(
                    cert.hostPort,
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  SelectableText(_formatFingerprint(cert.sha256)),
                  Text(
                    _formatCertDate(cert.endValidityMs),
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s12),
                ],
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  // ---- 照片同步 ----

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
    try {
      await _photoSync.markExplained();
    } catch (e) {
      if (mounted) {
        _toast(userError(e, s, fallback: s.settingsSaveFailed));
      }
      return false;
    }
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

  // ---- 云端 v5 `.rstar` 恢复 ----

  /// 云端 `.rstar` 候选：下载到恢复临时根 → 共享 `.rstar` 恢复管线；副本 `finally` 删除。
  ///
  /// 绝不交给 `.db` 配对恢复解析；失败/取消清理临时副本。
  Future<void> _restoreRstar(CloudRestoreCandidate candidate) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    if (_busy) return;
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
          await _recordRestoredV5QuickSync(candidate: candidate);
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

  /// 恢复云端 v5 快照成功后回写快速同步游标：按远端可读 meta 构造快照
  /// ID（meta 缺失不带 SHA）与恢复后当前写库序号，与快速同步重建的远端
  /// 快照 ID 对齐，避免下次检查把同一快照再次判为冲突。
  Future<void> _recordRestoredV5QuickSync({
    required CloudRestoreCandidate candidate,
  }) async {
    try {
      final remote = await BackupCoordinator.instance.remoteReadableSnapshot(
        targetId: kBackupSyncTargetAlipan,
        name: candidate.ledger.name,
        etag: candidate.ledger.etag,
      );
      await BackupCoordinator.instance.recordRestoredRemote(
        targetId: kBackupSyncTargetAlipan,
        remote: remote,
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

  // ---- 视图 ----

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snap = _snap;
    if (_loading && snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.cloudTargetsTitle)),
        body: ResponsiveBody(
          child: const Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.cloudTargetsTitle)),
        body: ResponsiveBody(child: _errorBody(s, _error ?? s.loadFailed)),
      );
    }
    final networkEnabled = NetworkGate.instance.enabled;
    final rstarCandidates = _restoreCandidates
        .where((c) => c.isRstar)
        .toList(growable: false);
    return Scaffold(
      appBar: AppBar(title: Text(s.cloudTargetsTitle)),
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
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s8,
              children: <Widget>[
                ChoiceChip(
                  key: const ValueKey<String>('cloud-tab-webdav'),
                  label: Text(s.quickSyncTargetWebdav),
                  selected: _tab == 'webdav',
                  onSelected: (_) => setState(() => _tab = 'webdav'),
                ),
                ChoiceChip(
                  key: const ValueKey<String>('cloud-tab-alipan'),
                  label: Text(s.backupTargetAlipan),
                  selected: _tab == 'alipan',
                  onSelected: (_) => setState(() => _tab = 'alipan'),
                ),
              ],
            ),
            const SizedBox(height: Tokens.s4),
            if (_tab == 'webdav')
              _buildWebdavSection(s, snap, theme, networkEnabled)
            else
              _buildAlipanSection(s, snap, theme, networkEnabled),
            if (snap.connected && !snap.needsReauth) ...<Widget>[
              SectionHeader(s.cloudPhotoSectionTitle),
              PhotoSyncCard(
                status: _syncStatus,
                actionsEnabled: !_busy && !_restoring && networkEnabled,
                onToggle: _togglePhotoSync,
                onSyncNow: _syncPhotosNow,
              ),
            ],
            if (snap.connected &&
                !snap.needsReauth &&
                (rstarCandidates.isNotEmpty ||
                    _restoreLoading ||
                    _restoreError.isNotEmpty)) ...<Widget>[
              SectionHeader(s.photoRestoreTitle),
              if (_restoreError.isNotEmpty)
                _errorCard(s, _restoreError, retry: _loadRestoreCandidates)
              else if (_restoreLoading)
                AppCard(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: Row(
                    children: <Widget>[
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: Tokens.s12),
                      Expanded(child: Text(s.cloudReading)),
                    ],
                  ),
                )
              else
                AppCard(
                  padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                  child: Column(
                    children: <Widget>[
                      for (
                        var i = 0;
                        i < rstarCandidates.length;
                        i++
                      ) ...<Widget>[
                        if (i > 0) _divider(context),
                        GroupedListTile(
                          key: ValueKey<String>(
                            'photo-restore-${rstarCandidates[i].ledger.fileId}',
                          ),
                          icon: Icons.restore,
                          iconColor: theme.colorScheme.onSurfaceVariant,
                          title: rstarCandidates[i].ledger.name,
                          subtitle: _restoreCandidateSubtitle(
                            s,
                            rstarCandidates[i],
                          ),
                          trailing: Text(
                            s.backupRestore,
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: theme.colorScheme.primary,
                            ),
                          ),
                          onTap: _busy || _restoring || !networkEnabled
                              ? null
                              : () => _restoreRstar(rstarCandidates[i]),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
            if (_restoring)
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    LinearProgressIndicator(
                      value: _restoreProgress == null
                          ? null
                          : _restoreProgress!.phase == 'commit'
                          ? null
                          : (_restoreProgress!.total > 0
                                ? _restoreProgress!.done /
                                      _restoreProgress!.total
                                : null),
                    ),
                    const SizedBox(height: Tokens.s8),
                    Text(
                      _restoreProgress == null
                          ? s.cloudReading
                          : '$_restoringName · ${s.photoSyncProgress(_restoreProgress!.done, _restoreProgress!.total, _sizeText(_restoreProgress!.bytesDone))}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            if (_busy && !_restoring)
              const Padding(
                padding: EdgeInsets.all(Tokens.s24),
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      ),
    );
  }

  String _restoreCandidateSubtitle(
    RstarStrings s,
    CloudRestoreCandidate candidate,
  ) {
    final kind = candidate.kind == CloudRestoreKind.v5Rstar
        ? s.cloudRestoreKindV5Rstar
        : s.cloudRestoreKindLegacyRstar;
    final parts = <String>[
      kind,
      if (candidate.totalBytes > 0) _sizeText(candidate.totalBytes),
      if (candidate.detailCount > 0) s.backupDetailCount(candidate.detailCount),
      if (candidate.metaMissing) s.cloudRecordNoMeta,
    ];
    return parts.join(' · ');
  }

  Widget _buildAlipanSection(
    RstarStrings s,
    CloudSnapshot snap,
    ThemeData theme,
    bool networkEnabled,
  ) {
    final neutral = theme.colorScheme.onSurfaceVariant;
    if (snap.needsReauth) {
      return AppCard(
        key: const ValueKey<String>('cloud-reauth-card'),
        padding: const EdgeInsets.all(Tokens.s16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  Icons.error_outline,
                  size: Tokens.iconMd,
                  color: theme.colorScheme.error,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Text(
                    s.cloudReauthCardTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Tokens.s8),
            Text(
              s.cloudReauthCardBody,
              style: theme.textTheme.bodySmall?.copyWith(color: neutral),
            ),
            const SizedBox(height: Tokens.s16),
            FilledButton(
              key: const ValueKey<String>('cloud-reauth-reconnect'),
              onPressed: _busy || !networkEnabled ? null : _connect,
              child: Text(s.cloudReauthReconnect),
            ),
            const SizedBox(height: Tokens.s8),
            TextButton(
              key: const ValueKey<String>('cloud-reauth-logout'),
              onPressed: _busy ? null : _logout,
              child: Text(s.cloudLogout),
            ),
          ],
        ),
      );
    }
    if (!snap.connected) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          CloudAccountCard(
            connected: false,
            configured: snap.configured,
            needsReauth: false,
            busy: _busy,
            enabled: networkEnabled,
            onConnect: _connect,
          ),
        ],
      );
    }
    final latestLine = snap.lastUploadMs > 0
        ? '${s.cloudLatestTitle}：${localMmddHhmm(snap.lastUploadMs)}'
              '${snap.lastUploadName.isEmpty ? '' : ' · ${snap.lastUploadName}'}'
        : s.backupCloudEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppCard(
          key: const ValueKey<String>('alipan-connected-card'),
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    s.cloudConnectedTitle,
                    style: theme.textTheme.titleMedium,
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer,
                      borderRadius: Tokens.br8,
                    ),
                    child: Text(
                      s.cloudKeystoreProtected,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.cloudV5Dir(kBackupRootFolderName),
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                latestLine,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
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
                key: const ValueKey<String>('alipan-upload-now'),
                onPressed: _busy || !networkEnabled ? null : _uploadLatest,
                child: Text(s.cloudUploadNow),
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.cloudUploadLatestHint,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s8),
        CloudLogoutTile(busy: _busy, onLogout: _logout),
      ],
    );
  }

  Widget _buildWebdavSection(
    RstarStrings s,
    CloudSnapshot snap,
    ThemeData theme,
    bool networkEnabled,
  ) {
    final neutral = theme.colorScheme.onSurfaceVariant;
    final certText = snap.webdavCertificates.isEmpty
        ? s.webdavCertNone
        : s.webdavCertTrusted(
            snap.webdavCertificates
                .map((cert) => cert.hostPort)
                .toSet()
                .join(', '),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          children: <Widget>[
            ChoiceChip(
              key: const ValueKey<String>('webdav-preset-nutstore'),
              label: Text(s.webdavPresetNutstore),
              selected: _webdavPreset == 'nutstore',
              onSelected: _busy ? null : (_) => _selectWebdavPreset('nutstore'),
            ),
            ChoiceChip(
              key: const ValueKey<String>('webdav-preset-custom'),
              label: Text(s.webdavPresetCustom),
              selected: _webdavPreset == 'custom',
              onSelected: _busy ? null : (_) => _selectWebdavPreset('custom'),
            ),
          ],
        ),
        const SizedBox(height: Tokens.s8),
        AppCard(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                key: const ValueKey<String>('webdav-url-field'),
                controller: _webdavUrlController,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: s.webdavServerUrlLabel,
                  hintText: s.webdavServerUrlHint,
                ),
                onChanged: (value) {
                  final preset =
                      normalizeWebDavServerUrlOrEmpty(value) ==
                          kWebDavNutstoreUrl
                      ? 'nutstore'
                      : 'custom';
                  if (preset != _webdavPreset) {
                    setState(() => _webdavPreset = preset);
                  }
                },
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('webdav-root-field'),
                controller: _webdavRootController,
                decoration: InputDecoration(
                  labelText: s.webdavRootFolderLabel,
                  hintText: kBackupRootFolderName,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('webdav-username-field'),
                controller: _webdavUserController,
                autocorrect: false,
                decoration: InputDecoration(labelText: s.webdavUsernameLabel),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('webdav-password-field'),
                controller: _webdavPassController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: s.webdavAppPasswordLabel,
                ),
              ),
              if (_webdavPreset == 'nutstore' || snap.webdavConfigured)
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s8),
                  child: Text(
                    _webdavPreset == 'nutstore'
                        ? s.webdavNutstoreTip
                        : snap.webdavError.isNotEmpty
                        ? snap.webdavError
                        : s.webdavNutstoreTip,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color:
                          snap.webdavError.isNotEmpty &&
                              _webdavPreset != 'nutstore'
                          ? theme.colorScheme.error
                          : neutral,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s8),
        AppCard(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
          child: GroupedListTile(
            key: const ValueKey<String>('webdav-cert-tile'),
            icon: Icons.verified_user_outlined,
            iconColor: neutral,
            title: s.webdavCertTile,
            subtitle: certText,
            showChevron: true,
            onTap: () => _showWebdavCertificates(snap),
          ),
        ),
        if (_webdavTestMessage.isNotEmpty) ...<Widget>[
          const SizedBox(height: Tokens.s8),
          AppCard(
            key: const ValueKey<String>('webdav-test-result'),
            padding: const EdgeInsets.all(Tokens.s12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  _webdavTestOk
                      ? Icons.check_circle_outline
                      : Icons.error_outline,
                  size: Tokens.iconMd,
                  color: _webdavTestOk
                      ? theme.colorScheme.primary
                      : theme.colorScheme.error,
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Text(
                    _webdavTestMessage,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: Tokens.s12),
        Wrap(
          spacing: Tokens.s12,
          runSpacing: Tokens.s8,
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('webdav-test'),
              onPressed: _busy || _webdavTesting || !networkEnabled
                  ? null
                  : _testWebDav,
              child: Text(
                _webdavTesting ? s.cloudReading : s.webdavTestConnection,
              ),
            ),
            FilledButton(
              key: const ValueKey<String>('webdav-save'),
              onPressed: _busy || _webdavTesting ? null : _saveWebDav,
              child: Text(s.webdavSaveEnable),
            ),
          ],
        ),
        if (_busy)
          const Padding(
            padding: EdgeInsets.all(Tokens.s16),
            child: Center(child: CircularProgressIndicator()),
          ),
      ],
    );
  }

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );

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
  Widget _errorCard(RstarStrings s, String message, {VoidCallback? retry}) {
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
            onPressed: retry ?? _reload,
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
