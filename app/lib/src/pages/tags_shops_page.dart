// 标签与商家管理（v6）：标签支持颜色，商家支持地址；均软删。
//
// 标签/商家本身早已能参与记账与筛选，但此前没有管理入口，也无法保存颜色/地址。
// 本页只做 CRUD 与展示，不改明细引用关系（软删后历史明细仍保留名称快照）。
library;

import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/empty_state.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 可选标签颜色（与分类调色板同一组色值）。
const List<String> _tagColors = <String>[
  '#E53935',
  '#FB8C00',
  '#FDD835',
  '#43A047',
  '#00ACC1',
  '#1E88E5',
  '#8E24AA',
  '#6D4C41',
];

/// 标签与商家管理页。
class TagsShopsPage extends StatefulWidget {
  /// 创建页面。
  const TagsShopsPage({super.key});

  @override
  State<TagsShopsPage> createState() => _TagsShopsPageState();
}

class _TagsShopsPageState extends State<TagsShopsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 4, vsync: this);
  List<TagDto> _tags = <TagDto>[];
  List<ShopDto> _shops = <ShopDto>[];
  List<TagGroupDto> _tagGroups = <TagGroupDto>[];
  List<ShopGroupDto> _shopGroups = <ShopGroupDto>[];
  int _bookId = 1;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _tabs.addListener(() {
      if (!_tabs.indexIsChanging) setState(() {});
    });
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final info = await ensureDb();
      final tags = await listTags(bookId: info.bookId);
      final shops = await listShops(bookId: info.bookId);
      final tagGroups = await listTagGroups(bookId: info.bookId);
      final shopGroups = await listShopGroups(bookId: info.bookId);
      if (!mounted) return;
      setState(() {
        _bookId = info.bookId;
        _tags = tags;
        _shops = shops;
        _tagGroups = tagGroups;
        _shopGroups = shopGroups;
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

  Future<void> _editTag([TagDto? tag]) async {
    final s = stringsOf(context);
    final name = TextEditingController(text: tag?.name ?? '');
    var color = tag?.color.isNotEmpty == true ? tag!.color : '';
    var groupId = tag?.groupId ?? 0;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(tag == null ? s.addTag : s.tagPickerTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: name,
                  autofocus: true,
                  decoration: InputDecoration(labelText: s.name),
                ),
                const SizedBox(height: Tokens.s12),
                DropdownButtonFormField<int>(
                  initialValue: _tagGroups.any((g) => g.id == groupId)
                      ? groupId
                      : 0,
                  decoration: InputDecoration(labelText: s.groupName),
                  items: <DropdownMenuItem<int>>[
                    DropdownMenuItem<int>(value: 0, child: Text(s.ungrouped)),
                    for (final g in _tagGroups)
                      DropdownMenuItem<int>(value: g.id, child: Text(g.name)),
                  ],
                  onChanged: (int? v) => setDialogState(() => groupId = v ?? 0),
                ),
                const SizedBox(height: Tokens.s12),
                Text(s.tagColor, style: Theme.of(context).textTheme.bodySmall),
                const SizedBox(height: Tokens.s8),
                Wrap(
                  spacing: Tokens.s8,
                  runSpacing: Tokens.s8,
                  children: <Widget>[
                    for (final hex in _tagColors)
                      InkWell(
                        onTap: () => setDialogState(
                          () => color = color == hex ? '' : hex,
                        ),
                        borderRadius: BorderRadius.circular(20),
                        child: Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: _colorOf(hex),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: color == hex
                                  ? Theme.of(context).colorScheme.onSurface
                                  : Colors.transparent,
                              width: 2,
                            ),
                          ),
                          child: color == hex
                              ? const Icon(
                                  Icons.check,
                                  size: 16,
                                  color: Colors.white,
                                )
                              : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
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
    if (saved != true || !mounted) return;
    if (text.isEmpty) return;
    try {
      if (tag == null) {
        await insertTag(
          bookId: _bookId,
          groupId: groupId,
          name: text,
          color: color,
        );
      } else {
        await updateTag(id: tag.id, name: text, color: color);
        await setTagGroup(id: tag.id, groupId: groupId);
      }
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _editShop([ShopDto? shop]) async {
    final s = stringsOf(context);
    final name = TextEditingController(text: shop?.name ?? '');
    final address = TextEditingController(text: shop?.address ?? '');
    var groupId = shop?.groupId ?? 0;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(shop == null ? s.addShop : s.shopPickerTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: name,
                  autofocus: true,
                  decoration: InputDecoration(labelText: s.name),
                ),
                const SizedBox(height: Tokens.s8),
                DropdownButtonFormField<int>(
                  initialValue: _shopGroups.any((g) => g.id == groupId)
                      ? groupId
                      : 0,
                  decoration: InputDecoration(labelText: s.groupName),
                  items: <DropdownMenuItem<int>>[
                    DropdownMenuItem<int>(value: 0, child: Text(s.ungrouped)),
                    for (final g in _shopGroups)
                      DropdownMenuItem<int>(value: g.id, child: Text(g.name)),
                  ],
                  onChanged: (int? v) => setDialogState(() => groupId = v ?? 0),
                ),
                const SizedBox(height: Tokens.s8),
                TextField(
                  controller: address,
                  decoration: InputDecoration(labelText: s.shopAddress),
                ),
              ],
            ),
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
    final addr = address.text.trim();
    name.dispose();
    address.dispose();
    if (saved != true || !mounted || text.isEmpty) return;
    try {
      if (shop == null) {
        await insertShop(
          bookId: _bookId,
          groupId: groupId,
          name: text,
          address: addr,
        );
      } else {
        await updateShop(
          id: shop.id,
          groupId: groupId,
          name: text,
          address: addr,
        );
      }
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _deleteTag(TagDto tag) async {
    final s = stringsOf(context);
    if (!await _confirm('${s.delete} ${tag.name}')) return;
    try {
      await softDeleteTag(id: tag.id);
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _deleteShop(ShopDto shop) async {
    final s = stringsOf(context);
    if (!await _confirm('${s.delete} ${shop.name}')) return;
    try {
      await softDeleteShop(id: shop.id);
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _editGroup({
    required bool tags,
    int id = 0,
    String current = '',
  }) async {
    final s = stringsOf(context);
    final name = TextEditingController(text: current);
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(id == 0 ? s.addGroup : s.editGroup),
        content: TextField(
          controller: name,
          autofocus: true,
          decoration: InputDecoration(labelText: s.groupName),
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
    );
    final text = name.text.trim();
    name.dispose();
    if (saved != true || !mounted || text.isEmpty) return;
    try {
      if (tags) {
        await saveTagGroup(id: id, bookId: _bookId, name: text);
      } else {
        await saveShopGroup(id: id, bookId: _bookId, name: text);
      }
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<void> _deleteGroup({
    required bool tags,
    required int id,
    required String name,
  }) async {
    final s = stringsOf(context);
    if (!await _confirm('${s.delete} $name')) return;
    try {
      if (tags) {
        await deleteTagGroup(id: id);
      } else {
        await deleteShopGroup(id: id);
      }
      await _load();
    } catch (e) {
      if (mounted) _snack(userError(e, s));
    }
  }

  Future<bool> _confirm(String message) async {
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text(message),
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
    return ok == true;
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
      appBar: AppBar(
        title: Text(s.manageTagsShops),
        bottom: TabBar(
          controller: _tabs,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: <Widget>[
            Tab(text: s.tagPickerTitle),
            Tab(text: s.shopPickerTitle),
            Tab(text: '${s.tagPickerTitle} · ${s.groupLabel}'),
            Tab(text: '${s.shopPickerTitle} · ${s.groupLabel}'),
          ],
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(child: Text(_error!))
          : TabBarView(
              controller: _tabs,
              children: <Widget>[
                _tagList(s),
                _shopList(s),
                _groupList(tags: true),
                _groupList(tags: false),
              ],
            ),
      floatingActionButton: FloatingActionButton(
        onPressed: switch (_tabs.index) {
          0 => _editTag,
          1 => _editShop,
          2 => () => _editGroup(tags: true),
          _ => () => _editGroup(tags: false),
        },
        tooltip: switch (_tabs.index) {
          0 => s.addTag,
          1 => s.addShop,
          _ => s.addGroup,
        },
        child: const Icon(Icons.add),
      ),
    );
  }

  Widget _tagList(RstarStrings s) {
    if (_tags.isEmpty) {
      return EmptyState(message: s.tagsEmpty);
    }
    final groupNames = <int, String>{for (final g in _tagGroups) g.id: g.name};
    return ListView.builder(
      itemCount: _tags.length,
      itemBuilder: (context, index) {
        final tag = _tags[index];
        final groupName = groupNames[tag.groupId];
        return ListTile(
          leading: CircleAvatar(
            radius: 10,
            backgroundColor: tag.color.isEmpty
                ? Theme.of(context).colorScheme.outlineVariant
                : _colorOf(tag.color),
          ),
          title: Text(tag.name),
          subtitle: groupName == null || groupName.isEmpty
              ? null
              : Text('${s.groupName}: $groupName'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: s.edit,
                onPressed: () => _editTag(tag),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: s.delete,
                onPressed: () => _deleteTag(tag),
              ),
            ],
          ),
          onTap: () => _editTag(tag),
        );
      },
    );
  }

  Widget _shopList(RstarStrings s) {
    if (_shops.isEmpty) {
      return EmptyState(message: s.shopsEmpty);
    }
    return ListView.builder(
      itemCount: _shops.length,
      itemBuilder: (context, index) {
        final shop = _shops[index];
        final subtitle = <String>[
          if (shop.groupName.isNotEmpty) shop.groupName,
          if (shop.address.isNotEmpty) shop.address,
        ].join(' · ');
        return ListTile(
          leading: const CircleAvatar(child: Icon(Icons.storefront_outlined)),
          title: Text(shop.name),
          subtitle: subtitle.isEmpty ? null : Text(subtitle),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: s.edit,
                onPressed: () => _editShop(shop),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: s.delete,
                onPressed: () => _deleteShop(shop),
              ),
            ],
          ),
          onTap: () => _editShop(shop),
        );
      },
    );
  }

  Widget _groupList({required bool tags}) {
    final s = stringsOf(context);
    final groups = tags
        ? _tagGroups
              .map((g) => (id: g.id, name: g.name))
              .toList(growable: false)
        : _shopGroups
              .map((g) => (id: g.id, name: g.name))
              .toList(growable: false);
    if (groups.isEmpty) {
      return EmptyState(message: s.groupsEmpty);
    }
    return ListView.builder(
      itemCount: groups.length,
      itemBuilder: (context, index) {
        final group = groups[index];
        return ListTile(
          leading: const CircleAvatar(child: Icon(Icons.folder_outlined)),
          title: Text(group.name),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              IconButton(
                icon: const Icon(Icons.edit_outlined),
                tooltip: s.edit,
                onPressed: () =>
                    _editGroup(tags: tags, id: group.id, current: group.name),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: s.delete,
                onPressed: () =>
                    _deleteGroup(tags: tags, id: group.id, name: group.name),
              ),
            ],
          ),
          onTap: () =>
              _editGroup(tags: tags, id: group.id, current: group.name),
        );
      },
    );
  }

  Color _colorOf(String hex) {
    final value = hex.replaceFirst('#', '');
    final normalized = value.length == 3
        ? value.split('').map((c) => '$c$c').join()
        : value;
    return Color(int.parse('FF$normalized', radix: 16));
  }
}
