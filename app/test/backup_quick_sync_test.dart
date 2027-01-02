// 快速同步（B3b）：快照 ID 比较、写库序号决策与 ±24h 时钟漂移无关；
// 配置读写用 fake RustLib，全部合成数据。
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart' show CloudFile;
import 'package:rstar_flutter/src/rust/frb_generated.dart';

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.configs);

  final Map<String, String> configs;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (invocation.memberName == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

CloudFile _file(String name, {String etag = ''}) =>
    CloudFile(fileId: name, name: name, size: 1, etag: etag);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BackupSyncedId', () {
    test('encode/decode 往返与非法输入', () {
      const id = BackupSyncedId(
        name: 'rstar-phone-a1b2-20260101-000000-auto.rstar',
        etag: '"e1"',
        sha256: 'abc',
        dirtySeq: 7,
      );
      final decoded = BackupSyncedId.decode(id.encode());
      expect(decoded, isNotNull);
      expect(decoded!.name, id.name);
      expect(decoded.etag, '"e1"');
      expect(decoded.sha256, 'abc');
      expect(decoded.dirtySeq, 7);
      expect(decoded.hasDigest, isTrue);
      expect(BackupSyncedId.decode(''), isNull);
      expect(BackupSyncedId.decode('not-json'), isNull);
      expect(BackupSyncedId.decode('{"etag":"x"}'), isNull);
      expect(BackupSyncedId.decode('[]'), isNull);
    });

    test('sameSnapshot：名字与可比较摘要均一致才相同；缺一侧摘要按变化处理', () {
      const a = BackupSyncedId(name: 'x.rstar', etag: 'e', sha256: 's');
      expect(
        a.sameSnapshot(
          const BackupSyncedId(name: 'x.rstar', etag: 'e', sha256: 's'),
        ),
        isTrue,
      );
      expect(
        a.sameSnapshot(
          const BackupSyncedId(name: 'y.rstar', etag: 'e', sha256: 's'),
        ),
        isFalse,
      );
      expect(
        a.sameSnapshot(
          const BackupSyncedId(name: 'x.rstar', etag: 'e2', sha256: 's'),
        ),
        isFalse,
      );
      expect(
        a.sameSnapshot(
          const BackupSyncedId(name: 'x.rstar', etag: 'e', sha256: 's2'),
        ),
        isFalse,
      );
      expect(
        a.sameSnapshot(const BackupSyncedId(name: 'x.rstar', etag: 'e')),
        isFalse,
      );
      expect(
        a.sameSnapshot(const BackupSyncedId(name: 'x.rstar', sha256: 's')),
        isFalse,
      );
      const nameOnly = BackupSyncedId(name: 'x.rstar');
      expect(nameOnly.hasDigest, isFalse);
      expect(
        nameOnly.sameSnapshot(const BackupSyncedId(name: 'x.rstar')),
        isTrue,
      );
      expect(
        nameOnly.sameSnapshot(const BackupSyncedId(name: 'y.rstar')),
        isFalse,
      );
    });
  });

  group('evaluate', () {
    final remoteOld = _file(
      'rstar-phone-a1b2-20260101-000000-auto.rstar',
      etag: '"e1"',
    );
    final remoteNew = _file(
      'rstar-phone-a1b2-20260102-000000-auto.rstar',
      etag: '"e2"',
    );
    const lastOld = BackupSyncedId(
      name: 'rstar-phone-a1b2-20260101-000000-auto.rstar',
      etag: '"e1"',
      sha256: 's1',
      dirtySeq: 5,
    );

    test('云端为空：dirty>synced 自动上传，否则 up-to-date', () {
      final dirty = BackupQuickSync.evaluate(
        remoteFiles: const <CloudFile>[],
        lastSynced: lastOld,
        dirtySeq: 6,
      );
      expect(dirty.action, QuickSyncAction.uploadLocal);
      expect(dirty.shouldUploadLocal, isTrue);
      final clean = BackupQuickSync.evaluate(
        remoteFiles: const <CloudFile>[],
        lastSynced: lastOld,
        dirtySeq: 5,
      );
      expect(clean.action, QuickSyncAction.upToDate);
      final fresh = BackupQuickSync.evaluate(
        remoteFiles: const <CloudFile>[],
        lastSynced: null,
        dirtySeq: 1,
      );
      expect(fresh.action, QuickSyncAction.uploadLocal);
      final empty = BackupQuickSync.evaluate(
        remoteFiles: const <CloudFile>[],
        lastSynced: null,
        dirtySeq: 0,
      );
      expect(empty.action, QuickSyncAction.upToDate);
    });

    test('首次有云端快照或云端 ID 变化：需用户二选一', () {
      final first = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteOld],
        lastSynced: null,
        dirtySeq: 0,
        metaSha256ByName: <String, String>{remoteOld.name: 's1'},
      );
      expect(first.action, QuickSyncAction.needsUserChoice);
      expect(first.needsUserChoice, isTrue);
      expect(first.remote?.name, remoteOld.name);

      final changedName = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteNew, remoteOld],
        lastSynced: lastOld,
        dirtySeq: 5,
        metaSha256ByName: <String, String>{remoteNew.name: 's2'},
      );
      expect(changedName.action, QuickSyncAction.needsUserChoice);
      expect(changedName.remote?.name, remoteNew.name);

      // 同名但 ETag 变化。
      final changedEtag = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[_file(remoteOld.name, etag: '"e9"')],
        lastSynced: lastOld,
        dirtySeq: 5,
        metaSha256ByName: <String, String>{remoteOld.name: 's1'},
      );
      expect(changedEtag.action, QuickSyncAction.needsUserChoice);

      // 同名同 ETag 但 SHA-256 变化。
      final changedSha = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteOld],
        lastSynced: lastOld,
        dirtySeq: 5,
        metaSha256ByName: <String, String>{remoteOld.name: 's9'},
      );
      expect(changedSha.action, QuickSyncAction.needsUserChoice);
    });

    test('云端未变：dirty 递增自动上传，无变化 up-to-date', () {
      final upload = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteOld],
        lastSynced: lastOld,
        dirtySeq: 6,
        metaSha256ByName: <String, String>{remoteOld.name: 's1'},
      );
      expect(upload.action, QuickSyncAction.uploadLocal);
      final same = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteOld],
        lastSynced: lastOld,
        dirtySeq: 5,
        metaSha256ByName: <String, String>{remoteOld.name: 's1'},
      );
      expect(same.action, QuickSyncAction.upToDate);
      // 序号回退（如换机/恢复旧库）：不误判为需要上传。
      final rolledBack = BackupQuickSync.evaluate(
        remoteFiles: <CloudFile>[remoteOld],
        lastSynced: lastOld,
        dirtySeq: 3,
        metaSha256ByName: <String, String>{remoteOld.name: 's1'},
      );
      expect(rolledBack.action, QuickSyncAction.upToDate);
    });

    test('±24h 时钟漂移不改变决策（nowMs 不参与判定）', () {
      final base = DateTime.utc(2026, 1, 10, 12).millisecondsSinceEpoch;
      for (final nowMs in <int>[
        base - 24 * 3600 * 1000,
        base,
        base + 24 * 3600 * 1000,
      ]) {
        final upload = BackupQuickSync.evaluate(
          remoteFiles: <CloudFile>[remoteOld],
          lastSynced: lastOld,
          dirtySeq: 6,
          nowMs: nowMs,
          metaSha256ByName: <String, String>{remoteOld.name: 's1'},
        );
        expect(upload.action, QuickSyncAction.uploadLocal);
        final choice = BackupQuickSync.evaluate(
          remoteFiles: <CloudFile>[remoteNew],
          lastSynced: lastOld,
          dirtySeq: 6,
          nowMs: nowMs,
          metaSha256ByName: <String, String>{remoteNew.name: 's2'},
        );
        expect(choice.action, QuickSyncAction.needsUserChoice);
        final same = BackupQuickSync.evaluate(
          remoteFiles: <CloudFile>[remoteOld],
          lastSynced: lastOld,
          dirtySeq: 5,
          nowMs: nowMs,
          metaSha256ByName: <String, String>{remoteOld.name: 's1'},
        );
        expect(same.action, QuickSyncAction.upToDate);
      }
    });
  });

  test('latestRemote：按文件名内嵌时间戳取最新，同秒按完整名，忽略非 .rstar', () {
    final picked = BackupQuickSync.latestRemote(
      files: <CloudFile>[
        _file('rstar-phone-a1b2-20260101-000000-auto.rstar', etag: 'e1'),
        _file('manifest-000005.json'),
        _file('rstar-phone-a1b2-20260103-000000-auto.rstar', etag: 'e3'),
        _file('rstar-phone-a1b2-20260102-000000-auto.rstar', etag: 'e2'),
        _file('rstar-backup-20260104-000000.rstar', etag: 'e4'),
      ],
      metaSha256ByName: <String, String>{
        'rstar-backup-20260104-000000.rstar': 'sha4',
      },
    );
    expect(picked, isNotNull);
    expect(picked!.name, 'rstar-backup-20260104-000000.rstar');
    expect(picked.etag, 'e4');
    expect(picked.sha256, 'sha4');
    // 同秒按完整名倒序。
    final tie = BackupQuickSync.latestRemote(
      files: <CloudFile>[
        _file('rstar-alpha-a1b2-20260105-000000-auto.rstar'),
        _file('rstar-beta-a1b2-20260105-000000-auto.rstar'),
      ],
    );
    expect(tie!.name, 'rstar-beta-a1b2-20260105-000000-auto.rstar');
    // 同秒冲突名按 collisionIndex：`-1` 比无后缀新。
    final collision = BackupQuickSync.latestRemote(
      files: <CloudFile>[
        _file('rstar-phone-a1b2-20260105-000000-auto.rstar', etag: 'e0'),
        _file('rstar-phone-a1b2-20260105-000000-auto-1.rstar', etag: 'e1'),
      ],
    );
    expect(collision!.name, 'rstar-phone-a1b2-20260105-000000-auto-1.rstar');
    expect(collision.etag, 'e1');
    expect(BackupQuickSync.latestRemote(files: const <CloudFile>[]), isNull);
    expect(
      BackupQuickSync.latestRemote(
        files: <CloudFile>[_file('manifest-1.json')],
      ),
      isNull,
    );
  });

  test(
    '配置读写：recordUploaded / loadLastSyncedId / readDirtySeq / parseMetaSha256',
    () async {
      final api = _FakeConfigApi(<String, String>{});
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      expect(await BackupQuickSync.readDirtySeq(), 0);
      expect(await BackupQuickSync.loadLastSyncedId(), isNull);
      api.configs[kBackupDbDirtySeqKey] = '12';
      await BackupQuickSync.recordUploaded(
        name: 'rstar-phone-a1b2-20260101-000000-auto.rstar',
        etag: '"e"',
        sha256: 'sha',
      );
      final loaded = await BackupQuickSync.loadLastSyncedId();
      expect(loaded!.name, 'rstar-phone-a1b2-20260101-000000-auto.rstar');
      expect(loaded.etag, '"e"');
      expect(loaded.sha256, 'sha');
      expect(loaded.dirtySeq, 12);
      expect(
        await BackupQuickSync.loadLastSyncedId(target: kBackupSyncTargetWebDav),
        isNull,
      );
      // 显式 dirtySeq 覆盖。
      await BackupQuickSync.recordUploaded(name: 'n.rstar', dirtySeq: 99);
      expect((await BackupQuickSync.loadLastSyncedId())!.dirtySeq, 99);
      // 两目标各自保存，不互相覆盖。
      await BackupQuickSync.recordUploaded(
        target: kBackupSyncTargetWebDav,
        name: 'webdav.rstar',
        etag: '"w"',
        sha256: 'wsha',
        dirtySeq: 42,
      );
      expect((await BackupQuickSync.loadLastSyncedId())!.name, 'n.rstar');
      final webdav = await BackupQuickSync.loadLastSyncedId(
        target: kBackupSyncTargetWebDav,
      );
      expect(webdav!.name, 'webdav.rstar');
      expect(webdav.etag, '"w"');
      expect(webdav.sha256, 'wsha');
      expect(webdav.dirtySeq, 42);
      // 旧版本单对象游标仍可作为各目标兼容读。
      api.configs[kBackupLastSyncedIdKey] = const BackupSyncedId(
        name: 'legacy.rstar',
        dirtySeq: 7,
      ).encode();
      expect((await BackupQuickSync.loadLastSyncedId())!.name, 'legacy.rstar');
      expect(
        (await BackupQuickSync.loadLastSyncedId(
          target: kBackupSyncTargetWebDav,
        ))!.name,
        'legacy.rstar',
      );
      // 非法值回落 0。
      api.configs[kBackupDbDirtySeqKey] = 'bad';
      expect(await BackupQuickSync.readDirtySeq(), 0);

      expect(BackupQuickSync.parseMetaSha256('{"sha256":"abc"}'), 'abc');
      expect(BackupQuickSync.parseMetaSha256('{"checksum":"def"}'), 'def');
      expect(BackupQuickSync.parseMetaSha256(''), '');
      expect(BackupQuickSync.parseMetaSha256('not-json'), '');
      expect(BackupQuickSync.parseMetaSha256(null), '');
    },
  );

  test('recordRestoredRemote：按目标写入远端快照与恢复后 dirty_seq，evaluate 不再二选一', () async {
    final api = _FakeConfigApi(<String, String>{kBackupDbDirtySeqKey: '11'});
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);

    await BackupQuickSync.recordUploaded(
      target: kBackupSyncTargetAlipan,
      name: 'rstar-phone-a1b2-20260101-000000-auto.rstar',
      etag: '"old"',
      sha256: 'old-sha',
      dirtySeq: 3,
    );
    await BackupQuickSync.recordUploaded(
      target: kBackupSyncTargetWebDav,
      name: 'rstar-phone-a1b2-20260101-000000-auto.rstar',
      etag: '"w-old"',
      sha256: 'w-old-sha',
      dirtySeq: 3,
    );

    const restored = BackupSyncedId(
      name: 'rstar-phone-a1b2-20260102-000000-auto.rstar',
      etag: '',
      sha256: 'restored-sha',
      dirtySeq: 0,
    );
    await BackupQuickSync.recordRestoredRemote(
      target: kBackupSyncTargetAlipan,
      remote: restored,
    );

    final alipan = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetAlipan,
    );
    expect(alipan!.name, restored.name);
    expect(alipan.etag, '');
    expect(alipan.sha256, 'restored-sha');
    expect(alipan.dirtySeq, 11, reason: '未显式传 dirtySeq 时取恢复后当前序号');
    final webdav = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetWebDav,
    );
    expect(webdav!.name, 'rstar-phone-a1b2-20260101-000000-auto.rstar');
    expect(webdav.sha256, 'w-old-sha', reason: '只更新选中目标，不覆盖另一目标');

    final decision = BackupQuickSync.evaluate(
      remoteFiles: <CloudFile>[
        CloudFile(
          fileId: alipan.name,
          name: alipan.name,
          size: 1,
          etag: alipan.etag,
        ),
      ],
      lastSynced: alipan,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
      metaSha256ByName: <String, String>{alipan.name: alipan.sha256},
    );
    expect(decision.action, QuickSyncAction.upToDate);
    expect(decision.needsUserChoice, isFalse);
  });
}
