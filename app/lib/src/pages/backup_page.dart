// 数据备份与恢复页（WP-23b）：本地快照 + 自动备份 + 阿里云盘入口。
//
// 备份/恢复/删除全部走 bridge（Rust）；本页只做列表、确认弹窗与 SAF 另存。
// 规格：docs/ui-spec/07-spec-settings-admin.md §8；ADR-0019。
library;

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../rust/api.dart';

/// 数据备份与恢复页。
class BackupPage extends StatefulWidget {
  /// 创建备份页。
  const BackupPage({super.key});

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  List<BackupFileDto> _backups = const <BackupFileDto>[];
  String _dir = '';
  String _legacyDir = '';
  bool _auto = false;
  int _interval = 24;
  int _keep = 5;
  int _lastMs = 0;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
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
      final auto = await getConfig(key: kAutoBackupKey);
      final interval = int.tryParse(
            await getConfig(key: kAutoBackupIntervalKey),
          ) ??
          24;
      final keep = int.tryParse(await getConfig(key: kAutoBackupKeepKey)) ?? 5;
      var last = int.tryParse(await getConfig(key: kBackupLastMsKey)) ?? 0;
      // 恢复旧快照会带回旧的 last_ms（甚至为空）→ 回落到最新备份的创建时间
      if (last == 0 && list.isNotEmpty) last = list.first.createdMs;
      if (!mounted) return;
      setState(() {
        _dir = dir;
        _legacyDir = legacy;
        _backups = list;
        _auto = auto == '1';
        _interval = interval;
        _keep = keep;
        _lastMs = last;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = errorText(e));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _backupNow() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      await BackupService.createNow();
      await _reload();
      _toast(s.backupDone);
    } catch (e) {
      _toast('${s.backupFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore(BackupFileDto f) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.backupRestore),
        content: Text(s.backupRestoreConfirm),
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
      await restoreBackup(
        dirs: <String>[
          _dir,
          if (_legacyDir.isNotEmpty) _legacyDir,
        ],
        path: f.path,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      await ensureDb();
      await _reload();
      _toast(s.backupRestoreDone);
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
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.delete),
        content: Text(f.name),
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
      await deleteBackup(dir: _dir, path: f.path);
      await _reload();
    } catch (e) {
      _toast('${s.deleteFailed}：$e');
    }
  }

  Future<void> _setAuto(bool value) async {
    setState(() => _auto = value);
    await setConfig(key: kAutoBackupKey, value: value ? '1' : '0');
  }

  Future<void> _pickInterval() async {
    final s = stringsOf(context);
    final picked = await PickerSheet.show<int>(
      context: context,
      title: s.backupAutoTitle,
      child: ListView(
        shrinkWrap: true,
        children: <Widget>[
          for (final hours in <int>[24, 72, 168])
            GroupedListTile(
              icon: Icons.schedule,
              title: hours == 24
                  ? s.backupFreqDaily
                  : (hours == 72 ? s.backupFreqEvery3Days : s.backupFreqWeekly),
              trailing: hours == _interval
                  ? const Icon(Icons.check, size: Tokens.iconSm)
                  : null,
              onTap: () => Navigator.of(context).pop<int>(hours),
            ),
        ],
      ),
    );
    if (picked == null) return;
    await setConfig(key: kAutoBackupIntervalKey, value: '$picked');
    await _reload();
  }

  Future<void> _pickKeep() async {
    final s = stringsOf(context);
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
              trailing:
                  n == _keep ? const Icon(Icons.check, size: Tokens.iconSm) : null,
              onTap: () => Navigator.of(context).pop<int>(n),
            ),
        ],
      ),
    );
    if (picked == null) return;
    await setConfig(key: kAutoBackupKeepKey, value: '$picked');
    await _reload();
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
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Text(
                _error!,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          AppCard(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(s.backupLocalTitle, style: theme.textTheme.titleMedium),
                const SizedBox(height: Tokens.s4),
                Text(
                  s.backupLocalHint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s8),
                SelectableText(
                  _dir,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s12),
                Row(
                  children: <Widget>[
                    FilledButton.tonal(
                      onPressed: _busy ? null : _backupNow,
                      child: Text(s.backupNow),
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: Text(
                        _lastMs > 0
                            ? '${s.backupLastAt}：${localMmddHhmm(_lastMs)}'
                            : s.backupNever,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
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
                  title: s.backupAutoTitle,
                  subtitle: s.backupAutoHint,
                  trailing: Switch(value: _auto, onChanged: _setAuto),
                ),
                GroupedListTile(
                  icon: Icons.timer_outlined,
                  title: s.backupFreqDaily,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _interval == 24
                            ? s.backupFreqDaily
                            : (_interval == 72
                                ? s.backupFreqEvery3Days
                                : s.backupFreqWeekly),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const Icon(Icons.chevron_right, size: Tokens.iconSm),
                    ],
                  ),
                  onTap: _pickInterval,
                ),
                GroupedListTile(
                  icon: Icons.inventory_2_outlined,
                  title: s.backupKeep,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '$_keep',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const Icon(Icons.chevron_right, size: Tokens.iconSm),
                    ],
                  ),
                  onTap: _pickKeep,
                ),
              ],
            ),
          ),
          SectionHeader(s.backupListTitle),
          if (_backups.isEmpty)
            AppCard(
              padding: const EdgeInsets.all(Tokens.s24),
              child: Center(
                child: Text(
                  s.backupEmpty,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            )
          else
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  for (final f in _backups)
                    GroupedListTile(
                      icon: Icons.save_outlined,
                      title: f.name,
                      subtitle:
                          '${localMmddHhmm(f.createdMs)} · ${_sizeText(f.sizeBytes)} · ${f.detailCount} 笔',
                      trailing: PopupMenuButton<String>(
                        onSelected: (v) {
                          if (v == 'restore') _restore(f);
                          if (v == 'save') _saveAs(f);
                          if (v == 'delete') _delete(f);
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
              title: s.backupCloudTitle,
              subtitle: s.backupCloudNotConnected,
              showChevron: true,
              onTap: () async {
                await Navigator.of(context).pushNamed('/cloud');
                await _reload();
              },
            ),
          ),
        ],
      ),
    );
  }
}
