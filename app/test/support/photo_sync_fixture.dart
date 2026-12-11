// 批次 2 单测共用的合成快照生成器。
import 'dart:convert';
import 'dart:io';

import 'package:rstar_flutter/src/cloud/photo_sync.dart';

/// 按 `键 → 文件内容` 写出临时文件，并生成快照扫描结果。
Future<PhotoScanSnapshot> snapshotWith(
  Directory root,
  Map<String, String> photos, {
  String generation = 'gen-1',
}) async {
  final items = <PhotoScanItem>[];
  for (final entry in photos.entries) {
    final file = File('${root.path}/${entry.key}');
    await file.parent.create(recursive: true);
    await file.writeAsString(entry.value, flush: true);
    items.add(
      PhotoScanItem(
        key: entry.key,
        refCount: 1,
        path: file.path,
        sha256: 'sha:${entry.value}',
        size: utf8.encode(entry.value).length,
        mtimeMs: 1000,
        missing: false,
      ),
    );
  }
  return PhotoScanSnapshot(
    generation: generation,
    keySetSha256: 'key-set',
    photos: items,
  );
}

/// 空快照（账单里的照片都被移除后的扫描结果）。
PhotoScanSnapshot emptySnapshot({String generation = 'gen-1'}) =>
    PhotoScanSnapshot(
      generation: generation,
      keySetSha256: 'empty',
      photos: const <PhotoScanItem>[],
    );
