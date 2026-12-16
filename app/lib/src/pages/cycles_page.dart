// 周期账单页（UI-09 / v5.2）：全部 / 周期（可选分期）胶囊页签 + 任务卡 + 新建/编辑表单。
//
// 规格：`docs/ui-migration-v5/02-page-specs.md` §7.2；数据口径与周期调度见 ADR-0032。
//
// 只改呈现与状态显示，不改业务状态机：
// - 进页 / 保存后仍先按本地日历展开到期序列，再交 Rust 校验/落库；
// - 启用开关仍写 `set_cycle_enabled`（`is_pause` 取反），失败恢复真实状态；
// - 编辑 / 软删仍调用现有接口；导入历史行（模板不可解析）只读并标注「需重建」。
//
// 展示重点：下次执行、周期、金额、账户与真实启停状态（文字 + 颜色，不只靠颜色）。
// 分期有真实能力（`saveInstallmentPlan`），页签对 release/debug 都显示。
library;

import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../cycles.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/card_input.dart';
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
import '../holiday_service.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 页签下标：全部。
const int _tabAll = 0;

/// 页签下标：普通周期。
const int _tabCycle = 1;

/// 页签下标：分期。
const int _tabInstallment = 2;

/// 页签下标：亲情卡。
const int _tabFamily = 3;

/// 周期页数据加载器（null = 走 bridge；测试注入合成数据）。
typedef CyclesLoader = Future<CyclesPageDto> Function();

/// 周期任务卡 Key（[id] 为周期 id）。
Key cycleCardKey(int id) => ValueKey<String>('cycle-card-$id');

/// 任务卡启用开关 Key。
Key cycleSwitchKey(int id) => ValueKey<String>('cycle-switch-$id');

/// 周期账单页。
class CyclesPage extends StatefulWidget {
  /// 创建周期账单页。
  const CyclesPage({super.key, this.loadPage});

  /// 数据加载器（null = 走 bridge；测试注入合成数据时跳过到期补跑）。
  final CyclesLoader? loadPage;

  @override
  State<CyclesPage> createState() => _CyclesPageState();
}

class _CyclesPageState extends State<CyclesPage> {
  CyclesPageDto? _page;

  /// 当前页签（0 全部 / 1 周期 / 2 分期）。
  int _tab = _tabAll;

  String? _error;

  /// 有法定工作日周期因节假日数据不可用被跳过（页面顶部提示）。
  bool _holidayWarning = false;

  @override
  void initState() {
    super.initState();
    // 先出列表（一次读取），再在后台补跑到期序列；避免首帧被补跑/节假日请求卡住。
    _reload();
    unawaited(_reload(runDue: true));
  }

  /// 拉周期列表；`runDue` = 进页/保存后先补跑到期周期（幂等）。
  Future<void> _reload({bool runDue = false}) async {
    try {
      final loader = widget.loadPage;
      final page = loader != null
          ? await loader()
          : await _loadFromBridge(runDue: runDue);
      if (!mounted) return;
      setState(() {
        _page = page;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _page = null;
      });
    }
  }

  /// 生产环境加载：到期补跑 + 列表。
  Future<CyclesPageDto> _loadFromBridge({required bool runDue}) async {
    final info = await ensureDb();
    if (runDue) {
      // RP-05：先用本地日历把到期序列展开，再交 Rust 校验/落库；
      // 时区/DST 只在这一层计算，Rust 不再猜日历。
      final before = await listCycles(bookId: info.bookId);
      await _runDueSchedule(before.rows);
    }
    return listCycles(bookId: info.bookId);
  }

  /// 展开并提交到期序列；生成失败不阻断列表展示（下次进页会继续追赶）。
  Future<void> _runDueSchedule(List<CycleRowDto> rows) async {
    final now = DateTime.now();
    // 法定工作日必须先拿到对应年度数据；无缓存/断网时整行跳过，绝不按
    // 周一至周五硬算（会把春节/调休补班写错）。
    final years = <int>{
      for (final row in rows)
        if (row.workday.toInt() == kCycleWorkdayLegal && row.nextCreateMs > 0)
          DateTime.fromMillisecondsSinceEpoch(row.nextCreateMs.toInt()).year,
    };
    final holidayByYear = <int, HolidayYearData>{};
    for (final year in years) {
      holidayByYear[year] = await HolidayService.loadYearData(year);
    }
    final mergedHolidays = <String, bool>{
      for (final data in holidayByYear.values) ...data.overrides,
    };
    bool availableThrough(int nextMs) {
      if (nextMs <= 0) return true;
      final startYear = DateTime.fromMillisecondsSinceEpoch(nextMs).year;
      for (var y = startYear; y <= now.year; y++) {
        if (holidayByYear[y]?.available != true) return false;
      }
      return true;
    }

    final plans = <CycleScheduleDto>[];
    var skippedWorkday = 0;
    for (final row in rows) {
      final workday = row.workday.toInt();
      final available =
          workday != kCycleWorkdayLegal ||
          availableThrough(row.nextCreateMs.toInt());
      if (workday == kCycleWorkdayLegal && !available) {
        skippedWorkday++;
      }
      // 与首页补跑共用同一到期计划（含跳过导入/暂停/缺日历）。
      final plan = planDueCycleRow(
        row,
        now: now,
        holidays: mergedHolidays,
        holidaysAvailable: available,
      );
      if (plan == null) continue;
      final occurrences = plan.occurrences;
      final next = plan.nextAfter;
      // 亲情卡：每期只补「目标余额 − 当前余额」的差额，不生成收入/支出。
      if (row.cycleType.toInt() == 3) {
        // 每期都带紧邻的下期时间：后端以持久化游标做条件推进，
        // 中途失败重入只会补未完成的期，不会把已完成期再加一次。
        for (var i = 0; i < occurrences.length; i++) {
          final nextI = nextAfterLastOccurrence(
            occurrences[i],
            row.period.toInt(),
            row.num.toInt(),
            workday: workday,
            holidays: mergedHolidays,
            holidaysAvailable: available,
          );
          try {
            await runFamilyCycle(
              id: row.id,
              nowMs: occurrences[i],
              nextAfterMs: nextI,
            );
          } catch (e) {
            debugPrint('[cycles] family run failed: $e');
            break;
          }
        }
        continue;
      }
      plans.add(
        CycleScheduleDto(
          cycleId: row.id,
          occurrenceMs: Int64List.fromList(occurrences),
          nextAfterMs: next,
        ),
      );
    }
    if (mounted && skippedWorkday > 0) {
      setState(() => _holidayWarning = true);
    }
    if (plans.isEmpty) return;
    try {
      final report = await runCyclesWithSchedule(
        items: plans,
        nowMs: now.millisecondsSinceEpoch,
      );
      if (mounted && report.skippedWorkday > 0) {
        setState(() => _holidayWarning = true);
      }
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
      _toast(userError(e, s, fallback: s.msgSaveFailed));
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

  /// 新建分期计划（N 个一次性周期行，尾差归最后一期）。
  Future<void> _openInstallmentForm() async {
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
      builder: (_) => _InstallmentFormSheet(accounts: page.accounts),
    );
    if (saved == true && mounted) await _reload(runDue: true);
  }

  /// 新建/编辑亲情卡补差周期。
  Future<void> _openFamilyForm([CycleRowDto? edit]) async {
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
      builder: (_) => _FamilyFormSheet(edit: edit, accounts: page.accounts),
    );
    if (saved == true && mounted) await _reload(runDue: true);
  }

  Future<void> _confirmDelete(CycleRowDto c) async {
    final s = stringsOf(context);
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.delete),
        content: Text(s.deleteRecycleHint),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('cycle'),
            child: Text(s.delete),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('both'),
            child: Text(s.deleteGeneratedDetails),
          ),
        ],
      ),
    );
    if (action == null) return;
    await _run(() async {
      final removed = await deleteCycleV2(
        id: c.id,
        deleteDetails: action == 'both',
      );
      if (action == 'both' && removed > 0) {
        _toast('${s.cycleGenerated}: $removed');
      }
    });
  }

  /// 提前执行一期（下一期从当前时刻按本地日历推进）。
  Future<void> _executeEarly(CycleRowDto c) async {
    final s = stringsOf(context);
    final workday = c.workday.toInt();
    final now = DateTime.now();
    var holidays = const <String, bool>{};
    if (workday == kCycleWorkdayLegal) {
      final data = await HolidayService.loadYearData(now.year);
      if (!data.available) {
        _toast(s.workdayUnavailable);
        return;
      }
      holidays = data.overrides;
    }
    final next = nextAfterLastOccurrence(
      now.millisecondsSinceEpoch,
      c.period.toInt(),
      c.num.toInt(),
      workday: workday,
      holidays: holidays,
      holidaysAvailable: true,
    );
    await _run(
      () => executeCycleEarly(
        id: c.id,
        nowMs: now.millisecondsSinceEpoch,
        nextAfterMs: next,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final page = _page;
    final tabs = <String>[
      s.all,
      s.cycleTypeCycle,
      s.cycleTypeInstallment,
      s.cycleTypeFamily,
    ];
    final selected = _tab < tabs.length ? _tab : _tabAll;
    return Scaffold(
      appBar: AppBar(title: Text(s.cyclesTitle)),
      floatingActionButton: page == null
          ? null
          : FloatingActionButton.extended(
              onPressed: switch (_tab) {
                _tabInstallment => _openInstallmentForm,
                _tabFamily => _openFamilyForm,
                _ => () => _openForm(),
              },
              icon: const Icon(Icons.add),
              label: Text(
                _tab == _tabInstallment
                    ? s.newInstallment
                    : _tab == _tabFamily
                    ? s.newFamilyCycle
                    : s.cycleCreateTask,
              ),
            ),
      body: _error != null
          ? _errorBody(s)
          : page == null
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: <Widget>[
                if (_holidayWarning)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(
                      Tokens.s16,
                      Tokens.s12,
                      Tokens.s16,
                      0,
                    ),
                    padding: const EdgeInsets.all(Tokens.s12),
                    decoration: BoxDecoration(
                      color: Tokens.warnOf(context)
                          .withValues(alpha: Tokens.alphaSoft),
                      borderRadius: Tokens.br8,
                    ),
                    child: Text(
                      s.cycleWorkdaySkipped,
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        color: Tokens.warnOf(context),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Tokens.s16,
                    Tokens.s12,
                    Tokens.s16,
                    0,
                  ),
                  child: PillTabs(
                    items: tabs,
                    selectedIndex: selected,
                    onChanged: (index) => setState(() => _tab = index),
                  ),
                ),
                Expanded(child: _tabBody(page, s, selected)),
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

  /// 页签内容（全部 / 普通周期 / 分期）。
  Widget _tabBody(CyclesPageDto page, RstarStrings s, int tab) {
    final rows = switch (tab) {
      _tabCycle =>
        page.rows
            .where((r) => r.cycleType.toInt() == 0)
            .toList(growable: false),
      _tabInstallment =>
        page.rows
            .where((r) => r.cycleType.toInt() == 1)
            .toList(growable: false),
      _tabFamily =>
        page.rows
            .where((r) => r.cycleType.toInt() == 3)
            .toList(growable: false),
      _ => page.rows,
    };
    if (rows.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _reload(runDue: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
          children: <Widget>[
            // 空态只给说明：新建入口由页面级 FAB 承担，避免同屏两个「创建任务」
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
    final accounts = <int, String>{
      for (final a in page.accounts) a.id.toInt(): a.name,
    };
    return RefreshIndicator(
      onRefresh: () => _reload(runDue: true),
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s12,
          Tokens.s16,
          Tokens.s32 * 2,
        ),
        itemCount: rows.length,
        itemBuilder: (_, index) {
          final cycle = rows[index];
          return Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s12),
            child: CycleCard(
              cycle: cycle,
              accountName: accounts[cycle.accountId.toInt()],
              onToggleEnabled: cycle.imported
                  ? null
                  : (value) => _run(
                      () => setCycleEnabled(id: cycle.id, enabled: value),
                    ),
              onEdit: cycle.imported
                  ? null
                  : cycle.cycleType.toInt() == 3
                  ? () => _openFamilyForm(cycle)
                  : () => _openForm(cycle),
              onDelete: () => _confirmDelete(cycle),
              onMoveUp: cycle.imported || index == 0
                  ? null
                  : () => _run(() => moveCycle(id: cycle.id, delta: -1)),
              onMoveDown: cycle.imported || index == rows.length - 1
                  ? null
                  : () => _run(() => moveCycle(id: cycle.id, delta: 1)),
              onExecuteNow: cycle.imported ? null : () => _executeEarly(cycle),
              onRetry: cycle.isError
                  ? () => _run(() => retryCycle(id: cycle.id))
                  : null,
            ),
          );
        },
      ),
    );
  }
}

/// 周期摘要：单位 + 自定义天数 + 工作日 + 结束进度/分期期号。
String _cyclePeriodSummary(RstarStrings s, CycleRowDto c) {
  final parts = <String>[s.periodName(c.period.toInt())];
  if (c.period.toInt() == kCyclePeriodCustom) {
    parts.add('${c.num}${s.periodDay}');
  }
  switch (c.workday.toInt()) {
    case kCycleWorkdayWeekday:
      parts.add(s.workdayWeekday);
    case kCycleWorkdayLegal:
      parts.add(s.workdayLegal);
  }
  if (c.cycleType.toInt() == 1 && c.planSeq > 0) {
    parts.add('${s.cycleTypeInstallment} ${c.planSeq}');
  }
  if (c.endMode.toInt() == 2) {
    parts.add('${c.addCount}/${c.executeCount}');
  } else if (c.endMode.toInt() == 1 && c.endMs > 0) {
    final d = DateTime.fromMillisecondsSinceEpoch(c.endMs.toInt());
    parts.add('${s.cycleEndsOn} ${d.year}-${two(d.month)}-${two(d.day)}');
  }
  return parts.join(' · ');
}

/// 周期任务卡（展示层，可独立测试）：
/// 名称 + 启停状态 + 金额 + 下次执行 + 周期 + 账户 + 编辑/删除。
class CycleCard extends StatelessWidget {
  /// 创建周期任务卡。
  const CycleCard({
    super.key,
    required this.cycle,
    required this.accountName,
    required this.onToggleEnabled,
    required this.onEdit,
    required this.onDelete,
    this.onMoveUp,
    this.onMoveDown,
    this.onExecuteNow,
    this.onRetry,
  });

  /// 周期行（Rust 原样数据）。
  final CycleRowDto cycle;

  /// 关联账户名（null = 账户未设置或已删除）。
  final String? accountName;

  /// 启用开关（null = 不可切换，如导入历史行）。
  final ValueChanged<bool>? onToggleEnabled;

  /// 编辑（null = 不可编辑，如导入历史行）。
  final VoidCallback? onEdit;

  /// 删除（软删，真实动作）。
  final VoidCallback onDelete;

  /// 上移（null = 已在首位）。
  final VoidCallback? onMoveUp;

  /// 下移（null = 已在末位）。
  final VoidCallback? onMoveDown;

  /// 提前执行一期（null = 不可执行）。
  final VoidCallback? onExecuteNow;

  /// 清除错误标记重试（null = 无错误）。
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final income = cycle.detailType == 1;
    final name = cycle.imported
        ? s.importedHistory
        : (cycle.name.isEmpty ? s.emptyList : cycle.name);
    final nextText = cycle.imported
        ? s.notSet
        : cycle.nextCreateMs > 0
        ? localMmddHhmm(cycle.nextCreateMs)
        : cycle.isPause
        ? s.pausedLabel
        : s.cycleNotScheduled;

    return AppCard(
      key: cycleCardKey(cycle.id.toInt()),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              CategoryAvatar(
                // 功能图标中性色（v5.2）；金额本身仍按收支语义着色。
                icon: income ? Icons.call_received : Icons.autorenew,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: cycle.imported ? scheme.outline : null,
                            ),
                          ),
                        ),
                        const SizedBox(width: Tokens.s8),
                        _CycleStatusBadge(cycle: cycle),
                      ],
                    ),
                    if (!cycle.imported && cycle.amountCents > 0) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      MoneyText(
                        cycle.amountCents,
                        size: MoneySize.title,
                        kind: income ? MoneyKind.income : MoneyKind.expense,
                      ),
                    ],
                    if (!cycle.imported &&
                        cycle.cycleType.toInt() == 3 &&
                        cycle.familyTargetCents > 0) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Text(
                        '${s.familyTarget} ${moneyTextOf(cycle.familyTargetCents.toInt(), currency: CurrencyScope.maybeCurrencyOf(context))}',
                        style: TextStyle(
                          fontSize: Tokens.fontLabel,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (cycle.imported && cycle.remark.isNotEmpty) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Text(
                        cycle.remark,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (!cycle.imported) ...<Widget>[
                const SizedBox(width: Tokens.s8),
                Switch(
                  key: cycleSwitchKey(cycle.id.toInt()),
                  value: !cycle.isPause,
                  onChanged: onToggleEnabled,
                ),
              ],
            ],
          ),
          const SizedBox(height: Tokens.s12),
          _CycleInfoRow(
            icon: Icons.schedule,
            label: s.nextRun,
            value: nextText,
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: _CycleInfoRow(
                  icon: Icons.repeat,
                  label: s.cyclePeriod,
                  value: cycle.imported
                      ? s.notSet
                      : _cyclePeriodSummary(s, cycle),
                ),
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: _CycleInfoRow(
                  icon: Icons.account_balance_wallet_outlined,
                  label: s.accountLabel,
                  value: accountName == null || accountName!.isEmpty
                      ? s.notSet
                      : accountName!,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Divider(
            height: Tokens.dividerThickness,
            thickness: Tokens.dividerThickness,
            color: Tokens.hairlineOf(context),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              if (onExecuteNow != null)
                IconButton(
                  style: IconButton.styleFrom(
                    minimumSize: const Size(
                      Tokens.touchTarget,
                      Tokens.touchTarget,
                    ),
                  ),
                  icon: const Icon(
                    Icons.flash_on_outlined,
                    size: Tokens.iconMd,
                  ),
                  tooltip: s.executeNow,
                  onPressed: onExecuteNow,
                ),
              if (onMoveUp != null || onMoveDown != null || onRetry != null)
                PopupMenuButton<String>(
                  tooltip: s.moreActions,
                  onSelected: (value) {
                    switch (value) {
                      case 'up':
                        onMoveUp?.call();
                      case 'down':
                        onMoveDown?.call();
                      case 'retry':
                        onRetry?.call();
                    }
                  },
                  itemBuilder: (_) => <PopupMenuEntry<String>>[
                    if (onMoveUp != null)
                      PopupMenuItem<String>(value: 'up', child: Text(s.moveUp)),
                    if (onMoveDown != null)
                      PopupMenuItem<String>(
                        value: 'down',
                        child: Text(s.moveDown),
                      ),
                    if (onRetry != null)
                      PopupMenuItem<String>(
                        value: 'retry',
                        child: Text(s.retryCycle),
                      ),
                  ],
                ),
              if (onEdit != null)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, Tokens.touchTarget),
                    padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  ),
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit_outlined, size: Tokens.iconSm),
                  label: Text(
                    s.edit,
                    style: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                ),
              IconButton(
                style: IconButton.styleFrom(
                  minimumSize: const Size(
                    Tokens.touchTarget,
                    Tokens.touchTarget,
                  ),
                ),
                icon: const Icon(Icons.delete_outline, size: Tokens.iconMd),
                tooltip: s.delete,
                onPressed: onDelete,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 流程状态徽标：已启用 / 已暂停 / 需重建（文字 + 颜色，不只靠颜色）。
class _CycleStatusBadge extends StatelessWidget {
  const _CycleStatusBadge({required this.cycle});

  final CycleRowDto cycle;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final (label, color) = cycle.imported
        ? (s.cycleNeedsRebuild, Tokens.warnOf(context))
        : cycle.isError
        ? (s.cycleError, Theme.of(context).colorScheme.error)
        : cycle.isPause
        ? (s.pausedLabel, Tokens.warnOf(context))
        : (s.cycleStatusOn, scheme.primary);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s8,
        vertical: Tokens.s4 / 2,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: Tokens.alphaSoft),
        borderRadius: Tokens.brFull,
      ),
      child: Text(
        label,
        maxLines: 1,
        style: TextStyle(fontSize: Tokens.fontCaption, color: color),
      ),
    );
  }
}

/// 任务卡内的一条信息（图标 + 标签 + 值；窄屏自动省略）。
class _CycleInfoRow extends StatelessWidget {
  const _CycleInfoRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(icon, size: Tokens.iconSm, color: scheme.onSurfaceVariant),
        const SizedBox(width: Tokens.s8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Tokens.s4 / 2),
              Text(
                value,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
        ),
      ],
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
  late final AmountInput _amount;
  bool _amountReady = false;

  int get _decimals => CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_amountReady) return;
    _amountReady = true;
    final d = _decimals;
    _amount = AmountInput(decimals: d);
    final e = widget.edit;
    if (e != null) {
      prefillCents(_amount, e.amountCents.toInt(), decimals: d);
    }
  }

  /// 账单类型（0 支出 / 1 收入；周期不支持转账）。
  int _detailType = 0;

  /// 周期单位（0 每天…5 自定义）。
  int _period = 2;

  /// 自定义周期天数（period=5）。
  int _num = 1;

  /// 工作日规则（0 无 / 1 普通 / 2 法定）。
  int _workday = 0;

  /// 结束模式（0 永不 / 1 到期日 / 2 按期数）。
  int _endMode = 0;

  /// 结束日期（endMode=1）。
  DateTime? _endDate;

  /// 执行次数（endMode=2）。
  int _executeCount = 1;

  /// 法定节假日数据（workday=2 时可用性决定能否保存）。
  HolidayYearData? _holidayData;
  int _holidayYear = 0;
  bool _holidayLoading = false;

  /// 自定义天数 / 执行次数的文本缓存。
  final TextEditingController _numText = TextEditingController(text: '1');
  final TextEditingController _countText = TextEditingController(text: '1');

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
      _period = e.period.toInt().clamp(0, 5);
      _num = e.num.toInt() < 1 ? 1 : e.num.toInt();
      _numText.text = '$_num';
      _workday = e.workday.toInt().clamp(0, 2);
      _endMode = e.endMode.toInt().clamp(0, 2);
      _executeCount = e.executeCount.toInt() < 1 ? 1 : e.executeCount.toInt();
      _countText.text = '$_executeCount';
      if (e.endMs > 0) {
        _endDate = DateTime.fromMillisecondsSinceEpoch(e.endMs.toInt());
      }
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
    if (_workday == kCycleWorkdayLegal) _loadHolidayData();
  }

  @override
  void dispose() {
    _name.removeListener(_onFieldChanged);
    _name.dispose();
    _remark.dispose();
    _numText.dispose();
    _countText.dispose();
    super.dispose();
  }

  /// 拉取首次执行日期所在年度的法定节假日数据（缓存优先）。
  Future<void> _loadHolidayData() async {
    if (_holidayLoading) return;
    setState(() => _holidayLoading = true);
    final data = await HolidayService.loadYearData(_firstRun.year);
    if (!mounted) return;
    setState(() {
      _holidayData = data;
      _holidayYear = _firstRun.year;
      _holidayLoading = false;
    });
  }

  bool get _legalWorkdayReady =>
      _workday != kCycleWorkdayLegal || _holidayData?.available == true;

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
    if (_period == kCyclePeriodCustom &&
        (int.tryParse(_numText.text.trim()) ?? 0) < 1) {
      _toast(s.cycleCustomDays);
      return;
    }
    if (_workday == kCycleWorkdayLegal && !_legalWorkdayReady) {
      _toast(s.workdayUnavailable);
      return;
    }
    if (_endMode == 1 && _endDate == null) {
      _toast(s.cycleEndDate);
      return;
    }
    if (_endMode == 2 && (int.tryParse(_countText.text.trim()) ?? 0) < 1) {
      _toast(s.cycleExecuteCount);
      return;
    }
    // 首次执行：本地日 00:00 → UTC 毫秒（时间口径 ADR-8）
    final firstMs = _firstRun.millisecondsSinceEpoch;
    setState(() => _saving = true);
    try {
      final e = widget.edit;
      final bookId = e != null ? 0 : (await ensureDb()).bookId;
      await saveCycleV2(
        input: CycleSaveInput(
          id: e?.id ?? 0,
          bookId: bookId,
          name: name,
          detailType: _detailType,
          amountCents: amount,
          period: _period,
          num: _period == kCyclePeriodCustom
              ? int.tryParse(_numText.text.trim()) ?? 1
              : 1,
          firstRunMs: firstMs,
          accountId: _accountId,
          groupId: _groupId,
          categoryId: _categoryId,
          remark: _remark.text.trim(),
          workday: _period == kCyclePeriodDay ? _workday : 0,
          cycleType: e?.cycleType ?? 0,
          endMode: _endMode,
          endMs: _endMode == 1 ? (_endDate?.millisecondsSinceEpoch ?? 0) : 0,
          executeCount: _endMode == 2
              ? int.tryParse(_countText.text.trim()) ?? 1
              : 1,
          planId: e?.planId ?? 0,
          planSeq: e?.planSeq ?? 0,
          planKind: e?.planKind ?? 0,
        ),
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast(userError(err, s, fallback: s.msgSaveFailed));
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
    if (_workday == kCycleWorkdayLegal &&
        _holidayData != null &&
        _firstRun.year != _holidayYear) {
      _loadHolidayData();
    }
  }

  /// 选结束日期（本地日 00:00）。
  Future<void> _pickEndDate() async {
    final initial = _endDate ?? _firstRun.add(const Duration(days: 365));
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: _firstRun,
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() => _endDate = DateTime(picked.year, picked.month, picked.day));
  }

  /// 首次执行日期文案 `YYYY-MM-DD`。
  String get _firstRunText =>
      '${_firstRun.year}-${two(_firstRun.month)}-${two(_firstRun.day)}';

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // 禁用态必须看得见：名称空 / 金额 0（或账户缺失）时保存键置灰
    final accountOk = widget.accounts.isEmpty || _accountId > 0;
    final canSave =
        _name.text.trim().isNotEmpty &&
        _amount.cents > 0 &&
        accountOk &&
        _legalWorkdayReady &&
        (_period != kCyclePeriodCustom ||
            (int.tryParse(_numText.text.trim()) ?? 0) > 0) &&
        (_endMode != 1 || _endDate != null) &&
        (_endMode != 2 || (int.tryParse(_countText.text.trim()) ?? 0) > 0) &&
        !_saving;
    return PickerSheet(
      title: _isEdit ? s.editCycle : s.newCycle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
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
                decoration: cardInputDecoration(hint: s.nameHint),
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
                        _amount.isEmpty
                            ? _amount.emptyDisplay
                            : _amount.display,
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
                        CurrencyScope.maybeCurrencyOf(context)?.unit ?? '',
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
              allowDecimal: _decimals == 2,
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
                onChanged: (index) => setState(() {
                  _period = index;
                  if (index != kCyclePeriodDay) _workday = 0;
                }),
              ),
            ),
            if (_period == kCyclePeriodCustom) ...<Widget>[
              SectionHeader(s.cycleCustomDays),
              AppCard(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                child: TextField(
                  controller: _numText,
                  keyboardType: TextInputType.number,
                  decoration: cardInputDecoration(
                    hint: 'N',
                    suffix: s.periodDay,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
            if (_period == kCyclePeriodDay) ...<Widget>[
              SectionHeader(s.cycleWorkday),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                child: PillTabs(
                  items: <String>[
                    s.workdayNone,
                    s.workdayWeekday,
                    s.workdayLegal,
                  ],
                  selectedIndex: _workday,
                  onChanged: (index) {
                    setState(() => _workday = index);
                    if (index == kCycleWorkdayLegal) _loadHolidayData();
                  },
                ),
              ),
              if (_workday == kCycleWorkdayLegal) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                if (_holidayLoading)
                  const Center(
                    child: Padding(
                      padding: EdgeInsets.all(Tokens.s8),
                      child: CircularProgressIndicator(),
                    ),
                  )
                else if (_holidayData?.available != true)
                  Text(
                    s.workdayUnavailable,
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: Tokens.warnOf(context),
                    ),
                  ),
              ],
            ],
            SectionHeader(s.cycleEndMode),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[s.endNever, s.cycleEndsOn, s.endCount],
                selectedIndex: _endMode,
                onChanged: (index) => setState(() {
                  _endMode = index;
                  if (index == 1 && _endDate == null) {
                    _endDate = _firstRun.add(const Duration(days: 365));
                  }
                }),
              ),
            ),
            if (_endMode == 1) ...<Widget>[
              SectionHeader(s.cycleEndDate),
              AppCard(
                padding: EdgeInsets.zero,
                child: GroupedListTile(
                  icon: Icons.event_busy_outlined,
                  title: s.cycleEndDate,
                  subtitle: _endDate == null
                      ? s.notSet
                      : '${_endDate!.year}-${two(_endDate!.month)}-${two(_endDate!.day)}',
                  showChevron: true,
                  onTap: _pickEndDate,
                ),
              ),
            ],
            if (_endMode == 2) ...<Widget>[
              SectionHeader(s.cycleExecuteCount),
              AppCard(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
                child: TextField(
                  controller: _countText,
                  keyboardType: TextInputType.number,
                  decoration: cardInputDecoration(
                    hint: '1',
                    suffix: s.cycleExecuteCount,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
            if (_isEdit)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.s8),
                child: Text(
                  s.cycleScheduleResetHint,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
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
                decoration: cardInputDecoration(hint: s.remarkHint),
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

/// 新建分期计划表单（总额按期拆分，尾差归最后一期）。
class _InstallmentFormSheet extends StatefulWidget {
  const _InstallmentFormSheet({required this.accounts});

  final List<AccountDto> accounts;

  @override
  State<_InstallmentFormSheet> createState() => _InstallmentFormSheetState();
}

class _InstallmentFormSheetState extends State<_InstallmentFormSheet> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _total = TextEditingController();
  final TextEditingController _periods = TextEditingController(text: '6');
  int _detailType = 0;
  int _period = kCyclePeriodMonth;
  int _accountId = 0;
  DateTime _firstRun = DateTime.now();
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    if (widget.accounts.isNotEmpty) {
      _accountId = widget.accounts.first.id.toInt();
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _total.dispose();
    _periods.dispose();
    super.dispose();
  }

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

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    final total = tryParseAmountText(
      _total.text,
      decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
    );
    final periods = int.tryParse(_periods.text.trim()) ?? 0;
    if (name.isEmpty) {
      _toast(s.enterName);
      return;
    }
    if (total == null || total <= 0) {
      _toast(s.msgEnterAmount);
      return;
    }
    if (periods < 2 || periods > 120) {
      _toast(s.installmentPeriods);
      return;
    }
    if (_accountId <= 0) {
      _toast(s.msgSelectAccount);
      return;
    }
    setState(() => _saving = true);
    try {
      final info = await ensureDb();
      final due = <int>[];
      var cursor = _firstRun;
      for (var i = 0; i < periods; i++) {
        due.add(cursor.millisecondsSinceEpoch);
        cursor = advanceCycleLocal(cursor, _period, 1);
      }
      await saveInstallmentPlan(
        input: InstallmentPlanInput(
          bookId: info.bookId,
          name: name,
          detailType: _detailType,
          totalCents: total,
          periods: periods,
          dueMs: Int64List.fromList(due),
          period: _period,
          accountId: _accountId,
          groupId: 0,
          categoryId: 0,
          remark: '',
          planKind: 0,
        ),
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast(userError(err, s, fallback: s.msgSaveFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final total = tryParseAmountText(
      _total.text,
      decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
    );
    final periods = int.tryParse(_periods.text.trim()) ?? 0;
    final per = total != null && total > 0 && periods > 0
        ? total ~/ periods
        : 0;
    final canSave =
        _name.text.trim().isNotEmpty &&
        total != null &&
        total > 0 &&
        periods >= 2 &&
        periods <= 120 &&
        _accountId > 0 &&
        !_saving;
    return PickerSheet(
      title: s.newInstallment,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(s.cycleName),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _name,
                decoration: cardInputDecoration(hint: s.nameHint),
                onChanged: (_) => setState(() {}),
              ),
            ),
            SectionHeader(s.detailTypeLabel),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[s.kindExpense, s.kindIncome],
                selectedIndex: _detailType,
                onChanged: (index) => setState(() => _detailType = index),
              ),
            ),
            SectionHeader(s.installmentTotal),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _total,
                keyboardType: TextInputType.numberWithOptions(
                  decimal:
                      (CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2) ==
                      2,
                ),
                decoration: cardInputDecoration(
                  hint:
                      (CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2) ==
                          0
                      ? '0'
                      : '0.00',
                  suffix: CurrencyScope.maybeCurrencyOf(context)?.unit ?? '',
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            SectionHeader(s.installmentPeriods),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _periods,
                keyboardType: TextInputType.number,
                decoration: cardInputDecoration(
                  hint: '6',
                  suffix: s.installmentPeriods,
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            if (per > 0)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.s8),
                child: Text(
                  '${s.cycleAmount}: ${moneyTextOf(per, currency: CurrencyScope.maybeCurrencyOf(context))}',
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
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
                subtitle:
                    '${_firstRun.year}-${two(_firstRun.month)}-${two(_firstRun.day)}',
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

/// 亲情卡补差表单：卡账户、来源账户、目标余额、周期、首次执行。
class _FamilyFormSheet extends StatefulWidget {
  const _FamilyFormSheet({required this.accounts, this.edit});

  final List<AccountDto> accounts;
  final CycleRowDto? edit;

  @override
  State<_FamilyFormSheet> createState() => _FamilyFormSheetState();
}

class _FamilyFormSheetState extends State<_FamilyFormSheet> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _target = TextEditingController();
  int _accountId = 0;
  int _fromId = 0;
  int _period = kCyclePeriodMonth;
  DateTime _firstRun = DateTime.now();
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final accounts = widget.accounts;
    _accountId = accounts.isNotEmpty ? accounts.first.id.toInt() : 0;
    _fromId = accounts.length > 1 ? accounts[1].id.toInt() : 0;
    final edit = widget.edit;
    if (edit != null) {
      _name.text = edit.name;
      if (edit.familyFromAccountId > 0) {
        _fromId = edit.familyFromAccountId.toInt();
      }
      if (edit.accountId > 0) _accountId = edit.accountId.toInt();
      if (edit.period >= 0) _period = edit.period.toInt().clamp(0, 4);
      if (edit.startMs > 0) {
        _firstRun = DateTime.fromMillisecondsSinceEpoch(edit.startMs.toInt());
      }
    }
  }

  bool _targetPrefilled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_targetPrefilled) return;
    _targetPrefilled = true;
    final edit = widget.edit;
    if (edit != null) {
      _target.text = moneyTextOf(
        edit.familyTargetCents.toInt(),
        currency: CurrencyScope.maybeCurrencyOf(context),
        showUnit: false,
      );
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _target.dispose();
    super.dispose();
  }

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

  Future<void> _save() async {
    final s = stringsOf(context);
    final name = _name.text.trim();
    final target = tryParseAmountText(
      _target.text,
      decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
    );
    if (name.isEmpty) {
      _toast(s.enterName);
      return;
    }
    if (target == null || target <= 0) {
      _toast(s.msgEnterAmount);
      return;
    }
    if (_accountId <= 0 || _fromId <= 0) {
      _toast(s.msgSelectAccount);
      return;
    }
    if (_accountId == _fromId) {
      _toast(s.familySameAccount);
      return;
    }
    setState(() => _saving = true);
    try {
      final info = await ensureDb();
      await saveFamilyCycle(
        input: FamilyCycleInput(
          id: widget.edit?.id ?? 0,
          bookId: info.bookId,
          name: name,
          accountId: _accountId,
          fromAccountId: _fromId,
          targetCents: target,
          period: _period,
          num: 1,
          firstRunMs: _firstRun.millisecondsSinceEpoch,
          endMode: 0,
          endMs: 0,
          executeCount: 0,
        ),
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (err) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast(userError(err, s, fallback: s.msgSaveFailed));
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final target = tryParseAmountText(
      _target.text,
      decimals: CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2,
    );
    final canSave =
        _name.text.trim().isNotEmpty &&
        target != null &&
        target > 0 &&
        _accountId > 0 &&
        _fromId > 0 &&
        _accountId != _fromId &&
        !_saving;
    return PickerSheet(
      title: s.newFamilyCycle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          0,
          Tokens.s16,
          Tokens.s24,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(bottom: Tokens.s8),
              child: Text(
                s.familyHint,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            SectionHeader(s.cycleName),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _name,
                decoration: cardInputDecoration(hint: s.nameHint),
                onChanged: (_) => setState(() {}),
              ),
            ),
            SectionHeader(s.familyTarget),
            AppCard(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: TextField(
                controller: _target,
                keyboardType: TextInputType.numberWithOptions(
                  decimal:
                      (CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2) ==
                      2,
                ),
                decoration: cardInputDecoration(
                  hint:
                      (CurrencyScope.maybeCurrencyOf(context)?.decimals ?? 2) ==
                          0
                      ? '0'
                      : '0.00',
                  suffix: CurrencyScope.maybeCurrencyOf(context)?.unit ?? '',
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            SectionHeader(s.cyclePeriod),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[for (var p = 0; p <= 4; p++) s.periodName(p)],
                selectedIndex: _period,
                onChanged: (index) => setState(() => _period = index),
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
            SectionHeader(s.familyFromAccount),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[for (final a in widget.accounts) a.name],
                selectedIndex: widget.accounts.indexWhere(
                  (a) => a.id.toInt() == _fromId,
                ),
                onChanged: (index) =>
                    setState(() => _fromId = widget.accounts[index].id.toInt()),
              ),
            ),
            SectionHeader(s.firstRun),
            AppCard(
              padding: EdgeInsets.zero,
              child: GroupedListTile(
                icon: Icons.calendar_today_outlined,
                title: s.firstRun,
                subtitle:
                    '${_firstRun.year}-${two(_firstRun.month)}-${two(_firstRun.day)}',
                showChevron: true,
                onTap: _pickFirstRun,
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
