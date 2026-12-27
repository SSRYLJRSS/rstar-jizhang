// ADR-0068 批次 1：本地索引、显式删除日志消费与换库 rebase。
//
// 全部用临时目录与合成数据，不访问云盘、不读真实账本。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rstar-photo-sync-index-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  PhotoSyncStore store() =>
      PhotoSyncStore(Directory('${temp.path}/rstar-photo-sync'));

  test('rebase 丢弃旧 epoch 的未同步墓碑并让首轮只上传', () async {
    final s = store();
    final index = PhotoSyncIndex(deviceId: 'dev-1', dbEpoch: 1);
    index.photos['book_1/uploading.jpg'] = PhotoIndexEntry(
      state: photoStateUploading,
      sha256: 'old',
    );
    index.tombstones.addAll(<PhotoTombstone>[
      PhotoTombstone(key: 'book_1/old.jpg', deletedMs: 100),
      PhotoTombstone(key: 'book_1/new.jpg', deletedMs: 300),
      PhotoTombstone(
        key: 'book_1/synced_old.jpg',
        deletedMs: 150,
        synced: true,
      ),
    ]);
    await s.saveIndex(index);

    final rebased = await s.rebase(
      epoch: 2,
      epochAtMs: 200,
      referencedKeys: <String>[
        'book_1/uploading.jpg',
        'rstar-photos/book_1/fresh.jpg',
      ],
      generation: 'gen-2',
    );

    expect(
      rebased.tombstones.map((t) => t.key),
      containsAll(<String>['book_1/new.jpg', 'book_1/synced_old.jpg']),
    );
    expect(
      rebased.tombstones.any((t) => t.key == 'book_1/old.jpg'),
      isFalse,
      reason: '旧 epoch 的未同步待删队列必须被丢弃',
    );
    expect(rebased.photos['book_1/uploading.jpg']!.state, photoStatePending);
    expect(rebased.photos['book_1/fresh.jpg']!.state, photoStatePending);
    expect(rebased.dbEpoch, 2);
    expect(rebased.generation, 'gen-2');
    expect(rebased.suppressDeletes, isTrue);
    expect(rebased.deletesAllowedThisRound(), isFalse, reason: '首轮只上传');

    rebased.endRound();
    await s.saveIndex(rebased);
    final reloaded = await s.loadIndex();
    expect(reloaded.suppressDeletes, isFalse);
    expect(reloaded.deletesAllowedThisRound(), isTrue, reason: '下一轮恢复删除');
  });

  test('rebase 后旧操作日志也不会被重新消费成墓碑', () async {
    final s = store();
    await s.syncDir.create(recursive: true);
    await s.deleteOpsFile.writeAsString(
      jsonEncode(<String, dynamic>{
        'op_id': 'old-op',
        'key': 'book_1/old.jpg',
        'sha256': null,
        'deleted_ms': 100,
        'source': 'unbind',
        'detail_id': 1,
      }),
      flush: true,
    );

    final rebased = await s.rebase(
      epoch: 3,
      epochAtMs: 200,
      referencedKeys: <String>['book_1/keep.jpg'],
      generation: 'gen-4',
    );
    final consumed = await s.consumeDeleteOps(
      rebased,
      stillReferenced: (_) => false,
    );

    expect(consumed, 0, reason: '旧 lineage 的显式删除操作一并作废');
    expect(rebased.tombstones, isEmpty);
  });

  test('rebase 不因「索引有、当前不引用」生成墓碑', () async {
    final s = store();
    final index = PhotoSyncIndex(deviceId: 'dev-2', dbEpoch: 1);
    index.photos['book_1/orphan.jpg'] = PhotoIndexEntry(
      state: photoStateSynced,
      sha256: 'abc',
    );
    await s.saveIndex(index);

    final rebased = await s.rebase(
      epoch: 2,
      epochAtMs: 1000,
      referencedKeys: <String>['book_1/keep.jpg'],
      generation: 'gen-3',
    );

    expect(rebased.tombstones, isEmpty, reason: '扫描差异绝不生成墓碑');
    // 索引条目保留但没有被当成删除依据。
    expect(rebased.photos['book_1/orphan.jpg']!.state, photoStateSynced);
    expect(rebased.photos['book_1/keep.jpg']!.state, photoStatePending);
  });

  test('只有显式操作日志产生墓碑，仍被引用则取消', () async {
    final s = store();
    await s.syncDir.create(recursive: true);
    final lines = <Map<String, dynamic>>[
      <String, dynamic>{
        'op_id': 'op-1',
        'key': 'book_1/removed.jpg',
        'sha256': null,
        'deleted_ms': 10,
        'source': 'unbind',
        'detail_id': 1,
      },
      <String, dynamic>{
        'op_id': 'op-2',
        'key': 'book_1/shared.jpg',
        'sha256': 'hash',
        'deleted_ms': 11,
        'source': 'purge',
        'detail_id': 2,
      },
      <String, dynamic>{
        'op_id': 'op-3',
        'key': '../evil.jpg',
        'sha256': null,
        'deleted_ms': 12,
        'source': 'unbind',
        'detail_id': 3,
      },
      <String, dynamic>{
        'op_id': 'op-4',
        'key': 'book_1/scan.jpg',
        'sha256': null,
        'deleted_ms': 13,
        'source': 'scan_diff',
        'detail_id': 4,
      },
    ];
    await s.deleteOpsFile.writeAsString(
      lines.map((line) => jsonEncode(line)).join('\n'),
      flush: true,
    );

    final index = PhotoSyncIndex(deviceId: 'dev-3');
    final consumed = await s.consumeDeleteOps(
      index,
      stillReferenced: (key) => key == 'book_1/shared.jpg',
    );

    expect(consumed, 2, reason: '非法键与非显式来源整行丢弃');
    expect(index.tombstones.length, 1);
    expect(index.tombstones.single.key, 'book_1/removed.jpg');
    expect(index.lastOpId, 'op-2');

    // 幂等：再次消费同一日志不再重复生成。
    final again = await s.consumeDeleteOps(
      index,
      stillReferenced: (_) => false,
    );
    expect(again, 0);
    expect(index.tombstones.length, 1);
  });

  test('索引原子写并可从 .bak 恢复', () async {
    final s = store();
    final first = PhotoSyncIndex(deviceId: 'dev-4', dbEpoch: 1);
    first.photos['book_1/a.jpg'] = PhotoIndexEntry(state: photoStateSynced);
    await s.saveIndex(first);

    final second = PhotoSyncIndex(deviceId: 'dev-4', dbEpoch: 2);
    second.photos['book_1/b.jpg'] = PhotoIndexEntry(state: photoStateSynced);
    await s.saveIndex(second);
    expect(await s.backupFile.exists(), isTrue);

    // 模拟写到一半崩溃：主文件损坏，回退到上一份完整索引。
    await s.indexFile.writeAsString('{', flush: true);
    final recovered = await s.loadIndex();
    expect(recovered.dbEpoch, 1);
    expect(recovered.photos.keys, <String>['book_1/a.jpg']);
  });

  test('读 db-epoch 并拒绝非法键', () async {
    final s = store();
    await s.syncDir.create(recursive: true);
    await s.epochFile.writeAsString(
      '{"epoch":5,"at_ms":123,"reason":"db_restore"}',
      flush: true,
    );
    final epoch = await s.readEpoch();
    expect(epoch, isNotNull);
    expect(epoch!.epoch, 5);
    expect(epoch.atMs, 123);
    expect(epoch.reason, 'db_restore');

    expect(normalizePhotoKey('rstar-photos/book_1/a.jpg'), 'book_1/a.jpg');
    expect(normalizePhotoKey('/abs/x.jpg'), isNull);
    expect(normalizePhotoKey('book_1/../x.jpg'), isNull);
    expect(normalizePhotoKey(r'book_1\x.jpg'), isNull);
    expect(normalizePhotoKey('book_1//x.jpg'), isNull);
  });
}
