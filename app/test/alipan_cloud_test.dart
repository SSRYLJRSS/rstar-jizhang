// RP-13 纯 Dart 测试：云盘列表全量翻页、分片上传、失败重试与去重排序。
//
// 网络层全部用 fake transport，不访问真实云盘；数据均为合成的临时文件。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';

import 'support/network_gate_test_support.dart';

typedef _PostHandler = Future<Map<String, dynamic>> Function(
  String path,
  Map<String, dynamic> body,
);
typedef _PutHandler = Future<void> Function(
  String url,
  File file,
  int start,
  int length,
);

class _FakeTransport implements AlipanTransport {
  _FakeTransport({required this.onPost, this.onPut});

  final _PostHandler onPost;
  final _PutHandler? onPut;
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
    final put = onPut;
    if (put != null) await put(url, file, start, length);
  }
}

Map<String, dynamic> _createResponse({int parts = 1, bool rapid = false}) =>
    <String, dynamic>{
      'file_id': 'file-1',
      'upload_id': 'upload-1',
      if (!rapid)
        'part_info_list': <Map<String, dynamic>>[
          for (var i = 1; i <= parts; i++)
            <String, dynamic>{'part_number': i, 'upload_url': 'https://u$i'},
        ],
      'rapid_upload': rapid,
    };

void main() {
  late Directory temp;

  setUp(() async {
    useNetworkGateForTest();
    temp = await Directory.systemTemp.createTemp('alipan_test_');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<File> makeFile(int size) async {
    final f = File('${temp.path}/blob.bin');
    await f.writeAsBytes(List<int>.filled(size, 7), flush: true);
    return f;
  }

  test('分页 100+100+1=201 条，按 file_id 去重且按时间倒序', () async {
    final fake = _FakeTransport(
      onPost: (path, body) async {
        expect(path, '/adrive/v1.0/openFile/list');
        final marker = (body['marker'] ?? '').toString();
        Map<String, dynamic> item(int i) => <String, dynamic>{
          'file_id': 'f$i',
          'name': 'rstar-$i.db',
          'size': 100 + i,
          'created_at': '${1700000000000 + i}',
          'type': 'file',
        };
        switch (marker) {
          case '':
            return <String, dynamic>{
              'items': <Map<String, dynamic>>[
                for (var i = 0; i < 100; i++) item(i),
              ],
              'next_marker': 'm1',
            };
          case 'm1':
            return <String, dynamic>{
              'items': <Map<String, dynamic>>[
                // 服务端边界重复一条：去重后仍是 201
                item(0),
                for (var i = 100; i < 200; i++) item(i),
              ],
              'next_marker': 'm2',
            };
          case 'm2':
            return <String, dynamic>{
              'items': <Map<String, dynamic>>[item(200)],
              'next_marker': '',
            };
        }
        throw StateError('unexpected marker $marker');
      },
    );
    final pages = await AlipanClient.listFolderWith(
      fake,
      token: 't',
      drive: 'd',
      folder: 'f',
    );
    final merged = AlipanClient.mergeFiles(pages);
    expect(pages.length, 202);
    expect(merged.length, 201);
    expect(merged.first.fileId, 'f200');
    // 重复的 f0 保留一份（去重不丢文件），它是最旧的一条
    expect(merged.last.fileId, 'f0');
    // 三页且请求确实带上了 marker
    expect(fake.posts.length, 3);
  });

  test('next_marker 重复：报错而不是死循环或返回部分列表', () async {
    final fake = _FakeTransport(
      onPost: (path, body) async {
        final marker = (body['marker'] ?? '').toString();
        return <String, dynamic>{
          'items': <Map<String, dynamic>>[
            <String, dynamic>{
              'file_id': 'f-$marker',
              'name': 'a.db',
              'type': 'file',
            },
          ],
          'next_marker': 'same',
        };
      },
    );
    await expectLater(
      AlipanClient.listFolderWith(fake, token: 't', drive: 'd', folder: 'f'),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.message,
          'message',
          contains('分页'),
        ),
      ),
    );
  });

  test('页数超过上限：报错，不无限请求', () async {
    var n = 0;
    final fake = _FakeTransport(
      onPost: (path, body) async {
        n++;
        return <String, dynamic>{
          'items': const <dynamic>[],
          'next_marker': 'm$n',
        };
      },
    );
    await expectLater(
      AlipanClient.listFolderWith(
        fake,
        token: 't',
        drive: 'd',
        folder: 'f',
        maxPages: 3,
      ),
      throwsA(
        isA<AlipanException>().having(
          (e) => e.message,
          'message',
          contains('上限'),
        ),
      ),
    );
    expect(n, 3);
  });

  test('多分片：每片上传正确区间，全部成功后才 complete', () async {
    final file = await makeFile(2 * kAlipanPartSize + 100);
    final events = <String>[];
    final fake = _FakeTransport(
      onPost: (path, body) async {
        if (path.endsWith('/create')) {
          final list = body['part_info_list'] as List<dynamic>;
          expect(list.length, 3);
          expect(list.first['part_number'], 1);
          expect(list.last['part_number'], 3);
          return _createResponse(parts: 3);
        }
        if (path.endsWith('/complete')) {
          events.add('complete');
          return <String, dynamic>{};
        }
        throw StateError(path);
      },
      onPut: (url, f, start, length) async {
        events.add('put:$url');
      },
    );
    await AlipanClient.uploadWithTransport(
      transport: fake,
      token: 't',
      drive: 'd',
      folder: 'f',
      file: file,
      fileName: 'rstar-big.db',
    );
    expect(fake.puts, <(String, int, int)>[
      ('https://u1', 0, kAlipanPartSize),
      ('https://u2', kAlipanPartSize, kAlipanPartSize),
      ('https://u3', 2 * kAlipanPartSize, 100),
    ]);
    expect(events.last, 'complete');
    expect(events.where((e) => e == 'complete').length, 1);
  });

  test('第二分片失败：不 complete；重试成功后才 complete', () async {
    final file = await makeFile(2 * kAlipanPartSize + 1);
    final failed = _FakeTransport(
      onPost: (path, body) async {
        if (path.endsWith('/create')) return _createResponse(parts: 3);
        return <String, dynamic>{};
      },
      onPut: (url, f, start, length) async {
        if (url == 'https://u2') throw AlipanException('网络中断');
      },
    );
    await expectLater(
      AlipanClient.uploadWithTransport(
        transport: failed,
        token: 't',
        drive: 'd',
        folder: 'f',
        file: file,
        fileName: 'rstar-big.db',
      ),
      throwsA(isA<AlipanException>()),
    );
    expect(failed.puts.length, 2, reason: '失败后不应继续上传第三片');
    expect(
      failed.posts.where((p) => p.endsWith('/complete')),
      isEmpty,
      reason: '分片未全部成功不得 complete',
    );

    // 重试：新会话全部成功，才允许 complete
    final retry = _FakeTransport(
      onPost: (path, body) async {
        if (path.endsWith('/create')) return _createResponse(parts: 3);
        return <String, dynamic>{};
      },
    );
    await AlipanClient.uploadWithTransport(
      transport: retry,
      token: 't',
      drive: 'd',
      folder: 'f',
      file: file,
      fileName: 'rstar-big.db',
    );
    expect(retry.puts.length, 3);
    expect(retry.posts.where((p) => p.endsWith('/complete')).length, 1);
  });

  test('单分片保持原行为：一次 PUT + 一次 complete', () async {
    final file = await makeFile(1000);
    final fake = _FakeTransport(
      onPost: (path, body) async {
        if (path.endsWith('/create')) {
          expect((body['part_info_list'] as List<dynamic>).length, 1);
          return _createResponse(parts: 1);
        }
        return <String, dynamic>{};
      },
    );
    await AlipanClient.uploadWithTransport(
      transport: fake,
      token: 't',
      drive: 'd',
      folder: 'f',
      file: file,
      fileName: 'rstar-small.db',
    );
    expect(fake.puts, <(String, int, int)>[('https://u1', 0, 1000)]);
    expect(fake.posts.where((p) => p.endsWith('/complete')).length, 1);
  });

  test('秒传（无分片）不上传也不 complete', () async {
    final file = await makeFile(1000);
    final fake = _FakeTransport(
      onPost: (path, body) async {
        if (path.endsWith('/create')) {
          return _createResponse(rapid: true, parts: 0);
        }
        return <String, dynamic>{};
      },
    );
    await AlipanClient.uploadWithTransport(
      transport: fake,
      token: 't',
      drive: 'd',
      folder: 'f',
      file: file,
      fileName: 'rstar-small.db',
    );
    expect(fake.puts, isEmpty);
    expect(fake.posts.where((p) => p.endsWith('/complete')), isEmpty);
  });

  test('分片计划：末片取余、空文件为空、超上限拒绝', () {
    expect(planUploadParts(0), isEmpty);
    final parts = planUploadParts(kAlipanPartSize + 10);
    expect(parts.length, 2);
    expect(parts[0].start, 0);
    expect(parts[0].length, kAlipanPartSize);
    expect(parts[1].partNumber, 2);
    expect(parts[1].start, kAlipanPartSize);
    expect(parts[1].length, 10);
    expect(
      () => planUploadParts((kAlipanMaxParts + 1) * kAlipanPartSize),
      throwsA(isA<AlipanException>()),
    );
  });
}
