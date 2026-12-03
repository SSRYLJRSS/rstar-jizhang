// 账单照片存储（v6）：把相册/相机选中的图片复制到应用私有目录。
//
// 数据库 `details.img_json` 只存**相对路径**（`rstar-photos/book_<id>/<name>`），
// 避免应用重装/恢复备份后绝对路径失效；备份包已按 `rstar-photos/` 根目录打包。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

/// 照片根目录名（与 Rust 备份/恢复的 photo_root 一致）。
const String photoRootName = 'rstar-photos';

/// 选择并复制一张照片，返回数据库相对路径（取消/失败返回 null）。
///
/// [camera] 为 true 时调相机，否则相册。文件按账本分目录，使用时间戳命名，
/// 不覆盖已有文件；复制失败时清理临时源文件（仅当它在本应用缓存内）。
Future<String?> pickAndStorePhoto({
  required int bookId,
  required bool camera,
}) async {
  final picker = ImagePicker();
  final picked = await picker.pickImage(
    source: camera ? ImageSource.camera : ImageSource.gallery,
    imageQuality: 85,
    maxWidth: 2048,
  );
  if (picked == null) return null;
  final dir = await getApplicationDocumentsDirectory();
  final targetDir = Directory('${dir.path}/$photoRootName/book_$bookId');
  await targetDir.create(recursive: true);
  final ext = _extensionOf(picked.path);
  final name = '${DateTime.now().microsecondsSinceEpoch}$ext';
  final target = File('${targetDir.path}/$name');
  await File(picked.path).copy(target.path);
  return '$photoRootName/book_$bookId/$name';
}

/// 相对路径 → 设备绝对路径（显示用）。
Future<String> absolutePhotoPath(String relative) async {
  if (relative.startsWith('/')) return relative;
  final dir = await getApplicationDocumentsDirectory();
  return '${dir.path}/$relative';
}

/// 计算居中裁剪矩形（纯函数；`aspect` = 宽/高，非法值按 1:1）。
ui.Rect centerCropRect(int width, int height, double aspect) {
  final safeAspect = (aspect.isFinite && aspect > 0) ? aspect : 1.0;
  final imageAspect = width / height;
  if (imageAspect > safeAspect) {
    final cropWidth = (height * safeAspect)
        .clamp(1.0, width.toDouble())
        .toDouble();
    final left = (width - cropWidth) / 2;
    return ui.Rect.fromLTWH(left, 0, cropWidth, height.toDouble());
  }
  final cropHeight = (width / safeAspect)
      .clamp(1.0, height.toDouble())
      .toDouble();
  final top = (height - cropHeight) / 2;
  return ui.Rect.fromLTWH(0, top, width.toDouble(), cropHeight);
}

/// 按宽高比居中裁剪已存储照片，生成新的 PNG 相对路径。
///
/// 原图保留（可能被其他账单复用），失败返回 null；返回路径可直接写回
/// `img_json`，与备份包相对路径口径一致。
Future<String?> cropStoredPhoto(String relative, double aspect) async {
  try {
    final absolute = await absolutePhotoPath(relative);
    final bytes = await File(absolute).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final image = frame.image;
    final src = centerCropRect(image.width, image.height, aspect);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      image,
      src,
      ui.Rect.fromLTWH(0, 0, src.width, src.height),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    final out = await recorder.endRecording().toImage(
      src.width.round(),
      src.height.round(),
    );
    final data = await out.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final png = data?.buffer.asUint8List();
    out.dispose();
    if (png == null) return null;
    final slash = relative.lastIndexOf('/');
    final dir = slash > 0 ? relative.substring(0, slash) : photoRootName;
    final absoluteDir = await absolutePhotoPath(dir);
    await Directory(absoluteDir).create(recursive: true);
    final name = '${DateTime.now().microsecondsSinceEpoch}_crop.png';
    await File('$absoluteDir/$name').writeAsBytes(png, flush: true);
    return '$dir/$name';
  } catch (_) {
    return null;
  }
}

/// 解析 `img_json`（`{"s":["path", ...]}`）为路径列表；非法/空 → 空列表。
List<String> parsePhotoPaths(String imgJson) {
  if (imgJson.trim().isEmpty) return const <String>[];
  final match = RegExp(r'"s"\s*:\s*\[([^\]]*)\]').firstMatch(imgJson);
  if (match == null) return const <String>[];
  return <String>[
    for (final m in RegExp(r'"((?:[^"\\]|\\.)*)"').allMatches(match.group(1)!))
      m.group(1)!.replaceAll(r'\"', '"').replaceAll(r'\\', '\\'),
  ];
}

/// 序列化为数据库 `img_json`；空列表返回空串（保存时清空图片）。
String encodePhotoPaths(List<String> paths) {
  if (paths.isEmpty) return '';
  final escaped = paths
      .map((p) => p.replaceAll(r'\', r'\\').replaceAll('"', r'\"'))
      .map((p) => '"$p"')
      .join(',');
  return '{"s":[$escaped]}';
}

String _extensionOf(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return '.jpg';
  final ext = path.substring(dot).toLowerCase();
  return ext.length <= 5 ? ext : '.jpg';
}
