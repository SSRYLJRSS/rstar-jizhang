// 共享金额区：金额大字 + 字段错误（颜色按记账类型取收支/主文字色）。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart';
import '../../design/tokens.dart';
import '../model/record_kind.dart';

/// 金额展示区（首页与面板共用）。
class RecordAmountBlock extends StatelessWidget {
  /// 创建金额区。
  const RecordAmountBlock({
    super.key,
    required this.kind,
    required this.amount,
    this.error,
  });

  /// 当前记账类型（决定金额颜色）。
  final EntryKind kind;

  /// 金额输入状态（i64 分，无浮点）。
  final AmountInput amount;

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
          Row(
            children: <Widget>[
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    // 空缓冲显示 0.00（原版大字初值），输入中按原始键入回显
                    amount.isEmpty ? amount.emptyDisplay : amount.display,
                    maxLines: 1,
                    // 金额大字不随「字体大小」缩放：再放大一档会挤掉同行内容。
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(
                      fontSize: Tokens.fontAmount,
                      fontWeight: FontWeight.w600,
                      height: Tokens.lineTight,
                      letterSpacing: Tokens.letterTight,
                      color: color,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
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
