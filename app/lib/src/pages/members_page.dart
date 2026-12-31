// 成员（借贷对方）管理：名称、默认标记（仅展示并在编辑时保留原值，A15）、头像；任意成员可软删。
//
// 头像只存相对路径（与账单照片同一根目录），显示时再转绝对路径；缺图回退占位。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

/// 新建/编辑成员回调（生产走 bridge；测试注入合成数据）。
typedef MemberSaveCallback = Future<void> Function({
  required int id,
  required String name,
  required bool isDefault,
});

/// 成员管理页。
class MembersPage extends StatefulWidget {
  /// 创建页面。
  const MembersPage({
    super.key,
    this.bookId,
    this.loadMembers,
    this.insertMember,
    this.updateMember,
    this.deleteMember,
    this.setAvatar,
    this.pickAvatar,
  });

  /// 预置账本 id（测试注入；null = 启动时 `ensureDb()`）。
  final int? bookId;

  /// 成员列表加载（null = 调用 bridge `listMembers`）。
  final Future<List<MemberDto>> Function(int bookId)? loadMembers;

  /// 新建成员（null = 调用 bridge `insertMember`）。
  final Future<int> Function({
    required int bookId,
    required String name,
    required bool isDefault,
  })?
  insertMember;

  /// 编辑成员（null = 调用 bridge `updateMember`）。
  final MemberSaveCallback? updateMember;

  /// 软删成员（null = 调用 bridge `softDeleteMember`）。
  final Future<void> Function(int id)? deleteMember;

  /// 设置头像（null = 调用 bridge `setMemberAvatar`）。
  final Future<void> Function(int id, String avatarPath)? setAvatar;

  /// 选取并保存头像（null = `pickAndStorePhoto(camera: false)`）。
  final Future<String?> Function(int bookId)? pickAvatar;

  @override
  State<MembersPage> createState() => _MembersPageState();
}

class _MembersPageState extends State<MembersPage> {
  List<MemberDto> _members = <MemberDto>[];
  int _bookId = 1;
  bool _loading = true;
  String? _error;

  /// 按相对路径缓存头像绝对路径解析 Future，避免列表重建时反复异步闪烁。
  final Map<String, Future<String>> _avatarFutures = <String, Future<String>>{};

  @override
  void initState() {
    super.initState();
    photoPathRevision.addListener(_onPhotoRevisionChanged);
    _load();
  }

  @override
  void dispose() {
    photoPathRevision.removeListener(_onPhotoRevisionChanged);
    _avatarFutures.clear();
    super.dispose();
  }

  void _onPhotoRevisionChanged() {
    if (!mounted) return;
    setState(_avatarFutures.clear);
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final bookId = widget.bookId ?? (await ensureDb()).bookId;
      final loader = widget.loadMembers;
      final members = loader != null
          ? await loader(bookId)
          : await listMembers(bookId: bookId);
      if (!mounted) return;
      setState(() {
        _bookId = bookId;
        _members = members;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = userError(e, s, fallback: s.memberLoadFailed);
      });
    }
  }

  Future<void> _edit([MemberDto? member]) async {
    final result = await showDialog<({String name, bool isDefault})>(
      context: context,
      builder: (dialogContext) => _MemberEditDialog(member: member),
    );
    if (result == null || !mounted) return;
    final text = result.name.trim();
    if (text.isEmpty) return;
    try {
      if (member == null) {
        final insert = widget.insertMember;
        if (insert != null) {
          await insert(
            bookId: _bookId,
            name: text,
            isDefault: result.isDefault,
          );
        } else {
          await insertMember(
            bookId: _bookId,
            name: text,
            isDefault: result.isDefault,
          );
        }
      } else {
        final update = widget.updateMember;
        if (update != null) {
          await update(id: member.id, name: text, isDefault: result.isDefault);
        } else {
          await updateMember(
            id: member.id,
            name: text,
            isDefault: result.isDefault,
          );
        }
      }
      if (!mounted) return;
      await _load();
    } catch (e) {
      if (mounted) {
        final s = stringsOf(context);
        _snack(userError(e, s, fallback: s.memberSaveFailed));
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
      final setAvatar = widget.setAvatar;
      if (action == 'pick') {
        final picker = widget.pickAvatar;
        final path = picker != null
            ? await picker(_bookId)
            : await pickAndStorePhoto(bookId: _bookId, camera: false);
        if (path == null || !mounted) return;
        if (setAvatar != null) {
          await setAvatar(member.id, path);
        } else {
          await setMemberAvatar(id: member.id, avatarPath: path);
        }
      } else {
        if (setAvatar != null) {
          await setAvatar(member.id, '');
        } else {
          await setMemberAvatar(id: member.id, avatarPath: '');
        }
      }
      if (!mounted) return;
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
      final delete = widget.deleteMember;
      if (delete != null) {
        await delete(member.id);
      } else {
        await softDeleteMember(id: member.id);
      }
      if (!mounted) return;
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
      body: ResponsiveBody(
        child: Column(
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
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(Tokens.s24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(_error!, textAlign: TextAlign.center),
                            const SizedBox(height: Tokens.s12),
                            FilledButton.tonal(
                              onPressed: _load,
                              child: Text(s.retry),
                            ),
                          ],
                        ),
                      ),
                    )
                  : _members.isEmpty
                  ? Center(child: Text(s.membersEmpty))
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.s16,
                        Tokens.s4,
                        Tokens.s16,
                        88,
                      ),
                      itemCount: _members.length,
                      itemBuilder: (context, index) {
                        final member = _members[index];
                        return Padding(
                          padding: const EdgeInsets.only(bottom: Tokens.s8),
                          child: AppCard(
                            padding: EdgeInsets.zero,
                            child: ListTile(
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
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _edit,
        tooltip: s.addMember,
        child: const Icon(Icons.add),
      ),
    );
  }

  Widget _avatar(MemberDto member) {
    final s = stringsOf(context);
    final fallback = CircleAvatar(
      child: Icon(member.isDefault ? Icons.person : Icons.person_outline),
    );
    Widget tappable(Widget child) => Semantics(
      button: true,
      label: s.changeAvatar,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _avatarActions(member),
        child: SizedBox(
          width: Tokens.touchTarget,
          height: Tokens.touchTarget,
          child: Center(child: child),
        ),
      ),
    );
    if (member.avatarPath.isEmpty) {
      return tappable(fallback);
    }
    final decodePx = (40 * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(1, 160);
    ImageProvider avatarImage(String path) =>
        ResizeImage.resizeIfNeeded(decodePx, decodePx, FileImage(File(path)));
    final cachedPath = photoAbsolutePathSync(member.avatarPath);
    if (cachedPath != null) {
      return tappable(
        CircleAvatar(
          backgroundImage: avatarImage(cachedPath),
          onBackgroundImageError: (_, _) {},
        ),
      );
    }
    final future = _avatarFutures.putIfAbsent(
      member.avatarPath,
      () => absolutePhotoPath(member.avatarPath),
    );
    return tappable(
      FutureBuilder<String>(
        future: future,
        builder: (context, snapshot) {
          final path = snapshot.data;
          if (path == null) return fallback;
          return CircleAvatar(
            backgroundImage: avatarImage(path),
            onBackgroundImageError: (_, _) {},
          );
        },
      ),
    );
  }
}

/// 新建/编辑成员对话框：自持输入控制器，避免退出动画期间使用已释放控制器。
///
/// A15：移除「默认成员」勾选框；新建传 `isDefault: false`，编辑保留原 `isDefault`。
class _MemberEditDialog extends StatefulWidget {
  const _MemberEditDialog({this.member});

  final MemberDto? member;

  @override
  State<_MemberEditDialog> createState() => _MemberEditDialogState();
}

class _MemberEditDialogState extends State<_MemberEditDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.member?.name ?? '',
  );
  late final bool _isDefault = widget.member?.isDefault ?? false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _name.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _error = stringsOf(context).memberNameEmpty);
      return;
    }
    Navigator.of(context).pop((name: trimmed, isDefault: _isDefault));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(widget.member == null ? s.addMember : s.editMember),
      content: SingleChildScrollView(
        child: TextField(
          controller: _name,
          autofocus: true,
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _submit(),
          decoration: InputDecoration(labelText: s.name, errorText: _error),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        TextButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}
