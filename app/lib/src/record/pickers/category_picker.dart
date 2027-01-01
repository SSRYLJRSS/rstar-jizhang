// 分类选择器 Sheet（UI-04；共享中立模型版）：左列一级组、右列二级分类，跨大类搜索。
//
// 形态（v5 迁移期页面规格，内部文档已清理）：
// - 复用 PickerSheet（safe area / 28dp 顶圆角 / 键盘 inset / 50%～90% 限高），
//   scrollable: false，由 DualPanePicker 自己建立双列与搜索结果滚动；
// - 输入为中立 RecordCategoryGroup/RecordCategory，不依赖 Rust DTO；
// - 搜索跨全部大类，结果行显示「大类 / 小类」；无结果由通用组件给出提示与清除；
// - 点二级分类立即返回 CategoryChoice（中立分类）；
// - 新建一级/二级分类成功后优先由 loadTree 重新拉取；未提供 loadTree 时直接
//   把返回的组/分类插入当前树并选中，不依赖重新加载；首页仍可传 loadTree 重新拉取。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/category_avatar.dart';
import '../../design/components/dual_pane_picker.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../model/record_models.dart';
import '../widgets/record_focus.dart';
import '../../pages/create/category_icon.dart' show categoryIconFor;

/// 分类选择结果（二级分类 + 所属一级组）。
class CategoryChoice {
  /// 创建选择结果。
  const CategoryChoice({required this.groupId, required this.category});

  /// 一级组 id。
  final int groupId;

  /// 二级分类（中立模型）。
  final RecordCategory category;
}

/// 分类选择器：`CategoryPickerSheet.show(context: ..., tree: ..., ...)`。
abstract final class CategoryPickerSheet {
  /// 打开分类选择器，返回选中的二级分类（取消返回 null）。
  ///
  /// [canCreate] 显式决定是否允许新建；未传时按新建回调是否存在判定（与
  /// [loadTree] 解耦）。[onCreateGroup] / [onCreateCategory] 由调用方绑定账本与
  /// 当前记账类型，组件本身不直接访问 bridge；[loadTree] 存在时新建成功后走
  /// 重新拉取（保持首页现有行为），否则把返回的组/分类本地插入当前树。
  static Future<CategoryChoice?> show({
    required BuildContext context,
    required List<RecordCategoryGroup> tree,
    required int groupId,
    required int categoryId,
    required String title,
    bool? canCreate,
    String? manageLabel,
    VoidCallback? onManage,
    Future<List<RecordCategoryGroup>> Function()? loadTree,
    Future<int> Function(String name)? onCreateGroup,
    Future<int> Function(int groupId, String name)? onCreateCategory,
    FocusNode? returnFocus,
    double? minHeightRatio,
    double? maxHeightRatio,
  }) {
    final future = PickerSheet.show<CategoryChoice>(
      context: context,
      title: title,
      scrollable: false,
      minHeightRatio: minHeightRatio ?? Tokens.sheetMinHeightRatio,
      maxHeightRatio: maxHeightRatio ?? Tokens.sheetMaxHeightRatio,
      actions: <Widget>[
        if (manageLabel != null && onManage != null)
          Builder(
            builder: (sheetContext) => TextButton(
              onPressed: () {
                Navigator.of(sheetContext).pop();
                onManage();
              },
              child: Text(manageLabel),
            ),
          ),
      ],
      child: _CategoryPickerBody(
        tree: tree,
        initialGroupId: groupId,
        initialCategoryId: categoryId,
        canCreate: canCreate,
        loadTree: loadTree,
        onCreateGroup: onCreateGroup,
        onCreateCategory: onCreateCategory,
      ),
    );
    return withRecordFocusReturn(future, returnFocus);
  }
}

/// 双列主体：DualPanePicker + 跨组搜索结果过滤 + 搜索行「+」。
class _CategoryPickerBody extends StatefulWidget {
  const _CategoryPickerBody({
    required this.tree,
    required this.initialGroupId,
    required this.initialCategoryId,
    this.canCreate,
    this.loadTree,
    this.onCreateGroup,
    this.onCreateCategory,
  });

  final List<RecordCategoryGroup> tree;
  final int initialGroupId;
  final int initialCategoryId;
  final bool? canCreate;
  final Future<List<RecordCategoryGroup>> Function()? loadTree;
  final Future<int> Function(String name)? onCreateGroup;
  final Future<int> Function(int groupId, String name)? onCreateCategory;

  @override
  State<_CategoryPickerBody> createState() => _CategoryPickerBodyState();
}

class _CategoryPickerBodyState extends State<_CategoryPickerBody> {
  /// 当前分类树（新建后由 loadTree 换新快照，或本地插入新项）。
  late List<RecordCategoryGroup> _tree = widget.tree;

  /// 请求左侧选中的一级组（新建一级后切到新组）。
  late int _initialGroupId = widget.initialGroupId;

  /// 用户当前停留的一级组（菜单「在<当前一级>下新建二级」的目标）。
  int? _activeGroupId;

  /// 当前搜索的跨组命中（空查询时为 null，恢复双列）。
  List<DualPaneSearchHit<RecordCategory>>? _hits;

  /// 最近一次搜索关键字（分类树刷新后据此重算命中）。
  String _query = '';

  bool get _canCreate =>
      widget.canCreate ??
      (widget.onCreateGroup != null || widget.onCreateCategory != null);

  @override
  void initState() {
    super.initState();
    _activeGroupId = _resolveActiveGroupId();
  }

  int? _resolveActiveGroupId() {
    final initial = _initialGroupId;
    for (final g in _tree) {
      if (g.id == initial) {
        // 新建一级后该组可能为空；仍停留在新组，供用户在其下新建二级。
        if (g.categories.isNotEmpty || initial == _initialGroupId) {
          return initial;
        }
      }
    }
    for (final g in _tree) {
      if (g.categories.any((c) => c.id == widget.initialCategoryId)) {
        return g.id;
      }
    }
    for (final g in _tree) {
      if (g.categories.isNotEmpty) return g.id;
    }
    return _tree.isEmpty ? null : _tree.first.id;
  }

  List<DualPaneGroup<RecordCategory>> get _groups =>
      <DualPaneGroup<RecordCategory>>[
        for (final g in _tree)
          DualPaneGroup<RecordCategory>(
            id: g.id,
            title: g.name,
            items: g.categories,
          ),
      ];

  DualPaneGroup<RecordCategory>? get _activeGroup {
    final id = _activeGroupId;
    if (id == null) return null;
    for (final g in _groups) {
      if (g.id == id) return g;
    }
    return null;
  }

  void _onSearchChanged(String query) {
    _query = query;
    final keyword = query.trim().toLowerCase();
    if (keyword.isEmpty) {
      setState(() => _hits = null);
      return;
    }
    setState(() => _hits = _buildHits(keyword));
  }

  List<DualPaneSearchHit<RecordCategory>> _buildHits(String keyword) {
    final hits = <DualPaneSearchHit<RecordCategory>>[];
    for (final group in _groups) {
      for (final item in group.items) {
        if (item.name.toLowerCase().contains(keyword)) {
          hits.add(DualPaneSearchHit<RecordCategory>(group: group, item: item));
        }
      }
    }
    return hits;
  }

  void _recomputeSearchHits() {
    final keyword = _query.trim().toLowerCase();
    _hits = keyword.isEmpty ? null : _buildHits(keyword);
  }

  /// 重新拉取分类树；失败时抛给调用方显示就地错误。
  Future<void> _reloadTree() async {
    final load = widget.loadTree;
    if (load == null) return;
    final tree = await load();
    if (!mounted) return;
    setState(() {
      _tree = tree;
      _ensureActiveGroup();
      _recomputeSearchHits();
    });
  }

  void _ensureActiveGroup() {
    if (_activeGroupId != null && _tree.any((g) => g.id == _activeGroupId)) {
      return;
    }
    _activeGroupId = _resolveActiveGroupId();
  }

  List<RecordCategoryGroup> _withInsertedGroup(
    List<RecordCategoryGroup> tree,
    int id,
    String name,
  ) {
    if (tree.any((g) => g.id == id)) return tree;
    return <RecordCategoryGroup>[
      ...tree,
      RecordCategoryGroup(
        id: id,
        name: name,
        categories: const <RecordCategory>[],
      ),
    ];
  }

  List<RecordCategoryGroup> _withInsertedCategory(
    List<RecordCategoryGroup> tree,
    RecordCategory category,
  ) {
    final index = tree.indexWhere((g) => g.id == category.groupId);
    if (index < 0) return tree;
    final group = tree[index];
    if (group.categories.any((c) => c.id == category.id)) return tree;
    final next = List<RecordCategoryGroup>.of(tree);
    next[index] = group.copyWith(
      categories: <RecordCategory>[...group.categories, category],
    );
    return next;
  }

  RecordCategory? _findCategory(int groupId, int categoryId) {
    for (final g in _tree) {
      if (g.id != groupId) continue;
      for (final c in g.categories) {
        if (c.id == categoryId) return c;
      }
    }
    return null;
  }

  Future<void> _createGroup() async {
    final onCreate = widget.onCreateGroup;
    if (onCreate == null) return;
    final s = stringsOf(context);
    final created = await showDialog<({int id, String name})>(
      context: context,
      builder: (_) => _CreateNameDialog(
        title: s.newGroup,
        hint: s.nameHint,
        validate: (name) {
          if (name.trim().isEmpty) return s.enterName;
          if (_tree.any((g) => g.name == name.trim())) {
            return s.duplicateCategoryName;
          }
          return null;
        },
        onSubmit: onCreate,
      ),
    );
    if (created == null || !mounted) return;
    if (widget.loadTree != null) {
      try {
        await _reloadTree();
      } catch (e) {
        if (!mounted) return;
        _showInlineError(userError(e, s, fallback: s.msgSaveFailed));
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _tree = _withInsertedGroup(_tree, created.id, created.name);
      _initialGroupId = created.id;
      _activeGroupId = created.id;
      _recomputeSearchHits();
    });
  }

  Future<void> _createCategory(DualPaneGroup<RecordCategory> group) async {
    final onCreate = widget.onCreateCategory;
    if (onCreate == null) return;
    final s = stringsOf(context);
    final groupId = group.id as int;
    final created = await showDialog<({int id, String name})>(
      context: context,
      builder: (_) => _CreateNameDialog(
        title: s.newCategory,
        hint: s.nameHint,
        validate: (name) {
          if (name.trim().isEmpty) return s.enterName;
          for (final g in _tree) {
            if (g.categories.any((c) => c.name == name.trim())) {
              return s.duplicateCategoryName;
            }
          }
          return null;
        },
        onSubmit: (name) => onCreate(groupId, name),
      ),
    );
    if (created == null || !mounted) return;
    if (widget.loadTree != null) {
      try {
        await _reloadTree();
      } catch (e) {
        if (!mounted) return;
        _showInlineError(userError(e, s, fallback: s.msgSaveFailed));
        return;
      }
    }
    if (!mounted) return;
    final local = RecordCategory(
      id: created.id,
      groupId: groupId,
      name: created.name,
      style: RecordCategoryStyle(
        icon: categoryIconFor(created.name),
        color: Tokens.categoryColor(created.id),
      ),
    );
    setState(() {
      _tree = _withInsertedCategory(_tree, local);
      _recomputeSearchHits();
    });
    final resolved = _findCategory(groupId, created.id) ?? local;
    // 新建二级分类：直接回填记账页（按新 id，不按列表位置）。
    Navigator.of(context)
        .pop(CategoryChoice(groupId: groupId, category: resolved));
  }

  void _showInlineError(String message) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Semantics(
          liveRegion: true,
          label: message,
          excludeSemantics: true,
          child: Text(message),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(stringsOf(context).cancel),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final active = _activeGroup;
    final hasCreateAction =
        widget.onCreateGroup != null || widget.onCreateCategory != null;
    return DualPanePicker<RecordCategory>(
      groups: _groups,
      titleOf: (RecordCategory c) => c.name,
      idOf: (RecordCategory c) => c.id,
      selectedId: widget.initialCategoryId,
      initialGroupId: _initialGroupId,
      leadingOf: (RecordCategory c) {
        final icon = c.icon ?? Icons.category_outlined;
        final color = c.color ?? Tokens.categoryColor(c.id);
        return CategoryAvatar(icon: icon, color: color);
      },
      onSelected: (DualPaneGroup<RecordCategory> group, RecordCategory item) {
        Navigator.of(context)
            .pop(CategoryChoice(groupId: group.id as int, category: item));
      },
      onSearchChanged: _onSearchChanged,
      searchResults: _hits,
      onGroupSelected: (DualPaneGroup<RecordCategory> group) {
        setState(() => _activeGroupId = group.id as int);
      },
      emptyGroupBuilder: (DualPaneGroup<RecordCategory> group) =>
          _buildEmptyGroup(group, s),
      searchTrailing: _canCreate && hasCreateAction
          ? PopupMenuButton<String>(
              key: const ValueKey<String>('categoryPicker.add'),
              icon: Icon(
                Icons.add,
                size: Tokens.iconLg,
                color: Tokens.accentOf(context),
              ),
              tooltip: s.newCategory,
              onSelected: (value) {
                if (value == 'group') {
                  _createGroup();
                } else if (value == 'category') {
                  final target = _activeGroup;
                  if (target != null) _createCategory(target);
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'group',
                  enabled: widget.onCreateGroup != null,
                  child: Text(s.newGroup),
                ),
                PopupMenuItem<String>(
                  value: 'category',
                  enabled: active != null && widget.onCreateCategory != null,
                  child: Text(
                    active == null
                        ? s.newCategory
                        : s.newCategoryUnder(active.title),
                  ),
                ),
              ],
            )
          : null,
    );
  }

  /// 右列为空：居中提示 + 「新建二级分类」按钮（有新建回调时）。
  Widget _buildEmptyGroup(DualPaneGroup<RecordCategory> group, RstarStrings s) {
    final onCreate = widget.onCreateCategory;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Tokens.s24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              s.noCategoriesInGroup,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: Tokens.textSecondaryOf(context),
              ),
            ),
            if (onCreate != null) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              FilledButton.tonal(
                onPressed: () => _createCategory(group),
                child: Text(s.newCategory),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 单行命名小窗：空名 / 重名就地红字，不关窗；提交失败也留在窗内。
class _CreateNameDialog extends StatefulWidget {
  const _CreateNameDialog({
    required this.title,
    required this.hint,
    required this.validate,
    required this.onSubmit,
  });

  final String title;
  final String hint;

  /// 返回错误文案（null = 通过）。
  final String? Function(String name) validate;

  /// 提交并返回新 id（正数成功；非正错误码转可读文案）；抛异常表示保存失败。
  final Future<int> Function(String name) onSubmit;

  @override
  State<_CreateNameDialog> createState() => _CreateNameDialogState();
}

class _CreateNameDialogState extends State<_CreateNameDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String _createFailureText(int code, RstarStrings s) => switch (code) {
    -1 => s.enterName,
    -2 => s.duplicateCategoryName,
    _ => s.msgSaveFailed,
  };

  Future<void> _submit() async {
    if (_saving) return;
    final s = stringsOf(context);
    final name = _controller.text.trim();
    final invalid = widget.validate(name);
    if (invalid != null) {
      setState(() => _error = invalid);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final id = await widget.onSubmit(name);
      if (!mounted) return;
      if (id <= 0) {
        setState(() {
          _saving = false;
          _error = _createFailureText(id, s);
        });
        return;
      }
      Navigator.of(context).pop((id: id, name: name));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = userError(e, s, fallback: s.msgSaveFailed);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          TextField(
            key: const ValueKey<String>('categoryPicker.nameField'),
            controller: _controller,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(hintText: widget.hint),
          ),
          if (_error != null)
            Semantics(
              liveRegion: true,
              label: _error,
              excludeSemantics: true,
              child: Padding(
                padding: const EdgeInsets.only(top: Tokens.s8),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.error,
                  ),
                ),
              ),
            ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('categoryPicker.nameSave'),
          onPressed: _saving ? null : _submit,
          child: Text(s.save),
        ),
      ],
    );
  }
}
