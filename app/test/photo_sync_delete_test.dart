// ADR-0068 批次 2：显式删除日志消费、引用复查、阈值确认与失败重试。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';

import 'support/photo_cloud_fake.dart';
import 'support/photo_sync_fixture.dart';

Future<void> writeDeleteOps(
  PhotoSyncStore store,
  Iterable<String> keys, {
  int deletedMs = 6000,
}) async {
  await store.syncDir.create(recursive: true);
  var seq = 0;
  final lines = <String>[
    for (final key in keys)
      jsonEncode(<String, dynamic>{
        'op_id': 'op-${seq++}',
        'key': key,
        'sha256': null,
        'deleted_ms': deletedMs,
        'source': 'unbind',
        'detail_id': seq,
      }),
  ];
  await store.deleteOpsFile.writeAsString(lines.join('\n'), flush: true);
}

void main() {
  late Directory temp;
  late Directory photosDir;
  late PhotoSyncStore store;
  late FakePhotoCloud cloud;
  late PhotoSyncEngine engine;
  var clock = 0;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rstar-photo-delete-');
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

  Future<void> seed(Map<String, String> photos) async {
    final result = await engine.run(
      snapshot: await snapshotWith(photosDir, photos),
      stillReferenced: (_) => true,
    );
    expect(result.manifestWritten, isTrue);
  }

  bool called = false;

  Future<bool> confirmAll(PhotoDeleteBatch batch) async {
    called = true;
    return true;
  }

  test('只删操作日志里的条目，顺序为先写 manifest 再删', () async {
    await seed(<String, String>{'book_1/a.jpg': 'aaa', 'book_1/b.jpg': 'bbb'});
    await writeDeleteOps(store, <String>['book_1/a.jpg']);
    called = false;

    final result = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );

    expect(called, isTrue, reason: '1/2 ≥ 20% 需二次确认');
    expect(result.deleted, 1);
    expect(result.deleteFailed, 0);
    expect(cloud.photoNames(), <String>[
      photoRemoteNameForKey('book_1/b.jpg'),
    ], reason: '未出现在操作日志里的照片不得删除');
    final manifestAt = cloud.operations.lastIndexOf(
      'write:manifest-000002.json',
    );
    final deleteAt = cloud.operations.indexOf(
      'delete:${photoRemoteNameForKey('book_1/a.jpg')}',
    );
    expect(manifestAt, greaterThanOrEqualTo(0));
    expect(deleteAt, greaterThan(manifestAt), reason: '先传新增/写 manifest，再删');

    final index = await store.loadIndex();
    expect(index.photos.containsKey('book_1/a.jpg'), isFalse);
    expect(index.tombstones.single.synced, isTrue);
  });

  test('删除前复查引用：仍被引用则取消墓碑、不删云端', () async {
    await seed(<String, String>{'book_1/keep.jpg': 'keep'});
    await writeDeleteOps(store, <String>['book_1/keep.jpg']);

    final result = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (key) => key == 'book_1/keep.jpg',
      confirmDeletes: confirmAll,
    );

    expect(result.deleted, 0);
    expect(cloud.photoNames(), <String>[
      photoRemoteNameForKey('book_1/keep.jpg'),
    ]);
    final index = await store.loadIndex();
    expect(index.tombstones, isEmpty, reason: '重新被引用时取消墓碑');
  });

  test('删除数量 ≥10 触发二次确认；取消则不删', () async {
    final photos = <String, String>{
      for (var i = 0; i < 60; i++) 'book_1/p$i.jpg': 'photo-$i',
    };
    await seed(photos);
    final deleting = <String>[for (var i = 0; i < 10; i++) 'book_1/p$i.jpg'];
    await writeDeleteOps(store, deleting);
    called = false;
    PhotoDeleteBatch? batch;

    final canceled = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: (value) async {
        called = true;
        batch = value;
        return false;
      },
    );

    expect(called, isTrue, reason: '10 张触发数量阈值（10/60 < 20%）');
    expect(batch!.keys.length, 10);
    expect(canceled.deleted, 0);
    expect(cloud.photoNames().length, 60, reason: '取消后一张都不删');
    final index = await store.loadIndex();
    expect(
      index.tombstones.where((t) => !t.synced).length,
      10,
      reason: '取消只跳过本轮，墓碑保留',
    );

    called = false;
    final confirmed = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );
    expect(called, isTrue);
    expect(confirmed.deleted, 10);
    expect(cloud.photoNames().length, 50);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('未提供确认回调时批量删除被跳过，不误删', () async {
    await seed(<String, String>{'book_1/one.jpg': 'one'});
    await writeDeleteOps(store, <String>['book_1/one.jpg']);

    final result = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
    );

    expect(result.deleted, 0);
    expect(result.warnings.any((w) => w.contains('二次确认')), isTrue);
    expect(cloud.photoNames().length, 1);
  });

  test('删除失败保留墓碑并重试，不阻塞下一次同步', () async {
    await seed(<String, String>{'book_1/boom.jpg': 'boom'});
    await writeDeleteOps(store, <String>['book_1/boom.jpg']);
    final remoteName = photoRemoteNameForKey('book_1/boom.jpg');
    final fileId = cloud.fileIdFor(remoteName)!;
    cloud.failDeleteIds.add(fileId);

    final first = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );

    expect(first.deleted, 0);
    expect(first.deleteFailed, 1);
    expect(first.manifestWritten, isTrue, reason: '删除失败不影响 manifest');
    var index = await store.loadIndex();
    expect(index.tombstones.single.synced, isFalse);
    expect(index.tombstones.single.attempts, 1);
    expect(index.tombstones.single.lastError, isNotEmpty);

    cloud.failDeleteIds.clear();
    final second = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );

    expect(second.deleted, 1);
    expect(cloud.photoNames(), isEmpty);
    index = await store.loadIndex();
    expect(index.tombstones.single.synced, isTrue);
  });

  test('换库 rebase 后的首轮只上传，下一轮才删除', () async {
    await seed(<String, String>{'book_1/late.jpg': 'late'});
    // Rust 换库后写入新 epoch；操作发生在 epoch 之后，不应被 rebase 丢弃。
    await store.syncDir.create(recursive: true);
    await store.epochFile.writeAsString(
      '{"epoch":2,"at_ms":5000,"reason":"db_restore"}',
      flush: true,
    );
    await writeDeleteOps(store, <String>['book_1/late.jpg'], deletedMs: 6000);

    final first = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );

    expect(first.deleted, 0);
    expect(first.warnings.any((w) => w.contains('首轮只上传')), isTrue);
    expect(cloud.photoNames().length, 1);
    var index = await store.loadIndex();
    expect(index.suppressDeletes, isFalse, reason: '上传轮正常结束后清除抑制');
    expect(index.tombstones.single.synced, isFalse);

    final second = await engine.run(
      snapshot: emptySnapshot(),
      stillReferenced: (_) => false,
      confirmDeletes: confirmAll,
    );

    expect(second.deleted, 1);
    expect(cloud.photoNames(), isEmpty);
    index = await store.loadIndex();
    expect(index.tombstones.single.synced, isTrue);
  });
}
