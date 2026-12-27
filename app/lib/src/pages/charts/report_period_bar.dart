// 报表顶栏与期间选择 Sheet（UI-08）。
//
// 顶栏形态（02-page-specs §6.1）：上一期 / 居中日期 / 下一期，
// 左右各 48dp 等宽，中间 Expanded 真正居中；不放齿轮、账本图标等不对称按钮。
// 日期点击进入期间 Sheet：月/年分段，月选年月、年选年份。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import 'report_preferences.dart';

/// 顶栏「上一期」按钮 Key（几何测试定位）。
const Key reportPeriodPrevKey = ValueKey<String>('report-period-prev');

/// 顶栏「下一期」按钮 Key。
const Key reportPeriodNextKey = ValueKey<String>('report-period-next');

/// 顶栏日期按钮 Key。
const Key reportPeriodTitleKey = ValueKey<String>('report-period-title');

/// 期间选择结果。
class ReportPeriodChoice {
  /// 创建选择结果。
  const ReportPeriodChoice({
    required this.mode,
    required this.year,
    this.month = 1,
  });

  /// 月模式 / 年模式。
  final ReportPeriodMode mode;

  /// 年。
  final int year;

  /// 月（1..12；年模式忽略）。
  final int month;
}

/// 报表顶栏：左右各 48dp 箭头 + Expanded 居中日期。
class ReportPeriodBar extends StatelessWidget {
  /// 创建顶栏。
  const ReportPeriodBar({
    super.key,
    required this.title,
    required this.onPrev,
    required this.onNext,
    required this.onTapTitle,
    this.prevTooltip = '',
    this.nextTooltip = '',
  });

  /// 居中标题（`2026年11月` / `2026年`）。
  final String title;

  /// 上一期。
  final VoidCallback onPrev;

  /// 下一期。
  final VoidCallback onNext;

  /// 点击日期打开期间 Sheet。
  final VoidCallback onTapTitle;

  /// 上一期无障碍文案。
  final String prevTooltip;

  /// 下一期无障碍文案。
  final String nextTooltip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
      child: Row(
        children: <Widget>[
          ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: IconButton(
              key: reportPeriodPrevKey,
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.chevron_left),
              tooltip: prevTooltip.isEmpty ? null : prevTooltip,
              onPressed: onPrev,
            ),
          ),
          Expanded(
            child: Center(
              child: InkWell(
                key: reportPeriodTitleKey,
                onTap: onTapTitle,
                borderRadius: Tokens.br8,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s8,
                    vertical: Tokens.s4,
                  ),
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: IconButton(
              key: reportPeriodNextKey,
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.chevron_right),
              tooltip: nextTooltip.isEmpty ? null : nextTooltip,
              onPressed: onNext,
            ),
          ),
        ],
      ),
    );
  }
}

/// 期间选择 Sheet（月/年）。
class ReportPeriodSheet extends StatefulWidget {
  /// 创建 Sheet。
  const ReportPeriodSheet({
    super.key,
    required this.strings,
    required this.initialMode,
    required this.initialYear,
    required this.initialMonth,
  });

  /// 文案。
  final RstarStrings strings;

  /// 当前模式。
  final ReportPeriodMode initialMode;

  /// 当前年。
  final int initialYear;

  /// 当前月。
  final int initialMonth;

  /// 以模态 Sheet 打开。
  static Future<ReportPeriodChoice?> show(
    BuildContext context, {
    required RstarStrings strings,
    required ReportPeriodMode mode,
    required int year,
    required int month,
  }) {
    return PickerSheet.show<ReportPeriodChoice>(
      context: context,
      title: strings.reportSelectPeriod,
      child: ReportPeriodSheet(
        strings: strings,
        initialMode: mode,
        initialYear: year,
        initialMonth: month,
      ),
    );
  }

  @override
  State<ReportPeriodSheet> createState() => _ReportPeriodSheetState();
}

class _ReportPeriodSheetState extends State<ReportPeriodSheet> {
  late ReportPeriodMode _mode = widget.initialMode;
  late int _year = widget.initialYear;
  late final int _month = widget.initialMonth;

  void _pop({ReportPeriodMode? mode, int? year, int? month}) {
    Navigator.of(context).pop(
      ReportPeriodChoice(
        mode: mode ?? _mode,
        year: year ?? _year,
        month: month ?? _month,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s24,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SegmentedButton<ReportPeriodMode>(
            showSelectedIcon: false,
            segments: <ButtonSegment<ReportPeriodMode>>[
              ButtonSegment<ReportPeriodMode>(
                value: ReportPeriodMode.month,
                label: Text(s.reportPeriodMonth),
              ),
              ButtonSegment<ReportPeriodMode>(
                value: ReportPeriodMode.year,
                label: Text(s.reportPeriodYear),
              ),
            ],
            selected: <ReportPeriodMode>{_mode},
            onSelectionChanged: (selection) =>
                setState(() => _mode = selection.first),
          ),
          const SizedBox(height: Tokens.s16),
          _yearStepper(theme),
          const SizedBox(height: Tokens.s16),
          if (_mode == ReportPeriodMode.month)
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s8,
              children: <Widget>[
                for (var month = 1; month <= 12; month++)
                  _MonthChoice(
                    label: s.reportMonthOnly(month),
                    selected: month == _month,
                    onTap: () => _pop(
                      mode: ReportPeriodMode.month,
                      year: _year,
                      month: month,
                    ),
                  ),
              ],
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.actionMin),
              child: FilledButton(
                onPressed: () => _pop(mode: ReportPeriodMode.year, year: _year),
                child: Text(s.reportPeriodYearTitle(_year)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _yearStepper(ThemeData theme) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        IconButton(
          icon: const Icon(Icons.chevron_left),
          tooltip: widget.strings.prevPeriod,
          onPressed: () => setState(() => _year -= 1),
        ),
        SizedBox(
          width: Tokens.s32 * 3,
          child: Text(
            '$_year',
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium,
          ),
        ),
        IconButton(
          icon: const Icon(Icons.chevron_right),
          tooltip: widget.strings.nextPeriod,
          onPressed: () => setState(() => _year += 1),
        ),
      ],
    );
  }
}

class _MonthChoice extends StatelessWidget {
  const _MonthChoice({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: Tokens.s32 * 2 + Tokens.s16,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.actionMin),
        child: selected
            ? FilledButton(onPressed: onTap, child: Text(label, maxLines: 1))
            : OutlinedButton(
                onPressed: onTap,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(Tokens.actionMin),
                  side: BorderSide(color: scheme.outlineVariant),
                ),
                child: Text(label, maxLines: 1),
              ),
      ),
    );
  }
}
