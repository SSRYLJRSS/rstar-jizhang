// 账单图片查看器（只读）：大图左右滑动、底部缩略条点选、分享当前图。
//
// 视图只消费相对键；写回通道由 `PhotoViewerDataSource` 承担，避免在视图层
// 拼装账务字段。路径在 `photoPathRevision` 变化时重建，恢复换代的已打开
// 查看器无需重开也能换到新代路径。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../platform/channel.dart';

/// 分享单文件；返回 false 表示未成功（测试可注入）。
typedef SharePhotoFile = Future<bool> Function(String path, String mime);

/// 图片查看页。
class PhotoViewerPage extends StatefulWidget {
  /// 创建查看页；[photos] 为空时显示空态。
  const PhotoViewerPage({
    super.key,
    required this.bookId,
    required this.photos,
    this.initialIndex = 0,
    this.shareFile,
  });

  /// 行所属账本 id（后续增删选图按它建目录；只读版不写账本）。
  final int bookId;

  /// 相对键列表（顺序即展示顺序）。
  final List<String> photos;

  /// 初始大图下标；越界会被夹取。
  final int initialIndex;

  /// 分享实现（null = 平台通道）。
  final SharePhotoFile? shareFile;

  @override
  State<PhotoViewerPage> createState() => _PhotoViewerPageState();
}

/// 查看页状态。
class _PhotoViewerPageState extends State<PhotoViewerPage> {
  late final PageController _controller;
  late int _index;

  @override
  void initState() {
    super.initState();
    _index = _clampIndex(widget.initialIndex, widget.photos.length);
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          key: photoViewerCloseKey,
          tooltip: s.close,
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        title: Text(s.photoViewerTitle),
      ),
      body: widget.photos.isEmpty
          ? Center(
              child: Text(
                s.photoViewerEmpty,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            )
          : ValueListenableBuilder<int>(
              valueListenable: photoPathRevision,
              builder: (context, revision, child) {
                final scheme = Theme.of(context).colorScheme;
                return ColoredBox(
                  color: scheme.surface,
                  child: Column(
                    children: <Widget>[
                      Expanded(
                        child: PageView.builder(
                          controller: _controller,
                          itemCount: widget.photos.length,
                          onPageChanged: (value) =>
                              setState(() => _index = value),
                          itemBuilder: (context, index) =>
                              _viewerImage(context, index),
                        ),
                      ),
                      _thumbStrip(context),
                      _bottomBar(context),
                    ],
                  ),
                );
              },
            ),
    );
  }

  /// 大图：保持比例完整显示；缺失/损坏显示破图占位，不抛错。
  Widget _viewerImage(BuildContext context, int index) {
    final scheme = Theme.of(context).colorScheme;
    final path = photoAbsolutePathSync(widget.photos[index]);
    if (path == null) {
      return Center(
        child: Icon(
          Icons.image_outlined,
          size: Tokens.iconXl,
          color: scheme.onSurfaceVariant,
        ),
      );
    }
    return Image.file(
      File(path),
      key: photoViewerImageKey(index),
      fit: BoxFit.contain,
      cacheWidth: _viewerDecodeWidthOf(context),
      gaplessPlayback: true,
      errorBuilder: (context, error, stack) => Center(
        child: Icon(
          Icons.broken_image_outlined,
          size: Tokens.iconXl,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  /// 大图解码宽度：按屏宽物理像素取整，避免原图直接进缓存。
  int _viewerDecodeWidthOf(BuildContext context) {
    final media = MediaQuery.of(context);
    final width = (media.size.width * media.devicePixelRatio).round();
    return width <= 0 ? 1 : width;
  }

  /// 底部缩略条：点选切换大图。
  Widget _thumbStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: Tokens.s64,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        itemCount: widget.photos.length,
        separatorBuilder: (context, index) => const SizedBox(width: Tokens.s8),
        itemBuilder: (context, index) {
          final selected = index == _index;
          final path = photoAbsolutePathSync(widget.photos[index]);
          final size = Tokens.s48;
          Widget tile;
          if (path == null) {
            tile = ColoredBox(
              color: scheme.surfaceContainerHighest,
              child: Icon(
                Icons.image_outlined,
                size: Tokens.iconMd,
                color: scheme.onSurfaceVariant,
              ),
            );
          } else {
            tile = Image.file(
              File(path),
              width: size,
              height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                  .round()
                  .clamp(1, 144),
              gaplessPlayback: true,
              errorBuilder: (context, error, stack) => ColoredBox(
                color: scheme.surfaceContainerHighest,
                child: Icon(
                  Icons.broken_image_outlined,
                  size: Tokens.iconMd,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            );
          }
          return GestureDetector(
            key: photoViewerThumbKey(index),
            behavior: HitTestBehavior.opaque,
            onTap: () {
              if (!_controller.hasClients) return;
              _controller.animateToPage(
                index,
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
              );
            },
            child: Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                borderRadius: Tokens.br8,
                border: Border.all(
                  color: selected ? scheme.primary : scheme.outlineVariant,
                  width: selected ? Tokens.borderWidth * 2 : Tokens.borderWidth,
                ),
              ),
              child: ClipRRect(borderRadius: Tokens.br8, child: tile),
            ),
          );
        },
      ),
    );
  }

  /// 底栏：计数与分享分居两端，中间留白容纳与分享同排的其他操作控件。
  Widget _bottomBar(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Tokens.s16,
          vertical: Tokens.s8,
        ),
        child: Row(
          children: <Widget>[
            Text(
              '${_index + 1} / ${widget.photos.length}',
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            IconButton(
              key: photoViewerShareKey,
              tooltip: s.sharePhoto,
              icon: const Icon(Icons.share_outlined),
              onPressed: _shareCurrent,
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _shareCurrent() async {
    final s = stringsOf(context);
    final path = photoAbsolutePathSync(widget.photos[_index]);
    var ok = false;
    try {
      if (path != null && await File(path).exists()) {
        final mime = _mimeOf(path);
        ok = await (widget.shareFile ?? _platformShare)(path, mime);
      }
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(s.msgShareFailed)));
    }
  }

  static int _clampIndex(int index, int length) {
    if (length <= 0) return 0;
    return index.clamp(0, length - 1);
  }

  static Future<bool> _platformShare(String path, String mime) =>
      PlatformChannel.shareFile(path, mime: mime);

  /// 按扩展名推断分享 MIME（与记一笔页口径一致）。
  static String _mimeOf(String path) {
    final dot = path.lastIndexOf('.');
    final ext = dot >= 0 ? path.substring(dot + 1).toLowerCase() : '';
    return switch (ext) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      _ => 'image/*',
    };
  }
}

/// 查看页测试用键：关闭按钮。
Key photoViewerCloseKey = const ValueKey<String>('photo-viewer-close');

/// 查看页测试用键：分享按钮。
Key photoViewerShareKey = const ValueKey<String>('photo-viewer-share');

/// 查看页测试用键：第 [index] 张大图。
Key photoViewerImageKey(int index) =>
    ValueKey<String>('photo-viewer-image-$index');

/// 查看页测试用键：第 [index] 张底部缩略图。
Key photoViewerThumbKey(int index) =>
    ValueKey<String>('photo-viewer-thumb-$index');
