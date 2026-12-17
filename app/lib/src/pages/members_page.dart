// 成员（借贷对方）管理：名称、默认成员（可编辑）、头像；任意成员可软删。
//
// 头像只存相对路径（与账单照片同一根目录），显示时再转绝对路径；缺图回退占位。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../rust/api.dart';

/// 成员管理页。
class MembersPage extends StatefulWidget {
  /// 创建页面。
  const MembersPage({super.key});

  @override
  State<MembersPage> createState() => _MembersPageState();
}

class _MembersPageState extends State<MembersPage> {
  List<MemberDto> _members = <MemberDto>[];
  int _bookId = 1;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info = await ensureDb();
      final members = await listMembers(bookId: info.bookId);
      if (!mounted) return;
      setState(() {
        _bookId = info.bookId;
        _members = members;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = userError(e, s, fallback: s.loadFailed);
      });
    }
  }

  Future<void> _edit([MemberDto? member]) async {
    final s = stringsOf(context);
    final name = TextEditingController(text: member?.name ?? '');
    var isDefault = member?.isDefault ?? false;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(member == null ? s.addMember : s.editMember),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: name,
                autofocus: true,
                decoration: InputDecoration(labelText: s.name),
              ),
              const SizedBox(height: Tokens.s8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: isDefault,
                title: Text(s.defaultMember),
                onChanged: (bool? v) =>
                    setDialogState(() => isDefault = v ?? false),
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.save),
            ),
          ],
        ),
      ),
    );
    final text = name.text.trim();
    name.dispose();
    if (saved != true || !mounted || text.isEmpty) return;
    try {
      if (member == null) {
        await insertMember(bookId: _bookId, name: text, isDefault: isDefault);
      } else {
        await updateMember(id: member.id, name: text, isDefault: isDefault);
      }
      await _load();
    } catch (e) {
      if (mounted) {
        final s = stringsOf(context);
        _snack(userError(e, s, fallback: s.msgSaveFailed));
      }
    }
  }

  Future<void> _avatarActions(MemberDto member) async {
    final s = stringsOf(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(s.changeAvatar),
              onTap: () => Navigator.of(sheetContext).pop('pick'),
            ),
            if (member.avatarPath.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.person_off_outlined),
                title: Text(s.removeAvatar),
                onTap: () => Navigator.of(sheetContext).pop('remove'),
              ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    try {
      if (action == 'pick') {
        final path = await pickAndStorePhoto(bookId: _bookId, camera: false);
        if (path == null) return;
        await setMemberAvatar(id: member.id, avatarPath: path);
      } else {
        await setMemberAvatar(id: member.id, avatarPath: '');
      }
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _delete(MemberDto member) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text('${s.delete} ${member.name}'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await softDeleteMember(id: member.id);
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s, fallback: s.msgDeleteFailed));
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.manageMembers)),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.membersPageHint,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(child: Text(_error!))
                : _members.isEmpty
                ? Center(child: Text(s.membersEmpty))
                : ListView.builder(
                    itemCount: _members.length,
                    itemBuilder: (context, index) {
                      final member = _members[index];
                      return ListTile(
                        leading: _avatar(member),
                        title: Text(member.name),
                        subtitle: member.isDefault
                            ? Text(s.defaultMember)
                            : null,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            IconButton(
                              icon: const Icon(Icons.edit_outlined),
                              tooltip: s.edit,
                              onPressed: () => _edit(member),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: s.delete,
                              onPressed: () => _delete(member),
                            ),
                          ],
                        ),
                        onTap: () => _edit(member),
                      );
                    },
                  ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _edit,
        tooltip: s.addMember,
        child: const Icon(Icons.add),
      ),
    );
  }

  Widget _avatar(MemberDto member) {
    final fallback = CircleAvatar(
      child: Icon(member.isDefault ? Icons.person : Icons.person_outline),
    );
    if (member.avatarPath.isEmpty) {
      return GestureDetector(
        onTap: () => _avatarActions(member),
        child: fallback,
      );
    }
    return GestureDetector(
      onTap: () => _avatarActions(member),
      child: FutureBuilder<String>(
        future: absolutePhotoPath(member.avatarPath),
        builder: (context, snapshot) {
          final path = snapshot.data;
          if (path == null) return fallback;
          return CircleAvatar(
            backgroundImage: FileImage(File(path)),
            onBackgroundImageError: (_, _) {},
          );
        },
      ),
    );
  }
}
