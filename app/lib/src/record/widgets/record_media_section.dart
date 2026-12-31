// 共享照片条/缩略图：只负责展示与删除/预览回调，不处理地址与文件存储。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../design/tokens.dart';
import '../../l10n.dart';

/// 同步解析照片相对路径 → 本地绝对路径（返回 null 表示缓存未命中）。
typedef RecordPhotoSyncPath = String? Function(String relative);

/// 异步解析照片相对路径 → 本地绝对路径。
typedef RecordPhotoAsyncPath = Future<String> Function(String relative);

/// 照片条：缩略图横向滚动 + 删除按钮（48dp 热区与语义）；可选添加入口。
class RecordMediaSection extends StatelessWidget {
  /// 创建照片条。
  const RecordMediaSection({
    super.key,
    required this.photos,
    required this.onDelete,
    required this.syncPathOf,
    required this.resolvePath,
    this.onPreview,
    this.onLongPress,
    this.onAddPhoto,
    this.addLabel,
    this.addFocusNode,
    this.deleteLabel,
    this.missingLabel,
    this.height = 84,
    this.thumbSize = 72,
  });

  /// 照片相对路径列表（顺序即保存顺序）。
  final List<String> photos;

  /// 删除第 index 张回调。
  final ValueChanged<int> onDelete;

  /// 同步路径解析（优先，避免缩略图闪烁）。
  final RecordPhotoSyncPath syncPathOf;

  /// 异步路径解析。
  final RecordPhotoAsyncPath resolvePath;

  /// 点击缩略图预览回调（relative, absolutePath, index）。
  final void Function(String relative, String file, int index)? onPreview;

  /// 长按缩略图操作回调。
  final ValueChanged<int>? onLongPress;

  /// 添加入口回调（非 null 时渲染 48dp+ 添加入口）。
  final VoidCallback? onAddPhoto;

  /// 添加按钮无障碍文案（缺省 l10n `addPhoto`）。
  final String? addLabel;

  /// 添加按钮焦点节点（弹层关闭后把焦点还回此处）。
  final FocusNode? addFocusNode;

  /// 删除按钮无障碍文案（缺省 l10n `delete`）。
  final String? deleteLabel;

  /// 图片缺失占位提示（缺省 l10n `photoMissingPlaceholder`）。
  final String? missingLabel;

  /// 照片条高度。
  final double height;

  /// 缩略图边长。
  final double thumbSize;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final add = addLabel ?? s.addPhoto;
    final del = deleteLabel ?? s.delete;
    final missing = missingLabel ?? s.photoMissingPlaceholder;
    if (photos.isEmpty && onAddPhoto == null) return const SizedBox.shrink();
    final addButton = onAddPhoto == null
        ? null
        : _AddPhotoButton(
            label: add,
            focusNode: addFocusNode,
            onTap: onAddPhoto!,
          );
    return SizedBox(
      height: height,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        scrollDirection: Axis.horizontal,
        itemCount: photos.length + (addButton == null ? 0 : 1),
        separatorBuilder: (_, _) => const SizedBox(width: Tokens.s8),
        itemBuilder: (context, rawIndex) {
          var index = rawIndex;
          if (addButton != null) {
            if (index == 0) return addButton;
            index -= 1;
          }
          final path = photos[index];
          final syncPath = syncPathOf(path);
          if (syncPath != null) {
            return _buildThumb(
              context: context,
              scheme: Theme.of(context).colorScheme,
              relative: path,
              file: syncPath,
              index: index,
              deleteLabel: del,
              missingLabel: missing,
            );
          }
          return FutureBuilder<String>(
            future: resolvePath(path),
            builder: (context, snapshot) => _buildThumb(
              context: context,
              scheme: Theme.of(context).colorScheme,
              relative: path,
              file: snapshot.data,
              index: index,
              deleteLabel: del,
              missingLabel: missing,
            ),
          );
        },
      ),
    );
  }

  Widget _buildThumb({
    required BuildContext context,
    required ColorScheme scheme,
    required String relative,
    required String? file,
    required int index,
    required String deleteLabel,
    required String missingLabel,
  }) {
    Widget placeholder() => Container(
      width: thumbSize,
      height: thumbSize,
      color: scheme.surfaceContainerHigh,
      alignment: Alignment.center,
      child: Tooltip(
        message: missingLabel,
        child: const Icon(Icons.broken_image_outlined),
      ),
    );
    void deletePhoto() => onDelete(index);
    return Stack(
      children: <Widget>[
        GestureDetector(
          onTap: file == null
              ? null
              : () => onPreview?.call(relative, file, index),
          onLongPress: onLongPress == null ? null : () => onLongPress!(index),
          child: ClipRRect(
            borderRadius: Tokens.br8,
            child: file == null
                ? placeholder()
                : Image.file(
                    File(file),
                    width: thumbSize,
                    height: thumbSize,
                    fit: BoxFit.cover,
                    cacheWidth:
                        (thumbSize * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(1, 288),
                    errorBuilder: (_, _, _) => placeholder(),
                  ),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: Semantics(
            button: true,
            label: deleteLabel,
            onTap: deletePhoto,
            excludeSemantics: true,
            child: Tooltip(
              message: deleteLabel,
              child: SizedBox(
                width: Tokens.touchTarget,
                height: Tokens.touchTarget,
                child: InkWell(
                  borderRadius: Tokens.brFull,
                  onTap: deletePhoto,
                  child: Align(
                    alignment: Alignment.topRight,
                    child: Container(
                      decoration: BoxDecoration(
                        color: scheme.scrim.withValues(alpha: 0.6),
                        shape: BoxShape.circle,
                      ),
                      padding: const EdgeInsets.all(2),
                      child: const Icon(
                        Icons.close,
                        size: 14,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 添加照片按钮：48dp+ 热区与明确语义。
class _AddPhotoButton extends StatelessWidget {
  const _AddPhotoButton({
    required this.label,
    required this.onTap,
    this.focusNode,
  });

  final String label;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: label,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            focusNode: focusNode,
            borderRadius: Tokens.br8,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: Tokens.touchTarget,
                minHeight: Tokens.touchTarget,
              ),
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: Tokens.br8,
                ),
                child: Icon(
                  Icons.add_a_photo_outlined,
                  size: Tokens.iconLg,
                  color: scheme.primary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
