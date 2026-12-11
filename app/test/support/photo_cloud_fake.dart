// 批次 2 单测用的内存云盘（不联网、不读写真实文件之外的路径）。
//
// 只实现引擎需要的 `PhotoCloud` 契约：refuse 同名、list、delete、文本读写。
import 'dart:convert';
import 'dart:io';

import 'package:rstar_flutter/src/cloud/photo_sync.dart';

class _Stored {
  _Stored({required this.file, required this.bytes});

  final CloudFile file;
  final List<int> bytes;
}

/// 内存云盘：所有目录共用一个命名空间（引擎只用 `photos/`）。
class FakePhotoCloud implements PhotoCloud {
  FakePhotoCloud({this.folderId = 'photos-folder'});

  /// 当前 `photos/` 目录 id（测试可改成新值模拟目录重建）。
  String folderId;

  final Map<String, _Stored> _files = <String, _Stored>{};

  /// 每个文件名的上传尝试次数。
  final Map<String, int> uploadAttempts = <String, int>{};

  /// 永久失败的文件名。
  final Set<String> failUploadNames = <String>{};

  /// 前 N 次上传抛 [CloudThrottled]。
  final Map<String, int> throttleUploads = <String, int>{};

  /// 永久失败的云端 file_id。
  final Set<String> failDeleteIds = <String>{};

  /// 前 N 次删除抛 [CloudThrottled]。
  final Map<String, int> throttleDeletes = <String, int>{};

  /// 操作顺序（`upload:` / `delete:` / `write:` / `list:` / `ensure`）。
  final List<String> operations = <String>[];

  int uploadCount = 0;
  int deleteCount = 0;
  int listCount = 0;
  int ensureCount = 0;
  int _seq = 0;

  @override
  Future<String> ensurePhotosFolder() async {
    ensureCount++;
    operations.add('ensure');
    return folderId;
  }

  @override
  Future<List<CloudFile>> listFolder(String folderId) async {
    listCount++;
    operations.add('list');
    return <CloudFile>[for (final stored in _files.values) stored.file];
  }

  @override
  Future<CloudFile> uploadFile({
    required String folderId,
    required String name,
    required File file,
  }) async {
    uploadAttempts[name] = (uploadAttempts[name] ?? 0) + 1;
    final throttle = throttleUploads[name] ?? 0;
    if (throttle > 0) {
      throttleUploads[name] = throttle - 1;
      throw const CloudThrottled('fake 429');
    }
    if (failUploadNames.contains(name)) {
      throw StateError('fake 上传失败：$name');
    }
    if (_files.containsKey(name)) {
      throw CloudNameConflict(name);
    }
    final bytes = await file.readAsBytes();
    final stored = _Stored(
      file: CloudFile(fileId: 'file-${++_seq}', name: name, size: bytes.length),
      bytes: bytes,
    );
    _files[name] = stored;
    uploadCount++;
    operations.add('upload:$name');
    return stored.file;
  }

  @override
  Future<CloudFile> writeText({
    required String folderId,
    required String name,
    required String content,
  }) async {
    if (_files.containsKey(name)) {
      throw CloudNameConflict(name);
    }
    final bytes = utf8.encode(content);
    final stored = _Stored(
      file: CloudFile(fileId: 'file-${++_seq}', name: name, size: bytes.length),
      bytes: bytes,
    );
    _files[name] = stored;
    operations.add('write:$name');
    return stored.file;
  }

  @override
  Future<String?> readText({
    required String folderId,
    required String name,
  }) async {
    operations.add('read:$name');
    final stored = _files[name];
    if (stored == null) return null;
    return utf8.decode(stored.bytes);
  }

  @override
  Future<void> deleteFile(String fileId) async {
    final throttle = throttleDeletes[fileId] ?? 0;
    if (throttle > 0) {
      throttleDeletes[fileId] = throttle - 1;
      throw const CloudThrottled('fake delete 429');
    }
    if (failDeleteIds.contains(fileId)) {
      throw StateError('fake 删除失败：$fileId');
    }
    String? name;
    for (final entry in _files.entries) {
      if (entry.value.file.fileId == fileId) {
        name = entry.key;
        break;
      }
    }
    if (name == null) throw CloudNotFound(fileId);
    _files.remove(name);
    deleteCount++;
    operations.add('delete:$name');
  }

  /// 某个文件名的云端 file_id；不存在返回 null。
  String? fileIdFor(String name) => _files[name]?.file.fileId;

  /// 某个文件名的文本内容；不存在返回 null。
  String? textOf(String name) {
    final stored = _files[name];
    if (stored == null) return null;
    return utf8.decode(stored.bytes);
  }

  /// 云端照片文件名（排除 manifest）。
  List<String> photoNames() => <String>[
    for (final name in _files.keys)
      if (!name.startsWith(photoManifestPrefix)) name,
  ];

  /// 云端 manifest 文件名（按版本升序）。
  List<String> manifestNames() {
    final names = <String>[
      for (final name in _files.keys)
        if (name.startsWith(photoManifestPrefix)) name,
    ];
    names.sort();
    return names;
  }
}
