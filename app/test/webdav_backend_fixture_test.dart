// B3a：WebDavBackend 统一备份后端语义（四服务端变体 + 真实本地 TLS 夹具）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/backup_remote_backend.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart';
import 'package:rstar_flutter/src/cloud/webdav_backend.dart';
import 'package:rstar_flutter/src/cloud/webdav_credentials.dart';

import 'support/network_gate_test_support.dart';
import 'support/webdav_fixture_server.dart';
import 'support/webdav_test_certs.dart';

WebDavCertificateInfo _pinA(int port) => WebDavCertificateInfo(
  host: '127.0.0.1',
  port: port,
  sha256: kWebDavTestCertAFingerprint,
  startValidityMs: DateTime.utc(2027, 1, 2).millisecondsSinceEpoch,
  endValidityMs: DateTime.utc(2036, 1, 2).millisecondsSinceEpoch,
);

WebDavBackend _backendFor(WebDavFixtureServer server) =>
    WebDavBackend.fromCredentials(
      WebDavCredentials(
        serverUrl: server.baseUrl,
        username: 'alice',
        appPassword: 'app-pass',
        certificates: <WebDavCertificateInfo>[_pinA(server.port)],
      ),
    );

void main() {
  setUp(() {
    HttpOverrides.global = null;
    useNetworkGateForTest();
  });

  test('四服务端变体：列表/元数据/上传/下载/删除语义一致', () async {
    final temp = await Directory.systemTemp.createTemp('webdav_backend_');
    addTearDown(() => temp.delete(recursive: true));
    var fileSeq = 0;

    for (final variant in WebDavFixtureVariant.values) {
      final server = await WebDavFixtureServer.start(variant: variant);
      try {
        server
          ..seedFile('rstar-old.db', <int>[1])
          ..seedFile('rstar-old.rstar', <int>[2])
          ..seedFile('rstar-old.meta.json', <int>[3])
          ..seedFile('rstar-legacy.meta.json', <int>[4])
          ..seedFile('v5/rstar-a.rstar', List<int>.generate(16, (i) => i))
          ..seedFile('v5/rstar-b.db', <int>[5])
          ..seedFile('v5/ignore.meta.json', <int>[6])
          ..seedFile('photos/book__a.jpg', <int>[7, 8, 9, 10])
          ..seedFile('photos/manifest-000001.json', utf8.encode('{"v":1}'))
          ..seedFile('meta/rstar-a.meta.json', utf8.encode('{"m":1}'));

        final backend = _backendFor(server);
        final reason = variant.name;
        expect(backend.backendKind, BackupRemoteBackendKind.webdav);
        expect(backend, isA<PhotoCloud>());

        final backups = await backend.listBackupFiles();
        expect(backups.map((f) => f.name).toSet(), <String>{
          'rstar-old.db',
          'rstar-old.rstar',
        }, reason: reason);

        final v5 = await backend.listV5BackupFiles();
        expect(v5.map((f) => f.name).toList(), <String>[
          'rstar-a.rstar',
        ], reason: reason);
        expect(v5.single.fileId, 'v5/rstar-a.rstar');
        expect(v5.single.size, 16);

        expect(await backend.ensureV5Folder(), 'v5', reason: reason);
        expect(await backend.ensurePhotosFolder(), 'photos', reason: reason);

        final manifests = await backend.listManifestFiles();
        expect(manifests.map((f) => f.name).toList(), <String>[
          'manifest-000001.json',
        ], reason: reason);
        final photos = await backend.listPhotoFiles();
        expect(photos.map((f) => f.name).toList(), <String>[
          'book__a.jpg',
        ], reason: reason);

        final meta = await backend.findMeta('rstar-a');
        expect(meta?.fileId, 'meta/rstar-a.meta.json', reason: reason);
        final legacyMeta = await backend.findMeta('rstar-legacy');
        expect(legacyMeta?.fileId, 'rstar-legacy.meta.json', reason: reason);
        expect(await backend.findMeta('rstar-missing'), isNull, reason: reason);

        final metaStat = await backend.stat('v5/rstar-a.rstar');
        expect(metaStat?.path, 'v5/rstar-a.rstar', reason: reason);
        expect(metaStat?.name, 'rstar-a.rstar', reason: reason);
        expect(metaStat?.isDirectory, isFalse, reason: reason);
        expect(metaStat?.size, 16, reason: reason);
        expect(metaStat?.etag, isNotEmpty, reason: reason);
        expect(metaStat?.reference, 'v5/rstar-a.rstar', reason: reason);

        final dirStat = await backend.stat('photos');
        expect(dirStat?.isDirectory, isTrue, reason: reason);
        expect(await backend.stat('missing.bin'), isNull, reason: reason);
        expect(
          await backend.exists('photos/book__a.jpg'),
          isTrue,
          reason: reason,
        );
        expect(await backend.exists('missing.bin'), isFalse, reason: reason);

        final text = await backend.readText(
          folderId: 'photos',
          name: 'manifest-000001.json',
        );
        expect(text, '{"v":1}', reason: reason);
        expect(
          await backend.readText(folderId: 'photos', name: 'missing.json'),
          isNull,
          reason: reason,
        );
        final readByFile = await backend.readCloudText(
          const CloudFile(
            fileId: 'photos/manifest-000001.json',
            name: 'manifest-000001.json',
            size: 7,
          ),
        );
        expect(readByFile, '{"v":1}', reason: reason);

        // 完整下载与断点续传。
        final fullDest = '${temp.path}/${variant.name}-full.jpg';
        await backend.download(
          const CloudFile(
            fileId: 'photos/book__a.jpg',
            name: 'book__a.jpg',
            size: 4,
          ),
          fullDest,
        );
        expect(await File(fullDest).readAsBytes(), <int>[7, 8, 9, 10]);

        final resumeDest = '${temp.path}/${variant.name}-resume.jpg';
        await File(resumeDest).writeAsBytes(<int>[7, 8]);
        await backend.download(
          const CloudFile(
            fileId: 'photos/book__a.jpg',
            name: 'book__a.jpg',
            size: 4,
          ),
          resumeDest,
          startAt: 2,
        );
        expect(await File(resumeDest).readAsBytes(), <int>[7, 8, 9, 10]);

        // 上传新照片，成功后同名冲突映射 CloudNameConflict。
        final uploadFile = File('${temp.path}/up-${fileSeq++}.jpg');
        await uploadFile.writeAsBytes(<int>[1, 2, 3, 4, 5]);
        final uploaded = await backend.uploadFile(
          folderId: 'photos',
          name: 'new.jpg',
          file: uploadFile,
        );
        expect(uploaded.fileId, 'photos/new.jpg', reason: reason);
        expect(uploaded.name, 'new.jpg', reason: reason);
        expect(uploaded.size, 5, reason: reason);
        expect(server.files['R星记账备份/photos/new.jpg'], <int>[1, 2, 3, 4, 5]);

        await expectLater(
          backend.uploadFile(
            folderId: 'photos',
            name: 'new.jpg',
            file: uploadFile,
          ),
          throwsA(
            isA<CloudNameConflict>().having((e) => e.name, 'name', 'new.jpg'),
          ),
          reason: reason,
        );

        // writeText 与 meta 写入。
        final written = await backend.writeText(
          folderId: 'meta',
          name: 'new.meta.json',
          content: '{"n":2}',
        );
        expect(written.fileId, 'meta/new.meta.json', reason: reason);
        expect(
          utf8.decode(server.files['R星记账备份/meta/new.meta.json']!),
          '{"n":2}',
          reason: reason,
        );
        await expectLater(
          backend.writeText(
            folderId: 'meta',
            name: 'new.meta.json',
            content: '{"n":3}',
          ),
          throwsA(isA<CloudNameConflict>()),
          reason: reason,
        );
        final uploadedMeta = await backend.uploadMeta('rstar-b', '{"m":2}');
        expect(uploadedMeta?.fileId, 'meta/rstar-b.meta.json', reason: reason);

        // v5 上传自动追 -1，不覆盖同名旧包。
        final v5File = File('${temp.path}/v5-${fileSeq++}.rstar');
        await v5File.writeAsBytes(<int>[1, 2, 3]);
        final uploadedV5 = await backend.uploadV5File(
          file: v5File,
          name: 'rstar-a.rstar',
        );
        expect(uploadedV5.name, 'rstar-a-1.rstar', reason: reason);
        expect(uploadedV5.fileId, 'v5/rstar-a-1.rstar', reason: reason);
        expect(server.files['R星记账备份/v5/rstar-a-1.rstar'], <int>[
          1,
          2,
          3,
        ], reason: reason);
        expect(
          server.files['R星记账备份/v5/rstar-a.rstar'],
          List<int>.generate(16, (i) => i),
          reason: reason,
        );

        // 删除存在文件与不存在文件。
        await backend.deleteFile('photos/book__a.jpg');
        expect(server.files.containsKey('R星记账备份/photos/book__a.jpg'), isFalse);
        await expectLater(
          backend.deleteFile('photos/book__a.jpg'),
          throwsA(isA<CloudNotFound>()),
          reason: reason,
        );
      } finally {
        await server.close();
      }
    }
  });

  test('空服务器：ensureV5Folder 逐段创建根与 v5', () async {
    final server = await WebDavFixtureServer.start();
    try {
      final backend = _backendFor(server);
      expect(await backend.ensureV5Folder(), 'v5');
      expect(server.dirs, contains('R星记账备份'));
      expect(server.dirs, contains('R星记账备份/v5'));
      final second = await backend.ensureV5Folder();
      expect(second, 'v5');
    } finally {
      await server.close();
    }
  });

  test('嵌套 rootFolder：首次 MKCOL 逐段创建父目录与 v5/meta', () async {
    final server = await WebDavFixtureServer.start();
    try {
      final backend = WebDavBackend.fromCredentials(
        WebDavCredentials(
          serverUrl: server.baseUrl,
          username: 'alice',
          appPassword: 'app-pass',
          rootFolder: 'backup/rstar',
          certificates: <WebDavCertificateInfo>[_pinA(server.port)],
        ),
      );
      expect(await backend.ensureV5Folder(), 'v5');
      expect(server.dirs, contains('backup'));
      expect(server.dirs, contains('backup/rstar'));
      expect(server.dirs, contains('backup/rstar/v5'));
      // 第二次调用幂等：各层已存在时不再 MKCOL 报错。
      expect(await backend.ensureV5Folder(), 'v5');
      await backend.writeV5MetaText(
        name: 'min-app-version.json',
        content: '{"min_app_version":"1.0.0"}',
      );
      expect(server.dirs, contains('backup/rstar/v5/meta'));
      expect(
        server.files.keys,
        contains('backup/rstar/v5/meta/min-app-version.json'),
      );
      final meta = await backend.listV5MetaFiles();
      expect(meta.map((f) => f.name), contains('min-app-version.json'));
      expect(
        server.requests.where(
          (r) =>
              r.method == 'PROPFIND' &&
              r.appPath == 'backup/rstar/v5/meta' &&
              r.headers['depth'] == '1',
        ),
        isNotEmpty,
      );
    } finally {
      await server.close();
    }
  });

  test('非法路径与文件名拒绝，不发出越界请求', () async {
    final server = await WebDavFixtureServer.start();
    try {
      final backend = _backendFor(server);
      await expectLater(
        backend.stat('../outside'),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrProtocol,
          ),
        ),
      );
      await expectLater(
        backend.deleteFile(''),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrInvalidEndpoint,
          ),
        ),
      );
      final file = File('${Directory.systemTemp.path}/webdav-illegal-name');
      await file.writeAsBytes(<int>[1]);
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      await expectLater(
        backend.uploadFile(folderId: 'photos', name: '../x.jpg', file: file),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.code,
            'code',
            kWebDavErrProtocol,
          ),
        ),
      );
      expect(server.requests, isEmpty);
    } finally {
      await server.close();
    }
  });

  test('HTTP 401/429 映射为稳定云错误语义', () async {
    final server = await WebDavFixtureServer.start();
    try {
      final backend = _backendFor(server);
      server.propfindOverride = (request, response) async {
        response.statusCode = 429;
        await response.close();
      };
      await expectLater(
        backend.listFolder('photos'),
        throwsA(isA<CloudThrottled>()),
      );
      server.propfindOverride = null;
      await expectLater(
        backend.deleteFile('missing.bin'),
        throwsA(isA<CloudNotFound>()),
      );
    } finally {
      await server.close();
    }
  });
}
