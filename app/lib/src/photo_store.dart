// 账单照片存储（v6）：把相册/相机选中的图片复制到应用私有目录。
//
// 目录口径（ADR-0050）：`<app support>/rstar-photos/<CURRENT>/photos/book_<id>/<name>`。
// 数据库 `details.img_json` 只存**相对键**（`book_<id>/<name>`），代目录由
// `CURRENT` 决定；备份/恢复整代切换时相对键不变。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

/// 照片根目录名（与 Rust 备份/恢复的 photo_root 一致）。
const String photoRootName = 'rstar-photos';

final RegExp _photoPathsStartPattern = RegExp(r'"s"\s*:\s*\[');

bool _migratedLegacy = false;

/// 当前代绝对目录与代名；null = 尚未预热或没有可用的 `CURRENT`。
///
/// 这里缓存 `CURRENT` 的结果，避免每张缩略图都走一次平台目录调用；刷新点
/// 统一在打开账本（`ensureDb`）、`.rstar` 恢复成功与新建照片代处。
String? _generationDir;
String? _generationName;

/// 照片代版本：代目录变化时 +1。供缩略图/查看器监听后重建绝对路径，
/// 不依赖页面 reload（恢复后常驻页不会重载）。
final ValueNotifier<int> photoPathRevision = ValueNotifier<int>(0);

/// 读取 [supportDir]/rstar-photos/CURRENT 并刷新缓存（不创建任何目录）。
///
/// 无 CURRENT 或内容非法时缓存置空；读写异常保持上一次缓存且不抛出，
/// 照片路径解析失败不应阻塞账本打开。
Future<void> refreshPhotoPathCache({required Directory supportDir}) async {
  try {
    final root = '${supportDir.path}/$photoRootName';
    final current = File('$root/CURRENT');
    if (!await current.exists()) {
      _applyGeneration(null, null);
      return;
    }
    final gen = (await current.readAsString()).trim();
    if (!_validGenerationName(gen)) {
      _applyGeneration(null, null);
      return;
    }
    _applyGeneration('$root/$gen', gen);
  } catch (_) {
    // 保持上一次缓存；下次刷新再对齐。
  }
}

/// 用平台 support 目录刷新缓存（`.rstar` 恢复成功后的显式兜底）。
Future<void> refreshPhotoPathCacheFromPlatform() async {
  try {
    final support = await getApplicationSupportDirectory();
    await refreshPhotoPathCache(supportDir: support);
  } catch (_) {
    // 平台目录不可用时保持现有缓存。
  }
}

/// 同步解析相对键为绝对路径；未预热或空键返回 null（中性占位，不显示破图）。
///
/// 绝对路径原样返回，`rstar-photos/` 前缀会被剥掉，与 [absolutePhotoPath]
/// 的兼容口径一致（历史库可能存两种形状）。
String? photoAbsolutePathSync(String relative) {
  final raw = relative.trim();
  if (raw.isEmpty) return null;
  if (raw.startsWith('/')) return raw;
  var key = raw;
  if (key.startsWith('$photoRootName/')) {
    key = key.substring(photoRootName.length + 1);
  }
  final dir = _generationDir;
  if (dir == null) return null;
  return '$dir/photos/$key';
}

/// 测试用：清空缓存与版本，避免用例之间互相影响。
@visibleForTesting
void resetPhotoPathCacheForTest() {
  _generationDir = null;
  _generationName = null;
  photoPathRevision.value = 0;
}

/// 测试用：直接指定代目录/代名，避免 widget 测试里走真实文件 IO。
@visibleForTesting
void debugSetPhotoPathCacheForTest(
  String? generationDir, {
  String? generationName,
}) {
  _applyGeneration(generationDir, generationName);
}

void _applyGeneration(String? dir, String? name) {
  final changed = name != _generationName;
  _generationDir = dir;
  _generationName = name;
  if (changed) photoPathRevision.value += 1;
}

Future<Directory> _photoRoot() async {
  final support = await getApplicationSupportDirectory();
  final root = Directory('${support.path}/$photoRootName');
  await root.create(recursive: true);
  return root;
}

/// 当前照片代目录（确保 `CURRENT` 存在；首次启动迁移旧 documents 目录）。
Future<Directory> currentPhotoGeneration() async {
  final root = await _photoRoot();
  final current = File('${root.path}/CURRENT');
  var gen = '';
  if (await current.exists()) {
    gen = (await current.readAsString()).trim();
  }
  if (gen.isEmpty || !_validGenerationName(gen)) {
    gen = 'gen-${DateTime.now().millisecondsSinceEpoch}';
    await Directory('${root.path}/$gen/photos').create(recursive: true);
    await current.writeAsString(gen, flush: true);
  }
  final dir = Directory('${root.path}/$gen');
  await Directory('${dir.path}/photos').create(recursive: true);
  // 新建/读取到代时同步缓存；代变化会 bump 版本，已挂载页面据此换路径。
  _applyGeneration(dir.path, gen);
  if (!_migratedLegacy) {
    _migratedLegacy = true;
    await _migrateLegacyPhotos(root, dir);
  }
  return dir;
}

bool _validGenerationName(String gen) =>
    RegExp(r'^gen-[A-Za-z0-9_-]{1,124}$').hasMatch(gen);

/// 旧版本照片在 `<documents>/rstar-photos/book_*`；复制进当前代（不改原图）。
Future<void> _migrateLegacyPhotos(Directory root, Directory generation) async {
  try {
    final docs = await getApplicationDocumentsDirectory();
    final legacy = Directory('${docs.path}/$photoRootName');
    if (!await legacy.exists()) return;
    await for (final e in legacy.list(followLinks: false)) {
      if (e is! Directory) continue;
      final book = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!book.startsWith('book_')) continue;
      final target = Directory('${generation.path}/photos/$book');
      await target.create(recursive: true);
      await for (final f in Directory(e.path).list(followLinks: false)) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        final dest = File('${target.path}/$name');
        if (!await dest.exists()) await f.copy(dest.path);
      }
    }
  } catch (_) {
    // 迁移失败不阻塞新照片；旧图仍可按老绝对路径尝试显示
  }
}

/// 选择并复制一张照片，返回数据库相对键（取消/失败返回 null）。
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
  final gen = await currentPhotoGeneration();
  final targetDir = Directory('${gen.path}/photos/book_$bookId');
  await targetDir.create(recursive: true);
  final ext = _extensionOf(picked.path);
  final name = '${DateTime.now().microsecondsSinceEpoch}$ext';
  final target = File('${targetDir.path}/$name');
  await File(picked.path).copy(target.path);
  return 'book_$bookId/$name';
}

/// 相对键 → 设备绝对路径（显示用）。
Future<String> absolutePhotoPath(String relative) async {
  if (relative.startsWith('/')) return relative;
  var key = relative;
  if (key.startsWith('$photoRootName/')) {
    key = key.substring(photoRootName.length + 1);
  }
  final gen = await currentPhotoGeneration();
  return '${gen.path}/photos/$key';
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
  ui.Codec? codec;
  ui.Picture? picture;
  ui.Image? image;
  ui.Image? out;
  try {
    final absolute = await absolutePhotoPath(relative);
    final bytes = await File(absolute).readAsBytes();
    codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    image = frame.image;
    final src = centerCropRect(image.width, image.height, aspect);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      image,
      src,
      ui.Rect.fromLTWH(0, 0, src.width, src.height),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    picture = recorder.endRecording();
    out = await picture.toImage(src.width.round(), src.height.round());
    final data = await out.toByteData(format: ui.ImageByteFormat.png);
    final png = data?.buffer.asUint8List();
    if (png == null) return null;
    var key = relative;
    if (key.startsWith('$photoRootName/')) {
      key = key.substring(photoRootName.length + 1);
    }
    final slash = key.lastIndexOf('/');
    final dir = slash > 0 ? key.substring(0, slash) : 'book_0';
    final absoluteDir = await absolutePhotoPath(dir);
    await Directory(absoluteDir).create(recursive: true);
    final name = '${DateTime.now().microsecondsSinceEpoch}_crop.png';
    await File('$absoluteDir/$name').writeAsBytes(png, flush: true);
    return '$dir/$name';
  } catch (_) {
    return null;
  } finally {
    out?.dispose();
    picture?.dispose();
    image?.dispose();
    codec?.dispose();
  }
}

/// 解析 `img_json`（`{"s":["path", ...]}`）为路径列表；非法/空 → 空列表。
///
/// 从 `s` 数组起点做转义扫描：字符串里的 `]` 不截断（与 Rust `parse_photo_refs`
/// 同语义），只反转义 `\"` 与 `\\`，其余反斜杠序列原样保留；跳过空串。
List<String> parsePhotoPaths(String imgJson) {
  if (imgJson.trim().isEmpty) return <String>[];
  final start = _photoPathsStartPattern.firstMatch(imgJson);
  if (start == null) return <String>[];
  final out = <String>[];
  final current = StringBuffer();
  var inString = false;
  var escaped = false;
  for (var i = start.end; i < imgJson.length; i++) {
    final ch = imgJson[i];
    if (inString) {
      if (escaped) {
        if (ch == '"' || ch == r'\') {
          current.write(ch);
        } else {
          current.write(r'\');
          current.write(ch);
        }
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else if (ch == '"') {
        inString = false;
        if (current.isNotEmpty) out.add(current.toString());
        current.clear();
      } else {
        current.write(ch);
      }
      continue;
    }
    if (ch == '"') {
      inString = true;
      current.clear();
    } else if (ch == ']') {
      break;
    }
  }
  return out;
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
