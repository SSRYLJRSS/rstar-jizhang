// B3a：AlipanCloud 接入 BackupRemoteBackend 统一契约（假传输，不联网）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/alipan_cloud.dart';
import 'package:rstar_flutter/src/cloud/backup_remote_backend.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';

import 'support/network_gate_test_support.dart';

class _FakeTransport implements AlipanTransport {
  _FakeTransport(this.onPost);

  final Future<Map<String, dynamic>> Function(
    String path,
    Map<String, dynamic> body,
  )
  onPost;
  final List<String> posts = <String>[];
  final List<Map<String, dynamic>> bodies = <Map<String, dynamic>>[];
  final List<(String, int, int)> puts = <(String, int, int)>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) {
    posts.add(path);
    bodies.add(body);
    return onPost(path, body);
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {
    puts.add((url, start, length));
  }
}

void main() {
  late Directory temp;
  late _FakeTransport transport;
  late AlipanCloud cloud;

  Map<String, dynamic> file(
    String id,
    String name, {
    int size = 1,
    String type = 'file',
    String createdAt = '2027-01-02T00:00:00Z',
  }) => <String, dynamic>{
    'file_id': id,
    'name': name,
    'size': size,
    'type': type,
    'created_at': createdAt,
  };

  setUp(() async {
    useNetworkGateForTest();
    temp = await Directory.systemTemp.createTemp('alipan_backend_');
    transport = _FakeTransport((path, body) async {
      if (path.endsWith('/openFile/get_by_path')) {
        final target = '${body['file_path']}';
        if (target == '/R星记账备份/v5') {
          return file('v5-folder', 'v5', type: 'folder');
        }
        if (target == '/R星记账备份/v5/rstar-a.rstar') {
          return file('v5-file-id', 'rstar-a.rstar', size: 5);
        }
        throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
      }
      if (path.endsWith('/openFile/create')) {
        final name = '${body['name']}';
        if (name == 'conflict.rstar') {
          throw AlipanException('同名', statusCode: 409, code: 'AlreadyExists');
        }
        return <String, dynamic>{
          'file_id': 'id-$name',
          'upload_id': 'upload-$name',
          'name': name,
          'size': body['size'],
          'created_at': '2027-01-02T00:00:01Z',
          'part_info_list': <Map<String, dynamic>>[
            <String, dynamic>{'part_number': 1, 'upload_url': 'https://put'},
          ],
        };
      }
      if (path.endsWith('/openFile/complete')) return <String, dynamic>{};
      throw StateError('未处理的请求：$path');
    });
    cloud = AlipanCloud(
      transport: transport,
      token: 't',
      drive: 'd',
      rootFolder: 'root',
      requestInterval: Duration.zero,
      throttleAttempts: 1,
      wait: (_) async {},
    );
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('AlipanCloud 实现 BackupRemoteBackend 与旧接口', () {
    expect(cloud, isA<BackupRemoteBackend>());
    expect(cloud, isA<PhotoCloud>());
    expect(cloud.backendKind, BackupRemoteBackendKind.alipan);
  });

  test('ensureV5Folder 复用既有目录，不重复创建', () async {
    expect(await cloud.ensureV5Folder(), 'v5-folder');
    expect(transport.posts, hasLength(1));
    expect(transport.posts.single, endsWith('/openFile/get_by_path'));
    expect(transport.bodies.single['file_path'], '/R星记账备份/v5');
  });

  test('stat/exists 走 get_by_path 并映射元数据；缺失返回 null/false', () async {
    final meta = await cloud.stat('v5/rstar-a.rstar');
    expect(meta, isNotNull);
    expect(meta!.path, 'v5/rstar-a.rstar');
    expect(meta.name, 'rstar-a.rstar');
    expect(meta.isDirectory, isFalse);
    expect(meta.size, 5);
    expect(meta.createdAt, '2027-01-02T00:00:00Z');
    expect(meta.reference, 'v5-file-id');
    expect(await cloud.exists('v5/rstar-a.rstar'), isTrue);

    final folder = await cloud.stat('v5');
    expect(folder?.isDirectory, isTrue);
    expect(folder?.name, 'v5');
    expect(folder?.reference, 'v5-folder');

    expect(await cloud.stat('missing.bin'), isNull);
    expect(await cloud.exists('missing.bin'), isFalse);
    expect(
      transport.bodies
          .where((b) => b['file_path'] == '/R星记账备份/missing.bin')
          .length,
      2,
    );
  });

  test('uploadV5File 上传到 v5 目录并返回 CloudFile；冲突映射 CloudNameConflict', () async {
    final upload = File('${temp.path}/rstar-a.rstar');
    await upload.writeAsBytes(<int>[1, 2, 3, 4, 5], flush: true);
    final result = await cloud.uploadV5File(
      file: upload,
      name: 'rstar-a.rstar',
    );
    expect(result.fileId, 'id-rstar-a.rstar');
    expect(result.name, 'rstar-a.rstar');
    expect(result.size, 5);
    expect(result.createdAt, '2027-01-02T00:00:01Z');

    final createBody = transport.bodies.firstWhere(
      (b) => b['name'] == 'rstar-a.rstar',
    );
    expect(createBody['parent_file_id'], 'v5-folder');
    expect(createBody['check_name_mode'], 'refuse');
    expect(transport.puts, hasLength(1));
    expect(
      transport.posts.any((p) => p.endsWith('/openFile/complete')),
      isTrue,
    );

    final conflict = File('${temp.path}/conflict.rstar');
    await conflict.writeAsBytes(<int>[1], flush: true);
    await expectLater(
      cloud.uploadV5File(file: conflict, name: 'conflict.rstar'),
      throwsA(
        isA<CloudNameConflict>().having(
          (e) => e.name,
          'name',
          'conflict.rstar',
        ),
      ),
    );
  });
}
