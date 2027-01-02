// 云恢复候选混合列表（B1b1）：v5 `.rstar` + 旧根目录 `.db` / `.rstar` 分类、
// 排序、meta 缺失、空列表、v5 分页与缺失目录、旧 `.db` 配对恢复回归。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore.dart';
import 'package:rstar_flutter/src/cloud/photo_restore_service.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

import 'support/network_gate_test_support.dart';

class _FakeConfigApi implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      if (key == kAlipanDriveId) return Future<String>.value('drive');
      if (key == kAlipanFolderId) return Future<String>.value('root-folder');
      return Future<String>.value('');
    }
    if (invocation.memberName == #crateApiSetConfig) {
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

class _FakeCandidateSource implements CloudRestoreSource {
  List<CloudFile> root = <CloudFile>[];
  List<CloudFile> v5 = <CloudFile>[];
  Map<String, String> metas = <String, String>{};

  @override
  Future<List<CloudFile>> listBackupFiles() async => root;

  @override
  Future<List<CloudFile>> listV5BackupFiles() async => v5;

  @override
  Future<List<CloudFile>> listManifestFiles() async => const <CloudFile>[];

  @override
  Future<CloudFile?> findMeta(String ledgerBaseName) async {
    if (!metas.containsKey(ledgerBaseName)) return null;
    return CloudFile(
      fileId: 'meta-$ledgerBaseName',
      name: '$ledgerBaseName.meta.json',
      size: 1,
    );
  }

  @override
  Future<List<CloudFile>> listPhotoFiles() async => const <CloudFile>[];

  @override
  Future<String?> readCloudText(CloudFile file) async {
    final base = file.name.substring(0, file.name.length - '.meta.json'.length);
    return metas[base];
  }

  @override
  Future<void> download(
    CloudFile file,
    String destPath, {
    int startAt = 0,
  }) async {}

  @override
  Future<CloudFile?> uploadMeta(String ledgerBaseName, String content) async =>
      null;
}

String _metaJson(String ledgerName, {int details = 3, int photos = 2}) =>
    jsonEncode(<String, dynamic>{
      'format': 'rstar-ledger-meta/v1',
      'ledger_name': ledgerName,
      'ledger_sha256': 'a' * 64,
      'created_ms': 1767225600000,
      'schema_version': 12,
      'detail_count': details,
      'amount_sum_cents': 100,
      'photo_manifest_version': 0,
      'photo_key_set_sha256': 'b' * 64,
      'photo_count': photos,
    });

class _PagedTransport implements AlipanTransport {
  _PagedTransport({required this.v5Exists});

  final bool v5Exists;
  final List<String> posts = <String>[];
  int v5ListCalls = 0;

  Map<String, dynamic> _folder(String id, String name) => <String, dynamic>{
    'file_id': id,
    'name': name,
    'type': 'folder',
    'size': 0,
    'created_at': '',
  };

  Map<String, dynamic> _file(
    String id,
    String name,
    int size, {
    String createdAt = '2026-01-01T00:00:00Z',
  }) => <String, dynamic>{
    'file_id': id,
    'name': name,
    'size': size,
    'type': 'file',
    'created_at': createdAt,
  };

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    posts.add(path);
    if (path.endsWith('/openFile/get_by_path')) {
      final filePath = '${body['file_path']}';
      if (filePath == '/$kAlipanFolderName') {
        return _folder('root-folder', kAlipanFolderName);
      }
      if (filePath == kAlipanV5FolderPath) {
        if (!v5Exists) {
          throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
        }
        return _folder('v5-folder', kAlipanV5FolderName);
      }
      throw AlipanException('不存在', statusCode: 404, code: 'NotFound');
    }
    if (path.endsWith('/openFile/list')) {
      final parent = '${body['parent_file_id']}';
      final marker = '${body['marker'] ?? ''}';
      if (parent == 'root-folder') {
        return <String, dynamic>{
          'items': <Map<String, dynamic>>[
            _file('db-1', 'rstar-20260101-000000.db', 100),
            _file('legacy-rstar', 'rstar-20260103-000000.rstar', 300),
          ],
          'next_marker': '',
        };
      }
      if (parent == 'v5-folder') {
        v5ListCalls++;
        if (marker.isEmpty) {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              _file('v5-1', 'rstar-20260102-000000.rstar', 200),
              _folder('ignored-folder', 'nested'),
            ],
            'next_marker': 'page-2',
          };
        }
        if (marker == 'page-2') {
          return <String, dynamic>{
            'items': <Map<String, dynamic>>[
              _file('v5-2', 'rstar-20260104-000000.rstar', 400),
              _file('v5-ignore', 'notes.txt', 10),
            ],
            'next_marker': '',
          };
        }
      }
      return <String, dynamic>{'items': const <dynamic>[], 'next_marker': ''};
    }
    throw StateError('未处理的请求：$path');
  }

  @override
  Future<void> putBytes(String url, File file, int start, int length) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    useNetworkGateForTest();
    PhotoRestoreService.debugSource = null;
    RustLib.initMock(api: _FakeConfigApi());
  });

  tearDown(() {
    PhotoRestoreService.debugSource = null;
    AlipanClient.resetAuthDebugForTest();
    RustLib.dispose();
  });

  test('混合候选：v5/旧根 .rstar/旧 .db 分类正确，按新→旧排序', () async {
    final source = _FakeCandidateSource()
      ..root = <CloudFile>[
        const CloudFile(
          fileId: 'db-1',
          name: 'rstar-20260101-000000.db',
          size: 100,
        ),
        const CloudFile(
          fileId: 'legacy-rstar',
          name: 'rstar-20260103-000000.rstar',
          size: 300,
        ),
      ]
      ..v5 = <CloudFile>[
        const CloudFile(
          fileId: 'v5-1',
          name: 'rstar-20260102-000000.rstar',
          size: 200,
        ),
      ]
      ..metas = <String, String>{
        'rstar-20260101-000000': _metaJson(
          'rstar-20260101-000000.db',
          details: 5,
          photos: 2,
        ),
      };
    PhotoRestoreService.debugSource = source;

    final list = await PhotoRestoreService.instance.listCandidates();

    expect(list.map((c) => c.ledger.name), <String>[
      'rstar-20260103-000000.rstar',
      'rstar-20260102-000000.rstar',
      'rstar-20260101-000000.db',
    ]);
    expect(list.map((c) => c.kind), <CloudRestoreKind>[
      CloudRestoreKind.legacyRstar,
      CloudRestoreKind.v5Rstar,
      CloudRestoreKind.legacyDb,
    ]);
    expect(list[0].isRstar, isTrue);
    expect(list[0].isLegacyDb, isFalse);
    expect(list[0].metaMissing, isFalse);
    expect(list[0].meta, isNull);
    expect(list[0].detailCount, 0);
    expect(list[0].photoCount, 0);
    expect(list[0].totalBytes, 300);
    expect(list[1].kind, CloudRestoreKind.v5Rstar);
    expect(list[1].isRstar, isTrue);
    expect(list[1].totalBytes, 200);
    expect(list[2].isLegacyDb, isTrue);
    expect(list[2].isRstar, isFalse);
    expect(list[2].metaMissing, isFalse);
    expect(list[2].detailCount, 5);
    expect(list[2].photoCount, 2);
    expect(list[2].totalBytes, 100);
  });

  test('旧 .db 缺 meta：标记 metaMissing、计数为 0，仍保留旧配对候选', () async {
    final source = _FakeCandidateSource()
      ..root = <CloudFile>[
        const CloudFile(
          fileId: 'db-1',
          name: 'rstar-20260101-000000.db',
          size: 123,
        ),
      ];
    PhotoRestoreService.debugSource = source;

    final list = await PhotoRestoreService.instance.listCandidates();

    expect(list, hasLength(1));
    expect(list.single.kind, CloudRestoreKind.legacyDb);
    expect(list.single.isLegacyDb, isTrue);
    expect(list.single.metaMissing, isTrue);
    expect(list.single.meta, isNull);
    expect(list.single.detailCount, 0);
    expect(list.single.photoCount, 0);
    expect(list.single.totalBytes, 123);
  });

  test('v5 同秒冲突名按 collisionIndex 排序：-1 新包候选在前', () async {
    const base = 'rstar-phone-a1b2-20260105-000000-auto';
    final source = _FakeCandidateSource()
      ..v5 = <CloudFile>[
        const CloudFile(fileId: 'old', name: '$base.rstar', size: 100),
        const CloudFile(fileId: 'new', name: '$base-1.rstar', size: 100),
      ];
    PhotoRestoreService.debugSource = source;

    final list = await PhotoRestoreService.instance.listCandidates();

    expect(list.map((c) => c.ledger.name).toList(), <String>[
      '$base-1.rstar',
      '$base.rstar',
    ]);
  });

  test('空列表：无旧备份且 v5 为空返回空候选', () async {
    PhotoRestoreService.debugSource = _FakeCandidateSource();

    final list = await PhotoRestoreService.instance.listCandidates();

    expect(list, isEmpty);
  });

  test('v5 目录缺失：只返回旧根目录候选，不报错', () async {
    final source = _FakeCandidateSource()
      ..root = <CloudFile>[
        const CloudFile(
          fileId: 'db-1',
          name: 'rstar-20260101-000000.db',
          size: 100,
        ),
      ];
    PhotoRestoreService.debugSource = source;

    final list = await PhotoRestoreService.instance.listCandidates();

    expect(list.map((c) => c.kind), <CloudRestoreKind>[
      CloudRestoreKind.legacyDb,
    ]);
  });

  test('AlipanClient.listV5Files 跟随分页并忽略子目录', () async {
    final transport = _PagedTransport(v5Exists: true);
    AlipanClient.debugTransport = transport;
    AlipanClient.debugConfigs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'root-folder',
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };

    final files = await AlipanClient.listV5Files();

    expect(files.map((f) => f.name), <String>[
      'rstar-20260102-000000.rstar',
      'rstar-20260104-000000.rstar',
      'notes.txt',
    ]);
    expect(transport.v5ListCalls, 2);
    expect(
      transport.posts.where((p) => p.endsWith('/openFile/create')),
      isEmpty,
    );
  });

  test('AlipanClient.listV5Files v5 缺失返回空且不创建目录', () async {
    final transport = _PagedTransport(v5Exists: false);
    AlipanClient.debugTransport = transport;
    AlipanClient.debugConfigs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'root-folder',
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };

    final files = await AlipanClient.listV5Files();

    expect(files, isEmpty);
    expect(
      transport.posts.where((p) => p.endsWith('/openFile/create')),
      isEmpty,
    );
  });

  test('AlipanClient.listAllBackupFiles 合并旧根与 v5 列表', () async {
    final transport = _PagedTransport(v5Exists: true);
    AlipanClient.debugTransport = transport;
    AlipanClient.debugConfigs = <String, String>{
      kAlipanDriveId: 'drive',
      kAlipanFolderId: 'root-folder',
      kAlipanAccessToken: 'token',
      kAlipanExpiresMs: '${DateTime.now().millisecondsSinceEpoch + 3600000}',
    };

    final files = await AlipanClient.listAllBackupFiles();

    expect(files.map((f) => f.name).toSet(), <String>{
      'rstar-20260101-000000.db',
      'rstar-20260103-000000.rstar',
      'rstar-20260102-000000.rstar',
      'rstar-20260104-000000.rstar',
    });
  });
}
