// 保留清理算法（B3b）：自动池排序/份数/天数+保底 3、锁定 sidecar、存量保护与
// 各目标隔离；全部用合成文件名与临时目录/内存 fake，不联网、不碰真实数据。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart' show CloudFile;
import 'package:rstar_flutter/src/cloud/retention_engine.dart';
import 'package:rstar_flutter/src/cloud/webdav_backend.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

String _autoName(
  int month,
  int day, {
  String device = 'phone',
  String kind = 'auto',
}) =>
    'rstar-$device-a1b2-2026${month.toString().padLeft(2, '0')}'
    '${day.toString().padLeft(2, '0')}-000000-$kind.rstar';

String _stampName(DateTime utc, {String kind = 'auto'}) {
  String two(int value) => value.toString().padLeft(2, '0');
  return 'rstar-phone-a1b2-${utc.year}${two(utc.month)}${two(utc.day)}-'
      '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}-$kind.rstar';
}

RetentionEntry _entry(
  String name, {
  bool isAuto = true,
  bool locked = false,
  bool legacy = false,
}) => RetentionEntry(
  name: name,
  isAuto: isAuto,
  isLocked: locked,
  isLegacy: legacy,
  reference: '/synthetic/$name',
);

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.values);

  final Map<String, String> values;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(values[key] ?? '');
    }
    if (invocation.memberName == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      values[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

Map<String, dynamic> _alipanFile(
  String id,
  String name, {
  String type = 'file',
  int size = 1,
}) => <String, dynamic>{
  'file_id': id,
  'name': name,
  'size': size,
  'type': type,
  'created_at': '2026-01-01T00:00:00Z',
};

/// 内存版阿里云盘：根目录 / v5 / v5/meta 三个目录，支持列表/创建/删除。
class _MemoryAlipan implements AlipanTransport {
  final Map<String, List<Map<String, dynamic>>> folders =
      <String, List<Map<String, dynamic>>>{
        'folder': <Map<String, dynamic>>[],
        'v5-folder': <Map<String, dynamic>>[],
        'meta-folder': <Map<String, dynamic>>[],
      };
  final List<String> deleted = <String>[];
  int _seq = 0;

  void add(String folderId, Map<String, dynamic> item) {
    folders[folderId]!.add(item);
  }

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return _alipanFile('folder', kAlipanFolderName, type: 'folder');
      }
      if (filePath == kAlipanV5FolderPath) {
        return _alipanFile('v5-folder', kAlipanV5FolderName, type: 'folder');
      }
      if (filePath == kAlipanV5MetaFolderPath) {
        return _alipanFile('meta-folder', 'meta', type: 'folder');
      }
      throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
    }
    if (path.endsWith('/openFile/list')) {
      final parent = '${body['parent_file_id']}';
      return <String, dynamic>{
        'items': folders[parent] ?? const <Map<String, dynamic>>[],
        'next_marker': '',
      };
    }
    if (path.endsWith('/openFile/create')) {
      final parent = '${body['parent_file_id']}';
      final name = '${body['name']}';
      if ('${body['type']}' == 'folder') {
        final id = 'sub-$name';
        folders[id] = <Map<String, dynamic>>[];
        return _alipanFile(id, name, type: 'folder');
      }
      final id = 'file-${++_seq}';
      folders[parent]?.add(
        _alipanFile(id, name, size: body['size'] as int? ?? 1),
      );
      return <String, dynamic>{
        'file_id': id,
        'name': name,
        'size': body['size'] ?? 1,
        'rapid_upload': true,
      };
    }
    if (path.endsWith('/openFile/delete')) {
      final id = '${body['file_id']}';
      deleted.add(id);
      for (final items in folders.values) {
        items.removeWhere((item) => '${item['file_id']}' == id);
      }
      return <String, dynamic>{};
    }
    throw StateError('未处理：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

class _FakeWebDav implements WebDavBackend {
  List<CloudFile> root = const <CloudFile>[];
  List<CloudFile> v5 = const <CloudFile>[];
  List<CloudFile> meta = const <CloudFile>[];
  final List<String> deletedFiles = <String>[];
  final List<String> deletedMeta = <String>[];
  final Map<String, String> metaContents = <String, String>{};
  Object? listRootError;
  Object? listV5Error;
  Object? listV5MetaError;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<List<CloudFile>> listBackupFiles() async {
    if (listRootError != null) throw listRootError!;
    return root;
  }

  @override
  Future<List<CloudFile>> listV5BackupFiles() async {
    if (listV5Error != null) throw listV5Error!;
    return v5;
  }

  @override
  Future<List<CloudFile>> listV5MetaFiles() async {
    if (listV5MetaError != null) throw listV5MetaError!;
    return meta.map((file) => file).toList(growable: false);
  }

  @override
  Future<void> deleteFile(String fileId) async {
    deletedFiles.add(fileId);
  }

  @override
  Future<void> deleteV5MetaFile(String name) async {
    deletedMeta.add(name);
    meta = meta.where((file) => file.name != name).toList();
  }

  @override
  Future<CloudFile> writeV5MetaText({
    required String name,
    required String content,
  }) async {
    metaContents[name] = content;
    final file = CloudFile(
      fileId: 'v5/meta/$name',
      name: name,
      size: content.length,
    );
    meta = <CloudFile>[...meta.where((f) => f.name != name), file];
    return file;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('纯算法 planBackupRetention', () {
    test('按份数 N：只从自动未锁定非存量池取，时间戳倒序、同秒按完整名', () {
      final entries = <RetentionEntry>[
        _entry(_autoName(1, 5), isAuto: false), // manual 最新
        _entry('rstar-phone-a1b2-20260106-000000-auto.rstar', locked: true),
        _entry(
          'rstar-backup-20260107-000000.rstar',
          isAuto: false,
          legacy: true,
        ),
        _entry(_autoName(1, 1)),
        _entry(_autoName(1, 2)),
        _entry(_autoName(1, 3, device: 'alpha')),
        _entry(_autoName(1, 3, device: 'beta')),
        _entry(_autoName(1, 4)),
      ];
      final plan = planBackupRetention(
        entries: entries,
        mode: BackupRetentionMode.count,
        count: 2,
        days: 30,
        nowMs: DateTime.utc(2026, 1, 8).millisecondsSinceEpoch,
      );
      // 自动池倒序：0104 > 0103(beta) > 0103(alpha) > 0102 > 0101。
      expect(plan.autoPool.map((e) => e.name).toList(), <String>[
        _autoName(1, 4),
        _autoName(1, 3, device: 'beta'),
        _autoName(1, 3, device: 'alpha'),
        _autoName(1, 2),
        _autoName(1, 1),
      ]);
      expect(plan.deleteNames, <String>{
        _autoName(1, 3, device: 'alpha'),
        _autoName(1, 2),
        _autoName(1, 1),
      });
      // 手动、锁定、存量旧文件永不在删除集。
      for (final protected in <String>[
        _autoName(1, 5),
        'rstar-phone-a1b2-20260106-000000-auto.rstar',
        'rstar-backup-20260107-000000.rstar',
      ]) {
        expect(plan.deleteNames, isNot(contains(protected)));
      }
    });

    test('同秒冲突名按 collisionIndex 排序：留 N=1 保留 -1 新包，删除无后缀旧包', () {
      const base = 'rstar-phone-a1b2-20260105-000000-auto';
      final one = planBackupRetention(
        entries: <RetentionEntry>[
          _entry('$base.rstar'),
          _entry('$base-1.rstar'),
        ],
        mode: BackupRetentionMode.count,
        count: 1,
        days: 30,
        nowMs: DateTime.utc(2026, 1, 6).millisecondsSinceEpoch,
      );
      expect(one.autoPool.map((e) => e.name).toList(), <String>[
        '$base-1.rstar',
        '$base.rstar',
      ]);
      expect(one.keep.map((e) => e.name).toList(), <String>['$base-1.rstar']);
      expect(one.deleteNames, <String>{'$base.rstar'});

      // 多个冲突序号时数值最大的最新，旧字典序会把 -2 排到最旧或反删新包。
      final multi = planBackupRetention(
        entries: <RetentionEntry>[
          _entry('$base.rstar'),
          _entry('$base-1.rstar'),
          _entry('$base-2.rstar'),
        ],
        mode: BackupRetentionMode.count,
        count: 1,
        days: 30,
        nowMs: DateTime.utc(2026, 1, 6).millisecondsSinceEpoch,
      );
      expect(multi.autoPool.map((e) => e.name).toList(), <String>[
        '$base-2.rstar',
        '$base-1.rstar',
        '$base.rstar',
      ]);
      expect(multi.keep.map((e) => e.name).toList(), <String>['$base-2.rstar']);
      expect(multi.deleteNames, <String>{'$base.rstar', '$base-1.rstar'});
    });

    test('按天数 D：窗口内 + 自动池保底 3，不拿手动/锁定/存量充数', () {
      final now = DateTime.utc(2026, 2, 15).millisecondsSinceEpoch;
      final entries = <RetentionEntry>[
        _entry('rstar-phone-a1b2-20250101-000000-auto.rstar', locked: true),
        _entry('rstar-20250102-000000.rstar', isAuto: false, legacy: true),
        _entry('rstar-phone-a1b2-20250201-000000-auto.rstar', isAuto: false),
        _entry(_stampName(DateTime.utc(2026, 1, 1))),
        _entry(_stampName(DateTime.utc(2026, 1, 10))),
        _entry(_stampName(DateTime.utc(2026, 1, 20))),
        _entry(_stampName(DateTime.utc(2026, 2, 1))),
        _entry(_stampName(DateTime.utc(2026, 2, 14))),
      ];
      final plan = planBackupRetention(
        entries: entries,
        mode: BackupRetentionMode.days,
        count: 10,
        days: 7,
        nowMs: now,
      );
      // 窗口 7 天内只有 2/14；保底 3 取自动池最新三份 2/14、2/1、1/20。
      expect(plan.deleteNames, <String>{
        _stampName(DateTime.utc(2026, 1, 10)),
        _stampName(DateTime.utc(2026, 1, 1)),
      });
      // 自动池不足 3 份时全部保留；手动/锁定/存量不补足保底名额。
      final small = planBackupRetention(
        entries: <RetentionEntry>[
          _entry(_stampName(DateTime.utc(2025, 1, 1))),
          _entry(_stampName(DateTime.utc(2025, 1, 2))),
          _entry('rstar-phone-a1b2-20240101-000000-auto.rstar', locked: true),
          _entry('rstar-phone-a1b2-20240201-000000-auto.rstar', isAuto: false),
          _entry('rstar-20240101-000000.rstar', isAuto: false, legacy: true),
        ],
        mode: BackupRetentionMode.days,
        count: 10,
        days: 7,
        nowMs: now,
      );
      expect(small.delete, isEmpty);
    });

    test('±24h 时钟漂移：按文件时间戳与窗口判定，最新 3 份始终保底', () {
      final base = DateTime.utc(2026, 3, 10, 12).millisecondsSinceEpoch;
      final newest = DateTime.utc(2026, 3, 9, 12);
      final second = DateTime.utc(2026, 3, 8, 12);
      final third = DateTime.utc(2026, 3, 7, 12);
      final fourth = DateTime.utc(2026, 3, 6, 12);
      final oldest = DateTime.utc(2026, 2, 9);
      final entries = <RetentionEntry>[
        _entry(_stampName(newest)),
        _entry(_stampName(second)),
        _entry(_stampName(third)),
        _entry(_stampName(fourth)),
        _entry(_stampName(oldest)),
        _entry(_stampName(newest, kind: 'manual'), isAuto: false),
        RetentionEntry(
          name: 'rstar-phone-a1b2-20260201-000000-auto.rstar',
          isAuto: true,
          isLocked: true,
          isLegacy: false,
          reference: '/synthetic/locked',
        ),
        _entry('rstar-backup-20250101-000000.rstar', legacy: true),
      ];
      Set<String> deletedAt(int nowMs) => planBackupRetention(
        entries: entries,
        mode: BackupRetentionMode.days,
        count: 10,
        days: 30,
        nowMs: nowMs,
      ).deleteNames;

      // 基准与时钟慢 24h：全部自动项都在 30 天窗口内，不删除任何文件。
      expect(deletedAt(base), isEmpty);
      final slower = base - 24 * 3600 * 1000;
      expect(deletedAt(slower), isEmpty);
      // 时钟快 24h：最旧项超出窗口，其余仍在窗口内，故只删最旧 1 份。
      final faster = base + 24 * 3600 * 1000;
      expect(deletedAt(faster), <String>{_stampName(oldest)});
      // 最新 3 份在三种时钟下均被保留。
      for (final nowMs in <int>[base, slower, faster]) {
        final plan = planBackupRetention(
          entries: entries,
          mode: BackupRetentionMode.days,
          count: 10,
          days: 30,
          nowMs: nowMs,
        );
        final kept = plan.keep.map((e) => e.name).toSet();
        expect(
          kept,
          containsAll(<String>[
            _stampName(newest),
            _stampName(second),
            _stampName(third),
          ]),
        );
        expect(
          plan.deleteNames,
          isNot(contains(_stampName(newest, kind: 'manual'))),
        );
        expect(
          plan.deleteNames,
          isNot(contains('rstar-phone-a1b2-20260201-000000-auto.rstar')),
        );
        expect(
          plan.deleteNames,
          isNot(contains('rstar-backup-20250101-000000.rstar')),
        );
      }
    });
  });

  group('目标实现', () {
    test(
      'LocalRetentionTarget：meta/<base>.lock 锁定、删除同步清 sidecar、旧 .db 保护',
      () async {
        final dir = await Directory.systemTemp.createTemp('rstar-retention-');
        addTearDown(() async {
          try {
            if (await dir.exists()) await dir.delete(recursive: true);
          } catch (_) {}
        });
        final autoNames = <String>[
          for (var day = 1; day <= 5; day++) _autoName(1, day),
        ];
        for (var i = 0; i < autoNames.length; i++) {
          File('${dir.path}/${autoNames[i]}').writeAsBytesSync(<int>[i]);
        }
        final manual = _autoName(1, 6, kind: 'manual');
        final legacy = 'rstar-backup-20250101-000000.rstar';
        final oldDb = 'rstar-20250101-000000.db';
        for (final name in <String>[manual, legacy, oldDb]) {
          File('${dir.path}/$name').writeAsBytesSync(<int>[1]);
        }
        final scoped = LocalRetentionTarget(dir.path);
        final before = await scoped.listEntries();
        final oldestAuto = before.firstWhere((e) => e.name == autoNames.first);
        await scoped.setLocked(oldestAuto, true);
        final lockFile = File(
          '${dir.path}${Platform.pathSeparator}meta'
          '${Platform.pathSeparator}${oldestAuto.baseName}.lock',
        );
        expect(lockFile.existsSync(), isTrue);
        // meta sidecar 不进备份条目。
        expect(
          (await scoped.listEntries()).any((e) => e.name.endsWith('.lock')),
          isFalse,
        );
        // 为将被删的 A2 写一个 meta sidecar，删除时应同步清除。
        final metaDir = Directory('${dir.path}${Platform.pathSeparator}meta');
        final a2 = before.firstWhere((e) => e.name == autoNames[1]);
        final a2Meta = File(
          '${metaDir.path}${Platform.pathSeparator}${a2.baseName}.meta.json',
        );
        a2Meta.writeAsStringSync('{}');

        final result = await RetentionEngine.sweep(
          target: scoped,
          settings: const BackupSettings(retentionCount: 2),
          nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
        );

        // 自动池 = A5,A4,A3,A2（A1 已锁定被排除），留 A5/A4，删 A3/A2。
        expect(result.deleted.toSet(), <String>{autoNames[2], autoNames[1]});
        expect(File('${dir.path}/${autoNames[4]}').existsSync(), isTrue);
        expect(File('${dir.path}/${autoNames[3]}').existsSync(), isTrue);
        expect(File('${dir.path}/${autoNames[2]}').existsSync(), isFalse);
        expect(File('${dir.path}/${autoNames[1]}').existsSync(), isFalse);
        expect(a2Meta.existsSync(), isFalse, reason: '删除备份同步删 meta sidecar');
        expect(File('${dir.path}/${autoNames[0]}').existsSync(), isTrue);
        expect(lockFile.existsSync(), isTrue);
        expect(File('${dir.path}/$manual').existsSync(), isTrue);
        expect(File('${dir.path}/$legacy').existsSync(), isTrue);
        expect(File('${dir.path}/$oldDb').existsSync(), isTrue);
        // 拒绝直接删受保护条目。
        final lockedAuto = (await scoped.listEntries()).firstWhere(
          (e) => e.name == oldestAuto.name,
        );
        expect(lockedAuto.isLocked, isTrue);
        await expectLater(scoped.deleteEntry(lockedAuto), throwsStateError);

        // 解锁后再次清理：A1 回到自动池并因超出 2 份被删，lock 同步消失。
        await scoped.setLocked(oldestAuto, false);
        expect(lockFile.existsSync(), isFalse);
        final second = await RetentionEngine.sweep(
          target: scoped,
          settings: const BackupSettings(retentionCount: 2),
          nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
        );
        expect(second.deleted, <String>[autoNames[0]]);
        expect(File('${dir.path}/${autoNames[0]}').existsSync(), isFalse);
        expect(scoped.targetId, 'local');
      },
    );

    test('AlipanRetentionTarget：锁定写 v5/meta/<base>.lock、min-app-version 不覆盖、只删 v5 自动池', () async {
      useNetworkGateForTest();
      final configs = <String, String>{
        kAlipanDriveId: 'drive',
        kAlipanFolderId: 'folder',
      };
      RustLib.initMock(api: _FakeConfigApi(configs));
      addTearDown(RustLib.dispose);
      AlipanClient.debugConfigs = <String, String>{
        kAlipanAccessToken: 'token',
        kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
      };
      addTearDown(AlipanClient.resetAuthDebugForTest);
      final transport = _MemoryAlipan();
      AlipanClient.debugTransport = transport;
      // 旧根目录存量。
      transport.add(
        'folder',
        _alipanFile('root-db', 'rstar-20250101-000000.db'),
      );
      transport.add(
        'folder',
        _alipanFile('root-rstar', 'rstar-backup-20250101-000000.rstar'),
      );
      // v5 自动池 4 份 + 手动 + 存量。
      for (var day = 1; day <= 4; day++) {
        transport.add('v5-folder', _alipanFile('v5-a$day', _autoName(1, day)));
      }
      transport.add(
        'v5-folder',
        _alipanFile('v5-manual', _autoName(1, 5, kind: 'manual')),
      );
      transport.add('v5-folder', _alipanFile('v5-legacy', 'v5-legacy.rstar'));
      const target = AlipanRetentionTarget();
      await target.writeMinAppVersionIfAbsent('9.9.9');
      expect(
        transport.folders['meta-folder']!.map((f) => f['name']),
        contains('min-app-version.json'),
      );
      await target.writeMinAppVersionIfAbsent('1.0.0');
      final minApp = transport.folders['meta-folder']!
          .where((f) => f['name'] == 'min-app-version.json')
          .toList();
      expect(minApp, hasLength(1), reason: '已有 min-app-version 不覆盖');

      final entries = await target.listEntries();
      final locked = entries.firstWhere((e) => e.name == _autoName(1, 1));
      await target.setLocked(locked, true);
      expect(
        transport.folders['meta-folder']!.map((f) => f['name']),
        contains('${locked.baseName}.lock'),
      );
      final replay = await target.listEntries();
      expect(
        replay.firstWhere((e) => e.name == _autoName(1, 1)).isLocked,
        isTrue,
      );
      final result = await RetentionEngine.sweep(
        target: target,
        settings: const BackupSettings(retentionCount: 2),
        nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
      );
      // A1 锁定排除；自动池 A4,A3,A2 → 留 A4,A3，删 A2。
      expect(result.deleted, <String>[_autoName(1, 2)]);
      expect(transport.deleted, <String>['v5-a2']);
      expect(transport.folders['folder']!.length, 2, reason: '旧根目录存量不删');
      expect(transport.folders['v5-folder']!.length, 5);
    });

    test('WebDavRetentionTarget：v5 自动池/锁定 sidecar，旧根目录与手动受保护', () async {
      final fake = _FakeWebDav();
      fake.root = const <CloudFile>[
        CloudFile(fileId: 'root-db', name: 'rstar-20250101-000000.db', size: 1),
        CloudFile(
          fileId: 'root-rstar',
          name: 'rstar-backup-20250101-000000.rstar',
          size: 1,
        ),
      ];
      fake.v5 = <CloudFile>[
        for (var day = 1; day <= 4; day++)
          CloudFile(
            fileId: 'v5-a$day',
            name: _autoName(1, day),
            size: 1,
            etag: '"e$day"',
          ),
        CloudFile(
          fileId: 'v5-manual',
          name: _autoName(1, 5, kind: 'manual'),
          size: 1,
        ),
        CloudFile(fileId: 'v5-legacy', name: 'v5-legacy.rstar', size: 1),
      ];
      final target = WebDavRetentionTarget(fake);
      final entries = await target.listEntries();
      final locked = entries.firstWhere((e) => e.name == _autoName(1, 1));
      await target.setLocked(locked, true);
      expect(fake.metaContents.keys, contains('${locked.baseName}.lock'));
      await target.writeMinAppVersionIfAbsent('9.9.9');
      expect(fake.metaContents.keys, contains(kBackupMinAppVersionFileName));
      // 已有 min-app-version 不再重写。
      fake.meta = <CloudFile>[...fake.meta];
      await target.writeMinAppVersionIfAbsent('1.0.0');
      expect(
        fake.metaContents[kBackupMinAppVersionFileName],
        contains('9.9.9'),
      );

      final replay = await target.listEntries();
      expect(
        replay.firstWhere((e) => e.name == _autoName(1, 1)).isLocked,
        isTrue,
      );
      final result = await RetentionEngine.sweep(
        target: target,
        settings: const BackupSettings(retentionCount: 2),
        nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
      );
      expect(result.deleted, <String>[_autoName(1, 2)]);
      expect(fake.deletedFiles, <String>['v5-a2']);
      final deletedBase = _autoName(
        1,
        2,
      ).substring(0, _autoName(1, 2).length - 6);
      expect(fake.deletedMeta, contains('$deletedBase.lock'));
      expect(fake.deletedMeta, contains('$deletedBase.meta.json'));
      expect(fake.deletedMeta, isNot(contains('${locked.baseName}.lock')));
      expect(
        fake.deletedFiles,
        isNot(
          contains(anyOf('root-db', 'root-rstar', 'v5-manual', 'v5-legacy')),
        ),
      );
      expect(target.targetId, 'webdav');
    });

    test('WebDavRetentionTarget：meta/v5/旧根列表失败 fail-closed，零删除且不重写 min-app-version', () async {
      final fake = _FakeWebDav();
      final lockedName = _autoName(1, 1);
      final lockedBase = lockedName.substring(0, lockedName.length - 6);
      fake.root = const <CloudFile>[
        CloudFile(fileId: 'root-db', name: 'rstar-20250101-000000.db', size: 1),
      ];
      fake.v5 = <CloudFile>[
        for (var day = 1; day <= 4; day++)
          CloudFile(fileId: 'v5-a$day', name: _autoName(1, day), size: 1),
      ];
      fake.meta = <CloudFile>[
        CloudFile(
          fileId: 'v5/meta/$lockedBase.lock',
          name: '$lockedBase.lock',
          size: 1,
        ),
      ];
      final target = WebDavRetentionTarget(fake);

      // meta 列表失败：无法确认锁定集合时必须抛错，不能删任何自动备份。
      fake.listV5MetaError = StateError('meta list failed');
      await expectLater(
        RetentionEngine.sweep(
          target: target,
          settings: const BackupSettings(retentionCount: 2),
          nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
        ),
        throwsA(isA<StateError>()),
      );
      expect(fake.deletedFiles, isEmpty);
      expect(fake.deletedMeta, isEmpty);
      expect(fake.v5.map((f) => f.name), contains(lockedName));
      await expectLater(
        target.writeMinAppVersionIfAbsent('9.9.9'),
        throwsA(isA<StateError>()),
      );
      expect(
        fake.metaContents.containsKey(kBackupMinAppVersionFileName),
        isFalse,
      );

      // v5 列表失败：不得把空结果当完整集合去清理旧根。
      fake.listV5MetaError = null;
      fake.listV5Error = StateError('v5 list failed');
      await expectLater(
        RetentionEngine.sweep(
          target: target,
          settings: const BackupSettings(retentionCount: 2),
          nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
        ),
        throwsA(isA<StateError>()),
      );
      expect(fake.deletedFiles, isEmpty);

      // 旧根列表失败同样 fail-closed。
      fake.listV5Error = null;
      fake.listRootError = StateError('root list failed');
      await expectLater(
        RetentionEngine.sweep(
          target: target,
          settings: const BackupSettings(retentionCount: 2),
          nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
        ),
        throwsA(isA<StateError>()),
      );
      expect(fake.deletedFiles, isEmpty);
    });
  });
}
