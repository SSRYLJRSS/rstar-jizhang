// 阿里云盘备份页（WP-23c）：连接（oob + PKCE）、上传、云端列表、恢复、保留份数。
//
// 网络请求全部在 `cloud/alipan.dart`（dart:io）；本地备份/恢复走 bridge。
// 凭据填应用自己的 client_id（开放平台），token 仅存本机（ADR-0019 D5）。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../backup_service.dart';
import '../cloud/alipan.dart';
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

/// 阿里云盘备份页。
class CloudPage extends StatefulWidget {
  /// 创建云盘页。
  const CloudPage({super.key});

  @override
  State<CloudPage> createState() => _CloudPageState();
}

class _CloudPageState extends State<CloudPage> {
  bool _connected = false;
  bool _busy = false;
  bool _auto = false;
  int _keep = 5;
  List<AlipanFile> _files = const <AlipanFile>[];
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _reload() async {
    try {
      // 历史遗留的待交换码一律丢弃：每次连接都走一次全新的授权会话，
      // 避免旧 code 配新 verifier 导致 InvalidCode（授权只有一次机会）。
      await PlatformChannel.takePendingAuthCode();
      final connected = await AlipanClient.connected();
      final auto = await getConfig(key: kAlipanAuto);
      final keep = int.tryParse(await getConfig(key: kAlipanKeep)) ?? 5;
      var files = <AlipanFile>[];
      if (connected) {
        files = await AlipanClient.listFiles();
      }
      if (!mounted) return;
      setState(() {
        _connected = connected;
        _auto = auto == '1';
        _keep = keep;
        _files = files;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = errorText(e));
    }
  }

  Future<void> _connect() async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      // 先注册回调，再打开授权页；凭据为应用内置，用户只看登录/授权页
      final wait = PlatformChannel.waitAuthCode();
      final session = await AlipanClient.beginAuth();
      if (!await PlatformChannel.startAlipanAuth(
        session.url,
        state: session.state,
      )) {
        throw AlipanException('无法打开授权页');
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

  Future<void> _uploadNow() async {
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      var list = await listBackups(dir: await BackupService.backupDir());
      if (list.isEmpty) {
        await BackupService.createNow();
        list = await listBackups(dir: await BackupService.backupDir());
      }
      if (list.isEmpty) throw AlipanException('本地没有可上传的备份');
      await AlipanClient.upload(list.first.path, name: list.first.name);
      await AlipanClient.prune(_keep);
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
    try {
      final dir = await BackupService.backupDir();
      final name = 'rstar-cloud-${DateTime.now().millisecondsSinceEpoch}.db';
      final dest = File('$dir${Platform.pathSeparator}$name').path;
      await AlipanClient.download(
        f.fileId,
        dest,
        expectedSize: f.size > 0 ? f.size : null,
      );
      await restoreBackup(
        dirs: <String>[dir],
        path: dest,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      await ensureDb();
      await _reload();
      // 云端快照只用于本次恢复：落盘副本用完即删（恢复前安全副本由 Rust 侧保留）
      try {
        await File(dest).delete();
      } on FileSystemException catch (e) {
        debugPrint('[alipan] cleanup failed: $e');
      }
      _toast(s.backupRestoreDone);
    } catch (e) {
      _toast('${s.backupRestoreFailed}：${errorText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(AlipanFile f) async {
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
    if (mounted) setState(() => _connected = false);
    await _reload();
  }

  Future<void> _pickKeep() async {
    final s = stringsOf(context);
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
              trailing:
                  n == _keep ? const Icon(Icons.check, size: Tokens.iconSm) : null,
              onTap: () => Navigator.of(context).pop<int>(n),
            ),
        ],
      ),
    );
    if (picked == null) return;
    await setConfig(key: kAlipanKeep, value: '$picked');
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
            child: Text(s.backupCloudTitle, style: theme.textTheme.headlineLarge),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ),
          if (!_connected) ...<Widget>[
            AppCard(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(s.backupCloudNotConnected, style: theme.textTheme.titleMedium),
                  const SizedBox(height: Tokens.s8),
                  Text(
                    s.backupCloudBuiltinHint,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s16),
                  FilledButton(
                    onPressed: _busy ? null : _connect,
                    child: Text(s.backupCloudConnect),
                  ),
                ],
              ),
            ),
          ] else ...<Widget>[
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  GroupedListTile(
                    icon: Icons.cloud_done_outlined,
                    title: s.backupCloudConnected,
                    subtitle: s.backupCloudTitle,
                  ),
                  GroupedListTile(
                    icon: Icons.cloud_upload_outlined,
                    title: s.backupCloudUploadNow,
                    showChevron: true,
                    onTap: _busy ? null : _uploadNow,
                  ),
                  GroupedListTile(
                    icon: Icons.sync_outlined,
                    title: s.backupCloudAuto,
                    trailing: Switch(
                      value: _auto,
                      onChanged: (v) async {
                        setState(() => _auto = v);
                        await setConfig(key: kAlipanAuto, value: v ? '1' : '0');
                      },
                    ),
                  ),
                  GroupedListTile(
                    icon: Icons.inventory_2_outlined,
                    title: s.backupCloudKeep,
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
                  GroupedListTile(
                    icon: Icons.link_off,
                    title: s.backupCloudDisconnect,
                    onTap: _disconnect,
                  ),
                ],
              ),
            ),
            SectionHeader(s.backupCloudList),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  if (_files.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(Tokens.s16),
                      child: Text(
                        s.backupCloudEmpty,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    for (final f in _files)
                      GroupedListTile(
                        icon: Icons.cloud_outlined,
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
}
