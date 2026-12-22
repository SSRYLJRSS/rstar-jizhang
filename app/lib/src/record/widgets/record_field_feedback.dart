// 共享字段错误、保存失败 banner 与行内只读说明（错误靠近字段；banner 为 liveRegion）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';

/// 字段值文本：正文统一字号；占位统一使用次要色。
class RecordValueText extends StatelessWidget {
  /// 创建字段值文本。
  const RecordValueText(
    this.text, {
    super.key,
    this.textKey,
    required this.placeholder,
    this.textAlign = TextAlign.end,
  });

  /// 展示文本。
  final String text;

  /// 是否为占位/未选文本。
  final bool placeholder;

  /// 对齐方式。
  final TextAlign textAlign;

  /// 文本节点 key（挂在内层 Text 上，便于按 key 读取文本样式）。
  final Key? textKey;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Text(
      text,
      key: textKey,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: textAlign,
      style: TextStyle(
        fontSize: Tokens.fontBody,
        color: placeholder ? scheme.onSurfaceVariant : scheme.onSurface,
      ),
    );
  }
}

/// 单个字段的错误提示（贴近字段；liveRegion 让读屏播报）。
class RecordFieldError extends StatelessWidget {
  /// 创建字段错误。
  const RecordFieldError({
    super.key,
    required this.message,
    required this.color,
  });

  /// 错误文案。
  final String message;

  /// 错误色（来自主题 scheme.error）。
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      label: message,
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s4,
          Tokens.s16,
          Tokens.s8,
        ),
        child: Text(
          message,
          style: TextStyle(fontSize: Tokens.fontCaption, color: color),
        ),
      ),
    );
  }
}

/// 字段 + 紧邻字段的错误提示（错误不离开字段所在区域）。
class RecordFieldSection extends StatelessWidget {
  /// 创建字段错误包裹。
  const RecordFieldSection({
    super.key,
    required this.child,
    this.error,
    this.errorColor,
  });

  /// 字段控件。
  final Widget child;

  /// 错误文案（null 不显示）。
  final String? error;

  /// 错误色；缺省取主题 error。
  final Color? errorColor;

  @override
  Widget build(BuildContext context) {
    final message = error;
    if (message == null) return child;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        child,
        RecordFieldError(
          message: message,
          color: errorColor ?? Theme.of(context).colorScheme.error,
        ),
      ],
    );
  }
}

/// 保存失败提示条（固定在底部操作区上方，所有输入仍保留）。
class RecordSaveErrorBanner extends StatelessWidget {
  /// 创建保存失败提示条。
  const RecordSaveErrorBanner({super.key, required this.message});

  /// 错误文案。
  final String message;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      label: message,
      excludeSemantics: true,
      child: Container(
        width: double.infinity,
        color: scheme.errorContainer,
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s8,
        ),
        child: Text(
          message,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: scheme.onErrorContainer,
          ),
        ),
      ),
    );
  }
}

/// 行内弱提示文本（历史只读说明等）。
class RecordInlineInfoRow extends StatelessWidget {
  /// 创建行内提示。
  const RecordInlineInfoRow({
    super.key,
    required this.message,
    this.padding = const EdgeInsets.symmetric(
      horizontal: Tokens.s16,
      vertical: Tokens.s8,
    ),
  });

  /// 提示文案。
  final String message;

  /// 外边距。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: padding,
      child: Text(
        message,
        style: TextStyle(
          fontSize: Tokens.fontCaption,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
