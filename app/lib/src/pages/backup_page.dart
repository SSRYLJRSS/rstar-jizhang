// 备份与同步主页（B4 收敛）：总览 + 三目标入口 + 照片同步简报 +
// 统一策略入口 + 最近备份统一列表（恢复/另存/锁定/删除 + 全部历史筛选）。
//
// 本地备份/恢复/删除走 bridge（Rust），云文件走 `cloud/alipan.dart` /
// `cloud/webdav_backend.dart`；统一策略在 `BackupAutoSettingsPage`，
// 云目标连接与 WebDAV 配置在 `CloudPage`。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../backup_settings.dart';
import '../cloud/alipan.dart';
import '../cloud/backup_coordinator.dart';
import '../cloud/backup_file_sniffer.dart';
import '../cloud/backup_password_store.dart';
import '../cloud/backup_quick_sync.dart';
import '../cloud/backup_records.dart';
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/photo_restore_service.dart';
import '../cloud/photo_sync.dart' show CloudFile, CloudNotFound;
import '../cloud/photo_sync_service.dart';
import '../cloud/recovery_coordinator.dart';
import '../cloud/restore_network_preference.dart';
import '../cloud/retention_engine.dart';
import '../cloud/webdav_backend.dart';
import '../cloud/webdav_credentials.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../migration_preview_dialog.dart';
import '../network_gate.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rstar_restore_flow.dart';
import '../rust/api.dart';
import 'network_control_page.dart';

export '../rstar_restore_flow.dart' show rstarPreviewRulesLine;

String _restoreErrorText(Object e, RstarStrings s) => userError(e, s);

/// 备份页本地快照（生产由本地目录 + 配置组装；测试注入合成数据）。
class BackupSnapshot {
  /// 创建快照。
  const BackupSnapshot({
    required this.dir,
    required this.files,
    required this.auto,
    required this.intervalHours,
    required this.keep,
    required this.lastMs,
    this.lastError = '',
    this.bundles = const <RstarFileInfo>[],
    this.hasPassword = false,
    this.passwordError = '',
    this.wifiOnly = true,
    this.quickSync = false,
    this.retentionMode = BackupRetentionMode.count,
    this.retentionDays = kBackupRetentionDefaultDays,
    this.deviceName = '',
    this.installId = '',
    this.lockedBases = const <String>{},
  });

  /// 当前备份目录。
  final String dir;

  /// 本地 `.db` 备份记录（时间倒序）。
  final List<BackupFileDto> files;

  /// 是否开启自动备份。
  final bool auto;

  /// 自动备份间隔（小时）。
  final int intervalHours;

  /// 保留份数。
  final int keep;

  /// 上次备份时间（毫秒 UTC；0 = 从未备份）。
  final int lastMs;

  /// 上次自动备份失败原因（空 = 无失败记录）。
  final String lastError;

  /// 本地 `.rstar` 备份（只读文件元数据）。
  final List<RstarFileInfo> bundles;

  /// 是否已设置备份密码（Android Keystore 加密保存）。
  final bool hasPassword;

  /// 密码子系统错误（空 = 可用）。
  final String passwordError;

  /// 是否仅 Wi-Fi 时云备份。
  final bool wifiOnly;

  /// 是否开启快速同步。
  final bool quickSync;

  /// 保留模式。
  final BackupRetentionMode retentionMode;

  /// 按天数保留天数。
  final int retentionDays;

  /// 本机名称（空 = 未知）。
  final String deviceName;

  /// 安装短 ID（4 位 hex）。
  final String installId;

  /// 本地已锁定备份基名集合。
  final Set<String> lockedBases;

  /// 复制并覆盖可变字段（乐观更新用）。
  BackupSnapshot copyWith({
    bool? auto,
    bool? hasPassword,
    String? passwordError,
  }) => BackupSnapshot(
    dir: dir,
    files: files,
    auto: auto ?? this.auto,
    intervalHours: intervalHours,
    keep: keep,
    lastMs: lastMs,
    lastError: lastError,
    bundles: bundles,
    hasPassword: hasPassword ?? this.hasPassword,
    passwordError: passwordError ?? this.passwordError,
    wifiOnly: wifiOnly,
    quickSync: quickSync,
    retentionMode: retentionMode,
    retentionDays: retentionDays,
    deviceName: deviceName,
    installId: installId,
    lockedBases: lockedBases,
  );
}

/// 本地快照读取（null = bridge + 本地配置；测试注入）。
typedef BackupSnapshotLoader = Future<BackupSnapshot> Function();

/// 云端摘要（主页只展示三目标状态与统一记录；完整配置在云目标页）。
class CloudSummary {
  /// 创建。
  const CloudSummary({
    this.configured = true,
    this.connected = false,
    this.needsReauth = false,
    this.files = const <AlipanFile>[],
    this.latestMs = 0,
    this.latestName = '',
    this.lastError = '',
    this.error = '',
    this.alipanLockedBases = const <String>{},
    this.webdavConfigured = false,
    this.webdavFiles = const <CloudFile>[],
    this.webdavRootFolder = '',
    this.webdavLatestMs = 0,
    this.webdavLatestName = '',
    this.webdavError = '',
    this.webdavLockedBases = const <String>{},
  });

  /// 安装包是否内置阿里云盘应用凭据。
  final bool configured;

  /// 阿里云盘是否已连接。
  final bool connected;

  /// 阿里云盘登录是否失效。
  final bool needsReauth;

  /// 阿里云盘备份（时间倒序；读取失败 = 空）。
  final List<AlipanFile> files;

  /// 阿里云盘最新一条的本地时间（毫秒；0 = 未知/无）。
  final int latestMs;

  /// 阿里云盘最新一条文件名（空 = 无）。
  final String latestName;

  /// 阿里云盘上次上传错误（`alipan_last_error`）。
  final String lastError;

  /// 本次阿里云盘列表读取错误（空 = 成功）。
  final String error;

  /// 阿里云盘 `v5/meta` 已锁定备份基名集合。
  final Set<String> alipanLockedBases;

  /// WebDAV 是否已配置凭据。
  final bool webdavConfigured;

  /// WebDAV `v5/` 备份（时间倒序）。
  final List<CloudFile> webdavFiles;

  /// WebDAV 规范化根目录。
  final String webdavRootFolder;

  /// WebDAV 最新备份时间（毫秒；0 = 无）。
  final int webdavLatestMs;

  /// WebDAV 最新备份文件名。
  final String webdavLatestName;

  /// WebDAV 列表读取错误（空 = 成功）。
  final String webdavError;

  /// WebDAV `v5/meta` 已锁定备份基名集合。
  final Set<String> webdavLockedBases;
}

/// 云摘要读取（null = 生产实现；测试注入）。
typedef CloudSummaryLoader = Future<CloudSummary> Function();

/// 立即备份（由页面传入密码；null = 明文包）。
typedef BackupCreator = Future<void> Function({String? password});

/// 从文件恢复时按扩展名区分的备份类型。
enum PickedBackupKind {
  /// `.rstar` 备份包（可能加密）。
  rstar,

  /// 旧版 `.db` 账本备份。
  db,

  /// 扩展名无法识别。
  unknown,
}

/// 按路径扩展名判断备份类型（大小写不敏感）。
///
/// 原生选文件会把 SAF 内容复制到 cache 并保留显示名扩展名；这里只认
/// `.rstar`/`.db`，其余仍按不可识别处理。
PickedBackupKind pickedBackupKind(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.rstar')) return PickedBackupKind.rstar;
  if (lower.endsWith('.db')) return PickedBackupKind.db;
  return PickedBackupKind.unknown;
}

/// SAF 另存结果（区分成功 / 用户取消 / 平台失败，避免取消误报失败）。
enum BackupSaveResult {
  /// 已成功写入用户所选位置。
  saved,

  /// 用户取消选择。
  cancelled,

  /// 平台写入异常或通道不可用。
  failed,
}

/// 删除备份/恢复过程中产生的临时副本（取消、失败、完成后均调用）。
@visibleForTesting
Future<void> cleanupTempBackupFile(String? path) => cleanupTempFile(path);

/// 区分取消/失败/成功调用 SAF `saveFileAs`。
Future<BackupSaveResult> saveBackupFileAs(String srcPath, String name) async {
  final result = await PlatformChannel.saveFileAsResult(srcPath, name);
  return switch (result) {
    SaveFileAsResult.saved => BackupSaveResult.saved,
    SaveFileAsResult.cancelled => BackupSaveResult.cancelled,
    SaveFileAsResult.failed => BackupSaveResult.failed,
  };
}

/// 网页标题文案。
String backupSyncPageTitle(RstarStrings s) => s.backupSyncTitle;

/// 数据备份与恢复页。
class BackupPage extends StatefulWidget {
  /// 创建备份页。
  const BackupPage({
    super.key,
    this.loadSnapshot,
    this.loadCloud,
    this.createBackup,
    this.passwordStore,
    this.pickFile,
    this.downloadCloud,
    this.saveFileAs,
    this.photoSync,
    this.webdavStore,
    this.downloadWebdav,
  });

  /// 本地快照读取（null = 生产实现）。
  final BackupSnapshotLoader? loadSnapshot;

  /// 云端摘要读取（null = 生产实现）。
  final CloudSummaryLoader? loadCloud;

  /// 立即备份（null = `BackupService.createRstarNow`）。
  final BackupCreator? createBackup;

  /// 备份密码门面（null = `BackupPasswords.store`；测试注入）。
  final BackupPasswordStore? passwordStore;

  /// 文件选择（null = `PlatformChannel.pickFile`；测试注入）。
  final Future<PickedFile> Function()? pickFile;

  /// 阿里云盘文件下载（null = `AlipanClient.download`；测试注入）。
  final Future<void> Function(
    String fileId,
    String destPath, {
    int? expectedSize,
  })?
  downloadCloud;

  /// 另存备份文件（null = 平台 SAF 通道；测试注入验证取消/失败/成功反馈）。
  final Future<BackupSaveResult> Function(String srcPath, String name)?
  saveFileAs;

  /// 照片同步控制器（null = 生产单例；测试注入）。
  final PhotoSyncController? photoSync;

  /// WebDAV 凭据存储（null = 生产 Keystore 槽；测试注入）。
  final WebDavCredentialStore? webdavStore;

  /// WebDAV 文件下载（null = 生产后端；测试注入）。
  final Future<void> Function(BackupRecord record, String destPath)?
  downloadWebdav;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

/// 恢复提交结果：`ok=false` 表示未提交；`noticeKey` 为 Q1-C 可空提示键。
typedef _RestoreCommitResult = ({bool ok, String? noticeKey});

const _RestoreCommitResult _restoreNotCommitted = (ok: false, noticeKey: null);

class _BackupPageState extends State<BackupPage> {
  BackupSnapshot? _snap;
  CloudSummary? _cloud;
  bool _loading = true;
  bool _cloudLoading = true;
  bool _busy = false;
  String? _error;
  String? _cloudError;
  bool _showAllHistory = false;
  String _filter = 'all';
  bool _hasCloudEmptied = false;

  late final PhotoSyncController _photoSync =
      widget.photoSync ?? PhotoSyncService.instance;
  PhotoSyncStatus _syncStatus = const PhotoSyncStatus();

  BackupPasswordStore get _passwords =>
      widget.passwordStore ?? BackupPasswords.store;

  WebDavCredentialStore get _webdavStore =>
      widget.webdavStore ?? const WebDavCredentialStore();

  @override
  void initState() {
    super.initState();
    _syncStatus = _photoSync.status.value;
    _photoSync.status.addListener(_onSyncStatus);
    BackupCoordinator.instance.quickSyncState.addListener(_onQuickSyncState);
    _hasCloudEmptied = _cloudEmptiedNow();
    NetworkGate.instance.addListener(_onGateChanged);
    _reload();
    unawaited(_loadCloud());
    unawaited(_refreshPhotoSync());
  }

  @override
  void dispose() {
    _photoSync.status.removeListener(_onSyncStatus);
    BackupCoordinator.instance.quickSyncState.removeListener(_onQuickSyncState);
    NetworkGate.instance.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onSyncStatus() {
    if (!mounted) return;
    setState(() => _syncStatus = _photoSync.status.value);
  }

  bool _cloudEmptiedNow() =>
      BackupCoordinator.instance.quickSyncState.value?.hasCloudEmptied ?? false;

  void _onQuickSyncState() {
    if (!mounted) return;
    final empty = _cloudEmptiedNow();
    if (empty != _hasCloudEmptied) {
      setState(() => _hasCloudEmptied = empty);
    }
  }

  void _onGateChanged() {
    // 总开关翻转只刷新 banner/禁用态，不触发任何自动网络动作。
    if (mounted) setState(() {});
  }

  Future<void> _refreshPhotoSync() async {
    try {
      await _photoSync.refresh();
      if (mounted) setState(() => _syncStatus = _photoSync.status.value);
    } catch (_) {
      // 照片同步状态读取失败不影响备份主页其他区域。
    }
  }

  Future<BackupSnapshot> _loadFromBridge() async {
    final dir = await BackupService.backupDir();
    final list = await listBackups(dir: dir);
    final bundles = await BackupService.listRstarFiles(dir);
    final settings = await BackupSettingsStore.load();
    var last = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
    // 恢复旧快照会带回旧的 last_ms（甚至为空）→ 回落到最新备份的创建时间
    if (last == 0 && list.isNotEmpty) last = list.first.createdMs;
    var lastError = await getConfig(key: kBackupLastErrorKey);
    // 旧版本启动竞态会留下「数据库未打开」脏值：不展示并清掉（下次不再出现）
    if (isTransientBackupError(lastError)) {
      lastError = '';
      try {
        await setConfig(key: kBackupLastErrorKey, value: '');
      } catch (_) {
        // 清理失败不影响页面
      }
    }
    var hasPassword = false;
    var passwordError = '';
    try {
      final status = await _passwords.status();
      hasPassword = status.has;
      passwordError = status.error;
    } catch (_) {
      // 密码状态读取失败按未设置展示；自动备份侧仍会拒绝降级明文。
    }
    final lockedBases = await _readLocalLockedBases(dir);
    BackupIdentity? identity;
    try {
      identity = await resolveBackupIdentity();
    } catch (_) {
      // 设备身份读取失败不阻塞主页，摘要省略设备名。
    }
    return BackupSnapshot(
      dir: dir,
      files: list,
      auto: settings.autoBackup,
      intervalHours: settings.autoBackupIntervalHours,
      keep: settings.retentionCount,
      lastMs: last,
      lastError: lastError,
      bundles: bundles,
      hasPassword: hasPassword,
      passwordError: passwordError,
      wifiOnly: settings.wifiOnly,
      quickSync: settings.quickSync,
      retentionMode: settings.retentionMode,
      retentionDays: settings.retentionDays,
      deviceName: identity?.deviceName ?? '',
      installId: identity?.installId ?? '',
      lockedBases: lockedBases,
    );
  }

  Future<Set<String>> _readLocalLockedBases(String dir) async {
    final out = <String>{};
    try {
      final metaDir = Directory(
        '$dir${Platform.pathSeparator}$kRetentionMetaFolderName',
      );
      if (await metaDir.exists()) {
        await for (final item in metaDir.list(followLinks: false)) {
          if (item is! File) continue;
          final name = item.uri.pathSegments.last;
          if (name.endsWith(kRetentionLockSuffix)) {
            out.add(
              name.substring(0, name.length - kRetentionLockSuffix.length),
            );
          }
        }
      }
    } catch (_) {
      // 锁定 sidecar 读取失败按未锁定展示，不阻塞列表。
    }
    return out;
  }

  Future<CloudSummary> _loadCloudFromBridge() async {
    final configured = await AlipanClient.configured();
    if (!mounted) return const CloudSummary();
    // initState 触发的首载在首个 await 前不可依赖 Localizations context，
    // 让出一次后再读取文案，并把后续失败走既有 userError 映射。
    final s = stringsOf(context);
    final connected = await AlipanClient.connected();
    final needsReauth = await AlipanClient.needsReauth();
    final lastError = await getConfig(key: kAlipanLastErrorKey);
    var files = <AlipanFile>[];
    var error = '';
    var alipanLockedBases = <String>{};
    // 总开关关闭：跳过自动 listFiles（零请求）；本地备份/恢复不受影响。
    if (connected && NetworkGate.instance.enabled) {
      try {
        files = await AlipanClient.listAllBackupFiles();
      } catch (e) {
        error = userError(e, s, fallback: s.backupCloudFailed);
      }
      try {
        final meta = await AlipanClient.listV5MetaFiles();
        alipanLockedBases = <String>{
          for (final f in meta)
            if (f.name.endsWith(kRetentionLockSuffix))
              f.name.substring(0, f.name.length - kRetentionLockSuffix.length),
        };
      } catch (_) {
        // 锁定 sidecar 读取失败按未锁定展示，不影响列表。
      }
    }
    var latestMs = 0;
    var latestName = '';
    for (final file in files) {
      final ms =
          parseBackupNameMs(file.name) ?? parseCloudCreatedMs(file.createdAt);
      if (ms > latestMs) {
        latestMs = ms;
        latestName = file.name;
      }
    }

    var webdavConfigured = false;
    var webdavRootFolder = '';
    var webdavFiles = <CloudFile>[];
    var webdavError = '';
    var webdavLockedBases = <String>{};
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
      webdavRootFolder = credentials.normalizedRootFolder;
      if (NetworkGate.instance.enabled) {
        try {
          final backend = WebDavBackend.fromCredentials(credentials);
          webdavFiles = await backend.listV5BackupFiles();
          final meta = await backend.listV5MetaFiles();
          webdavLockedBases = <String>{
            for (final f in meta)
              if (f.name.endsWith(kRetentionLockSuffix))
                f.name.substring(
                  0,
                  f.name.length - kRetentionLockSuffix.length,
                ),
          };
        } on CloudNotFound {
          webdavFiles = <CloudFile>[];
        } catch (e) {
          webdavError = userError(e, s, fallback: s.backupCloudFailed);
        }
      }
    }
    var webdavLatestMs = 0;
    var webdavLatestName = '';
    for (final file in webdavFiles) {
      final ms =
          parseBackupNameMs(file.name) ?? parseCloudCreatedMs(file.createdAt);
      if (ms > webdavLatestMs) {
        webdavLatestMs = ms;
        webdavLatestName = file.name;
      }
    }
    return CloudSummary(
      configured: configured,
      connected: connected,
      needsReauth: needsReauth,
      files: files,
      latestMs: latestMs,
      latestName: latestName,
      lastError: lastError,
      error: error,
      alipanLockedBases: alipanLockedBases,
      webdavConfigured: webdavConfigured,
      webdavFiles: webdavFiles,
      webdavRootFolder: webdavRootFolder,
      webdavLatestMs: webdavLatestMs,
      webdavLatestName: webdavLatestName,
      webdavError: webdavError,
      webdavLockedBases: webdavLockedBases,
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
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = userError(e, stringsOf(context));
        _loading = false;
      });
    }
  }

  /// 云端摘要独立加载：失败/超时只影响云目标入口与云端记录。
  Future<void> _loadCloud() async {
    if (mounted) setState(() => _cloudLoading = true);
    try {
      final cloud = await (widget.loadCloud ?? _loadCloudFromBridge)().timeout(
        const Duration(seconds: 8),
      );
      if (!mounted) return;
      setState(() {
        _cloud = cloud;
        _cloudError = null;
        _cloudLoading = false;
      });
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _cloudError = stringsOf(context).cloudReadTimeout;
        _cloudLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _cloudError = userError(e, s, fallback: s.backupCloudFailed);
        _cloudLoading = false;
      });
    }
  }

  Future<void> _refreshAll() async {
    await _reload();
    // 云端摘要不阻塞本地操作完成；到达后自行刷新入口与云端记录。
    unawaited(_loadCloud());
    unawaited(_refreshPhotoSync());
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

  /// 恢复成功提示按恢复前登录态分支：已连接说明登录态保留，未连接明确要重连。
  String _restoreDoneMessage(RstarStrings s, bool wasCloudConnected) =>
      wasCloudConnected
      ? s.backupRestoreCloudKept
      : s.backupRestoreCloudRelogin;

  /// 恢复成功后的提示：Q1-C 非空 notice 优先（文案自包含），否则用登录态提示。
  void _showRestoreResult(
    RstarStrings s,
    bool wasCloudConnected,
    String? noticeKey,
  ) {
    final notice = restoreNetworkNoticeText(s, noticeKey);
    _toast(notice ?? _restoreDoneMessage(s, wasCloudConnected));
  }

  /// 联网总开关关闭横幅 + 真实「去联网控制」跳转。
  Widget _networkDisabledBanner(RstarStrings s) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      key: const ValueKey<String>('backup.networkDisabledBanner'),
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
                  key: const ValueKey<String>('backup.networkControlGo'),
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

  // ---- 立即备份 ----

  /// 立即备份：有密码用已保存密码；无密码先确认「不加密」。
  Future<void> _backupNow() async {
    if (_busy) return;
    final s = stringsOf(context);
    String? password;
    final hasPassword = _snap?.hasPassword ?? false;
    if (hasPassword) {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.backupNow),
          content: Text(s.backupAutoEncryptedHint),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('plain'),
              child: Text(s.backupPlain),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('password'),
              child: Text(s.backupEncryptAction),
            ),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      if (choice == 'password') {
        try {
          password = await _passwords.getPassword();
        } catch (_) {
          password = null;
        }
        if (password == null) {
          _toast(s.backupPasswordInvalidHint);
          await _reload();
          return;
        }
      } else if (!await _confirmPlain(s)) {
        return;
      }
    } else if (!await _confirmPlain(s)) {
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final create = widget.createBackup;
      if (create != null) {
        await create(password: password);
      } else {
        await BackupService.createRstarNow(password: password);
      }
      await _refreshAll();
      _toast(s.backupDone);
    } catch (e) {
      _toast(userError(e, s, fallback: s.backupFailed));
      await _refreshAll();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmPlain(RstarStrings s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupPlain),
        content: Text(s.backupPlainWarning),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.backupNow),
          ),
        ],
      ),
    );
    return ok == true && mounted;
  }

  // ---- 恢复 ----

  /// `.rstar` 预检 + 确认 + 提交换库；返回是否已提交与 Q1-C 可空 notice key。
  ///
  /// 预检/确认在恢复门外（不阻塞照片同步）；只有提交进入恢复临界区。
  Future<_RestoreCommitResult> _commitRstarFromPath({
    required String path,
    required String name,
    bool? encryptedHint,
    bool cloudPasswordHint = false,
  }) async {
    final s = stringsOf(context);
    final outcome = await commitRstarRestoreFromPath(
      context: context,
      path: path,
      name: name,
      encryptedHint: encryptedHint,
      cloudPasswordHint: cloudPasswordHint,
      attachExternalPhotos: PhotoRestoreService.instance.attachExternalPhotos,
    );
    if (outcome.error.isNotEmpty) {
      _toast('${s.rstarRestoreFailed}：${outcome.error}');
    } else if (outcome.committed && outcome.missingPhotoKeys.isNotEmpty) {
      _toast(
        s.rstarPhotoMissingSummary(
          outcome.missingPhotoKeys.length,
          outcome.missingPhotoKeys.take(5).join(', '),
        ),
      );
    }
    return (ok: outcome.committed, noticeKey: outcome.noticeKey);
  }

  /// `.db` 缺图预检 + 确认 + 提交恢复；返回是否已提交与 Q1-C 可空 notice key。
  Future<_RestoreCommitResult> _commitDbFromPath({
    required String path,
    required String name,
    required List<String> dirs,
  }) async {
    final s = stringsOf(context);
    try {
      final package = File(path);
      if (package.existsSync()) {
        await ensureStorageSpace(
          path: path,
          requiredBytes: package.lengthSync(),
        );
      }
      final support = await getApplicationSupportDirectory();
      String? confirmToken;
      try {
        final inspected = await inspectRestoreBackup(dirs: dirs, path: path);
        final migrationPreview = inspected.migrationPreview;
        if (inspected.migrationRequired && migrationPreview != null) {
          if (!mounted) return _restoreNotCommitted;
          final migrated = await showMigrationPreviewDialog(
            context,
            preview: migrationPreview,
          );
          if (!migrated || !mounted) return _restoreNotCommitted;
          confirmToken = inspected.confirmToken;
        }
      } catch (e) {
        if (!mounted) return _restoreNotCommitted;
        _toast('${s.backupRestoreFailed}：${_restoreErrorText(e, s)}');
        return _restoreNotCommitted;
      }
      // `.db` 不含照片：恢复前预检引用/缺失，缺失不阻断但必须提示「仅账本」。
      final check = await precheckSnapshotPhotos(
        dbPath: path,
        photoRoot: '${support.path}/$photoRootName',
      );
      if (!mounted) return _restoreNotCommitted;
      final photoOk = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.backupRestore),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(name, style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 8),
              Text(s.backupDbPhotoPrecheck(check.referenced, check.missing)),
            ],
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
      if (photoOk != true || !mounted) return _restoreNotCommitted;
      // Q1-C ①：提交前捕获本机联网意图（早于 restoreBackup 换库）。
      final intent = await captureRestoreNetworkIntent();
      final noticeKey = await runRecoveryExclusive<String?>(() async {
        final info = await restoreBackup(
          dirs: dirs,
          path: path,
          nowMs: DateTime.now().millisecondsSinceEpoch,
          confirmToken: confirmToken,
        );
        syncCurrencySession(info);
        await ensureDb();
        // Q1-C ③：ensureDb() 后只经共享 helper 刷新/比较/回写一次。
        return finishRestoreNetworkPreference(intent);
      });
      return (ok: true, noticeKey: noticeKey);
    } catch (e) {
      _toast('${s.backupRestoreFailed}：${_restoreErrorText(e, s)}');
      return _restoreNotCommitted;
    }
  }

  /// 从手机文件选择器恢复 `.rstar` 或旧版 `.db`；标准账单包一键去导入导出页。
  Future<void> _restoreFromFile() async {
    final snap = _snap;
    if (snap == null || _busy) return;
    final s = stringsOf(context);
    final picked = await (widget.pickFile ?? PlatformChannel.pickFile)();
    if (!mounted) return;
    if (picked.cancelled) return;
    if (picked.errorCode.isNotEmpty) {
      // 原生复制失败/空文件/超限：给出可行动原因，不笼统说「不是备份」。
      _toast('${s.backupFromFileUnreadable}（${picked.errorCode}）');
      return;
    }
    final path = picked.path;
    if (path == null) {
      _toast(s.backupFromFileInvalid);
      return;
    }
    final name = picked.name.isEmpty ? path.split('/').last : picked.name;
    final sniffed = BackupFileSniffer.sniff(path, name: name);
    if (sniffed == BackupFileKind.ledgerPackage) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const ValueKey<String>('ledger-package-detected-dialog'),
          title: Text(s.backupPackageDetectedTitle),
          content: Text(s.backupPackageDetectedBody),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop<bool>(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              key: const ValueKey<String>('ledger-package-go-import'),
              onPressed: () => Navigator.of(ctx).pop<bool>(true),
              child: Text(s.backupGoImportExport),
            ),
          ],
        ),
      );
      await _cleanupPickedCopy(picked);
      if (go == true && mounted) {
        await Navigator.of(context).pushNamed('/import-export');
        if (mounted) await _refreshAll();
      }
      return;
    }
    final kind = sniffed == BackupFileKind.legacyDb
        ? PickedBackupKind.db
        : sniffed == BackupFileKind.rstar
        ? PickedBackupKind.rstar
        : PickedBackupKind.unknown;
    setState(() => _busy = true);
    final wasCloudConnected = await _cloudConnectedBeforeRestore();
    String? importTempPath;
    try {
      String? noticeKey;
      if (kind == PickedBackupKind.rstar) {
        final result = await _commitRstarFromPath(path: path, name: name);
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      } else if (kind == PickedBackupKind.db) {
        // restore_backup 只接受备份根目录内的文件：先复制进私有备份目录
        final importName =
            'rstar-import-${DateTime.now().millisecondsSinceEpoch}.db';
        final dest = '${snap.dir}${Platform.pathSeparator}$importName';
        importTempPath = dest;
        await File(path).copy(dest);
        final result = await _commitDbFromPath(
          path: dest,
          name: name,
          dirs: <String>[snap.dir],
        );
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      } else {
        _toast(s.backupFromFileInvalid);
        return;
      }
      // 恢复成功后先清理临时副本再刷新列表，避免列表短暂出现已删的 rstar-import-*.db。
      await cleanupTempBackupFile(importTempPath);
      importTempPath = null;
      await _refreshAll();
      _showRestoreResult(s, wasCloudConnected, noticeKey);
    } finally {
      // 取消、失败或完成后均清理私有备份目录里的 rstar-import-*.db 临时副本。
      await cleanupTempBackupFile(importTempPath);
      await _cleanupPickedCopy(picked);
      if (mounted) setState(() => _busy = false);
    }
  }

  /// SAF 副本只服务本次恢复（成功/失败都删）；真实路径不删。
  Future<void> _cleanupPickedCopy(PickedFile picked) async {
    if (!picked.cacheCopy) return;
    try {
      final copy = File(picked.path ?? '');
      if (picked.path != null && await copy.exists()) await copy.delete();
    } catch (_) {
      // 清理失败不改变恢复结果，系统缓存机制会兜底。
    }
  }

  Future<void> _restoreRecord(BackupRecord record) async {
    final snap = _snap;
    if (snap == null || _busy) return;
    final s = stringsOf(context);
    if (record.isCloud && !NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    setState(() => _busy = true);
    final wasCloudConnected = await _cloudConnectedBeforeRestore();
    try {
      String? noticeKey;
      if (record.isCloud && record.isRstar) {
        final result = await _restoreCloudRstar(record);
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      } else if (record.isCloud) {
        final result = await _restoreCloudDb(record);
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      } else if (record.isRstar) {
        final result = await _commitRstarFromPath(
          path: record.path,
          name: record.name,
          encryptedHint: record.encrypted,
        );
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      } else {
        final result = await _commitDbFromPath(
          path: record.path,
          name: record.name,
          dirs: <String>[snap.dir],
        );
        if (!result.ok) return;
        noticeKey = result.noticeKey;
      }
      await _refreshAll();
      _showRestoreResult(s, wasCloudConnected, noticeKey);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 云端 `.rstar` 记录：下载到恢复临时根 → 预检/确认 → 提交换库；
  /// 成功后按目标回写快速同步游标；副本 `finally` 删除。
  Future<_RestoreCommitResult> _restoreCloudRstar(BackupRecord record) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return _restoreNotCommitted;
    }
    final temp = await CloudRestoreTemp.directory();
    final dest = await CloudRestoreTemp.allocate('rstar');
    try {
      await ensureStorageSpace(
        path: temp.path,
        requiredBytes: record.sizeBytes,
      );
      await _downloadRecord(record, dest);
      if (!mounted) return _restoreNotCommitted;
      final result = await _commitRstarFromPath(
        path: dest,
        name: record.name,
        cloudPasswordHint: true,
      );
      if (result.ok) {
        await _recordRestoredCloudQuickSync(record);
      }
      return result;
    } catch (e) {
      if (mounted) {
        _toast('${s.backupRestoreFailed}：${_restoreErrorText(e, s)}');
      }
      return _restoreNotCommitted;
    } finally {
      await cleanupTempFile(dest);
    }
  }

  /// 云端 `.db` 记录（阿里云盘旧目录兼容）：确认 + 下载 + 提交恢复。
  Future<_RestoreCommitResult> _restoreCloudDb(BackupRecord record) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return _restoreNotCommitted;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupCloudRestore),
        content: Text(
          '${record.name}\n\n${s.backupRestoreConfirm}'
          '\n\n${s.cloudDbHomeRestoreHint}',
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
    if (ok != true || !mounted) return _restoreNotCommitted;
    final temp = await CloudRestoreTemp.directory();
    final dest = await CloudRestoreTemp.allocate('db');
    try {
      await ensureStorageSpace(
        path: temp.path,
        requiredBytes: record.sizeBytes,
      );
      await _downloadRecord(record, dest);
      if (!mounted) return _restoreNotCommitted;
      final backupDir = await BackupService.backupDir();
      return await _commitDbFromPath(
        path: dest,
        name: record.name,
        // 安全副本写第一个目录（备份目录）；临时根只用于本次下载副本。
        dirs: <String>[backupDir, temp.path],
      );
    } catch (e) {
      if (mounted) {
        _toast('${s.backupRestoreFailed}：${_restoreErrorText(e, s)}');
      }
      return _restoreNotCommitted;
    } finally {
      await cleanupTempFile(dest);
    }
  }

  Future<void> _downloadRecord(BackupRecord record, String dest) async {
    if (record.isWebDav) {
      final injected = widget.downloadWebdav;
      if (injected != null) {
        await injected(record, dest);
        return;
      }
      final credentials = await _webdavStore.load();
      if (credentials == null) {
        throw const WebDavException(
          kWebDavErrCredentialUnavailable,
          message: '未配置 WebDAV 凭据',
        );
      }
      final backend = WebDavBackend.fromCredentials(credentials);
      await backend.download(
        CloudFile(
          fileId: record.path,
          name: record.name,
          size: record.sizeBytes,
          etag: record.etag,
        ),
        dest,
      );
      return;
    }
    final download =
        widget.downloadCloud ??
        (String fileId, String destPath, {int? expectedSize}) =>
            AlipanClient.download(fileId, destPath, expectedSize: expectedSize);
    await download(
      record.fileId,
      dest,
      expectedSize: record.sizeBytes > 0 ? record.sizeBytes : null,
    );
  }

  /// 云端 `.rstar` 恢复提交成功后回写对应目标快速同步游标：按远端可读
  /// meta 构造快照 ID（meta 缺失不带 SHA）与恢复后当前写库序号，与快速
  /// 同步重建的远端快照 ID 对齐，避免下次检查重复弹二选一。
  Future<void> _recordRestoredCloudQuickSync(BackupRecord record) async {
    final targetId = record.isWebDav
        ? kBackupSyncTargetWebDav
        : kBackupSyncTargetAlipan;
    try {
      final remote = await BackupCoordinator.instance.remoteReadableSnapshot(
        targetId: targetId,
        name: record.name,
        etag: record.isWebDav ? record.etag : '',
      );
      await BackupCoordinator.instance.recordRestoredRemote(
        targetId: targetId,
        remote: remote,
        dirtySeq: await BackupQuickSync.readDirtySeq(),
      );
    } catch (_) {
      // 游标回写失败不推翻已成功的云端恢复。
    }
  }

  Future<void> _saveRecord(BackupRecord record) async {
    final s = stringsOf(context);
    final saver = widget.saveFileAs ?? saveBackupFileAs;
    if (record.isCloud && !NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    String? tempPath;
    try {
      if (record.isCloud) {
        final temp = await CloudRestoreTemp.directory();
        tempPath = await CloudRestoreTemp.allocate(
          record.isRstar ? 'rstar' : 'db',
        );
        await ensureStorageSpace(
          path: temp.path,
          requiredBytes: record.sizeBytes,
        );
        await _downloadRecord(record, tempPath);
      }
      final result = await saver(tempPath ?? record.path, record.name);
      if (!mounted) return;
      switch (result) {
        case BackupSaveResult.saved:
          _toast(s.exportSavedFile(record.name));
        case BackupSaveResult.cancelled:
          _toast(s.exportCancelled);
        case BackupSaveResult.failed:
          _toast(s.backupSaveFailed);
      }
    } catch (e) {
      _toast(userError(e, s, fallback: s.backupSaveFailed));
    } finally {
      await cleanupTempFile(tempPath);
    }
  }

  Future<void> _deleteRecord(BackupRecord record) async {
    final snap = _snap;
    if (snap == null) return;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(
          record.isCloud
              ? s.cloudDeleteConfirmBody(record.name)
              : s.purgeConfirmBody(record.name),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop<bool>(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (record.isCloud && !NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    setState(() => _busy = true);
    try {
      if (record.isWebDav) {
        final backend = await _webdavBackend();
        final target = WebDavRetentionTarget(backend);
        await target.deleteUserEntry(_retentionEntryFor(record));
      } else if (record.isAlipan) {
        if (record.isRstar) {
          await BackupService.deleteCloudRstarFile(
            fileId: record.fileId,
            name: record.name,
          );
        } else {
          await AlipanClient.delete(record.fileId);
        }
      } else if (record.isRstar) {
        await BackupService.deleteRstarFile(record.path);
      } else {
        await deleteBackup(dir: snap.dir, path: record.path);
      }
      await _refreshAll();
    } catch (e) {
      _toast(userError(e, s, fallback: s.deleteFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  RetentionEntry _retentionEntryFor(BackupRecord record) => RetentionEntry(
    name: record.name,
    isAuto: parseRstarBackupName(record.name)?.auto ?? false,
    isLocked: record.isLocked,
    isLegacy: false,
    sizeBytes: record.sizeBytes,
    reference: record.path,
    etag: record.etag,
  );

  Future<WebDavBackend> _webdavBackend() async {
    final credentials = await _webdavStore.load();
    if (credentials == null) {
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: '未配置 WebDAV 凭据',
      );
    }
    return WebDavBackend.fromCredentials(credentials);
  }

  Future<void> _toggleLock(BackupRecord record) async {
    final snap = _snap;
    if (snap == null || _busy) return;
    final s = stringsOf(context);
    if (record.isCloud && !NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return;
    }
    final lock = !record.isLocked;
    setState(() => _busy = true);
    try {
      final entry = _retentionEntryFor(record);
      if (record.isWebDav) {
        final backend = await _webdavBackend();
        await WebDavRetentionTarget(backend).setLocked(entry, lock);
      } else if (record.isAlipan) {
        await const AlipanRetentionTarget().setLocked(entry, lock);
      } else {
        await LocalRetentionTarget(snap.dir).setLocked(entry, lock);
      }
      _toast(lock ? s.backupLockedToast : s.backupUnlockedToast);
      await _refreshAll();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---- 视图辅助 ----

  String _sizeText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  List<BackupRecord> _records(BackupSnapshot snap) {
    final cloud = _cloud;
    final locked = <String>{
      ...snap.lockedBases,
      ...?cloud?.alipanLockedBases,
      ...?cloud?.webdavLockedBases,
    };
    return buildBackupRecords(
      localBundles: snap.bundles,
      localDbs: snap.files,
      cloudFiles: cloud?.files ?? const <AlipanFile>[],
      webdavFiles: cloud?.webdavFiles ?? const <CloudFile>[],
      lockedNames: locked,
    );
  }

  List<BackupRecord> _filteredRecords(List<BackupRecord> all) {
    final filtered = switch (_filter) {
      'local' => all.where((r) => !r.isCloud).toList(growable: false),
      'alipan' => all.where((r) => r.isAlipan).toList(growable: false),
      'webdav' => all.where((r) => r.isWebDav).toList(growable: false),
      _ => all,
    };
    return _showAllHistory
        ? filtered
        : filtered.take(3).toList(growable: false);
  }

  String _recordSubtitle(RstarStrings s, BackupRecord record) {
    final parts = <String>[
      record.isWebDav
          ? s.backupTagWebdav
          : record.isAlipan
          ? s.backupTagAlipan
          : s.backupTagLocal,
      record.isRstar
          ? (record.encrypted == true
                ? s.cloudRecordEncrypted
                : record.encrypted == false
                ? s.backupPlainBadge
                : s.backupRecordBundle)
          : s.backupRecordDbSnapshot,
      if (record.isDb) s.cloudRecordLedgerOnly,
      if (record.isLocked) s.backupTagLocked,
      if (record.sizeBytes > 0) _sizeText(record.sizeBytes),
      if (record.detailCount != null) s.backupDetailCount(record.detailCount!),
      if (!record.valid) s.backupFileInvalid,
    ];
    return parts.join(' · ');
  }

  String _alipanEntrySubtitle(RstarStrings s) {
    final cloud = _cloud;
    if (_cloudLoading) return s.cloudReading;
    if (cloud == null) return _cloudError ?? s.backupCloudNotConnected;
    if (!cloud.configured) return s.backupCloudNotConfigured;
    if (cloud.needsReauth) return s.backupCloudEntryReauth;
    if (!cloud.connected) return s.backupCloudNotConnected;
    final parts = <String>[
      cloud.latestMs > 0
          ? s.backupCloudEntryConnected(localMmddHhmm(cloud.latestMs))
          : s.backupCloudConnected,
    ];
    if (cloud.lastError.isNotEmpty) {
      parts.add(
        cloud.lastError.contains('网络') || cloud.lastError.contains('离线')
            ? s.cloudOffline
            : '${s.backupLastErrorTitle}：${cloud.lastError}',
      );
    } else if (cloud.latestMs == 0 && cloud.error.isEmpty) {
      parts.add(s.backupCloudEmpty);
    }
    return parts.join(' · ');
  }

  String _webdavEntrySubtitle(RstarStrings s) {
    final cloud = _cloud;
    if (_cloudLoading) return s.cloudReading;
    if (cloud == null) return _cloudError ?? s.backupWebdavNotConfigured;
    if (!cloud.webdavConfigured) return s.backupWebdavNotConfigured;
    if (cloud.webdavError.isNotEmpty) {
      return '${s.loadFailed}：${cloud.webdavError}';
    }
    final parts = <String>[
      s.backupCloudConnected,
      '/${cloud.webdavRootFolder}/v5',
      if (cloud.webdavLatestMs > 0) localMmddHhmm(cloud.webdavLatestMs),
    ];
    return parts.join(' · ');
  }

  String _intervalLabel(RstarStrings s, int hours) {
    if (hours % 24 == 0 && hours >= 72) {
      return s.backupIntervalDayLabel(hours ~/ 24);
    }
    return s.backupIntervalHourLabel(hours);
  }

  String _policySummary(RstarStrings s, BackupSnapshot snap) {
    final interval = _intervalLabel(s, snap.intervalHours);
    final retention = snap.retentionMode == BackupRetentionMode.days
        ? s.backupRetentionDaysShort(snap.retentionDays)
        : s.backupRetentionCountShort(snap.keep);
    final password = snap.hasPassword
        ? s.backupPasswordSetShort
        : s.backupPasswordNotSetShort;
    return s.backupPolicySummary(interval, retention, password);
  }

  String _overviewStatus(RstarStrings s, BackupSnapshot snap) {
    if (!snap.auto) return s.backupOverviewOff;
    if (snap.lastMs <= 0) return s.backupOverviewNever;
    return s.backupOverviewOk;
  }

  String _overviewLast(RstarStrings s, BackupSnapshot snap) {
    if (snap.lastMs <= 0) return s.backupNever;
    final device = snap.deviceName.isEmpty
        ? ''
        : (snap.installId.isEmpty
              ? '${snap.deviceName} · '
              : '${snap.deviceName} (${snap.installId}) · ');
    return s.backupLastSummary('$device.rstar v5', localMmddHhmm(snap.lastMs));
  }

  Future<void> _showHelp(RstarStrings s) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupHelpTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(s.backupUpgradeNotice),
              const SizedBox(height: Tokens.s12),
              Text(s.backupFromFileHint),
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

  Future<void> _showLocalDir(RstarStrings s, BackupSnapshot snap) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey<String>('backup-local-path-dialog'),
        title: Text(s.backupTargetLocal),
        content: SelectableText(snap.dir),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  Future<void> _openCloud(String tab) async {
    await Navigator.of(context).pushNamed('/cloud', arguments: tab);
    await _refreshAll();
  }

  Future<void> _openAutoSettings() async {
    await Navigator.of(context).pushNamed('/backup-auto');
    await _refreshAll();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snap = _snap;
    if (_loading && snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupSyncTitle)),
        body: ResponsiveBody(
          child: const Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.backupSyncTitle)),
        body: ResponsiveBody(child: _errorBody(s, _error ?? s.loadFailed)),
      );
    }
    final neutral = theme.colorScheme.onSurfaceVariant;
    final allRecords = _records(snap);
    final records = _filteredRecords(allRecords);
    final networkEnabled = NetworkGate.instance.enabled;
    final wifiShort = snap.wifiOnly
        ? s.backupWifiOnlyShort
        : s.backupAnyNetworkShort;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.backupSyncTitle),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('backup-help'),
            tooltip: s.backupHelpTitle,
            icon: const Icon(Icons.help_outline),
            onPressed: () => _showHelp(s),
          ),
        ],
      ),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (!networkEnabled) ...<Widget>[
              _networkDisabledBanner(s),
              const SizedBox(height: Tokens.s8),
            ],
            // 刷新失败但已有数据：保留旧数据，失败原因单独标出并可重试
            if (_error != null) ...<Widget>[
              _errorBanner(s, _error!),
              const SizedBox(height: Tokens.s8),
            ],
            if (_hasCloudEmptied) ...<Widget>[
              AppCard(
                key: const ValueKey<String>('backup-cloud-emptied-hint'),
                padding: const EdgeInsets.all(Tokens.s16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.cloud_off_outlined,
                      size: Tokens.iconMd,
                      color: theme.colorScheme.tertiary,
                    ),
                    const SizedBox(width: Tokens.s8),
                    Expanded(
                      child: Text(
                        s.backupCloudEmptiedHint,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: neutral,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Tokens.s8),
            ],
            // 单状态总览卡
            AppCard(
              key: const ValueKey<String>('backup-overview-card'),
              padding: const EdgeInsets.all(Tokens.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              _overviewStatus(s, snap),
                              style: theme.textTheme.titleMedium,
                            ),
                            const SizedBox(height: Tokens.s4),
                            Text(
                              _overviewLast(s, snap),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: neutral,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: Tokens.s8),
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
                          snap.hasPassword
                              ? 'AES-256'
                              : s.backupPasswordNotSetShort,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Tokens.s12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(Tokens.s8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: Tokens.br8,
                    ),
                    child: Text(
                      s.backupContentSummary,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ),
                  const SizedBox(height: Tokens.s12),
                  Wrap(
                    spacing: Tokens.s12,
                    runSpacing: Tokens.s8,
                    children: <Widget>[
                      FilledButton(
                        key: const ValueKey<String>('backup-now'),
                        onPressed: _busy ? null : _backupNow,
                        child: Text(s.backupNow),
                      ),
                      OutlinedButton(
                        key: const ValueKey<String>('backup-restore-file'),
                        onPressed: _busy ? null : _restoreFromFile,
                        child: Text(s.backupFromFile),
                      ),
                    ],
                  ),
                  if (snap.lastError.isNotEmpty &&
                      !isTransientBackupError(snap.lastError)) ...<Widget>[
                    const SizedBox(height: Tokens.s12),
                    _lastErrorRow(s, snap.lastError),
                  ],
                ],
              ),
            ),
            // 三目标同级入口
            SectionHeader(s.backupTargetsTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    key: const ValueKey<String>('backup-local-entry'),
                    icon: Icons.folder_outlined,
                    iconColor: neutral,
                    title: s.backupTargetLocal,
                    subtitle: s.backupTargetLocalSub(
                      snap.bundles.length + snap.files.length,
                    ),
                    trailing: _valueWithChevron(theme, s.backupManage),
                    onTap: () => _showLocalDir(s, snap),
                  ),
                  _divider(context),
                  GroupedListTile(
                    key: const ValueKey<String>('backup-cloud-entry'),
                    icon: Icons.cloud_outlined,
                    iconColor: neutral,
                    title: s.backupTargetAlipan,
                    subtitle: _alipanEntrySubtitle(s),
                    showChevron: true,
                    onTap: () => _openCloud('alipan'),
                  ),
                  _divider(context),
                  GroupedListTile(
                    key: const ValueKey<String>('backup-webdav-entry'),
                    icon: Icons.dns_outlined,
                    iconColor: neutral,
                    title: s.backupTargetWebdav,
                    subtitle: _webdavEntrySubtitle(s),
                    showChevron: true,
                    onTap: () => _openCloud('webdav'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: Tokens.s8),
            // 照片同步简行
            AppCard(
              key: const ValueKey<String>('backup-photo-brief'),
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: GroupedListTile(
                icon: Icons.photo_library_outlined,
                iconColor: neutral,
                title: s.cloudPhotoCardTitle,
                subtitle: s.backupPhotoBrief(
                  _syncStatus.synced,
                  _syncStatus.pending,
                  wifiShort,
                ),
                trailing: _valueWithChevron(theme, s.backupManage),
                onTap: () => _openCloud('alipan'),
              ),
            ),
            // 统一策略入口
            SectionHeader(s.backupPolicyTitle),
            AppCard(
              key: const ValueKey<String>('backup-policy-entry'),
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: GroupedListTile(
                icon: Icons.schedule_outlined,
                iconColor: neutral,
                title: s.backupAutoPageTitle,
                subtitle: _policySummary(s, snap),
                showChevron: true,
                onTap: _openAutoSettings,
              ),
            ),
            // 最近备份 / 全部历史
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s12,
                Tokens.s4,
                0,
              ),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: Tokens.s8,
                runSpacing: Tokens.s4,
                children: <Widget>[
                  Text(
                    _showAllHistory ? s.backupHistoryAll : s.backupRecentTitle,
                    style: theme.textTheme.titleSmall?.copyWith(color: neutral),
                  ),
                  TextButton(
                    key: const ValueKey<String>('backup-history-all'),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                      ),
                      minimumSize: const Size(0, Tokens.touchTarget),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => setState(() {
                      _showAllHistory = !_showAllHistory;
                      if (!_showAllHistory) _filter = 'all';
                    }),
                    child: Text(s.backupHistoryAll),
                  ),
                ],
              ),
            ),
            if (_showAllHistory) ...<Widget>[
              Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s8,
                children: <Widget>[
                  _filterChip('all', s.backupFilterAll),
                  _filterChip('local', s.backupFilterLocal),
                  _filterChip('alipan', s.backupFilterAlipan),
                  _filterChip('webdav', s.backupFilterWebdav),
                ],
              ),
              const SizedBox(height: Tokens.s8),
            ],
            if (records.isEmpty)
              _cloudLoading
                  ? AppCard(
                      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                      child: GroupedListTile(
                        icon: Icons.cloud_outlined,
                        iconColor: neutral,
                        title: s.backupRecentTitle,
                        subtitle: s.cloudReading,
                      ),
                    )
                  : AppCard(
                      padding: EdgeInsets.zero,
                      child: EmptyState(
                        compact: true,
                        message: s.backupEmpty,
                        illustration: Icon(
                          Icons.save_outlined,
                          size: Tokens.iconEmpty / 2,
                          color: theme.colorScheme.outline,
                        ),
                        action: FilledButton.tonal(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, Tokens.touchTarget),
                          ),
                          onPressed: _busy ? null : _backupNow,
                          child: Text(s.backupNow),
                        ),
                      ),
                    )
            else
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    for (var i = 0; i < records.length; i++) ...<Widget>[
                      if (i > 0) _divider(context),
                      _recordTile(s, records[i], isLatest: i == 0),
                    ],
                  ],
                ),
              ),
            if (_cloudError != null) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              _errorCard(s, '${s.cloudTargetsTitle}：$_cloudError', _loadCloud),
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

  Widget _filterChip(String value, String label) => ChoiceChip(
    key: ValueKey<String>('backup-filter-$value'),
    label: Text(label),
    selected: _filter == value,
    onSelected: (selected) {
      if (!selected) return;
      setState(() => _filter = value);
    },
  );

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );

  Widget _recordTile(
    RstarStrings s,
    BackupRecord record, {
    required bool isLatest,
  }) {
    final neutral = Theme.of(context).colorScheme.onSurfaceVariant;
    final cloudBlocked = record.isCloud && !NetworkGate.instance.enabled;
    final menuKey = ValueKey<String>('backup-record-menu-${record.name}');
    return GroupedListTile(
      icon: record.isCloud
          ? Icons.cloud_outlined
          : record.isRstar
          ? Icons.save_outlined
          : Icons.archive_outlined,
      iconColor: neutral,
      title: record.createdMs > 0
          ? localMmddHhmm(record.createdMs)
          : record.name,
      subtitle: _recordSubtitle(s, record),
      subtitleMaxLines: 3,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (isLatest)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 96),
              child: TextButton(
                key: const Key('backup-record-restore-latest'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
                  minimumSize: const Size(0, Tokens.touchTarget),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _busy || !record.valid || cloudBlocked
                    ? null
                    : () => _restoreRecord(record),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    s.backupRestore,
                    style: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                ),
              ),
            ),
          PopupMenuButton<String>(
            key: menuKey,
            enabled: !_busy,
            icon: const Icon(Icons.more_vert, size: Tokens.iconMd),
            onSelected: (value) {
              if (value == 'restore') _restoreRecord(record);
              if (value == 'save') _saveRecord(record);
              if (value == 'lock') _toggleLock(record);
              if (value == 'delete') _deleteRecord(record);
            },
            itemBuilder: (ctx) => <PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                key: ValueKey<String>('backup-action-restore-${record.name}'),
                value: 'restore',
                enabled: record.valid && !cloudBlocked,
                child: Text(s.backupRestore),
              ),
              PopupMenuItem<String>(
                key: ValueKey<String>('backup-action-save-${record.name}'),
                value: 'save',
                enabled: !(record.isCloud && !NetworkGate.instance.enabled),
                child: Text(s.backupSaveAs),
              ),
              PopupMenuItem<String>(
                key: ValueKey<String>('backup-action-lock-${record.name}'),
                value: 'lock',
                enabled: !(record.isCloud && !NetworkGate.instance.enabled),
                child: Text(record.isLocked ? s.backupUnlock : s.backupLock),
              ),
              if (record.deletable)
                PopupMenuItem<String>(
                  key: ValueKey<String>('backup-action-delete-${record.name}'),
                  value: 'delete',
                  enabled: !(record.isCloud && !NetworkGate.instance.enabled),
                  child: Text(s.backupDeleteAction),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 右侧「值 + chevron」。
  Widget _valueWithChevron(ThemeData theme, String value) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 96),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              value,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const Icon(Icons.chevron_right, size: Tokens.iconSm),
      ],
    );
  }

  /// 上次自动备份失败行：原因 + 重试（重试即再备份一次）。
  Widget _lastErrorRow(RstarStrings s, String message) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.error_outline, size: Tokens.iconSm, color: scheme.error),
        const SizedBox(width: Tokens.s8),
        Expanded(
          child: Text(
            '${s.backupLastErrorTitle}：$message',
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.error),
          ),
        ),
        TextButton(
          onPressed: _busy ? null : _backupNow,
          style: TextButton.styleFrom(
            minimumSize: const Size(0, Tokens.touchTarget),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(s.retry),
        ),
      ],
    );
  }

  /// 内联错误条（已有旧数据时不清空列表）。
  Widget _errorBanner(RstarStrings s, String message) =>
      _errorCard(s, '${s.loadFailed}：$message', _reload);

  Widget _errorCard(RstarStrings s, String message, VoidCallback retry) {
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: Tokens.iconMd, color: scheme.error),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.error),
            ),
          ),
          TextButton(
            onPressed: retry,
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
