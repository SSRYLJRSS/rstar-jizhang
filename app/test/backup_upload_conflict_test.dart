// 统一上传管线的 `refuse` 同名处理（v2 §5）：同大小跳过、不同大小 `-N` 重传。
//
// 网络层用 fake transport，configs 用 RustLib mock；不联网、不写真实备份目录。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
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

class _UploadTransport implements AlipanTransport {
  _UploadTransport({required this.existingSize});

  /// 云端已存在同名文件的大小（null = 不存在）。
  final int? existingSize;
  final List<String> createNames = <String>[];
  int listCalls = 0;

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/openFile/get_by_path')) {
      if ('${body['file_path']}' == '/$kAlipanFolderName') {
        return <String, dynamic>{
          'file_id': 'folder',
          'name': kAlipanFolderName,
          'type': 'folder',
          'size': 0,
          'created_at': '',
        };
      }
      throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
    }
    if (path.endsWith('/openFile/list')) {
      listCalls++;
      final size = existingSize;
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[
          if (size != null)
            <String, dynamic>{
              'file_id': 'existing-id',
              'name': 'rstar-20260101-000000.db',
              'size': size,
              'type': 'file',
              'created_at': '2026-01-01T00:00:00Z',
            },
        ],
        'next_marker': '',
      };
    }
    if (path.endsWith('/openFile/create')) {
      final name = '${body['name']}';
      createNames.add(name);
      // 原名撞名；`-1` 新名可上传。
      if (name == 'rstar-20260101-000000.db') {
        throw AlipanException('同名', statusCode: 409, code: 'FileAlreadyExists');
      }
      return <String, dynamic>{
        'file_id': 'uploaded-id',
        'name': name,
        'size': body['size'],
        'rapid_upload': true,
      };
    }
    throw StateError('未处理的请求：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  late Directory temp;
  late File file;

  setUp(() async {
    useNetworkGateForTest();
    temp = await Directory.systemTemp.createTemp('rstar-upload-conflict-');
    file = File('${temp.path}/rstar-20260101-000000.db');
    await file.writeAsBytes(<int>[1, 2, 3, 4, 5], flush: true);
    RustLib.initMock(
      api: _FakeConfigApi(<String, String>{
        kAlipanDriveId: 'drive',
        kAlipanFolderId: 'folder',
      }),
    );
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };
  });

  tearDown(() async {
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('同名且同大小：视为已上传，不重传也不改名', () async {
    final transport = _UploadTransport(existingSize: 5);
    AlipanClient.debugTransport = transport;

    final uploaded = await BackupService.uploadRefuse(
      file,
      'rstar-20260101-000000.db',
      '.db',
    );

    expect(uploaded.fileId, 'existing-id');
    expect(uploaded.name, 'rstar-20260101-000000.db');
    expect(transport.createNames, <String>['rstar-20260101-000000.db']);
    expect(transport.listCalls, 1);
  });

  test('同名但不同大小：用 -1 新名重传，绝不覆盖原文件', () async {
    final transport = _UploadTransport(existingSize: 999);
    AlipanClient.debugTransport = transport;

    final uploaded = await BackupService.uploadRefuse(
      file,
      'rstar-20260101-000000.db',
      '.db',
    );

    expect(uploaded.name, 'rstar-20260101-000000-1.db');
    expect(transport.createNames, <String>[
      'rstar-20260101-000000.db',
      'rstar-20260101-000000-1.db',
    ]);
    // 只有「先查」一次；改名后直接上传，不再多查。
    expect(transport.listCalls, 1);
  });
}
