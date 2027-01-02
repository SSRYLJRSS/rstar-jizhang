// 纯 Dart WebDAV 客户端（备份改造 B3a，dart:io HttpClient，不改 pub 依赖）。
//
// 安全边界：
// - 仅 HTTPS + HTTP Basic Auth（应用密码）；拒绝明文 HTTP、跨源重定向与
//   HTTPS→HTTP 降级，手动跟随最多 3 跳；
// - 自签证书走同步 badCertificateCallback，按 host:port 绑定 SHA-256 指纹并
//   核对证书有效期；指纹变化/未信任时阻断并保留候选信息供用户确认；
// - 连接超时仅约束建连，数据流使用空闲超时（非总时长上限）。
//
// 协议约定：
// - GET 续传带 Range + If-Range（仅强 ETag）；服务端忽略 Range 返回 200 时
//   从头覆盖，416 先核对已有长度再回退全量；
// - PUT 显式 Content-Length + If-None-Match: *，优先唯一 `.part-*` + MOVE
//   （绝对且百分号编码的 Destination、Overwrite: F），MOVE 405/501 退回直接
//   条件 PUT + 写后长度校验；412/409 可自动追 `-1`；
// - 写前用 PROPFIND 预检存在；HEAD 405/501 回退 PROPFIND；
// - PROPFIND 响应上限 4 MiB，轻量 XML 解析忽略命名空间前缀。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../network_gate.dart';
import 'backup_remote_backend.dart'
    show backupRemoteBasename, normalizeBackupRemotePath;
import 'webdav_credentials.dart';

/// 默认连接超时。
const Duration kWebDavDefaultConnectionTimeout = Duration(seconds: 15);

/// 默认数据流空闲超时（非固定总超时）。
const Duration kWebDavDefaultIdleTimeout = Duration(seconds: 30);

/// 最大重定向跳数。
const int kWebDavDefaultMaxRedirects = 3;

/// PROPFIND 响应上限（4 MiB）。
const int kWebDavMaxPropfindBytes = 4 * 1024 * 1024;

/// 文本文件（manifest/meta）读取上限。
const int kWebDavMaxTextBytes = 16 * 1024 * 1024;

const String _propfindBody =
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:"><d:prop>'
    '<d:getcontentlength/><d:getetag/><d:getlastmodified/>'
    '<d:resourcetype/><d:creationdate/>'
    '</d:prop></d:propfind>';

/// PROPFIND 解析后的远端资源。
class WebDavResource {
  /// 创建。
  const WebDavResource({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    this.etag = '',
    this.lastModified = '',
    this.createdAt = '',
    required this.url,
  });

  /// 相对应用备份根目录的路径（`/` 分隔，根为空串）。
  final String path;

  /// 资源名。
  final String name;

  /// 是否目录。
  final bool isDirectory;

  /// 字节数；服务端未提供时为 null。
  final int? size;

  /// 服务端 ETag 原文（可为弱/空）。
  final String etag;

  /// Last-Modified 原文。
  final String lastModified;

  /// Creation-Date 原文。
  final String createdAt;

  /// 解析得到的资源 URL（同源或服务端声明的路径）。
  final Uri url;
}

/// 条件上传结果。
class WebDavPutResult {
  /// 创建。
  const WebDavPutResult({
    required this.relativePath,
    required this.name,
    required this.size,
    required this.etag,
    required this.usedDirectPut,
    required this.conflictRetries,
  });

  /// 最终落盘相对路径（冲突时可能追了 `-1`）。
  final String relativePath;

  /// 最终文件名。
  final String name;

  /// 字节数。
  final int size;

  /// 写后校验读到的 ETag。
  final String etag;

  /// 是否走了 MOVE 不可用时的直接条件 PUT 回退。
  final bool usedDirectPut;

  /// 因 412/409/预检存在而追号重试的次数。
  final int conflictRetries;
}

/// WebDAV 客户端。
class WebDavClient {
  /// 创建。
  WebDavClient({
    required this.credentials,
    WebDavCertificatePolicy? certificatePolicy,
    this.connectionTimeout = kWebDavDefaultConnectionTimeout,
    this.idleTimeout = kWebDavDefaultIdleTimeout,
    this.maxRedirects = kWebDavDefaultMaxRedirects,
    this.maxPropfindBytes = kWebDavMaxPropfindBytes,
    this.maxTextBytes = kWebDavMaxTextBytes,
  }) : certificatePolicy =
           certificatePolicy ?? const WebDavCertificatePolicy() {
    credentials.validate();
  }

  /// 连接凭据（已校验 HTTPS）。
  final WebDavCredentials credentials;

  /// 证书策略。
  final WebDavCertificatePolicy certificatePolicy;

  /// 建连超时。
  final Duration connectionTimeout;

  /// 数据流空闲超时。
  final Duration idleTimeout;

  /// 最大重定向跳数。
  final int maxRedirects;

  /// PROPFIND 响应字节上限。
  final int maxPropfindBytes;

  /// 文本读取上限。
  final int maxTextBytes;

  String get _basicAuth {
    final token = base64Encode(
      utf8.encode('${credentials.username}:${credentials.appPassword}'),
    );
    return 'Basic $token';
  }

  Uri get baseUri => credentials.baseUri;

  List<String> get _rootPrefixSegments => <String>[
    ...baseUri.pathSegments.where((part) => part.isNotEmpty),
    ...credentials.normalizedRootFolder.split('/'),
  ];

  /// 相对应用备份根目录的路径 → 绝对 HTTPS URL。
  Uri _uriFor(String relativePath, {required bool directory}) {
    final normalized = normalizeBackupRemotePath(relativePath);
    final segments = <String>[
      ...baseUri.pathSegments.where((part) => part.isNotEmpty),
      ...credentials.normalizedRootFolder.split('/'),
      if (normalized.isNotEmpty) ...normalized.split('/'),
      if (directory) '',
    ];
    return Uri(
      scheme: 'https',
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      pathSegments: segments,
    );
  }

  // ---- 资源元数据/存在性 ----

  /// HEAD 读取元数据；405/501 回退 PROPFIND。不存在返回 null。
  Future<WebDavResource?> stat(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    if (normalized.isEmpty) {
      return propfind(normalized, depth: 0);
    }
    final uri = _uriFor(normalized, directory: false);
    final active = await _send('HEAD', uri);
    final status = active.response.statusCode;
    if (status >= 200 && status < 300) {
      final headers = active.response.headers;
      final contentLength = headers.contentLength;
      final resource = WebDavResource(
        path: normalized,
        name: backupRemoteBasename(normalized),
        isDirectory: false,
        size: contentLength >= 0 ? contentLength : null,
        etag: headers.value(HttpHeaders.etagHeader)?.trim() ?? '',
        lastModified:
            headers.value(HttpHeaders.lastModifiedHeader)?.trim() ?? '',
        url: uri,
      );
      await active.discard();
      if (resource.size != null) return resource;
      final viaPropfind = await propfind(normalized, depth: 0);
      return viaPropfind ?? resource;
    }
    if (status == 404 || status == 410) {
      await active.discard();
      return null;
    }
    if (status == 405 || status == 501) {
      await active.discard();
      return propfind(normalized, depth: 0);
    }
    await active.discard();
    throw _statusException(status);
  }

  /// 相对路径是否存在（元数据读取 + 405/501 回退）。
  Future<bool> exists(String relativePath) async =>
      await stat(relativePath) != null;

  /// PROPFIND 读取单个资源（Depth 0）；不存在返回 null。
  Future<WebDavResource?> propfind(String relativePath, {int depth = 0}) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    final uri = _uriFor(normalized, directory: normalized.isEmpty || depth > 0);
    final resources = await _propfindRaw(
      uri,
      depth: depth,
      requestedBase: normalized,
    );
    if (resources.isEmpty) return null;
    for (final resource in resources) {
      if (resource.path == normalized) return resource;
    }
    return resources.first;
  }

  Future<List<WebDavResource>> _propfindRaw(
    Uri uri, {
    required int depth,
    required String requestedBase,
  }) async {
    final active = await _send(
      'PROPFIND',
      uri,
      headers: <String, String>{
        'Depth': '$depth',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
      body: _Payload.bytes(utf8.encode(_propfindBody)),
    );
    final status = active.response.statusCode;
    if (status == 404 || status == 410) {
      await active.discard();
      return const <WebDavResource>[];
    }
    if (status == 405 || status == 501) {
      final code = status;
      await active.discard();
      throw WebDavException(
        kWebDavErrUnsupported,
        statusCode: code,
        message: '服务器不支持 PROPFIND',
      );
    }
    if (status != 207 && status != 200) {
      await active.discard();
      throw _statusException(status);
    }
    final bytes = await _readBytes(
      active,
      maxBytes: maxPropfindBytes,
      tooLargeCode: kWebDavErrPropfindTooLarge,
    );
    final String xml;
    try {
      xml = utf8.decode(bytes);
    } on FormatException {
      throw const WebDavException(
        kWebDavErrInvalidXml,
        message: 'PROPFIND 响应不是有效 UTF-8',
      );
    }
    return _parseMultistatus(xml, uri, requestedBase);
  }

  /// 列出目录的直接子项（Depth 1），不含自身。
  Future<List<WebDavResource>> listDirectory(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    final uri = _uriFor(normalized, directory: true);
    final all = await _propfindRaw(uri, depth: 1, requestedBase: normalized);
    return <WebDavResource>[
      for (final resource in all)
        if (resource.path != normalized) resource,
    ];
  }

  /// 写前存在性预检：先用 PROPFIND Depth 0，PROPFIND 不被支持时回退 HEAD。
  Future<bool> _existsBeforeWrite(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    try {
      final resources = await _propfindRaw(
        _uriFor(normalized, directory: false),
        depth: 0,
        requestedBase: normalized,
      );
      return resources.isNotEmpty;
    } on WebDavException catch (e) {
      if (e.code != kWebDavErrUnsupported) rethrow;
      return await stat(normalized) != null;
    }
  }

  // ---- 目录 ----

  /// 确保目录存在（逐段 MKCOL；已存在不报错）。
  Future<void> ensureDirectory(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    final rootParts = credentials.normalizedRootFolder.split('/');
    // 嵌套 rootFolder（如 backup/rstar）的父级也要逐段创建；父级缺失时
    // 直接对完整路径 MKCOL 会被服务器以 409 拒绝。
    for (var i = 1; i < rootParts.length; i++) {
      await _ensureRootAncestor(rootParts.sublist(0, i));
    }
    await _ensureDirectoryNode('', _uriFor('', directory: true));
    if (normalized.isEmpty) return;
    var current = '';
    for (final part in normalized.split('/')) {
      current = current.isEmpty ? part : '$current/$part';
      await _ensureDirectoryNode(current, _uriFor(current, directory: true));
    }
  }

  Uri _uriForRootAncestor(List<String> rootPrefix) {
    final segments = <String>[
      ...baseUri.pathSegments.where((part) => part.isNotEmpty),
      ...rootPrefix,
      '',
    ];
    return Uri(
      scheme: 'https',
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      pathSegments: segments,
    );
  }

  Future<void> _ensureRootAncestor(List<String> rootPrefix) async {
    final uri = _uriForRootAncestor(rootPrefix);
    final probe = await _send(
      'PROPFIND',
      uri,
      headers: <String, String>{
        'Depth': '0',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
      body: _Payload.bytes(utf8.encode(_propfindBody)),
    );
    final status = probe.response.statusCode;
    await probe.discard();
    if (status == 207 || status == 200) return;
    if (status != 404 && status != 410 && status != 405 && status != 501) {
      throw _statusException(status);
    }
    final created = await _send('MKCOL', uri);
    final mkcolStatus = created.response.statusCode;
    await created.discard();
    if (mkcolStatus >= 200 && mkcolStatus < 300) return;
    if (mkcolStatus == 405) return;
    throw _statusException(mkcolStatus);
  }

  Future<void> _ensureDirectoryNode(String relativePath, Uri uri) async {
    if (await _directoryExists(relativePath)) return;
    final active = await _send('MKCOL', uri);
    final status = active.response.statusCode;
    await active.discard();
    if (status >= 200 && status < 300) {
      if (!await _directoryExists(relativePath)) {
        throw WebDavException(
          kWebDavErrVerifyFailed,
          statusCode: status,
          message: '创建目录后校验失败：$relativePath',
        );
      }
      return;
    }
    if (status == 405 && await _directoryExists(relativePath)) return;
    throw _statusException(status);
  }

  Future<bool> _directoryExists(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    try {
      final resources = await _propfindRaw(
        _uriFor(normalized, directory: true),
        depth: 0,
        requestedBase: normalized,
      );
      return resources.any(
        (resource) =>
            resource.path == normalized &&
            (resource.isDirectory || normalized.isEmpty),
      );
    } on WebDavException catch (e) {
      if (e.code == kWebDavErrUnsupported) {
        final meta = await stat(normalized);
        return meta != null;
      }
      rethrow;
    }
  }

  // ---- 条件上传 ----

  /// 上传文件；[autoSequenceOnConflict] 为 true 时冲突自动追 `-1` 重试。
  Future<WebDavPutResult> putFile(
    String relativePath,
    File source, {
    bool autoSequenceOnConflict = true,
    int maxConflictRetries = 16,
  }) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    if (normalized.isEmpty) {
      throw const WebDavException(
        kWebDavErrInvalidEndpoint,
        message: 'WebDAV 上传路径不能为空',
      );
    }
    if (!await source.exists()) {
      throw WebDavException(
        kWebDavErrProtocol,
        message: '待上传文件不存在：${source.path}',
      );
    }
    final length = await source.length();
    return _put(
      normalized,
      _Payload.file(source, length),
      autoSequenceOnConflict: autoSequenceOnConflict,
      maxConflictRetries: maxConflictRetries,
    );
  }

  /// 写入字节；语义同 [putFile]。
  Future<WebDavPutResult> putBytes(
    String relativePath,
    List<int> bytes, {
    bool autoSequenceOnConflict = true,
    int maxConflictRetries = 16,
  }) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    if (normalized.isEmpty) {
      throw const WebDavException(
        kWebDavErrInvalidEndpoint,
        message: 'WebDAV 上传路径不能为空',
      );
    }
    final copy = List<int>.from(bytes);
    return _put(
      normalized,
      _Payload.bytes(copy),
      autoSequenceOnConflict: autoSequenceOnConflict,
      maxConflictRetries: maxConflictRetries,
    );
  }

  /// 写入文本。
  Future<WebDavPutResult> writeText(
    String relativePath,
    String content, {
    bool autoSequenceOnConflict = true,
    int maxConflictRetries = 16,
  }) => putBytes(
    relativePath,
    utf8.encode(content),
    autoSequenceOnConflict: autoSequenceOnConflict,
    maxConflictRetries: maxConflictRetries,
  );

  Future<WebDavPutResult> _put(
    String basePath,
    _Payload payload, {
    required bool autoSequenceOnConflict,
    required int maxConflictRetries,
  }) async {
    var target = basePath;
    var sequence = 0;
    var conflicts = 0;
    var moveSupported = true;

    void nextConflict() {
      if (!autoSequenceOnConflict || conflicts >= maxConflictRetries) {
        throw WebDavException(
          kWebDavErrConflict,
          statusCode: 412,
          message: '目标文件已存在',
        );
      }
      sequence++;
      conflicts++;
      target = _sequencePath(basePath, sequence);
    }

    while (true) {
      if (await _existsBeforeWrite(target)) {
        nextConflict();
        continue;
      }
      if (!moveSupported) {
        final targetUri = _uriFor(target, directory: false);
        final direct = await _send(
          'PUT',
          targetUri,
          headers: <String, String>{HttpHeaders.ifNoneMatchHeader: '*'},
          body: payload,
        );
        final status = direct.response.statusCode;
        await direct.discard();
        if (status == 412 || status == 409) {
          nextConflict();
          continue;
        }
        if (status < 200 || status >= 300) throw _statusException(status);
        return _verifyPut(
          target,
          payload.length,
          usedDirectPut: true,
          conflictRetries: conflicts,
        );
      }

      final partPath = _uniquePartPath(target);
      final partUri = _uriFor(partPath, directory: false);
      final uploaded = await _send(
        'PUT',
        partUri,
        headers: <String, String>{HttpHeaders.ifNoneMatchHeader: '*'},
        body: payload,
      );
      final putStatus = uploaded.response.statusCode;
      await uploaded.discard();
      if (putStatus == 412 || putStatus == 409) {
        await _deleteQuiet(partUri);
        nextConflict();
        continue;
      }
      if (putStatus < 200 || putStatus >= 300) {
        await _deleteQuiet(partUri);
        throw _statusException(putStatus);
      }

      final targetUri = _uriFor(target, directory: false);
      final moved = await _send(
        'MOVE',
        partUri,
        headers: <String, String>{
          'Destination': targetUri.toString(),
          'Overwrite': 'F',
        },
      );
      final moveStatus = moved.response.statusCode;
      await moved.discard();
      if (moveStatus == 405 || moveStatus == 501) {
        await _deleteQuiet(partUri);
        moveSupported = false;
        continue;
      }
      if (moveStatus == 412 || moveStatus == 409) {
        await _deleteQuiet(partUri);
        nextConflict();
        continue;
      }
      if (moveStatus < 200 || moveStatus >= 300) {
        await _deleteQuiet(partUri);
        throw _statusException(moveStatus);
      }
      return _verifyPut(
        target,
        payload.length,
        usedDirectPut: false,
        conflictRetries: conflicts,
      );
    }
  }

  Future<WebDavPutResult> _verifyPut(
    String target,
    int length, {
    required bool usedDirectPut,
    required int conflictRetries,
  }) async {
    final meta = await stat(target);
    if (meta == null || meta.isDirectory || meta.size != length) {
      throw WebDavException(
        kWebDavErrVerifyFailed,
        message: '写后长度校验失败（期望 $length，实际 ${meta?.size}）',
      );
    }
    return WebDavPutResult(
      relativePath: target,
      name: backupRemoteBasename(target),
      size: length,
      etag: meta.etag,
      usedDirectPut: usedDirectPut,
      conflictRetries: conflictRetries,
    );
  }

  String _sequencePath(String path, int sequence) {
    final slash = path.lastIndexOf('/');
    final dir = slash < 0 ? '' : path.substring(0, slash + 1);
    final name = slash < 0 ? path : path.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    final next = dot > 0
        ? '${name.substring(0, dot)}-$sequence${name.substring(dot)}'
        : '$name-$sequence';
    return '$dir$next';
  }

  String _uniquePartPath(String target) {
    final slash = target.lastIndexOf('/');
    final dir = slash < 0 ? '' : target.substring(0, slash + 1);
    final name = slash < 0 ? target : target.substring(slash + 1);
    return '$dir$name.part-${_randomHex(10)}';
  }

  String _randomHex(int bytes) {
    final random = Random.secure();
    final out = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      out.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }

  Future<void> _deleteQuiet(Uri uri) async {
    try {
      final active = await _send('DELETE', uri);
      await active.discard();
    } catch (_) {
      // 临时文件清理失败不覆盖主结果。
    }
  }

  // ---- 读取/下载 ----

  /// 读取文本文件；不存在返回 null。
  Future<String?> readText(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    final active = await _send('GET', _uriFor(normalized, directory: false));
    final status = active.response.statusCode;
    if (status == 404 || status == 410) {
      await active.discard();
      return null;
    }
    if (status != 200) {
      await active.discard();
      throw _statusException(status);
    }
    final bytes = await _readBytes(
      active,
      maxBytes: maxTextBytes,
      tooLargeCode: kWebDavErrVerifyFailed,
    );
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const WebDavException(
        kWebDavErrInvalidXml,
        message: '文本不是有效 UTF-8',
      );
    }
  }

  /// 下载到 [destPath]；支持断点续传、Range/If-Range 与 416/200 回退。
  Future<void> download(
    String relativePath,
    String destPath, {
    int startAt = 0,
    int? expectedSize,
    String? etag,
  }) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    final dest = File(destPath);
    await dest.parent.create(recursive: true);
    var offset = startAt < 0 ? 0 : startAt;
    var knownSize = expectedSize != null && expectedSize > 0
        ? expectedSize
        : null;
    var strongEtag = _isStrongEtag(etag) ? etag!.trim() : null;
    final explicitWeakEtag =
        (etag ?? '').trim().isNotEmpty && !_isStrongEtag(etag);

    if (offset > 0 && !explicitWeakEtag) {
      final existsNow = await dest.exists();
      final existing = existsNow ? await dest.length() : 0;
      if (knownSize != null && existing == knownSize && existing > 0) return;
      if (!existsNow || existing != offset) {
        offset = 0;
        strongEtag = null;
      } else if (strongEtag == null) {
        final meta = await stat(normalized);
        if (meta == null) {
          throw WebDavException(
            kWebDavErrNotFound,
            message: '云端文件不存在：$normalized',
          );
        }
        if (knownSize == null && meta.size != null && meta.size! > 0) {
          knownSize = meta.size;
        }
        if (knownSize != null && existing == knownSize) return;
        if (knownSize != null && offset > knownSize) {
          offset = 0;
          strongEtag = null;
        } else if (_isStrongEtag(meta.etag)) {
          strongEtag = meta.etag.trim();
        }
      }
    }
    if (offset > 0 && (strongEtag == null || explicitWeakEtag)) offset = 0;

    var forceFull = false;
    while (true) {
      final useRange = offset > 0 && strongEtag != null && !forceFull;
      final headers = <String, String>{};
      if (useRange) {
        headers[HttpHeaders.rangeHeader] = 'bytes=$offset-';
        headers[HttpHeaders.ifRangeHeader] = strongEtag;
      }
      final active = await _send(
        'GET',
        _uriFor(normalized, directory: false),
        headers: headers,
      );
      final response = active.response;
      final status = response.statusCode;
      if (status == 416) {
        final contentRange = response.headers.value(
          HttpHeaders.contentRangeHeader,
        );
        await active.discard();
        final total = _parseUnsatisfiedTotal(contentRange);
        final existing = await dest.exists() ? await dest.length() : 0;
        if ((knownSize != null && existing == knownSize && existing > 0) ||
            (total != null && existing == total && existing > 0)) {
          return;
        }
        if (forceFull || offset == 0) {
          throw WebDavException(
            kWebDavErrRange,
            statusCode: 416,
            message: '服务器拒绝 Range 请求（HTTP 416）',
          );
        }
        if (await dest.exists()) await dest.delete();
        offset = 0;
        forceFull = true;
        strongEtag = null;
        continue;
      }
      if (status != 200 && status != 206) {
        await active.discard();
        throw _statusException(status);
      }
      var append = useRange && status == 206;
      final contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final range = _parseContentRange(contentRange);
      if (append) {
        final existsNow = await dest.exists();
        final existing = existsNow ? await dest.length() : 0;
        if (!existsNow || existing != offset) {
          append = false;
          offset = 0;
        } else if (range != null && range.start != offset) {
          await active.discard();
          if (await dest.exists()) await dest.delete();
          offset = 0;
          forceFull = true;
          strongEtag = null;
          continue;
        }
      }
      final declaredTotal =
          range?.total ??
          (status == 200 && response.contentLength >= 0
              ? response.contentLength
              : null);
      final sink = dest.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      Object? failure;
      StackTrace? failureStack;
      try {
        await _pipeResponse(active, sink);
      } catch (e, st) {
        failure = e;
        failureStack = st;
      } finally {
        try {
          await sink.close();
        } catch (_) {
          // 保留原始传输错误。
        }
        active.close();
      }
      if (failure != null) {
        Error.throwWithStackTrace(failure, failureStack!);
      }
      final actual = await dest.length();
      if ((knownSize != null && actual != knownSize) ||
          (declaredTotal != null && actual != declaredTotal)) {
        throw WebDavException(
          kWebDavErrVerifyFailed,
          message: '下载长度校验失败（期望 ${knownSize ?? declaredTotal}，实际 $actual）',
        );
      }
      return;
    }
  }

  Future<int> _pipeResponse(_ActiveResponse active, IOSink sink) async {
    final iterator = StreamIterator<List<int>>(active.response);
    var received = 0;
    try {
      while (true) {
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext().timeout(idleTimeout);
        } on TimeoutException {
          throw const WebDavException(
            kWebDavErrIdleTimeout,
            message: 'WebDAV 数据流空闲超时',
          );
        }
        if (!hasNext) break;
        final chunk = iterator.current;
        received += chunk.length;
        sink.add(chunk);
      }
      return received;
    } on WebDavException {
      rethrow;
    } catch (e) {
      throw _mapStreamError(e);
    } finally {
      try {
        await iterator.cancel();
      } catch (_) {
        // 取消订阅失败不覆盖主错误。
      }
    }
  }

  // ---- 删除 ----

  /// 删除文件/目录；不存在抛 `webdav_not_found`。
  Future<void> delete(String relativePath) async {
    final normalized = normalizeBackupRemotePath(relativePath);
    if (normalized.isEmpty) {
      throw const WebDavException(
        kWebDavErrInvalidEndpoint,
        message: '拒绝删除 WebDAV 备份根目录',
      );
    }
    final active = await _send('DELETE', _uriFor(normalized, directory: false));
    final status = active.response.statusCode;
    await active.discard();
    if (status >= 200 && status < 300) return;
    throw _statusException(status);
  }

  // ---- HTTP 发送/重定向/证书/超时 ----

  Future<_ActiveResponse> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    _Payload? body,
  }) async {
    var currentUri = uri;
    var currentMethod = method;
    var currentBody = body;
    var hops = 0;
    while (true) {
      try {
        await NetworkGate.instance.guard();
      } on NetworkDisabledException {
        throw const WebDavException(
          NetworkDisabledException.code,
          message: '联网总开关已关闭',
        );
      }
      final client = HttpClient()..connectionTimeout = connectionTimeout;
      WebDavException? certificateFailure;
      client.badCertificateCallback = (cert, host, port) {
        try {
          final candidate = certificatePolicy.inspect(
            host: host,
            port: port,
            der: cert.der,
            startValidity: cert.startValidity,
            endValidity: cert.endValidity,
          );
          certificatePolicy.verify(
            certificate: candidate,
            trusted: credentials.certificates,
          );
          return true;
        } on WebDavException catch (e) {
          certificateFailure = e;
          return false;
        } catch (_) {
          certificateFailure = const WebDavException(
            kWebDavErrCertInvalid,
            message: '无法读取服务器证书',
          );
          return false;
        }
      };
      _ActiveResponse? active;
      try {
        final request = await client
            .openUrl(currentMethod, currentUri)
            .timeout(connectionTimeout);
        request.followRedirects = false;
        request.persistentConnection = false;
        for (final entry in headers.entries) {
          request.headers.set(entry.key, entry.value);
        }
        request.headers.set(HttpHeaders.authorizationHeader, _basicAuth);
        request.headers.set(HttpHeaders.acceptHeader, '*/*');
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (currentBody != null &&
            currentMethod != 'GET' &&
            currentMethod != 'HEAD') {
          request.contentLength = currentBody.length;
          await currentBody.writeTo(request);
        }
        HttpClientResponse response;
        try {
          response = await request.close().timeout(idleTimeout);
        } on TimeoutException {
          client.close(force: true);
          throw const WebDavException(
            kWebDavErrIdleTimeout,
            message: '等待 WebDAV 响应超时',
          );
        }
        active = _ActiveResponse(client, response);
        final status = response.statusCode;
        if (_isRedirect(status)) {
          final location =
              response.headers.value(HttpHeaders.locationHeader)?.trim() ?? '';
          await active.discard();
          if (location.isEmpty) {
            throw const WebDavException(
              kWebDavErrProtocol,
              message: '重定向缺少 Location',
            );
          }
          final Uri next;
          try {
            next = currentUri.resolve(location);
          } on FormatException {
            throw const WebDavException(
              kWebDavErrProtocol,
              message: '重定向 Location 非法',
            );
          }
          if (next.scheme.toLowerCase() != 'https') {
            throw const WebDavException(
              kWebDavErrInsecureRedirect,
              message: '拒绝 HTTPS→HTTP 重定向',
            );
          }
          if (!_sameOrigin(currentUri, next) || next.userInfo.isNotEmpty) {
            throw const WebDavException(
              kWebDavErrCrossOriginRedirect,
              message: '拒绝跨源重定向',
            );
          }
          if (hops >= maxRedirects) {
            throw const WebDavException(
              kWebDavErrTooManyRedirects,
              message: 'WebDAV 重定向超过最大跳数',
            );
          }
          hops++;
          if (status == 303 && currentMethod != 'HEAD') {
            currentMethod = 'GET';
            currentBody = null;
          }
          currentUri = next;
          continue;
        }
        return active;
      } on WebDavException {
        if (active != null) {
          active.close();
        } else {
          client.close(force: true);
        }
        rethrow;
      } catch (e) {
        client.close(force: true);
        if (certificateFailure != null) throw certificateFailure!;
        throw _mapOpenError(e);
      }
    }
  }

  bool _isRedirect(int status) =>
      status == 301 ||
      status == 302 ||
      status == 303 ||
      status == 307 ||
      status == 308;

  bool _sameOrigin(Uri a, Uri b) {
    final schemeA = a.scheme.toLowerCase();
    final schemeB = b.scheme.toLowerCase();
    if (schemeA != schemeB) return false;
    if (a.host.toLowerCase() != b.host.toLowerCase()) return false;
    return a.port == b.port;
  }

  WebDavException _mapOpenError(Object error) {
    if (error is WebDavException) return error;
    if (error is TimeoutException) {
      return const WebDavException(
        kWebDavErrConnectTimeout,
        message: '连接 WebDAV 超时',
      );
    }
    if (error is HandshakeException || error is TlsException) {
      return const WebDavException(
        kWebDavErrTlsFailed,
        message: 'WebDAV TLS 握手失败',
      );
    }
    if (error is SocketException) {
      final text = error.message.toLowerCase();
      if ((error.osError?.message ?? '').toLowerCase().contains('timed out') ||
          text.contains('timed out')) {
        return const WebDavException(
          kWebDavErrConnectTimeout,
          message: '连接 WebDAV 超时',
        );
      }
      return WebDavException(kWebDavErrNetwork, message: error.message);
    }
    if (error is HttpException) {
      return WebDavException(kWebDavErrNetwork, message: error.message);
    }
    return WebDavException(kWebDavErrNetwork, message: '$error');
  }

  WebDavException _mapStreamError(Object error) {
    if (error is WebDavException) return error;
    if (error is TimeoutException) {
      return const WebDavException(
        kWebDavErrIdleTimeout,
        message: 'WebDAV 数据流空闲超时',
      );
    }
    if (error is SocketException) {
      return WebDavException(kWebDavErrNetwork, message: error.message);
    }
    if (error is HttpException) {
      return WebDavException(kWebDavErrNetwork, message: error.message);
    }
    return WebDavException(kWebDavErrNetwork, message: '$error');
  }

  WebDavException _statusException(int status, {String? message}) {
    final code = switch (status) {
      401 => kWebDavErrAuthFailed,
      403 => kWebDavErrForbidden,
      404 || 410 => kWebDavErrNotFound,
      409 || 412 => kWebDavErrConflict,
      416 => kWebDavErrRange,
      429 => kWebDavErrThrottled,
      _ => kWebDavErrHttp,
    };
    return WebDavException(
      code,
      statusCode: status,
      message: message ?? 'WebDAV 请求失败（HTTP $status）',
    );
  }

  Future<Uint8List> _readBytes(
    _ActiveResponse active, {
    required int maxBytes,
    required String tooLargeCode,
  }) async {
    if (active.response.contentLength > maxBytes) {
      await active.discard();
      throw WebDavException(
        tooLargeCode,
        message: 'WebDAV 响应超过上限（$maxBytes 字节）',
      );
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    final iterator = StreamIterator<List<int>>(active.response);
    try {
      while (true) {
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext().timeout(idleTimeout);
        } on TimeoutException {
          throw const WebDavException(
            kWebDavErrIdleTimeout,
            message: 'WebDAV 数据流空闲超时',
          );
        }
        if (!hasNext) break;
        final chunk = iterator.current;
        total += chunk.length;
        if (total > maxBytes) {
          throw WebDavException(
            tooLargeCode,
            message: 'WebDAV 响应超过上限（$maxBytes 字节）',
          );
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } on WebDavException {
      rethrow;
    } catch (e) {
      throw _mapStreamError(e);
    } finally {
      try {
        await iterator.cancel();
      } catch (_) {
        // 取消订阅失败不覆盖主错误。
      }
      active.close();
    }
  }

  // ---- Range/ETag ----

  bool _isStrongEtag(String? etag) {
    final value = etag?.trim() ?? '';
    if (value.isEmpty || value == '*') return false;
    final lower = value.toLowerCase();
    return !lower.startsWith('w/');
  }

  _ContentRange? _parseContentRange(String? header) {
    if (header == null) return null;
    final match = RegExp(
      r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    if (start == null || end == null || end < start) return null;
    return _ContentRange(start: start, end: end, total: total);
  }

  int? _parseUnsatisfiedTotal(String? header) {
    if (header == null) return null;
    final match = RegExp(
      r'^bytes\s+\*/(\d+)$',
      caseSensitive: false,
    ).firstMatch(header.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  // ---- 轻量 XML 解析（忽略命名空间前缀） ----

  List<WebDavResource> _parseMultistatus(
    String xml,
    Uri requestUri,
    String requestedBase,
  ) {
    final document = _parseXml(xml);
    final responses = _descendants(document, 'response');
    final out = <WebDavResource>[];
    for (final response in responses) {
      final hrefNode = _firstChild(response, 'href');
      if (hrefNode == null) continue;
      final href = hrefNode.text.trim();
      if (href.isEmpty) continue;
      final Uri resolved;
      try {
        resolved = requestUri.resolve(href);
      } on FormatException {
        throw const WebDavException(
          kWebDavErrInvalidXml,
          message: 'PROPFIND href 非法',
        );
      }
      final relative = _relativeFromHref(resolved);
      if (relative == null) continue;
      final props = _extractProps(response);
      final isDir =
          props.isDirectory ||
          (resolved.path.endsWith('/') && relative.isNotEmpty) ||
          (relative.isEmpty && requestedBase.isEmpty);
      out.add(
        WebDavResource(
          path: relative,
          name: backupRemoteBasename(relative),
          isDirectory: isDir,
          size: props.size,
          etag: props.etag,
          lastModified: props.lastModified,
          createdAt: props.createdAt,
          url: resolved,
        ),
      );
    }
    return out;
  }

  _PropfindProps _extractProps(_XmlNode response) {
    var isDirectory = false;
    int? size;
    var etag = '';
    var lastModified = '';
    var createdAt = '';
    final propstats = _children(response, 'propstat');
    if (propstats.isEmpty) {
      final directProp = _firstChild(response, 'prop');
      if (directProp != null) {
        final parsed = _readProp(directProp);
        isDirectory = parsed.isDirectory;
        size = parsed.size;
        etag = parsed.etag;
        lastModified = parsed.lastModified;
        createdAt = parsed.createdAt;
      }
      return _PropfindProps(
        isDirectory: isDirectory,
        size: size,
        etag: etag,
        lastModified: lastModified,
        createdAt: createdAt,
      );
    }
    for (final propstat in propstats) {
      final statusNode = _firstChild(propstat, 'status');
      final statusText = statusNode?.text.trim() ?? '';
      final code = _statusCode(statusText);
      if (statusText.isNotEmpty &&
          (code == null || code < 200 || code >= 300)) {
        continue;
      }
      final prop = _firstChild(propstat, 'prop');
      if (prop == null) continue;
      final parsed = _readProp(prop);
      if (parsed.isDirectory) isDirectory = true;
      if (parsed.size != null) size = parsed.size;
      if (parsed.etag.isNotEmpty) etag = parsed.etag;
      if (parsed.lastModified.isNotEmpty) lastModified = parsed.lastModified;
      if (parsed.createdAt.isNotEmpty) createdAt = parsed.createdAt;
    }
    return _PropfindProps(
      isDirectory: isDirectory,
      size: size,
      etag: etag,
      lastModified: lastModified,
      createdAt: createdAt,
    );
  }

  _PropfindProps _readProp(_XmlNode prop) {
    var isDirectory = false;
    int? size;
    var etag = '';
    var lastModified = '';
    var createdAt = '';
    for (final node in _descendants(prop, '')) {
      switch (node.name) {
        case 'resourcetype':
          if (_descendants(node, 'collection').isNotEmpty) {
            isDirectory = true;
          }
        case 'getcontentlength':
          final value = node.text.trim();
          if (value.isNotEmpty) size = int.tryParse(value);
        case 'getetag':
          etag = node.text.trim();
        case 'getlastmodified':
          lastModified = node.text.trim();
        case 'creationdate':
          createdAt = node.text.trim();
      }
    }
    return _PropfindProps(
      isDirectory: isDirectory,
      size: size,
      etag: etag,
      lastModified: lastModified,
      createdAt: createdAt,
    );
  }

  String? _relativeFromHref(Uri href) {
    final prefix = _rootPrefixSegments;
    var segments = href.pathSegments.where((part) => part.isNotEmpty).toList();
    if (segments.length < prefix.length) return null;
    for (var i = 0; i < prefix.length; i++) {
      if (segments[i] != prefix[i]) return null;
    }
    segments = segments.sublist(prefix.length);
    for (final segment in segments) {
      if (segment.contains('/') || segment.contains('\\')) {
        throw const WebDavException(
          kWebDavErrInvalidXml,
          message: 'PROPFIND href 含非法路径段',
        );
      }
    }
    try {
      return normalizeBackupRemotePath(segments.join('/'));
    } on FormatException {
      throw const WebDavException(
        kWebDavErrInvalidXml,
        message: 'PROPFIND href 路径非法',
      );
    }
  }

  int? _statusCode(String text) {
    final match = RegExp(r'\b(\d{3})\b').firstMatch(text);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  _XmlNode _parseXml(String xml) {
    final root = _XmlNode('#document');
    final stack = <_XmlNode>[root];
    var index = 0;
    while (index < xml.length) {
      final lt = xml.indexOf('<', index);
      if (lt < 0) {
        _appendText(stack.last, xml.substring(index));
        break;
      }
      if (lt > index) {
        _appendText(stack.last, xml.substring(index, lt));
      }
      if (xml.startsWith('<!--', lt)) {
        final end = xml.indexOf('-->', lt + 4);
        if (end < 0) {
          throw const WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML 注释未闭合',
          );
        }
        index = end + 3;
        continue;
      }
      if (xml.startsWith('<![CDATA[', lt)) {
        final end = xml.indexOf(']]>', lt + 9);
        if (end < 0) {
          throw const WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML CDATA 未闭合',
          );
        }
        stack.last.textBuffer.write(xml.substring(lt + 9, end));
        index = end + 3;
        continue;
      }
      if (xml.startsWith('<?', lt)) {
        final end = xml.indexOf('?>', lt + 2);
        if (end < 0) {
          throw const WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML 处理指令未闭合',
          );
        }
        index = end + 2;
        continue;
      }
      if (xml.startsWith('<!', lt)) {
        final end = _findTagEnd(xml, lt + 2);
        if (end < 0) {
          throw const WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML 声明未闭合',
          );
        }
        index = end + 1;
        continue;
      }
      final gt = _findTagEnd(xml, lt + 1);
      if (gt < 0) {
        throw const WebDavException(kWebDavErrInvalidXml, message: 'XML 标签未闭合');
      }
      final raw = xml.substring(lt + 1, gt).trim();
      index = gt + 1;
      if (raw.isEmpty) {
        throw const WebDavException(kWebDavErrInvalidXml, message: 'XML 空标签');
      }
      if (raw.startsWith('/')) {
        final closeName = _localName(raw.substring(1).trim());
        if (stack.length <= 1 || stack.last.name != closeName) {
          throw WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML 结束标签不匹配：$closeName',
          );
        }
        stack.removeLast();
        continue;
      }
      var selfClosing = raw.endsWith('/');
      final body = selfClosing
          ? raw.substring(0, raw.length - 1).trimRight()
          : raw;
      final parsed = _parseStartTag(body);
      final node = _XmlNode(parsed.name)..attributes.addAll(parsed.attributes);
      stack.last.children.add(node);
      if (!selfClosing) {
        if (stack.length > 128) {
          throw const WebDavException(
            kWebDavErrInvalidXml,
            message: 'XML 嵌套过深',
          );
        }
        stack.add(node);
      }
    }
    if (stack.length != 1) {
      throw const WebDavException(kWebDavErrInvalidXml, message: 'XML 文档未闭合');
    }
    return root;
  }

  _StartTag _parseStartTag(String text) {
    var index = 0;
    while (index < text.length && _isXmlSpace(text.codeUnitAt(index))) {
      index++;
    }
    final nameStart = index;
    while (index < text.length) {
      final code = text.codeUnitAt(index);
      if (_isXmlSpace(code) || code == 0x3d) break;
      index++;
    }
    final rawName = text.substring(nameStart, index);
    if (rawName.isEmpty) {
      throw const WebDavException(kWebDavErrInvalidXml, message: 'XML 标签名为空');
    }
    final attributes = <String, String>{};
    while (index < text.length) {
      while (index < text.length && _isXmlSpace(text.codeUnitAt(index))) {
        index++;
      }
      if (index >= text.length) break;
      final attrStart = index;
      while (index < text.length) {
        final code = text.codeUnitAt(index);
        if (_isXmlSpace(code) || code == 0x3d) break;
        index++;
      }
      final attrName = text.substring(attrStart, index);
      while (index < text.length && _isXmlSpace(text.codeUnitAt(index))) {
        index++;
      }
      if (index >= text.length || text.codeUnitAt(index) != 0x3d) {
        throw const WebDavException(
          kWebDavErrInvalidXml,
          message: 'XML 属性缺少 =',
        );
      }
      index++;
      while (index < text.length && _isXmlSpace(text.codeUnitAt(index))) {
        index++;
      }
      if (index >= text.length) {
        throw const WebDavException(kWebDavErrInvalidXml, message: 'XML 属性缺少值');
      }
      final quote = text.codeUnitAt(index);
      if (quote != 0x22 && quote != 0x27) {
        throw const WebDavException(
          kWebDavErrInvalidXml,
          message: 'XML 属性值缺少引号',
        );
      }
      index++;
      final valueStart = index;
      while (index < text.length && text.codeUnitAt(index) != quote) {
        index++;
      }
      if (index >= text.length) {
        throw const WebDavException(
          kWebDavErrInvalidXml,
          message: 'XML 属性值未闭合',
        );
      }
      final value = _decodeXmlEntities(text.substring(valueStart, index));
      index++;
      attributes[attrName] = value;
    }
    return _StartTag(_localName(rawName), attributes);
  }

  int _findTagEnd(String text, int start) {
    var quote = 0;
    for (var i = start; i < text.length; i++) {
      final code = text.codeUnitAt(i);
      if (quote != 0) {
        if (code == quote) quote = 0;
        continue;
      }
      if (code == 0x22 || code == 0x27) {
        quote = code;
        continue;
      }
      if (code == 0x3e) return i;
    }
    return -1;
  }

  bool _isXmlSpace(int code) =>
      code == 0x20 || code == 0x09 || code == 0x0a || code == 0x0d;

  String _localName(String raw) {
    final colon = raw.lastIndexOf(':');
    final local = colon < 0 ? raw : raw.substring(colon + 1);
    return local.toLowerCase();
  }

  void _appendText(_XmlNode node, String raw) {
    if (raw.isEmpty) return;
    node.textBuffer.write(_decodeXmlEntities(raw));
  }

  String _decodeXmlEntities(String text) {
    if (!text.contains('&')) return text;
    final out = StringBuffer();
    var index = 0;
    while (index < text.length) {
      final amp = text.indexOf('&', index);
      if (amp < 0) {
        out.write(text.substring(index));
        break;
      }
      if (amp > index) out.write(text.substring(index, amp));
      final semi = text.indexOf(';', amp + 1);
      if (semi < 0) {
        out.write(text.substring(amp));
        break;
      }
      final entity = text.substring(amp + 1, semi);
      final decoded = _decodeEntity(entity);
      if (decoded == null) {
        out.write(text.substring(amp, semi + 1));
      } else {
        out.write(decoded);
      }
      index = semi + 1;
    }
    return out.toString();
  }

  String? _decodeEntity(String entity) {
    switch (entity) {
      case 'amp':
        return '&';
      case 'lt':
        return '<';
      case 'gt':
        return '>';
      case 'quot':
        return '"';
      case 'apos':
        return "'";
    }
    if (entity.startsWith('#x') || entity.startsWith('#X')) {
      final value = int.tryParse(entity.substring(2), radix: 16);
      return value == null ? null : String.fromCharCode(value);
    }
    if (entity.startsWith('#')) {
      final value = int.tryParse(entity.substring(1));
      return value == null ? null : String.fromCharCode(value);
    }
    return null;
  }

  List<_XmlNode> _descendants(_XmlNode node, String localName) {
    final out = <_XmlNode>[];
    for (final child in node.children) {
      if (localName.isEmpty || child.name == localName) out.add(child);
      out.addAll(_descendants(child, localName));
    }
    return out;
  }

  List<_XmlNode> _children(_XmlNode node, String localName) =>
      node.children.where((child) => child.name == localName).toList();

  _XmlNode? _firstChild(_XmlNode node, String localName) {
    for (final child in node.children) {
      if (child.name == localName) return child;
    }
    return null;
  }
}

class _ContentRange {
  const _ContentRange({required this.start, required this.end, this.total});
  final int start;
  final int end;
  final int? total;
}

class _PropfindProps {
  const _PropfindProps({
    required this.isDirectory,
    this.size,
    this.etag = '',
    this.lastModified = '',
    this.createdAt = '',
  });
  final bool isDirectory;
  final int? size;
  final String etag;
  final String lastModified;
  final String createdAt;
}

class _StartTag {
  const _StartTag(this.name, this.attributes);
  final String name;
  final Map<String, String> attributes;
}

class _XmlNode {
  _XmlNode(this.name);
  final String name;
  final Map<String, String> attributes = <String, String>{};
  final List<_XmlNode> children = <_XmlNode>[];
  final StringBuffer textBuffer = StringBuffer();
  String get text => textBuffer.toString();
}

class _Payload {
  _Payload.bytes(List<int> bytes)
    : length = bytes.length,
      _write = ((HttpClientRequest request) async {
        request.add(bytes);
      });

  _Payload.file(File file, this.length)
    : _write = ((HttpClientRequest request) async {
        await request.addStream(file.openRead());
      });

  final int length;
  final Future<void> Function(HttpClientRequest request) _write;
  Future<void> writeTo(HttpClientRequest request) => _write(request);
}

class _ActiveResponse {
  _ActiveResponse(this._client, this.response);
  final HttpClient _client;
  final HttpClientResponse response;
  var _closed = false;

  Future<void> discard() async {
    if (_closed) return;
    try {
      await response.listen(null).cancel();
    } catch (_) {
      // 丢弃响应体失败不影响连接关闭。
    }
    close();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}
