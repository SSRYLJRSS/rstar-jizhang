// 批次 3 生产适配层单测：假 AlipanTransport，不联网、不登录真实账号。
//
// 覆盖目录解析、备份/照片/manifest 列表、refuse 撞名、429 限流映射、
// 删除 404 映射与 meta 查找。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/alipan_cloud.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';

import 'support/network_gate_test_support.dart';

typedef _PostHandler = Future<Map<String, dynamic>> Function(
  String path,
  Map<String, dynamic> body,
);

class _FakeTransport implements AlipanTransport {
  _FakeTransport(this.onPost);

  final _PostHandler onPost;
  final List<String> posts = <String>[];
  final List<(String, int, int)> puts = <(String, int, int)>[];

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) {
    posts.add(path);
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
  }) => <String, dynamic>{
    'file_id': id,
    'name': name,
    'size': size,
    'type': type,
    'created_at': '2026-01-01T00:00:00Z',
  };

  setUp(() async {
    useNetworkGateForTest();
    temp = await Directory.systemTemp.createTemp('alipan_cloud_adapter_');
    transport = _FakeTransport((path, body) async {
      if (path.endsWith('/openFile/get_by_path')) {
        final filePath = '${body['file_path']}';
        if (filePath == '/$kAlipanFolderName/$photoCloudFolderName') {
          return file('photos-folder', photoCloudFolderName, type: 'folder');
        }
        if (filePath == '/$kAlipanFolderName/meta/rstar-a.meta.json') {
          return file('meta-id', 'rstar-a.meta.json', size: 10);
        }
        throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
      }
      if (path.endsWith('/openFile/list')) {
        final parent = '${body['parent_file_id']}';
        if (parent == 'root') {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              file('photos-folder', photoCloudFolderName, type: 'folder'),
              file('db-id', 'rstar-a.db', size: 100),
              file('rstar-id', 'rstar-b.rstar', size: 200),
              file('meta-id', 'rstar-a.meta.json', size: 10),
            ],
            'next_marker': '',
          };
        }
        if (parent == 'photos-folder') {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              file('photo-id', 'book_1__a.jpg', size: 5),
              file('manifest-id', 'manifest-000001.json', size: 6),
            ],
            'next_marker': '',
          };
        }
        return <String, dynamic>{'items': const <dynamic>[], 'next_marker': ''};
      }
      if (path.endsWith('/openFile/create')) {
        final name = '${body['name']}';
        if (name == 'exists.jpg') {
          throw AlipanException('同名', statusCode: 409, code: 'AlreadyExists');
        }
        if (name == 'slow.jpg') {
          throw AlipanException('限流', statusCode: 429, code: 'TooManyRequests');
        }
        return <String, dynamic>{
          'file_id': 'id-$name',
          'upload_id': 'upload-$name',
          'name': name,
          'size': body['size'],
          'part_info_list': <Map<String, dynamic>>[
            <String, dynamic>{'part_number': 1, 'upload_url': 'https://put'},
          ],
        };
      }
      if (path.endsWith('/openFile/complete')) return <String, dynamic>{};
      if (path.endsWith('/openFile/delete')) {
        if ('${body['file_id']}' == 'missing') {
          throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
        }
        return <String, dynamic>{};
      }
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

  Future<File> makeFile(String name, int size) async {
    final file = File('${temp.path}/$name');
    await file.writeAsBytes(List<int>.filled(size, 7), flush: true);
    return file;
  }

  test('photos 根目录按路径解析，不重复创建', () async {
    expect(await cloud.ensurePhotosFolder(), 'photos-folder');
    expect(await cloud.ensurePhotosFolder(), 'photos-folder');
    expect(
      transport.posts.where((p) => p.endsWith('/openFile/create')),
      isEmpty,
    );
  });

  test('备份列表只认 .db/.rstar，过滤 meta；照片/manifest 分开', () async {
    final backups = await cloud.listBackupFiles();
    expect(backups.map((f) => f.name), <String>['rstar-a.db', 'rstar-b.rstar']);
    expect((await cloud.listPhotoFiles()).map((f) => f.name), <String>[
      'book_1__a.jpg',
    ]);
    expect((await cloud.listManifestFiles()).map((f) => f.name), <String>[
      'manifest-000001.json',
    ]);
  });

  test('上传成功返回云端文件；refuse 撞名映射为 CloudNameConflict', () async {
    final ok = await makeFile('a.jpg', 5);
    final uploaded = await cloud.uploadFile(
      folderId: 'photos-folder',
      name: 'book_1__a.jpg',
      file: ok,
    );
    expect(uploaded.fileId, 'id-book_1__a.jpg');
    expect(uploaded.name, 'book_1__a.jpg');
    expect(transport.puts.length, 1);

    final conflict = await makeFile('exists.jpg', 5);
    await expectLater(
      cloud.uploadFile(
        folderId: 'photos-folder',
        name: 'exists.jpg',
        file: conflict,
      ),
      throwsA(isA<CloudNameConflict>()),
    );
  });

  test('429 映射为 CloudThrottled（退避耗尽后由同步引擎处理）', () async {
    final slow = await makeFile('slow.jpg', 5);
    await expectLater(
      cloud.uploadFile(folderId: 'photos-folder', name: 'slow.jpg', file: slow),
      throwsA(isA<CloudThrottled>()),
    );
  });

  test('删除 404 映射为 CloudNotFound，其他错误原样抛出', () async {
    await cloud.deleteFile('ok-id');
    await expectLater(
      cloud.deleteFile('missing'),
      throwsA(isA<CloudNotFound>()),
    );
  });

  test('meta 按路径查找；缺失返回 null', () async {
    final meta = await cloud.findMeta('rstar-a');
    expect(meta?.fileId, 'meta-id');
    expect(await cloud.findMeta('rstar-b'), isNull);
  });

  test('writeText 用临时文件上传，refuse 语义与照片一致', () async {
    final written = await cloud.writeText(
      folderId: 'photos-folder',
      name: 'manifest-000002.json',
      content: '{"a":1}',
    );
    expect(written.name, 'manifest-000002.json');
    expect(
      transport.posts.where((p) => p.endsWith('/openFile/create')).length,
      1,
    );
  });
}
