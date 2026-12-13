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
// 已知历史：早期 bridge 未暴露 `categories.icon/color`，样式暂存在 configs；
// 现由 `list_category_styles` / `set_category_style` 真实落库，并在首次进入时
// 把旧 configs 条目迁移到分类表（迁移后清空旧键）。图标显示与记账页/明细页共用
// `category_style.dart` 的同一套解析。
library;

import 'package:material_ui/material_ui.dart';

import '../category_style.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'create/category_icon.dart';

/// 旧版样式暂存键（仅迁移用；迁移完成后清空）。
const String categoryStyleKey = 'category_styles';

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

  /// 二级分类样式覆盖：分类 id → 共享解析结果（含原始 icon/color 文本）。
  Map<int, CategoryStyle> _styles = <int, CategoryStyle>{};

  /// 首次/切档加载中（避免把「还没取到」显示成空分类）。
  bool _loading = true;

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 当前分档对应的账单类型。
  int get _detailType => _typeIndexes[_typeIndex];

  /// 拉当前分档的分类树 + 样式（进入页面 / 切档 / 增删改排序后）。
  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final tree = await listCategoryTree(
        bookId: info.bookId,
        storageType: _detailType,
      );
      final styles = await listCategoryStyles(bookId: info.bookId);
      var mapped = parseCategoryStyles(styles);
      mapped = await _migrateLegacyStyles(info.bookId, mapped);
      if (!mounted) return;
      setState(() {
        _info = info;
        _tree = tree;
        _styles = mapped;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = errorText(e);
        _tree = <CategoryGroupTreeDto>[];
        _loading = false;
      });
    }
  }

  /// 调色板下标 → 持久化 `#AARRGGBB`。
  String _hexOf(int paletteIndex) {
    final color =
        Tokens.categoryPalette[paletteIndex % Tokens.categoryPalette.length];
    return '#${color.toARGB32().toRadixString(16).padLeft(8, '0').toUpperCase()}';
  }

  /// 兼容早期「样式存 configs」的本地数据：仅对数据库里尚无样式的分类补写一次。
  Future<Map<int, CategoryStyle>> _migrateLegacyStyles(
    int bookId,
    Map<int, CategoryStyle> mapped,
  ) async {
    if (mapped.isNotEmpty) return mapped;
    try {
      final legacy = _parseStyles(await getConfig(key: categoryStyleKey));
      if (legacy.isEmpty) return mapped;
      for (final entry in legacy.entries) {
        final iconText = '${entry.value.$1}';
        final colorText = _hexOf(entry.value.$2);
        await setCategoryStyle(
          categoryId: entry.key,
          icon: iconText,
          color: colorText,
        );
        mapped[entry.key] = CategoryStyle(
          icon:
              categoryIconChoices[entry.value.$1 % categoryIconChoices.length],
          color: Tokens
              .categoryPalette[entry.value.$2 % Tokens.categoryPalette.length],
          iconText: iconText,
          colorText: colorText,
        );
      }
      await setConfig(key: categoryStyleKey, value: '');
    } catch (_) {
      // 迁移失败不阻塞分类页；下次进入再试。
    }
    return mapped;
  }

  /// 旧 configs 编码 `id:icon:color,...`（仅迁移用）。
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

  /// 统一执行一次改动并重载（失败弹提示）。
  Future<void> _run(Future<void> Function() action) async {
    final s = stringsOf(context);
    try {
      await action();
      await _reload();
    } catch (e) {
      if (!mounted) return;
      _toast('${s.msgSaveFailed}: ${errorText(e)}');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 分类图标（与首页 / 流水 / 记一笔 / 日历同一个共享解析）。
  IconData _iconOf(CategoryDto c) =>
      categoryIconOf(_styles[c.id.toInt()], c.name);

  /// 分类颜色（有落库样式用样式颜色，否则按 id 轮转令牌调色板）。
  Color _colorOf(CategoryDto c) =>
      _styles[c.id.toInt()]?.color ?? Tokens.categoryColor(c.id.toInt());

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

  /// 新建 / 编辑二级分类（名称 + 图标 + 颜色；样式写入分类表 icon/color）。
  Future<void> _openCategoryForm(
    CategoryGroupTreeDto g, {
    CategoryDto? edit,
  }) async {
    final info = _info;
    if (info == null) return;
    final style = edit == null ? null : _styles[edit.id.toInt()];
    final paletteFallback =
        (edit?.id.toInt() ?? 0) % Tokens.categoryPalette.length;
    final initialIcon = style == null
        ? null
        : categoryIconIndexFrom(style.iconText);
    final initialColor =
        (style == null ? null : categoryPaletteIndexFrom(style.colorText)) ??
        paletteFallback;
    final result =
        await _showSheet<({String name, String iconText, int color})>(
          builder: (_) => _CategoryFormSheet(
            edit: edit,
            initialName: edit?.name ?? '',
            initialIcon: initialIcon,
            initialIconText: style?.iconText ?? '',
            initialColor: initialColor,
          ),
        );
    if (result == null || !mounted) return;
    await _run(() async {
      final int id;
      if (edit != null) {
        await renameCategory(id: edit.id, name: result.name);
        id = edit.id.toInt();
      } else {
        id = (await insertCategory(
          bookId: info.bookId,
          groupId: g.id,
          name: result.name,
        )).toInt();
      }
      await setCategoryStyle(
        categoryId: id,
        icon: result.iconText,
        color: _hexOf(result.color),
      );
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
                        _loading = true;
                      });
                      _reload();
                    },
                  ),
                ),
                Expanded(
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : RefreshIndicator(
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
                                    color: Theme.of(context)
                                        .colorScheme
                                        .outline,
                                  ),
                                  action: FilledButton.tonal(
                                    onPressed: _info == null
                                        ? null
                                        : () => _openGroupForm(),
                                    child: Text(s.newGroup),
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
              iconColor: scheme.onSurfaceVariant,
              title: s.newCategory,
              onTap: () => _openCategoryForm(g),
            ),
          ],
        ],
      ),
    );
  }

  /// 二级分类行：正圆分类圆标 + 名称 + 行操作菜单（编辑 / 上移 / 下移 / 删除）。
  Widget _categoryRow(CategoryGroupTreeDto g, CategoryDto c, RstarStrings s) {
    final theme = Theme.of(context);
    final index = _categoryIndex(g, c);
    final color = _colorOf(c);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: () => _openCategoryForm(g, edit: c),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s4,
              Tokens.s8,
            ),
            child: Row(
              children: <Widget>[
                CategoryAvatar(icon: _iconOf(c), color: color),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Text(
                    c.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                PopupMenuButton<String>(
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
                    PopupMenuItem<String>(
                      value: 'rename',
                      child: Text(s.rename),
                    ),
                    if (index > 0)
                      PopupMenuItem<String>(value: 'up', child: Text(s.moveUp)),
                    if (index >= 0 && index < g.categories.length - 1)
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
      _toast(userError(err, s, fallback: s.msgSaveFailed));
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

/// 二级分类表单：名称 + 图标网格 + 色彩盘（样式由调用页写分类表）。
class _CategoryFormSheet extends StatefulWidget {
  const _CategoryFormSheet({
    required this.edit,
    required this.initialName,
    required this.initialIcon,
    required this.initialIconText,
    required this.initialColor,
  });

  final CategoryDto? edit;
  final String initialName;

  /// 初始图标下标（null = 未设置，按分类名自动匹配）。
  final int? initialIcon;

  /// 落库的原始 icon 文本（未动图标时原样写回）。
  final String initialIconText;
  final int initialColor;

  @override
  State<_CategoryFormSheet> createState() => _CategoryFormSheetState();
}

class _CategoryFormSheetState extends State<_CategoryFormSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initialName,
  );
  late int? _icon = widget.initialIcon;

  /// 用户是否主动改过图标；没改过就原样写回落库文本，避免固化种子名。
  bool _iconTouched = false;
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
    final iconText = categoryIconTextForSave(
      iconTouched: _iconTouched,
      icon: _icon,
      originalIconText: widget.initialIconText,
    );
    Navigator.of(context).pop((name: name, iconText: iconText, color: _color));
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
                  _iconAutoChoice(color, s),
                  for (var i = 0; i < categoryIconChoices.length; i++)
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
  Widget _iconChoice(int index, Color color) => _iconCell(
    icon: categoryIconChoices[index],
    selected: index == _icon,
    color: color,
    onTap: () => setState(() {
      _icon = index;
      _iconTouched = true;
    }),
  );

  /// 「未设置」格：保存后按分类名自动匹配图标。
  Widget _iconAutoChoice(Color color, RstarStrings s) => Tooltip(
    message: s.categoryIconAutoHint,
    child: _iconCell(
      icon: Icons.auto_awesome_outlined,
      selected: _icon == null,
      color: color,
      semanticsLabel: s.categoryIconAuto,
      onTap: () => setState(() {
        _icon = null;
        _iconTouched = true;
      }),
    ),
  );

  Widget _iconCell({
    required IconData icon,
    required bool selected,
    required Color color,
    required VoidCallback onTap,
    String? semanticsLabel,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      label: semanticsLabel,
      child: InkWell(
        borderRadius: Tokens.br12,
        onTap: onTap,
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
            icon,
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
