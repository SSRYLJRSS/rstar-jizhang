// 共享面板金额键盘：公开 AmountKeyPad + 退格（可选收起）列。
// 只承载金额键，不含保存键，也不含首页 KeyPad 的次操作（再记）键。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/key_pad.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';

/// 共享数字/金额键盘。
class RecordKeypad extends StatelessWidget {
  /// 创建共享键盘。
  const RecordKeypad({
    super.key,
    required this.onDigit,
    this.onDot,
    this.onCalculator,
    this.onBackspace,
    this.onCollapse,
    this.enabled = true,
    this.allowDecimal = true,
    this.backspaceLabel,
    this.collapseLabel,
  });

  /// 数字键回调。
  final ValueChanged<int> onDigit;

  /// 小数点回调。
  final VoidCallback? onDot;

  /// 计算器回调。
  final VoidCallback? onCalculator;

  /// 退格回调。
  final VoidCallback? onBackspace;

  /// 收起回调（非 null 时右列显示退格/收起两格）。
  final VoidCallback? onCollapse;

  /// 是否可用。
  final bool enabled;

  /// 是否允许小数点（0 位小数币种传 false）。
  final bool allowDecimal;

  /// 退格无障碍文案（缺省 l10n `keypadBackspace`）。
  final String? backspaceLabel;

  /// 收起按钮文案（缺省 l10n `keypadCollapse`）。
  final String? collapseLabel;

  /// 键盘总高（4 行键 + 3 道 4dp 间隙）。
  static const double _totalHeight = Tokens.keyHeight * 4 + Tokens.s4 * 3;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final backspace = backspaceLabel ?? s.keypadBackspace;
    final collapse = collapseLabel ?? s.keypadCollapse;
    final showCollapse = onCollapse != null;
    return Padding(
      padding: const EdgeInsets.all(Tokens.s4),
      child: SizedBox(
        height: _totalHeight,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(
              child: AmountKeyPad(
                onDigit: onDigit,
                onDot: onDot,
                onCalculator: onCalculator,
                enabled: enabled,
                allowDecimal: allowDecimal,
              ),
            ),
            const SizedBox(width: Tokens.s4),
            SizedBox(
              width: Tokens.keypadSaveWidth,
              child: showCollapse
                  ? Column(
                      children: <Widget>[
                        Expanded(
                          child: _RecordPadKey(
                            icon: Icons.backspace_outlined,
                            semanticLabel: backspace,
                            raised: true,
                            onTap: enabled ? onBackspace : null,
                          ),
                        ),
                        const SizedBox(height: Tokens.s4),
                        Expanded(
                          child: _RecordPadKey(
                            label: collapse,
                            semanticLabel: collapse,
                            raised: true,
                            size: Tokens.fontBody,
                            onTap: enabled ? onCollapse : null,
                          ),
                        ),
                      ],
                    )
                  : Column(
                      children: <Widget>[
                        SizedBox(
                          height: Tokens.keyHeight,
                          child: _RecordPadKey(
                            icon: Icons.backspace_outlined,
                            semanticLabel: backspace,
                            raised: true,
                            onTap: enabled ? onBackspace : null,
                          ),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 单个键盘按键：与首页 KeyPad 同一 Tokens 与按压缩放，但独立实现避免改 key_pad.dart。
class _RecordPadKey extends StatefulWidget {
  const _RecordPadKey({
    this.label,
    this.icon,
    this.semanticLabel,
    this.onTap,
    this.raised = false,
    this.size = Tokens.fontTitle,
  });

  final String? label;
  final IconData? icon;
  final String? semanticLabel;
  final VoidCallback? onTap;
  final bool raised;
  final double size;

  @override
  State<_RecordPadKey> createState() => _RecordPadKeyState();
}

class _RecordPadKeyState extends State<_RecordPadKey> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.onTap != null;
    final background = widget.raised
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerHighest;
    final foreground = enabled
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: Tokens.alphaDisabled);
    final icon = widget.icon;
    final content = Material(
      color: background,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br16),
      child: InkWell(
        onTap: widget.onTap,
        onHighlightChanged: (value) => setState(() => _pressed = value),
        child: Center(
          child: icon != null
              ? Icon(icon, size: Tokens.keyIcon, color: foreground)
              : Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      widget.label ?? '',
                      maxLines: 1,
                      textScaler: TextScaler.noScaling,
                      style: TextStyle(
                        fontSize: widget.size,
                        fontWeight: FontWeight.w500,
                        color: foreground,
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
    final key = AnimatedScale(
      scale: _pressed ? Tokens.pressedScale : 1,
      duration: Tokens.pressDuration,
      curve: Tokens.pressCurve,
      child: content,
    );
    final label = widget.semanticLabel;
    if (label == null) return key;
    return Semantics(
      button: true,
      enabled: enabled,
      label: label,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: key,
    );
  }
}
