// FX 网络传输层、稳定错误与请求 URL 构建。
//
// 只用 SDK 内置的 dart:io（不引入网络框架）；汇率是附加能力，单次请求
// 5 秒超时、禁跟随重定向、响应体有上限。错误统一转成 `FX_ERR:<code>: `
// 形式，供 `fxErrorText` 映射本地化文案，不把底层异常串展示给用户。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../network_gate.dart';
import '../rust/api.dart' show FxQuoteInput;

/// 稳定 FX 错误前缀（与 Rust 侧 `FX_ERR:<code>: ` 对齐）。
const String kFxErrorPrefix = 'FX_ERR:';

/// 单次 FX 请求（含读完响应体）的超时。
const Duration kFxRequestTimeout = Duration(seconds: 5);

/// FX 响应体上限（目录/报价 JSON 与 ECB XML 远小于此值）。
const int kMaxFxResponseBytes = 512 * 1024;

/// 自托管 URL 最大长度（与 Rust 侧校验一致）。
const int kMaxFxSelfHostUrlLength = 512;

/// 拼好查询串后的完整请求 URL 上限。
const int kMaxFxUrlLength = 2048;

/// 默认汇率源顺序（Frankfurter 主、ECB 兜底）。
const List<String> kFxDefaultSourceOrder = <String>['frankfurter', 'ecb'];

/// 一次 FX HTTP 响应快照（传输层可注入假实现，测试不联网）。
class FxHttpResponse {
  /// 创建响应。
  const FxHttpResponse({
    required this.statusCode,
    this.headers = const <String, String>{},
    this.body = '',
  });

  /// HTTP 状态码。
  final int statusCode;

  /// 响应头（键名统一小写）。
  final Map<String, String> headers;

  /// 响应体文本。
  final String body;
}

/// FX 传输层抽象。
abstract class FxTransport {
  /// 发 GET；[followRedirects] 默认 false（不跟随重定向）。
  Future<FxHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = false,
  });
}

/// 生产传输层：`dart:io HttpClient`，带建连/整体超时、禁重定向与体积上限。
class HttpFxTransport implements FxTransport {
  /// 创建传输层。
  const HttpFxTransport();

  @override
  Future<FxHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = false,
  }) async {
    // 传输层兜底：服务层/页面层漏检或请求在途时翻转，都不再新建 HttpClient。
    await NetworkGate.instance.guard();
    final client = HttpClient()..connectionTimeout = kFxRequestTimeout;
    try {
      return await _perform(
        client,
        uri,
        headers,
        followRedirects,
      ).timeout(kFxRequestTimeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<FxHttpResponse> _perform(
    HttpClient client,
    Uri uri,
    Map<String, String> headers,
    bool followRedirects,
  ) async {
    await NetworkGate.instance.guard();
    final request = await client.getUrl(uri);
    request.followRedirects = followRedirects;
    headers.forEach(request.headers.set);
    final response = await request.close();
    if (response.contentLength > kMaxFxResponseBytes) {
      throw const FxException('fx_network', 'response too large');
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
      if (bytes.length > kMaxFxResponseBytes) {
        throw const FxException('fx_network', 'response too large');
      }
    }
    final responseHeaders = <String, String>{};
    response.headers.forEach((String name, List<String> values) {
      responseHeaders[name.toLowerCase()] = values.join(',');
    });
    return FxHttpResponse(
      statusCode: response.statusCode,
      headers: responseHeaders,
      body: utf8.decode(bytes),
    );
  }
}

/// 稳定 FX 异常：`toString()` 输出 `FX_ERR:<code>: <detail>`。
class FxException implements Exception {
  /// 创建异常。
  const FxException(this.code, [this.detail = '']);

  /// 稳定错误码（如 `fx_network`、`invalid_url`、`rate_invalid`）。
  final String code;

  /// 仅用于诊断日志的细节，不直接展示给用户。
  final String detail;

  @override
  String toString() =>
      detail.isEmpty ? '$kFxErrorPrefix$code' : '$kFxErrorPrefix$code: $detail';
}

/// 某个来源抓到的报价集合（Frankfurter base CNY / ECB base EUR）。
class FxSourceQuotes {
  /// 创建来源报价。
  const FxSourceQuotes({
    required this.baseCode,
    required this.source,
    required this.quotes,
  });

  /// 来源基准币种。
  final String baseCode;

  /// 来源标识（frankfurter/ecb）。
  final String source;

  /// 报价列表（每条自带日期）。
  final List<FxQuoteInput> quotes;
}

/// 统一发 GET 并把传输层异常归并为 `fx_network`。
Future<FxHttpResponse> fxHttpGet(
  FxTransport transport,
  Uri uri, {
  Map<String, String> headers = const <String, String>{},
}) async {
  await NetworkGate.instance.guard();
  try {
    final response = await transport.get(
      uri,
      headers: headers,
      followRedirects: false,
    );
    if (response.statusCode != HttpStatus.ok) {
      throw FxException('fx_network', 'http ${response.statusCode}');
    }
    return response;
  } on NetworkDisabledException {
    // 总开关关闭不是网络错误：保留原异常交给服务层映射为 master_disabled。
    rethrow;
  } on FxException {
    rethrow;
  } on SocketException {
    throw const FxException('fx_network', 'network unavailable');
  } on HandshakeException {
    throw const FxException('fx_network', 'tls handshake failed');
  } on HttpException {
    throw const FxException('fx_network', 'http error');
  } on TimeoutException {
    throw const FxException('fx_network', 'timeout');
  } on FormatException {
    throw const FxException('fx_network', 'malformed response');
  } catch (_) {
    throw const FxException('fx_network', 'request failed');
  }
}

bool _isAllowedUrlChar(int c) {
  if ((c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A)) {
    return true;
  }
  const allowed = <int>{
    0x2D, 0x2E, 0x5F, 0x7E, 0x3A, 0x2F, 0x3F, 0x23, // - . _ ~ : / ? #
    0x5B, 0x5D, 0x40, 0x21, 0x24, 0x26, 0x27, 0x28, // [ ] @ ! $ & ' (
    0x29, 0x2A, 0x2B, 0x2C, 0x3B, 0x3D, 0x25, // ) * + , ; = %
  };
  return allowed.contains(c);
}

bool _isAllowedHostChar(int c) {
  if ((c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A)) {
    return true;
  }
  return c == 0x2D || c == 0x2E || c == 0x3A || c == 0x5B || c == 0x5D;
}

/// 校验并规范化自托管基础地址（空串 = 使用官方源）。
///
/// 规则对齐 Rust `normalize_self_host_url` 的字符/长度限制；另外拒绝查询串、
/// 片段与用户信息，因为本端要在该地址后拼接固定路径，这些成分无法安全拼接。
String validateFxSelfHostUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.length > kMaxFxSelfHostUrlLength) {
    throw const FxException('invalid_url', 'url too long');
  }
  if (!trimmed.toLowerCase().startsWith('https://')) {
    throw const FxException('invalid_url', 'only https:// URLs are allowed');
  }
  if (!trimmed.codeUnits.every(_isAllowedUrlChar)) {
    throw const FxException('invalid_url', 'url contains invalid characters');
  }
  final rest = trimmed.substring(8);
  var hostEnd = rest.length;
  for (var i = 0; i < rest.length; i++) {
    final c = rest.codeUnitAt(i);
    if (c == 0x2F || c == 0x3F || c == 0x23) {
      hostEnd = i;
      break;
    }
  }
  final host = rest.substring(0, hostEnd);
  if (host.isEmpty) {
    throw const FxException('invalid_url', 'url host is empty');
  }
  if (!host.codeUnits.every(_isAllowedHostChar)) {
    throw const FxException('invalid_url', 'url host is invalid');
  }
  final Uri parsed;
  try {
    parsed = Uri.parse(trimmed);
  } on FormatException {
    throw const FxException('invalid_url', 'url cannot be parsed');
  }
  if (parsed.scheme.toLowerCase() != 'https' ||
      parsed.host.isEmpty ||
      parsed.userInfo.isNotEmpty ||
      parsed.hasQuery ||
      parsed.hasFragment) {
    throw const FxException('invalid_url', 'unsupported url shape');
  }
  return trimmed;
}

String _authorityOf(Uri uri) {
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return uri.hasPort ? '$host:${uri.port}' : host;
}

String _normalizeQueryValue(String value) {
  for (final c in value.codeUnits) {
    final ok =
        (c >= 0x30 && c <= 0x39) ||
        (c >= 0x41 && c <= 0x5A) ||
        (c >= 0x61 && c <= 0x7A) ||
        c == 0x2C || // ,
        c == 0x2E || // .
        c == 0x5F || // _
        c == 0x2D; // -
    if (!ok) {
      throw const FxException('invalid_url', 'invalid query value');
    }
  }
  return value;
}

/// 构建某来源的请求 URL：固定路径只能追加在官方基础地址或自托管基础地址后。
///
/// 拼好后再次核对 scheme/host/固定路径，并检查总长度与字符集，防止查询参数
/// 或自托管地址把请求带到别的主机或别的路径。
Uri buildFxSourceUri({
  required String officialBase,
  required String fixedPath,
  Map<String, String> query = const <String, String>{},
  String selfHostUrl = '',
}) {
  if (!fixedPath.startsWith('/') ||
      fixedPath.contains('?') ||
      fixedPath.contains('#')) {
    throw const FxException('invalid_url', 'invalid fixed path');
  }
  final normalizedSelfHost = validateFxSelfHostUrl(selfHostUrl);
  final Uri base;
  if (normalizedSelfHost.isEmpty) {
    base = Uri.parse(officialBase);
  } else {
    base = Uri.parse(normalizedSelfHost);
  }
  if (base.scheme.toLowerCase() != 'https') {
    throw const FxException('invalid_url', 'only https is allowed');
  }
  var prefix = base.path;
  while (prefix.endsWith('/')) {
    prefix = prefix.substring(0, prefix.length - 1);
  }
  final fullPath = '$prefix$fixedPath';
  final queryParts = <String>[];
  for (final entry in query.entries) {
    if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9_]*$').hasMatch(entry.key)) {
      throw const FxException('invalid_url', 'invalid query key');
    }
    queryParts.add('${entry.key}=${_normalizeQueryValue(entry.value)}');
  }
  final queryText = queryParts.join('&');
  final raw =
      'https://${_authorityOf(base)}$fullPath${queryText.isEmpty ? '' : '?$queryText'}';
  if (raw.length > kMaxFxUrlLength) {
    throw const FxException('invalid_url', 'url too long');
  }
  final Uri uri;
  try {
    uri = Uri.parse(raw);
  } on FormatException {
    throw const FxException('invalid_url', 'url cannot be parsed');
  }
  if (uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.host.toLowerCase() != base.host.toLowerCase() ||
      uri.path != fullPath) {
    throw const FxException('invalid_url', 'url check failed');
  }
  return uri;
}
