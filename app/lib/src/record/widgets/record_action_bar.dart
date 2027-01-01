// 共享独立操作栏：默认自动=取消/存草稿/保存，快速=取消/保存（每个动作恰好一个入口）；
// 可选 showSaveDraft 覆盖入口显隐、pillStyle 切换胶囊两按钮样式。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';

/// 操作栏模式（仅决定是否存在存草稿入口）。
enum RecordActionBarMode {
  /// 自动记账：取消 / 存草稿 / 保存。
  auto,

  /// 快速记账：取消 / 保存。
  quick,
}

/// 共享底部操作栏。
class RecordActionBar extends StatelessWidget {
  /// 创建操作栏。
  const RecordActionBar({
    super.key,
    required this.mode,
    required this.onCancel,
    required this.onSave,
    this.onSaveDraft,
    this.enabled = true,
    this.saving = false,
    this.showSaveDraft,
    this.pillStyle = false,
    this.cancelLabel,
    this.saveDraftLabel,
    this.saveLabel,
  });

  /// 自动 / 快速模式。
  final RecordActionBarMode mode;

  /// 取消回调。
  final VoidCallback? onCancel;

  /// 保存回调（唯一主入口）。
  final VoidCallback? onSave;

  /// 存草稿回调（仅自动模式显示）。
  final VoidCallback? onSaveDraft;

  /// 是否可用。
  final bool enabled;

  /// 是否保存中（保存中所有动作禁用）。
  final bool saving;

  /// 是否显示存草稿入口；null 时保持自动模式默认显示、快速模式隐藏。
  ///
  /// 悬浮面板固定传 false（自动/快速统一两按钮）；首页等其他调用方沿用默认。
  final bool? showSaveDraft;

  /// 是否使用圆角胶囊浅底取消 + 主色保存样式（默认 false 保持原外观）。
  final bool pillStyle;

  /// 取消文案覆盖。
  final String? cancelLabel;

  /// 存草稿文案覆盖。
  final String? saveDraftLabel;

  /// 保存文案覆盖。
  final String? saveLabel;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final active = enabled && !saving;
    final cancel = cancelLabel ?? s.cancel;
    final save = saveLabel ?? s.save;
    final draft = saveDraftLabel ?? s.saveDraft;
    final showDraft = showSaveDraft ?? (mode == RecordActionBarMode.auto);
    const minSize = Size(Tokens.touchTarget, Tokens.touchTarget);
    const padding = EdgeInsets.symmetric(horizontal: Tokens.s8);
    final shape = pillStyle ? const StadiumBorder() : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s8,
        Tokens.s16,
        Tokens.s16,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextButton(
              key: const ValueKey<String>('record.action.cancel'),
              onPressed: active ? onCancel : null,
              style: TextButton.styleFrom(
                backgroundColor: pillStyle
                    ? scheme.surfaceContainerHighest
                    : null,
                foregroundColor: pillStyle ? scheme.onSurface : null,
                minimumSize: minSize,
                padding: padding,
                shape: shape,
              ),
              child: FittedBox(fit: BoxFit.scaleDown, child: Text(cancel)),
            ),
          ),
          if (showDraft) ...<Widget>[
            const SizedBox(width: Tokens.s8),
            Expanded(
              child: OutlinedButton(
                key: const ValueKey<String>('record.action.saveDraft'),
                onPressed: active ? onSaveDraft : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: minSize,
                  padding: padding,
                  shape: shape,
                ),
                child: FittedBox(fit: BoxFit.scaleDown, child: Text(draft)),
              ),
            ),
          ],
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: FilledButton(
              key: const ValueKey<String>('record.action.save'),
              onPressed: active ? onSave : null,
              style: FilledButton.styleFrom(
                minimumSize: minSize,
                padding: padding,
                shape: shape,
              ),
              child: FittedBox(fit: BoxFit.scaleDown, child: Text(save)),
            ),
          ),
        ],
      ),
    );
  }
}
