// 共享金额区：金额大字 + 字段错误（颜色按记账类型取收支/主文字色）。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart';
import '../../design/tokens.dart';
import '../model/record_kind.dart';

/// 金额展示区（首页与面板共用）；传入 [controller] 时以内联输入框承载编辑。
class RecordAmountBlock extends StatelessWidget {
  /// 创建金额区。
  const RecordAmountBlock({
    super.key,
    required this.kind,
    this.amount,
    this.controller,
    this.inputKey,
    this.onChanged,
    this.keyboardType,
    this.hintText,
    this.error,
  }) : assert(
         amount != null || controller != null,
         'RecordAmountBlock requires amount or controller',
       );

  /// 当前记账类型（决定金额颜色）。
  final EntryKind kind;

  /// 金额输入状态（i64 分，无浮点）；[controller] 为空时用于展示。
  final AmountInput? amount;

  /// 内联编辑控制器；传入后金额区渲染为输入框，由调用方按原值校验。
  final TextEditingController? controller;

  /// 输入框 key。
  final Key? inputKey;

  /// 输入变化回调。
  final ValueChanged<String>? onChanged;

  /// 输入键盘类型。
  final TextInputType? keyboardType;

  /// 输入为空时的占位文案。
  final String? hintText;

  /// 金额错误文案。
  final String? error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (kind) {
      EntryKind.expense => Tokens.expenseOf(context),
      EntryKind.income => Tokens.incomeOf(context),
      EntryKind.transfer || EntryKind.loan => scheme.onSurface,
    };
    final controller = this.controller;
    final Widget amountContent;
    if (controller != null) {
      amountContent = TextField(
        key: inputKey,
        controller: controller,
        onChanged: onChanged,
        keyboardType: keyboardType,
        maxLines: 1,
        style: TextStyle(
          fontSize: Tokens.fontAmount,
          fontWeight: FontWeight.w600,
          height: Tokens.lineTight,
          letterSpacing: Tokens.letterTight,
          color: color,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: TextStyle(
            fontSize: Tokens.fontAmount,
            color: scheme.onSurfaceVariant,
          ),
          isDense: true,
          border: InputBorder.none,
          contentPadding: EdgeInsets.zero,
        ),
      );
    } else {
      final state = amount!;
      amountContent = FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          // 空缓冲显示 0.00（原版大字初值），输入中按原始键入回显
          state.isEmpty ? state.emptyDisplay : state.display,
          maxLines: 1,
          // 金额大字不随「字体大小」缩放：再放大一档会挤掉同行内容。
          textScaler: TextScaler.noScaling,
          style: TextStyle(
            fontSize: Tokens.fontAmount,
            fontWeight: FontWeight.w600,
            height: Tokens.lineTight,
            letterSpacing: Tokens.letterTight,
            color: color,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
        Tokens.s8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(children: <Widget>[Expanded(child: amountContent)]),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Semantics(
                liveRegion: true,
                label: error,
                excludeSemantics: true,
                child: Text(
                  error!,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.error,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
