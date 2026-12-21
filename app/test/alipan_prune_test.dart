// 云端保留策略单测（P0）：`.db` 与 `.rstar` 分池、成对删 meta、旧目录只读不参与。
//
// 网络层用 fake transport，configs 用 RustLib mock；不联网、不登录真实账号。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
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
        if (filePath == '/$kAlipanLegacyFolderName') {
          return _file(
            'legacy-folder',
            kAlipanLegacyFolderName,
            createdAt: '',
            type: 'folder',
          );
        }
        if (filePath ==
            '/$kAlipanFolderName/meta/rstar-20260101-000000.meta.json') {
          return _file(
            'meta-old-id',
            'rstar-20260101-000000.meta.json',
            createdAt: '2026-01-01T00:00:00Z',
          );
        }
        throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
      }
      if (path.endsWith('/openFile/list')) {
        final parent = '${body['parent_file_id']}';
        if (parent == 'folder') {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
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
            ],
            'next_marker': '',
          };
        }
        if (parent == 'legacy-folder') {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              _file(
                'legacy-db-id',
                'rstar-20251231-000000.db',
                createdAt: '2025-12-31T00:00:00Z',
              ),
            ],
            'next_marker': '',
          };
        }
        return <String, dynamic>{'items': const <dynamic>[], 'next_marker': ''};
      }
      if (path.endsWith('/openFile/delete')) {
        return <String, dynamic>{};
      }
      throw StateError('未处理的请求：$path');
    });
    AlipanClient.debugTransport = transport;
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('prune 分池保留：快照与加密包各留 keep 份，旧目录永不删除', () async {
    await AlipanClient.prune(2);

    // 两池各自只删最旧的 1 份；删除旧 .db 时成对删 meta。
    expect(transport.deleted.toSet(), <String>{
      'db-old-id',
      'bundle-old-id',
      'meta-old-id',
    });
    // 旧品牌目录（仅只读并入）不参与计数，也绝不删除。
    expect(transport.deleted, isNot(contains('legacy-db-id')));
    // 新目录里保留的 2+2 份不被误删。
    expect(transport.deleted, isNot(contains('db-new-id')));
    expect(transport.deleted, isNot(contains('bundle-new-id')));
  });

  test('prune(0) 不发起任何云端请求', () async {
    await AlipanClient.prune(0);
    expect(transport.posts, isEmpty);
  });
}
