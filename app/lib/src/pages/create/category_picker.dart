// 分类选择器 Sheet（UI-04）：左列一级组、右列二级分类，跨大类搜索。
//
// 形态（docs/ui-migration-v5/02-page-specs.md §3.3）：
// - 复用 PickerSheet（safe area / 28dp 顶圆角 / 键盘 inset / 50%～90% 限高），
//   scrollable: false，由 DualPanePicker 自己建立双列与搜索结果滚动；
// - 左列一级大类、右列二级小类，两列独立滚动；当前大类有选中态；
// - 搜索跨全部大类，结果行显示「大类 / 小类」；无结果由通用组件给出提示与清除；
// - 点二级分类立即返回同一分类 id（连同所属大类），页面据此只更新分类字段；
// - 搜索行右侧「+」可新建一级 / 二级分类（B2）：新建后重拉分类树并按新 id
//   选中；新建二级直接回填记账页，新建一级停留在选择器并切到新组空态。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/category_avatar.dart';
import '../../design/components/dual_pane_picker.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../category_style.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 分类选择结果（二级分类 + 所属一级组）。
class CategoryChoice {
  /// 创建选择结果。
  const CategoryChoice({required this.groupId, required this.category});

  /// 一级组 id。
  final int groupId;

  /// 二级分类。
  final CategoryDto category;
}

/// 分类选择器：`CategoryPickerSheet.show(context: ..., tree: ..., ...)`。
abstract final class CategoryPickerSheet {
  /// 打开分类选择器，返回选中的二级分类（取消返回 null）。
  ///
  /// [manageLabel] / [onManage] 同时传入时，顶栏右侧出现「管理分类」：点击先关闭
  /// 选择器，再由调用方跳转分类管理页；返回后由调用方重载分类树并重新打开选择器。
  ///
  /// [loadTree] 与新建回调同时传入时，搜索行右侧出现「+」：新建成功后由
  /// [loadTree] 重新拉取分类树，列表随新快照重建（不再使用构造时的旧快照）。
  /// [onCreateGroup] / [onCreateCategory] 由调用方绑定账本与当前记账类型，
  /// 组件本身不直接访问 bridge。
  static Future<CategoryChoice?> show({
    required BuildContext context,
    required List<CategoryGroupTreeDto> tree,
    required int groupId,
    required int categoryId,
    required String title,
    Map<int, CategoryStyle> styles = const <int, CategoryStyle>{},
    String? manageLabel,
    VoidCallback? onManage,
    Future<List<CategoryGroupTreeDto>> Function()? loadTree,
    Future<int> Function(String name)? onCreateGroup,
    Future<int> Function(int groupId, String name)? onCreateCategory,
  }) {
    return PickerSheet.show<CategoryChoice>(
      context: context,
      title: title,
      scrollable: false,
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
        styles: styles,
        initialGroupId: groupId,
        initialCategoryId: categoryId,
        loadTree: loadTree,
        onCreateGroup: onCreateGroup,
        onCreateCategory: onCreateCategory,
      ),
    );
  }
}

/// 双列主体：DualPanePicker + 跨组搜索结果过滤 + 搜索行「+」。
class _CategoryPickerBody extends StatefulWidget {
  const _CategoryPickerBody({
    required this.tree,
    required this.styles,
    required this.initialGroupId,
    required this.initialCategoryId,
    this.loadTree,
    this.onCreateGroup,
    this.onCreateCategory,
  });

  final List<CategoryGroupTreeDto> tree;
  final Map<int, CategoryStyle> styles;
  final int initialGroupId;
  final int initialCategoryId;
  final Future<List<CategoryGroupTreeDto>> Function()? loadTree;
  final Future<int> Function(String name)? onCreateGroup;
  final Future<int> Function(int groupId, String name)? onCreateCategory;

  @override
  State<_CategoryPickerBody> createState() => _CategoryPickerBodyState();
}

class _CategoryPickerBodyState extends State<_CategoryPickerBody> {
  /// 当前分类树（新建后由 [CategoryPickerSheet.loadTree] 换一份新快照）。
  late List<CategoryGroupTreeDto> _tree = widget.tree;

  /// 请求左侧选中的一级组（新建一级后切到新组）。
  late int _initialGroupId = widget.initialGroupId;

  /// 用户当前停留的一级组（菜单「在<当前一级>下新建二级」的目标）。
  int? _activeGroupId;

  /// 当前搜索的跨组命中（空查询时为 null，恢复双列）。
  List<DualPaneSearchHit<CategoryDto>>? _hits;

  /// 最近一次搜索关键字（分类树刷新后据此重算命中）。
  String _query = '';

  bool get _canCreate => widget.loadTree != null;

  @override
  void initState() {
    super.initState();
    _activeGroupId = _resolveActiveGroupId();
  }

  int? _resolveActiveGroupId() {
    final initial = _initialGroupId;
    if (_tree.any((g) => g.id == initial)) return initial;
    for (final g in _tree) {
      if (g.categories.any((c) => c.id == widget.initialCategoryId)) {
        return g.id.toInt();
      }
    }
    for (final g in _tree) {
      if (g.categories.isNotEmpty) return g.id.toInt();
    }
    return _tree.isEmpty ? null : _tree.first.id.toInt();
  }

  List<DualPaneGroup<CategoryDto>> get _groups => <DualPaneGroup<CategoryDto>>[
    for (final g in _tree)
      DualPaneGroup<CategoryDto>(id: g.id, title: g.name, items: g.categories),
  ];

  DualPaneGroup<CategoryDto>? get _activeGroup {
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

  List<DualPaneSearchHit<CategoryDto>> _buildHits(String keyword) {
    final hits = <DualPaneSearchHit<CategoryDto>>[];
    for (final group in _groups) {
      for (final item in group.items) {
        if (item.name.toLowerCase().contains(keyword)) {
          hits.add(DualPaneSearchHit<CategoryDto>(group: group, item: item));
        }
      }
    }
    return hits;
  }

  /// 重新拉取分类树；失败时抛给调用方显示就地错误。
  Future<void> _reloadTree() async {
    final load = widget.loadTree;
    if (load == null) return;
    final tree = await load();
    if (!mounted) return;
    setState(() {
      _tree = tree;
      // 建完分类后搜索结果也要跟着换新快照，否则会点到旧列表里的 id。
      final keyword = _query.trim().toLowerCase();
      _hits = keyword.isEmpty ? null : _buildHits(keyword);
    });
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
    try {
      await _reloadTree();
    } catch (e) {
      if (!mounted) return;
      _showInlineError(userError(e, s, fallback: s.msgSaveFailed));
      return;
    }
    if (!mounted) return;
    setState(() {
      _initialGroupId = created.id;
      _activeGroupId = created.id;
    });
  }

  Future<void> _createCategory(DualPaneGroup<CategoryDto> group) async {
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
    try {
      await _reloadTree();
    } catch (e) {
      if (!mounted) return;
      _showInlineError(userError(e, s, fallback: s.msgSaveFailed));
      return;
    }
    if (!mounted) return;
    // 新建二级分类：直接回填记账页（按新 id，不按列表位置）。
    Navigator.of(context).pop(
      CategoryChoice(
        groupId: groupId,
        category: CategoryDto(
          id: created.id,
          groupId: groupId,
          name: created.name,
        ),
      ),
    );
  }

  void _showInlineError(String message) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        content: Text(message),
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
    return DualPanePicker<CategoryDto>(
      groups: _groups,
      titleOf: (CategoryDto c) => c.name,
      idOf: (CategoryDto c) => c.id,
      selectedId: widget.initialCategoryId,
      initialGroupId: _initialGroupId,
      leadingOf: (CategoryDto c) {
        final style = widget.styles[c.id.toInt()];
        return CategoryAvatar(
          icon: categoryIconOf(style, c.name),
          color: style?.color ?? Tokens.categoryColor(c.id.toInt()),
        );
      },
      onSelected: (DualPaneGroup<CategoryDto> group, CategoryDto item) {
        Navigator.of(context)
            .pop(CategoryChoice(groupId: group.id as int, category: item));
      },
      onSearchChanged: _onSearchChanged,
      searchResults: _hits,
      onGroupSelected: (DualPaneGroup<CategoryDto> group) {
        setState(() => _activeGroupId = group.id as int);
      },
      emptyGroupBuilder: (DualPaneGroup<CategoryDto> group) =>
          _buildEmptyGroup(group, s),
      searchTrailing: _canCreate && widget.onCreateGroup != null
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
                PopupMenuItem<String>(value: 'group', child: Text(s.newGroup)),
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
  Widget _buildEmptyGroup(DualPaneGroup<CategoryDto> group, RstarStrings s) {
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

  /// 提交并返回新 id；抛异常表示保存失败。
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
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s8),
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.error,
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
