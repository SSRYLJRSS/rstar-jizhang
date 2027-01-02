// 云端保留策略（B3b）：只清理 `v5/` 自动池；手动、锁定、存量旧文件与旧根目录
// 永不自动删除，删除主文件时成对清理 `v5/meta` sidecar。
//
// 网络层用 fake transport，configs 用 RustLib mock；不联网、不登录真实账号。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/retention_engine.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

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

class _RecordingTransport implements AlipanTransport {
  _RecordingTransport(this.handler);

  final Future<Map<String, dynamic>> Function(
    String path,
    Map<String, dynamic> body,
  )
  handler;
  final List<String> posts = <String>[];
  final List<String> deleted = <String>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) {
    posts.add(path);
    if (path.endsWith('/openFile/delete')) {
      deleted.add('${body['file_id']}');
    }
    return handler(path, body);
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

Map<String, dynamic> _file(
  String id,
  String name, {
  required String createdAt,
  int size = 1,
  String type = 'file',
}) => <String, dynamic>{
  'file_id': id,
  'name': name,
  'size': size,
  'type': type,
  'created_at': createdAt,
};

void main() {
  late Map<String, String> configs;
  late _RecordingTransport transport;

  void installTransport({
    required List<Map<String, dynamic>> root,
    required List<Map<String, dynamic>> v5,
    required List<Map<String, dynamic>> meta,
  }) {
    transport = _RecordingTransport((path, body) async {
      if (path.endsWith('/openFile/get_by_path')) {
        final filePath = '${body['file_path']}';
        if (filePath == '/$kAlipanFolderName') {
          return _file(
            'folder',
            kAlipanFolderName,
            createdAt: '',
            type: 'folder',
          );
        }
        if (filePath == kAlipanV5FolderPath) {
          return _file(
            'v5-folder',
            kAlipanV5FolderName,
            createdAt: '',
            type: 'folder',
          );
        }
        if (filePath == kAlipanV5MetaFolderPath) {
          return _file('meta-folder', 'meta', createdAt: '', type: 'folder');
        }
        throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
      }
      if (path.endsWith('/openFile/list')) {
        final parent = '${body['parent_file_id']}';
        final List<Map<String, dynamic>> items = switch (parent) {
          'folder' => root,
          'v5-folder' => v5,
          'meta-folder' => meta,
          _ => const <Map<String, dynamic>>[],
        };
        return <String, dynamic>{'items': items, 'next_marker': ''};
      }
      if (path.endsWith('/openFile/delete')) {
        return <String, dynamic>{};
      }
      throw StateError('未处理的请求：$path');
    });
    AlipanClient.debugTransport = transport;
  }

  List<Map<String, dynamic>> buildRoot() => <Map<String, dynamic>>[
    _file(
      'db-new-id',
      'rstar-20260103-000000.db',
      createdAt: '2026-01-03T00:00:00Z',
    ),
    _file(
      'db-mid-id',
      'rstar-20260102-000000.db',
      createdAt: '2026-01-02T00:00:00Z',
    ),
    _file(
      'db-old-id',
      'rstar-20260101-000000.db',
      createdAt: '2026-01-01T00:00:00Z',
    ),
    _file(
      'bundle-new-id',
      'rstar-backup-20260103-000000.rstar',
      createdAt: '2026-01-03T01:00:00Z',
    ),
    _file(
      'bundle-mid-id',
      'rstar-backup-20260102-000000.rstar',
      createdAt: '2026-01-02T01:00:00Z',
    ),
    _file(
      'bundle-old-id',
      'rstar-backup-20260101-000000.rstar',
      createdAt: '2026-01-01T01:00:00Z',
    ),
  ];

  List<Map<String, dynamic>> buildV5() => <Map<String, dynamic>>[
    _file(
      'v5-a1',
      'rstar-phone-a1b2-20260101-000000-auto.rstar',
      createdAt: '2026-01-01T00:00:00Z',
    ),
    _file(
      'v5-a2',
      'rstar-phone-a1b2-20260102-000000-auto.rstar',
      createdAt: '2026-01-02T00:00:00Z',
    ),
    _file(
      'v5-a3',
      'rstar-phone-a1b2-20260103-000000-auto.rstar',
      createdAt: '2026-01-03T00:00:00Z',
    ),
    _file(
      'v5-a4',
      'rstar-phone-a1b2-20260104-000000-auto.rstar',
      createdAt: '2026-01-04T00:00:00Z',
    ),
    _file(
      'v5-manual',
      'rstar-phone-a1b2-20260105-000000-manual.rstar',
      createdAt: '2026-01-05T00:00:00Z',
    ),
    _file('v5-legacy', 'v5-legacy.rstar', createdAt: '2026-01-06T00:00:00Z'),
  ];

  setUp(() {
    useNetworkGateForTest();
    configs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
    };
    RustLib.initMock(api: _FakeConfigApi(configs));
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('阿里云盘保留清理只清理 v5 自动池：锁定/手动/存量/旧根目录全部受保护', () async {
    installTransport(
      root: buildRoot(),
      v5: buildV5(),
      meta: <Map<String, dynamic>>[
        _file(
          'meta-a1',
          'rstar-phone-a1b2-20260101-000000-auto.meta.json',
          createdAt: '2026-01-01T00:00:01Z',
        ),
        _file(
          'meta-a2-lock',
          'rstar-phone-a1b2-20260102-000000-auto.lock',
          createdAt: '2026-01-02T00:00:01Z',
        ),
      ],
    );

    await RetentionEngine.sweep(
      target: const AlipanRetentionTarget(),
      settings: const BackupSettings(retentionCount: 2),
      nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
    );

    // 自动池排除锁定 A2 后为 [A4, A3, A1]，保留前 2 份，只删 A1 + 其 meta sidecar。
    expect(transport.deleted.toSet(), <String>{'v5-a1', 'meta-a1'});
    for (final protected in <String>[
      'v5-a2',
      'v5-a3',
      'v5-a4',
      'v5-manual',
      'v5-legacy',
      'db-old-id',
      'bundle-old-id',
      'meta-a2-lock',
    ]) {
      expect(transport.deleted, isNot(contains(protected)));
    }
  });

  test('旧根目录、手动与锁定文件永不自动删除（无可清理自动项零删除）', () async {
    installTransport(
      root: buildRoot(),
      v5: <Map<String, dynamic>>[
        _file(
          'v5-manual',
          'rstar-phone-a1b2-20260105-000000-manual.rstar',
          createdAt: '2026-01-05T00:00:00Z',
        ),
        _file(
          'v5-a2',
          'rstar-phone-a1b2-20260102-000000-auto.rstar',
          createdAt: '2026-01-02T00:00:00Z',
        ),
        _file(
          'v5-legacy',
          'v5-legacy.rstar',
          createdAt: '2026-01-01T00:00:00Z',
        ),
      ],
      meta: <Map<String, dynamic>>[
        _file(
          'meta-a2-lock',
          'rstar-phone-a1b2-20260102-000000-auto.lock',
          createdAt: '2026-01-02T00:00:01Z',
        ),
      ],
    );

    await RetentionEngine.sweep(
      target: const AlipanRetentionTarget(),
      settings: const BackupSettings(retentionCount: 1),
      nowMs: DateTime.utc(2026, 1, 10).millisecondsSinceEpoch,
    );

    expect(transport.deleted, isEmpty);
  });
}
