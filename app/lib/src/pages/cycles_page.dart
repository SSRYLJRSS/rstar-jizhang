// 周期账单页（WP-21b 视觉重排）：全部 / 周期 / 分期 胶囊页签 + 任务卡列表 + 新建/编辑表单。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §5；对照 `build-cache/orig-ui/41-cycle.*`
// （顶栏「周期记账」+ 全部/周期/分期分档 + 空态「暂无任务」+ 右下「＋ 创建任务」）。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 进页 / 保存后先按本地日历展开到期序列，再交 Rust 校验/落库（RP-05）；
// - `list_cycles` 取任务（模板不可解析或金额 ≤ 0 → `imported` 行只读并标注「导入历史，需重建」）；
// - 启用开关 `set_cycle_enabled`（is_pause 取反）、编辑 `update_cycle`、软删 `soft_delete_cycle`；
// - 新建字段：名称 / 收支类型 / 每期金额（自绘键盘）/ 周期 / 首次执行 / 账户 / 分类 / 备注；
// - 表单走 PickerSheet（IME 避让 + 单子滚动红线）。
//
// 已知 bridge 缺口（TODO WP-22b）：
// - 分期（installment）：`CycleRowDto` 不带分期字段，bridge 也无分期 CRUD（07-spec §9 需补）
//   → 「分期」页签给出明确空态说明，不伪造数据；
// - 周期无「转账」类型（bridge `insert_cycle` 只支持 0 支出 / 1 收入，同旧 UI）。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../cycles.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 页签下标：全部。
const int _tabAll = 0;

/// 页签下标：分期。
const int _tabInstallment = 2;

/// 周期账单页。
class CyclesPage extends StatefulWidget {
  /// 创建周期账单页。
  const CyclesPage({super.key});

  @override
  State<CyclesPage> createState() => _CyclesPageState();
}

class _CyclesPageState extends State<CyclesPage> {
  CyclesPageDto? _page;

  /// 当前页签（0 全部 / 1 周期 / 2 分期）。
  int _tab = _tabAll;

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload(runDue: true);
  }

  /// 拉周期列表；`runDue` = 进页/保存后先补跑到期周期（幂等）。
  Future<void> _reload({bool runDue = false}) async {
    try {
      final info = await ensureDb();
      if (runDue) {
        // RP-05：先用本地日历把到期序列展开，再交 Rust 校验/落库；
        // 时区/DST 只在这一层计算，Rust 不再猜日历。
        final before = await listCycles(bookId: info.bookId);
        await _runDueSchedule(before.rows);
      }
      final page = await listCycles(bookId: info.bookId);
      if (!mounted) return;
      setState(() {
        _page = page;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _page = null;
      });
    }
  }

  /// 展开并提交到期序列；生成失败不阻断列表展示（下次进页会继续追赶）。
  Future<void> _runDueSchedule(List<CycleRowDto> rows) async {
    final now = DateTime.now();
    final plans = <CycleScheduleDto>[];
    for (final row in rows) {
      if (row.imported ||
          row.period < 0 ||
          row.isPause ||
          row.nextCreateMs <= 0) {
        continue;
      }
      final occurrences = planCycleOccurrences(
        nextMs: row.nextCreateMs.toInt(),
        startMs: row.startMs.toInt(),
        endMs: row.endMs.toInt(),
        endMode: row.endMode.toInt(),
        addCount: row.addCount.toInt(),
        executeCount: row.executeCount.toInt(),
        period: row.period.toInt(),
        num: row.num.toInt(),
        now: now,
      );
      if (occurrences.isEmpty) continue;
      plans.add(
        CycleScheduleDto(
          cycleId: row.id,
          occurrenceMs: Int64List.fromList(occurrences),
          nextAfterMs: nextAfterLastOccurrence(
            occurrences.last,
            row.period.toInt(),
            row.num.toInt(),
          ),
        ),
      );
    }
    if (plans.isEmpty) return;
    try {
      await runCyclesWithSchedule(
        items: plans,
        nowMs: now.millisecondsSinceEpoch,
      );
    } catch (e) {
      debugPrint('[cycles] schedule failed: $e');
    }
  }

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

  /// 新建 / 编辑周期 Sheet；保存成功后立即补跑（同旧 UI：首次执行已到就立刻生成账单）。
  Future<void> _openForm([CycleRowDto? edit]) async {
    final page = _page;
    if (page == null) return;
    final saved = await showModalBottomSheet<bool>(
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
      builder: (_) => _CycleFormSheet(edit: edit, accounts: page.accounts),
    );
    if (saved == true && mounted) await _reload(runDue: true);
  }

  /// 删除确认（软删 → 回收站周期档可恢复）。
  Future<void> _confirmDelete(CycleRowDto c) async {
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.deleteRecycleHint),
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
    if (confirmed != true) return;
    await _run(() => softDeleteCycle(id: c.id));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final page = _page;
    return Scaffold(
      appBar: AppBar(title: Text(s.cyclesTitle)),
      floatingActionButton: page == null
          ? null
          : FloatingActionButton.extended(
              onPressed: () => _openForm(),
              icon: const Icon(Icons.add),
              label: Text(s.cycleCreateTask),
            ),
      body: _error != null
          ? _errorBody(s)
          : page == null
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s8),
                  child: PillTabs(
                    items: <String>[
                      s.all,
                      s.cycleTypeCycle,
                      s.cycleTypeInstallment,
                    ],
                    selectedIndex: _tab,
                    onChanged: (index) => setState(() => _tab = index),
                  ),
                ),
                Expanded(child: _tabBody(page, s)),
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
          FilledButton(
            onPressed: () => _reload(runDue: true),
            child: Text(s.retry),
          ),
        ],
      ),
    ),
  );

  /// 当前页签内容（分期页签无 bridge 支撑 → 明确说明，不伪造列表）。
  Widget _tabBody(CyclesPageDto page, RstarStrings s) {
    if (_tab == _tabInstallment) {
      return EmptyState(
        message: s.msgInstallmentSoon,
        illustration: Icon(
          Icons.event_repeat_outlined,
          size: Tokens.iconEmpty,
          color: Theme.of(context).colorScheme.outline,
        ),
      );
    }
    final rows = page.rows;
    if (rows.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _reload(runDue: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: <Widget>[
            EmptyState(
              message: s.cycleEmpty,
              illustration: Icon(
                Icons.extension_outlined,
                size: Tokens.iconEmpty,
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _reload(runDue: true),
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s8,
          Tokens.s8,
          Tokens.s8,
          Tokens.s32 * 2,
        ),
        itemCount: rows.length,
        itemBuilder: (_, index) => _cycleCard(rows[index], s),
      ),
    );
  }

  /// 任务卡：图标 + 名称 + 金额/周期 + 下次执行 + 启用开关；行尾编辑 / 删除。
  Widget _cycleCard(CycleRowDto c, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final income = c.detailType == 1;
    final name = c.imported
        ? s.importedHistory
        : (c.name.isEmpty ? s.emptyList : c.name);
    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              CategoryAvatar(
                icon: income ? Icons.call_received : Icons.autorenew,
                color: income ? Tokens.incomeOf(context) : scheme.primary,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: c.imported ? scheme.outline : null,
                      ),
                    ),
                    const SizedBox(height: Tokens.s4),
                    Row(
                      children: <Widget>[
                        if (!c.imported && c.amountCents > 0) ...<Widget>[
                          MoneyText(
                            c.amountCents,
                            size: MoneySize.label,
                            kind: income
                                ? MoneyKind.income
                                : MoneyKind.expense,
                          ),
                          Text(
                            ' / ',
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        if (!c.imported)
                          Text(
                            s.periodName(c.period.toInt()),
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              // 导入历史行不可启用（无模板无金额，补跑会跳过）
              Switch(
                value: !c.isPause,
                onChanged: c.imported
                    ? null
                    : (value) =>
                          _run(() => setCycleEnabled(id: c.id, enabled: value)),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            children: <Widget>[
              // 下次执行（时间口径：bridge 给毫秒 UTC，本页只做本地渲染）
              Expanded(
                child: Text(
                  c.nextCreateMs > 0
                      ? '${s.nextRun} ${localMmddHhmm(c.nextCreateMs)}'
                      : s.pausedLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (!c.imported)
                TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                    minimumSize: const Size(0, Tokens.touchMin),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _openForm(c),
                  child: Text(
                    s.edit,
                    style: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                ),
              IconButton(
                icon: const Icon(Icons.delete_outline, size: Tokens.iconMd),
                tooltip: s.delete,
                onPressed: () => _confirmDelete(c),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 新建/编辑周期表单（PickerSheet 内容；IME 避让由 PickerSheet 提供）。
class _CycleFormSheet extends StatefulWidget {
  const _CycleFormSheet({this.edit, required this.accounts});

  /// 编辑目标（null = 新建；导入历史行不会进入本表单）。
  final CycleRowDto? edit;

  /// 账户选择缓存。
  final List<AccountDto> accounts;

  @override
  State<_CycleFormSheet> createState() => _CycleFormSheetState();
}

class _CycleFormSheetState extends State<_CycleFormSheet> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _remark = TextEditingController();
  final AmountInput _amount = AmountInput();

  /// 账单类型（0 支出 / 1 收入；周期不支持转账）。
  int _detailType = 0;

  /// 周期单位（0 每天…5 自定义）。
  int _period = 2;

  /// 账户 id。
  int _accountId = 0;

  /// 首次执行时间（本地日期 → 当天 00:00）。
  DateTime _firstRun = DateTime.now();

  /// 分类选择（一级 / 二级；0 = 未选）。
  int _groupId = 0;
  int _categoryId = 0;

  /// 分类缓存（按当前账单类型拉取）。
  List<CategoryGroupDto> _groups = <CategoryGroupDto>[];
  List<CategoryDto> _categories = <CategoryDto>[];

  bool _saving = false;

  bool get _isEdit => widget.edit != null;

  @override
  void initState() {
    super.initState();
    if (widget.accounts.isNotEmpty) {
      _accountId = widget.accounts.first.id.toInt();
    }
    final e = widget.edit;
    if (e != null) {
      _name.text = e.name;
      _remark.text = e.remark;
      _detailType = e.detailType.toInt().clamp(0, 1);
      prefillCents(_amount, e.amountCents.toInt());
      _period = e.period.toInt().clamp(0, 5);
      _accountId = e.accountId.toInt();
      _groupId = e.groupId.toInt();
      _categoryId = e.categoryId.toInt();
      if (e.startMs > 0) {
        final t = DateTime.fromMillisecondsSinceEpoch(e.startMs.toInt());
        _firstRun = DateTime(t.year, t.month, t.day);
      }
    }
    _name.addListener(_onFieldChanged);
    _loadCategories();
  }

  @override
  void dispose() {
    _name.removeListener(_onFieldChanged);
    _name.dispose();
    _remark.dispose();
    super.dispose();
  }

  void _onFieldChanged() => setState(() {});

  /// 按当前收支类型拉分类（支出口径 / 收入口径）。
  Future<void> _loadCategories() async {
    try {
      final info = await ensureDb();
      final groups = await listGroups(
        bookId: info.bookId,
        detailType: _detailType,
      );
      final cats = <CategoryDto>[];
      for (final g in groups) {
        cats.addAll(await listCategoriesByGroup(groupId: g.id));
      }
      if (!mounted) return;
      setState(() {
        _groups = groups;
        _categories = cats;
      });
    } catch (_) {
      // 分类拉取失败不阻塞表单（可不选分类保存）
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 二级分类候选（未选组时列全部）。
  List<CategoryDto> get _cats => _groupId == 0
      ? _categories
      : _categories.where((c) => c.groupId == _groupId).toList();

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    final amount = _amount.cents;
    if (name.isEmpty) {
      _toast(s.enterName);
      return;
    }
    if (amount <= 0) {
      _toast(s.msgEnterAmount);
      return;
    }
    if (_accountId <= 0) {
      _toast(s.msgSelectAccount);
      return;
    }
    // 首次执行：本地日 00:00 → UTC 毫秒（时间口径 ADR-8）
    final firstMs = _firstRun.millisecondsSinceEpoch;
    setState(() => _saving = true);
    try {
      final e = widget.edit;
      if (e != null) {
        await updateCycle(
          id: e.id,
          name: name,
          detailType: _detailType,
          amountCents: amount,
          period: _period,
          firstRunMs: firstMs,
          accountId: _accountId,
          groupId: _groupId,
          categoryId: _categoryId,
          remark: _remark.text.trim(),
        );
      } else {
        await insertCycle(
          bookId: (await ensureDb()).bookId,
          name: name,
          detailType: _detailType,
          amountCents: amount,
          period: _period,
          firstRunMs: firstMs,
          accountId: _accountId,
          groupId: _groupId,
          categoryId: _categoryId,
          remark: _remark.text.trim(),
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

  /// 选首次执行日期（结果取本地日 00:00）。
  Future<void> _pickFirstRun() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _firstRun,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() => _firstRun = DateTime(picked.year, picked.month, picked.day));
  }

  /// 首次执行日期文案 `YYYY-MM-DD`。
  String get _firstRunText =>
      '${_firstRun.year}-${two(_firstRun.month)}-${two(_firstRun.day)}';

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // 禁用态必须看得见（§B4）：名称空 / 金额 0（或账户缺失）时保存键置灰
    final accountOk = widget.accounts.isEmpty || _accountId > 0;
    final canSave =
        _name.text.trim().isNotEmpty &&
        _amount.cents > 0 &&
        accountOk &&
        !_saving;
    return PickerSheet(
      title: _isEdit ? s.editCycle : s.newCycle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(
              s.cycleName,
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
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  hintText: s.nameHint,
                  border: InputBorder.none,
                ),
              ),
            ),
            SectionHeader(s.detailTypeLabel),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[s.kindExpense, s.kindIncome],
                selectedIndex: _detailType,
                onChanged: (index) {
                  setState(() {
                    _detailType = index;
                    _groupId = 0;
                    _categoryId = 0;
                  });
                  _loadCategories();
                },
              ),
            ),
            SectionHeader(s.cycleAmount),
            // 金额行（点击行的任意处都无副作用；键盘常驻下方）
            AppCard(
              padding: EdgeInsets.zero,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s8,
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          s.cycleAmount,
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      Text(
                        _amount.display,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: Tokens.fontTitle,
                          fontWeight: FontWeight.w600,
                          color: scheme.primary,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      const SizedBox(width: Tokens.s4),
                      Text(
                        s.yuan,
                        style: TextStyle(
                          fontSize: Tokens.fontLabel,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: Tokens.s12),
            KeyPad(
              onDigit: (d) {
                if (_amount.pushDigit(d)) setState(() {});
              },
              onDot: () {
                if (_amount.pushDot()) setState(() {});
              },
              onBackspace: () {
                if (_amount.pushBackspace()) setState(() {});
              },
              againLabel: s.keyAgain,
              saveLabel: s.save,
              enabled: !_saving,
              onSave: canSave ? _save : null,
            ),
            SectionHeader(s.cyclePeriod),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[for (var p = 0; p <= 5; p++) s.periodName(p)],
                selectedIndex: _period,
                onChanged: (index) => setState(() => _period = index),
              ),
            ),
            SectionHeader(s.firstRun),
            AppCard(
              padding: EdgeInsets.zero,
              child: GroupedListTile(
                icon: Icons.calendar_today_outlined,
                title: s.firstRun,
                subtitle: _firstRunText,
                showChevron: true,
                onTap: _pickFirstRun,
              ),
            ),
            SectionHeader(s.accountLabel),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[for (final a in widget.accounts) a.name],
                selectedIndex: widget.accounts.indexWhere(
                  (a) => a.id.toInt() == _accountId,
                ),
                onChanged: (index) => setState(
                  () => _accountId = widget.accounts[index].id.toInt(),
                ),
              ),
            ),
            SectionHeader(s.groupLabel),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[for (final g in _groups) g.name],
                selectedIndex: _groups.indexWhere(
                  (g) => g.id.toInt() == _groupId,
                ),
                onChanged: (index) => setState(() {
                  _groupId = _groups[index].id.toInt();
                  _categoryId = 0;
                }),
              ),
            ),
            if (_cats.isNotEmpty) ...<Widget>[
              SectionHeader(s.categoryLabel),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                child: PillTabs(
                  items: <String>[for (final c in _cats) c.name],
                  selectedIndex: _cats.indexWhere(
                    (c) => c.id.toInt() == _categoryId,
                  ),
                  onChanged: (index) => setState(() {
                    // 选二级分类即隐含选其所属一级组（模板必须组/分类自洽）
                    _categoryId = _cats[index].id.toInt();
                    _groupId = _cats[index].groupId.toInt();
                  }),
                ),
              ),
            ],
            SectionHeader(s.remarkHint),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _remark,
                decoration: InputDecoration(
                  hintText: s.remarkHint,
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
