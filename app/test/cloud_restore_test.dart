// 批次 3 配对恢复单测：假云盘源 + 假 Rust 桥，不联网、不碰设备。
//
// 覆盖：配对成功、meta 缺失、哈希不符、照片下载中断可续、恢复后 rebase
// 首轮只上传不删除。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync_index.dart';
import 'package:rstar_flutter/src/rust/api.dart' show LedgerRestoreInspectDto;

class _FakeFile {
  _FakeFile(this.file, this.bytes);

  final CloudFile file;
  final List<int> bytes;
}

class _FakeRestoreSource implements CloudRestoreSource {
  final Map<String, _FakeFile> byName = <String, _FakeFile>{};
  final List<(String, int)> downloadStarts = <(String, int)>[];
  final Map<String, int> failOnceAfterBytes = <String, int>{};
  final List<(String, String)> uploadedMetas = <(String, String)>[];
  Future<CloudFile?> Function(String base, String content)? uploadMetaHandler;
  int _seq = 0;

  CloudFile add(String name, List<int> bytes) {
    final file = CloudFile(
      fileId: 'id-${++_seq}',
      name: name,
      size: bytes.length,
    );
    byName[name] = _FakeFile(file, bytes);
    return file;
  }

  CloudFile? get(String name) => byName[name]?.file;

  @override
  Future<List<CloudFile>> listBackupFiles() async => <CloudFile>[
    for (final entry in byName.entries)
      if (!entry.key.endsWith('.meta.json') &&
          (entry.key.endsWith('.db') || entry.key.endsWith('.rstar')))
        entry.value.file,
  ];

  @override
  Future<List<CloudFile>> listV5BackupFiles() async => const <CloudFile>[];

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) async =>
      get('$ledgerBaseName.meta.json');

  @override
  Future<List<CloudFile>> listManifestFiles() async => <CloudFile>[
    for (final entry in byName.entries)
      if (entry.key.startsWith(photoManifestPrefix) &&
          entry.key.endsWith('.json'))
        entry.value.file,
  ];

  @override
  Future<List<CloudFile>> listPhotoFiles() async => <CloudFile>[
    for (final entry in byName.entries)
      if (!entry.key.startsWith(photoManifestPrefix)) entry.value.file,
  ];

  @override
  Future<void> download(
    CloudFile file,
    String destPath, {
    int startAt = 0,
  }) async {
    downloadStarts.add((file.name, startAt));
    final stored = byName[file.name];
    if (stored == null) throw StateError('fake 云端没有 ${file.name}');
    final failAfter = failOnceAfterBytes.remove(file.name);
    final end = failAfter == null
        ? stored.bytes.length
        : (startAt + failAfter).clamp(startAt, stored.bytes.length);
    final chunk = stored.bytes.sublist(startAt, end);
    await File(destPath).writeAsBytes(
      chunk,
      mode: startAt > 0 ? FileMode.append : FileMode.write,
      flush: true,
    );
    if (failAfter != null) throw StateError('fake 下载中断：${file.name}');
  }

  @override
  Future<String?> readCloudText(CloudFile file) async {
    final stored = byName[file.name];
    return stored == null ? null : utf8.decode(stored.bytes);
  }

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async {
    uploadedMetas.add((ledgerBaseName, content));
    final handler = uploadMetaHandler;
    return handler == null ? null : handler(ledgerBaseName, content);
  }
}

class _FakeBridge implements LedgerRestoreBridge {
  _FakeBridge(this.snapshot, this.commitResult);

  PhotoScanSnapshot snapshot;
  LedgerRestoreCommit commitResult;
  String ledgerSha256 = '';
  String? keySetSha256Override;
  int scanCalls = 0;
  int metaCalls = 0;
  int commitCalls = 0;
  final List<({String dbPath, String photoRoot, int manifestVersion})>
  buildMetaCalls = <({String dbPath, String photoRoot, int manifestVersion})>[];
  Future<String> Function({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  })?
  buildMetaJsonHandler;
  String? lastDbPath;
  String? lastPhotosDir;
  bool? lastAllowMissing;
  int? lastNowMs;

  @override
  Future<PhotoScanSnapshot> scanStaged({
    required String dbPath,
    required String photoRoot,
  }) async {
    scanCalls++;
    return snapshot;
  }

  @override
  Future<LedgerMetaScan> metaStaged({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  }) async {
    metaCalls++;
    return LedgerMetaScan(
      ledgerSha256: ledgerSha256,
      keySetSha256: keySetSha256Override ?? snapshot.keySetSha256,
    );
  }

  @override
  Future<String> buildMetaJson({
    required String dbPath,
    required String photoRoot,
    required int manifestVersion,
  }) async {
    buildMetaCalls.add((
      dbPath: dbPath,
      photoRoot: photoRoot,
      manifestVersion: manifestVersion,
    ));
    final handler = buildMetaJsonHandler;
    if (handler == null) throw UnimplementedError('fake buildMetaJson');
    return handler(
      dbPath: dbPath,
      photoRoot: photoRoot,
      manifestVersion: manifestVersion,
    );
  }

  @override
  Future<LedgerRestoreInspectDto> inspectStaged({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
  }) async {
    return LedgerRestoreInspectDto(
      migrationRequired: false,
      schemaVersion: 12,
      confirmToken: null,
      sourceDigest: 'src',
      targetDigest: 'target',
      previewDigest: 'preview',
      missingPhotoKeys: const <String>[],
      detailCount: snapshot.photos.length,
      amountSumCents: 0,
    );
  }

  @override
  Future<LedgerRestoreCommit> commit({
    required String stagedDbPath,
    required String stagedPhotosDir,
    required int nowMs,
    required bool allowMissing,
    String? confirmToken,
  }) async {
    commitCalls++;
    lastDbPath = stagedDbPath;
    lastPhotosDir = stagedPhotosDir;
    lastAllowMissing = allowMissing;
    lastNowMs = nowMs;
    return commitResult;
  }
}

/// 下载一律抛 network_disabled：验证恢复下载循环不重试。
class _NetworkDisabledSource implements CloudRestoreSource {
  _NetworkDisabledSource(this.inner);

  final CloudRestoreSource inner;
  int downloadCalls = 0;

  @override
  Future<void> download(
    CloudFile file,
    String destPath, {
    int startAt = 0,
  }) async {
    downloadCalls++;
    throw AlipanException('联网总开关已关闭', code: 'network_disabled');
  }

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) =>
      inner.findMeta(ledgerBaseName);

  @override
  Future<List<CloudFile>> listBackupFiles() => inner.listBackupFiles();

  @override
  Future<List<CloudFile>> listV5BackupFiles() => inner.listV5BackupFiles();

  @override
  Future<List<CloudFile>> listManifestFiles() => inner.listManifestFiles();

  @override
  Future<List<CloudFile>> listPhotoFiles() => inner.listPhotoFiles();

  @override
  Future<String?> readCloudText(CloudFile file) => inner.readCloudText(file);

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) =>
      inner.uploadMeta(ledgerBaseName, content);
}

void main() {
  late Directory temp;
  late PhotoSyncStore store;
  late _FakeRestoreSource source;
  late _FakeBridge bridge;
  late LedgerRestoreService service;

  final key = 'book_1/a.jpg';
  final remoteName = photoRemoteNameForKey(key);
  final photoBytes = utf8.encode('photo-a');

  PhotoScanSnapshot snapshotOf(
    Map<String, List<int>> photos, {
    String generation = 'gen-pair',
  }) => PhotoScanSnapshot(
    generation: generation,
    keySetSha256: photoKeySetSha256(photos.keys),
    photos: <PhotoScanItem>[
      for (final entry in photos.entries)
        PhotoScanItem(
          key: entry.key,
          refCount: 1,
          path: '',
          sha256: sha256Hex(entry.value),
          size: entry.value.length,
          mtimeMs: 0,
          missing: false,
        ),
    ],
  );

  String metaJson({
    required String ledgerName,
    required String ledgerSha,
    required String keySet,
    int manifestVersion = 1,
    int photoCount = 1,
  }) => jsonEncode(<String, dynamic>{
    'format': 'rstar-ledger-meta/v1',
    'ledger_name': ledgerName,
    'ledger_sha256': ledgerSha,
    'created_ms': 1000,
    'schema_version': 9,
    'detail_count': 3,
    'amount_sum_cents': 12345,
    'photo_manifest_version': manifestVersion,
    'photo_key_set_sha256': keySet,
    'photo_count': photoCount,
  });

  String manifestJson({
    required int version,
    required Map<String, List<int>> photos,
    String? overrideSha,
  }) => jsonEncode(<String, dynamic>{
    'format': 'rstar-photo-manifest/v1',
    'manifest_version': version,
    'created_ms': 1000,
    'device_id': 'dev',
    'photos': <Map<String, dynamic>>[
      for (final entry in photos.entries)
        <String, dynamic>{
          'key': entry.key,
          'sha256': overrideSha ?? sha256Hex(entry.value),
          'size': entry.value.length,
          'file_id': 'photo-id-${entry.key}',
        },
    ],
  });

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('cloud_restore_test_');
    store = PhotoSyncStore(Directory('${temp.path}/sync'));
    source = _FakeRestoreSource();
    final ledger = source.add('rstar-2026.db', utf8.encode('ledger-bytes'));
    final ledgerSha = sha256Hex(utf8.encode('ledger-bytes'));
    expect(ledgerSha.length, 64);
    bridge = _FakeBridge(
      snapshotOf(<String, List<int>>{key: photoBytes}),
      const LedgerRestoreCommit(
        epoch: 7,
        atMs: 2000,
        generation: 'gen-restored',
        missingPhotoKeys: <String>[],
        safetyCopy: '',
        replaced: false,
      ),
    )..ledgerSha256 = ledgerSha;
    service = LedgerRestoreService(
      source: source,
      bridge: bridge,
      store: store,
      stagingRoot: Directory('${temp.path}/staging'),
      wait: (_) async {},
      freeBytes: (_) async => 1 << 40,
    );
    // 默认成功场景的数据；单个用例可覆盖。
    source.add(
      'rstar-2026.meta.json',
      utf8.encode(
        metaJson(
          ledgerName: ledger.name,
          ledgerSha: sha256Hex(utf8.encode('ledger-bytes')),
          keySet: photoKeySetSha256(<String>[key]),
        ),
      ),
    );
    source.add(
      photoManifestFileName(1),
      utf8.encode(
        manifestJson(version: 1, photos: <String, List<int>>{key: photoBytes}),
      ),
    );
    source.add(remoteName, photoBytes);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('配对成功：校验账本/键集/manifest 后原子提交并 rebase', () async {
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.metaMissing, isFalse);
    expect(preview.photoCount, 1);
    expect(preview.missingPhotoKeys, isEmpty);
    expect(preview.warnings, isEmpty);
    expect(preview.detailCount, 3);
    expect(preview.amountSumCents, 12345);
    expect(preview.keySetSha256, photoKeySetSha256(<String>[key]));
    expect(await File(preview.stagedDbPath).exists(), isTrue);
    expect(
      await File('${preview.stagedPhotosDir}/$key').readAsBytes(),
      photoBytes,
    );
    // 扫描目录已在提交前整理为 photos/<key>。
    expect(preview.stagedPhotosDir.endsWith('/photos'), isTrue);

    final result = await service.commit(preview);
    expect(bridge.commitCalls, 1);
    expect(bridge.lastAllowMissing, isFalse);
    expect(bridge.lastDbPath, preview.stagedDbPath);
    expect(bridge.lastPhotosDir, preview.stagedPhotosDir);
    expect(result.commit.epoch, 7);
    expect(result.index.dbEpoch, 7);
    expect(result.index.generation, 'gen-restored');
    expect(result.deletesSuppressed, isTrue);
    expect(result.index.deletesAllowedThisRound(), isFalse);

    final reloaded = await store.loadIndex();
    expect(reloaded.dbEpoch, 7);
    expect(reloaded.suppressDeletes, isTrue);
    expect(reloaded.photos.containsKey(key), isTrue);
    expect(reloaded.photos[key]!.state, photoStatePending);
  });

  test('meta 缺失：明确标记「照片状态未知」但仍可恢复并只上传', () async {
    source.byName.remove('rstar-2026.meta.json');
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.metaMissing, isTrue);
    expect(preview.meta, isNull);
    expect(preview.warnings.any((w) => w.contains('缺少 meta')), isTrue);
    expect(preview.missingPhotoKeys, isEmpty);
    expect(preview.photoCount, 1);

    final result = await service.commit(preview);
    expect(result.commit.epoch, 7);
    expect(result.deletesSuppressed, isTrue);
  });

  test('照片哈希不符：拒绝恢复并清理暂存，不静默缺图', () async {
    source.byName[photoManifestFileName(1)] = _FakeFile(
      source.get(photoManifestFileName(1))!,
      utf8.encode(
        manifestJson(
          version: 1,
          photos: <String, List<int>>{key: photoBytes},
          overrideSha: '0' * 64,
        ),
      ),
    );
    await expectLater(
      service.prepare(source.get('rstar-2026.db')!),
      throwsA(
        isA<LedgerRestoreException>().having(
          (e) => e.message,
          'message',
          contains('照片哈希不符'),
        ),
      ),
    );
    final staging = Directory('${temp.path}/staging');
    final leftovers = await staging
        .list()
        .where((entity) => entity.path.contains('pair-'))
        .toList();
    expect(leftovers, isEmpty, reason: '失败后暂存目录必须清理');
    expect(bridge.commitCalls, 0);
  });

  test('照片下载中断：保留已写字节，下一轮从断点续传', () async {
    source.failOnceAfterBytes[remoteName] = 3;
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.missingPhotoKeys, isEmpty);
    expect(
      await File('${preview.stagedPhotosDir}/$key').readAsBytes(),
      photoBytes,
    );
    final photoStarts = <int>[
      for (final call in source.downloadStarts)
        if (call.$1 == remoteName) call.$2,
    ];
    expect(photoStarts, <int>[0, 3], reason: '第二次必须从已写长度续传');
  });

  test('恢复后 rebase：旧待删队列丢弃，首轮只上传不删除', () async {
    final old = PhotoSyncIndex(deviceId: 'dev', dbEpoch: 1, generation: 'old');
    old.tombstones.add(PhotoTombstone(key: 'book_9/old.jpg', deletedMs: 1000));
    old.photos['book_9/old.jpg'] = PhotoIndexEntry(
      sha256: 'old',
      size: 1,
      fileId: 'old-id',
      remoteName: 'book_9__old.jpg',
      state: photoStateSynced,
    );
    await store.saveIndex(old);

    final preview = await service.prepare(source.get('rstar-2026.db')!);
    final result = await service.commit(preview);

    expect(result.commit.epoch, 7);
    expect(result.index.tombstones, isEmpty, reason: '旧 epoch 的未同步墓碑必须丢弃');
    expect(result.deletesSuppressed, isTrue);
    expect(result.index.deletesAllowedThisRound(), isFalse);
    // 索引里旧条目可以留着（只作为提示），但绝不能变成墓碑。
    expect(
      result.index.tombstones.where((t) => t.key == 'book_9/old.jpg'),
      isEmpty,
    );
    expect(result.index.photos.containsKey(key), isTrue);
  });

  test('manifest 哈希线索缺失：下载后仍提交，但明确告警', () async {
    source.byName.remove(photoManifestFileName(1));
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.missingPhotoKeys, isEmpty);
    expect(preview.warnings.any((w) => w.contains('没有 manifest 哈希线索')), isTrue);
    final result = await service.commit(preview);
    expect(result.commit.epoch, 7);
    expect(result.deletesSuppressed, isTrue);
  });

  test('缺图未确认时拒绝提交；显式 allowMissing 才放行并列出缺失', () async {
    source.byName.remove(remoteName);
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.missingPhotoKeys, <String>[key]);
    await expectLater(
      service.commit(preview),
      throwsA(
        isA<LedgerRestoreException>().having(
          (e) => e.message,
          'message',
          contains('缺少 1 张照片'),
        ),
      ),
    );
    expect(bridge.commitCalls, 0);

    final result = await service.commit(preview, allowMissing: true);
    expect(bridge.lastAllowMissing, isTrue);
    expect(result.commit.epoch, 7);
    expect(result.deletesSuppressed, isTrue);
  });

  test('账本哈希与 meta 不符：拒绝恢复', () async {
    source.byName['rstar-2026.meta.json'] = _FakeFile(
      source.get('rstar-2026.meta.json')!,
      utf8.encode(
        metaJson(
          ledgerName: 'rstar-2026.db',
          ledgerSha: 'f' * 64,
          keySet: photoKeySetSha256(<String>[key]),
        ),
      ),
    );
    await expectLater(
      service.prepare(source.get('rstar-2026.db')!),
      throwsA(
        isA<LedgerRestoreException>().having(
          (e) => e.message,
          'message',
          contains('账本哈希不符'),
        ),
      ),
    );
    expect(bridge.commitCalls, 0);
  });

  test('manifest 不是白名单：云端多出的照片不影响恢复', () async {
    final extraName = photoRemoteNameForKey('book_1/extra.jpg');
    source.add(extraName, utf8.encode('extra'));
    final preview = await service.prepare(source.get('rstar-2026.db')!);
    expect(preview.missingPhotoKeys, isEmpty);
    expect(preview.photoCount, 1);
    final result = await service.commit(preview);
    expect(result.commit.epoch, 7);
  });

  test('键集哈希与 meta 不一致：拒绝恢复（防旧库/错配）', () async {
    source.byName['rstar-2026.meta.json'] = _FakeFile(
      source.get('rstar-2026.meta.json')!,
      utf8.encode(
        metaJson(
          ledgerName: 'rstar-2026.db',
          ledgerSha: sha256Hex(utf8.encode('ledger-bytes')),
          keySet: 'a' * 64,
        ),
      ),
    );
    await expectLater(
      service.prepare(source.get('rstar-2026.db')!),
      throwsA(
        isA<LedgerRestoreException>().having(
          (e) => e.message,
          'message',
          contains('库引用集合与 meta 不一致'),
        ),
      ),
    );
    expect(bridge.commitCalls, 0);
  });

  test('下载抛 network_disabled：不重试、不提交', () async {
    final failing = _NetworkDisabledSource(source);
    final svc = LedgerRestoreService(
      source: failing,
      bridge: bridge,
      store: store,
      stagingRoot: Directory('${temp.path}/staging-nd'),
      wait: (_) async {},
      freeBytes: (_) async => 1 << 40,
    );

    await expectLater(
      svc.prepare(source.get('rstar-2026.db')!),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.code,
          'code',
          'network_disabled',
        ),
      ),
    );
    expect(failing.downloadCalls, 1, reason: '总开关关闭不是瞬时故障，不重试');
    expect(bridge.commitCalls, 0);
  });

  String validMetaContent({int manifestVersion = 1}) => metaJson(
    ledgerName: 'rstar-2026.db',
    ledgerSha: sha256Hex(utf8.encode('ledger-bytes')),
    keySet: photoKeySetSha256(<String>[key]),
    manifestVersion: manifestVersion,
  );

  test('旧 .db 缺 meta：一次性回填上传并清理暂存副本，候选列表不变', () async {
    source.byName.remove('rstar-2026.meta.json');
    final content = validMetaContent();
    source.uploadMetaHandler = (base, text) async {
      expect(base, 'rstar-2026');
      expect(text, content);
      return source.add('$base.meta.json', utf8.encode(text));
    };
    bridge.buildMetaJsonHandler =
        ({
          required dbPath,
          required photoRoot,
          required manifestVersion,
        }) async {
          expect(
            dbPath.replaceAll('\\', '/'),
            endsWith('/backfill/rstar-2026.db'),
          );
          expect(photoRoot.replaceAll('\\', '/'), endsWith('/scan'));
          expect(manifestVersion, 1);
          return content;
        };

    final preview = await service.prepare(source.get('rstar-2026.db')!);

    expect(preview.metaMissing, isFalse);
    expect(preview.meta, isNotNull);
    expect(preview.metaFile?.name, 'rstar-2026.meta.json');
    expect(preview.warnings, isEmpty);
    expect(preview.detailCount, 3);
    expect(preview.amountSumCents, 12345);
    expect(source.uploadedMetas, hasLength(1));
    expect(bridge.buildMetaCalls, hasLength(1));
    expect(await Directory('${preview.stagingDir}/backfill').exists(), isFalse);
    expect(File('${preview.stagingDir}/db.sqlite').existsSync(), isTrue);
    expect(
      (await source.listBackupFiles()).map((f) => f.name).toList(),
      <String>['rstar-2026.db'],
    );
  });

  test('已有 meta（正常或损坏）绝不回填覆盖', () async {
    source.uploadMetaHandler = (_, _) async => throw StateError('不应上传');
    bridge.buildMetaJsonHandler = ({
      required dbPath,
      required photoRoot,
      required manifestVersion,
    }) async => throw StateError('不应生成');
    final ok = await service.prepare(source.get('rstar-2026.db')!);
    expect(ok.metaMissing, isFalse);
    expect(source.uploadedMetas, isEmpty);
    expect(bridge.buildMetaCalls, isEmpty);

    source.byName['rstar-2026.meta.json'] = _FakeFile(
      source.get('rstar-2026.meta.json')!,
      utf8.encode('not-a-valid-meta'),
    );
    final bad = await service.prepare(source.get('rstar-2026.db')!);
    expect(bad.metaMissing, isTrue);
    expect(bad.meta, isNull);
    expect(bad.warnings, contains('meta 无法解析：仅按无 meta 处理'));
    expect(bad.warnings.any((w) => w.contains('缺少 meta')), isTrue);
    expect(source.uploadedMetas, isEmpty);
    expect(bridge.buildMetaCalls, isEmpty);
  });

  test('回填生成/上传失败回退缺 meta 警告路径，并清理临时目录', () async {
    source.byName.remove('rstar-2026.meta.json');
    bridge.buildMetaJsonHandler = ({
      required dbPath,
      required photoRoot,
      required manifestVersion,
    }) async => throw StateError('rust failed');

    final buildFailed = await service.prepare(source.get('rstar-2026.db')!);
    expect(buildFailed.metaMissing, isTrue);
    expect(buildFailed.warnings.any((w) => w.contains('缺少 meta')), isTrue);
    expect(source.uploadedMetas, isEmpty);
    expect(
      await Directory('${buildFailed.stagingDir}/backfill').exists(),
      isFalse,
    );

    bridge.buildMetaJsonHandler = ({
      required dbPath,
      required photoRoot,
      required manifestVersion,
    }) async => validMetaContent();
    source.uploadMetaHandler = (_, _) async =>
        throw StateError('upload failed');
    final uploadFailed = await service.prepare(source.get('rstar-2026.db')!);
    expect(uploadFailed.metaMissing, isTrue);
    expect(uploadFailed.meta, isNull);
    expect(uploadFailed.warnings.any((w) => w.contains('缺少 meta')), isTrue);
    expect(source.uploadedMetas, hasLength(1));
    expect(
      await Directory('${uploadFailed.stagingDir}/backfill').exists(),
      isFalse,
    );
    expect(File('${uploadFailed.stagingDir}/db.sqlite').existsSync(), isTrue);
  });

  test('空间预检在下载前：不足/查询失败拒绝，恰好足够通过', () async {
    final ledger = source.get('rstar-2026.db')!;
    final required = ledger.size + photoBytes.length;
    Future<LedgerRestorePreview> prepareWithFree(int? free) {
      final svc = LedgerRestoreService(
        source: source,
        bridge: bridge,
        store: store,
        stagingRoot: Directory('${temp.path}/staging-preflight'),
        wait: (_) async {},
        freeBytes: (_) async => free,
      );
      return svc.prepare(ledger);
    }

    await expectLater(
      prepareWithFree(required - 1),
      throwsA(
        isA<InsufficientStorageException>()
            .having((e) => e.requiredBytes, 'required', required)
            .having((e) => e.availableBytes, 'available', required - 1),
      ),
    );
    expect(source.downloadStarts, isEmpty);
    await expectLater(
      prepareWithFree(null),
      throwsA(
        isA<InsufficientStorageException>().having(
          (e) => e.availableBytes,
          'available',
          isNull,
        ),
      ),
    );
    expect(source.downloadStarts, isEmpty);

    final ok = await prepareWithFree(required);
    expect(ok.metaMissing, isFalse);
    expect(source.downloadStarts.map((e) => e.$1).toList(), <String>[
      'rstar-2026.db',
      remoteName,
    ]);
  });

  test('无 meta 预检保守按远端照片求和，不因 manifest 漏算', () async {
    final ledger = source.get('rstar-2026.db')!;
    source.byName.remove('rstar-2026.meta.json');
    final extra = source.add(
      photoRemoteNameForKey('book_1/extra.jpg'),
      List<int>.filled(100, 1),
    );
    final remoteBytes = (await source.listPhotoFiles()).fold<int>(
      0,
      (sum, file) => sum + file.size,
    );
    expect(remoteBytes, greaterThan(photoBytes.length + extra.size - 1));
    final required = ledger.size + remoteBytes;
    Future<LedgerRestorePreview> prepareWithFree(int? free) {
      final svc = LedgerRestoreService(
        source: source,
        bridge: bridge,
        store: store,
        stagingRoot: Directory('${temp.path}/staging-preflight-nometa'),
        wait: (_) async {},
        freeBytes: (_) async => free,
      );
      return svc.prepare(ledger);
    }

    await expectLater(
      prepareWithFree(ledger.size + photoBytes.length),
      throwsA(isA<InsufficientStorageException>()),
    );
    expect(source.downloadStarts, isEmpty);
    final ok = await prepareWithFree(required);
    expect(ok.metaMissing, isTrue);
  });
}
