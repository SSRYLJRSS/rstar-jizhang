// 备注弹层（WP-18；共享中立模型版）：常用备注 chips + 多行输入 + 保存/取消。
//
// 红线（docs/ui-spec/04-spec-create.md）：
// - 备注**只能走弹层 + 系统 IME**，页面内禁止嵌 TextField（会与自绘键盘抢屏）；
// - 弹层含 TextField，必须 `ConstrainedBox(maxHeight: 屏高 × 0.9)` + `SingleChildScrollView`。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';
import '../widgets/record_chip.dart';
import '../widgets/record_focus.dart';

/// 备注弹层：`RemarkSheet.show(context: ..., initial: ..., recent: ...)`。
abstract final class RemarkSheet {
  /// 打开备注弹层，返回新备注（取消返回 null）。
  static Future<String?> show({
    required BuildContext context,
    required String initial,
    required List<String> recent,
    FocusNode? returnFocus,
  }) {
    final future = showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Tokens.transparent,
      barrierColor: Tokens.scrim,
      sheetAnimationStyle: const AnimationStyle(
        duration: Tokens.sheetDuration,
        curve: Tokens.pageCurve,
      ),
      builder: (_) => _RemarkSheetBody(initial: initial, recent: recent),
    );
    return withRecordFocusReturn(future, returnFocus);
  }
}

/// 弹层主体（持有自己的输入控制器，关闭即释放）。
class _RemarkSheetBody extends StatefulWidget {
  const _RemarkSheetBody({required this.initial, required this.recent});

  final String initial;
  final List<String> recent;

  @override
  State<_RemarkSheetBody> createState() => _RemarkSheetBodyState();
}

class _RemarkSheetBodyState extends State<_RemarkSheetBody> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      // IME 避让：键盘弹起时整块上移
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: ConstrainedBox(
        // 红线：限高 90% 屏高 + 内部滚动
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.sizeOf(context).height * Tokens.sheetMaxHeightRatio,
        ),
        child: Material(
          color: scheme.surfaceContainerLow,
          clipBehavior: Clip.antiAlias,
          shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s16,
              Tokens.s16,
              Tokens.s24,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(s.remarkTitle, style: theme.textTheme.titleLarge),
                const SizedBox(height: Tokens.s16),
                TextField(
                  controller: _controller,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 4,
                  textInputAction: TextInputAction.newline,
                  decoration: InputDecoration(hintText: s.remarkHint),
                ),
                const SizedBox(height: Tokens.s16),
                Text(
                  s.recentRemarkTitle,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s8),
                if (widget.recent.isEmpty)
                  Text(
                    s.noRecentRemark,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                else
                  Wrap(
                    spacing: Tokens.s8,
                    runSpacing: Tokens.s8,
                    children: <Widget>[
                      for (final r in widget.recent)
                        AttrChip(
                          label: r,
                          onTap: () {
                            // 点常用备注即填入（光标移到末尾，便于继续编辑）
                            _controller.text = r;
                            _controller.selection = TextSelection.collapsed(
                              offset: r.length,
                            );
                          },
                        ),
                    ],
                  ),
                const SizedBox(height: Tokens.s24),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text(s.cancel),
                      ),
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: FilledButton(
                        onPressed: () =>
                            Navigator.of(context).pop(_controller.text.trim()),
                        child: Text(s.save),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
