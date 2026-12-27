// 自定义报表设置页（UI-07）：只读写纯展示偏好（getConfig/setConfig）。
//
// 依据 ui-migration-v5/02-page-specs.md §6.2 与 03-data-contracts.md §6：
// - 入口只在「设置 → 自定义报表」；报表顶栏不放齿轮；
// - 开关写入成功后才显示新状态；失败恢复原值并在页面内提示（不用 toast 冒充已保存）；
// - 年模式只在报表页隐藏预算/每日卡，不修改用户保存的开关。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/empty_state.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import 'charts/report_preferences.dart';
import 'charts/report_views.dart';
import '../design/components/responsive_body.dart';

/// 自定义报表页。
class ReportCustomPage extends StatefulWidget {
  /// 创建页面；[source] 仅供测试注入，默认走真实 configs。
  const ReportCustomPage({super.key, this.source});

  /// 偏好读写来源。
  final ReportPreferencesSource? source;

  @override
  State<ReportCustomPage> createState() => _ReportCustomPageState();
}

class _ReportCustomPageState extends State<ReportCustomPage> {
  late final ReportPreferencesSource _source =
      widget.source ?? ReportPreferencesStore();

  ReportPreferences? _prefs;
  List<ReportView> _views = const <ReportView>[];
  bool _loading = true;
  bool _failed = false;
  bool _saveFailed = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
    _loadViews();
  }

  Future<void> _loadViews() async {
    try {
      final views = await loadReportViews();
      if (mounted) setState(() => _views = views);
    } catch (e) {
      debugPrint('[report_custom] load views failed: ${errorText(e)}');
    }
  }

  Future<void> _saveCurrentView() async {
    final s = stringsOf(context);
    final prefs = _prefs;
    if (prefs == null) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _ReportViewNameDialog(
        title: s.reportViewSave,
        label: s.reportViewName,
      ),
    );
    if (name == null || !mounted) return;
    final next = <ReportView>[
      ..._views.where((v) => v.name != name),
      ReportView(name: name, values: prefs.toValues()),
    ];
    try {
      await saveReportViews(next);
    } catch (e) {
      if (mounted) _snack(userError(e, s, fallback: s.settingsSaveFailed));
      return;
    }
    if (mounted) setState(() => _views = next);
  }

  Future<void> _deleteView(ReportView view) async {
    final s = stringsOf(context);
    final next = _views
        .where((v) => v.name != view.name)
        .toList(growable: false);
    try {
      await saveReportViews(next);
    } catch (e) {
      if (mounted) _snack(userError(e, s, fallback: s.msgDeleteFailed));
      return;
    }
    if (mounted) setState(() => _views = next);
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _load() async {
    final gen = ++_generation;
    if (mounted) {
      setState(() {
        _loading = true;
        _failed = false;
      });
    }
    try {
      final prefs = await _source.load();
      if (!mounted || gen != _generation) return;
      setState(() {
        _prefs = prefs;
        _loading = false;
      });
    } catch (_) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  /// 乐观更新 + 失败回滚；写入期间禁用重复提交。
  Future<void> _apply(ReportPreferences next) async {
    final previous = _prefs;
    if (previous == null || next == previous) return;
    setState(() {
      _prefs = next;
      _saveFailed = false;
    });
    try {
      await _source.save(next);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _prefs = previous;
        _saveFailed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsReportCustomTitle)),
      body: ResponsiveBody(child: _body(s)),
    );
  }

  Widget _body(RstarStrings s) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_failed) {
      return EmptyState(
        message: s.loadFailed,
        action: FilledButton(onPressed: _load, child: Text(s.retry)),
      );
    }
    final prefs = _prefs!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s32,
      ),
      children: <Widget>[
        if (_saveFailed)
          Padding(
            padding: const EdgeInsets.only(bottom: Tokens.s8),
            child: Text(
              s.reportPrefSaveFailed,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          ),
        SectionHeader(s.reportPeriodMode),
        _card(<Widget>[
          _segmented<ReportPeriodMode>(
            values: const <ReportPeriodMode>[
              ReportPeriodMode.month,
              ReportPeriodMode.year,
            ],
            selected: prefs.periodMode,
            label: (m) => m == ReportPeriodMode.month
                ? s.reportPeriodMonth
                : s.reportPeriodYear,
            onSelected: (m) => _apply(prefs.copyWith(periodMode: m)),
          ),
        ]),

        SectionHeader(s.settingsSectionReport),
        _card(<Widget>[
          _switchRow(
            icon: Icons.assessment_outlined,
            title: s.reportCardSummary,
            value: prefs.summaryVisible,
            onChanged: (v) => _apply(prefs.copyWith(summaryVisible: v)),
          ),
          _switchRow(
            icon: Icons.savings_outlined,
            title: s.reportCardBudget,
            value: prefs.budgetVisible,
            onChanged: (v) => _apply(prefs.copyWith(budgetVisible: v)),
          ),
          _switchRow(
            icon: Icons.pie_chart_outline,
            title: s.reportCardExpense,
            value: prefs.expenseVisible,
            onChanged: (v) => _apply(prefs.copyWith(expenseVisible: v)),
          ),
          _switchRow(
            icon: Icons.show_chart,
            title: s.reportCardTrend,
            value: prefs.trendVisible,
            onChanged: (v) => _apply(prefs.copyWith(trendVisible: v)),
          ),
          _switchRow(
            icon: Icons.bar_chart,
            title: s.reportCardCompare,
            value: prefs.compareVisible,
            onChanged: (v) => _apply(prefs.copyWith(compareVisible: v)),
          ),
          _switchRow(
            icon: Icons.calendar_today_outlined,
            title: s.reportCardDaily,
            value: prefs.dailyVisible,
            onChanged: (v) => _apply(prefs.copyWith(dailyVisible: v)),
          ),
          _switchRow(
            icon: Icons.trending_up,
            title: s.reportCardIncome,
            value: prefs.incomeVisible,
            onChanged: (v) => _apply(prefs.copyWith(incomeVisible: v)),
          ),
        ]),

        SectionHeader(s.reportTrendMetric),
        _card(<Widget>[
          _segmented<TrendMetric>(
            values: TrendMetric.values,
            selected: prefs.trendMetric,
            label: (m) => switch (m) {
              TrendMetric.expense => s.reportMetricExpense,
              TrendMetric.income => s.reportMetricIncome,
              TrendMetric.balance => s.reportMetricBalance,
            },
            onSelected: (m) => _apply(prefs.copyWith(trendMetric: m)),
          ),
        ]),

        SectionHeader(s.reportTrendChart),
        _card(<Widget>[
          _segmented<TrendChart>(
            values: TrendChart.values,
            selected: prefs.trendChart,
            label: (c) =>
                c == TrendChart.bar ? s.reportChartBar : s.reportChartLine,
            onSelected: (c) => _apply(prefs.copyWith(trendChart: c)),
          ),
        ]),

        SectionHeader(s.reportTrendPoints),
        _card(<Widget>[
          _segmented<int>(
            values: const <int>[6, 12],
            selected: prefs.trendMonths == 12 ? 12 : 6,
            label: (n) => n == 12 ? s.reportMonths12 : s.reportMonths6,
            onSelected: (n) => _apply(prefs.copyWith(trendMonths: n)),
          ),
        ]),

        SectionHeader(s.reportBreakdownView),
        _card(<Widget>[
          _segmented<BreakdownView>(
            values: BreakdownView.values,
            selected: prefs.breakdownView,
            label: (v) =>
                v == BreakdownView.donut ? s.reportViewDonut : s.reportViewRank,
            onSelected: (v) => _apply(prefs.copyWith(breakdownView: v)),
          ),
        ]),

        SectionHeader(s.reportViewsTitle),
        _card(<Widget>[
          GroupedListTile(
            icon: Icons.bookmark_add_outlined,
            title: s.reportViewSave,
            showChevron: true,
            onTap: _saveCurrentView,
          ),
          if (_views.isEmpty)
            Padding(
              padding: const EdgeInsets.all(Tokens.s16),
              child: Text(s.reportViewEmpty),
            )
          else
            for (final view in _views)
              GroupedListTile(
                icon: Icons.bookmark_outline,
                title: view.name,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, Tokens.touchTarget),
                        padding: const EdgeInsets.symmetric(
                          horizontal: Tokens.s4,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () async {
                        await _apply(view.toPreferences());
                        if (!mounted) return;
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(content: Text(s.reportViewApplied)),
                          );
                      },
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.reportViewApply,
                          style: const TextStyle(fontSize: Tokens.fontLabel),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: s.delete,
                      onPressed: () => _deleteView(view),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
              ),
        ]),
      ],
    );
  }

  Widget _card(List<Widget> rows) => AppCard(
    padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
    child: Column(children: rows),
  );

  Widget _switchRow({
    required IconData icon,
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return GroupedListTile(
      icon: icon,
      title: title,
      trailing: Switch(value: value, onChanged: onChanged),
    );
  }

  /// 分段选择：48dp 触控目标的 ChoiceChip 组（不只靠颜色表达选中态）。
  Widget _segmented<T>({
    required List<T> values,
    required T selected,
    required String Function(T) label,
    required ValueChanged<T> onSelected,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s12,
      ),
      child: Wrap(
        spacing: Tokens.s8,
        runSpacing: Tokens.s8,
        children: <Widget>[
          for (final value in values)
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
              child: ChoiceChip(
                label: Text(label(value)),
                selected: value == selected,
                onSelected: (_) => onSelected(value),
                showCheckmark: false,
              ),
            ),
        ],
      ),
    );
  }
}

/// 保存视图名称弹窗：自持 controller，空名在字段下方提示且不关闭。
class _ReportViewNameDialog extends StatefulWidget {
  const _ReportViewNameDialog({required this.title, required this.label});

  final String title;
  final String label;

  @override
  State<_ReportViewNameDialog> createState() => _ReportViewNameDialogState();
}

class _ReportViewNameDialogState extends State<_ReportViewNameDialog> {
  final TextEditingController _name = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _name.text.trim();
    if (text.isEmpty) {
      setState(() => _error = stringsOf(context).enterName);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _name,
        autofocus: true,
        maxLength: 24,
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(labelText: widget.label, errorText: _error),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(onPressed: _submit, child: Text(s.save)),
      ],
    );
  }
}
