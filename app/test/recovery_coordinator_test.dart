// P0 恢复并发门：Dart 串行器 + 照片同步在文件之间中止。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/cloud/recovery_coordinator.dart';
import 'package:rstar_flutter/src/network_gate.dart';

import 'support/photo_cloud_fake.dart';
import 'support/photo_sync_fixture.dart';

/// 上传第一个文件后置位中止信号（模拟恢复在文件之间介入）。
class _AbortAfterFirstUpload extends FakePhotoCloud {
  _AbortAfterFirstUpload(this.onUploaded);

  final void Function() onUploaded;

  @override
  Future<CloudFile> uploadFile({
    required String folderId,
    required String name,
    required File file,
  }) async {
    final uploaded = await super.uploadFile(
      folderId: folderId,
      name: name,
      file: file,
    );
    onUploaded();
    return uploaded;
  }
}

void main() {
  final coordinator = RecoveryCoordinator.instance;

  test('runExclusive 串行执行，进行中状态可见', () async {
    final order = <String>[];
    final first = coordinator.runExclusive(() async {
      order.add('a-start');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      order.add('a-end');
      return 1;
    });
    final second = coordinator.runExclusive(() async {
      order.add('b');
      return 2;
    });
    expect(coordinator.inProgress, isTrue);
    expect(await first, 1);
    expect(await second, 2);
    expect(order, <String>['a-start', 'a-end', 'b']);
    expect(coordinator.inProgress, isFalse);
  });

  test('前一次恢复失败不阻断后续排队者', () async {
    final failing = coordinator.runExclusive<int>(
      () async => throw StateError('boom'),
    );
    final after = coordinator.runExclusive(() async => 7);
    await expectLater(failing, throwsStateError);
    expect(await after, 7);
    expect(coordinator.inProgress, isFalse);
  });

  test(
    'runRecoveryExclusive 自身不 reload/attach gate（刷新只由行动内 helper 做一次）',
    () async {
      NetworkGate.instance.resetForTest();
      var reads = 0;
      NetworkGate.instance.configureForTest(
        readConfig: (_) async {
          reads++;
          return '1';
        },
        writeConfig: (_, _) async {},
      );
      addTearDown(NetworkGate.instance.resetForTest);

      final value = await runRecoveryExclusive(() async => 42);

      expect(value, 42);
      expect(reads, 0);
      expect(NetworkGate.instance.isLoadedForRestore, isFalse);
    },
  );

  test('恢复信号在文件之间中止本轮：不写 manifest、不删除', () async {
    final temp = await Directory.systemTemp.createTemp('rstar-recovery-gate-');
    addTearDown(() async {
      try {
        await temp.delete(recursive: true);
      } catch (_) {
        // Windows 短暂占用时忽略。
      }
    });
    final photosDir = Directory('${temp.path}/files');
    await photosDir.create(recursive: true);
    final store = PhotoSyncStore(Directory('${temp.path}/rstar-photo-sync'));
    var abort = false;
    final cloud = _AbortAfterFirstUpload(() => abort = true);
    var clock = 0;
    final engine = PhotoSyncEngine(
      store: store,
      cloud: cloud,
      config: const PhotoSyncConfig(
        maxConcurrentUploads: 1,
        rateLimit: Duration.zero,
        retryBase: Duration.zero,
        retryMax: Duration.zero,
      ),
      shouldAbort: () => abort,
      wait: (_) async {},
      now: () => ++clock,
    );
    final snapshot = await snapshotWith(photosDir, <String, String>{
      'book_1/a.jpg': 'a',
      'book_1/b.jpg': 'b',
    });

    final result = await engine.run(
      snapshot: snapshot,
      stillReferenced: (_) => true,
    );

    expect(result.aborted, isTrue);
    expect(result.uploaded, 1);
    expect(result.manifestWritten, isFalse);
    expect(cloud.manifestNames(), isEmpty);
  });
}
