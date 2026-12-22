// 共享时间行与共享日期时间滚轮 route。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../widgets/date_time_wheel_picker.dart';
import 'record_field_row.dart';
import 'record_focus.dart';

/// 面板/表单弹层统一包装签名（首页用于在弹层打开期间隐藏自绘键盘）。
typedef RecordSheetRunner = Future<T?> Function<T>(Future<T?> Function() open);

/// 打开共享日期时间滚轮（同一 Navigator，不另起 engine；取消返回 null）。
Future<int?> showRecordDateTimePicker(
  BuildContext context, {
  required int initialMs,
}) {
  final s = stringsOf(context);
  final controller = DateTimeWheelExitController(sessionId: 0);
  return showDateTimeWheelPicker(
    context: context,
    initialMs: initialMs,
    exitController: controller,
    title: s.dateTimePickerTitle,
  );
}

/// 时间行显示值：今天/跨年 yyyy-MM-dd/当年 MM-dd + 星期 + 补零时间。
String recordOccurredLabel(int occurredMs, RstarStrings s, {DateTime? now}) {
  final t = DateTime.fromMillisecondsSinceEpoch(occurredMs);
  final current = now ?? DateTime.now();
  final isToday =
      t.year == current.year &&
      t.month == current.month &&
      t.day == current.day;
  final weekday = s.weekday(t.weekday - 1);
  final dateLabel = isToday
      ? '${s.todayMarker} $weekday'
      : t.year != current.year
      ? '${t.year}-${_two(t.month)}-${_two(t.day)} $weekday'
      : '${_two(t.month)}-${_two(t.day)} $weekday';
  return '$dateLabel ${_two(t.hour)}:${_two(t.minute)}';
}

String _two(int v) => v < 10 ? '0$v' : '$v';

/// 时间行：合并显示日期与时间值；点开共享日期时间滚轮。
class RecordTimeRow extends StatelessWidget {
  /// 创建时间行。
  const RecordTimeRow({
    super.key,
    required this.occurredMs,
    required this.onChanged,
    this.rowKey,
    this.labelKey,
    this.valueKey,
    this.trailingKey,
    this.focusNode,
    this.labelBuilder,
    this.withSheet,
  });

  /// 当前发生时间（UTC 毫秒）。
  final int occurredMs;

  /// 滚轮确认后的新时间回调。
  final ValueChanged<int> onChanged;

  /// 整行 key。
  final Key? rowKey;

  /// 标签 key。
  final Key? labelKey;

  /// 值文本 key。
  final Key? valueKey;

  /// 右箭头 key。
  final Key? trailingKey;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  /// 自定义时间展示文案；缺省按共享的今天/跨年格式。
  final String Function(int occurredMs, RstarStrings s)? labelBuilder;

  /// 弹层统一包装（首页用于临时隐藏自绘键盘）。
  final RecordSheetRunner? withSheet;

  Future<void> _pick(BuildContext context) async {
    Future<int?> open() =>
        showRecordDateTimePicker(context, initialMs: occurredMs);
    final runner = withSheet;
    final pending = runner == null ? open() : runner<int?>(open);
    final picked = await withRecordFocusReturn(pending, focusNode);
    if (!context.mounted) return;
    if (picked != null) onChanged(picked);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final label =
        labelBuilder?.call(occurredMs, s) ?? recordOccurredLabel(occurredMs, s);
    return CreateFieldRow(
      key: rowKey,
      label: s.timeLabel,
      labelKey: labelKey,
      value: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerRight,
        child: Text(
          label,
          key: valueKey,
          maxLines: 1,
          style: TextStyle(
            fontSize: Tokens.fontBody,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      ),
      showChevron: true,
      trailingKey: trailingKey,
      onTap: () => _pick(context),
      focusNode: focusNode,
    );
  }
}
