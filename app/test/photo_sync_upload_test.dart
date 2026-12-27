// ADR-0068 批次 2：上传计划、增量跳过、manifest、断点续传与失败隔离。
//
// 云端全部用内存 fake；文件只写到系统临时目录的合成内容。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';

import 'support/photo_cloud_fake.dart';
import 'support/photo_sync_fixture.dart';

void main() {
  late Directory temp;
  late Directory photosDir;
  late PhotoSyncStore store;
  late FakePhotoCloud cloud;
  late PhotoSyncEngine engine;
  var clock = 0;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rstar-photo-upload-');
    photosDir = Directory('${temp.path}/files');
    await photosDir.create(recursive: true);
    store = PhotoSyncStore(Directory('${temp.path}/rstar-photo-sync'));
    cloud = FakePhotoCloud();
    clock = 0;
    engine = PhotoSyncEngine(
      store: store,
      cloud: cloud,
      config: const PhotoSyncConfig(
        rateLimit: Duration.zero,
        retryBase: Duration.zero,
      ),
      wait: (_) async {},
      now: () => ++clock,
    );
  });

  tearDown(() async {
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } catch (_) {
      // Windows 上后台落盘可能短暂占用文件；清理失败不影响用例结论。
    }
  });

  test('200 张首传、二次 0 传，进度单调且 manifest 版本递增', () async {
    final photos = <String, String>{
      for (var i = 0; i < 200; i++) 'book_1/p$i.jpg': 'content-$i',
    };
    final snapshot = await snapshotWith(photosDir, photos);
    final progress = <PhotoSyncProgress>[];

    final first = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
      onProgress: progress.add,
    );

    expect(first.uploaded, 200);
    expect(first.failed, 0);
    expect(first.manifestWritten, isTrue);
    expect(first.manifestVersion, 1);
    expect(cloud.uploadCount, 200);
    expect(cloud.manifestNames(), <String>['manifest-000001.json']);
    expect(progress.first.done, 0);
    expect(progress.last.done, 200);
    expect(progress.last.total, 200);
    expect(progress.last.bytesDone, progress.last.bytesTotal);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i].done, greaterThanOrEqualTo(progress[i - 1].done));
    }

    final second = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(second.uploaded, 0);
    expect(second.skipped, 200);
    expect(second.manifestVersion, 2);
    expect(cloud.uploadCount, 200, reason: '已同步项不得重传');
    expect(cloud.manifestNames(), <String>[
      'manifest-000001.json',
      'manifest-000002.json',
    ]);
    // 旧 manifest 不得被覆盖。
    expect(
      cloud.textOf('manifest-000001.json'),
      contains('"manifest_version":1'),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('内容变化：删旧后重传，manifest 记录新哈希', () async {
    final firstSnapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/x.jpg': 'old',
    });
    await engine.run(snapshot: firstSnapshot, stillReferenced: (_) => true);
    final remoteName = photoRemoteNameForKey('book_1/x.jpg');

    // 同一个键、不同内容/大小。
    final secondSnapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/x.jpg': 'new-content',
    });
    final second = await engine.run(
      snapshot: secondSnapshot,
      stillReferenced: (_) => true,
    );

    expect(second.uploaded, 1);
    expect(cloud.uploadAttempts[remoteName], 2);
    final deleteAt = cloud.operations.indexOf('delete:$remoteName');
    final uploadAt = cloud.operations.lastIndexOf('upload:$remoteName');
    expect(deleteAt, greaterThanOrEqualTo(0));
    expect(uploadAt, greaterThan(deleteAt), reason: '同键替换必须先删旧再传新');

    final index = await store.loadIndex();
    expect(index.photos['book_1/x.jpg']!.sha256, 'sha:new-content');
    expect(
      cloud.textOf('manifest-000002.json'),
      contains('"sha256":"sha:new-content"'),
    );
  });

  test('断点续传：失败项重试，已成功项不重传；失败不写完成标记', () async {
    final snapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/a.jpg': 'aaa',
      'book_1/b.jpg': 'bbb',
    });
    final failing = photoRemoteNameForKey('book_1/b.jpg');
    cloud.failUploadNames.add(failing);

    final first = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(first.uploaded, 1);
    expect(first.failed, 1);
    expect(first.manifestWritten, isFalse, reason: '有失败不得写完成标记');
    expect(cloud.manifestNames(), isEmpty);
    expect(first.aborted, isFalse, reason: '单文件失败不中止整轮');

    cloud.failUploadNames.clear();
    final second = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(second.uploaded, 1);
    expect(second.skipped, 1);
    expect(second.manifestWritten, isTrue);
    expect(cloud.manifestNames(), <String>['manifest-000001.json']);
    expect(
      cloud.uploadAttempts[photoRemoteNameForKey('book_1/a.jpg')],
      1,
      reason: '已成功项不再重传',
    );
  });

  test('限流退避后重试成功，进度仍然完整', () async {
    final snapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/retry.jpg': 'retry-me',
    });
    final name = photoRemoteNameForKey('book_1/retry.jpg');
    cloud.throttleUploads[name] = 2;

    final result = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(result.uploaded, 1);
    expect(result.failed, 0);
    expect(cloud.uploadAttempts[name], 3, reason: '两次 429 后第三次成功');
    expect(cloud.manifestNames(), <String>['manifest-000001.json']);
  });

  test('索引里已有云端同键同大小同哈希时直接复用', () async {
    final snapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/reuse.jpg': 'reuse',
    });
    await engine.run(snapshot: snapshot, stillReferenced: (_) => true);

    // 模拟索引已记下 synced、但状态没落盘：重新写一份同哈希/同大小的条目。
    final index = await store.loadIndex();
    final entry = index.photos['book_1/reuse.jpg']!;
    entry.state = photoStatePending;
    await store.saveIndex(index);

    final second = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(second.uploaded, 0);
    expect(second.skipped, 1);
    expect(cloud.uploadAttempts[photoRemoteNameForKey('book_1/reuse.jpg')], 1);
  });

  test('云端目录 id 重建后仍按文件名工作', () async {
    final snapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/f.jpg': 'folder',
    });
    await engine.run(snapshot: snapshot, stillReferenced: (_) => true);

    cloud.folderId = 'photos-folder-rebuilt';
    final second = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(second.uploaded, 0);
    expect(second.skipped, 1);
    expect(cloud.ensureCount, 2);
  });
}
