// 预算页（WP-21b 视觉重排）：总预算·已支出双卡 + 当月预算行列表 + 预算详情页。
//
// 规格：`docs/ui-spec/07-spec-settings-admin.md` §4；详情对照 `build-cache/orig-ui/25-more-details.*`
// （该图即「本月预算」详情：周期区间 / 预算剩余大数 / 今日额度 / 进度条含「今天」刻度 /
// 编辑·转移·报表 / 总预算·已支出双卡）。
//
// 保留的原功能（bridge 调用与业务口径一律不变）：
// - 已花聚合在 Rust 侧（`list_budgets`，口径 = 旧 `spent_cents`：剔除 not_include、只计支出、
//   按绑定档位过滤），Dart 只渲染；超支判定（spent > limit）同样由 Rust 给出；
// - 预算月窗口由 `billing_month_window` 划（月起算日参与）；
// - 新建 `insert_budget` / 编辑 `update_budget`（档位 0 总 / 1 一级 / 2 二级）/ 软删 `soft_delete_budget`；
// - 表单 Sheet 走 PickerSheet（IME 避让 + 单子滚动红线）。
//
// 已知 bridge 缺口（TODO WP-22b）：
// - 「今日额度 / 今日剩余」官方口径应由 Rust 算（07-spec §9 预算需补「今日额度计算」）；
//   本页按展示层推导：今日额度 = 剩余 / 本账单月剩余天数（含今天，整数除法），
//   今日剩余的「今日已花」bridge 未提供 → 详情只显示今日额度；
// - 预算转移（把额度转到其它分类）bridge 无函数 → 按钮给出「待接入」提示；
// - 结转（rollover）、分类/标签关联字段 bridge 未提供 → 表单不含这两项。
library;

import 'package:material_ui/material_ui.dart';

import '../amount.dart';
import '../calendar.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/category_avatar.dart';
import '../design/components/empty_state.dart';
import '../design/components/key_pad.dart';
import '../design/components/money_text.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/pill_tabs.dart';
import '../design/components/section_header.dart';
import '../design/components/stat_tile.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 预算页。
class BudgetsPage extends StatefulWidget {
  /// 创建预算页。
  const BudgetsPage({super.key});

  @override
  State<BudgetsPage> createState() => _BudgetsPageState();
}

class _BudgetsPageState extends State<BudgetsPage> {
  /// 当前账单月窗口起点（null = 含今天的账单月）。
  int? _monthStartMs;

  /// 当前账单月窗口终点（左闭右开）。
  int? _monthEndMs;

  /// 预算页数据。
  BudgetsPageDto? _page;

  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final now = DateTime.now();
      final window = CalendarWindows.billingMonthAt(
        _monthStartMs ?? now.millisecondsSinceEpoch,
        info.monthStart,
      );
      final page = await listBudgetsWindow(
        bookId: info.bookId,
        monthStartMs: window.startMs,
        monthEndMs: window.endMs,
        monthText: CalendarWindows.monthLabel(window),
      );
      if (!mounted) return;
      setState(() {
        _monthStartMs = window.startMs;
        _monthEndMs = window.endMs;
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

  /// 新建 / 编辑预算 Sheet；保存成功返回 true。
  Future<void> _openForm([BudgetRowDto? edit]) async {
    final page = _page;
    final start = _monthStartMs;
    if (page == null || start == null) return;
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
      builder: (_) => _BudgetFormSheet(
        edit: edit,
        monthStartMs: start,
        monthText: page.month,
        groups: page.groups,
        categories: page.categories,
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 进入预算详情页（编辑/删除后回来重载列表）。
  Future<void> _openDetail(BudgetRowDto row) async {
    final start = _monthStartMs;
    if (start == null) return;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => _BudgetDetailPage(
          budgetId: row.id.toInt(),
          monthStartMs: start,
        ),
      ),
    );
    if (mounted) await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final page = _page;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.budgetsTitle),
        actions: <Widget>[
          if (page != null)
            Padding(
              padding: const EdgeInsets.only(right: Tokens.s16),
              child: Center(
                child: Text(
                  page.month,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
      floatingActionButton: page == null
          ? null
          : FloatingActionButton.extended(
              onPressed: () => _openForm(),
              icon: const Icon(Icons.add),
              label: Text(s.newBudget),
            ),
      body: _error != null
          ? _errorBody(s)
          : page == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _reload,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: Tokens.s8,
                ),
                children: <Widget>[
                  _overviewCards(page, s),
                  const SizedBox(height: Tokens.s12),
                  if (page.rows.isEmpty)
                    EmptyState(
                      message: s.noBudget,
                      illustration: Icon(
                        Icons.savings_outlined,
                        size: Tokens.iconEmpty,
                        color: theme.colorScheme.outline,
                      ),
                    )
                  else
                    for (final b in page.rows) _budgetRow(b, s),
                  const SizedBox(height: Tokens.s32 * 2),
                ],
              ),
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

  /// 总预算 / 已支出双卡。
  ///
  /// RP-32：已支出对明细聚合一次（`monthSpentCents`），不再把嵌套预算行的
  /// spent 相加；没有 kind=0 总预算时不展示「合并总额」。
  Widget _overviewCards(BudgetsPageDto page, RstarStrings s) {
    final spent = page.monthSpentCents.toInt();
    if (!page.hasTotalBudget) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppCard(
            child: StatTile(
              label: s.budgetSpent,
              valueCents: spent,
              align: TextAlign.center,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s8,
              Tokens.s8,
              0,
            ),
            child: Text(
              s.noTotalBudgetHint,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: AppCard(
            child: StatTile(
              label: s.budgetTotal,
              valueCents: page.totalLimitCents.toInt(),
              align: TextAlign.center,
            ),
          ),
        ),
        const SizedBox(width: Tokens.s12),
        Expanded(
          child: AppCard(
            child: StatTile(
              label: s.budgetSpent,
              valueCents: spent,
              align: TextAlign.center,
            ),
          ),
        ),
      ],
    );
  }

  /// 预算行卡：图标 + 名称 + 周期区间 + 剩余；进度条；已用 / 总额 + 剩余日均。
  Widget _budgetRow(BudgetRowDto b, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final days = _windowDays(_monthStartMs, _monthEndMs);
    final perDay = b.remainingCents ~/ days.daysLeft;
    final name = _rowName(b, s);
    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      onTap: () => _openDetail(b),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              CategoryAvatar(
                icon: b.kind == 0
                    ? Icons.savings_outlined
                    : Icons.pie_chart_outline,
                color: scheme.primary,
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
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      _periodText(_monthStartMs, _monthEndMs),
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
              const SizedBox(width: Tokens.s8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    b.overspent ? s.budgetOverspent : s.budgetRemaining,
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: b.overspent ? scheme.error : scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                  MoneyText(
                    b.remainingCents,
                    size: MoneySize.title,
                    kind: b.overspent ? MoneyKind.expense : MoneyKind.neutral,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          BudgetProgressBar(
            usedCents: b.spentCents,
            totalCents: b.limitCents,
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            children: <Widget>[
              // 已用 / 总额（与旧 UI `0.00 / 2,000.00` 同格式）
              MoneyText(b.spentCents, size: MoneySize.label),
              Text(
                ' / ',
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              MoneyText(b.limitCents, size: MoneySize.label),
              const Spacer(),
              Text(
                '${s.budgetRemainingPerDay} ',
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              MoneyText(perDay, size: MoneySize.label),
            ],
          ),
        ],
      ),
    );
  }

  /// 预算行名（引用失效时按档位兜底，同旧 UI）。
  String _rowName(BudgetRowDto b, RstarStrings s) {
    if (b.name.isNotEmpty) return b.name;
    return switch (b.kind) {
      1 => s.groupLabel,
      2 => s.categoryLabel,
      _ => s.budgetTotal,
    };
  }
}

/// 账单月窗口派生的展示量（全部为展示层推导，金额仍是 int 分）。
typedef _WindowDays = ({int totalDays, int daysLeft, int daysElapsed});

/// 账期天数 / 剩余天数（含今天）/ 已过天数（含今天）。
_WindowDays _windowDays(int? startMs, int? endMs) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  if (startMs == null || endMs == null) {
    return (totalDays: 1, daysLeft: 1, daysElapsed: 1);
  }
  final startLocal = DateTime.fromMillisecondsSinceEpoch(startMs);
  final endLocal = DateTime.fromMillisecondsSinceEpoch(endMs);
  final startDay = DateTime(startLocal.year, startLocal.month, startLocal.day);
  final endDay = DateTime(endLocal.year, endLocal.month, endLocal.day);
  var total = endDay.difference(startDay).inDays;
  if (total <= 0) total = 1;
  var left = endDay.difference(today).inDays;
  if (left <= 0) left = 1;
  var elapsed = today.difference(startDay).inDays + 1;
  if (elapsed <= 0) elapsed = 1;
  return (totalDays: total, daysLeft: left, daysElapsed: elapsed);
}

/// 窗口 → `MM.dd - MM.dd`（原版详情左上角周期文字）。
String _periodText(int? startMs, int? endMs) {
  if (startMs == null || endMs == null) return '';
  final start = DateTime.fromMillisecondsSinceEpoch(startMs);
  // 终点为左闭右开：展示末日的最后一天
  final end = DateTime.fromMillisecondsSinceEpoch(endMs - 1);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(start.month)}.${two(start.day)} - '
      '${two(end.month)}.${two(end.day)}';
}

/// 剩余百分比（两位小数；`formatCents` 复用为「两位小数格式化」）。
String _remainPercent(int remainingCents, int limitCents) {
  if (limitCents <= 0) return formatCents(0);
  return formatCents((remainingCents * 10000) ~/ limitCents);
}

/// 预算详情页（原版 25-more-details）：剩余大数 / 今日额度 / 进度条含今天刻度 /
/// 编辑·转移·报表 / 总预算·已支出双卡。
class _BudgetDetailPage extends StatefulWidget {
  const _BudgetDetailPage({
    required this.budgetId,
    required this.monthStartMs,
  });

  /// 预算 id（软删后行消失）。
  final int budgetId;

  /// 所属账单月窗口起点。
  final int monthStartMs;

  @override
  State<_BudgetDetailPage> createState() => _BudgetDetailPageState();
}

class _BudgetDetailPageState extends State<_BudgetDetailPage> {
  BudgetRowDto? _row;
  BudgetsPageDto? _page;
  int? _startMs;
  int? _endMs;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  /// 重新取当月预算并按 id 定位本行（编辑后立即刷新大数/进度）。
  Future<void> _reload() async {
    try {
      final info = await ensureDb();
      final window = CalendarWindows.billingMonthAt(
        widget.monthStartMs,
        info.monthStart,
      );
      final page = await listBudgetsWindow(
        bookId: info.bookId,
        monthStartMs: window.startMs,
        monthEndMs: window.endMs,
        monthText: CalendarWindows.monthLabel(window),
      );
      final row = page.rows.where((r) => r.id.toInt() == widget.budgetId);
      if (!mounted) return;
      setState(() {
        _page = page;
        _startMs = window.startMs;
        _endMs = window.endMs;
        _row = row.isEmpty ? null : row.first;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _row = null;
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 编辑本预算（保存后重载详情）。
  Future<void> _edit() async {
    final row = _row;
    final page = _page;
    final start = _startMs;
    if (row == null || page == null || start == null) return;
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
      builder: (_) => _BudgetFormSheet(
        edit: row,
        monthStartMs: start,
        monthText: page.month,
        groups: page.groups,
        categories: page.categories,
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  /// 删除本预算（确认后软删 → 返回列表页）。
  Future<void> _delete() async {
    final s = stringsOf(context);
    final row = _row;
    if (row == null) return;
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
    try {
      await softDeleteBudget(id: row.id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      _toast('${s.msgDeleteFailed}: $e');
    }
  }

  /// 转到报表 Tab（报表维度页签默认月视图）。
  void _openReport() => Navigator.of(context).pushNamed('/charts');

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final row = _row;
    return Scaffold(
      appBar: AppBar(
        title: Text(row == null ? s.budgetsTitle : s.monthBudget),
        actions: <Widget>[
          if (row != null)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: s.delete,
              onPressed: _delete,
            ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${s.loadFailed}: $_error',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(onPressed: _reload, child: Text(s.retry)),
                  ],
                ),
              ),
            )
          : row == null
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _reload,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s8,
                  vertical: Tokens.s8,
                ),
                children: <Widget>[
                  _summaryCard(row, s),
                  const SizedBox(height: Tokens.s12),
                  _doubleCards(row, s),
                  const SizedBox(height: Tokens.s32),
                ],
              ),
            ),
    );
  }

  /// 主卡：周期区间 + 预算剩余大数 + 今日额度 + 剩余% + 进度条（含今天刻度）+ 三按钮。
  Widget _summaryCard(BudgetRowDto row, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final days = _windowDays(_startMs, _endMs);
    final perDay = row.remainingCents ~/ days.daysLeft;
    // 「今天」刻度 = 本月已过时间占比（仅展示用浮点，金额仍是 int 分）
    final span = (_endMs ?? 0) - (_startMs ?? 0);
    final ratio = span <= 0
        ? 0.0
        : ((DateTime.now().millisecondsSinceEpoch - (_startMs ?? 0)) /
                  span)
              .clamp(0.0, 1.0)
              .toDouble();
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            _periodText(_startMs, _endMs),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s16),
          Center(
            child: Text(
              s.budgetBalanceTitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          Center(
            child: MoneyText(
              row.remainingCents,
              size: MoneySize.display,
              kind: row.overspent ? MoneyKind.expense : MoneyKind.neutral,
            ),
          ),
          const SizedBox(height: Tokens.s8),
          // 今日额度（bridge 未提供官方口径 → 展示层按剩余/剩余天数推导，见文件头）
          Center(
            child: Text(
              '${s.budgetTodayQuota} ${formatMoney(perDay)}',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              s.budgetRemainPercent(_remainPercent(row.remainingCents, row.limitCents)),
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Tokens.s4),
          // 进度条：「今天」刻度（原版 24dp 粗条 → 令牌 12dp 档，见报告差异）
          BudgetProgressBar(
            usedCents: row.spentCents,
            totalCents: row.limitCents,
            markerLabel: s.todayMarker,
            markerRatio: ratio,
            height: Tokens.s12,
          ),
          const SizedBox(height: Tokens.s24),
          Row(
            children: <Widget>[
              Expanded(
                child: _actionButton(
                  icon: Icons.edit_outlined,
                  label: s.edit,
                  onPressed: _edit,
                ),
              ),
              const SizedBox(width: Tokens.s8),
              if (kShowUnfinishedEntries) ...<Widget>[
                Expanded(
                  child: _actionButton(
                    icon: Icons.swap_horiz,
                    label: s.budgetTransfer,
                    onPressed: () => _toast(s.msgBudgetTransferSoon),
                  ),
                ),
                const SizedBox(width: Tokens.s8),
              ],
              Expanded(
                child: _actionButton(
                  icon: Icons.donut_small_outlined,
                  label: s.budgetReport,
                  onPressed: _openReport,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 三个等宽描边按钮（编辑 / 转移 / 报表，高 48dp 关键操作档）。
  Widget _actionButton({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
  }) => OutlinedButton.icon(
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, Tokens.actionMin),
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
    ),
    onPressed: onPressed,
    icon: Icon(icon, size: Tokens.iconSm),
    label: Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: Tokens.fontLabel),
    ),
  );

  /// 总预算 / 已支出双卡（各含日均）。
  Widget _doubleCards(BudgetRowDto row, RstarStrings s) {
    final days = _windowDays(_startMs, _endMs);
    final limitPerDay = row.limitCents ~/ days.totalDays;
    final spentPerDay = row.spentCents ~/ days.daysElapsed;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: _statCard(s.budgetTotal, row.limitCents, limitPerDay, s),
        ),
        const SizedBox(width: Tokens.s12),
        Expanded(
          child: _statCard(s.budgetSpent, row.spentCents, spentPerDay, s),
        ),
      ],
    );
  }

  /// 单张统计卡：标签 + 金额 + 日均。
  Widget _statCard(
    String label,
    int cents,
    int perDayCents,
    RstarStrings s,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s8),
          MoneyText(
            cents,
            size: MoneySize.title,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            '${s.budgetDailyAvg} ${formatMoney(perDayCents)}',
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 新建/编辑预算表单（PickerSheet 内容；IME 避让由 PickerSheet 提供）。
class _BudgetFormSheet extends StatefulWidget {
  const _BudgetFormSheet({
    this.edit,
    required this.monthStartMs,
    required this.monthText,
    required this.groups,
    required this.categories,
  });

  /// 编辑目标（null = 新建）。
  final BudgetRowDto? edit;

  /// 预算挂靠的账单月窗口起点。
  final int monthStartMs;

  /// 预算月份标签 `YYYY-MM`（本地账单月，RP-02）。
  final String monthText;

  /// 支出一级分类。
  final List<CategoryGroupDto> groups;

  /// 支出二级分类（含 groupId 供联动过滤）。
  final List<CategoryDto> categories;

  @override
  State<_BudgetFormSheet> createState() => _BudgetFormSheetState();
}

class _BudgetFormSheetState extends State<_BudgetFormSheet> {
  /// 绑定档位（0 总 / 1 一级 / 2 二级）。
  int _kind = 0;

  /// 限额（分；AmountInput 状态机，无浮点）。
  final AmountInput _amount = AmountInput();

  /// 绑定的一级 / 二级分类 id（0 = 未选）。
  int _groupId = 0;
  int _categoryId = 0;

  bool _saving = false;

  bool get _isEdit => widget.edit != null;

  @override
  void initState() {
    super.initState();
    final e = widget.edit;
    if (e != null) {
      _kind = e.kind.toInt().clamp(0, 2);
      prefillCents(_amount, e.limitCents.toInt());
      _groupId = e.classGroupId.toInt();
      _categoryId = e.classCategoryId.toInt();
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 二级分类候选（选了一级组时按组过滤，未选组时列全部）。
  List<CategoryDto> get _cats => _groupId == 0
      ? widget.categories
      : widget.categories.where((c) => c.groupId == _groupId).toList();

  Future<void> _save() async {
    final s = stringsOf(context);
    final limit = _amount.cents;
    if (limit <= 0) {
      _toast(s.msgEnterAmount);
      return;
    }
    if (_kind == 1 && _groupId <= 0) {
      _toast(s.msgSelectCategory);
      return;
    }
    if (_kind == 2 && _categoryId <= 0) {
      _toast(s.msgSelectCategory);
      return;
    }
    setState(() => _saving = true);
    try {
      final e = widget.edit;
      if (e != null) {
        await updateBudget(
          id: e.id,
          kind: _kind,
          limitCents: limit,
          classGroupId: _kind == 1 ? _groupId : 0,
          classCategoryId: _kind == 2 ? _categoryId : 0,
        );
      } else {
        await insertBudgetAt(
          bookId: (await ensureDb()).bookId,
          monthText: widget.monthText,
          kind: _kind,
          limitCents: limit,
          classGroupId: _kind == 1 ? _groupId : 0,
          classCategoryId: _kind == 2 ? _categoryId : 0,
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
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return PickerSheet(
      title: _isEdit ? s.editBudget : s.newBudget,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Tokens.s8, 0, Tokens.s8, Tokens.s24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionHeader(
              s.budgetBind,
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s12,
                Tokens.s4,
                Tokens.s8,
              ),
            ),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
              child: PillTabs(
                items: <String>[s.budgetTotal, s.groupLabel, s.categoryLabel],
                selectedIndex: _kind,
                onChanged: (index) => setState(() {
                  _kind = index;
                  _categoryId = 0;
                }),
              ),
            ),
            SectionHeader(s.budgetLimit),
            // 限额行（点击行的任意处都在编辑同一个金额，键盘常驻下方）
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
                          s.budgetLimit,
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
              // 禁用态必须看得见（§B4）：金额 0 时保存键置灰
              onSave: (_saving || _amount.cents <= 0) ? null : _save,
            ),
            if (_kind == 1 || _kind == 2) ...<Widget>[
              SectionHeader(s.groupLabel),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                child: PillTabs(
                  items: <String>[for (final g in widget.groups) g.name],
                  selectedIndex: _groupPillIndex,
                  onChanged: (index) => setState(() {
                    _groupId = widget.groups[index].id.toInt();
                    _categoryId = 0;
                  }),
                ),
              ),
            ],
            if (_kind == 2) ...<Widget>[
              SectionHeader(s.categoryLabel),
              AppCard(
                padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                child: PillTabs(
                  items: <String>[for (final c in _cats) c.name],
                  selectedIndex: _categoryPillIndex,
                  onChanged: (index) => setState(() {
                    _categoryId = _cats[index].id.toInt();
                  }),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 一级组在 PillTabs 里的下标（-1 时组件内不会命中任何项，表现为未选）。
  int get _groupPillIndex => widget.groups.indexWhere(
    (g) => g.id.toInt() == _groupId,
  );

  /// 二级分类在 PillTabs 里的下标。
  int get _categoryPillIndex =>
      _cats.indexWhere((c) => c.id.toInt() == _categoryId);
}
