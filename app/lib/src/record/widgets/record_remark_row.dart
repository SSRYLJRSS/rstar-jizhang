// 共享备注行：单行入口，点开共享 RemarkSheet（页面内不嵌 TextField）。
library;

import 'package:material_ui/material_ui.dart';

import 'record_field_feedback.dart';
import 'record_field_row.dart';

/// 备注行：有备注显示内容，否则显示占位。
class RecordRemarkRow extends StatelessWidget {
  /// 创建备注行。
  const RecordRemarkRow({
    super.key,
    required this.remark,
    required this.placeholder,
    required this.onTap,
    this.rowKey,
    this.valueKey,
    this.focusNode,
  });

  /// 当前备注（空串走占位）。
  final String remark;

  /// 占位文案。
  final String placeholder;

  /// 点击回调。
  final VoidCallback onTap;

  /// 整行 key。
  final Key? rowKey;

  /// 值文本 key。
  final Key? valueKey;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final hasRemark = remark.isNotEmpty;
    return CreateFieldRow(
      key: rowKey,
      value: RecordValueText(
        hasRemark ? remark : placeholder,
        textKey: valueKey,
        placeholder: !hasRemark,
        textAlign: TextAlign.start,
      ),
      onTap: onTap,
      focusNode: focusNode,
    );
  }
}
