// 数据备份与恢复页（WP-23b；备份线 P0 重排）：本地备份 → 自动备份 →
// 云端入口 → 统一备份记录。
//
// 首屏分阶段：本地数据先出；云端摘要/列表走独立 future（带超时），失败只影响
// 云入口与记录里的云端部分，不阻塞本地记录。本地备份/恢复/删除走 bridge（Rust），
// 云文件下载/删除走 `cloud/alipan.dart`；密码持久化见 ADR-0070。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart'
    show
        Clipboard,
        ClipboardData,
        MethodChannel,
        MissingPluginException,
        PlatformException;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../cloud/alipan.dart';
import '../cloud/backup_password_store.dart';
import '../cloud/backup_records.dart';
import '../cloud/cloud_restore.dart';
import '../cloud/cloud_restore_temp.dart';
import '../cloud/recovery_coordinator.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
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
import 'network_control_page.dart';
import '../rust/api.dart';
import '../cloud/restore_network_preference.dart';
import '../design/components/responsive_body.dart';

String _restoreErrorText(Object e, RstarStrings s) => userError(e, s);

/// 拼接 v3/v4 规则预检摘要行：l10n 静态标签 + 参数，不在文案值里放占位符。
String rstarPreviewRulesLine(
  RstarStrings s, {
  required bool overridePresent,
  required int subscriptionCount,
  required bool chinese,
}) {
  final override = overridePresent
      ? s.rstarPreviewOverridePresent
      : s.rstarPreviewOverrideAbsent;
  if (chinese) {
    return '${s.rstarPreviewRules}：$override · '
        '${s.rstarPreviewSubscriptionCount} $subscriptionCount'
        '${s.rstarPreviewReplaceNote}';
  }
  return '${s.rstarPreviewRules}: $override · '
      '${s.rstarPreviewSubscriptionCount}: $subscriptionCount'
      '${s.rstarPreviewReplaceNote}';
}

/// 备份页本地快照（生产由本地目录 + 配置组装；测试注入合成数据）。
class BackupSnapshot {
  /// 创建快照。
  const BackupSnapshot({
    required this.dir,
    required this.legacyDir,
    required this.files,
    required this.auto,
    required this.intervalHours,
    required this.keep,
    required this.lastMs,
    this.lastError = '',
    this.bundles = const <RstarFileInfo>[],
    this.hasPassword = false,
    this.passwordError = '',
  });

  /// 当前备份目录。
  final String dir;

  /// 旧品牌备份目录（空 = 不存在）。
  final String legacyDir;

  /// 本地 `.db` 备份记录（新目录 + 旧目录，时间倒序）。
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

  /// 复制并覆盖可变字段（乐观更新用）。
  BackupSnapshot copyWith({
    bool? auto,
    bool? hasPassword,
    String? passwordError,
  }) => BackupSnapshot(
    dir: dir,
    legacyDir: legacyDir,
    files: files,
    auto: auto ?? this.auto,
    intervalHours: intervalHours,
    keep: keep,
    lastMs: lastMs,
    lastError: lastError,
    bundles: bundles,
    hasPassword: hasPassword ?? this.hasPassword,
    passwordError: passwordError ?? this.passwordError,
  );
}

/// 本地快照读取（null = bridge + 本地配置；测试注入）。
typedef BackupSnapshotLoader = Future<BackupSnapshot> Function();

/// 云端摘要（主页只展示入口状态与最新一条；完整列表在云页）。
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
  });

  /// 安装包是否内置阿里云盘应用凭据。
  final bool configured;

  /// 是否已连接。
  final bool connected;

  /// 登录是否失效。
  final bool needsReauth;

  /// 云端备份（时间倒序；读取失败 = 空）。
  final List<AlipanFile> files;

  /// 最新一条的本地时间（毫秒；0 = 未知/无）。
  final int latestMs;

  /// 最新一条文件名（空 = 无）。
  final String latestName;

  /// 上次上传错误（`alipan_last_error`）。
  final String lastError;

  /// 本次云端列表读取错误（空 = 成功）。
  final String error;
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
Future<void> cleanupTempBackupFile(String? path) async {
  if (path == null || path.isEmpty) return;
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {
    // 清理失败不影响主流程。
  }
}

/// 区分取消/失败/成功调用 SAF `saveFileAs`。
Future<BackupSaveResult> saveBackupFileAs(String srcPath, String name) async {
  const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
  try {
    final ok = await channel.invokeMethod<bool>('saveFileAs', <String, Object?>{
      'srcPath': srcPath,
      'name': name,
    });
    return ok == true ? BackupSaveResult.saved : BackupSaveResult.cancelled;
  } on PlatformException {
    return BackupSaveResult.failed;
  } on MissingPluginException {
    return BackupSaveResult.failed;
  }
}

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

  /// 云端文件下载（null = `AlipanClient.download`；测试注入）。
  final Future<void> Function(
    String fileId,
    String destPath, {
    int? expectedSize,
  })?
  downloadCloud;

  /// 另存备份文件（null = 平台 SAF 通道；测试注入验证取消/失败/成功反馈）。
  final Future<BackupSaveResult> Function(String srcPath, String name)?
  saveFileAs;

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

  BackupPasswordStore get _passwords =>
      widget.passwordStore ?? BackupPasswords.store;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onGateChanged);
    _reload();
    unawaited(_loadCloud());
  }

  @override
  void dispose() {
    NetworkGate.instance.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onGateChanged() {
    // 总开关翻转只刷新 banner/禁用态，不触发任何自动网络动作。
    if (mounted) setState(() {});
  }

  Future<BackupSnapshot> _loadFromBridge() async {
    final dir = await BackupService.backupDir();
    final list = await listBackups(dir: dir);
    // 改名兼容：旧「小星记账备份」目录只读并入列表，历史快照可直接恢复/删除
    final legacy = await BackupService.legacyBackupDir();
    if (legacy.isNotEmpty) {
      final old = await listBackups(dir: legacy);
      if (old.isNotEmpty) {
        list.addAll(old);
        list.sort((a, b) => b.createdMs.compareTo(a.createdMs));
      }
    }
    final bundles = await BackupService.listRstarFiles(dir);
    final auto = await getConfig(key: kAutoBackupKey);
    final interval =
        int.tryParse(await getConfig(key: kAutoBackupIntervalKey)) ?? 24;
    final keep = int.tryParse(await getConfig(key: kAutoBackupKeepKey)) ?? 5;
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
    return BackupSnapshot(
      dir: dir,
      legacyDir: legacy,
      files: list,
      auto: auto == '1',
      intervalHours: interval,
      keep: keep,
      lastMs: last,
      lastError: lastError,
      bundles: bundles,
      hasPassword: hasPassword,
      passwordError: passwordError,
    );
  }

  Future<CloudSummary> _loadCloudFromBridge() async {
    final s = stringsOf(context);
    final configured = await AlipanClient.configured();
    final connected = await AlipanClient.connected();
    final needsReauth = await AlipanClient.needsReauth();
    final lastError = await getConfig(key: kAlipanLastErrorKey);
    var files = <AlipanFile>[];
    var error = '';
    // 总开关关闭：跳过自动 listFiles（零请求）；本地备份/恢复不受影响。
    if (connected && NetworkGate.instance.enabled) {
      try {
        files = await AlipanClient.listFiles();
      } catch (e) {
        error = userError(e, s, fallback: s.backupCloudFailed);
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
    return CloudSummary(
      configured: configured,
      connected: connected,
      needsReauth: needsReauth,
      files: files,
      latestMs: latestMs,
      latestName: latestName,
      lastError: lastError,
      error: error,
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

  /// 云端摘要独立加载：失败/超时只影响云入口与云端记录。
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

  // ---- 备份密码 ----

  Future<void> _setPassword() async {
    final s = stringsOf(context);
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _PasswordDialog(setMode: true),
    );
    if (password == null || !mounted) return;
    try {
      final ok = await _passwords.setPassword(password);
      if (!mounted) return;
      if (!ok) {
        _toast(s.backupPasswordInvalidHint);
      } else {
        _toast(s.backupPasswordSaved);
      }
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
      await _reload();
    }
  }

  Future<void> _viewPassword() async {
    final s = stringsOf(context);
    String? password;
    try {
      password = await _passwords.getPassword();
    } catch (e) {
      if (!mounted) return;
      _toast(userError(e, s, fallback: s.backupPasswordInvalidHint));
      await _reload();
      return;
    }
    if (password == null) {
      if (!mounted) return;
      _toast(s.backupPasswordInvalidHint);
      await _reload();
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupPasswordViewTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SelectableText(
              password!,
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
            const SizedBox(height: Tokens.s12),
            Text(
              s.backupPasswordHardHint,
              style: Theme.of(ctx).textTheme.bodySmall
                  ?.copyWith(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: password!));
              if (mounted) _toast(s.backupPasswordCopied);
            },
            child: Text(s.backupPasswordCopy),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  Future<void> _clearPassword() async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupPasswordClearAction),
        content: Text(s.backupPasswordClearConfirm),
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
            child: Text(s.backupPasswordClearAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await _passwords.clearPassword();
      if (!mounted) return;
      _toast(s.backupPasswordCleared);
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  // ---- 本地备份 ----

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

  /// 「立即备份」按钮：本地卡片与备份记录空态共用同一回调与禁用条件。
  Widget _backupNowButton(RstarStrings s, {bool compact = false}) {
    return FilledButton.tonal(
      style: compact
          ? FilledButton.styleFrom(
              minimumSize: const Size(0, Tokens.touchTarget),
            )
          : null,
      onPressed: _busy ? null : _backupNow,
      child: Text(s.backupNow),
    );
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
    bool encrypted;
    try {
      encrypted = encryptedHint ?? await rstarPackageEncrypted(path: path);
    } catch (e) {
      _toast('${s.rstarRestoreFailed}：${userError(e, s)}');
      return _restoreNotCommitted;
    }
    String? password;
    if (encrypted) {
      if (!mounted) return _restoreNotCommitted;
      password = await showDialog<String>(
        context: context,
        builder: (_) => _PasswordDialog(cloudHint: cloudPasswordHint),
      );
      if (password == null || !mounted) return _restoreNotCommitted;
    }
    var ticket = '';
    try {
      final preview = await inspectRstarBackup(
        path: path,
        password: password,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      ticket = preview.ticket;
      if (!mounted) {
        await cancelRstarRestore(ticket: ticket);
        ticket = '';
        return _restoreNotCommitted;
      }
      final migrationPreview = preview.migrationPreview;
      if (preview.migrationRequired && migrationPreview != null) {
        final migrated = await showMigrationPreviewDialog(
          context,
          preview: migrationPreview,
          onConfirm: () async {
            await confirmRstarRestore(
              ticket: ticket,
              confirmToken: preview.confirmToken ?? '',
            );
          },
        );
        if (!migrated || !mounted) {
          await cancelRstarRestore(ticket: ticket);
          ticket = '';
          return _restoreNotCommitted;
        }
      }
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.rstarPreviewTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(name, style: Theme.of(ctx).textTheme.titleSmall),
                const SizedBox(height: 8),
                Text(
                  '${s.rstarPreviewDetails}: ${preview.detailCount}'
                  ' · ${s.rstarPreviewPhotos}: ${preview.photoCount}',
                ),
                Text(
                  '${s.rstarPreviewTarget}: '
                  '${preview.targetBookCount} / ${preview.targetDetailCount}',
                ),
                const SizedBox(height: 4),
                Text(
                  preview.rulesInBackup
                      ? rstarPreviewRulesLine(
                          s,
                          overridePresent: preview.ruleOverridePresent,
                          subscriptionCount: preview.ruleSubscriptionCount
                              .toInt(),
                          chinese: s is RstarStringsZh,
                        )
                      : s.rstarPreviewRulesLegacy,
                ),
                if (preview.warnings.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(s.rstarPreviewWarnings),
                  for (final w in preview.warnings) Text('· $w'),
                ],
                const SizedBox(height: 8),
                Text(
                  preview.rulesRestoreMode == RstarRulesRestoreMode.replace
                      ? s.rstarRestoreConfirmWithRules
                      : s.rstarRestoreConfirmLegacy,
                ),
              ],
            ),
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
      if (ok != true || !mounted) {
        await cancelRstarRestore(ticket: ticket);
        ticket = '';
        return _restoreNotCommitted;
      }
      final pending = ticket;
      ticket = '';
      // Q1-C ①：提交前捕获本机联网意图（早于 commitRstarRestore 换库）。
      final intent = await captureRestoreNetworkIntent();
      final noticeKey = await runRecoveryExclusive<String?>(() async {
        final info = await commitRstarRestore(
          ticket: pending,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        syncCurrencySession(info);
        await ensureDb();
        // Q1-C ③：ensureDb() 后只经共享 helper 刷新/比较/回写一次。
        final notice = await finishRestoreNetworkPreference(intent);
        // 恢复提交切了照片代；并发 ensureDb 可能复用恢复前发起的请求，
        // 这里再显式刷新一次，保证缓存指向新代。
        await refreshPhotoPathCacheFromPlatform();
        try {
          // bridge 已在提交内重载并重建快照；这里幂等刷新订阅/规则缓存。
          await reloadSubscriptions();
        } catch (e) {
          debugPrint('[backup] reload subscriptions after restore failed: $e');
        }
        return notice;
      });
      return (ok: true, noticeKey: noticeKey);
    } catch (e) {
      if (ticket.isNotEmpty) {
        try {
          await cancelRstarRestore(ticket: ticket);
        } catch (_) {}
      }
      _toast('${s.rstarRestoreFailed}：${_restoreErrorText(e, s)}');
      return _restoreNotCommitted;
    }
  }

  /// `.db` 缺图预检 + 确认 + 提交恢复；返回是否已提交与 Q1-C 可空 notice key。
  Future<_RestoreCommitResult> _commitDbFromPath({
    required String path,
    required String name,
    required List<String> dirs,
  }) async {
    final s = stringsOf(context);
    try {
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

  /// 从手机文件选择器恢复 `.rstar` 或旧版 `.db`。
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
    final kind = pickedBackupKind(path);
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
      // SAF 副本只服务本次恢复（成功/失败都删）；真实路径不删。
      if (picked.cacheCopy) {
        try {
          final copy = File(path);
          if (await copy.exists()) await copy.delete();
        } catch (_) {
          // 清理失败不改变恢复结果，系统缓存机制会兜底。
        }
      }
      if (mounted) setState(() => _busy = false);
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
      if (record.isCloud) {
        final result = await _restoreCloud(record);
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
          dirs: <String>[
            snap.dir,
            if (snap.legacyDir.isNotEmpty) snap.legacyDir,
          ],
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

  /// 云端记录：下载到恢复临时根 → 预检/确认 → 提交换库；副本 `finally` 删除。
  ///
  /// `.rstar` 不弹通用预确认：下载后统一走 `_commitRstarFromPath` 的规则感知确认；
  /// `.db` 仍保留通用确认。
  Future<_RestoreCommitResult> _restoreCloud(BackupRecord record) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.alipanErrorNetworkDisabled);
      return _restoreNotCommitted;
    }
    if (!record.isRstar) {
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
    }
    final temp = await CloudRestoreTemp.directory();
    final dest = await CloudRestoreTemp.allocate(
      record.isRstar ? 'rstar' : 'db',
    );
    final download =
        widget.downloadCloud ??
        (String fileId, String destPath, {int? expectedSize}) =>
            AlipanClient.download(fileId, destPath, expectedSize: expectedSize);
    try {
      await download(
        record.fileId,
        dest,
        expectedSize: record.sizeBytes > 0 ? record.sizeBytes : null,
      );
      if (!mounted) return _restoreNotCommitted;
      if (record.isRstar) {
        return await _commitRstarFromPath(
          path: dest,
          name: record.name,
          cloudPasswordHint: true,
        );
      }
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
      try {
        final file = File(dest);
        if (await file.exists()) await file.delete();
      } on FileSystemException catch (e) {
        debugPrint('[backup] cleanup failed: $e');
      }
    }
  }

  Future<void> _saveRecord(BackupRecord record) async {
    final s = stringsOf(context);
    final saver = widget.saveFileAs ?? saveBackupFileAs;
    final result = await saver(record.path, record.name);
    if (!mounted) return;
    switch (result) {
      case BackupSaveResult.saved:
        _toast(s.exportSavedFile(record.name));
      case BackupSaveResult.cancelled:
        _toast(s.exportCancelled);
      case BackupSaveResult.failed:
        _toast(s.backupSaveFailed);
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
    setState(() => _busy = true);
    try {
      if (record.isCloud) {
        await AlipanClient.delete(record.fileId);
      } else if (record.isRstar) {
        await BackupService.deleteRstarFile(record.path);
      } else {
        await deleteBackup(
          dir: record.legacy ? snap.legacyDir : snap.dir,
          path: record.path,
        );
      }
      await _refreshAll();
    } catch (e) {
      _toast(userError(e, s, fallback: s.deleteFailed));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---- 自动备份配置 ----

  Future<void> _setAuto(bool value) async {
    final snap = _snap;
    if (snap == null) return;
    final s = stringsOf(context);
    setState(() => _snap = snap.copyWith(auto: value));
    try {
      await setConfig(key: kAutoBackupKey, value: value ? '1' : '0');
    } catch (e) {
      if (!mounted) return;
      setState(() => _snap = snap);
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _pickInterval() async {
    final s = stringsOf(context);
    final snap = _snap;
    if (snap == null) return;
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.backupFreqTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          for (final hours in <int>[24, 72, 168])
            GroupedListTile(
              icon: Icons.schedule,
              title: _freqLabel(s, hours),
              trailing: hours == snap.intervalHours
                  ? const Icon(Icons.check, size: Tokens.iconSm)
                  : null,
              onTap: () => Navigator.of(context).pop<int>(hours),
            ),
        ],
      ),
    );
    if (picked == null) return;
    try {
      await setConfig(key: kAutoBackupIntervalKey, value: '$picked');
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  Future<void> _pickKeep() async {
    final s = stringsOf(context);
    final snap = _snap;
    if (snap == null) return;
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.backupKeep,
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
      await setConfig(key: kAutoBackupKeepKey, value: '$picked');
      await _reload();
    } catch (e) {
      _toast(userError(e, s, fallback: s.settingsSaveFailed));
    }
  }

  String _freqLabel(RstarStrings s, int hours) {
    if (hours == 24) return s.backupFreqDaily;
    if (hours == 72) return s.backupFreqEvery3Days;
    return s.backupFreqWeekly;
  }

  String _sizeText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  List<BackupRecord> _records(BackupSnapshot snap) => buildBackupRecords(
    localBundles: snap.bundles,
    localDbs: snap.files,
    cloudFiles: _cloud?.files ?? const <AlipanFile>[],
    legacyDir: snap.legacyDir,
  );

  String _recordSubtitle(RstarStrings s, BackupRecord record) {
    final parts = <String>[
      record.isCloud ? s.cloudRecordCloud : s.cloudRecordLocal,
      record.isRstar
          ? (record.encrypted == true
                ? s.cloudRecordEncrypted
                : record.encrypted == false
                ? s.backupPlainBadge
                : s.backupRecordBundle)
          : s.backupRecordDbSnapshot,
      if (record.isDb) s.cloudRecordLedgerOnly,
      if (record.legacy) s.cloudRecordLegacy,
      if (record.sizeBytes > 0) _sizeText(record.sizeBytes),
      if (record.detailCount != null) s.backupDetailCount(record.detailCount!),
      if (!record.valid) s.backupFileInvalid,
    ];
    return parts.join(' · ');
  }

  String _cloudEntrySubtitle(RstarStrings s) {
    final cloud = _cloud;
    if (_cloudLoading) return s.cloudReading;
    if (cloud == null) return _cloudError ?? s.backupCloudNotConnected;
    if (!cloud.configured) return s.backupCloudNotConfigured;
    if (cloud.needsReauth) return s.alipanNeedsReauth;
    if (!cloud.connected) return s.backupCloudNotConnected;
    final parts = <String>[s.backupCloudConnected];
    if (cloud.lastError.isNotEmpty) {
      parts.add(
        cloud.lastError.contains('网络') || cloud.lastError.contains('离线')
            ? s.cloudOffline
            : '${s.backupLastErrorTitle}：${cloud.lastError}',
      );
    } else if (cloud.latestMs > 0) {
      parts.add('${s.cloudLatestTitle}：${localMmddHhmm(cloud.latestMs)}');
    } else if (cloud.error.isEmpty) {
      parts.add(s.backupCloudEmpty);
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final snap = _snap;
    if (_loading && snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.drawerBackup)),
        body: ResponsiveBody(
          child: const Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (snap == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.drawerBackup)),
        body: ResponsiveBody(child: _errorBody(s, _error ?? s.loadFailed)),
      );
    }
    final neutral = theme.colorScheme.onSurfaceVariant;
    final records = _records(snap);
    final networkEnabled = NetworkGate.instance.enabled;
    final passwordSubtitle = snap.hasPassword
        ? s.backupPasswordSetOnDevice
        : (snap.passwordError.isNotEmpty
              ? s.backupPasswordInvalidHint
              : s.backupPasswordNotSet);
    return Scaffold(
      appBar: AppBar(title: Text(s.drawerBackup)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            // 升级不可逆说明常驻（ADR-0077）：升级前先备份、旧版拒收新备份、回滚丢新写入。
            AppCard(
              key: const Key('backup-upgrade-notice'),
              padding: const EdgeInsets.all(Tokens.s16),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(Icons.info_outline, size: Tokens.iconMd, color: neutral),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Text(
                      s.backupUpgradeNotice,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: neutral,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: Tokens.s8),
            if (!networkEnabled) ...<Widget>[
              _networkDisabledBanner(s),
              const SizedBox(height: Tokens.s8),
            ],
            // 刷新失败但已有数据：保留旧数据，失败原因单独标出并可重试
            if (_error != null) ...<Widget>[
              _errorBanner(s, _error!),
              const SizedBox(height: Tokens.s8),
            ],
            AppCard(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(s.backupLocalTitle, style: theme.textTheme.titleMedium),
                  const SizedBox(height: Tokens.s4),
                  Text(
                    s.backupLocalHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  const SizedBox(height: Tokens.s8),
                  SelectableText(
                    snap.dir,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  const SizedBox(height: Tokens.s8),
                  GroupedListTile(
                    key: const Key('backup-password-row'),
                    icon: Icons.lock_outline,
                    iconColor: neutral,
                    padding: EdgeInsets.zero,
                    title: s.backupPasswordTitle,
                    subtitle: passwordSubtitle,
                    trailing: snap.hasPassword
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              TextButton(
                                key: const Key('backup-password-action'),
                                onPressed: _busy ? null : _viewPassword,
                                child: Text(s.backupPasswordViewAction),
                              ),
                              PopupMenuButton<String>(
                                key: const Key('backup-password-clear'),
                                enabled: !_busy,
                                onSelected: (value) {
                                  if (value == 'clear') _clearPassword();
                                },
                                itemBuilder: (ctx) => <PopupMenuEntry<String>>[
                                  PopupMenuItem<String>(
                                    value: 'clear',
                                    child: Text(s.backupPasswordClearAction),
                                  ),
                                ],
                              ),
                            ],
                          )
                        : TextButton(
                            key: const Key('backup-password-action'),
                            onPressed: _busy ? null : _setPassword,
                            child: Text(s.backupPasswordSetAction),
                          ),
                  ),
                  const SizedBox(height: Tokens.s8),
                  Wrap(
                    spacing: Tokens.s12,
                    runSpacing: Tokens.s8,
                    children: <Widget>[
                      _backupNowButton(s),
                      OutlinedButton(
                        onPressed: _busy ? null : _restoreFromFile,
                        child: Text(s.backupFromFile),
                      ),
                    ],
                  ),
                  const SizedBox(height: Tokens.s8),
                  Text(
                    snap.lastMs > 0
                        ? '${s.backupLastAt}：${localMmddHhmm(snap.lastMs)}'
                        : s.backupNever,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  const SizedBox(height: Tokens.s4),
                  Text(
                    s.backupFromFileHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                  if (snap.lastError.isNotEmpty &&
                      !isTransientBackupError(snap.lastError)) ...<Widget>[
                    const SizedBox(height: Tokens.s12),
                    _lastErrorRow(s, snap.lastError),
                  ],
                ],
              ),
            ),
            SectionHeader(s.backupAutoTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    icon: Icons.schedule_outlined,
                    iconColor: neutral,
                    title: s.backupAutoTitle,
                    subtitle: s.backupAutoEncryptedHint,
                    trailing: Switch(value: snap.auto, onChanged: _setAuto),
                  ),
                  GroupedListTile(
                    icon: Icons.timer_outlined,
                    iconColor: neutral,
                    title: s.backupFreqTitle,
                    trailing: _valueWithChevron(
                      theme,
                      _freqLabel(s, snap.intervalHours),
                    ),
                    onTap: _pickInterval,
                  ),
                  GroupedListTile(
                    icon: Icons.inventory_2_outlined,
                    iconColor: neutral,
                    title: s.backupKeep,
                    trailing: _valueWithChevron(theme, '${snap.keep}'),
                    onTap: _pickKeep,
                  ),
                ],
              ),
            ),
            SectionHeader(s.backupCloudTitle),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: GroupedListTile(
                key: const Key('backup-cloud-entry'),
                icon: Icons.cloud_outlined,
                iconColor: neutral,
                title: s.backupCloudTitle,
                subtitle: _cloudEntrySubtitle(s),
                showChevron: true,
                onTap: () async {
                  await Navigator.of(context).pushNamed('/cloud');
                  await _refreshAll();
                },
              ),
            ),
            SectionHeader(s.backupListTitle),
            if (records.isEmpty)
              _cloudLoading
                  ? AppCard(
                      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                      child: GroupedListTile(
                        icon: Icons.cloud_outlined,
                        iconColor: neutral,
                        title: s.backupListTitle,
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
                        action: _backupNowButton(s, compact: true),
                      ),
                    )
            else
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                child: Column(
                  children: <Widget>[
                    for (var i = 0; i < records.length; i++) ...<Widget>[
                      if (i > 0)
                        const Divider(
                          height: 1,
                          indent: Tokens.s16,
                          endIndent: Tokens.s16,
                        ),
                      _recordTile(s, records[i], isLatest: i == 0),
                    ],
                  ],
                ),
              ),
            if (_cloudError != null) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              _errorCard(s, '${s.backupCloudTitle}：$_cloudError', _loadCloud),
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

  Widget _recordTile(
    RstarStrings s,
    BackupRecord record, {
    required bool isLatest,
  }) {
    final neutral = Theme.of(context).colorScheme.onSurfaceVariant;
    final cloudBlocked = record.isCloud && !NetworkGate.instance.enabled;
    return GroupedListTile(
      icon: record.isCloud ? Icons.cloud_outlined : Icons.save_outlined,
      iconColor: neutral,
      title: record.createdMs > 0
          ? localMmddHhmm(record.createdMs)
          : record.name,
      subtitle: _recordSubtitle(s, record),
      trailing: isLatest
          ? ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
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
            )
          : PopupMenuButton<String>(
              enabled: !_busy,
              onSelected: (value) {
                if (value == 'restore') _restoreRecord(record);
                if (value == 'save') _saveRecord(record);
                if (value == 'delete') _deleteRecord(record);
              },
              itemBuilder: (ctx) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'restore',
                  enabled: record.valid && !cloudBlocked,
                  child: Text(s.backupRestore),
                ),
                if (!record.isCloud)
                  PopupMenuItem<String>(
                    value: 'save',
                    child: Text(s.backupSaveAs),
                  ),
                // 旧目录只读兼容：可恢复，不提供删除
                if (record.deletable)
                  PopupMenuItem<String>(value: 'delete', child: Text(s.delete)),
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

/// 密码输入/设置弹窗。
///
/// 控制器由弹窗自身持有：`showDialog` 的 Future 在路由退场动画结束前就会
/// 完成，若在调用方立即 dispose，退场中的 TextField 会继续访问已释放的控制器。
class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({this.setMode = false, this.cloudHint = false});

  /// 设置密码（两次输入 + 抄下确认）；false = 恢复时输入密码。
  final bool setMode;

  /// 云端恢复：显示「密码只保存在原手机」提示。
  final bool cloudHint;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final TextEditingController _first = TextEditingController();
  final TextEditingController _second = TextEditingController();
  String _error = '';
  bool _acknowledged = false;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  void _submit() {
    final s = stringsOf(context);
    final value = _first.text;
    if (value.length < kBackupPasswordMinLength) {
      setState(() => _error = s.rstarPasswordTooShort);
      return;
    }
    if (widget.setMode && value != _second.text) {
      setState(() => _error = s.rstarPasswordMismatch);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AlertDialog(
      title: Text(
        widget.setMode ? s.backupPasswordSetTitle : s.rstarPasswordPrompt,
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (widget.cloudHint) ...<Widget>[
              Text(
                s.cloudRestorePasswordHint,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            TextField(
              controller: _first,
              obscureText: true,
              autofocus: true,
              decoration: InputDecoration(
                labelText: widget.setMode
                    ? s.backupPasswordTitle
                    : s.rstarPasswordPrompt,
                helperText: s.rstarPasswordHint,
                errorText: _error.isEmpty ? null : _error,
              ),
            ),
            if (widget.setMode) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              TextField(
                controller: _second,
                obscureText: true,
                decoration: InputDecoration(labelText: s.rstarPasswordConfirm),
              ),
              const SizedBox(height: Tokens.s8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _acknowledged,
                onChanged: (value) =>
                    setState(() => _acknowledged = value ?? false),
                title: Text(
                  s.backupPasswordConfirmCopied,
                  style: theme.textTheme.bodySmall,
                ),
              ),
              Text(
                s.backupPasswordHardHint,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: widget.setMode && !_acknowledged ? null : _submit,
          child: Text(widget.setMode ? s.save : s.backupRestore),
        ),
      ],
    );
  }
}
