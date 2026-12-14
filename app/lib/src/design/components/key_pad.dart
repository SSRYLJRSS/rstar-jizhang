// 数字键盘（WP-16）：记一笔页底部常驻键盘；表单里用 compact 紧凑档。
//
// 布局（docs/ui-spec/04-spec-create.md / §A3）：
//   左 3 列 × 4 行：1 2 3 / 4 5 6 / 7 8 9 / 🧮 0 .
//   右列 68dp：⌫ 删除（上）| 再记（中）| 保存（下，主色大块）
// 观感（§B2）：键区无边框、按键 16dp 连续圆角、按压缩放 0.96（90ms）。
//
// 键盘只负责回调，不持有金额状态：页面自己做「按键 → 分值」的状态机
// （见 `src/amount.dart` 的 AmountInput，禁止浮点）。
library;

import 'package:material_ui/material_ui.dart';

import '../../l10n.dart';
import '../tokens.dart';

/// 键盘形态。
enum KeyPadMode {
  /// 记账页基准键盘：数字区 + 退格 / 再记 / 保存。
  full,

  /// 表单内嵌键盘：数字区 + 退格 + 收起条，保存由表单固定页脚承担。
  compact,
}

/// 金额数字区：3 列 × 4 行数字键（1–9、🧮/±、0、小数点），不含右侧动作列。
///
/// 拆出来是为了让记账页的 [KeyPad.full] 与账户 / 预算等表单的紧凑键盘共用
/// 同一套数字网格，避免两处各画一遍导致尺寸漂移。
class AmountKeyPad extends StatelessWidget {
  /// 创建数字区。
  const AmountKeyPad({
    super.key,
    required this.onDigit,
    this.onDot,
    this.onCalculator,
    this.onToggleSign,
    this.enabled = true,
  });

  /// 数字键回调。
  final ValueChanged<int> onDigit;

  /// 小数点回调。
  final VoidCallback? onDot;

  /// 计算器回调。
  final VoidCallback? onCalculator;

  /// 正负号回调（非 null 时左下角显示 ±，取代计算器键）。
  final VoidCallback? onToggleSign;

  /// 是否可用。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final digit = enabled ? onDigit : null;
    return Column(
      children: <Widget>[
        _digitRow(<int>[7, 8, 9], digit),
        const SizedBox(height: Tokens.s4),
        _digitRow(<int>[4, 5, 6], digit),
        const SizedBox(height: Tokens.s4),
        _digitRow(<int>[1, 2, 3], digit),
        const SizedBox(height: Tokens.s4),
        SizedBox(
          height: Tokens.keyHeight,
          child: Row(
            children: <Widget>[
              Expanded(
                child: onToggleSign != null
                    ? _Key(label: '±', onTap: enabled ? onToggleSign : null)
                    : _Key(
                        icon: Icons.calculate_outlined,
                        onTap: enabled ? onCalculator : null,
                      ),
              ),
              const SizedBox(width: Tokens.s4),
              Expanded(
                child: _Key(
                  label: '0',
                  onTap: digit == null ? null : () => digit(0),
                ),
              ),
              const SizedBox(width: Tokens.s4),
              Expanded(
                child: _Key(label: '.', onTap: enabled ? onDot : null),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 一行三个数字键。
  Widget _digitRow(List<int> digits, ValueChanged<int>? handler) {
    return SizedBox(
      height: Tokens.keyHeight,
      child: Row(
        children: <Widget>[
          for (var i = 0; i < digits.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: Tokens.s4),
            Expanded(
              child: _Key(
                label: '${digits[i]}',
                onTap: handler == null ? null : () => handler(digits[i]),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 数字键盘：`KeyPad(onDigit: ..., againLabel: '再记', saveLabel: '保存', ...)`。
///
/// - [onDigit]：数字键 0-9 回调；
/// - [onDot]：小数点回调；
/// - [onBackspace]：退格回调（右列上）；
/// - [onCalculator]：计算器回调（左下 🧮；null 时按键置灰）；
/// - [onToggleSign]：正负号回调（非 null 时左下角显示 ±，取代计算器键）；
/// - [onSaveAndAgain]：再记回调（右列中；null 时置灰）；
/// - [onSave]：保存回调（右列下，主色大块；null 时置灰）；
/// - [againLabel] / [saveLabel]：右列文案（调用方从 l10n 传入）；
/// - [enabled]：整体禁用（保存中）；
/// - [mode]：[KeyPadMode.full] 为记账页基准外观，[KeyPadMode.compact] 只保留
///   数字、退格与收起条，保存改由表单固定页脚承担；
/// - [onCollapse]：紧凑档的收起回调；非 null 时顶部显示 44dp 收起条。
class KeyPad extends StatelessWidget {
  /// 创建数字键盘。
  const KeyPad({
    super.key,
    required this.onDigit,
    required this.againLabel,
    required this.saveLabel,
    this.onDot,
    this.onBackspace,
    this.onCalculator,
    this.onToggleSign,
    this.onSaveAndAgain,
    this.onSave,
    this.enabled = true,
    this.mode = KeyPadMode.full,
    this.onCollapse,
  });

  /// 数字键回调。
  final ValueChanged<int> onDigit;

  /// 小数点回调。
  final VoidCallback? onDot;

  /// 退格回调。
  final VoidCallback? onBackspace;

  /// 计算器回调。
  final VoidCallback? onCalculator;

  /// 正负号回调（非 null 时左下角显示 ±）。
  final VoidCallback? onToggleSign;

  /// 再记回调。
  final VoidCallback? onSaveAndAgain;

  /// 保存回调。
  final VoidCallback? onSave;

  /// 再记文案。
  final String againLabel;

  /// 保存文案。
  final String saveLabel;

  /// 是否整体可用。
  final bool enabled;

  /// 键盘形态。
  final KeyPadMode mode;

  /// 紧凑档收起回调（非 null 时顶部显示收起条）。
  final VoidCallback? onCollapse;

  /// 键盘总高（4 行键 + 3 道 4dp 间隙）。
  static const double _totalHeight = Tokens.keyHeight * 4 + Tokens.s4 * 3;

  /// 收起条高。
  static const double _collapseHeight = 44;

  @override
  Widget build(BuildContext context) {
    if (mode == KeyPadMode.compact) return _buildCompact(context);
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
                onToggleSign: onToggleSign,
                enabled: enabled,
              ),
            ),
            const SizedBox(width: Tokens.s4),
            SizedBox(
              width: Tokens.keypadSaveWidth,
              child: Column(
                children: <Widget>[
                  SizedBox(
                    height: Tokens.keyHeight,
                    child: _Key(
                      icon: Icons.backspace_outlined,
                      raised: true,
                      onTap: enabled ? onBackspace : null,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                  SizedBox(
                    height: Tokens.keyHeight,
                    child: _Key(
                      label: againLabel,
                      size: Tokens.fontBody,
                      raised: true,
                      onTap: enabled ? onSaveAndAgain : null,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                  Expanded(
                    child: _Key(
                      label: saveLabel,
                      primary: true,
                      onTap: enabled ? onSave : null,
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

  /// 紧凑档：收起条 + 数字区 + 仅退格的右列（无再记 / 保存）。
  Widget _buildCompact(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(Tokens.s4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (onCollapse != null) ...<Widget>[
            SizedBox(
              height: _collapseHeight,
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: onCollapse,
                  icon: const Icon(
                    Icons.keyboard_arrow_down,
                    size: Tokens.iconLg,
                  ),
                  label: Text(stringsOf(context).hideKeyboard),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(
                      Tokens.touchTarget,
                      Tokens.touchTarget,
                    ),
                    textStyle: const TextStyle(fontSize: Tokens.fontLabel),
                  ),
                ),
              ),
            ),
            const SizedBox(height: Tokens.s4),
          ],
          SizedBox(
            height: _totalHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(
                  child: AmountKeyPad(
                    onDigit: onDigit,
                    onDot: onDot,
                    onCalculator: onCalculator,
                    onToggleSign: onToggleSign,
                    enabled: enabled,
                  ),
                ),
                const SizedBox(width: Tokens.s4),
                SizedBox(
                  width: Tokens.keypadSaveWidth,
                  child: Column(
                    children: <Widget>[
                      SizedBox(
                        height: Tokens.keyHeight,
                        child: _Key(
                          icon: Icons.backspace_outlined,
                          raised: true,
                          onTap: enabled ? onBackspace : null,
                        ),
                      ),
                      const Spacer(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 单个按键：连续圆角块 + 按压缩放（0.96 / 90ms）。
class _Key extends StatefulWidget {
  const _Key({
    this.label,
    this.icon,
    this.onTap,
    this.primary = false,
    this.raised = false,
    this.size = Tokens.fontTitle,
  });

  final String? label;
  final IconData? icon;
  final VoidCallback? onTap;

  /// 主色大块（保存键）。
  final bool primary;

  /// 略高一档的底色（退格 / 再记）。
  final bool raised;

  /// 文案字号。
  final double size;

  @override
  State<_Key> createState() => _KeyState();
}

class _KeyState extends State<_Key> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.onTap != null;
    // 主色大块（保存）不可用时必须退成中性底 + 淡字：金额 0 时仍留满块主色，
    // 用户会以为能点（WP-18 装机验收发现）。
    final background = widget.primary
        ? (enabled ? scheme.primary : scheme.surfaceContainerHighest)
        : widget.raised
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerHighest;
    final baseForeground = widget.primary ? scheme.onPrimary : scheme.onSurface;
    final foreground = enabled
        ? baseForeground
        : (widget.primary ? scheme.onSurface : baseForeground).withValues(
            alpha: Tokens.alphaDisabled,
          );
    final icon = widget.icon;

    return AnimatedScale(
      scale: _pressed ? Tokens.pressedScale : 1,
      duration: Tokens.pressDuration,
      curve: Tokens.pressCurve,
      child: Material(
        color: background,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br16),
        child: InkWell(
          onTap: widget.onTap,
          onHighlightChanged: (value) => setState(() => _pressed = value),
          child: Center(
            child: icon != null
                ? Icon(icon, size: Tokens.keyIcon, color: foreground)
                : Text(
                    widget.label ?? '',
                    maxLines: 1,
                    // 键盘键不随「字体大小」缩放（WP-21c）：键高固定 56dp，
                    // 放大文字会撑破自绘键盘网格。
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(
                      fontSize: widget.size,
                      fontWeight: widget.primary
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: foreground,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
