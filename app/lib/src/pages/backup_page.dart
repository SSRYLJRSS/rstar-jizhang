// 数据备份与恢复页（WP-23b；UI-10 统一次级页面）：本地快照 + 自动备份 + 阿里云盘入口。
//
// 备份/恢复/删除全部走 bridge（Rust）；本页只做列表、确认弹窗与 SAF 另存。
// 规格：docs/ui-spec/07-spec-settings-admin.md §8；ADR-0019。
//
// 状态口径：时间/位置/份数/自动开关全部来自真实读取；首次加载完成前不显示
// 「从未备份」（避免用假空态冒充真实结果）；最近一次自动备份失败会保留原因并提供重试。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../backup_service.dart';
import '../cloud/cloud_restore.dart';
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

/// 备份页数据快照（生产由本地目录 + 配置组装；测试注入合成数据）。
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
  });

  /// 当前备份目录。
  final String dir;

  /// 旧品牌备份目录（空 = 不存在）。
  final String legacyDir;

  /// 备份记录（新目录 + 旧目录，时间倒序）。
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

  /// 本地 `.rstar` 加密备份（只读文件元数据）。
  final List<RstarFileInfo> bundles;

  /// 复制并覆盖自动备份开关（乐观更新用）。
  BackupSnapshot copyWith({bool? auto}) => BackupSnapshot(
    dir: dir,
    legacyDir: legacyDir,
    files: files,
    auto: auto ?? this.auto,
    intervalHours: intervalHours,
    keep: keep,
    lastMs: lastMs,
    lastError: lastError,
    bundles: bundles,
  );
}

/// 快照读取（null = bridge + 本地配置；测试注入）。
typedef BackupSnapshotLoader = Future<BackupSnapshot> Function();

/// 数据备份与恢复页。
class BackupPage extends StatefulWidget {
  /// 创建备份页。
  const BackupPage({super.key, this.loadSnapshot, this.createBackup});

  /// 快照读取（null = 生产实现）。
  final BackupSnapshotLoader? loadSnapshot;

  /// 立即备份（null = `BackupService.createNow`）。
  final Future<void> Function()? createBackup;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  BackupSnapshot? _snap;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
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
        _error = errorText(e);
        _loading = false;
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 立即备份：先选是否加密，再生成 `.rstar`（默认扩展名）。
  Future<void> _backupNow() async {
    if (_busy) return;
    final s = stringsOf(context);
    String? password;
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupModeTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.lock_outline),
              title: Text(s.rstarCreate),
              subtitle: Text(s.backupModePasswordHint),
              onTap: () => Navigator.of(ctx).pop('password'),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.lock_open_outlined),
              title: Text(s.backupPlain),
              subtitle: Text(s.backupModePlainHint),
              onTap: () => Navigator.of(ctx).pop('plain'),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    if (mode == 'password') {
      password = await _askRstarPassword(s, confirm: true);
      if (password == null || !mounted) return;
    } else {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.backupPlain),
          content: Text(s.backupPlainWarning),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.backupNow),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      final create = widget.createBackup;
      if (create != null) {
        await create();
      } else {
        await BackupService.createRstarNow(password: password);
      }
      await _reload();
      _toast(s.rstarBackupDone);
    } catch (e) {
      _toast('${s.backupFailed}：${errorText(e)}');
      await _reload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 「立即备份」按钮：本地卡片与备份记录空态共用同一回调与禁用条件。
  ///
  /// [compact] 只改尺寸（空态内嵌用），不改行为，避免两处入口各自接线后漂移。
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

  /// 口令输入弹窗；创建时二次确认。
  Future<String?> _askRstarPassword(
    RstarStrings s, {
    required bool confirm,
  }) async {
    final first = TextEditingController();
    final second = TextEditingController();
    var error = '';
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(confirm ? s.rstarPasswordTitle : s.rstarPasswordPrompt),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: first,
                obscureText: true,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: confirm
                      ? s.rstarPasswordTitle
                      : s.rstarPasswordPrompt,
                  helperText: s.rstarPasswordHint,
                  errorText: error.isEmpty ? null : error,
                ),
              ),
              if (confirm) ...<Widget>[
                const SizedBox(height: 12),
                TextField(
                  controller: second,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: s.rstarPasswordConfirm,
                  ),
                ),
              ],
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () {
                final pwd = first.text;
                if (pwd.length < 8) {
                  setLocal(() => error = s.rstarPasswordTooShort);
                  return;
                }
                if (confirm && pwd != second.text) {
                  setLocal(() => error = s.rstarPasswordMismatch);
                  return;
                }
                Navigator.of(ctx).pop(pwd);
              },
              child: Text(confirm ? s.rstarCreate : s.backupRestore),
            ),
          ],
        ),
      ),
    );
    first.dispose();
    second.dispose();
    return result;
  }

  /// 预检 → 确认 → 提交 `.rstar` 整库恢复；按包实际加密态决定是否弹口令。
  Future<void> _restoreRstar(RstarFileInfo f) async {
    if (_busy) return;
    final s = stringsOf(context);
    bool encrypted;
    try {
      encrypted = f.encrypted ?? await rstarPackageEncrypted(path: f.path);
    } catch (e) {
      _toast('${s.backupFromFileInvalid}：${errorText(e)}');
      return;
    }
    String? password;
    if (encrypted) {
      password = await _askRstarPassword(s, confirm: false);
      if (password == null || !mounted) return;
    }
    setState(() => _busy = true);
    var ticket = '';
    try {
      await runRecoveryExclusive(() async {
        final preview = await inspectRstarBackup(
          path: f.path,
          password: password,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        ticket = preview.ticket;
        if (!mounted) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(s.rstarPreviewTitle),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(f.name, style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(
                    '${s.rstarPreviewDetails}: ${preview.detailCount}'
                    ' · ${s.rstarPreviewPhotos}: ${preview.photoCount}',
                  ),
                  Text(
                    '${s.rstarPreviewTarget}: '
                    '${preview.targetBookCount} / ${preview.targetDetailCount}',
                  ),
                  if (preview.warnings.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(s.rstarPreviewWarnings),
                    for (final w in preview.warnings) Text('· $w'),
                  ],
                  if (preview.targetExists) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(s.rstarRestoreConfirm),
                  ],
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
          return;
        }
        await commitRstarRestore(
          ticket: ticket,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        ticket = '';
        await ensureDb();
        // 恢复提交切了照片代；并发 ensureDb 可能复用恢复前发起的请求，
        // 这里再显式刷新一次，保证缓存指向新代。
        await refreshPhotoPathCacheFromPlatform();
        await _reload();
        _toast(s.rstarRestoreDone);
      });
    } catch (e) {
      if (ticket.isNotEmpty) {
        try {
          await cancelRstarRestore(ticket: ticket);
        } catch (_) {}
      }
      _toast('${s.rstarRestoreFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveRstar(RstarFileInfo f) async {
    final s = stringsOf(context);
    final ok = await PlatformChannel.saveFileAs(f.path, f.name);
    if (!ok && mounted) _toast(s.backupFailed);
  }

  Future<void> _deleteRstar(RstarFileInfo f) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.purgeConfirmBody(f.name)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await BackupService.deleteRstarFile(f.path);
      await _reload();
    } catch (e) {
      _toast('${s.deleteFailed}：${errorText(e)}');
    }
  }

  /// 从手机文件选择器恢复 `.rstar` 或旧版 `.db`。
  Future<void> _restoreFromFile() async {
    final snap = _snap;
    if (snap == null || _busy) return;
    final s = stringsOf(context);
    final picked = await PlatformChannel.pickFile();
    if (!mounted) return;
    if (picked.cancelled) return;
    if (picked.path == null) {
      _toast(s.backupFromFileInvalid);
      return;
    }
    final path = picked.path!;
    final lower = path.toLowerCase();
    if (lower.endsWith('.rstar')) {
      await _restoreRstar(
        RstarFileInfo(
          path: path,
          name: picked.name.isEmpty ? path.split('/').last : picked.name,
          sizeBytes: 0,
          createdMs: 0,
        ),
      );
      return;
    }
    if (!lower.endsWith('.db')) {
      _toast(s.backupFromFileInvalid);
      return;
    }
    setState(() => _busy = true);
    try {
      final support = await getApplicationSupportDirectory();
      await runRecoveryExclusive(() async {
        // restore_backup 只接受备份根目录内的文件：先复制进私有备份目录
        final name = 'rstar-import-${DateTime.now().millisecondsSinceEpoch}.db';
        final dest = '${snap.dir}${Platform.pathSeparator}$name';
        await File(path).copy(dest);
        // `.db` 不含照片：恢复前预检引用/缺失，缺失不阻断但必须提示「仅账本」。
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
          dirs: <String>[snap.dir],
          path: dest,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        await ensureDb();
        await _reload();
        _toast(s.backupRestoreDone);
      });
    } catch (e) {
      _toast('${s.backupRestoreFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore(BackupFileDto f) async {
    final snap = _snap;
    if (snap == null) return;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupRestore),
        content: Text('${f.name}\n\n${s.backupRestoreConfirm}'),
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
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final support = await getApplicationSupportDirectory();
      await runRecoveryExclusive(() async {
        // `.db` 不含照片：恢复前预检引用/缺失，缺失不阻断但必须提示「仅账本」。
        final check = await precheckSnapshotPhotos(
          dbPath: f.path,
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
          // 安全副本写第一个目录；旧品牌目录只读兼容。
          dirs: <String>[
            snap.dir,
            if (snap.legacyDir.isNotEmpty) snap.legacyDir,
          ],
          path: f.path,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );
        await ensureDb();
        await _reload();
        _toast(s.backupRestoreDone);
      });
    } catch (e) {
      _toast('${s.backupRestoreFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveAs(BackupFileDto f) async {
    final s = stringsOf(context);
    final ok = await PlatformChannel.saveFileAs(f.path, f.name);
    if (!ok && mounted) _toast(s.backupFailed);
  }

  Future<void> _delete(BackupFileDto f) async {
    final snap = _snap;
    if (snap == null) return;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.purgeConfirmBody(f.name)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await deleteBackup(dir: snap.dir, path: f.path);
      await _reload();
    } catch (e) {
      _toast('${s.deleteFailed}：${errorText(e)}');
    }
  }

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
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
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
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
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
      _toast('${s.settingsSaveFailed}：${errorText(e)}');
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
            child: Text(s.drawerBackup, style: theme.textTheme.headlineLarge),
          ),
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
                const SizedBox(height: Tokens.s12),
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
          SectionHeader(s.rstarBackupTitle),
          AppCard(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(s.rstarBackupHint, style: theme.textTheme.bodySmall),
                if (snap.bundles.isEmpty) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(
                    s.rstarEmpty,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ] else ...<Widget>[
                  const SizedBox(height: Tokens.s8),
                  for (final b in snap.bundles)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        b.encrypted == false
                            ? Icons.lock_open_outlined
                            : Icons.lock_outline,
                        color: neutral,
                      ),
                      title: Text(b.name),
                      subtitle: Text(
                        '${localMmddHhmm(b.createdMs)} · ${_sizeText(b.sizeBytes)}'
                        ' · ${b.encrypted == false ? s.backupPlainBadge : s.backupEncryptedBadge}',
                      ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (v) {
                          if (v == 'restore') _restoreRstar(b);
                          if (v == 'save') _saveRstar(b);
                          if (v == 'delete') _deleteRstar(b);
                        },
                        itemBuilder: (ctx) => <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(
                            value: 'restore',
                            child: Text(s.backupRestore),
                          ),
                          PopupMenuItem<String>(
                            value: 'save',
                            child: Text(s.backupSaveAs),
                          ),
                          PopupMenuItem<String>(
                            value: 'delete',
                            child: Text(s.delete),
                          ),
                        ],
                      ),
                    ),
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
                  subtitle: s.backupAutoHint,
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
          SectionHeader(s.backupListTitle),
          if (snap.files.isEmpty)
            AppCard(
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
                  for (final f in snap.files)
                    GroupedListTile(
                      icon: Icons.save_outlined,
                      iconColor: neutral,
                      title: f.name,
                      subtitle: _fileSubtitle(s, f),
                      trailing: PopupMenuButton<String>(
                        onSelected: (v) {
                          if (v == 'restore') _restore(f);
                          if (v == 'save') _saveAs(f);
                          if (v == 'delete') _delete(f);
                        },
                        itemBuilder: (ctx) => <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(
                            value: 'restore',
                            enabled: f.valid,
                            child: Text(s.backupRestore),
                          ),
                          PopupMenuItem<String>(
                            value: 'save',
                            child: Text(s.backupSaveAs),
                          ),
                          // 旧品牌目录只读兼容：可恢复/另存，不提供删除
                          if (!f.legacy)
                            PopupMenuItem<String>(
                              value: 'delete',
                              child: Text(s.delete),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          SectionHeader(s.backupCloudTitle),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: GroupedListTile(
              icon: Icons.cloud_outlined,
              iconColor: neutral,
              title: s.backupCloudTitle,
              showChevron: true,
              onTap: () async {
                await Navigator.of(context).pushNamed('/cloud');
                await _reload();
              },
            ),
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(Tokens.s24),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }

  /// 备份记录副标题：时间 · 大小 · 笔数；不可恢复文件明确标出。
  String _fileSubtitle(RstarStrings s, BackupFileDto f) {
    final parts = <String>[
      localMmddHhmm(f.createdMs),
      _sizeText(f.sizeBytes),
      s.backupDetailCount(f.detailCount),
      if (!f.valid) s.backupFileInvalid,
    ];
    return parts.join(' · ');
  }

  /// 右侧「值 + chevron」。
  Widget _valueWithChevron(ThemeData theme, String value) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          value,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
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
  Widget _errorBanner(RstarStrings s, String message) {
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
