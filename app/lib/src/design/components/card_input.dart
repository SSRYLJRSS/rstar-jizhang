// 卡片内输入框的专用装饰（C9）。
//
// 主题给 `InputDecoration` 默认开了 `filled: true` 与 12dp 描边
// （`design/theme.dart` 的 inputDecorationTheme），页面只写 `border: InputBorder.none`
// 时它是最低优先级兜底，从不生效 —— 白卡里会再套一个灰底框。
// 这里把四个 border 与 filled 全部显式关掉；只在卡片内使用，不改全局主题。
library;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// 整行输入框（名称、组名、金额等）。
///
/// [hint] / [suffix] / [label] 原样透传给 [InputDecoration]。
InputDecoration cardInputDecoration({
  String? hint,
  String? suffix,
  String? label,
}) => InputDecoration(
  hintText: hint,
  suffixText: suffix,
  labelText: label,
  filled: false,
  border: InputBorder.none,
  enabledBorder: InputBorder.none,
  focusedBorder: InputBorder.none,
  disabledBorder: InputBorder.none,
  contentPadding: const EdgeInsets.symmetric(vertical: Tokens.s12),
);

/// `ListTile` 尾部输入框：宽度受限、右对齐。
///
/// 额外清掉主题的 16dp 内容内边距，否则文字会向左偏出尾部对齐位置。
InputDecoration cardTrailingInputDecoration({String? hint, String? suffix}) =>
    cardInputDecoration(
      hint: hint,
      suffix: suffix,
    ).copyWith(isDense: true, contentPadding: EdgeInsets.zero);
