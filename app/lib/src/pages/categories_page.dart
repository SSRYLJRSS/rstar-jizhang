// 分类管理页（WP-21b 重写）：支出/收入/转账/借贷/系统分档 + 搜索 + 双列结构。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §2；入口形态对照 `build-cache/orig-ui/29-set-book.*`
// （「类别管理」分组 + 5 档计数），分类结构沿用原版 `rv_group + rv_item`。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 树一次取全 `list_category_tree(book_id, storage_type)`（5 档与本页 PillTabs 下标一致）；
// - 一级组：`insert_group` / `rename_group` / `reorder_groups` /
//   `soft_delete_group`（repo 级联软删其下二级分类）；
// - 二级分类：`insert_category` / `rename_category` / `reorder_categories` /
//   `soft_delete_category`；
// - 所有删除走软删（回收站可恢复），删除前弹确认并明确「历史明细保留、分类不再可选」。
//
// 新视觉（C）：
// - 顶部搜索框（左放大镜、有字清除）+ 右侧「+」菜单（新建一级 / 二级）；
// - 主体双列：左列一级组（120dp，选中直角浅底 + 直角主色竖条 + 主色加粗；
//   普通滑动滚动，长按约 300ms 拖动排序，双击或顶栏 ⋮ 改名），右列 44dp 数量组头 +
//   当前组二级分类（48dp 行 + 行尾 ⋮；单击打开编辑，长按约 300ms 拖动排序，
//   ⋮ 留「属性 / 删除」），空组居中提示并可直接新建；
// - 拖动排序按新顺序整批落库（一次调用、一个事务），失败回滚并提示；
// - 搜索跨全部一级组，结果行显示「大类 / 小类」，点击打开分类编辑表单。
//
// 已知历史：早期 bridge 未暴露 `categories.icon/color`，样式暂存在 configs；
// 现由 `list_category_styles` / `set_category_style` 真实落库，并在首次进入时
// 把旧 configs 条目迁移到分类表（迁移后清空旧键）。图标显示与记账页/明细页共用
// `category_style.dart` 的同一套解析。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:material_ui/material_ui.dart';

import '../category_style.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/card_input.dart';
import '../design/components/category_avatar.dart';
import '../design/components/category_group_tile.dart';
import '../design/components/delayed_drag_start_listener.dart';
import '../design/components/empty_state.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'categories/category_check_sheet.dart';
import 'create/category_icon.dart';
import '../design/components/responsive_body.dart';

/// 旧版样式暂存键（仅迁移用；迁移完成后清空）。
const String categoryStyleKey = 'category_styles';

/// 5 档账单类型下标（与 `rstar_core::detail_type` 常量一致）。
const List<int> _typeIndexes = <int>[0, 1, 2, 3, 4];

/// 分类页数据加载器（测试注入合成树；null = 走 bridge）。
typedef CategoriesPageLoader =
    Future<({AppInfo info, List<CategoryGroupTreeDto> tree})> Function(
      int detailType,
    );

/// 分类管理页。
class CategoriesPage extends StatefulWidget {
  /// 创建分类管理页。
  ///
  /// [initialDetailType] 由记账页传入（0 支出 / 1 收入 / 2 转账 / 3 借贷 / 4 系统）；
  /// 只影响这一次进入的落点，不改变默认 tab。
  const CategoriesPage({
    super.key,
    this.initialDetailType,
    this.load,
    this.checkLoader,
    this.checkCleanup,
  });

  /// 进入时定位的账单类型（null = 支出）。
  final int? initialDetailType;

  /// 数据加载器（null = 走 bridge；测试注入合成树，不触碰真实库）。
  final CategoriesPageLoader? load;

  /// 分类检查加载器（null = 走 bridge；测试注入合成报告）。
  final CategoryCheckLoader? checkLoader;

  /// 分类检查批量软删执行器（null = 走 bridge；测试注入桩）。
  final CategoryCheckCleanup? checkCleanup;

  @override
  State<CategoriesPage> createState() => _CategoriesPageState();
}

class _CategoriesPageState extends State<CategoriesPage> {
  /// 当前分档下标（对应 [_typeIndexes]）。
  late int _typeIndex = _initialTypeIndex();

  AppInfo? _info;

  /// 当前分档的分类树（组 + 各组二级）。
  List<CategoryGroupTreeDto> _tree = <CategoryGroupTreeDto>[];

  /// 左列当前选中的一级组 id。
  int? _selectedGroupId;

  /// 顶部搜索关键字。
  final TextEditingController _search = TextEditingController();
  String _query = '';

  /// 二级分类样式覆盖：分类 id → 共享解析结果（含原始 icon/color 文本）。
  Map<int, CategoryStyle> _styles = <int, CategoryStyle>{};

  /// 首次/切档加载中（避免把「还没取到」显示成空分类）。
  bool _loading = true;

  String? _error;

  /// 异步加载代次：切档或快速刷新时丢弃过期响应，避免旧数据覆盖新档位。
  int _loadGen = 0;

  /// 正在获取账本信息/打开检查 Sheet：防止重复点击叠层。
  bool _checkOpening = false;

  int _initialTypeIndex() {
    final type = widget.initialDetailType;
    if (type == null) return 0;
    final index = _typeIndexes.indexOf(type);
    return index < 0 ? 0 : index;
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// 当前分档对应的账单类型。
  int get _detailType => _typeIndexes[_typeIndex];

  /// 拉当前分档的分类树 + 样式（进入页面 / 切档 / 增删改排序后）。
  Future<void> _reload() async {
    final gen = ++_loadGen;
    final detailType = _detailType;
    try {
      final AppInfo info;
      final List<CategoryGroupTreeDto> tree;
      var mapped = _styles;
      final injected = widget.load;
      if (injected != null) {
        final data = await injected(detailType);
        info = data.info;
        tree = data.tree;
      } else {
        info = await ensureDb();
        tree = await listCategoryTree(
          bookId: info.bookId,
          storageType: detailType,
        );
        final styles = await listCategoryStyles(bookId: info.bookId);
        mapped = parseCategoryStyles(styles);
        mapped = await _migrateLegacyStyles(info.bookId, mapped);
      }
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _info = info;
        _tree = tree;
        _styles = mapped;
        _error = null;
        _loading = false;
        // 选中的一级组被删 / 切档后不存在时落到第一组。
        if (_selectedGroupId == null ||
            !tree.any((g) => g.id == _selectedGroupId)) {
          _selectedGroupId = tree.isEmpty ? null : tree.first.id.toInt();
        }
      });
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.categoryLoadFailed);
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
      _toast(userError(e, s, fallback: s.msgSaveFailed));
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

  CategoryGroupTreeDto? get _selectedGroup {
    final id = _selectedGroupId;
    if (id == null) return null;
    for (final g in _tree) {
      if (g.id == id) return g;
    }
    return null;
  }

  /// 同一档位下已有的一级组名（新建/改名查重用）。
  Set<String> get _groupNames => <String>{for (final g in _tree) g.name};

  /// 同一档位下已有的二级分类名（跨组，新建/改名查重用）。
  Set<String> get _categoryNames => <String>{
    for (final g in _tree)
      for (final c in g.categories) c.name,
  };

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

  /// 打开分类检查结果 Sheet；删除成功后重载当前分类树/样式/选中组。
  Future<void> _openCategoryCheck() async {
    if (_checkOpening) return;
    _checkOpening = true;
    try {
      var info = _info;
      if (info == null) {
        try {
          final injected = widget.load;
          info = injected != null
              ? (await injected(_detailType)).info
              : await ensureDb();
        } catch (_) {
          if (!mounted) return;
          _toast(stringsOf(context).categoryCheckBookUnavailable);
          return;
        }
        if (!mounted) return;
        final fetched = info;
        setState(() => _info = fetched);
      }
      if (!mounted) return;
      final scopeBookId = info.bookId.toInt();
      await showModalBottomSheet<void>(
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
        builder: (_) => CategoryCheckSheet(
          scopeBookId: scopeBookId,
          load: widget.checkLoader,
          cleanup: widget.checkCleanup,
          onDeleted: () {
            if (mounted) _reload();
          },
        ),
      );
    } finally {
      _checkOpening = false;
    }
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
        existingNames: _groupNames,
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
            existingNames: _categoryNames,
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
          // 右列组头只显示数量（一级组名在左列，避免重复）。
          // 顶栏 ⋮ 提供分类检查（始终可用）与当前一级组的重命名/删除，
          // 后两项仅选中 live 一级组时可用（逐项 enabled，不再整体禁用菜单）。
          PopupMenuButton<String>(
            key: const ValueKey<String>('categories.groupMenu'),
            icon: const Icon(Icons.more_vert),
            tooltip: s.properties,
            onSelected: (value) {
              if (value == 'check') {
                _openCategoryCheck();
                return;
              }
              final group = _selectedGroup;
              if (group == null) return;
              if (value == 'rename') {
                _openGroupForm(edit: group);
              } else if (value == 'delete') {
                _confirmThen(
                  title: s.delete,
                  message: s.msgDeleteGroupWarn,
                  action: () => softDeleteGroup(id: group.id),
                );
              }
            },
            itemBuilder: (_) {
              final group = _selectedGroup;
              final errorColor = Theme.of(context).colorScheme.error;
              return <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  key: const ValueKey<String>('categories.groupMenu.check'),
                  value: 'check',
                  child: Text(s.categoryCheck),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  key: const ValueKey<String>('categories.groupMenu.rename'),
                  value: 'rename',
                  enabled: group != null,
                  child: Text(s.categoryGroupRename),
                ),
                PopupMenuItem<String>(
                  key: const ValueKey<String>('categories.groupMenu.delete'),
                  value: 'delete',
                  enabled: group != null,
                  child: Text(
                    s.delete,
                    style: group == null ? null : TextStyle(color: errorColor),
                  ),
                ),
              ];
            },
          ),
        ],
      ),
      body: ResponsiveBody(
        child: _error != null
            ? _errorBody(s)
            : Column(
                children: <Widget>[
                  _searchRow(s),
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
                          _selectedGroupId = null;
                          _loading = true;
                        });
                        _reload();
                      },
                    ),
                  ),
                  Expanded(
                    child: _loading
                        ? const Center(child: CircularProgressIndicator())
                        : _query.trim().isNotEmpty
                        ? _searchResults(s)
                        : _panes(s),
                  ),
                ],
              ),
      ),
    );
  }

  /// 顶部搜索行：填充底搜索框 + 框外右侧「+」（48dp 热区）。
  Widget _searchRow(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    final hasQuery = _search.text.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s16, Tokens.s8, Tokens.s16, 0),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              key: const ValueKey<String>('categories.search'),
              controller: _search,
              onChanged: (value) => setState(() => _query = value),
              textInputAction: TextInputAction.search,
              cursorColor: scheme.primary,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurface,
              ),
              decoration: InputDecoration(
                hintText: s.searchCategoryHint,
                hintStyle: TextStyle(
                  fontSize: Tokens.fontBody,
                  color: Tokens.textTertiaryOf(context),
                ),
                filled: true,
                fillColor: Tokens.fillOf(context),
                isDense: true,
                constraints: const BoxConstraints(
                  minHeight: Tokens.touchTarget,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s12,
                  vertical: Tokens.s12,
                ),
                prefixIcon: Icon(
                  Icons.search,
                  size: Tokens.iconMd,
                  color: Tokens.textTertiaryOf(context),
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: Tokens.touchTarget,
                  minHeight: Tokens.touchTarget,
                ),
                suffixIcon: hasQuery
                    ? IconButton(
                        key: const ValueKey<String>('categories.searchClear'),
                        icon: const Icon(Icons.close),
                        iconSize: Tokens.iconMd,
                        color: Tokens.textSecondaryOf(context),
                        tooltip: s.clearSearch,
                        onPressed: () {
                          _search.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
                suffixIconConstraints: const BoxConstraints(
                  minWidth: Tokens.touchTarget,
                  minHeight: Tokens.touchTarget,
                ),
                border: OutlineInputBorder(
                  borderRadius: Tokens.br12,
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: Tokens.br12,
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: Tokens.br12,
                  borderSide: BorderSide(
                    color: scheme.primary,
                    width: Tokens.borderWidth,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: Tokens.s8),
          PopupMenuButton<String>(
            key: const ValueKey<String>('categories.add'),
            icon: Icon(
              Icons.add,
              size: Tokens.iconLg,
              color: Tokens.accentOf(context),
            ),
            tooltip: s.newGroup,
            onSelected: (value) {
              if (value == 'group') {
                _openGroupForm();
              } else if (value == 'category') {
                final g = _selectedGroup;
                if (g != null) _openCategoryForm(g);
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              PopupMenuItem<String>(value: 'group', child: Text(s.newGroup)),
              PopupMenuItem<String>(
                value: 'category',
                enabled: _selectedGroup != null,
                child: Text(
                  _selectedGroup == null
                      ? s.newCategory
                      : s.newCategoryUnder(_selectedGroup!.name),
                ),
              ),
            ],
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

  // --------------------------------------------------------------------------
  // 双列
  // --------------------------------------------------------------------------

  Widget _panes(RstarStrings s) {
    if (_tree.isEmpty) {
      return EmptyState(
        message: s.emptyList,
        illustration: Icon(
          Icons.category_outlined,
          size: Tokens.iconEmpty,
          color: Theme.of(context).colorScheme.outline,
        ),
        action: FilledButton.tonal(
          onPressed: _info == null ? null : () => _openGroupForm(),
          child: Text(s.newGroup),
        ),
      );
    }
    final group = _selectedGroup ?? _tree.first;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(width: 120, child: _groupColumn(s)),
        Container(width: Tokens.borderWidth, color: Tokens.hairlineOf(context)),
        Expanded(child: _itemPane(group, s)),
      ],
    );
  }

  /// 左列：一级分类（120dp；无行间横线；选中直角浅底 + 常占位直角主色竖线 + w600）。
  ///
  /// 交互：普通上下滑动 = 滚动；长按约 300ms = 拖动排序（整批 `reorderGroups`）；
  /// 短按 = 选中该组；双击 = 改名。
  Widget _groupColumn(RstarStrings s) {
    return ReorderableListView.builder(
      key: const ValueKey<String>('categories.groupList'),
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      buildDefaultDragHandles: false,
      itemCount: _tree.length,
      onReorderItem: _reorderGroups,
      itemBuilder: (BuildContext context, int index) {
        final group = _tree[index];
        final selected = group.id == (_selectedGroup ?? _tree.first).id;
        return DelayedReorderableDragStartListener(
          key: ValueKey<String>('categories.group-${group.id}'),
          index: index,
          child: CategoryGroupTile(
            title: group.name,
            selected: selected,
            onTap: () => setState(() => _selectedGroupId = group.id.toInt()),
            onDoubleTap: () => _openGroupForm(edit: group),
          ),
        );
      },
    );
  }

  /// 右列：组头 + 分类行（48dp）；空组显示新建入口。
  ///
  /// 交互：单击打开编辑；长按约 300ms = 组内拖动排序（整批 `reorderCategories`）；
  /// 行尾 ⋮ 只留「属性 / 删除」，删除前二次确认。
  Widget _itemPane(CategoryGroupTreeDto group, RstarStrings s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _itemHeader(group.categories.length, s),
        Expanded(
          child: group.categories.isEmpty
              ? _emptyGroup(group, s)
              : RefreshIndicator(
                  onRefresh: _reload,
                  child: ReorderableListView.builder(
                    key: const ValueKey<String>('categories.itemList'),
                    physics: const AlwaysScrollableScrollPhysics(),
                    buildDefaultDragHandles: false,
                    padding: EdgeInsets.zero,
                    itemCount: group.categories.length,
                    onReorderItem: (int oldIndex, int newIndex) =>
                        _reorderCategories(group, oldIndex, newIndex),
                    itemBuilder: (BuildContext context, int index) {
                      final c = group.categories[index];
                      return DelayedReorderableDragStartListener(
                        key: ValueKey<String>('categories.item-${c.id}'),
                        index: index,
                        child: _categoryRow(group, c, s),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  /// 右列组头：只留数量；一级组名已在左列，重复展示反而增加噪音。
  Widget _itemHeader(int count, RstarStrings s) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            s.categoryCount(count),
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Tokens.textTertiaryOf(context),
            ),
          ),
        ),
      ),
    );
  }

  /// 拖动一级分组：先乐观更新本地顺序，再按新顺序整批调用 `reorderGroups`。
  ///
  /// 一次调用、一个事务；失败时恢复拖动前的树并提示可读错误。
  Future<void> _reorderGroups(int oldIndex, int newIndex) async {
    // onReorderItem 已经按「移除后」修正过 newIndex，不再手动减一。
    if (newIndex == oldIndex) return;
    final before = _tree;
    final list = List<CategoryGroupTreeDto>.of(_tree);
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex, moved);
    setState(() {
      _tree = list;
      // 选中态按 id 保存，不随位置变化。
      _selectedGroupId ??= moved.id.toInt();
    });
    try {
      await reorderGroups(
        groupIds: Int64List.fromList(<int>[for (final g in list) g.id.toInt()]),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _tree = before);
      final s = stringsOf(context);
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  /// 拖动二级分类：只在本组内重排，按新顺序整批调用 `reorderCategories`。
  ///
  /// 一次调用、一个事务；失败时恢复拖动前的树并提示可读错误。
  Future<void> _reorderCategories(
    CategoryGroupTreeDto group,
    int oldIndex,
    int newIndex,
  ) async {
    // onReorderItem 已经按「移除后」修正过 newIndex，不再手动减一。
    if (newIndex == oldIndex) return;
    final groupIndex = _tree.indexWhere((g) => g.id == group.id);
    if (groupIndex < 0) return;
    final before = _tree;
    final cats = List<CategoryDto>.of(group.categories);
    final moved = cats.removeAt(oldIndex);
    cats.insert(newIndex, moved);
    final tree = List<CategoryGroupTreeDto>.of(_tree);
    tree[groupIndex] = CategoryGroupTreeDto(
      id: group.id,
      name: group.name,
      detailType: group.detailType,
      categories: cats,
    );
    setState(() => _tree = tree);
    try {
      await reorderCategories(
        categoryIds: Int64List.fromList(<int>[
          for (final c in cats) c.id.toInt(),
        ]),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _tree = before);
      final s = stringsOf(context);
      _toast(userError(e, s, fallback: s.msgSaveFailed));
    }
  }

  /// 空组：居中「还没有分类」+「新建二级分类」。
  Widget _emptyGroup(CategoryGroupTreeDto group, RstarStrings s) {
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
            const SizedBox(height: Tokens.s12),
            FilledButton.tonal(
              key: const ValueKey<String>('categories.emptyCreate'),
              onPressed: () => _openCategoryForm(group),
              child: Text(s.newCategory),
            ),
          ],
        ),
      ),
    );
  }

  /// 二级分类行：40dp 圆标 + 名称 + 行尾 ⋮（48dp 热区）。
  ///
  /// 单击直接打开编辑表单；长按交给外层拖动监听排序。
  Widget _categoryRow(CategoryGroupTreeDto g, CategoryDto c, RstarStrings s) {
    final theme = Theme.of(context);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => _openCategoryForm(g, edit: c),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(Tokens.s16, 0, Tokens.s4, 0),
            child: Row(
              children: <Widget>[
                CategoryAvatar(icon: _iconOf(c), color: _colorOf(c)),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Text(
                    c.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontSize: Tokens.fontLabel,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  key: ValueKey<String>('categories.itemMenu-${c.id}'),
                  icon: const Icon(Icons.more_vert, size: Tokens.iconMd),
                  tooltip: s.properties,
                  onSelected: (value) => switch (value) {
                    'properties' => _openCategoryForm(g, edit: c),
                    'delete' => _confirmThen(
                      title: s.delete,
                      message: s.msgDeleteCategoryWarn,
                      action: () => softDeleteCategory(id: c.id),
                    ),
                    _ => null,
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'properties',
                      child: Text(s.properties),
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

  // --------------------------------------------------------------------------
  // 搜索
  // --------------------------------------------------------------------------

  Widget _searchResults(RstarStrings s) {
    final keyword = _query.trim().toLowerCase();
    final hits = <({CategoryGroupTreeDto group, CategoryDto category})>[];
    for (final g in _tree) {
      for (final c in g.categories) {
        if (c.name.toLowerCase().contains(keyword) ||
            g.name.toLowerCase().contains(keyword)) {
          hits.add((group: g, category: c));
        }
      }
    }
    if (hits.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.search_off,
                size: Tokens.iconLg,
                color: Tokens.textTertiaryOf(context),
              ),
              const SizedBox(height: Tokens.s12),
              Text(
                s.noMatchingCategory,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: Tokens.fontBody,
                  color: Tokens.textSecondaryOf(context),
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextButton(
                onPressed: () {
                  _search.clear();
                  setState(() => _query = '');
                },
                child: Text(s.clearSearch),
              ),
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      key: const ValueKey<String>('categories.searchResults'),
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      itemCount: hits.length,
      itemBuilder: (BuildContext context, int index) {
        final hit = hits[index];
        return Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () => _openCategoryForm(hit.group, edit: hit.category),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s8,
                ),
                child: Row(
                  children: <Widget>[
                    CategoryAvatar(
                      icon: _iconOf(hit.category),
                      color: _colorOf(hit.category),
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: Text.rich(
                        TextSpan(
                          children: <InlineSpan>[
                            TextSpan(
                              text: hit.group.name,
                              style: TextStyle(
                                color: Tokens.textSecondaryOf(context),
                              ),
                            ),
                            TextSpan(
                              text: ' / ',
                              style: TextStyle(
                                color: Tokens.textTertiaryOf(context),
                              ),
                            ),
                            TextSpan(
                              text: hit.category.name,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.onSurface,
                              ),
                            ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: Tokens.fontLabel),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 一级组表单（新建 / 编辑共用；名称必填、同类型不可重名）。
class _GroupFormSheet extends StatefulWidget {
  const _GroupFormSheet({
    required this.bookId,
    required this.detailType,
    required this.existingNames,
    this.edit,
  });

  final int bookId;
  final int detailType;

  /// 同类型下已有的一级组名（UI 层查重；Rust 侧查重属实施批）。
  final Set<String> existingNames;

  final CategoryGroupTreeDto? edit;

  @override
  State<_GroupFormSheet> createState() => _GroupFormSheetState();
}

class _GroupFormSheetState extends State<_GroupFormSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.edit?.name ?? '',
  );
  bool _saving = false;
  String? _error;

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

  void _onNameChanged() {
    setState(() {
      if (_error != null) _error = null;
    });
  }

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = s.categoryGroupNameRequired);
      return;
    }
    final sameAsSelf = widget.edit?.name == name;
    if (!sameAsSelf && widget.existingNames.contains(name)) {
      setState(() => _error = s.duplicateCategoryName);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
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
      setState(() {
        _saving = false;
        _error = userError(err, s, fallback: s.msgSaveFailed);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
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
                decoration: cardInputDecoration(hint: s.nameHint),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s4,
                  Tokens.s4,
                  Tokens.s4,
                  0,
                ),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.error,
                  ),
                ),
              ),
            const SizedBox(height: Tokens.s16),
            FilledButton(
              onPressed: _saving ? null : _save,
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
    required this.existingNames,
  });

  final CategoryDto? edit;
  final String initialName;

  /// 初始图标下标（null = 未设置，按分类名自动匹配）。
  final int? initialIcon;

  /// 落库的原始 icon 文本（未动图标时原样写回）。
  final String initialIconText;
  final int initialColor;

  /// 同类型下已有二级分类名（UI 层查重；Rust 侧查重属实施批）。
  final Set<String> existingNames;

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
  String? _error;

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

  void _onNameChanged() {
    setState(() {
      if (_error != null) _error = null;
    });
  }

  /// 回传名称与样式；空名 / 同类型重名就地红字，不提交。
  void _save() {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = s.enterName);
      return;
    }
    final sameAsSelf = widget.edit?.name == name;
    if (!sameAsSelf && widget.existingNames.contains(name)) {
      setState(() => _error = s.duplicateCategoryName);
      return;
    }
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
    final scheme = Theme.of(context).colorScheme;
    final color = Tokens.categoryPalette[_color];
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
                decoration: cardInputDecoration(hint: s.nameHint),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s4,
                  Tokens.s4,
                  Tokens.s4,
                  0,
                ),
                child: Text(
                  _error!,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.error,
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
            FilledButton(onPressed: _save, child: Text(s.save)),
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
    semanticsLabel: '${stringsOf(context).categoryIcon} ${index + 1}',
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
      label: '${stringsOf(context).categoryColor} ${index + 1}',
      child: InkWell(
        borderRadius: Tokens.brFull,
        onTap: () => setState(() => _color = index),
        child: SizedBox(
          width: Tokens.touchTarget,
          height: Tokens.touchTarget,
          child: Center(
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
        ),
      ),
    );
  }
}
