// B3a：纯 Dart WebDAV 客户端协议与故障注入（真实本地 TLS 夹具）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/webdav_client.dart';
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

WebDavCredentials _credentialsFor(
  WebDavFixtureServer server, {
  List<WebDavCertificateInfo>? certificates,
  String rootFolder = 'R星记账备份',
}) => WebDavCredentials(
  serverUrl: server.baseUrl,
  username: 'alice',
  appPassword: 'app-pass',
  rootFolder: rootFolder,
  certificates: certificates ?? <WebDavCertificateInfo>[_pinA(server.port)],
);

WebDavClient _clientFor(
  WebDavFixtureServer server, {
  List<WebDavCertificateInfo>? certificates,
  Duration connectionTimeout = kWebDavDefaultConnectionTimeout,
  Duration idleTimeout = kWebDavDefaultIdleTimeout,
  int maxRedirects = kWebDavDefaultMaxRedirects,
  int maxPropfindBytes = kWebDavMaxPropfindBytes,
}) => WebDavClient(
  credentials: _credentialsFor(server, certificates: certificates),
  connectionTimeout: connectionTimeout,
  idleTimeout: idleTimeout,
  maxRedirects: maxRedirects,
  maxPropfindBytes: maxPropfindBytes,
);

Matcher _webdavCode(String code) =>
    throwsA(isA<WebDavException>().having((e) => e.code, 'code', code));

String _storedPath(String relative) => 'R星记账备份/$relative';

void main() {
  late WebDavFixtureServer server;

  setUp(() async {
    HttpOverrides.global = null;
    useNetworkGateForTest();
    server = await WebDavFixtureServer.start();
  });

  tearDown(() async {
    await server.close();
  });

  group('TLS 与自签证书', () {
    test('信任指纹时走真实 TLS 完成目录创建与 Basic Auth', () async {
      final client = _clientFor(server);
      await client.ensureDirectory('');
      expect(server.dirs, contains('R星记账备份'));
      expect(server.requests, isNotEmpty);
      final expectedAuth =
          'Basic ${base64Encode(utf8.encode('alice:app-pass'))}';
      for (final request in server.requests) {
        expect(request.authorization, expectedAuth);
      }
      expect(server.requests.any((r) => r.method == 'MKCOL'), isTrue);
    });

    test('未信任自签证书阻断并带候选指纹，不发起应用请求', () async {
      final client = _clientFor(
        server,
        certificates: const <WebDavCertificateInfo>[],
      );
      Object? caught;
      try {
        await client.ensureDirectory('');
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<WebDavException>());
      final error = caught! as WebDavException;
      expect(error.code, kWebDavErrCertUntrusted);
      expect(error.certificate, isNotNull);
      expect(error.certificate!.sha256, kWebDavTestCertAFingerprint);
      expect(error.certificate!.host, '127.0.0.1');
      expect(error.certificate!.port, server.port);
      expect(server.requests, isEmpty);
    });

    test('证书轮换阻断；确认更新指纹后恢复连接', () async {
      final rotated = await WebDavFixtureServer.start(useCertB: true);
      try {
        final client = _clientFor(rotated);
        Object? caught;
        try {
          await client.ensureDirectory('');
        } catch (e) {
          caught = e;
        }
        expect(caught, isA<WebDavException>());
        final error = caught! as WebDavException;
        expect(error.code, kWebDavErrCertRotated);
        expect(error.certificate!.sha256, kWebDavTestCertBFingerprint);

        final updated = _credentialsFor(rotated)
            .withCertificatePin(error.certificate!);
        final nextClient = WebDavClient(credentials: updated);
        await nextClient.ensureDirectory('');
        expect(rotated.dirs, contains('R星记账备份'));
      } finally {
        await rotated.close();
      }
    });

    test('网络总开关关闭时报 network_disabled', () async {
      useNetworkGateForTest(enabled: false);
      final client = _clientFor(server);
      Object? caught;
      try {
        await client.ensureDirectory('');
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<WebDavException>());
      expect((caught! as WebDavException).code, 'network_disabled');
      expect(server.requests, isEmpty);
    });
  });

  group('重定向与超时', () {
    test('同源重定向最多跟随 3 跳', () async {
      server.seedFile('a.bin', <int>[1, 2, 3]);
      var redirects = 0;
      server.redirectFor = (request) {
        if (redirects >= 3) return null;
        redirects++;
        return (status: 307, location: request.uri.toString());
      };
      final meta = await _clientFor(server).stat('a.bin');
      expect(meta?.size, 3);
      expect(redirects, 3);
      expect(server.requests.where((r) => r.method == 'HEAD').length, 4);
    });

    test('第 4 跳仍重定向则拒绝', () async {
      server.seedFile('a.bin', <int>[1, 2, 3]);
      server.redirectFor = (request) =>
          (status: 307, location: request.uri.toString());
      await expectLater(
        _clientFor(server).stat('a.bin'),
        _webdavCode(kWebDavErrTooManyRedirects),
      );
      expect(server.requests.length, 4);
    });

    test('拒绝跨源重定向（不同主机）', () async {
      server.seedFile('a.bin', <int>[1, 2, 3]);
      server.redirectFor = (_) =>
          (status: 302, location: 'https://evil.example.test/dav/a.bin');
      await expectLater(
        _clientFor(server).stat('a.bin'),
        _webdavCode(kWebDavErrCrossOriginRedirect),
      );
      expect(server.requests.length, 1);
    });

    test('拒绝跨源重定向（同主机不同端口）', () async {
      server.seedFile('a.bin', <int>[1, 2, 3]);
      server.redirectFor = (_) => (
        status: 302,
        location: 'https://127.0.0.1:${server.port + 1}/dav/a.bin',
      );
      await expectLater(
        _clientFor(server).stat('a.bin'),
        _webdavCode(kWebDavErrCrossOriginRedirect),
      );
    });

    test('拒绝 HTTPS→HTTP 降级重定向', () async {
      server.seedFile('a.bin', <int>[1, 2, 3]);
      server.redirectFor = (_) =>
          (status: 302, location: 'http://127.0.0.1:${server.port}/dav/a.bin');
      await expectLater(
        _clientFor(server).stat('a.bin'),
        _webdavCode(kWebDavErrInsecureRedirect),
      );
      expect(server.requests.length, 1);
    });

    test('重定向缺少 Location 报协议错误', () async {
      server.customHandler = (request, response) async {
        response.statusCode = 307;
        return true;
      };
      await expectLater(
        _clientFor(server).stat('a.bin'),
        _webdavCode(kWebDavErrProtocol),
      );
    });

    test('默认超时常量符合 15s 连接 + 30s 空闲（非总超时）', () {
      expect(kWebDavDefaultConnectionTimeout, const Duration(seconds: 15));
      expect(kWebDavDefaultIdleTimeout, const Duration(seconds: 30));
    });

    test('建连/握手超时映射 connect_timeout', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      silent.listen(sockets.add);
      try {
        final client = WebDavClient(
          credentials: WebDavCredentials(
            serverUrl: 'https://127.0.0.1:${silent.port}/dav/',
            username: 'alice',
            appPassword: 'app-pass',
            certificates: <WebDavCertificateInfo>[_pinA(silent.port)],
          ),
          connectionTimeout: const Duration(milliseconds: 250),
          idleTimeout: const Duration(seconds: 5),
        );
        await expectLater(
          client.exists('a.bin'),
          _webdavCode(kWebDavErrConnectTimeout),
        );
      } finally {
        for (final socket in sockets) {
          socket.destroy();
        }
        await silent.close();
      }
    });

    test('连接在响应前被断开（断网）映射 network_error', () async {
      server.customHandler = (request, response) async {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.destroy();
        return true;
      };
      await expectLater(
        _clientFor(server).exists('a.bin'),
        _webdavCode(kWebDavErrNetwork),
      );
    });

    test('数据流空闲超时映射 idle_timeout，不是固定总超时', () async {
      final bytes = List<int>.generate(1024, (i) => i & 0xff);
      server.seedFile('big.bin', bytes);
      server.getBodyDelay = const Duration(milliseconds: 600);
      final client = _clientFor(
        server,
        idleTimeout: const Duration(milliseconds: 120),
      );
      await expectLater(
        client.readText('big.bin'),
        _webdavCode(kWebDavErrIdleTimeout),
      );
    });
  });

  group('PROPFIND XML 与限长', () {
    for (final variant in WebDavFixtureVariant.values) {
      test('解析 ${variant.name} 的命名空间/href 变体', () async {
        final local = await WebDavFixtureServer.start(variant: variant);
        try {
          local.seedDir('v5');
          local.seedFile('photos/照片 1.jpg', <int>[1, 2, 3, 4]);
          local.seedFile('v5/rstar-a.rstar', <int>[5, 6]);
          final client = _clientFor(local);
          final rootEntries = await client.listDirectory('');
          expect(rootEntries.map((r) => r.path).toSet(), <String>{
            'v5',
            'photos',
          });
          expect(
            rootEntries.firstWhere((r) => r.path == 'v5').isDirectory,
            isTrue,
          );
          final photos = await client.listDirectory('photos');
          expect(photos, hasLength(1));
          expect(photos.single.path, 'photos/照片 1.jpg');
          expect(photos.single.name, '照片 1.jpg');
          expect(photos.single.isDirectory, isFalse);
          expect(photos.single.size, 4);
          final file = await client.propfind('v5/rstar-a.rstar');
          expect(file?.size, 2);
          expect(file?.isDirectory, isFalse);
        } finally {
          await local.close();
        }
      });
    }

    test('PROPFIND 流式响应超过 4 MiB 拒绝', () async {
      server.propfindOverride = (request, response) async {
        response.statusCode = 207;
        response.headers.contentType = ContentType('application', 'xml');
        for (var i = 0; i < 5; i++) {
          response.add(List<int>.filled(1024 * 1024, 0x20));
        }
        await response.close();
      };
      await expectLater(
        _clientFor(server).propfind(''),
        _webdavCode(kWebDavErrPropfindTooLarge),
      );
    });

    test('PROPFIND Content-Length 超限立即拒绝', () async {
      server.propfindOverride = (request, response) async {
        response.statusCode = 207;
        response.contentLength = kWebDavMaxPropfindBytes + 1;
        response.add(<int>[0x20]);
        await response.close();
      };
      await expectLater(
        _clientFor(server).propfind(''),
        _webdavCode(kWebDavErrPropfindTooLarge),
      );
    });

    test('PROPFIND 非法 XML 报 invalid_xml', () async {
      server.propfindOverride = (request, response) async {
        response.statusCode = 207;
        response.write('<d:multistatus xmlns:d="DAV:"><d:response>');
        await response.close();
      };
      await expectLater(
        _clientFor(server).propfind(''),
        _webdavCode(kWebDavErrInvalidXml),
      );
    });

    test('PROPFIND 非 UTF-8 报 invalid_xml', () async {
      server.propfindOverride = (request, response) async {
        response.statusCode = 207;
        response.add(<int>[0xff, 0xfe, 0xfd]);
        await response.close();
      };
      await expectLater(
        _clientFor(server).propfind(''),
        _webdavCode(kWebDavErrInvalidXml),
      );
    });

    test('PROPFIND 非法编码斜杠 href 报 invalid_xml', () async {
      server.propfindOverride = (request, response) async {
        final href = Uri(
          scheme: 'https',
          host: '127.0.0.1',
          port: server.port,
          path: '/dav/R星记账备份/a%2Fb',
        ).toString();
        response.statusCode = 207;
        response.write(
          '<d:multistatus xmlns:d="DAV:"><d:response>'
          '<d:href>$href</d:href>'
          '<d:propstat><d:prop><d:resourcetype/></d:prop>'
          '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
          '</d:response></d:multistatus>',
        );
        await response.close();
      };
      await expectLater(
        _clientFor(server).propfind(''),
        _webdavCode(kWebDavErrInvalidXml),
      );
    });
  });

  group('HEAD 回退与元数据', () {
    for (final status in <int>[405, 501]) {
      test('HEAD $status 回退 PROPFIND 读取长度', () async {
        server.headStatus = status;
        server.seedFile('a.bin', <int>[1, 2, 3]);
        final meta = await _clientFor(server).stat('a.bin');
        expect(meta?.size, 3);
        expect(meta?.etag, isNotEmpty);
        expect(server.requests.map((r) => r.method).toList(), <String>[
          'HEAD',
          'PROPFIND',
        ]);
      });
    }

    test('HEAD 缺少 Content-Length 时回退 PROPFIND', () async {
      server.omitHeadContentLength = true;
      server.seedFile('a.bin', <int>[1, 2, 3, 4]);
      final meta = await _clientFor(server).stat('a.bin');
      expect(meta?.size, 4);
      expect(server.requests.map((r) => r.method).toList(), <String>[
        'HEAD',
        'PROPFIND',
      ]);
    });

    test('文件不存在返回 null，不误判目录', () async {
      server.seedDir('');
      final client = _clientFor(server);
      expect(await client.stat('missing.bin'), isNull);
      expect(await client.exists('missing.bin'), isFalse);
    });
  });

  group('条件 PUT / MOVE / 冲突重试', () {
    final data = List<int>.generate(128, (i) => i);

    setUp(() {
      server.seedDir('');
    });

    test('.part 唯一后缀 + 显式 Content-Length + 绝对编码 Destination', () async {
      final client = _clientFor(server);
      final first = await client.putBytes('第一份.bin', data);
      final second = await client.putBytes('第二份.bin', data);
      expect(first.usedDirectPut, isFalse);
      expect(first.size, data.length);
      expect(first.conflictRetries, 0);
      expect(second.relativePath, '第二份.bin');

      final partPuts = server.requests.where((r) => r.method == 'PUT').toList();
      expect(partPuts, hasLength(2));
      final partNames = <String>[];
      for (final put in partPuts) {
        expect(put.contentLength, data.length);
        expect(put.ifNoneMatch, '*');
        final name = put.uri.pathSegments.last;
        expect(name, matches(RegExp(r'\.part-[0-9a-f]{20}$')));
        partNames.add(name);
      }
      expect(partNames[0], isNot(equals(partNames[1])));

      final moves = server.requests.where((r) => r.method == 'MOVE').toList();
      expect(moves, hasLength(2));
      for (final move in moves) {
        expect(move.overwrite, 'F');
        expect(
          move.destination,
          startsWith('https://127.0.0.1:${server.port}/dav/'),
        );
        expect(
          move.destination,
          contains('%E6%98%9F%E8%AE%B0%E8%B4%A6%E5%A4%87%E4%BB%BD'),
        );
        expect(Uri.parse(move.destination!).scheme, 'https');
      }
      expect(server.files[_storedPath('第一份.bin')], data);
      expect(server.files[_storedPath('第二份.bin')], data);
      // 成功收尾不应遗留 .part 临时文件。
      expect(server.files.keys.where((key) => key.contains('.part-')), isEmpty);
    });

    test('写前 PROPFIND 预检发现同名则自动追 -1，不覆盖旧文件', () async {
      server.seedFile('dup.bin', <int>[9, 9, 9]);
      final result = await _clientFor(server).putBytes('dup.bin', data);
      expect(result.relativePath, 'dup-1.bin');
      expect(result.name, 'dup-1.bin');
      expect(result.conflictRetries, 1);
      expect(server.files[_storedPath('dup.bin')], <int>[9, 9, 9]);
      expect(server.files[_storedPath('dup-1.bin')], data);
      expect(server.requests.first.method, 'PROPFIND');
    });

    test('412 与 409 PUT 冲突自动追 -1 重试', () async {
      final client = _clientFor(server);
      server.putFailureStatuses.add(412);
      final r1 = await client.putBytes('p.bin', data);
      expect(r1.relativePath, 'p-1.bin');
      expect(r1.conflictRetries, 1);
      expect(server.files.containsKey(_storedPath('p.bin')), isFalse);
      expect(server.files[_storedPath('p-1.bin')], data);

      server.putFailureStatuses.add(409);
      final r2 = await client.putBytes('q.bin', data);
      expect(r2.relativePath, 'q-1.bin');
      expect(r2.conflictRetries, 1);
      expect(server.files[_storedPath('q-1.bin')], data);
    });

    test('MOVE 412 冲突自动追 -1 并清理旧 .part', () async {
      server.moveFailureStatuses.add(412);
      final result = await _clientFor(server).putBytes('m.bin', data);
      expect(result.relativePath, 'm-1.bin');
      expect(result.conflictRetries, 1);
      expect(server.files[_storedPath('m-1.bin')], data);
      expect(server.files.containsKey(_storedPath('m.bin')), isFalse);
      expect(server.files.keys.where((key) => key.contains('.part-')), isEmpty);
    });

    test('MOVE 不支持时退回直接条件 PUT + HEAD 校验', () async {
      for (final unsupported in <int>[405, 501]) {
        server.moveUnsupportedStatus = unsupported;
        final name = 'direct-$unsupported.bin';
        final result = await _clientFor(server).putBytes(name, data);
        expect(result.usedDirectPut, isTrue, reason: '$unsupported');
        expect(result.relativePath, name);
        expect(server.files[_storedPath(name)], data);
        final direct = server.requests.lastWhere(
          (r) => r.method == 'PUT' && r.appPath == _storedPath(name),
        );
        expect(direct.ifNoneMatch, '*');
        expect(direct.contentLength, data.length);
        expect(
          server.files.keys.where((key) => key.contains('.part-')),
          isEmpty,
        );
      }
    });

    test('MOVE 501 直接 PUT 后 HEAD 501 回退 PROPFIND 校验', () async {
      server.moveUnsupportedStatus = 501;
      server.headStatus = 501;
      final result = await _clientFor(server).putBytes('combo.bin', data);
      expect(result.usedDirectPut, isTrue);
      expect(server.files[_storedPath('combo.bin')], data);
      expect(server.requests.any((r) => r.method == 'PROPFIND'), isTrue);
    });

    test('服务端忽略条件头时仍靠预检 + 追号防覆盖', () async {
      server.ignoreConditionalHeaders = true;
      server.seedFile('same.bin', <int>[7, 7]);
      final result = await _clientFor(server).putBytes('same.bin', data);
      expect(result.relativePath, 'same-1.bin');
      expect(result.conflictRetries, 1);
      expect(server.files[_storedPath('same.bin')], <int>[7, 7]);
      expect(server.files[_storedPath('same-1.bin')], data);
    });

    test('服务端截断写入时写后校验失败', () async {
      server.dropBytesOnPut = 3;
      await expectLater(
        _clientFor(server).putBytes('truncated.bin', data),
        _webdavCode(kWebDavErrVerifyFailed),
      );
    });

    test('HEAD 报错长度时写后校验失败', () async {
      server.headSizeDelta = 4;
      await expectLater(
        _clientFor(server).putBytes('wrongsize.bin', data),
        _webdavCode(kWebDavErrVerifyFailed),
      );
    });

    test('writeText 写入 UTF-8 并校验长度', () async {
      final result = await _clientFor(server)
          .writeText('meta.json', '{"标题":"备份"}');
      expect(result.relativePath, 'meta.json');
      expect(
        utf8.decode(server.files[_storedPath('meta.json')]!),
        '{"标题":"备份"}',
      );
    });
  });

  group('Range / If-Range / 416 下载', () {
    late List<int> content;
    late String strongEtag;

    setUp(() async {
      content = List<int>.generate(256, (i) => i);
      server.seedFile('data.bin', content);
      strongEtag = (await _clientFor(server).stat('data.bin'))!.etag;
      expect(strongEtag, isNotEmpty);
      expect(strongEtag.startsWith('W/'), isFalse);
    });

    test('完整下载到新文件并做长度校验', () async {
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await _clientFor(server)
          .download('data.bin', dest, expectedSize: content.length);
      expect(await File(dest).readAsBytes(), content);
    });

    test('断点续传发送 Range + If-Range 并追加完成', () async {
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(server).download(
        'data.bin',
        dest,
        startAt: 100,
        expectedSize: content.length,
        etag: strongEtag,
      );
      expect(await File(dest).readAsBytes(), content);
      final get = server.requests.lastWhere((r) => r.method == 'GET');
      expect(get.range, 'bytes=100-');
      expect(get.ifRange, strongEtag);
    });

    test('服务端忽略 Range 返回 200 时从 0 重写并截断', () async {
      server.ignoreRange = true;
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(server).download(
        'data.bin',
        dest,
        startAt: 100,
        expectedSize: content.length,
        etag: strongEtag,
      );
      expect(await File(dest).readAsBytes(), content);
      final get = server.requests.lastWhere((r) => r.method == 'GET');
      expect(get.range, 'bytes=100-');
    });

    test('If-Range 不匹配导致 200 时从头覆盖重写', () async {
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(server).download(
        'data.bin',
        dest,
        startAt: 100,
        expectedSize: content.length,
        etag: '"stale-etag"',
      );
      expect(await File(dest).readAsBytes(), content);
      final get = server.requests.lastWhere((r) => r.method == 'GET');
      expect(get.ifRange, '"stale-etag"');
    });

    test('416 且本地已是完整文件时直接完成，不重下', () async {
      server.alwaysRange416 = true;
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content);
      await _clientFor(
        server,
      ).download('data.bin', dest, startAt: content.length, etag: strongEtag);
      expect(await File(dest).readAsBytes(), content);
      expect(server.requests.where((r) => r.method == 'GET').length, 1);
    });

    test('416 且本地不完整时删除重下全量', () async {
      var firstGet = true;
      server.customHandler = (request, response) async {
        if (request.method == 'GET' && firstGet) {
          firstGet = false;
          response.statusCode = 416;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */256');
          response.contentLength = 0;
          return true;
        }
        return false;
      };
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(server).download(
        'data.bin',
        dest,
        startAt: 100,
        expectedSize: content.length,
        etag: strongEtag,
      );
      expect(await File(dest).readAsBytes(), content);
      final gets = server.requests.where((r) => r.method == 'GET').toList();
      expect(gets, hasLength(2));
      expect(gets.first.range, 'bytes=100-');
      expect(gets.last.range, isNull);
      expect(gets.last.ifRange, isNull);
    });

    test('全量重试仍 416 时终止并报 range 错误，不无限循环', () async {
      server.alwaysRange416 = true;
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await expectLater(
        _clientFor(server).download(
          'data.bin',
          dest,
          startAt: 100,
          expectedSize: content.length,
          etag: strongEtag,
        ),
        _webdavCode(kWebDavErrRange),
      );
      expect(server.requests.where((r) => r.method == 'GET').length, 2);
    });

    test('弱 ETag 不发 Range/If-Range，退回全量 GET', () async {
      server.forcedEtag = 'W/"weak"';
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(server).download(
        'data.bin',
        dest,
        startAt: 100,
        expectedSize: content.length,
        etag: 'W/"weak"',
      );
      expect(await File(dest).readAsBytes(), content);
      final get = server.requests.lastWhere((r) => r.method == 'GET');
      expect(get.range, isNull);
      expect(get.ifRange, isNull);
    });

    test('缺少 ETag 时不发 If-Range，退回全量 GET', () async {
      server.forcedEtag = '';
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await File(dest).writeAsBytes(content.sublist(0, 100));
      await _clientFor(
        server,
      ).download('data.bin', dest, startAt: 100, expectedSize: content.length);
      expect(await File(dest).readAsBytes(), content);
      final get = server.requests.lastWhere((r) => r.method == 'GET');
      expect(get.range, isNull);
      expect(get.ifRange, isNull);
    });

    test('下载长度与期望不一致报 verify_failed', () async {
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      final dest = '${dir.path}/data.bin';
      await expectLater(
        _clientFor(server)
            .download('data.bin', dest, expectedSize: content.length + 10),
        _webdavCode(kWebDavErrVerifyFailed),
      );
    });

    test('下载不存在文件报 not_found', () async {
      final dir = await Directory.systemTemp.createTemp('webdav_dl_');
      addTearDown(() => dir.delete(recursive: true));
      await expectLater(
        _clientFor(server).download('missing.bin', '${dir.path}/x.bin'),
        _webdavCode(kWebDavErrNotFound),
      );
    });
  });
}
