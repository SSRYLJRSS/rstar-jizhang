// 共享表单行布局：统一标签列、右值区与行尾控件轴线（首页与面板共用）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';

/// 字段行标签列宽度：窄屏按比例收窄，常规宽度保持稳定列宽。
double createFieldLabelWidth(double availableWidth) =>
    (availableWidth * 0.40).clamp(96.0, 136.0).toDouble();

/// 表单行：标签列 + 右值区 + 行尾动作。
///
/// [label] 非空时使用固定标签列，值靠右；[label] 为空时作为输入/组合行，
/// 值从 [leading] 后开始。两种模式共用行高、内边距与行尾轴线。
class CreateFieldRow extends StatelessWidget {
  /// 创建字段行。
  const CreateFieldRow({
    super.key,
    required this.value,
    this.label,
    this.labelKey,
    this.leading,
    this.actions = const <Widget>[],
    this.showChevron = false,
    this.trailingIcon = Icons.chevron_right,
    this.trailingKey,
    this.onTap,
    this.focusNode,
  });

  /// 字段值。
  final Widget value;

  /// 左侧标签；为空时切到输入/组合行布局。
  final String? label;

  /// 标签槽 key。
  final Key? labelKey;

  /// 输入/组合行最左侧的图标或头像。
  final Widget? leading;

  /// 值区与箭头之间的行尾动作。
  final List<Widget> actions;

  /// 是否在统一右内边距处显示 chevron。
  final bool showChevron;

  /// 行尾图标；默认右箭头。
  final IconData trailingIcon;

  /// chevron key。
  final Key? trailingKey;

  /// 整行点击回调。
  final VoidCallback? onTap;

  /// 触发控件焦点节点（弹层关闭后由调用方把焦点还回此处）。
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasFixedLabel = label != null;
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: Tokens.rowHeight),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final labelWidth = createFieldLabelWidth(constraints.maxWidth);
            return Row(
              children: <Widget>[
                if (leading != null) ...<Widget>[
                  leading!,
                  const SizedBox(width: Tokens.s12),
                ],
                if (hasFixedLabel) ...<Widget>[
                  SizedBox(
                    key: labelKey,
                    width: labelWidth,
                    child: Text(
                      label!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tokens.fontBody,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                ],
                Expanded(
                  child: Align(
                    alignment: hasFixedLabel
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: value,
                  ),
                ),
                ...actions,
                if (showChevron)
                  SizedBox(
                    width: Tokens.iconMd + Tokens.s4,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Icon(
                        trailingIcon,
                        key: trailingKey,
                        size: Tokens.iconMd,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
    if (onTap == null) return content;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(onTap: onTap, focusNode: focusNode, child: content),
    );
  }
}

/// 字段行尾动作：保留 48dp 命中区，图标视觉右缘贴齐行内轴线。
class CreateFieldAction extends StatelessWidget {
  /// 创建行尾动作。
  const CreateFieldAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.focusNode,
  });

  /// 图标或进度指示器。
  final Widget icon;

  /// 提示与无障碍标签。
  final String tooltip;

  /// 点击回调；空值禁用。
  final VoidCallback? onPressed;

  /// 触发控件焦点节点。
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: InkResponse(
          onTap: onPressed,
          focusNode: focusNode,
          radius: Tokens.touchTarget / 2,
          child: SizedBox(
            width: Tokens.touchTarget,
            height: Tokens.touchTarget,
            child: Align(alignment: Alignment.centerRight, child: icon),
          ),
        ),
      ),
    );
  }
}
