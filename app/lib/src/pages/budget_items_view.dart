// 周期预算（budget_items / budget_groups）展示与编辑（F2-04 / v7）。
//
// 月度 budgets 保留原页面；本文件只消费 budget_items，避免两套额度相加。
library;

import 'package:material_ui/material_ui.dart';

import '../budget_period.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/card_input.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 一行周期预算：预算项 + 当前窗口统计。
class BudgetItemRow {
  /// 创建行。
  const BudgetItemRow({
    required this.item,
    required this.stats,
    required this.startMs,
    required this.endMs,
  });

  /// 预算项。
  final BudgetItemDto item;

  /// 当前窗口统计。
  final BudgetStatsDto stats;

  /// 窗口起点（含）。
  final int startMs;

  /// 窗口终点（不含）。
  final int endMs;

  /// 当前可用额（预算额 + 结转 − 转出 − 已用/已收入/结余）。
  int get remainingCents {
    final base =
        item.amountCents.toInt() +
        item.carryOverCents.toInt() -
        item.transferAmountCents.toInt();
    return switch (item.detailType.toInt()) {
      1 => base - stats.incomeCents.toInt(),
      2 => base - stats.balanceCents.toInt(),
      _ => base - stats.expenseCents.toInt(),
    };
  }
}

/// 周期预算快照（测试可注入，页面不触库）。
class BudgetItemsSnapshot {
  /// 创建快照。
  const BudgetItemsSnapshot({required this.groups, required this.rows});

  /// 分组。
  final List<BudgetGroupDto> groups;

  /// 预算行。
  final List<BudgetItemRow> rows;
}

/// 周期预算加载器。
typedef BudgetItemsLoader = Future<BudgetItemsSnapshot> Function();

/// 周期预算列表（纯展示）。
class BudgetItemsView extends StatelessWidget {
  /// 创建视图。
  const BudgetItemsView({
    super.key,
    required this.snapshot,
    required this.onAdd,
    required this.onEdit,
    required this.onDelete,
    required this.onTransfer,
    required this.onAddGroup,
    this.onEditGroup,
    this.onDeleteGroup,
    this.onOpen,
  });

  /// 数据。
  final BudgetItemsSnapshot snapshot;

  /// 新建。
  final VoidCallback onAdd;

  /// 编辑。
  final ValueChanged<BudgetItemRow> onEdit;

  /// 删除。
  final ValueChanged<BudgetItemRow> onDelete;

  /// 转移。
  final VoidCallback onTransfer;

  /// 新建分组。
  final VoidCallback onAddGroup;

  /// 编辑分组（null = 不显示入口）。
  final ValueChanged<BudgetGroupDto>? onEditGroup;

  /// 删除分组（null = 不显示入口）。
  final ValueChanged<BudgetGroupDto>? onDeleteGroup;

  /// 打开详情。
  final ValueChanged<BudgetItemRow>? onOpen;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    if (snapshot.rows.isEmpty) {
      return EmptyState(
        message: s.budgetItemEmpty,
        action: FilledButton(onPressed: onAdd, child: Text(s.newBudgetItem)),
      );
    }
    final byGroup = <int, List<BudgetItemRow>>{};
    for (final row in snapshot.rows) {
      byGroup
          .putIfAbsent(row.item.groupId.toInt(), () => <BudgetItemRow>[])
          .add(row);
    }
    final children = <Widget>[];
    for (final group in snapshot.groups) {
      final rows = byGroup.remove(group.id.toInt());
      if (rows == null || rows.isEmpty) continue;
      children.add(SectionHeader(group.name));
      for (final row in rows) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s8),
            child: _BudgetItemCard(
              row: row,
              onTap: onOpen == null ? null : () => onOpen!(row),
              onEdit: () => onEdit(row),
              onDelete: () => onDelete(row),
            ),
          ),
        );
      }
    }
    final ungrouped = byGroup.remove(0) ?? const <BudgetItemRow>[];
    if (ungrouped.isNotEmpty) {
      children.add(SectionHeader(s.budgetUngrouped));
      for (final row in ungrouped) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s8),
            child: _BudgetItemCard(
              row: row,
              onTap: onOpen == null ? null : () => onOpen!(row),
              onEdit: () => onEdit(row),
              onDelete: () => onDelete(row),
            ),
          ),
        );
      }
    }
    // 分组被删但预算项仍引用旧 id：按未分组兜底，不能丢行。
    for (final entry in byGroup.entries) {
      BudgetGroupDto? group;
      for (final g in snapshot.groups) {
        if (g.id == entry.key) group = g;
      }
      children.add(
        SectionHeader(
          group?.name ?? s.budgetUngrouped,
          trailing: group == null
              ? null
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (onEditGroup != null)
                      IconButton(
                        tooltip: s.editGroup,
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => onEditGroup!(group!),
                      ),
                    if (onDeleteGroup != null)
                      IconButton(
                        tooltip: s.delete,
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => onDeleteGroup!(group!),
                      ),
                  ],
                ),
        ),
      );
      for (final row in entry.value) {
        children.add(
          _BudgetItemCard(
            row: row,
            onTap: onOpen == null ? null : () => onOpen!(row),
            onEdit: () => onEdit(row),
            onDelete: () => onDelete(row),
          ),
        );
      }
    }
    children.add(
      Padding(
        padding: const EdgeInsets.only(top: Tokens.s8),
        child: Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          children: <Widget>[
            OutlinedButton.icon(
              onPressed: onTransfer,
              icon: const Icon(Icons.swap_horiz),
              label: Text(s.budgetTransfer),
            ),
            OutlinedButton.icon(
              onPressed: onAddGroup,
              icon: const Icon(Icons.create_new_folder_outlined),
              label: Text(s.newBudgetGroup),
            ),
          ],
        ),
      ),
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s32,
      ),
      children: children,
    );
  }
}

class _BudgetItemCard extends StatelessWidget {
  const _BudgetItemCard({
    required this.row,
    required this.onEdit,
    required this.onDelete,
    this.onTap,
  });

  final BudgetItemRow row;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final item = row.item;
    final target = switch (item.detailType.toInt()) {
      1 => s.budgetTargetIncome,
      2 => s.budgetTargetBalance,
      _ => s.budgetTargetExpense,
    };
    final used = switch (item.detailType.toInt()) {
      1 => row.stats.incomeCents.toInt(),
      2 => row.stats.balanceCents.toInt(),
      _ => row.stats.expenseCents.toInt(),
    };
    final total =
        item.amountCents.toInt() +
        item.carryOverCents.toInt() -
        item.transferAmountCents.toInt();
    final remaining = row.remainingCents;
    return AppCard(
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(Tokens.s16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  _iconOf(item.icon),
                  size: Tokens.iconLg,
                  color: scheme.primary,
                ),
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        item.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        '$target · ${_periodText(s, item)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  onSelected: (value) {
                    if (value == 'edit') onEdit();
                    if (value == 'delete') onDelete();
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(value: 'edit', child: Text(s.edit)),
                    PopupMenuItem<String>(
                      value: 'delete',
                      child: Text(s.delete),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: Tokens.s12),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '${s.budgetUsed} ${formatCents(used)} / ${formatCents(total)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
                Text(
                  remaining >= 0
                      ? '${s.budgetRemaining} ${formatCents(remaining)}'
                      : '${s.budgetOverspentBy} ${formatCents(-remaining)}',
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    color: remaining < 0 ? scheme.error : scheme.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Tokens.s8),
            BudgetProgressBar(
              usedCents: used,
              totalCents: total,
              height: Tokens.progressBarHeight,
            ),
            if (item.carryOverCents != 0 ||
                item.transferAmountCents != 0 ||
                item.showHome) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              Wrap(
                spacing: Tokens.s8,
                runSpacing: Tokens.s4,
                children: <Widget>[
                  if (item.carryOverCents != 0)
                    _tag(
                      context,
                      '${s.budgetCarry} ${formatCents(item.carryOverCents.toInt())}',
                    ),
                  if (item.transferAmountCents != 0)
                    _tag(
                      context,
                      '${s.budgetTransfer} ${formatCents(item.transferAmountCents.toInt())}',
                    ),
                  if (item.showHome) _tag(context, s.budgetShowHome),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _tag(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s8,
        vertical: Tokens.s4 / 2,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: Tokens.brFull,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  String _periodText(RstarStrings s, BudgetItemDto item) {
    final base = s.budgetPeriodName(item.periodType.toInt());
    if (item.periodType.toInt() == kBudgetPeriodCustom) {
      return '$base ${item.periodNum} 天';
    }
    return base;
  }

  IconData _iconOf(String name) => switch (name) {
    'restaurant' => Icons.restaurant_outlined,
    'shopping' => Icons.shopping_bag_outlined,
    'transport' => Icons.directions_bus_outlined,
    'home' => Icons.home_outlined,
    _ => Icons.savings_outlined,
  };
}

/// 周期预算新建/编辑 Sheet 的入口。
Future<bool?> showBudgetItemForm(
  BuildContext context, {
  required int bookId,
  required List<BudgetGroupDto> groups,
  BudgetItemDto? edit,
  BudgetItemDto? seed,
}) {
  return showModalBottomSheet<bool>(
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
    builder: (_) => _BudgetItemFormSheet(
      bookId: bookId,
      groups: groups,
      edit: edit,
      seed: seed,
    ),
  );
}

class _BudgetItemFormSheet extends StatefulWidget {
  const _BudgetItemFormSheet({
    required this.bookId,
    required this.groups,
    this.edit,
    this.seed,
  });

  final int bookId;
  final List<BudgetGroupDto> groups;
  final BudgetItemDto? edit;
  final BudgetItemDto? seed;

  @override
  State<_BudgetItemFormSheet> createState() => _BudgetItemFormSheetState();
}

class _BudgetItemFormSheetState extends State<_BudgetItemFormSheet> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _periodNumText = TextEditingController(
    text: '30',
  );
  int _target = 0;
  int _period = 0;
  int _periodNum = 30;
  int _groupId = 0;
  bool _carry = false;
  bool _showHome = true;
  bool _saving = false;
  String? _error;
  BudgetScopeDto _scope = const BudgetScopeDto();
  List<CategoryGroupTreeDto> _categoryTree = <CategoryGroupTreeDto>[];
  List<AccountRowDto> _accounts = <AccountRowDto>[];
  List<TagDto> _tags = <TagDto>[];
  List<MemberDto> _members = <MemberDto>[];
  List<ShopDto> _shops = <ShopDto>[];

  BudgetItemDto? get _source => widget.edit ?? widget.seed;

  @override
  void initState() {
    super.initState();
    final item = _source;
    if (item != null) {
      _name.text = item.name;
      _target = item.detailType.toInt().clamp(0, 2);
      _period = item.periodType.toInt().clamp(0, 4);
      _periodNum = item.periodNum.toInt().clamp(1, 3650);
      _groupId = item.groupId.toInt();
      _carry = item.isCarryOver;
      _showHome = item.showHome;
      _amount.text = formatCents(item.amountCents.toInt());
      _scope = BudgetScopeDto.parse(item.scopeJson);
    }
    _loadDictionaries();
  }

  @override
  void dispose() {
    _name.dispose();
    _amount.dispose();
    _periodNumText.dispose();
    super.dispose();
  }

  Future<void> _loadDictionaries() async {
    try {
      final results = await Future.wait(<Future<Object>>[
        listCategoryTree(bookId: widget.bookId, storageType: 0),
        listAccountsFull(bookId: widget.bookId),
        listTags(bookId: widget.bookId),
        listMembers(bookId: widget.bookId),
        listShops(bookId: widget.bookId),
      ]);
      if (!mounted) return;
      setState(() {
        _categoryTree = results[0] as List<CategoryGroupTreeDto>;
        _accounts = (results[1] as AccountsPageDto).accounts;
        _tags = results[2] as List<TagDto>;
        _members = results[3] as List<MemberDto>;
        _shops = results[4] as List<ShopDto>;
      });
    } catch (_) {
      // 字典失败不阻塞金额/名称保存；范围选择仍可用空列表。
    }
  }

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = s.budgetItemNameRequired);
      return;
    }
    final cents = _parseCents(_amount.text);
    if (cents == null || cents < 0) {
      setState(() => _error = s.budgetAmountRequired);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await saveBudgetItem(
        input: BudgetItemSaveInput(
          id: widget.edit?.id ?? 0,
          bookId: widget.bookId,
          groupId: _groupId,
          name: name,
          icon: widget.edit?.icon ?? '',
          amountCents: cents,
          detailType: _target,
          periodType: _period,
          periodNum: _period == kBudgetPeriodCustom ? _periodNum : 0,
          startMs: _source?.startMs ?? 0,
          endMs: _source?.endMs ?? 0,
          isRepeat: true,
          isCarryOver: _target == 0 && _carry,
          nextCarryOverMs: widget.edit?.nextCarryOverMs ?? 0,
          carryOverCents: widget.edit?.carryOverCents ?? 0,
          scopeJson: _scope.isEmpty ? '' : _scope.encode(),
          sort: widget.edit?.sort ?? 0,
          showHome: _showHome,
        ),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.msgSaveFailed);
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return PickerSheet(
      scrollable: false,
      title: widget.edit == null ? s.newBudgetItem : s.editBudgetItem,
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(onPressed: _saving ? null : _save, child: Text(s.save)),
      ],
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
        children: <Widget>[
          SectionHeader(s.budgetTarget),
          AppCard(
            child: PillTabs(
              items: <String>[
                s.budgetTargetExpense,
                s.budgetTargetIncome,
                s.budgetTargetBalance,
              ],
              selectedIndex: _target,
              onChanged: (i) => setState(() => _target = i),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetName),
          AppCard(
            child: TextField(
              controller: _name,
              decoration: cardInputDecoration(label: s.budgetName),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetPeriodLabel),
          AppCard(
            child: Column(
              children: <Widget>[
                PillTabs(
                  items: <String>[
                    s.budgetPeriodMonth,
                    s.budgetPeriodYear,
                    s.budgetPeriodWeek,
                    s.budgetPeriodDay,
                    s.budgetPeriodCustom,
                  ],
                  selectedIndex: _period,
                  onChanged: (i) => setState(() => _period = i),
                ),
                if (_period == kBudgetPeriodCustom)
                  Padding(
                    padding: const EdgeInsets.only(top: Tokens.s8),
                    child: TextField(
                      keyboardType: TextInputType.number,
                      decoration: cardInputDecoration(
                        label: s.budgetCustomDays,
                      ),
                      controller: _periodNumText,
                      onChanged: (v) =>
                          _periodNum = int.tryParse(v)?.clamp(1, 3650) ?? 30,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetAmount),
          AppCard(
            child: TextField(
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: cardInputDecoration(label: s.budgetAmount),
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetGroup),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                GroupedListTile(
                  icon: Icons.folder_outlined,
                  title: s.budgetUngrouped,
                  trailing: _groupId == 0 ? const Icon(Icons.check) : null,
                  onTap: () => setState(() => _groupId = 0),
                ),
                for (final g in widget.groups)
                  GroupedListTile(
                    icon: Icons.folder_outlined,
                    title: g.name,
                    trailing: _groupId == g.id.toInt()
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () => setState(() => _groupId = g.id.toInt()),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetScope),
          _scopeTile(
            context,
            title: s.budgetScopeCategory,
            count: _scope.groups.length + _scope.categories.length,
            onTap: _pickCategories,
          ),
          _scopeTile(
            context,
            title: s.budgetScopeAccount,
            count: _scope.accounts.length,
            onTap: _pickAccounts,
          ),
          _scopeTile(
            context,
            title: s.budgetScopeMember,
            count: _scope.members.length,
            onTap: _pickMembers,
          ),
          _scopeTile(
            context,
            title: s.budgetScopeShop,
            count: _scope.shops.length,
            onTap: _pickShops,
          ),
          _scopeTile(
            context,
            title: s.budgetScopeTag,
            count: _scope.tags.length,
            onTap: _pickTags,
          ),
          const SizedBox(height: Tokens.s12),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                SwitchListTile(
                  title: Text(s.budgetCarryOver),
                  subtitle: Text(s.budgetCarryOverHint),
                  value: _carry,
                  onChanged: _target == 0
                      ? (v) => setState(() => _carry = v)
                      : null,
                ),
                SwitchListTile(
                  title: Text(s.budgetShowHome),
                  value: _showHome,
                  onChanged: (v) => setState(() => _showHome = v),
                ),
              ],
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _scopeTile(
    BuildContext context, {
    required String title,
    required int count,
    required VoidCallback onTap,
  }) {
    return AppCard(
      padding: EdgeInsets.zero,
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      onTap: onTap,
      child: GroupedListTile(
        icon: Icons.label_outline,
        title: title,
        subtitle: count == 0 ? sAll : '$count',
        showChevron: true,
      ),
    );
  }

  String get sAll => stringsOf(context).budgetScopeAll;

  Future<void> _pickCategories() async {
    final groups = <int, String>{};
    final categories = <int, String>{};
    for (final g in _categoryTree) {
      groups[g.id.toInt()] = g.name;
      for (final c in g.categories) {
        categories[c.id.toInt()] = '${g.name} / ${c.name}';
      }
    }
    final picked = await _pickIds(
      title: stringsOf(context).budgetScopeCategory,
      groups: <String, Map<int, String>>{
        stringsOf(context).budgetScopeGroup: groups,
        stringsOf(context).budgetScopeCategory: categories,
      },
      selected: <int>{..._scope.groups, ..._scope.categories},
    );
    if (picked == null) return;
    setState(() {
      _scope = _scope.copyWith(
        groups: picked.where(groups.containsKey).toList(),
        categories: picked.where(categories.containsKey).toList(),
      );
    });
  }

  Future<void> _pickAccounts() async {
    final map = <int, String>{for (final a in _accounts) a.id.toInt(): a.name};
    final picked = await _pickIds(
      title: stringsOf(context).budgetScopeAccount,
      groups: <String, Map<int, String>>{
        stringsOf(context).budgetScopeAccount: map,
      },
      selected: _scope.accounts.toSet(),
    );
    if (picked != null) {
      setState(() => _scope = _scope.copyWith(accounts: picked.toList()));
    }
  }

  Future<void> _pickMembers() async {
    final map = <int, String>{for (final m in _members) m.id.toInt(): m.name};
    final picked = await _pickIds(
      title: stringsOf(context).budgetScopeMember,
      groups: <String, Map<int, String>>{
        stringsOf(context).budgetScopeMember: map,
      },
      selected: _scope.members.toSet(),
    );
    if (picked != null) {
      setState(() => _scope = _scope.copyWith(members: picked.toList()));
    }
  }

  Future<void> _pickShops() async {
    final map = <int, String>{for (final sh in _shops) sh.id.toInt(): sh.name};
    final picked = await _pickIds(
      title: stringsOf(context).budgetScopeShop,
      groups: <String, Map<int, String>>{
        stringsOf(context).budgetScopeShop: map,
      },
      selected: _scope.shops.toSet(),
    );
    if (picked != null) {
      setState(() => _scope = _scope.copyWith(shops: picked.toList()));
    }
  }

  Future<void> _pickTags() async {
    final map = <int, String>{for (final t in _tags) t.id.toInt(): t.name};
    final picked = await _pickIds(
      title: stringsOf(context).budgetScopeTag,
      groups: <String, Map<int, String>>{
        stringsOf(context).budgetScopeTag: map,
      },
      selected: _scope.tags.toSet(),
    );
    if (picked != null) {
      setState(() => _scope = _scope.copyWith(tags: picked.toList()));
    }
  }

  Future<Set<int>?> _pickIds({
    required String title,
    required Map<String, Map<int, String>> groups,
    required Set<int> selected,
  }) async {
    final chosen = <int>{...selected};
    return showDialog<Set<int>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: <Widget>[
                for (final group in groups.entries) ...<Widget>[
                  Text(group.key, style: Theme.of(ctx).textTheme.titleSmall),
                  for (final row in group.value.entries)
                    CheckboxListTile(
                      value: chosen.contains(row.key),
                      title: Text(row.value),
                      onChanged: (v) => setLocal(() {
                        if (v == true) {
                          chosen.add(row.key);
                        } else {
                          chosen.remove(row.key);
                        }
                      }),
                    ),
                ],
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(stringsOf(ctx).cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(chosen),
              child: Text(stringsOf(ctx).save),
            ),
          ],
        ),
      ),
    );
  }
}

int? _parseCents(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  final value = double.tryParse(t);
  if (value == null || value < 0) return null;
  return (value * 100).round();
}

/// 预算范围编辑态（避免 UI 依赖 JSON 解析库）。
class BudgetScopeDto {
  /// 创建空范围。
  const BudgetScopeDto({
    this.groups = const <int>[],
    this.categories = const <int>[],
    this.accounts = const <int>[],
    this.members = const <int>[],
    this.shops = const <int>[],
    this.tags = const <int>[],
  });

  final List<int> groups;
  final List<int> categories;
  final List<int> accounts;
  final List<int> members;
  final List<int> shops;
  final List<int> tags;

  bool get isEmpty =>
      groups.isEmpty &&
      categories.isEmpty &&
      accounts.isEmpty &&
      members.isEmpty &&
      shops.isEmpty &&
      tags.isEmpty;

  BudgetScopeDto copyWith({
    List<int>? groups,
    List<int>? categories,
    List<int>? accounts,
    List<int>? members,
    List<int>? shops,
    List<int>? tags,
  }) => BudgetScopeDto(
    groups: groups ?? this.groups,
    categories: categories ?? this.categories,
    accounts: accounts ?? this.accounts,
    members: members ?? this.members,
    shops: shops ?? this.shops,
    tags: tags ?? this.tags,
  );

  String encode() {
    String arr(List<int> ids) => '[${ids.join(',')}]';
    return '{"groups":${arr(groups)},"categories":${arr(categories)},'
        '"accounts":${arr(accounts)},"members":${arr(members)},'
        '"shops":${arr(shops)},"tags":${arr(tags)}}';
  }

  static BudgetScopeDto parse(String text) {
    if (text.trim().isEmpty) return const BudgetScopeDto();
    List<int> read(String key) {
      final match = RegExp('"$key"\\s*:\\s*\\[([^]]*)\\]').firstMatch(text);
      if (match == null) return const <int>[];
      return match
          .group(1)!
          .split(',')
          .map((e) => int.tryParse(e.trim()))
          .whereType<int>()
          .toList();
    }

    return BudgetScopeDto(
      groups: read('groups'),
      categories: read('categories'),
      accounts: read('accounts'),
      members: read('members'),
      shops: read('shops'),
      tags: read('tags'),
    );
  }
}

/// 预算转移 Sheet。
Future<bool?> showBudgetTransferSheet(
  BuildContext context, {
  required List<BudgetItemDto> items,
  required int bookId,
}) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Tokens.transparent,
    barrierColor: Tokens.scrim,
    builder: (_) => _BudgetTransferSheet(items: items, bookId: bookId),
  );
}

class _BudgetTransferSheet extends StatefulWidget {
  const _BudgetTransferSheet({required this.items, required this.bookId});
  final List<BudgetItemDto> items;
  final int bookId;

  @override
  State<_BudgetTransferSheet> createState() => _BudgetTransferSheetState();
}

class _BudgetTransferSheetState extends State<_BudgetTransferSheet> {
  final TextEditingController _amount = TextEditingController();
  int? _from;
  int? _to;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return PickerSheet(
      scrollable: false,
      title: s.budgetTransfer,
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text(s.cancel),
        ),
        FilledButton(onPressed: _saving ? null : _save, child: Text(s.save)),
      ],
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
        children: <Widget>[
          SectionHeader(s.budgetTransferFrom),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                for (final item in widget.items)
                  GroupedListTile(
                    icon: Icons.swap_horiz,
                    title: item.name,
                    trailing: _from == item.id.toInt()
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () => setState(() => _from = item.id.toInt()),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetTransferTo),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                for (final item in widget.items)
                  GroupedListTile(
                    icon: Icons.swap_horiz,
                    title: item.name,
                    trailing: _to == item.id.toInt()
                        ? const Icon(Icons.check)
                        : null,
                    onTap: () => setState(() => _to = item.id.toInt()),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s12),
          SectionHeader(s.budgetAmount),
          AppCard(
            child: TextField(
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: cardInputDecoration(label: s.budgetAmount),
            ),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _save() async {
    final s = stringsOf(context);
    final cents = _parseCents(_amount.text);
    if (_from == null || _to == null || _from == _to) {
      setState(() => _error = s.budgetTransferPick);
      return;
    }
    if (cents == null || cents <= 0) {
      setState(() => _error = s.budgetAmountRequired);
      return;
    }
    setState(() => _saving = true);
    try {
      await transferBudget(
        fromItemId: _from!,
        toItemId: _to!,
        amountCents: cents,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.msgSaveFailed);
        _saving = false;
      });
    }
  }
}
