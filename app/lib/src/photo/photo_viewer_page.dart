// 账单图片查看器：大图滑动、缩略条点选/长按排序、添加与移除、分享。
//
// 视图只消费相对键；写回统一走 `PhotoViewerDataSource`（只传明细 id 与
// `photosJson`），不在视图层拼装账务字段。组合账单的显示与写入都先归一到
// 组根。写回前用 round-trip 守卫拦住解析不一致的历史数据，避免把丢条目
// 的结果落库。路径在 `photoPathRevision` 变化时重建，恢复换代后已打开的
// 查看器无需重开也能换到新代路径。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../photo_store.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import '../record/pickers/photo_source_sheet.dart';
import 'photo_target.dart';
import 'photo_viewer_data_source.dart';

/// 分享单文件；返回 false 表示未成功（测试可注入）。
typedef SharePhotoFile = Future<bool> Function(String path, String mime);

/// 选一张照片并落盘，返回数据库相对键（null = 取消）。
typedef PickPhoto = Future<String?> Function({
  required int bookId,
  required bool camera,
});

/// 图片查看页。
class PhotoViewerPage extends StatefulWidget {
  /// 创建查看页；[photos] 为首帧相对键，加载后以库内组根数据为准。
  const PhotoViewerPage({
    super.key,
    required this.detailId,
    required this.bookId,
    required this.photos,
    this.initialIndex = 0,
    this.shareFile,
    this.dataSource,
    this.pickPhoto,
  });

  /// 被点开的明细 id（组合分片也可；加载后归一到组根）。
  final int detailId;

  /// 行所属账本 id（增图时按它建 `book_<id>/` 目录）。
  final int bookId;

  /// 首帧相对键列表（顺序即展示顺序）。
  final List<String> photos;

  /// 初始大图下标；越界会被夹取。
  final int initialIndex;

  /// 分享实现（null = 平台通道）。
  final SharePhotoFile? shareFile;

  /// 数据源（null = bridge 实现）。
  final PhotoViewerDataSource? dataSource;

  /// 选图实现（null = `pickAndStorePhoto`）。
  final PickPhoto? pickPhoto;

  @override
  State<PhotoViewerPage> createState() => _PhotoViewerPageState();
}

/// 查看页状态。
class _PhotoViewerPageState extends State<PhotoViewerPage> {
  late PageController _controller;
  late final PhotoViewerDataSource _source;
  late List<String> _photos;
  late int _index;

  DetailDto? _detail;
  int? _targetId;
  bool _writable = false;
  bool _saving = false;

  /// 当前大图是否处于放大态（>1.0x）；放大时锁住 PageView 防止误翻页。
  bool _zoomed = false;

  /// 大图内容代次：列表/下标/图源换代时递增，强制重建子查看器并释放旧变换矩阵。
  int _zoomEpoch = 0;

  @override
  void initState() {
    super.initState();
    _source = widget.dataSource ?? BridgePhotoViewerDataSource();
    _photos = List<String>.of(widget.photos);
    _index = _clampIndex(widget.initialIndex, _photos.length);
    _controller = PageController(initialPage: _index);
    photoPathRevision.addListener(_onPhotoPathRevisionChanged);
    _load();
  }

  @override
  void dispose() {
    photoPathRevision.removeListener(_onPhotoPathRevisionChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onPhotoPathRevisionChanged() {
    if (!mounted) return;
    setState(() {
      _zoomed = false;
      _zoomEpoch++;
    });
  }

  /// 读最新明细并按组根刷新：组合账单的图片只挂在首片。
  ///
  /// 加载失败保持只读，仍可查看首帧图片与分享，但不提供增删排序。
  Future<void> _load() async {
    try {
      final tapped = await _source.loadDetail(widget.detailId);
      final rootId = photoTargetOf(tapped);
      final root = rootId == tapped.id.toInt()
          ? tapped
          : await _source.loadDetail(rootId);
      if (!mounted) return;
      final parsed = parsePhotoPaths(root.imgJson);
      final consistent = isPhotoRoundTripConsistent(root);
      final nextIndex = _clampIndex(_index, parsed.length);
      final contentChanged =
          _zoomed ||
          nextIndex != _index ||
          parsed.length != _photos.length ||
          <int>[
            for (var i = 0; i < parsed.length; i++)
              if (parsed[i] != _photos[i]) i,
          ].isNotEmpty;
      setState(() {
        _detail = root;
        _targetId = photoTargetOf(root);
        _writable = consistent;
        _photos = parsed;
        _index = nextIndex;
        if (contentChanged) {
          _zoomed = false;
          _zoomEpoch++;
        }
      });
      _jumpToIndex();
      if (!consistent) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _toast(stringsOf(context).photoDataBroken);
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _detail = null;
        _targetId = null;
        _writable = false;
      });
    }
  }

  bool get _canEdit => _writable && _detail != null && !_saving;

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
        actions: <Widget>[
          IconButton(
            key: photoViewerAddKey,
            tooltip: s.photoViewerAdd,
            icon: const Icon(Icons.add_circle_outline),
            onPressed: _canEdit ? _choosePhotoSource : null,
          ),
          IconButton(
            key: photoViewerDeleteKey,
            tooltip: s.photoViewerDelete,
            icon: const Icon(Icons.delete_outline),
            onPressed: _canEdit && _photos.isNotEmpty ? _deleteCurrent : null,
          ),
          IconButton(
            key: photoViewerShareKey,
            tooltip: s.sharePhoto,
            icon: const Icon(Icons.share_outlined),
            onPressed: _photos.isEmpty ? null : _shareCurrent,
          ),
        ],
      ),
      body: _photos.isEmpty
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
                          key: ObjectKey(_controller),
                          controller: _controller,
                          // 缩放态锁 PageView：放大/平移图片时不得误翻页。
                          physics: _zoomed
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          itemCount: _photos.length,
                          onPageChanged: (value) => setState(() {
                            _index = value;
                            _zoomed = false;
                            _zoomEpoch++;
                          }),
                          itemBuilder: (context, index) =>
                              _viewerImage(context, index),
                        ),
                      ),
                      _thumbStrip(context),
                      _reorderHint(context),
                      _bottomBar(context),
                    ],
                  ),
                );
              },
            ),
    );
  }

  /// 大图：保持比例完整显示；缺失/损坏显示破图占位，不抛错。
  ///
  /// 有效图片包在 [InteractiveViewer]（1.0–4.0x）里：双指缩放/拖动平移，
  /// 双击在 1.0x 与 2.5x 间切换；缩放态通过 [_setZoomed] 锁住 PageView。
  Widget _viewerImage(BuildContext context, int index) {
    final scheme = Theme.of(context).colorScheme;
    final path = photoAbsolutePathSync(_photos[index]);
    if (path == null) {
      return Center(
        child: Icon(
          Icons.image_outlined,
          size: Tokens.iconXl,
          color: scheme.onSurfaceVariant,
        ),
      );
    }
    return _ZoomablePhoto(
      key: ValueKey<String>(
        'photo-viewer-zoom-host-$_zoomEpoch-$index-${_photos[index]}-$path',
      ),
      interactiveKey: photoViewerZoomKey(index),
      onZoomChanged: _setZoomed,
      child: Image.file(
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
      ),
    );
  }

  void _setZoomed(bool zoomed) {
    if (!mounted || _zoomed == zoomed) return;
    setState(() => _zoomed = zoomed);
  }

  /// 大图解码宽度：按屏宽物理像素取整，避免原图直接进缓存。
  int _viewerDecodeWidthOf(BuildContext context) {
    final media = MediaQuery.of(context);
    final width = (media.size.width * media.devicePixelRatio).round();
    return width <= 0 ? 1 : width;
  }

  /// 底部缩略条：点选切换大图；可写时长按拖动排序，松手立即写回。
  ///
  /// 重复相对路径是历史数据的一部分，key 带上位置避免重复 key 断言。
  Widget _thumbStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: Tokens.s64,
      child: ReorderableListView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
        buildDefaultDragHandles: _canEdit,
        onReorderItem: _canEdit ? _onReorder : (oldIndex, newIndex) {},
        itemCount: _photos.length,
        itemBuilder: (context, index) {
          final selected = index == _index;
          final path = photoAbsolutePathSync(_photos[index]);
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
          return Padding(
            key: ValueKey<String>('$index:${_photos[index]}'),
            padding: const EdgeInsets.only(right: Tokens.s8),
            child: Center(
              child: GestureDetector(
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
                      width: selected
                          ? Tokens.borderWidth * 2
                          : Tokens.borderWidth,
                    ),
                  ),
                  child: ClipRRect(borderRadius: Tokens.br8, child: tile),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 一行轻提示；只读态不提示排序，避免暗示可用。
  Widget _reorderHint(BuildContext context) {
    if (!_canEdit || _photos.length < 2) return const SizedBox.shrink();
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s16, 0, Tokens.s16, Tokens.s4),
      child: Text(
        s.photoViewerReorderHint,
        style: TextStyle(
          fontSize: Tokens.fontLabel,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }

  /// 底栏：当前序号 / 总数。
  Widget _bottomBar(BuildContext context) {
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
              '${_index + 1} / ${_photos.length}',
              style: TextStyle(
                fontSize: Tokens.fontLabel,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _shareCurrent() async {
    final s = stringsOf(context);
    final path = photoAbsolutePathSync(_photos[_index]);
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
      _toast(s.msgShareFailed);
    }
  }

  /// 添加：复用记一笔页的来源弹层；选中后追加到末尾并写回。
  Future<void> _choosePhotoSource() async {
    if (!_canEdit) return;
    final camera = await showPhotoSourceSheet(context);
    if (camera == null || !mounted) return;
    try {
      final picked = await (widget.pickPhoto ?? pickAndStorePhoto)(
        bookId: widget.bookId,
        camera: camera,
      );
      if (picked == null || !mounted) return;
      final next = List<String>.of(_photos)..add(picked);
      final target = next.length - 1;
      if (await _commit(next, nextIndex: target) && mounted) {
        _replacePageController();
      }
    } catch (e) {
      if (!mounted) return;
      _toast(
        userError(
          e,
          stringsOf(context),
          fallback: stringsOf(context).msgSaveFailed,
        ),
      );
    }
  }

  /// 移除当前图：二次确认，仅解除账单引用，不删手机文件。
  Future<void> _deleteCurrent() async {
    if (!_canEdit || _photos.isEmpty) return;
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.photoViewerDeleteTitle),
        content: Text(s.photoViewerDeleteBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final next = List<String>.of(_photos)..removeAt(_index);
    await _commit(next, nextIndex: _clampIndex(_index, next.length));
  }

  /// 长按拖动松手：本地先重排，写回失败回滚。
  ///
  /// `onReorderItem` 的 `newIndex` 已按移除后的列表修正；`applyPhotoReorder`
  /// 用的是移除前的插入位语义，这里换算回去，避免重复减一。
  void _onReorder(int oldIndex, int newIndex) {
    if (!_canEdit || _photos.length < 2) return;
    final previousIndex = _index;
    final rawIndex = oldIndex < newIndex ? newIndex + 1 : newIndex;
    final next = applyPhotoReorder(_photos, oldIndex, rawIndex);
    final movedIndex = _indexAfterMove(oldIndex, newIndex, previousIndex);
    _commit(next, nextIndex: movedIndex).then((ok) {
      if (ok && mounted) _jumpToIndex();
    });
  }

  /// 写回：只把 `(detailId, photosJson)` 交给数据源。
  ///
  /// 守卫不通过（历史数据解析条数不一致）时不改本地、不写库。返回 0 视为
  /// 账单已删除/不可写，回滚并退出；异常回滚本地顺序并提示。
  Future<bool> _commit(List<String> next, {required int nextIndex}) async {
    final detail = _detail;
    final targetId = _targetId;
    if (!_writable || detail == null || targetId == null || _saving) {
      return false;
    }
    final s = stringsOf(context);
    if (!isPhotoRoundTripConsistent(detail)) {
      _toast(s.photoDataBroken);
      return false;
    }
    final previous = List<String>.of(_photos);
    final previousIndex = _index;
    setState(() {
      _photos = List<String>.of(next);
      _index = _clampIndex(nextIndex, next.length);
      _zoomed = false;
      _zoomEpoch++;
      // 写回期间禁用顶栏与拖动；结束时必须再重建一次，否则按钮会一直灰着。
      _saving = true;
    });
    try {
      final affected = await _source.savePhotos(
        detailId: targetId,
        photosJson: encodePhotoPaths(next),
      );
      if (!mounted) return false;
      if (affected == 0) {
        _restore(previous, previousIndex);
        _toast(s.msgPhotoUnavailable);
        Navigator.of(context).maybePop();
        return false;
      }
      return true;
    } catch (e) {
      if (mounted) {
        _restore(previous, previousIndex);
        _toast(userError(e, s, fallback: s.msgSaveFailed));
      }
      return false;
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      } else {
        _saving = false;
      }
    }
  }

  void _restore(List<String> photos, int index) {
    setState(() {
      _photos = List<String>.of(photos);
      _index = _clampIndex(index, photos.length);
      _zoomed = false;
      _zoomEpoch++;
    });
    _jumpToIndex();
  }

  void _jumpToIndex() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      if (_controller.page?.round() != _index) {
        _controller.jumpToPage(_index);
      }
    });
  }

  /// 追加后换一个新控制器，让 PageView 直接以目标页为初始位置。
  ///
  /// 列表变长时旧滚动位置的高度不会随 itemCount 立即扩大，`jumpToPage`
  /// 会被旧范围夹住；换控制器可绕开这段过期布局。旧控制器等新树挂载后
  /// 再释放。
  void _replacePageController() {
    final old = _controller;
    final next = PageController(
      initialPage: _clampIndex(_index, _photos.length),
    );
    setState(() {
      _controller = next;
      _zoomed = false;
      _zoomEpoch++;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 重排后当前大图跟着原位移动；[newIndex] 为移除后的最终下标。
  static int _indexAfterMove(int oldIndex, int newIndex, int current) {
    if (current == oldIndex) return newIndex;
    if (oldIndex < current && newIndex >= current) return current - 1;
    if (oldIndex > current && newIndex <= current) return current + 1;
    return current;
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

/// 查看页测试用键：第 [index] 张大图的缩放容器。
Key photoViewerZoomKey(int index) =>
    ValueKey<String>('photo-viewer-zoom-$index');

/// 单张大图：InteractiveViewer（1.0–4.0x）+ 双击 1.0x/2.5x 切换。
class _ZoomablePhoto extends StatefulWidget {
  const _ZoomablePhoto({
    super.key,
    required this.interactiveKey,
    required this.child,
    required this.onZoomChanged,
  });

  /// InteractiveViewer 测试键。
  final Key interactiveKey;

  /// 图片内容。
  final Widget child;

  /// 缩放态变化回调（true = 放大中）。
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_ZoomablePhoto> createState() => _ZoomablePhotoState();
}

class _ZoomablePhotoState extends State<_ZoomablePhoto> {
  static const double _doubleTapScale = 2.5;

  final TransformationController _controller = TransformationController();
  TapDownDetails? _doubleTapDetails;
  bool _zoomed = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDoubleTapDown(TapDownDetails details) {
    _doubleTapDetails = details;
  }

  void _toggleDoubleTap() {
    final current = _controller.value.getMaxScaleOnAxis();
    if (current > 1.01) {
      _controller.value = Matrix4.identity();
    } else {
      final position = _doubleTapDetails?.localPosition ?? Offset.zero;
      _controller.value = Matrix4.identity()
        ..translateByDouble(position.dx, position.dy, 0, 1)
        ..scaleByDouble(_doubleTapScale, _doubleTapScale, 1, 1)
        ..translateByDouble(-position.dx, -position.dy, 0, 1);
    }
    _syncZoom();
  }

  void _syncZoom() {
    final zoomed = _controller.value.getMaxScaleOnAxis() > 1.01;
    if (zoomed == _zoomed) return;
    setState(() => _zoomed = zoomed);
    widget.onZoomChanged(zoomed);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onDoubleTapDown: _onDoubleTapDown,
      onDoubleTap: _toggleDoubleTap,
      child: InteractiveViewer(
        key: widget.interactiveKey,
        transformationController: _controller,
        minScale: 1.0,
        maxScale: 4.0,
        panEnabled: true,
        scaleEnabled: true,
        onInteractionUpdate: (_) => _syncZoom(),
        onInteractionEnd: (_) => _syncZoom(),
        child: widget.child,
      ),
    );
  }
}

/// 查看页测试用键：关闭按钮。
Key photoViewerCloseKey = const ValueKey<String>('photo-viewer-close');

/// 查看页测试用键：添加按钮。
Key photoViewerAddKey = const ValueKey<String>('photo-viewer-add');

/// 查看页测试用键：移除按钮。
Key photoViewerDeleteKey = const ValueKey<String>('photo-viewer-delete');

/// 查看页测试用键：分享按钮。
Key photoViewerShareKey = const ValueKey<String>('photo-viewer-share');

/// 查看页测试用键：第 [index] 张大图。
Key photoViewerImageKey(int index) =>
    ValueKey<String>('photo-viewer-image-$index');

/// 查看页测试用键：第 [index] 张底部缩略图。
Key photoViewerThumbKey(int index) =>
    ValueKey<String>('photo-viewer-thumb-$index');
