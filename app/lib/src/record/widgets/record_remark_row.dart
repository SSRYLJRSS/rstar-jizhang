// 共享备注行：默认单行入口，点开共享 RemarkSheet；传入控制器时内联编辑。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import 'record_field_feedback.dart';
import 'record_field_row.dart';

/// 备注行：有备注显示内容，否则显示占位；内联模式仍走系统 IME 输入。
class RecordRemarkRow extends StatelessWidget {
  /// 创建备注行。
  const RecordRemarkRow({
    super.key,
    required this.remark,
    required this.placeholder,
    this.onTap,
    this.rowKey,
    this.valueKey,
    this.focusNode,
    this.controller,
    this.inputKey,
    this.onChanged,
  }) : assert(
         onTap != null || controller != null,
         'RecordRemarkRow requires onTap or controller',
       );

  /// 当前备注（空串走占位）。
  final String remark;

  /// 占位文案。
  final String placeholder;

  /// 点击回调；内联输入模式下可为空。
  final VoidCallback? onTap;

  /// 整行 key。
  final Key? rowKey;

  /// 值文本 key。
  final Key? valueKey;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  /// 内联输入控制器；非空时渲染可编辑输入框。
  final TextEditingController? controller;

  /// 内联输入框 key。
  final Key? inputKey;

  /// 内联输入变化回调。
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller;
    if (controller != null) {
      final scheme = Theme.of(context).colorScheme;
      return CreateFieldRow(
        key: rowKey,
        value: TextField(
          key: inputKey,
          controller: controller,
          focusNode: focusNode,
          onChanged: onChanged,
          maxLines: 1,
          style: TextStyle(fontSize: Tokens.fontBody, color: scheme.onSurface),
          decoration: InputDecoration(
            hintText: placeholder,
            hintStyle: TextStyle(
              fontSize: Tokens.fontBody,
              color: scheme.onSurfaceVariant,
            ),
            isDense: true,
            border: InputBorder.none,
            contentPadding: EdgeInsets.zero,
          ),
        ),
      );
    }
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
