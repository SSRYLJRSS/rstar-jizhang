// 通用双列选择器（v5.2 UI-02）：左侧一级分组、右侧当前分组条目，两列独立滚动。
//
// 口径（docs/ui-migration-v5/02-page-specs.md §3.3、04-work-packages.md UI-02）：
// - 纯展示组件：分组、条目与跨组搜索结果全部由调用方提供，
//   组件内不访问 Rust / api.dart / 任何业务模型；
// - 复用 PickerSheet 的 safe area、28dp 顶圆角、键盘 inset 与 50%～90% 限高：
//   调用 `PickerSheet.show(..., scrollable: false)`，由本组件自行建立滚动区域；
// - 搜索跨全部一级分组，由调用方过滤后经 [DualPanePicker.searchResults] 提供；
//   结果行显示「一级分组 / 条目」路径；搜索为空恢复双列；
// - 选中态 = 8dp 圆角浅底 + 对勾 + 加粗 + 单蓝强调（不只靠颜色）；
//   左栏另有一根常占位的 3×24dp 主色竖线，未选中时透明，文字不左右跳动；
// - 左右两栏行间都有 1px 发丝线（左栏左右内缩 16dp，右栏左 16dp / 右 12dp）；
// - 所有可点行不小于 [Tokens.touchTarget]（48dp），长名称单行省略。
library;

import 'package:material_ui/material_ui.dart';

import '../../l10n.dart';
import '../tokens.dart';

/// 双列选择器的一级分组（纯展示数据；[id] 的语义由调用方决定）。
class DualPaneGroup<T> {
  /// 创建一级分组。
  const DualPaneGroup({
    required this.id,
    required this.title,
    required this.items,
  });

  /// 分组标识（与 [DualPanePicker.idOf] 返回的条目标识同域）。
  final Object id;

  /// 分组名称（调用方从数据或 l10n 传入）。
  final String title;

  /// 分组内条目（按调用方给定顺序展示）。
  final List<T> items;
}

/// 跨组搜索命中：调用方过滤得到，并带上所属一级分组用于「分组 / 条目」路径展示。
class DualPaneSearchHit<T> {
  /// 创建搜索命中。
  const DualPaneSearchHit({required this.group, required this.item});

  /// 条目所属一级分组。
  final DualPaneGroup<T> group;

  /// 命中的条目。
  final T item;
}

/// 通用双列选择器：`DualPanePicker<T>(groups: ..., titleOf: ..., onSelected: ...)`。
///
/// 用法（分类选择器等，文案由调用方从 l10n 传入）：
///
/// ```dart
/// PickerSheet.show<Object?>(
///   context: context,
///   title: title,
///   scrollable: false,
///   child: DualPanePicker<CategoryDto>(
///     groups: groups,
///     titleOf: (c) => c.name,
///     idOf: (c) => c.id,
///     selectedId: currentId,
///     onSelected: (group, c) => Navigator.pop(context, ...),
///     onSearchChanged: onSearchChanged,
///     searchResults: searchResults,
///   ),
/// );
/// ```
///
/// - [groups]：一级分组与条目（调用方数据）；
/// - [titleOf] / [idOf]：条目名称与稳定标识；
/// - [onSelected]：点条目回调（不自动关闭 Sheet，由调用方决定导航）；
/// - [selectedId]：当前选中条目的标识（只影响展示）；
/// - [initialGroupId]：初始展开的分组；缺省时按 [selectedId] 反查，再退到首个非空分组；
/// - [leadingOf]：条目左侧装饰（如分类圆标），为 null 时不占位；
/// - [onSearchChanged]：非 null 时显示搜索框，键入即回调（结果过滤由调用方完成）；
/// - [searchResults]：搜索为关键字时展示的跨组命中（顺序即展示顺序）；
/// - [searchHint] / [emptyResultText] / [clearSearchText]：文案覆盖，缺省取 l10n。
class DualPanePicker<T> extends StatefulWidget {
  /// 创建双列选择器。
  const DualPanePicker({
    super.key,
    required this.groups,
    required this.titleOf,
    required this.idOf,
    required this.onSelected,
    this.selectedId,
    this.initialGroupId,
    this.leadingOf,
    this.onSearchChanged,
    this.onGroupSelected,
    this.searchResults,
    this.searchHint,
    this.searchTrailing,
    this.emptyGroupBuilder,
    this.emptyResultText,
    this.clearSearchText,
  });

  /// 一级分组列表（顺序即展示顺序）。
  final List<DualPaneGroup<T>> groups;

  /// 条目名称。
  final String Function(T item) titleOf;

  /// 条目稳定标识（用于选中态判断）。
  final Object Function(T item) idOf;

  /// 点条目回调。
  final void Function(DualPaneGroup<T> group, T item) onSelected;

  /// 当前选中条目标识（null 表示无选中）。
  final Object? selectedId;

  /// 初始展开的分组标识。
  final Object? initialGroupId;

  /// 条目左侧装饰（如分类圆标）。
  final Widget? Function(T item)? leadingOf;

  /// 搜索关键字变化回调；非 null 时显示搜索框。
  final ValueChanged<String>? onSearchChanged;

  /// 用户切换左列一级组时的回调（调用方据此知道「当前一级」）。
  final ValueChanged<DualPaneGroup<T>>? onGroupSelected;

  /// 跨组搜索命中（调用方已过滤；null 视为空）。
  final List<DualPaneSearchHit<T>>? searchResults;

  /// 搜索框占位文案（缺省取 l10n）。
  final String? searchHint;

  /// 搜索框同一行右侧、框外的动作槽（如「+」新建菜单）；null 时不占位。
  ///
  /// 放在框外而不是 suffixIcon：输入时右侧已有清除按钮，两个图标挤在框内
  /// 容易误触（设计稿 8.1 选 B）。
  final Widget? searchTrailing;

  /// 当前一级组没有二级分类时右列的替代内容（如空态 + 新建入口）；
  /// null 时保持空白列表。
  final Widget Function(DualPaneGroup<T> group)? emptyGroupBuilder;

  /// 无结果文案（缺省取 l10n）。
  final String? emptyResultText;

  /// 清除搜索动作文案（缺省取 l10n）。
  final String? clearSearchText;

  /// 左列（一级分组）宽度。
  static const double groupPaneWidth = 108;

  /// 左列（一级分组）列表 key。
  static const Key groupListKey = ValueKey<String>('dualPanePicker.groupList');

  /// 右列（分组内条目）列表 key。
  static const Key itemListKey = ValueKey<String>('dualPanePicker.itemList');

  /// 搜索时跨组结果列表 key。
  static const Key searchResultListKey = ValueKey<String>(
    'dualPanePicker.searchResultList',
  );

  /// 搜索输入框 key。
  static const Key searchFieldKey = ValueKey<String>(
    'dualPanePicker.searchField',
  );

  /// 搜索框尾部清除按钮 key。
  static const Key clearSearchKey = ValueKey<String>(
    'dualPanePicker.clearSearch',
  );

  /// 无结果空态的清除搜索按钮 key。
  static const Key emptyClearButtonKey = ValueKey<String>(
    'dualPanePicker.emptyClear',
  );

  @override
  State<DualPanePicker<T>> createState() => _DualPanePickerState<T>();
}

class _DualPanePickerState<T> extends State<DualPanePicker<T>> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _groupScrollController = ScrollController();
  final ScrollController _itemScrollController = ScrollController();

  /// 无分组时的哨兵标识（避免每次 rebuild 都重算初始分组）。
  static const Object _noGroup = Object();

  late Object _activeGroupId;

  @override
  void initState() {
    super.initState();
    _activeGroupId = _resolveInitialGroupId();
  }

  @override
  void didUpdateWidget(covariant DualPanePicker<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 新建一级分类后调用方会用新 id 作为 initialGroupId 重开数据：
    // 主动切过去，而不是停在旧组（列表本身由调用方换一份新快照重建）。
    final requested = widget.initialGroupId;
    if (requested != null &&
        requested != oldWidget.initialGroupId &&
        _hasGroup(requested)) {
      _activeGroupId = requested;
      if (_itemScrollController.hasClients) _itemScrollController.jumpTo(0);
      return;
    }
    if (!_hasGroup(_activeGroupId)) {
      _activeGroupId = _resolveInitialGroupId();
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _groupScrollController.dispose();
    _itemScrollController.dispose();
    super.dispose();
  }

  bool _hasGroup(Object id) => widget.groups.any((g) => g.id == id);

  Object _resolveInitialGroupId() {
    final initial = widget.initialGroupId;
    if (initial != null && _hasGroup(initial)) return initial;
    final selectedId = widget.selectedId;
    if (selectedId != null) {
      for (final group in widget.groups) {
        if (group.items.any((item) => widget.idOf(item) == selectedId)) {
          return group.id;
        }
      }
    }
    for (final group in widget.groups) {
      if (group.items.isNotEmpty) return group.id;
    }
    return widget.groups.isEmpty ? _noGroup : widget.groups.first.id;
  }

  DualPaneGroup<T>? get _activeGroup {
    for (final group in widget.groups) {
      if (group.id == _activeGroupId) return group;
    }
    return null;
  }

  bool get _searching => _searchController.text.trim().isNotEmpty;

  void _handleQueryChanged(String value) {
    setState(() {});
    widget.onSearchChanged?.call(value);
  }

  void _clearSearch() {
    if (_searchController.text.isEmpty) return;
    _searchController.clear();
    _handleQueryChanged('');
  }

  void _selectGroup(DualPaneGroup<T> group) {
    if (group.id == _activeGroupId) return;
    setState(() => _activeGroupId = group.id);
    if (_itemScrollController.hasClients) _itemScrollController.jumpTo(0);
    widget.onGroupSelected?.call(group);
  }

  @override
  Widget build(BuildContext context) {
    final strings = stringsOf(context);
    return Column(
      children: <Widget>[
        if (widget.onSearchChanged != null) _buildSearchField(context, strings),
        Expanded(child: _buildBody(context, strings)),
      ],
    );
  }

  Widget _buildBody(BuildContext context, RstarStrings strings) {
    if (!_searching) return _buildPanes(context);
    final hits = widget.searchResults ?? <DualPaneSearchHit<T>>[];
    if (hits.isEmpty) return _buildEmptyResult(context, strings);
    return _buildSearchResults(context, hits);
  }

  // --------------------------------------------------------------------------
  // 搜索
  // --------------------------------------------------------------------------

  Widget _buildSearchField(BuildContext context, RstarStrings strings) {
    final scheme = Theme.of(context).colorScheme;
    final hasQuery = _searchController.text.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s8,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              key: DualPanePicker.searchFieldKey,
              controller: _searchController,
              onChanged: _handleQueryChanged,
              textInputAction: TextInputAction.search,
              cursorColor: scheme.primary,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurface,
              ),
              decoration: InputDecoration(
                hintText: widget.searchHint ?? strings.searchCategoryHint,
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
                        key: DualPanePicker.clearSearchKey,
                        icon: const Icon(Icons.close),
                        iconSize: Tokens.iconMd,
                        color: Tokens.textSecondaryOf(context),
                        tooltip: widget.clearSearchText ?? strings.clearSearch,
                        onPressed: _clearSearch,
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
          if (widget.searchTrailing != null) ...<Widget>[
            const SizedBox(width: Tokens.s8),
            SizedBox(
              width: Tokens.touchTarget,
              height: Tokens.touchTarget,
              child: widget.searchTrailing,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyResult(BuildContext context, RstarStrings strings) {
    final message = widget.emptyResultText ?? strings.noMatchingCategory;
    final clearLabel = widget.clearSearchText ?? strings.clearSearch;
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
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: Tokens.textSecondaryOf(context),
              ),
            ),
            const SizedBox(height: Tokens.s8),
            TextButton(
              key: DualPanePicker.emptyClearButtonKey,
              onPressed: _clearSearch,
              style: TextButton.styleFrom(
                foregroundColor: Tokens.accentOf(context),
                minimumSize: const Size(Tokens.touchTarget, Tokens.touchTarget),
                textStyle: const TextStyle(fontSize: Tokens.fontBody),
              ),
              child: Text(clearLabel),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchResults(
    BuildContext context,
    List<DualPaneSearchHit<T>> hits,
  ) {
    return ListView.builder(
      key: DualPanePicker.searchResultListKey,
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      itemCount: hits.length,
      itemBuilder: (BuildContext context, int index) {
        final hit = hits[index];
        final title = widget.titleOf(hit.item);
        final selected = widget.idOf(hit.item) == widget.selectedId;
        return _buildRow(
          context,
          selected: selected,
          leading: widget.leadingOf?.call(hit.item),
          title: _buildPathTitle(
            context,
            groupTitle: hit.group.title,
            itemTitle: title,
            selected: selected,
          ),
          onTap: () => widget.onSelected(hit.group, hit.item),
        );
      },
    );
  }

  /// 「一级分组 / 条目」路径文本：分组名用次文字色，条目名用主文字色。
  Widget _buildPathTitle(
    BuildContext context, {
    required String groupTitle,
    required String itemTitle,
    required bool selected,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        children: <InlineSpan>[
          TextSpan(
            text: groupTitle,
            style: TextStyle(color: Tokens.textSecondaryOf(context)),
          ),
          TextSpan(
            text: ' / ',
            style: TextStyle(color: Tokens.textTertiaryOf(context)),
          ),
          TextSpan(
            text: itemTitle,
            style: TextStyle(
              color: selected ? scheme.primary : scheme.onSurface,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: Tokens.fontBody),
    );
  }

  // --------------------------------------------------------------------------
  // 双列
  // --------------------------------------------------------------------------

  Widget _buildPanes(BuildContext context) {
    final group = _activeGroup;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(
          width: DualPanePicker.groupPaneWidth,
          child: _buildGroupList(context),
        ),
        // 发丝线分隔两列（v5.2：表面色 + 1px 发丝线）
        Container(width: Tokens.borderWidth, color: Tokens.hairlineOf(context)),
        Expanded(child: _buildItemList(context, group)),
      ],
    );
  }

  Widget _buildGroupList(BuildContext context) {
    return ListView.builder(
      key: DualPanePicker.groupListKey,
      controller: _groupScrollController,
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      itemCount: widget.groups.length,
      itemBuilder: (BuildContext context, int index) {
        final group = widget.groups[index];
        final selected = group.id == _activeGroupId;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildGroupTile(context, group, selected),
            if (index < widget.groups.length - 1)
              Container(
                height: Tokens.borderWidth,
                margin: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                color: Tokens.hairlineOf(context),
              ),
          ],
        );
      },
    );
  }

  Widget _buildGroupTile(
    BuildContext context,
    DualPaneGroup<T> group,
    bool selected,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: Tokens.br8,
          onTap: () => _selectGroup(group),
          child: Container(
            constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
            decoration: BoxDecoration(
              color: selected ? Tokens.fillOf(context) : Tokens.transparent,
              borderRadius: Tokens.br8,
            ),
            child: Row(
              children: <Widget>[
                // 竖线始终占位：未选中时透明，避免文字左右跳动。
                Container(
                  width: Tokens.selectionBarWidth,
                  height: Tokens.selectionBarHeight,
                  decoration: BoxDecoration(
                    color: selected ? scheme.primary : Tokens.transparent,
                    borderRadius: Tokens.brFull,
                  ),
                ),
                const SizedBox(width: Tokens.s8),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: Tokens.s12,
                      horizontal: Tokens.s4,
                    ),
                    child: Text(
                      group.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: selected ? scheme.primary : scheme.onSurface,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildItemList(BuildContext context, DualPaneGroup<T>? group) {
    final List<T> items = group?.items ?? const <Never>[];
    final emptyBuilder = widget.emptyGroupBuilder;
    if (items.isEmpty && group != null && emptyBuilder != null) {
      return emptyBuilder(group);
    }
    return ListView.builder(
      key: DualPanePicker.itemListKey,
      controller: _itemScrollController,
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      itemCount: items.length,
      itemBuilder: (BuildContext context, int index) {
        final item = items[index];
        final title = widget.titleOf(item);
        final selected = widget.idOf(item) == widget.selectedId;
        final row = _buildRow(
          context,
          selected: selected,
          leading: widget.leadingOf?.call(item),
          title: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontBody,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected
                  ? Theme.of(context).colorScheme.primary
                  : Theme.of(context).colorScheme.onSurface,
            ),
          ),
          onTap: () {
            final owner = group;
            if (owner != null) widget.onSelected(owner, item);
          },
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            row,
            if (index < items.length - 1)
              Container(
                height: Tokens.borderWidth,
                margin: const EdgeInsets.only(
                  left: Tokens.s16,
                  right: Tokens.s12,
                ),
                color: Tokens.hairlineOf(context),
              ),
          ],
        );
      },
    );
  }

  /// 统一行：48dp 最小高度 + 语义（button / selected）+ 选中对勾。
  Widget _buildRow(
    BuildContext context, {
    required bool selected,
    required Widget? leading,
    required Widget title,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: Tokens.br8,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
            decoration: BoxDecoration(
              color: selected ? Tokens.fillOf(context) : Tokens.transparent,
              borderRadius: Tokens.br8,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s16,
                vertical: Tokens.s8,
              ),
              child: Row(
                children: <Widget>[
                  if (leading != null) ...<Widget>[
                    leading,
                    const SizedBox(width: Tokens.s12),
                  ],
                  Expanded(child: title),
                  if (selected) ...<Widget>[
                    const SizedBox(width: Tokens.s8),
                    Icon(
                      Icons.check,
                      size: Tokens.iconMd,
                      color: Tokens.accentOf(context),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
