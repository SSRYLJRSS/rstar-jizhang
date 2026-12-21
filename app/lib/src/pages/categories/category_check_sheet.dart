// 分类检查结果 Sheet（Item 74）：展示 Rust 统一 resolver 产出的异常节点，
// 支持按有效类型筛选、全选当前筛选/清空、单选去重、二次确认与批量软删。
//
// 口径全部来自 Rust DTO：节点是否可选只看 `scopeWritable && deletable`；
// 重复聚类只收 `duplicateGroupKey != null` 的节点；孤儿/空白（key=null）只进异常项。
// 跨存储账本 `book_mismatch` 只展示不可删除（固定说明）；只读 scope 显示横幅并禁用全部勾选/删除。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 分类检查加载器（测试注入；null = 走 bridge）。
typedef CategoryCheckLoader = Future<CategoryCheckReportDto> Function(
  int scopeBookId,
);

/// 分类检查批量软删执行器（测试注入；null = 走 bridge）。
typedef CategoryCheckCleanup = Future<CategoryCleanupResultDto> Function(
  CategoryCleanupRequestDto request,
);

/// 问题枚举常量：与 Rust `CATEGORY_ISSUE_*` / DTO 契约保持同一编号。
const int categoryIssueDupGroup = 1;
const int categoryIssueDupCategory = 2;
const int categoryIssueBlankLike = 3;
const int categoryIssueOrphanMissing = 4;
const int categoryIssueOrphanDeleted = 5;
const int categoryIssueBookMismatch = 6;
const int categoryIssueTypeMismatch = 7;

/// 节点种类常量：与 Rust `CATEGORY_CHECK_NODE_*` 一致。
const int categoryNodeKindGroup = 0;
const int categoryNodeKindCategory = 1;

/// 分类检查结果 Sheet。
class CategoryCheckSheet extends StatefulWidget {
  /// 创建检查结果 Sheet。
  const CategoryCheckSheet({
    super.key,
    required this.scopeBookId,
    this.load,
    this.cleanup,
    this.onDeleted,
  });

  /// 当前作用域账本 id（检查与批量删除共用）。
  final int scopeBookId;

  /// 检查加载器（null = 走 bridge）。
  final CategoryCheckLoader? load;

  /// 批量软删执行器（null = 走 bridge）。
  final CategoryCheckCleanup? cleanup;

  /// 成功删除后的回调（分类页用来重载 _tree / 样式 / 选中组）。
  final VoidCallback? onDeleted;

  @override
  State<CategoryCheckSheet> createState() => _CategoryCheckSheetState();
}

class _CategoryCheckSheetState extends State<CategoryCheckSheet> {
  CategoryCheckReportDto? _report;
  bool _loading = true;
  bool _deleting = false;
  String? _loadError;
  String? _deleteError;
  String? _notice;
  int? _filterType; // null = 全部类型
  final Set<String> _selected = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  CategoryCheckLoader get _loader =>
      widget.load ??
      (int scopeBookId) => inspectCategories(scopeBookId: scopeBookId);

  CategoryCheckCleanup get _cleaner =>
      widget.cleanup ??
      (CategoryCleanupRequestDto request) =>
          softDeleteCategoryItems(request: request);

  String _selectionKey(CategoryCheckNodeDto node) =>
      '${node.nodeKind}:${node.id}';

  /// 加载/重检报告；[deletedAffected] 非空表示刚完成一次批量删除，成功后显示提示。
  Future<void> _load({int? deletedAffected}) async {
    if (_loading &&
        _report == null &&
        _loadError == null &&
        _deleteError == null &&
        _notice == null) {
      // initState 首次调用：字段已是初始加载态，无需再 setState。
    } else {
      setState(() {
        _loading = true;
        _loadError = null;
        _deleteError = null;
        _notice = null;
      });
    }
    try {
      final report = await _loader(widget.scopeBookId);
      if (!mounted) return;
      final s = stringsOf(context);
      // 重新检查后丢弃已不存在 / 不可删除项的选中态，避免旧选择残留。
      final selectable = <String>{
        for (final node in report.nodes)
          if (report.scopeWritable && node.deletable) _selectionKey(node),
      };
      final remaining = _issueCount(report.nodes);
      setState(() {
        _report = report;
        _loading = false;
        _selected.removeWhere((String key) => !selectable.contains(key));
        // 当前筛选在重检后无节点时回到全部，避免停在空筛选。
        final type = _filterType;
        if (type != null &&
            !report.nodes.any((n) => n.effectiveDetailType == type)) {
          _filterType = null;
        }
        // 只读态不允许任何选择。
        if (!report.scopeWritable) _selected.clear();
        _notice = deletedAffected == null
            ? null
            : s.categoryCheckDeleted(deletedAffected, remaining);
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _loadError = userError(e, s, fallback: s.categoryCheckFailed);
      });
    }
  }

  int _issueCount(List<CategoryCheckNodeDto> nodes) {
    var total = 0;
    for (final node in nodes) {
      total += node.issues.length;
    }
    return total;
  }

  String _typeLabel(RstarStrings s, int type) => switch (type) {
    0 => s.kindExpense,
    1 => s.kindIncome,
    2 => s.kindTransfer,
    3 => s.kindLoan,
    _ => s.typeSystem,
  };

  List<CategoryCheckNodeDto> _filteredNodes(CategoryCheckReportDto report) {
    final type = _filterType;
    if (type == null) return report.nodes;
    return <CategoryCheckNodeDto>[
      for (final node in report.nodes)
        if (node.effectiveDetailType == type) node,
    ];
  }

  void _setFilter(int? type) {
    if (_filterType == type) return;
    setState(() => _filterType = type);
  }

  bool _canSelectNode(
    CategoryCheckNodeDto node,
    CategoryCheckReportDto report,
  ) => !_loading && !_deleting && report.scopeWritable && node.deletable;

  void _toggle(CategoryCheckNodeDto node) {
    final report = _report;
    if (report == null || !_canSelectNode(node, report)) return;
    final key = _selectionKey(node);
    setState(() {
      if (!_selected.remove(key)) _selected.add(key);
    });
  }

  void _selectAllVisible(List<CategoryCheckNodeDto> visible) {
    final report = _report;
    if (report == null || _loading || _deleting || !report.scopeWritable) {
      return;
    }
    setState(() {
      for (final node in visible) {
        if (node.deletable) _selected.add(_selectionKey(node));
      }
    });
  }

  String _cleanupErrorText(Object e, RstarStrings s) {
    final message = e is BridgeError ? e.message : '$e';
    if (message.contains('FX_ERR:book_deleted:') ||
        message.contains('FX_ERR:legacy_audit_pending:')) {
      return s.categoryCheckStorageReadonly;
    }
    if (message.contains('CATEGORY_CHECK_ERR:')) {
      return categoryCheckErrorText(e, s);
    }
    return userError(e, s, fallback: s.categoryCheckFailed);
  }

  /// 确认弹窗计数：组级联覆盖其全部 live 子分类，同组下显式勾选不重复计。
  ({int groups, int categories, int cascaded}) _confirmCounts(
    CategoryCheckReportDto report,
  ) {
    final selected = report.nodes
        .where((n) => _selected.contains(_selectionKey(n)) && n.deletable)
        .toList();
    final groupIds = <int>{};
    var cascaded = 0;
    for (final node in selected) {
      if (node.nodeKind != categoryNodeKindGroup) continue;
      groupIds.add(node.id.toInt());
      cascaded += node.descendantLiveCount.toInt();
    }
    var explicitOutsideGroups = 0;
    for (final node in selected) {
      if (node.nodeKind != categoryNodeKindCategory) continue;
      if (!groupIds.contains(node.parentGroupId.toInt())) {
        explicitOutsideGroups += 1;
      }
    }
    return (
      groups: groupIds.length,
      categories: cascaded + explicitOutsideGroups,
      cascaded: cascaded,
    );
  }

  Future<void> _confirmDelete() async {
    final report = _report;
    if (report == null ||
        !report.scopeWritable ||
        _selected.isEmpty ||
        _deleting) {
      return;
    }
    final s = stringsOf(context);
    final counts = _confirmCounts(report);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: Text(s.categoryCheckConfirmTitle),
          content: SingleChildScrollView(
            child: Text(
              s.categoryCheckConfirmBody(
                counts.groups,
                counts.categories,
                counts.cascaded,
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('categoryCheck.confirmCancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              key: const ValueKey<String>('categoryCheck.confirmDelete'),
              style: TextButton.styleFrom(foregroundColor: scheme.error),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.delete),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    await _performDelete(report);
  }

  Future<void> _performDelete(CategoryCheckReportDto report) async {
    final s = stringsOf(context);
    final selected = report.nodes
        .where((n) => _selected.contains(_selectionKey(n)) && n.deletable)
        .toList();
    final groupIds = <int>[
      for (final n in selected)
        if (n.nodeKind == categoryNodeKindGroup) n.id.toInt(),
    ]..sort();
    final categoryIds = <int>[
      for (final n in selected)
        if (n.nodeKind == categoryNodeKindCategory) n.id.toInt(),
    ]..sort();
    if (groupIds.isEmpty && categoryIds.isEmpty) return;
    final request = CategoryCleanupRequestDto(
      scopeBookId: widget.scopeBookId,
      groupIds: Int64List.fromList(groupIds),
      categoryIds: Int64List.fromList(categoryIds),
    );
    setState(() {
      _deleting = true;
      _deleteError = null;
    });
    try {
      final result = await _cleaner(request);
      if (!mounted) return;
      final affected =
          result.affectedGroups.toInt() + result.affectedCategories.toInt();
      setState(() {
        _deleting = false;
        _selected.clear();
      });
      widget.onDeleted?.call();
      await _load(deletedAffected: affected);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _deleteError = _cleanupErrorText(e, s);
      });
    }
  }

  List<({String key, List<CategoryCheckNodeDto> nodes})> _clusters(
    List<CategoryCheckNodeDto> visible,
  ) {
    final order = <String>[];
    final map = <String, List<CategoryCheckNodeDto>>{};
    for (final node in visible) {
      final key = node.duplicateGroupKey;
      if (key == null) continue;
      var bucket = map[key];
      if (bucket == null) {
        bucket = <CategoryCheckNodeDto>[];
        map[key] = bucket;
        order.add(key);
      }
      bucket.add(node);
    }
    return <({String key, List<CategoryCheckNodeDto> nodes})>[
      for (final key in order) (key: key, nodes: map[key]!),
    ];
  }

  List<({int type, List<CategoryCheckNodeDto> nodes})> _exceptionGroups(
    List<CategoryCheckNodeDto> visible,
  ) {
    final order = <int>[];
    final map = <int, List<CategoryCheckNodeDto>>{};
    for (final node in visible) {
      if (node.duplicateGroupKey != null) continue;
      final type = node.effectiveDetailType.toInt();
      var bucket = map[type];
      if (bucket == null) {
        bucket = <CategoryCheckNodeDto>[];
        map[type] = bucket;
        order.add(type);
      }
      bucket.add(node);
    }
    return <({int type, List<CategoryCheckNodeDto> nodes})>[
      for (final type in order) (type: type, nodes: map[type]!),
    ];
  }

  bool _hasIssue(CategoryCheckNodeDto node, int issue) =>
      node.issues.any((e) => e.toInt() == issue);

  List<String> _issueLabels(
    CategoryCheckNodeDto node,
    RstarStrings s,
    int duplicateCount,
  ) {
    final labels = <String>[];
    for (final raw in node.issues) {
      final issue = raw.toInt();
      if (issue == categoryIssueDupGroup) {
        labels.add(
          duplicateCount > 0
              ? s.categoryCheckDupWith(duplicateCount)
              : s.categoryCheckIssueDupGroup,
        );
      } else if (issue == categoryIssueDupCategory) {
        labels.add(
          duplicateCount > 0
              ? s.categoryCheckDupWith(duplicateCount)
              : s.categoryCheckIssueDupCategory,
        );
      } else if (issue == categoryIssueBlankLike) {
        labels.add(s.categoryCheckIssueBlankLike);
      } else if (issue == categoryIssueOrphanMissing) {
        labels.add(s.categoryCheckIssueOrphanMissing);
      } else if (issue == categoryIssueOrphanDeleted) {
        labels.add(s.categoryCheckIssueOrphanDeleted);
      } else if (issue == categoryIssueBookMismatch) {
        labels.add(s.categoryCheckIssueBookMismatch);
      } else if (issue == categoryIssueTypeMismatch) {
        labels.add(s.categoryCheckIssueTypeMismatch);
      }
    }
    return labels;
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final report = _report;
    final showReadonly = report != null && !report.scopeWritable;
    return PickerSheet(
      title: s.categoryCheckTitle,
      scrollable: false,
      actions: <Widget>[
        IconButton(
          key: const ValueKey<String>('categoryCheck.recheck'),
          tooltip: s.categoryCheckRecheck,
          icon: const Icon(Icons.refresh),
          onPressed: _loading || _deleting ? null : () => _load(),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (showReadonly)
            _banner(
              key: const ValueKey<String>('categoryCheck.readonlyBanner'),
              text: s.categoryCheckStorageReadonly,
              background: scheme.errorContainer,
              foreground: scheme.onErrorContainer,
              icon: Icons.lock_outline,
            ),
          if (_notice != null)
            _banner(
              key: const ValueKey<String>('categoryCheck.notice'),
              text: _notice!,
              background: scheme.secondaryContainer,
              foreground: scheme.onSecondaryContainer,
              icon: Icons.check_circle_outline,
            ),
          if (_deleteError != null)
            _banner(
              key: const ValueKey<String>('categoryCheck.deleteError'),
              text: _deleteError!,
              background: scheme.errorContainer,
              foreground: scheme.onErrorContainer,
              icon: Icons.error_outline,
            ),
          Expanded(child: _buildBody(s)),
          if (!_loading &&
              _loadError == null &&
              report != null &&
              report.nodes.isNotEmpty)
            _buildFooter(s, report),
        ],
      ),
    );
  }

  Widget _banner({
    required Key key,
    required String text,
    required Color background,
    required Color foreground,
    required IconData icon,
  }) {
    return Container(
      key: key,
      margin: const EdgeInsets.fromLTRB(Tokens.s16, Tokens.s8, Tokens.s16, 0),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s12,
        vertical: Tokens.s8,
      ),
      decoration: BoxDecoration(color: background, borderRadius: Tokens.br12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: Tokens.iconSm, color: foreground),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: Tokens.fontCaption, color: foreground),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(RstarStrings s) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadError != null) {
      return _errorBody(s, _loadError!);
    }
    final report = _report;
    if (report == null) return const SizedBox.shrink();
    if (report.nodes.isEmpty) {
      return _cleanBody(s);
    }
    final visible = _filteredNodes(report);
    return _list(report, visible, s);
  }

  Widget _cleanBody(RstarStrings s) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Tokens.s24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.check_circle_outline,
              size: Tokens.iconLg,
              color: scheme.primary,
            ),
            const SizedBox(height: Tokens.s12),
            Text(
              s.categoryCheckClean,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Tokens.s12),
            TextButton(
              key: const ValueKey<String>('categoryCheck.close'),
              onPressed: () => Navigator.of(context).maybePop(),
              child: Text(s.close),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorBody(RstarStrings s, String message) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Tokens.s24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: Tokens.fontBody, color: scheme.error),
            ),
            const SizedBox(height: Tokens.s12),
            FilledButton(
              key: const ValueKey<String>('categoryCheck.retry'),
              onPressed: _load,
              child: Text(s.categoryCheckRetry),
            ),
          ],
        ),
      ),
    );
  }

  Widget _filterRow(RstarStrings s, CategoryCheckReportDto report) {
    return SingleChildScrollView(
      key: const ValueKey<String>('categoryCheck.filters'),
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s4,
      ),
      child: Row(
        children: <Widget>[
          _filterChip(
            key: const ValueKey<String>('categoryCheck.filter-all'),
            label: '${s.all} ${report.nodes.length}',
            selected: _filterType == null,
            onSelected: () => _setFilter(null),
          ),
          for (final type in const <int>[0, 1, 2, 3, 4])
            _filterChip(
              key: ValueKey<String>('categoryCheck.filter-$type'),
              label: _filterChipLabel(s, report, type),
              selected: _filterType == type,
              onSelected: () => _setFilter(type),
            ),
        ],
      ),
    );
  }

  Widget _filterChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onSelected,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: Tokens.s8),
      child: ChoiceChip(
        key: key,
        label: Text(
          label,
          style: const TextStyle(fontSize: Tokens.fontCaption),
        ),
        selected: selected,
        visualDensity: VisualDensity.compact,
        labelPadding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
        onSelected: (_) => onSelected(),
      ),
    );
  }

  String _filterChipLabel(
    RstarStrings s,
    CategoryCheckReportDto report,
    int type,
  ) {
    var count = 0;
    for (final node in report.nodes) {
      if (node.effectiveDetailType == type) count += 1;
    }
    final label = _typeLabel(s, type);
    return count > 0 ? '$label $count' : label;
  }

  Widget _selectControls(
    RstarStrings s,
    CategoryCheckReportDto report,
    List<CategoryCheckNodeDto> visible,
  ) {
    final canSelectAll =
        !_loading &&
        !_deleting &&
        report.scopeWritable &&
        visible.any((n) => n.deletable);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      child: Wrap(
        spacing: Tokens.s4,
        runSpacing: Tokens.s4,
        children: <Widget>[
          TextButton(
            key: const ValueKey<String>('categoryCheck.selectAll'),
            onPressed: canSelectAll ? () => _selectAllVisible(visible) : null,
            child: Text(s.categoryCheckSelectAllFiltered),
          ),
          TextButton(
            key: const ValueKey<String>('categoryCheck.clearSelection'),
            onPressed: _selected.isEmpty || _deleting
                ? null
                : () => setState(_selected.clear),
            child: Text(s.clearSelection),
          ),
        ],
      ),
    );
  }

  List<Widget> _listHeader(
    RstarStrings s,
    CategoryCheckReportDto report,
    List<CategoryCheckNodeDto> visible,
  ) {
    return <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s12,
          Tokens.s16,
          0,
        ),
        child: Text(
          s.categoryCheckScope,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: Tokens.textSecondaryOf(context),
          ),
        ),
      ),
      _filterRow(s, report),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s4,
          Tokens.s16,
          Tokens.s4,
        ),
        child: Text(
          s.categoryCheckSummary(visible.length, _issueCount(visible)),
          style: TextStyle(
            fontSize: Tokens.fontLabel,
            fontWeight: FontWeight.w600,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      ),
      _selectControls(s, report, visible),
    ];
  }

  Widget _list(
    CategoryCheckReportDto report,
    List<CategoryCheckNodeDto> visible,
    RstarStrings s,
  ) {
    final clusters = _clusters(visible);
    final exceptions = _exceptionGroups(visible);
    final header = _listHeader(s, report, visible);
    if (clusters.isEmpty && exceptions.isEmpty) {
      return ListView(
        key: const ValueKey<String>('categoryCheck.list'),
        padding: EdgeInsets.zero,
        children: <Widget>[
          ...header,
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s24,
              Tokens.s16,
              Tokens.s24,
            ),
            child: Center(
              child: Text(
                s.categoryCheckNoFiltered,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: Tokens.fontBody,
                  color: Tokens.textSecondaryOf(context),
                ),
              ),
            ),
          ),
        ],
      );
    }
    return ListView(
      key: const ValueKey<String>('categoryCheck.list'),
      padding: EdgeInsets.zero,
      children: <Widget>[
        ...header,
        for (final cluster in clusters)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: _clusterCard(cluster, s),
          ),
        for (final group in exceptions)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: _exceptionCard(group, s),
          ),
        const SizedBox(height: Tokens.s16),
      ],
    );
  }

  Widget _clusterCard(
    ({String key, List<CategoryCheckNodeDto> nodes}) cluster,
    RstarStrings s,
  ) {
    final first = cluster.nodes.first;
    final type = first.effectiveDetailType.toInt();
    final name = first.name.trim();
    final title = first.nodeKind == categoryNodeKindGroup
        ? s.categoryCheckDupGroupCard(name)
        : s.categoryCheckDupCategoryCard(name);
    return AppCard(
      key: ValueKey<String>('categoryCheck.cluster-${cluster.key}'),
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s8,
        Tokens.s8,
        Tokens.s8,
        Tokens.s4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              0,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Text(
              '${_typeLabel(s, type)} · $title',
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                fontWeight: FontWeight.w600,
                color: Tokens.textSecondaryOf(context),
              ),
            ),
          ),
          for (final node in cluster.nodes)
            _nodeRow(node, s, duplicateCount: cluster.nodes.length - 1),
        ],
      ),
    );
  }

  Widget _exceptionCard(
    ({int type, List<CategoryCheckNodeDto> nodes}) group,
    RstarStrings s,
  ) {
    return AppCard(
      key: ValueKey<String>('categoryCheck.exceptions-${group.type}'),
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s8,
        Tokens.s8,
        Tokens.s8,
        Tokens.s4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              0,
              Tokens.s8,
              Tokens.s4,
            ),
            child: Text(
              '${_typeLabel(s, group.type)} · ${s.categoryCheckExceptionCard}',
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                fontWeight: FontWeight.w600,
                color: Tokens.textSecondaryOf(context),
              ),
            ),
          ),
          for (final node in group.nodes) _nodeRow(node, s, duplicateCount: 0),
        ],
      ),
    );
  }

  Widget _nodeRow(
    CategoryCheckNodeDto node,
    RstarStrings s, {
    required int duplicateCount,
  }) {
    final report = _report;
    final scheme = Theme.of(context).colorScheme;
    final selected = _selected.contains(_selectionKey(node));
    final canSelect = report != null && _canSelectNode(node, report);
    final displayName = _hasIssue(node, categoryIssueBlankLike)
        ? s.categoryCheckEmptyName
        : node.name;
    final labels = _issueLabels(node, s, duplicateCount);
    final hasBookMismatch = _hasIssue(node, categoryIssueBookMismatch);
    final groupCrossBook =
        report != null &&
        report.scopeWritable &&
        node.nodeKind == categoryNodeKindGroup &&
        !node.deletable;
    final detailStyle = TextStyle(
      fontSize: Tokens.fontCaption,
      color: Tokens.textSecondaryOf(context),
    );
    final notDeletableReason = hasBookMismatch
        ? s.categoryCheckBookMismatchManual
        : groupCrossBook
        ? s.categoryCheckGroupCrossBook
        : report != null && !report.scopeWritable
        ? s.categoryCheckStorageReadonly
        : null;
    final semanticsLabel = <String>[
      displayName,
      if (node.nodeKind == categoryNodeKindGroup &&
          node.descendantLiveCount > 0)
        s.categoryCheckGroupCascade(node.descendantLiveCount.toInt()),
      if (node.nodeKind == categoryNodeKindCategory &&
          node.parentGroupName.isNotEmpty)
        s.categoryCheckParentGroup(node.parentGroupName),
      ...labels,
      selected ? s.categoryCheckStateSelected : s.categoryCheckStateUnselected,
      ?notDeletableReason,
    ].join(' ');
    return Semantics(
      container: true,
      checked: selected,
      enabled: canSelect,
      label: semanticsLabel,
      onTap: canSelect ? () => _toggle(node) : null,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: ValueKey<String>(
            'categoryCheck.node-${node.nodeKind}-${node.id}',
          ),
          onTap: canSelect ? () => _toggle(node) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Checkbox(
                  key: ValueKey<String>(
                    'categoryCheck.check-${node.nodeKind}-${node.id}',
                  ),
                  value: selected,
                  onChanged: canSelect ? (_) => _toggle(node) : null,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(
                      top: Tokens.s8,
                      bottom: Tokens.s4,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          displayName,
                          style: TextStyle(
                            fontSize: Tokens.fontLabel,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                        if (node.nodeKind == categoryNodeKindGroup &&
                            node.descendantLiveCount > 0)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Text(
                              s.categoryCheckGroupCascade(
                                node.descendantLiveCount.toInt(),
                              ),
                              style: detailStyle,
                            ),
                          ),
                        if (node.nodeKind == categoryNodeKindCategory &&
                            node.parentGroupName.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Text(
                              s.categoryCheckParentGroup(node.parentGroupName),
                              style: detailStyle,
                            ),
                          ),
                        if (labels.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Wrap(
                              spacing: Tokens.s4,
                              runSpacing: Tokens.s4,
                              children: <Widget>[
                                for (final label in labels) _issueChip(label),
                              ],
                            ),
                          ),
                        if (groupCrossBook)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Text(
                              s.categoryCheckGroupCrossBook,
                              style: detailStyle,
                            ),
                          ),
                        if (hasBookMismatch)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Text(
                              s.categoryCheckBookMismatchManual,
                              style: TextStyle(
                                fontSize: Tokens.fontCaption,
                                color: scheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _issueChip(String label) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.br12,
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildFooter(RstarStrings s, CategoryCheckReportDto report) {
    final scheme = Theme.of(context).colorScheme;
    final count = _selected.length;
    final canDelete =
        !_loading && !_deleting && report.scopeWritable && count > 0;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: scheme.outlineVariant,
            width: Tokens.borderWidth,
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s16,
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: Tokens.s12,
        runSpacing: Tokens.s8,
        children: <Widget>[
          Text(
            s.categoryCheckSelected(count),
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Tokens.textSecondaryOf(context),
            ),
          ),
          FilledButton(
            key: const ValueKey<String>('categoryCheck.delete'),
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
              disabledBackgroundColor: scheme.onSurface.withValues(alpha: 0.12),
              disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.38),
            ),
            onPressed: canDelete ? _confirmDelete : null,
            child: Text(s.categoryCheckDeleteSelected(count)),
          ),
        ],
      ),
    );
  }
}
