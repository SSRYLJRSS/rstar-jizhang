// 分类管理页（WP-21b 重写）：支出/收入/转账/借贷/系统分档 + 一级组卡片
// （组名 + 二级分类数 + 组操作菜单）+ 组内二级分类行（图标/颜色 + 行操作菜单）。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §2；入口形态对照 `build-cache/orig-ui/29-set-book.*`
// （「类别管理」分组 + 5 档计数），分类结构沿用原版 `rv_group + rv_item`。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 树一次取全 `list_category_tree(book_id, storage_type)`（5 档与本页 PillTabs 下标一致）；
// - 一级组：`insert_group` / `rename_group` / `move_group`（整段重编号在 Rust 侧）/
//   `soft_delete_group`（repo 级联软删其下二级分类）；
// - 二级分类：`insert_category` / `rename_category` / `move_category` / `soft_delete_category`；
// - 所有删除走软删（回收站可恢复），删除前弹确认并明确「历史明细保留、分类不再可选」。
//
// 新视觉：
// - 顶部胶囊页签（PillTabs）分档；每档一组整宽卡片；
// - 组头 = 展开箭头 + 组名 + 「N 个分类」+ 组操作菜单；组内二级分类行 = 彩色图标 + 名称 + 操作菜单；
// - 新增/编辑用 PickerSheet（IME 避让 + 单子滚动），分类表单含图标网格与色彩盘。
//
// 已知 bridge 缺口（TODO WP-22b）：
// - `CategoryDto` 不带 `icon`/`color` 字段（v1 schema 有这两列，bridge 未暴露），
//   本页把二级分类的图标/颜色选择暂存到 `configs` 键 [categoryStyleKey]（`id:icon:color,...`），
//   仅本页渲染可见；记账页/明细页仍按分类名关键词取图标。等 bridge 补字段后迁移。
library;

import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'create/category_icon.dart';

/// 二级分类图标/颜色选择的本地存放键（JSON 不便，用 `id:icon:color,...` 逗号分隔）。
///
/// TODO(WP-22b)：bridge 暴露 `categories.icon` / `categories.color` 后删除本键。
const String categoryStyleKey = 'category_styles';

/// 分类图标候选（下标即 configs 里存的 icon 值；0 = 通用）。
const List<IconData> _categoryIcons = <IconData>[
  Icons.label_outline,
  Icons.restaurant_outlined,
  Icons.local_cafe_outlined,
  Icons.shopping_bag_outlined,
  Icons.directions_bus_outlined,
  Icons.home_outlined,
  Icons.medical_services_outlined,
  Icons.school_outlined,
  Icons.sports_esports_outlined,
  Icons.receipt_long_outlined,
  Icons.work_outline,
  Icons.card_giftcard_outlined,
  Icons.savings_outlined,
  Icons.pets_outlined,
];

/// 5 档账单类型下标（与 `rstar_core::detail_type` 常量一致）。
const List<int> _typeIndexes = <int>[0, 1, 2, 3, 4];

/// 分类管理页。
class CategoriesPage extends StatefulWidget {
  /// 创建分类管理页。
  const CategoriesPage({super.key});

  @override
  State<CategoriesPage> createState() => _CategoriesPageState();
}

class _CategoriesPageState extends State<CategoriesPage> {
  /// 当前分档下标（对应 [_typeIndexes]）。
  int _typeIndex = 0;

  AppInfo? _info;

  /// 当前分档的分类树（组 + 各组二级）。
  List<CategoryGroupTreeDto> _tree = <CategoryGroupTreeDto>[];

  /// 已折叠的一级组 id（默认全部展开，仅本页状态）。
  final Set<int> _collapsed = <int>{};

  /// 二级分类样式覆盖：分类 id → (图标下标, 颜色下标)。
  Map<int, (int, int)> _styles = <int, (int, int)>{};

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 当前分档对应的账单类型。
  int get _detailType => _typeIndexes[_typeIndex];

  /// 拉当前分档的分类树 + 本地样式（进入页面 / 切档 / 增删改排序后）。
  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final tree = await listCategoryTree(
        bookId: info.bookId,
        storageType: _detailType,
      );
      final styles = await getConfig(key: categoryStyleKey);
      if (!mounted) return;
      setState(() {
        _info = info;
        _tree = tree;
        _styles = _parseStyles(styles);
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _tree = <CategoryGroupTreeDto>[];
      });
    }
  }

  /// `id:icon:color,id:icon:color` → 映射（非法项忽略）。
  Map<int, (int, int)> _parseStyles(String raw) {
    final out = <int, (int, int)>{};
    for (final part in raw.split(',')) {
      final fields = part.split(':');
      if (fields.length != 3) continue;
      final id = int.tryParse(fields[0].trim());
      final icon = int.tryParse(fields[1].trim());
      final color = int.tryParse(fields[2].trim());
      if (id == null || icon == null || color == null || id <= 0) continue;
      out[id] = (icon, color);
    }
    return out;
  }

  /// 持久化样式覆盖（失败不打扰：仅影响本页图标观感）。
  Future<void> _persistStyles() async {
    final entries = _styles.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final raw = entries.map((e) => '${e.key}:${e.value.$1}:${e.value.$2}').join(
      ',',
    );
    try {
      await setConfig(key: categoryStyleKey, value: raw);
    } catch (_) {
      // 忽略：样式属展示偏好
    }
  }

  /// 统一执行一次改动并重载（失败弹提示）。
  Future<void> _run(Future<void> Function() action) async {
    final s = stringsOf(context);
    try {
      await action();
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast('${s.msgSaveFailed}: $e');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 分类图标（有本地覆盖用覆盖值，否则按分类名取）。
  IconData _iconOf(CategoryDto c) {
    final style = _styles[c.id.toInt()];
    if (style == null) return categoryIconFor(c.name);
    return _categoryIcons[style.$1 % _categoryIcons.length];
  }

  /// 分类颜色（有本地覆盖用覆盖值，否则按 id 轮转令牌调色板）。
  Color _colorOf(CategoryDto c) {
    final style = _styles[c.id.toInt()];
    if (style == null) return Tokens.categoryColor(c.id.toInt());
    return Tokens.categoryPalette[style.$2 % Tokens.categoryPalette.length];
  }

  /// 组内二级分类排序下标（用于判断上移/下移是否可用）。
  int _categoryIndex(CategoryGroupTreeDto g, CategoryDto c) =>
      g.categories.indexWhere((x) => x.id == c.id);

  /// 删除确认（两击语义升级为显式确认：说明影响范围 + 可回收站恢复）。
  Future<void> _confirmThen({
    required String title,
    required String message,
    required Future<void> Function() action,
  }) async {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(action);
  }

  /// 新建 / 编辑一级组（同一个 Sheet，保存由 Sheet 自己调 bridge）。
  Future<void> _openGroupForm({CategoryGroupTreeDto? edit}) async {
    final info = _info;
    if (info == null) return;
    final saved = await _showSheet<bool>(
      builder: (_) => _GroupFormSheet(
        bookId: info.bookId,
        detailType: _detailType,
        edit: edit,
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 新建 / 编辑二级分类（名称 + 图标 + 颜色；样式覆盖由本页写 configs）。
  Future<void> _openCategoryForm(
    CategoryGroupTreeDto g, {
    CategoryDto? edit,
  }) async {
    final info = _info;
    if (info == null) return;
    final style = edit == null ? null : _styles[edit.id.toInt()];
    final result = await _showSheet<({String name, int icon, int color})>(
      builder: (_) => _CategoryFormSheet(
        edit: edit,
        initialName: edit?.name ?? '',
        initialIcon: style?.$1 ?? 0,
        initialColor:
            style?.$2 ??
            ((edit?.id.toInt() ?? 0) % Tokens.categoryPalette.length),
      ),
    );
    if (result == null || !mounted) return;
    await _run(() async {
      if (edit != null) {
        await renameCategory(id: edit.id, name: result.name);
        _styles[edit.id.toInt()] = (result.icon, result.color);
      } else {
        final id = await insertCategory(
          bookId: info.bookId,
          groupId: g.id,
          name: result.name,
        );
        _styles[id.toInt()] = (result.icon, result.color);
      }
      await _persistStyles();
    });
  }

  /// 打开 PickerSheet 外壳（IME 避让与本页其它表单一致）。
  Future<T?> _showSheet<T>({required WidgetBuilder builder}) =>
      showModalBottomSheet<T>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Tokens.transparent,
        barrierColor: Tokens.scrim,
        showDragHandle: false,
        sheetAnimationStyle: const AnimationStyle(
          duration: Tokens.sheetDuration,
          curve: Tokens.pageCurve,
        ),
        builder: builder,
      );

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(s.categoryManage),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            tooltip: s.newGroup,
            onPressed: _info == null ? null : () => _openGroupForm(),
          ),
        ],
      ),
      body: _error != null
          ? _errorBody(s)
          : Column(
              children: <Widget>[
                // 分档：支出 / 收入 / 转账 / 借贷 / 系统（原版 29-set-book 的 5 档计数）
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s8),
                  child: PillTabs(
                    items: <String>[
                      s.kindExpense,
                      s.kindIncome,
                      s.kindTransfer,
                      s.kindLoan,
                      s.typeSystem,
                    ],
                    selectedIndex: _typeIndex,
                    onChanged: (index) {
                      if (index == _typeIndex) return;
                      setState(() {
                        _typeIndex = index;
                        _tree = <CategoryGroupTreeDto>[];
                      });
                      _reload();
                    },
                  ),
                ),
                Expanded(
                  child: RefreshIndicator(
                    onRefresh: _reload,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(
                        Tokens.s8,
                        Tokens.s8,
                        Tokens.s8,
                        Tokens.s32,
                      ),
                      children: <Widget>[
                        if (_tree.isEmpty)
                          EmptyState(
                            message: s.emptyList,
                            illustration: Icon(
                              Icons.category_outlined,
                              size: Tokens.iconEmpty,
                              color: Theme.of(
                                context,
                              ).colorScheme.outline,
                            ),
                          )
                        else
                          for (var i = 0; i < _tree.length; i++)
                            _groupCard(_tree[i], i, s),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  /// 加载失败态（错误 + 重试）。
  Widget _errorBody(RstarStrings s) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Tokens.s24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
          const SizedBox(height: Tokens.s12),
          FilledButton(onPressed: _reload, child: Text(s.retry)),
        ],
      ),
    ),
  );

  /// 一级组卡片：组头（展开箭头 / 组名 / 分类数 / 操作菜单）+ 二级分类行 + 新增入口。
  Widget _groupCard(CategoryGroupTreeDto g, int index, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final collapsed = _collapsed.contains(g.id.toInt());
    final isFirst = index == 0;
    final isLast = index == _tree.length - 1;
    return AppCard(
      padding: EdgeInsets.zero,
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            borderRadius: Tokens.br16,
            onTap: () => setState(() {
              final id = g.id.toInt();
              if (!_collapsed.remove(id)) _collapsed.add(id);
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s4,
                Tokens.s12,
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    collapsed ? Icons.chevron_right : Icons.expand_more,
                    size: Tokens.iconMd,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Text(
                      g.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  Text(
                    s.categoryCount(g.categories.length),
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert, size: Tokens.iconMd),
                    tooltip: s.edit,
                    onSelected: (value) => switch (value) {
                      'rename' => _openGroupForm(edit: g),
                      'add' => _openCategoryForm(g),
                      'up' => _run(() => moveGroup(id: g.id, up: true)),
                      'down' => _run(() => moveGroup(id: g.id, up: false)),
                      'delete' => _confirmThen(
                        title: s.delete,
                        message: s.msgDeleteGroupWarn,
                        action: () => softDeleteGroup(id: g.id),
                      ),
                      _ => null,
                    },
                    itemBuilder: (_) => <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(
                        value: 'rename',
                        child: Text(s.rename),
                      ),
                      PopupMenuItem<String>(
                        value: 'add',
                        child: Text(s.newCategory),
                      ),
                      if (!isFirst)
                        PopupMenuItem<String>(
                          value: 'up',
                          child: Text(s.moveUp),
                        ),
                      if (!isLast)
                        PopupMenuItem<String>(
                          value: 'down',
                          child: Text(s.moveDown),
                        ),
                      PopupMenuItem<String>(
                        value: 'delete',
                        child: Text(s.delete),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (!collapsed) ...<Widget>[
            _divider(),
            for (final c in g.categories) ...<Widget>[
              _categoryRow(g, c, s),
              _divider(),
            ],
            GroupedListTile(
              icon: Icons.add,
              title: s.newCategory,
              onTap: () => _openCategoryForm(g),
            ),
          ],
        ],
      ),
    );
  }

  /// 二级分类行：彩色图标 + 名称 + 行操作菜单（编辑 / 上移 / 下移 / 删除）。
  Widget _categoryRow(
    CategoryGroupTreeDto g,
    CategoryDto c,
    RstarStrings s,
  ) {
    final index = _categoryIndex(g, c);
    final color = _colorOf(c);
    return GroupedListTile(
      icon: _iconOf(c),
      iconColor: color,
      title: c.name,
      onTap: () => _openCategoryForm(g, edit: c),
      trailing: PopupMenuButton<String>(
        icon: const Icon(Icons.more_vert, size: Tokens.iconMd),
        tooltip: s.edit,
        onSelected: (value) => switch (value) {
          'rename' => _openCategoryForm(g, edit: c),
          'up' => _run(() => moveCategory(id: c.id, up: true)),
          'down' => _run(() => moveCategory(id: c.id, up: false)),
          'delete' => _confirmThen(
            title: s.delete,
            message: s.msgDeleteCategoryWarn,
            action: () => softDeleteCategory(id: c.id),
          ),
          _ => null,
        },
        itemBuilder: (_) => <PopupMenuEntry<String>>[
          PopupMenuItem<String>(value: 'rename', child: Text(s.rename)),
          if (index > 0)
            PopupMenuItem<String>(value: 'up', child: Text(s.moveUp)),
          if (index >= 0 && index < g.categories.length - 1)
            PopupMenuItem<String>(value: 'down', child: Text(s.moveDown)),
          PopupMenuItem<String>(value: 'delete', child: Text(s.delete)),
        ],
      ),
    );
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}

/// 一级组表单（新建 / 编辑共用；名称必填）。
class _GroupFormSheet extends StatefulWidget {
  const _GroupFormSheet({
    required this.bookId,
    required this.detailType,
    this.edit,
  });

  final int bookId;
  final int detailType;
  final CategoryGroupTreeDto? edit;

  @override
  State<_GroupFormSheet> createState() => _GroupFormSheetState();
}

class _GroupFormSheetState extends State<_GroupFormSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.edit?.name ?? '',
  );
  bool _saving = false;

  bool get _isEdit => widget.edit != null;

  @override
  void initState() {
    super.initState();
    _name.addListener(_onNameChanged);
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _name.dispose();
    super.dispose();
  }

  void _onNameChanged() => setState(() {});

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      _toast(s.enterName);
      return;
    }
    setState(() => _saving = true);
    try {
      final e = widget.edit;
      if (e != null) {
        await renameGroup(id: e.id, name: name);
      } else {
        await insertGroup(
          bookId: widget.bookId,
          detailType: widget.detailType,
          name: name,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('${s.msgSaveFailed}: $err');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final canSave = _name.text.trim().isNotEmpty && !_saving;
    return PickerSheet(
      title: _isEdit ? s.editGroup : s.newGroup,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(
              s.name,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s12,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _name,
                autofocus: true,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  hintText: s.nameHint,
                  border: InputBorder.none,
                ),
              ),
            ),
            const SizedBox(height: Tokens.s16),
            FilledButton(
              onPressed: canSave ? _save : null,
              child: Text(s.save),
            ),
          ],
        ),
      ),
    );
  }
}

/// 二级分类表单：名称 + 图标网格 + 色彩盘（样式由调用页写 configs）。
class _CategoryFormSheet extends StatefulWidget {
  const _CategoryFormSheet({
    required this.edit,
    required this.initialName,
    required this.initialIcon,
    required this.initialColor,
  });

  final CategoryDto? edit;
  final String initialName;
  final int initialIcon;
  final int initialColor;

  @override
  State<_CategoryFormSheet> createState() => _CategoryFormSheetState();
}

class _CategoryFormSheetState extends State<_CategoryFormSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initialName,
  );
  late int _icon = widget.initialIcon % _categoryIcons.length;
  late int _color = widget.initialColor % Tokens.categoryPalette.length;

  bool get _isEdit => widget.edit != null;

  @override
  void initState() {
    super.initState();
    _name.addListener(_onNameChanged);
  }

  @override
  void dispose() {
    _name.removeListener(_onNameChanged);
    _name.dispose();
    super.dispose();
  }

  void _onNameChanged() => setState(() {});

  /// 回传名称与样式（空名不提交，按钮此时是禁用态）。
  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.of(
      context,
    ).pop((name: name, icon: _icon, color: _color));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final color = Tokens.categoryPalette[_color];
    final canSave = _name.text.trim().isNotEmpty;
    return PickerSheet(
      title: _isEdit ? s.editCategory : s.newCategory,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(
              s.name,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s12,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _name,
                autofocus: true,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  hintText: s.nameHint,
                  border: InputBorder.none,
                ),
              ),
            ),
            SectionHeader(s.categoryIcon),
            AppCard(
              child: Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s8,
                children: <Widget>[
                  for (var i = 0; i < _categoryIcons.length; i++)
                    _iconChoice(i, color),
                ],
              ),
            ),
            SectionHeader(s.categoryColor),
            AppCard(
              child: Wrap(
                spacing: Tokens.s12,
                runSpacing: Tokens.s12,
                children: <Widget>[
                  for (var i = 0; i < Tokens.categoryPalette.length; i++)
                    _colorChoice(i),
                ],
              ),
            ),
            const SizedBox(height: Tokens.s16),
            FilledButton(
              onPressed: canSave ? _save : null,
              child: Text(s.save),
            ),
          ],
        ),
      ),
    );
  }

  /// 图标候选格（选中：五彩底 + 主色描边；未选：中性底）。
  Widget _iconChoice(int index, Color color) {
    final scheme = Theme.of(context).colorScheme;
    final selected = index == _icon;
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        borderRadius: Tokens.br12,
        onTap: () => setState(() => _icon = index),
        child: Container(
          width: Tokens.avatarLg,
          height: Tokens.avatarLg,
          decoration: BoxDecoration(
            color: selected
                ? color.withValues(alpha: Tokens.alphaMedium)
                : scheme.surfaceContainerHighest,
            borderRadius: Tokens.br12,
            border: Border.all(
              color: selected ? color : Tokens.transparent,
              width: Tokens.borderWidth * 2,
            ),
          ),
          child: Icon(
            _categoryIcons[index],
            size: Tokens.iconMd,
            color: selected ? color : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  /// 颜色候选球（选中：2dp 主色描边 + 对勾）。
  Widget _colorChoice(int index) {
    final scheme = Theme.of(context).colorScheme;
    final selected = index == _color;
    final color = Tokens.categoryPalette[index];
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        borderRadius: Tokens.brFull,
        onTap: () => setState(() => _color = index),
        child: Container(
          width: Tokens.avatarMd,
          height: Tokens.avatarMd,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? scheme.onSurface : Tokens.transparent,
              width: Tokens.borderWidth * 2,
            ),
          ),
          child: selected
              ? const Icon(
                  Icons.check,
                  size: Tokens.iconSm,
                  color: Tokens.onCover,
                )
              : null,
        ),
      ),
    );
  }
}
