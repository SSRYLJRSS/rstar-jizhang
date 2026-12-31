// 分类检查结果 Sheet（Item 74）：展示 Rust 统一 resolver 产出的异常节点，
// 支持按有效类型筛选、智能保留（内容最多/最早/最新）与安全全选待删、
// 去重二次确认与批量软删；结果列表懒加载、聚类与计数缓存只在加载/筛选时重算。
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

/// 重复项智能保留策略（仅 Sheet 内存态，不持久化）。
enum CategoryKeepStrategy {
  /// 默认：关联账单笔数多者优先，其次 live 子分类多者，平手取 id 较小。
  mostContent,

  /// id 升序（创建较早）。
  oldest,

  /// id 降序（创建较新）。
  newest,
}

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
  CategoryKeepStrategy _strategy = CategoryKeepStrategy.mostContent;
  final Map<String, String> _keepByCluster = <String, String>{};
  List<CategoryCheckNodeDto> _visibleNodes = const <CategoryCheckNodeDto>[];
  List<({String key, List<CategoryCheckNodeDto> nodes})> _allClusters =
      const <({String key, List<CategoryCheckNodeDto> nodes})>[];
  List<({String key, List<CategoryCheckNodeDto> nodes})> _clusters =
      const <({String key, List<CategoryCheckNodeDto> nodes})>[];
  List<({int type, List<CategoryCheckNodeDto> nodes})> _exceptions =
      const <({int type, List<CategoryCheckNodeDto> nodes})>[];
  Map<int, int> _typeCounts = const <int, int>{};
  Future<void>? _activeLoad;
  bool _deletedSinceOpen = false;
  bool _onDeletedNotified = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (_deletedSinceOpen) {
      final pending = _activeLoad;
      if (pending == null) {
        _notifyDeletedOnce();
      } else {
        pending.whenComplete(_notifyDeletedOnce);
      }
    }
    super.dispose();
  }

  /// 删除只在关闭 Sheet 时通知父页一次，避免与 Sheet 自身的刷新并发读写。
  void _notifyDeletedOnce() {
    if (_onDeletedNotified) return;
    _onDeletedNotified = true;
    widget.onDeleted?.call();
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
  Future<void> _load({int? deletedAffected}) {
    final Future<void> future = _doLoad(deletedAffected: deletedAffected);
    _activeLoad = future;
    return future.whenComplete(() {
      if (identical(_activeLoad, future)) _activeLoad = null;
    });
  }

  Future<void> _doLoad({int? deletedAffected}) async {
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
      final remaining = _issueCount(report.nodes);
      setState(() {
        _report = report;
        _loading = false;
        // 当前筛选在重检后无节点时回到全部，避免停在空筛选。
        final type = _filterType;
        if (type != null &&
            !report.nodes.any((n) => n.effectiveDetailType == type)) {
          _filterType = null;
        }
        _rebuildCaches();
        _applyKeepDefaults(report);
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

  /// 重建筛选缓存、类型计数与聚类/异常分组；只在加载完成或切换筛选时调用。
  void _rebuildCaches() {
    final report = _report;
    if (report == null) {
      _visibleNodes = const <CategoryCheckNodeDto>[];
      _allClusters = const <({String key, List<CategoryCheckNodeDto> nodes})>[];
      _clusters = const <({String key, List<CategoryCheckNodeDto> nodes})>[];
      _exceptions = const <({int type, List<CategoryCheckNodeDto> nodes})>[];
      _typeCounts = const <int, int>{};
      return;
    }
    final counts = <int, int>{};
    for (final node in report.nodes) {
      final type = node.effectiveDetailType.toInt();
      counts[type] = (counts[type] ?? 0) + 1;
    }
    _typeCounts = counts;
    final type = _filterType;
    final visible = type == null
        ? report.nodes
        : <CategoryCheckNodeDto>[
            for (final node in report.nodes)
              if (node.effectiveDetailType == type) node,
          ];
    _visibleNodes = visible;
    _allClusters = _groupClusters(report.nodes);
    _clusters = _groupClusters(visible);
    _exceptions = _groupExceptions(visible);
  }

  /// 按当前策略为所有重复聚类重算建议保留项，并重置为默认勾选（只读态不勾选）。
  void _applyKeepDefaults(CategoryCheckReportDto report) {
    _keepByCluster.clear();
    _selected.clear();
    final clusters = _allClusters;
    for (final cluster in clusters) {
      final keep = _pickKeep(cluster.nodes, _strategy);
      if (keep != null) _keepByCluster[cluster.key] = _selectionKey(keep);
    }
    if (!report.scopeWritable) return;
    for (final cluster in clusters) {
      final keepKey = _keepByCluster[cluster.key];
      for (final node in cluster.nodes) {
        if (!node.deletable) continue;
        final key = _selectionKey(node);
        if (key != keepKey) _selected.add(key);
      }
    }
  }

  CategoryCheckNodeDto? _pickKeep(
    List<CategoryCheckNodeDto> nodes,
    CategoryKeepStrategy strategy,
  ) {
    if (nodes.isEmpty) return null;
    var best = nodes.first;
    bool better(CategoryCheckNodeDto candidate, CategoryCheckNodeDto current) {
      switch (strategy) {
        case CategoryKeepStrategy.mostContent:
          final candidateUsed = candidate.usedDetailCount.toInt();
          final currentUsed = current.usedDetailCount.toInt();
          if (candidateUsed != currentUsed) return candidateUsed > currentUsed;
          final candidateDesc = candidate.descendantLiveCount.toInt();
          final currentDesc = current.descendantLiveCount.toInt();
          if (candidateDesc != currentDesc) return candidateDesc > currentDesc;
          return candidate.id.toInt() < current.id.toInt();
        case CategoryKeepStrategy.oldest:
          return candidate.id.toInt() < current.id.toInt();
        case CategoryKeepStrategy.newest:
          return candidate.id.toInt() > current.id.toInt();
      }
    }

    for (final node in nodes.skip(1)) {
      if (better(node, best)) best = node;
    }
    return best;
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

  void _setFilter(int? type) {
    if (_filterType == type) return;
    setState(() {
      _filterType = type;
      _rebuildCaches();
    });
  }

  void _applyStrategy(CategoryKeepStrategy strategy) {
    final report = _report;
    if (report == null || _loading || _deleting) return;
    setState(() {
      _strategy = strategy;
      _applyKeepDefaults(report);
    });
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

  /// 设为保留：把该组保留项换到 [node]，原保留项改回勾选（若可删）。
  void _setKeep(
    String clusterKey,
    CategoryCheckNodeDto node,
    List<CategoryCheckNodeDto> clusterNodes,
  ) {
    final report = _report;
    if (report == null || _loading || _deleting || !report.scopeWritable) {
      return;
    }
    final newKey = _selectionKey(node);
    final oldKey = _keepByCluster[clusterKey];
    if (oldKey == newKey && !_selected.contains(newKey)) return;
    setState(() {
      _keepByCluster[clusterKey] = newKey;
      _selected.remove(newKey);
      if (oldKey != null && oldKey != newKey) {
        final oldNode = _nodeByKey(clusterNodes, oldKey);
        if (oldNode != null && oldNode.deletable) _selected.add(oldKey);
      }
    });
  }

  CategoryCheckNodeDto? _nodeByKey(
    List<CategoryCheckNodeDto> nodes,
    String key,
  ) {
    for (final node in nodes) {
      if (_selectionKey(node) == key) return node;
    }
    return null;
  }

  /// 全选待删：只勾当前筛选下的可删除项，始终跳过每组建议保留项。
  void _selectAllVisible() {
    final report = _report;
    if (report == null || _loading || _deleting || !report.scopeWritable) {
      return;
    }
    setState(() {
      for (final node in _visibleNodes) {
        final key = _selectionKey(node);
        if (!node.deletable) continue;
        final clusterKey = node.duplicateGroupKey;
        final kept = clusterKey != null && _keepByCluster[clusterKey] == key;
        if (kept) {
          _selected.remove(key);
        } else {
          _selected.add(key);
        }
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

  /// 删除确认里的「将保留 X 个」：重复聚类中不会被显式或级联软删的节点数。
  int _retainedDuplicateCount(CategoryCheckReportDto report) {
    final selectedGroupIds = <int>{
      for (final node in report.nodes)
        if (node.nodeKind == categoryNodeKindGroup &&
            node.deletable &&
            _selected.contains(_selectionKey(node)))
          node.id.toInt(),
    };
    var retained = 0;
    for (final cluster in _allClusters) {
      for (final node in cluster.nodes) {
        final key = _selectionKey(node);
        final deletedDirectly = node.deletable && _selected.contains(key);
        final cascadeDeleted =
            node.nodeKind == categoryNodeKindCategory &&
            selectedGroupIds.contains(node.parentGroupId.toInt());
        if (!deletedDirectly && !cascadeDeleted) retained += 1;
      }
    }
    return retained;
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
    final retained = _retainedDuplicateCount(report);
    final softDeleted = counts.groups + counts.categories;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: Text(s.categoryCheckConfirmTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.categoryCheckConfirmBody(
                    counts.groups,
                    counts.categories,
                    counts.cascaded,
                  ),
                ),
                const SizedBox(height: Tokens.s8),
                Text(
                  s.categoryCheckConfirmRetention(
                    retained,
                    softDeleted,
                    counts.cascaded,
                  ),
                  key: const ValueKey<String>('categoryCheck.confirmRetention'),
                ),
              ],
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
      // 只刷新 Sheet；父页重载延后到 Sheet 关闭时一次性触发。
      _deletedSinceOpen = true;
      await _load(deletedAffected: affected);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _deleteError = _cleanupErrorText(e, s);
      });
    }
  }

  List<({String key, List<CategoryCheckNodeDto> nodes})> _groupClusters(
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

  List<({int type, List<CategoryCheckNodeDto> nodes})> _groupExceptions(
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
    RstarStrings s, {
    bool includeDuplicate = true,
  }) {
    final labels = <String>[];
    for (final raw in node.issues) {
      final issue = raw.toInt();
      if (issue == categoryIssueDupGroup) {
        if (includeDuplicate) labels.add(s.categoryCheckIssueDupGroup);
      } else if (issue == categoryIssueDupCategory) {
        if (includeDuplicate) labels.add(s.categoryCheckIssueDupCategory);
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
    return _list(s);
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
    final count = _typeCounts[type] ?? 0;
    final label = _typeLabel(s, type);
    return count > 0 ? '$label $count' : label;
  }

  Widget _strategyBar(RstarStrings s) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s4,
        Tokens.s16,
        Tokens.s4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.categoryCheckStrategyHint,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Tokens.textSecondaryOf(context),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Wrap(
            spacing: Tokens.s4,
            runSpacing: Tokens.s4,
            children: <Widget>[
              _strategyChip(
                key: 'categoryCheck.strategy-most',
                label: s.categoryCheckStrategyMost,
                strategy: CategoryKeepStrategy.mostContent,
              ),
              _strategyChip(
                key: 'categoryCheck.strategy-oldest',
                label: s.categoryCheckStrategyOldest,
                strategy: CategoryKeepStrategy.oldest,
              ),
              _strategyChip(
                key: 'categoryCheck.strategy-newest',
                label: s.categoryCheckStrategyNewest,
                strategy: CategoryKeepStrategy.newest,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _strategyChip({
    required String key,
    required String label,
    required CategoryKeepStrategy strategy,
  }) {
    final enabled = !_loading && !_deleting;
    return ChoiceChip(
      key: ValueKey<String>(key),
      label: Text(label, style: const TextStyle(fontSize: Tokens.fontCaption)),
      selected: _strategy == strategy,
      visualDensity: VisualDensity.compact,
      labelPadding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
      onSelected: enabled ? (_) => _applyStrategy(strategy) : null,
    );
  }

  Widget _selectControls(RstarStrings s, CategoryCheckReportDto report) {
    final canSelectAll =
        !_loading &&
        !_deleting &&
        report.scopeWritable &&
        _visibleNodes.any((n) => n.deletable);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      child: Wrap(
        spacing: Tokens.s4,
        runSpacing: Tokens.s4,
        children: <Widget>[
          TextButton(
            key: const ValueKey<String>('categoryCheck.selectAll'),
            onPressed: canSelectAll ? _selectAllVisible : null,
            child: Text(s.categoryCheckSelectAllPending),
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

  List<Widget> _listHeader(RstarStrings s, CategoryCheckReportDto report) {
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
      if (_allClusters.isNotEmpty) _strategyBar(s),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s4,
          Tokens.s16,
          Tokens.s4,
        ),
        child: Text(
          s.categoryCheckSummary(
            _visibleNodes.length,
            _issueCount(_visibleNodes),
          ),
          style: TextStyle(
            fontSize: Tokens.fontLabel,
            fontWeight: FontWeight.w600,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      ),
      _selectControls(s, report),
    ];
  }

  Widget _list(RstarStrings s) {
    final report = _report!;
    final header = _listHeader(s, report);
    if (_clusters.isEmpty && _exceptions.isEmpty) {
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
    final clusterCount = _clusters.length;
    final exceptionCount = _exceptions.length;
    return ListView.builder(
      key: const ValueKey<String>('categoryCheck.list'),
      padding: EdgeInsets.zero,
      itemCount: header.length + clusterCount + exceptionCount + 1,
      itemBuilder: (BuildContext context, int index) {
        if (index < header.length) return header[index];
        var i = index - header.length;
        if (i < clusterCount) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: _clusterCard(_clusters[i], s),
          );
        }
        i -= clusterCount;
        if (i < exceptionCount) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: _exceptionCard(_exceptions[i], s),
          );
        }
        return const SizedBox(height: Tokens.s16);
      },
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
    final allSelected =
        cluster.nodes.isNotEmpty &&
        cluster.nodes.every((n) => _selected.contains(_selectionKey(n)));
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
          if (allSelected) _noKeepWarning(cluster.key, s),
          for (final node in cluster.nodes)
            _nodeRow(
              node,
              s,
              clusterKey: cluster.key,
              clusterNodes: cluster.nodes,
            ),
        ],
      ),
    );
  }

  Widget _noKeepWarning(String clusterKey, RstarStrings s) {
    final warn = Tokens.warnOf(context);
    return Container(
      key: ValueKey<String>('categoryCheck.noKeepWarning-$clusterKey'),
      margin: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s4),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s8,
        vertical: Tokens.s4,
      ),
      decoration: BoxDecoration(
        color: warn.withValues(alpha: Tokens.alphaMedium),
        borderRadius: Tokens.br8,
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.warning_amber_rounded, size: Tokens.iconSm, color: warn),
          const SizedBox(width: Tokens.s4),
          Expanded(
            child: Text(
              s.categoryCheckNoKeepWarning,
              style: TextStyle(fontSize: Tokens.fontCaption, color: warn),
            ),
          ),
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
          for (final node in group.nodes) _nodeRow(node, s),
        ],
      ),
    );
  }

  String? _ageLabel(
    CategoryCheckNodeDto node,
    List<CategoryCheckNodeDto>? clusterNodes,
    RstarStrings s,
  ) {
    if (clusterNodes == null || clusterNodes.length < 2) return null;
    var minId = clusterNodes.first.id.toInt();
    var maxId = minId;
    for (final item in clusterNodes) {
      final id = item.id.toInt();
      if (id < minId) minId = id;
      if (id > maxId) maxId = id;
    }
    final id = node.id.toInt();
    if (id == minId) return s.categoryCheckCreatedOlder;
    if (id == maxId) return s.categoryCheckCreatedNewer;
    return null;
  }

  Widget _nodeRow(
    CategoryCheckNodeDto node,
    RstarStrings s, {
    String? clusterKey,
    List<CategoryCheckNodeDto>? clusterNodes,
  }) {
    final report = _report;
    final scheme = Theme.of(context).colorScheme;
    final key = _selectionKey(node);
    final selected = _selected.contains(key);
    final canSelect = report != null && _canSelectNode(node, report);
    final displayName = _hasIssue(node, categoryIssueBlankLike)
        ? s.categoryCheckEmptyName
        : node.name;
    final isKeep = clusterKey != null && _keepByCluster[clusterKey] == key;
    final effectiveKeep = isKeep && !selected;
    final labels = _issueLabels(node, s);
    final chipLabels = _issueLabels(
      node,
      s,
      includeDuplicate: clusterKey == null,
    );
    final hasBookMismatch = _hasIssue(node, categoryIssueBookMismatch);
    final groupCrossBook =
        report != null &&
        report.scopeWritable &&
        node.nodeKind == categoryNodeKindGroup &&
        !node.deletable;
    final ageLabel = _ageLabel(node, clusterNodes, s);
    final usedDetails = s.categoryCheckUsedDetails(
      node.usedDetailCount.toInt(),
    );
    final sampleChildrenText = node.sampleChildren.isEmpty
        ? null
        : s.categoryCheckSampleChildren(
            node.sampleChildren,
            node.descendantLiveCount.toInt() > node.sampleChildren.length,
          );
    final canSetKeep =
        clusterKey != null &&
        report != null &&
        report.scopeWritable &&
        !_loading &&
        !_deleting &&
        !effectiveKeep;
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
      if (effectiveKeep) s.categoryCheckSuggestKeep,
      if (node.nodeKind == categoryNodeKindGroup &&
          node.descendantLiveCount > 0)
        s.categoryCheckGroupCascade(node.descendantLiveCount.toInt()),
      if (node.nodeKind == categoryNodeKindGroup && sampleChildrenText != null)
        sampleChildrenText,
      if (node.nodeKind == categoryNodeKindCategory &&
          node.parentGroupName.isNotEmpty)
        s.categoryCheckParentGroup(node.parentGroupName),
      usedDetails,
      ?ageLabel,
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
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Expanded(
                              child: Wrap(
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: Tokens.s4,
                                runSpacing: Tokens.s4,
                                children: <Widget>[
                                  Text(
                                    displayName,
                                    style: TextStyle(
                                      fontSize: Tokens.fontLabel,
                                      fontWeight: FontWeight.w600,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                  if (effectiveKeep)
                                    _pillBadge(
                                      key: ValueKey<String>(
                                        'categoryCheck.keepBadge-${node.nodeKind}-${node.id}',
                                      ),
                                      label: s.categoryCheckSuggestKeep,
                                      foreground: Tokens.incomeOf(context),
                                    )
                                  else if (selected)
                                    _pillBadge(
                                      key: ValueKey<String>(
                                        'categoryCheck.pendingBadge-${node.nodeKind}-${node.id}',
                                      ),
                                      label: s.categoryCheckPendingCleanup,
                                      foreground: Tokens.expenseOf(context),
                                    ),
                                  if (ageLabel != null)
                                    _issueChip(
                                      ageLabel,
                                      key: ValueKey<String>(
                                        'categoryCheck.ageBadge-${node.nodeKind}-${node.id}',
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (canSetKeep)
                              TextButton(
                                key: ValueKey<String>(
                                  'categoryCheck.setKeep-${node.nodeKind}-${node.id}',
                                ),
                                onPressed: () =>
                                    _setKeep(clusterKey, node, clusterNodes!),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: Tokens.s8,
                                    vertical: Tokens.s4,
                                  ),
                                  minimumSize: Size.zero,
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  textStyle: const TextStyle(
                                    fontSize: Tokens.fontCaption,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                child: Text(s.categoryCheckSetKeep),
                              ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: Tokens.s4),
                          child: Text(
                            usedDetails,
                            key: ValueKey<String>(
                              'categoryCheck.usedDetails-${node.nodeKind}-${node.id}',
                            ),
                            style: detailStyle,
                          ),
                        ),
                        if (node.nodeKind == categoryNodeKindGroup &&
                            sampleChildrenText != null)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Text(sampleChildrenText, style: detailStyle),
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
                        if (chipLabels.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: Tokens.s4),
                            child: Wrap(
                              spacing: Tokens.s4,
                              runSpacing: Tokens.s4,
                              children: <Widget>[
                                for (final label in chipLabels)
                                  _issueChip(label),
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

  Widget _pillBadge({
    Key? key,
    required String label,
    required Color foreground,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: foreground.withValues(alpha: Tokens.alphaMedium),
        borderRadius: Tokens.br12,
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          fontWeight: FontWeight.w600,
          color: foreground,
        ),
      ),
    );
  }

  Widget _issueChip(String label, {Key? key}) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: key,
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
