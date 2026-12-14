// 「包含加密备份包」开关对统一上传管线的作用：'1' 带最新加密 `.rstar`，
// '0' 只传 `.db` 快照。
//
// 网络层用 fake transport、configs/备份生成用 RustLib mock、目录用
// path_provider 方法通道指向临时根：不联网、不碰生产默认路径。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const String _snapshotName = 'rstar-20260101-000000.db';
const String _bundleName = 'rstar-20260101-000000.rstar';

class _FakeConfigApi implements RustLibApi {
  _FakeConfigApi(this.values);

  final Map<String, String> values;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(values[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      values[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiCreateBackup) {
      final dir = invocation.namedArguments[#dir] as String;
      final path = '$dir/$_snapshotName';
      return File(path)
          .writeAsBytes(<int>[1, 2, 3, 4], flush: true)
          .then(
            (_) => BackupFileDto(
              path: path,
              name: _snapshotName,
              sizeBytes: 4,
              createdMs: 0,
              detailCount: 0,
              amountSumCents: 0,
              schemaVersion: 1,
              valid: true,
              legacy: false,
            ),
          );
    }
    if (name == #crateApiRstarPackageEncrypted) {
      // 测试根里的 `.rstar` 由用例明确当作加密包。
      return Future<bool>.value(true);
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeTransport implements AlipanTransport {
  final List<String> created = <String>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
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
      return <String, dynamic>{
        'items': <Map<String, dynamic>>[],
        'next_marker': '',
      };
    }
    if (path.endsWith('/openFile/create')) {
      final name = '${body['name']}';
      created.add(name);
      return <String, dynamic>{
        'file_id': 'id-$name',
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
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory backupDir;
  late Map<String, String> configs;
  late _FakeTransport transport;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('rstar-include-bundle-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (call) async {
          switch (call.method) {
            case 'getTemporaryDirectory':
            case 'getExternalStorageDirectory':
            case 'getApplicationSupportDirectory':
              return root.path;
          }
          return null;
        });
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() async {
    // `BackupService` 缓存备份目录，所以根不变、只清空其内容。
    backupDir = Directory('${root.path}/$kBackupDirName');
    if (await backupDir.exists()) await backupDir.delete(recursive: true);
    await backupDir.create(recursive: true);
    configs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'folder',
      kAlipanKeep: '5',
    };
    RustLib.initMock(api: _FakeConfigApi(configs));
    AlipanClient.debugConfigs = <String, String>{
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };
    transport = _FakeTransport();
    AlipanClient.debugTransport = transport;
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('开关为 1：带上最新加密 .rstar', () async {
    await File('${backupDir.path}/$_bundleName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '1';

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, _bundleName);
    expect(transport.created, <String>[_snapshotName, _bundleName]);
  });

  test('开关为 0：只传 .db 快照，不碰加密包', () async {
    await File('${backupDir.path}/$_bundleName').writeAsBytes(<int>[9]);
    configs[kCloudIncludeBundleKey] = '0';

    final outcome = await BackupService.uploadLatest();

    expect(outcome.snapshotName, _snapshotName);
    expect(outcome.bundleName, isNull);
    expect(transport.created, <String>[_snapshotName]);
  });
}
