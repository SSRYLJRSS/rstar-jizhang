// 明细行下方外显的图片缩略条。
//
// 只读展示前两张相对键；超过两张时在第二张上叠 `+N`。绝对路径在组件内部
// 用同步缓存解析，并监听 `photoPathRevision`，恢复/换代后已挂载的列表无需
// 页面 reload 也能换到新代路径。
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../l10n.dart';
import '../photo_store.dart';

/// 一行图片缩略条（最多两张 + `+N`）。
class PhotoThumbStrip extends StatelessWidget {
  /// 创建缩略条；[photos] 为空时不占任何空间。
  const PhotoThumbStrip({
    super.key,
    required this.photos,
    this.totalCount,
    this.compact = false,
    this.onPhotoTap,
  });

  /// 相对键列表（`book_<id>/<name>`）；取前两项显示。
  final List<String> photos;

  /// 图片总数（DTO 的 `photoCount`）；null 时按 [photos] 长度。
  final int? totalCount;

  /// 紧凑样式（48dp；否则 64dp）。
  final bool compact;

  /// 点按某张缩略图回调，参数为该图在 [photos] 中的下标。
  final ValueChanged<int>? onPhotoTap;

  static const double _cardSize = 64;
  static const double _compactSize = 48;

  // 解码宽度上限：逻辑尺寸 × 常见最大 DPR 3；缩略图无需按原图分辨率解码。
  static const int _cardDecodeCap = 192;
  static const int _compactDecodeCap = 144;

  @override
  Widget build(BuildContext context) {
    if (photos.isEmpty) return const SizedBox.shrink();
    final size = compact ? _compactSize : _cardSize;
    final total = math.max(totalCount ?? photos.length, photos.length);
    final shown = photos.take(2).toList(growable: false);
    return ValueListenableBuilder<int>(
      valueListenable: photoPathRevision,
      builder: (context, revision, child) {
        final tiles = <Widget>[];
        for (var i = 0; i < shown.length; i++) {
          if (i > 0) tiles.add(const SizedBox(width: Tokens.s8));
          tiles.add(
            _Thumb(
              key: photoThumbKey(i),
              relative: shown[i],
              index: i,
              total: total,
              size: size,
              decodeWidth: _decodeWidthOf(context, compact: compact),
              overlaysRemaining: i == 1 && total > 2 ? total - 2 : 0,
              onPhotoTap: onPhotoTap,
            ),
          );
        }
        return Row(mainAxisSize: MainAxisSize.min, children: tiles);
      },
    );
  }

  int _decodeWidthOf(BuildContext context, {required bool compact}) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final logical = compact ? _compactSize : _cardSize;
    final cap = compact ? _compactDecodeCap : _cardDecodeCap;
    return (logical * ratio).round().clamp(1, cap);
  }
}

/// 缩略图测试用键。
Key photoThumbKey(int index) => ValueKey<String>('photo-thumb-$index');

/// 测试用：替换真实文件图片源，避免依赖真实文件 IO 的错误回调时序。
///
/// 默认 null = 按绝对路径读文件；用例可注入一个同步失败的 provider，
/// 让 `errorBuilder` 在确定的帧内触发。
@visibleForTesting
ImageProvider Function(String absolutePath)? photoThumbImageProviderForTest;

/// 单张缩略图：未预热走中性占位，文件缺失走破图，不用破图标闪屏。
class _Thumb extends StatelessWidget {
  const _Thumb({
    super.key,
    required this.relative,
    required this.index,
    required this.total,
    required this.size,
    required this.decodeWidth,
    required this.overlaysRemaining,
    required this.onPhotoTap,
  });

  final String relative;
  final int index;
  final int total;
  final double size;
  final int decodeWidth;
  final int overlaysRemaining;
  final ValueChanged<int>? onPhotoTap;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final path = photoAbsolutePathSync(relative);
    final iconSize = size * 0.36;

    Widget tile;
    if (path == null) {
      tile = ColoredBox(
        color: scheme.surfaceContainerHighest,
        child: Icon(
          Icons.image_outlined,
          size: iconSize,
          color: scheme.onSurfaceVariant,
        ),
      );
    } else {
      Widget broken(BuildContext context, Object error, StackTrace? stack) =>
          ColoredBox(
            color: scheme.surfaceContainerHighest,
            child: Icon(
              Icons.broken_image_outlined,
              size: iconSize,
              color: scheme.onSurfaceVariant,
            ),
          );
      final testProvider = photoThumbImageProviderForTest;
      tile = testProvider != null
          ? Image(
              image: testProvider(path),
              width: size,
              height: size,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: broken,
            )
          : Image.file(
              File(path),
              width: size,
              height: size,
              fit: BoxFit.cover,
              cacheWidth: decodeWidth,
              gaplessPlayback: true,
              errorBuilder: broken,
            );
    }

    if (overlaysRemaining > 0) {
      tile = Stack(
        fit: StackFit.expand,
        children: <Widget>[
          tile,
          ColoredBox(
            color: Tokens.scrim,
            child: Center(
              child: Text(
                '+$overlaysRemaining',
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  fontWeight: FontWeight.w600,
                  color: scheme.onPrimary,
                ),
              ),
            ),
          ),
        ],
      );
    }

    return Semantics(
      label: s.photoPosition(index + 1, total),
      button: onPhotoTap != null,
      image: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPhotoTap == null ? null : () => onPhotoTap!(index),
        child: ClipRRect(
          borderRadius: Tokens.br8,
          child: SizedBox(width: size, height: size, child: tile),
        ),
      ),
    );
  }
}
