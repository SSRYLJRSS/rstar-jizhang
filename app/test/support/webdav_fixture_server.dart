// 本地 TLS WebDAV 夹具服务器（单测专用，合成数据/证书）。
//
// 用真实 HttpServer.bindSecure 驱动 dart:io HttpClient：覆盖多服务端
// PROPFIND/PUT/MOVE XML 变体、条件写、Range/ETag、重定向与超时故障。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'webdav_test_certs.dart';

String _appPathOf(Uri uri) {
  final segments = uri.pathSegments.where((part) => part.isNotEmpty).toList();
  if (segments.isNotEmpty && segments.first == 'dav') {
    return segments.sublist(1).join('/');
  }
  return segments.join('/');
}

/// 夹具模拟的服务端类型。
enum WebDavFixtureVariant { nutstore, nextcloud, synology, alist }

/// 记录到的请求（头字段名统一小写）。
class WebDavTestRequest {
  WebDavTestRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Uint8List body;

  String get appPath => _appPathOf(uri);

  String? get authorization => headers[HttpHeaders.authorizationHeader];
  String? get range => headers[HttpHeaders.rangeHeader];
  String? get ifRange => headers[HttpHeaders.ifRangeHeader];
  String? get ifNoneMatch => headers[HttpHeaders.ifNoneMatchHeader];
  String? get destination => headers['destination'];
  String? get overwrite => headers['overwrite'];
  String? get depth => headers['depth'];
  int? get contentLength =>
      int.tryParse(headers[HttpHeaders.contentLengthHeader] ?? '');
}

/// 内存 WebDAV 服务器（文件/目录都在 RAM，不接触真实磁盘）。
class WebDavFixtureServer {
  WebDavFixtureServer._(this.variant, this._server) {
    _server.listen(_handle, onError: (_) {});
  }

  /// 启动夹具服务器。
  static Future<WebDavFixtureServer> start({
    WebDavFixtureVariant variant = WebDavFixtureVariant.nutstore,
    int port = 0,
    bool useCertB = false,
  }) async {
    final cert = useCertB ? kWebDavTestCertB : kWebDavTestCertA;
    final key = useCertB ? kWebDavTestKeyB : kWebDavTestKeyA;
    final context = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(cert))
      ..usePrivateKeyBytes(utf8.encode(key));
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      port,
      context,
      shared: true,
    );
    return WebDavFixtureServer._(variant, server);
  }

  final WebDavFixtureVariant variant;
  final HttpServer _server;

  int get port => _server.port;
  String get baseUrl => 'https://127.0.0.1:$port/dav/';

  /// 记录的所有请求。
  final List<WebDavTestRequest> requests = <WebDavTestRequest>[];

  /// 文件：键为相对 `/dav/` 的路径（含应用根目录名）。
  final Map<String, Uint8List> files = <String, Uint8List>{};

  /// 目录：键同上。
  final Set<String> dirs = <String>{};

  int _etagSeq = 0;
  final Map<String, String> _etags = <String, String>{};
  final Map<String, String> _modified = <String, String>{};

  // ---- 可注入故障 ----

  /// 重定向：返回非 null 即直接发该状态码与 Location。
  ({int status, String location})? Function(WebDavTestRequest request)?
  redirectFor;

  /// HEAD 固定返回状态（405/501 用于回退 PROPFIND）。
  int? headStatus;

  /// PROPFIND 固定返回状态（非 207/200 原样返回）。
  int? propfindStatus;

  /// PROPFIND 覆盖响应体（用于 >4 MiB 上限测试）。
  Future<void> Function(WebDavTestRequest request, HttpResponse response)?
  propfindOverride;

  /// MOVE 不支持时返回 405/501；null 表示支持。
  int? moveUnsupportedStatus;

  /// 前 N 次 PUT 失败状态队列（如 [412] 或 [409]）。
  final List<int> putFailureStatuses = <int>[];

  /// 前 N 次 MOVE 失败状态队列。
  final List<int> moveFailureStatuses = <int>[];

  /// 条件头冲突时返回 412 还是 409。
  int conflictStatus = 412;

  /// 忽略 If-None-Match / Overwrite: F（模拟不合规服务端）。
  bool ignoreConditionalHeaders = false;

  /// 忽略 Range/If-Range，始终 200 全量返回。
  bool ignoreRange = false;

  /// Range 始终 416。
  bool alwaysRange416 = false;

  /// 若 Range 起点超过文件长度，返回 416（默认 true）。
  bool rangeOutOfBounds416 = true;

  /// 强制 GET 返回的 ETag（如 `W/"weak"`）；空串表示不返回 ETag。
  String? forcedEtag;

  /// 强制 HEAD 不返回 Content-Length（触发 PROPFIND 元数据回退）。
  bool omitHeadContentLength = false;

  /// HEAD 回报大小相对实际文件加该偏移（校验失败测试）。
  int headSizeDelta = 0;

  /// PUT 实际只存前 `length - dropBytesOnPut` 字节（写后校验失败测试）。
  int dropBytesOnPut = 0;

  /// PUT 前钩子（并发上传测试可在此阻塞首个请求）。
  Future<void> Function(WebDavTestRequest request)? beforePut;

  /// `v5/meta/` 下的 PUT 固定返回 500（meta 写入 best-effort 测试）。
  bool failV5MetaWrites = false;

  /// GET 包体发送前延迟（配合短 idleTimeout）。
  Duration? getBodyDelay;

  /// 自定义请求钩子；返回 true 表示已处理。
  FutureOr<bool> Function(WebDavTestRequest request, HttpResponse response)?
  customHandler;

  Future<void> close() => _server.close(force: true);

  /// 预置文件（自动创建父目录）。
  void seedFile(String relativeAppPath, List<int> bytes) {
    final path = 'R星记账备份/$relativeAppPath';
    _ensureParentDirs(path);
    files[path] = Uint8List.fromList(bytes);
    _bumpMeta(path);
  }

  /// 预置空目录。
  void seedDir(String relativeAppPath) {
    final core = relativeAppPath.replaceAll(RegExp(r'^/+|/+$'), '');
    final path = core.isEmpty ? 'R星记账备份' : 'R星记账备份/$core';
    final parts = path.split('/');
    var current = '';
    for (final part in parts) {
      current = current.isEmpty ? part : '$current/$part';
      dirs.add(current);
    }
  }

  void _ensureParentDirs(String path) {
    final parts = path.split('/');
    var current = '';
    for (var i = 0; i < parts.length - 1; i++) {
      current = current.isEmpty ? parts[i] : '$current/${parts[i]}';
      dirs.add(current);
    }
  }

  void _bumpMeta(String path) {
    _etagSeq++;
    _etags[path] = '"e$_etagSeq"';
    _modified[path] = 'Sat, 02 Jan 2027 00:00:0${_etagSeq % 10} GMT';
  }

  String _etagOf(String path) => forcedEtag ?? _etags[path] ?? '"e0"';

  Future<void> _handle(HttpRequest request) async {
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    Uint8List body = Uint8List(0);
    if (request.method == 'PUT' ||
        request.method == 'PROPFIND' ||
        request.method == 'POST') {
      final chunks = <List<int>>[];
      await for (final chunk in request) {
        chunks.add(chunk);
      }
      body = Uint8List.fromList(chunks.expand((part) => part).toList());
    }
    final recorded = WebDavTestRequest(
      method: request.method,
      uri: request.uri,
      headers: headers,
      body: body,
    );
    requests.add(recorded);
    final response = request.response;
    try {
      final custom = customHandler;
      if (custom != null && await custom(recorded, response)) {
        await response.close();
        return;
      }
      final redirect = redirectFor?.call(recorded);
      if (redirect != null) {
        response.statusCode = redirect.status;
        response.headers.set(HttpHeaders.locationHeader, redirect.location);
        await response.close();
        return;
      }
      switch (request.method) {
        case 'PROPFIND':
          await _handlePropfind(recorded, response);
        case 'HEAD':
          await _handleHead(recorded, response);
        case 'GET':
          await _handleGet(recorded, response);
        case 'PUT':
          await _handlePut(recorded, response, body);
        case 'MOVE':
          await _handleMove(recorded, response);
        case 'MKCOL':
          await _handleMkcol(recorded, response);
        case 'DELETE':
          await _handleDelete(recorded, response);
        default:
          response.statusCode = HttpStatus.methodNotAllowed;
          await response.close();
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {
        // 测试结束/超时后可能已关闭。
      }
    }
  }

  Future<void> _handlePropfind(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final override = propfindOverride;
    if (override != null) {
      await override(request, response);
      return;
    }
    final forced = propfindStatus;
    if (forced != null) {
      response.statusCode = forced;
      await response.close();
      return;
    }
    final path = request.appPath;
    final isDir = dirs.contains(path);
    final isFile = files.containsKey(path);
    if (!isDir && !isFile) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final depth = request.depth == '1' ? 1 : 0;
    final entries = <({String path, bool isDir})>[(path: path, isDir: isDir)];
    if (depth == 1 && isDir) {
      for (final dir in dirs) {
        if (dir == path) continue;
        if (_parentOf(dir) == path) entries.add((path: dir, isDir: true));
      }
      for (final file in files.keys) {
        if (_parentOf(file) == path) entries.add((path: file, isDir: false));
      }
      entries.sort((a, b) => a.path.compareTo(b.path));
    }
    final xml = _buildMultistatus(request, entries);
    final bytes = utf8.encode(xml);
    response.statusCode = 207;
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/xml; charset=utf-8',
    );
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }

  Future<void> _handleHead(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final forced = headStatus;
    if (forced != null) {
      response.statusCode = forced;
      await response.close();
      return;
    }
    final path = request.appPath;
    final bytes = files[path];
    if (bytes == null) {
      response.statusCode = dirs.contains(path) ? 200 : 404;
      await response.close();
      return;
    }
    response.statusCode = 200;
    if (!omitHeadContentLength) {
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        '${bytes.length + headSizeDelta < 0 ? 0 : bytes.length + headSizeDelta}',
      );
    }
    final etag = _etagOf(path);
    if (etag.isNotEmpty) response.headers.set(HttpHeaders.etagHeader, etag);
    response.headers.set(
      HttpHeaders.lastModifiedHeader,
      _modified[path] ?? 'Sat, 02 Jan 2027 00:00:00 GMT',
    );
    await response.close();
  }

  Future<void> _handleGet(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final path = request.appPath;
    final bytes = files[path];
    if (bytes == null) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    final delay = getBodyDelay;
    if (alwaysRange416) {
      response.statusCode = 416;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${bytes.length}',
      );
      await response.close();
      return;
    }
    final etag = _etagOf(path);
    final ifRange = request.ifRange;
    final rangeIgnoredByIfRange =
        !ignoreConditionalHeaders &&
        ifRange != null &&
        ifRange.isNotEmpty &&
        ifRange != etag;
    if (etag.isNotEmpty) response.headers.set(HttpHeaders.etagHeader, etag);
    if (ignoreRange || rangeIgnoredByIfRange) {
      response.statusCode = 200;
      response.contentLength = bytes.length;
      if (delay != null) {
        response.add(bytes.sublist(0, bytes.length ~/ 2));
        await response.flush();
        await Future<void>.delayed(delay);
        response.add(bytes.sublist(bytes.length ~/ 2));
      } else {
        response.add(bytes);
      }
      await response.close();
      return;
    }
    final rangeHeader = request.range;
    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final startText = rangeHeader
          .substring('bytes='.length)
          .split('-')
          .first
          .trim();
      final start = int.tryParse(startText) ?? 0;
      if ((start >= bytes.length && bytes.isNotEmpty) ||
          (start > 0 && bytes.isEmpty)) {
        if (rangeOutOfBounds416) {
          response.statusCode = 416;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */${bytes.length}',
          );
          await response.close();
          return;
        }
      }
      final end = bytes.length - 1;
      final part = start <= end ? bytes.sublist(start) : Uint8List(0);
      response.statusCode = 206;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
      response.contentLength = part.length;
      response.add(part);
      await response.close();
      return;
    }
    response.statusCode = 200;
    response.contentLength = bytes.length;
    if (delay != null) {
      response.add(bytes.sublist(0, bytes.length ~/ 2));
      await response.flush();
      await Future<void>.delayed(delay);
      response.add(bytes.sublist(bytes.length ~/ 2));
    } else {
      response.add(bytes);
    }
    await response.close();
  }

  Future<void> _handlePut(
    WebDavTestRequest request,
    HttpResponse response,
    Uint8List body,
  ) async {
    if (putFailureStatuses.isNotEmpty) {
      response.statusCode = putFailureStatuses.removeAt(0);
      await response.close();
      return;
    }
    final path = request.appPath;
    if (failV5MetaWrites && path.contains('/v5/meta/')) {
      response.statusCode = HttpStatus.internalServerError;
      await response.close();
      return;
    }
    final before = beforePut;
    if (before != null) await before(request);
    final conditional =
        !ignoreConditionalHeaders &&
        request.ifNoneMatch != null &&
        request.ifNoneMatch!.contains('*');
    if (conditional && files.containsKey(path)) {
      response.statusCode = conflictStatus;
      await response.close();
      return;
    }
    final parent = _parentOf(path);
    if (parent.isNotEmpty && !dirs.contains(parent)) {
      response.statusCode = HttpStatus.conflict;
      await response.close();
      return;
    }
    final drop = dropBytesOnPut > 0
        ? (body.length - dropBytesOnPut).clamp(0, body.length)
        : body.length;
    files[path] = Uint8List.fromList(body.sublist(0, drop));
    _bumpMeta(path);
    response.statusCode = HttpStatus.created;
    final etag = _etagOf(path);
    if (etag.isNotEmpty) response.headers.set(HttpHeaders.etagHeader, etag);
    await response.close();
  }

  Future<void> _handleMove(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final unsupported = moveUnsupportedStatus;
    if (unsupported != null) {
      response.statusCode = unsupported;
      await response.close();
      return;
    }
    if (moveFailureStatuses.isNotEmpty) {
      response.statusCode = moveFailureStatuses.removeAt(0);
      await response.close();
      return;
    }
    final source = request.appPath;
    final destination = request.destination;
    if (destination == null || destination.isEmpty) {
      response.statusCode = 400;
      await response.close();
      return;
    }
    final destUri = Uri.parse(destination);
    final destPath = _appPathOf(destUri);
    final bytes = files[source];
    if (bytes == null) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    final overwriteDisabled =
        !ignoreConditionalHeaders &&
        (request.overwrite ?? '').toUpperCase() == 'F';
    if (overwriteDisabled && files.containsKey(destPath)) {
      response.statusCode = conflictStatus;
      await response.close();
      return;
    }
    final parent = _parentOf(destPath);
    if (parent.isNotEmpty && !dirs.contains(parent)) {
      response.statusCode = HttpStatus.conflict;
      await response.close();
      return;
    }
    files.remove(source);
    files[destPath] = bytes;
    _etags.remove(source);
    _bumpMeta(destPath);
    response.statusCode = HttpStatus.created;
    final etag = _etagOf(destPath);
    if (etag.isNotEmpty) response.headers.set(HttpHeaders.etagHeader, etag);
    await response.close();
  }

  Future<void> _handleMkcol(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final path = request.appPath;
    if (dirs.contains(path) || files.containsKey(path)) {
      response.statusCode = HttpStatus.methodNotAllowed;
      await response.close();
      return;
    }
    final parent = _parentOf(path);
    // 应用根目录的父级是服务端 base path，视为存在。
    if (parent.isNotEmpty && !dirs.contains(parent)) {
      response.statusCode = HttpStatus.conflict;
      await response.close();
      return;
    }
    dirs.add(path);
    response.statusCode = HttpStatus.created;
    await response.close();
  }

  Future<void> _handleDelete(
    WebDavTestRequest request,
    HttpResponse response,
  ) async {
    final path = request.appPath;
    if (files.remove(path) != null) {
      _etags.remove(path);
      response.statusCode = HttpStatus.noContent;
    } else if (dirs.remove(path)) {
      response.statusCode = HttpStatus.noContent;
    } else {
      response.statusCode = HttpStatus.notFound;
    }
    await response.close();
  }

  String _buildMultistatus(
    WebDavTestRequest request,
    List<({String path, bool isDir})> entries,
  ) {
    switch (variant) {
      case WebDavFixtureVariant.nextcloud:
        return _buildWithPrefix(
          request,
          entries,
          prefix: 'd',
          absoluteHref: false,
          twoPropstats: true,
        );
      case WebDavFixtureVariant.synology:
        return _buildWithPrefix(
          request,
          entries,
          prefix: 'D',
          absoluteHref: true,
          twoPropstats: false,
        );
      case WebDavFixtureVariant.alist:
        return _buildWithPrefix(
          request,
          entries,
          prefix: '',
          absoluteHref: false,
          twoPropstats: false,
          defaultNamespace: true,
        );
      case WebDavFixtureVariant.nutstore:
        return _buildWithPrefix(
          request,
          entries,
          prefix: 'd',
          absoluteHref: false,
          twoPropstats: false,
        );
    }
  }

  String _buildWithPrefix(
    WebDavTestRequest request,
    List<({String path, bool isDir})> entries, {
    required String prefix,
    required bool absoluteHref,
    required bool twoPropstats,
    bool defaultNamespace = false,
  }) {
    final q = prefix.isEmpty ? '' : '$prefix:';
    String open(String name) => '<$q$name>';
    String close(String name) => '</$q$name>';
    String empty(String name) => '<$q$name/>';
    String elem(String name, String value) =>
        '${open(name)}${_xmlEscape(value)}${close(name)}';
    final ns = defaultNamespace ? 'xmlns="DAV:"' : 'xmlns:$prefix="DAV:"';
    final rootOpen = prefix.isEmpty
        ? '<multistatus $ns>'
        : open('multistatus').replaceFirst('>', ' $ns>');
    final out = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?>')
      ..write(rootOpen);
    for (final entry in entries) {
      out
        ..write(open('response'))
        ..write(
          elem(
            'href',
            _hrefFor(request, entry.path, entry.isDir, absoluteHref),
          ),
        );
      if (twoPropstats) {
        out
          ..write(open('propstat'))
          ..write(open('prop'))
          ..write(elem('getetag', _etagOf(entry.path)))
          ..write(
            elem(
              'getlastmodified',
              _modified[entry.path] ?? 'Sat, 02 Jan 2027 00:00:00 GMT',
            ),
          )
          ..write(open('resourcetype'));
        if (entry.isDir) out.write(empty('collection'));
        out
          ..write(close('resourcetype'))
          ..write(close('prop'))
          ..write(elem('status', 'HTTP/1.1 200 OK'))
          ..write(close('propstat'))
          ..write(open('propstat'))
          ..write(open('prop'))
          ..write(elem('getcontentlength', '${files[entry.path]?.length ?? 0}'))
          ..write(close('prop'))
          ..write(elem('status', 'HTTP/1.1 200 OK'))
          ..write(close('propstat'));
      } else {
        out
          ..write(open('propstat'))
          ..write(open('prop'))
          ..write(open('resourcetype'));
        if (entry.isDir) out.write(empty('collection'));
        out.write(close('resourcetype'));
        if (!entry.isDir) {
          out.write(
            elem('getcontentlength', '${files[entry.path]?.length ?? 0}'),
          );
        }
        out
          ..write(elem('getetag', _etagOf(entry.path)))
          ..write(
            elem(
              'getlastmodified',
              _modified[entry.path] ?? 'Sat, 02 Jan 2027 00:00:00 GMT',
            ),
          )
          ..write(close('prop'))
          ..write(elem('status', 'HTTP/1.1 200 OK'))
          ..write(close('propstat'));
      }
      out.write(close('response'));
    }
    out.write(close('multistatus'));
    return out.toString();
  }

  String _hrefFor(
    WebDavTestRequest request,
    String appPath,
    bool isDir,
    bool absolute,
  ) {
    final segments = <String>[
      'dav',
      ...appPath.split('/').where((part) => part.isNotEmpty),
    ];
    final path = Uri(
      scheme: 'https',
      host: '127.0.0.1',
      port: request.uri.port,
      pathSegments: <String>[...segments, if (isDir) ''],
    ).path;
    if (absolute) {
      return 'https://127.0.0.1:${request.uri.port}$path';
    }
    return path;
  }

  String _xmlEscape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  static String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? '' : path.substring(0, slash);
  }
}
