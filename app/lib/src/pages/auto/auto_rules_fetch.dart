// 订阅 HTTPS 抓取与 URL 工具（ADR-0082 §5.2/§5.3）。
//
// 只用 dart:io HttpClient；仅 HTTPS、重定向 ≤3 跳且逐跳校验 https、
// 连接 10s/整体 20s、响应 ≤1 MiB、严格 UTF-8 由解析层保证。日志与错误文案
// 不落完整 URL/token；展示只给脱敏 URL。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import '../../network_gate.dart';
import '../../platform/channel.dart';
import 'auto_feed_defaults.dart';
import 'strict_json.dart';

/// 抓取结果：成功时 `errorCode == null` 且带 HTTP 状态；传输失败带稳定错误码。
class FetchedBytes {
  /// 创建抓取结果。
  const FetchedBytes({
    this.status = 0,
    this.bytes = const <int>[],
    this.errorCode,
  });

  /// HTTP 状态码（传输失败为 0）。
  final int status;

  /// 响应体字节（≤1 MiB）。
  final List<int> bytes;

  /// 传输错误码（`network_error` / `timeout` / `file_too_large` 等）。
  final String? errorCode;

  /// 是否 2xx。
  bool get isOk => errorCode == null && status >= 200 && status < 300;
}

/// 可注入的订阅抓取器（测试用假实现，不触碰网络）。
abstract class SubscriptionFetcher {
  /// GET 一个 HTTPS 地址；不抛网络异常，错误以 [FetchedBytes.errorCode] 返回。
  Future<FetchedBytes> fetch(String url);
}

/// 基于 `dart:io HttpClient` 的真实抓取实现。
class HttpSubscriptionFetcher implements SubscriptionFetcher {
  /// 创建真实抓取器。
  HttpSubscriptionFetcher({
    this.connectTimeout = const Duration(seconds: 10),
    this.overallTimeout = const Duration(seconds: 20),
    this.maxRedirects = 3,
    this.maxBytes = 1024 * 1024,
    this.httpClientFactory,
  });

  /// 连接超时。
  final Duration connectTimeout;

  /// 单次请求整体超时。
  final Duration overallTimeout;

  /// 最大重定向跳数。
  final int maxRedirects;

  /// 响应体字节上限。
  final int maxBytes;

  /// HttpClient 工厂（仅测试注入以断言请求方法与显式请求头）。
  final HttpClient Function()? httpClientFactory;

  static const Set<int> _redirectStatuses = <int>{301, 302, 303, 307, 308};

  @override
  Future<FetchedBytes> fetch(String url) async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return const FetchedBytes(errorCode: 'network_disabled');
    }
    final client = (httpClientFactory?.call() ?? HttpClient())
      ..connectionTimeout = connectTimeout
      ..autoUncompress = true;
    try {
      return await _fetchWithTimeout(client, url).timeout(overallTimeout);
    } on NetworkDisabledException {
      return const FetchedBytes(errorCode: 'network_disabled');
    } on TimeoutException {
      return const FetchedBytes(errorCode: 'timeout');
    } on SocketException {
      return const FetchedBytes(errorCode: 'network_error');
    } on HandshakeException {
      return const FetchedBytes(errorCode: 'network_error');
    } on HttpException {
      return const FetchedBytes(errorCode: 'network_error');
    } on _FetchError catch (e) {
      return FetchedBytes(errorCode: e.code);
    } finally {
      client.close(force: true);
    }
  }

  Future<FetchedBytes> _fetchWithTimeout(HttpClient client, String url) async {
    final parsed = Uri.tryParse(url.trim());
    if (parsed == null || parsed.scheme != 'https' || parsed.host.isEmpty) {
      return const FetchedBytes(errorCode: 'network_error');
    }
    var current = parsed;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      await NetworkGate.instance.guard();
      final request = await client.getUrl(current);
      request.followRedirects = false;
      // 规则抓取只发 GET，应用显式设置的请求头只有固定 UA 与 Accept；
      // 不带版本/设备/账户/安装 ID、Cookie、Authorization、Referer 或条件头。
      request.headers.set(HttpHeaders.userAgentHeader, kRulesFeedUserAgent);
      request.headers.set(HttpHeaders.acceptHeader, kRulesFeedAccept);
      final response = await request.close();
      if (_redirectStatuses.contains(response.statusCode)) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.drain<void>().catchError((Object _) {});
        if (location == null || location.isEmpty || hop == maxRedirects) {
          return FetchedBytes(status: response.statusCode);
        }
        final next = current.resolve(location);
        // 逐跳校验仍为 https，拒绝降级到明文。
        if (next.scheme != 'https' || next.host.isEmpty) {
          throw const _FetchError('network_error');
        }
        current = next;
        continue;
      }
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      if (encoding != null &&
          encoding.isNotEmpty &&
          encoding.toLowerCase() != 'identity' &&
          encoding.toLowerCase() != 'gzip') {
        await response.drain<void>().catchError((Object _) {});
        throw const _FetchError('network_error');
      }
      final contentLength = response.contentLength;
      if (contentLength > maxBytes) {
        await response.drain<void>().catchError((Object _) {});
        return const FetchedBytes(errorCode: 'file_too_large');
      }
      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in response) {
        total += chunk.length;
        if (total > maxBytes) {
          return const FetchedBytes(errorCode: 'file_too_large');
        }
        builder.add(chunk);
      }
      return FetchedBytes(
        status: response.statusCode,
        bytes: builder.takeBytes(),
      );
    }
    return const FetchedBytes(errorCode: 'network_error');
  }
}

class _FetchError implements Exception {
  const _FetchError(this.code);
  final String code;
}

/// 校验 http(s) 链接：trim 后非空、长度 ≤2048、无空白/控制字符、仅 https 且 host 非空。
bool isValidHttpsUrl(String? raw) {
  if (raw == null) return false;
  if (raw.runes.any((int c) => c < 0x20 || c == 0x7f)) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 2048) return false;
  if (trimmed.runes.any((int c) => c <= 0x20 || c == 0x7f)) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return false;
  return true;
}

/// 取 URL host（非法/无 host 返回 null）。
String? hostOfUrl(String? raw) {
  if (raw == null) return null;
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return null;
  return uri.host;
}

/// 归一化 host:port（缺省端口与 443 等价）。
String normalizeHostPort(Uri uri) {
  final host = uri.host.toLowerCase();
  if (uri.hasPort && uri.port != 443) return '$host:${uri.port}';
  return host;
}

/// 将 `checkUpdateUrl` 相对 [base] 解析为同 host 的 https 检查地址。
///
/// 返回 null 表示无检查地址或地址无效（绝对 URL、协议相对 `//host`、跨 host、
/// 解析后非 https 等）——调用方跳过检查直接回退全量并记内部 `invalid_update_url`。
Uri? resolveSameHostCheckUrl(String? checkUpdateUrl, Uri base) {
  final raw = (checkUpdateUrl ?? '').trim();
  if (raw.isEmpty) return null;
  if (raw.startsWith('//')) return null;
  if (raw.runes.any((int c) => c <= 0x20 || c == 0x7f)) return null;
  final parsed = Uri.tryParse(raw);
  if (parsed == null) return null;
  // 绝对 URL（带 scheme）一律无效，必须相对更新基准。
  if (parsed.hasScheme) return null;
  if (base.scheme != 'https' || base.host.isEmpty) return null;
  final resolved = base.resolveUri(parsed);
  if (resolved.scheme != 'https' || resolved.host.isEmpty) return null;
  if (normalizeHostPort(resolved) != normalizeHostPort(base)) return null;
  return resolved;
}

/// 脱敏 URL 展示：保留 scheme+host（非默认端口）+path；query `/`fragment 以 `…`
/// 隐藏；path 中长度 ≥16 且仅由 base64url/hex 字符（含 `_`/`-`）组成的段替换为 `…`。
String redactUrlForDisplay(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return '';
  final port = uri.hasPort && uri.port != 443 ? ':${uri.port}' : '';
  final rawPath = uri.path;
  final segments = rawPath.split('/');
  final redactedPath = segments
      .map((String seg) => _looksLikeTokenSegment(seg) ? '…' : seg)
      .join('/');
  final query = uri.hasQuery && uri.query.isNotEmpty ? '?…' : '';
  final fragment = uri.hasFragment && uri.fragment.isNotEmpty ? '#…' : '';
  return '${uri.scheme}://${uri.host}$port$redactedPath$query$fragment';
}

/// 读取链接包（导入用）：抓取 + 严格校验；错误收敛为 [AutoSubException] 风格错误码。
///
/// 实际上由网关封装抓取与解析；这里只保留纯函数，避免页面直接触碰网络。
///
/// 检查更新响应大小上限（64 KiB）。
const int kMaxCheckUpdateBytes = 64 * 1024;

bool _hasControlRune(int c) => c <= 0x1F || (c >= 0x7F && c <= 0x9F);

/// 供网关使用：严格解析检查更新响应中的 `id` / `version`。
///
/// 按共享严格 JSON 层校验 UTF-8/BOM/JSON5 探针/限额/重复键/指数/尾垃圾；顶层必须恰有
/// `id`（1..128 非空无控制字符）与 `version`（非负 i64 数学整数）。任何不合法返回 null，
/// 上层回退全量检查。
({String? id, int? version})? parseCheckUpdatePayload(List<int> bytes) {
  if (bytes.length > kMaxCheckUpdateBytes) return null;
  try {
    final decoded = decodeStrictJsonBytes(
      bytes,
      maxBytes: kMaxCheckUpdateBytes,
    );
    if (decoded is! Map) return null;
    if (decoded.length != 2 ||
        !decoded.containsKey('id') ||
        !decoded.containsKey('version')) {
      return null;
    }
    final id = decoded['id'];
    final version = decoded['version'];
    if (id is! String || id.isEmpty || id.runes.length > 128) return null;
    if (id.runes.any(_hasControlRune)) return null;
    if (version is! int || version < 0) return null;
    return (id: id, version: version);
  } catch (_) {
    return null;
  }
}

/// 供网关层使用：把抓取结果转换为错误码或 2xx 响应体。
String? fetchErrorCode(FetchedBytes result) {
  if (result.errorCode != null) return result.errorCode;
  if (result.status < 200 || result.status >= 300) return 'network_error';
  return null;
}

/// 生成链接导入测试/调试用脱敏摘要，不包含 query/fragment。
String safeSourceHostLabel(String? rawUrl, String fallback) {
  final host = hostOfUrl(rawUrl);
  return host == null || host.isEmpty ? fallback : host;
}

/// 便捷别名：由链接打开外部支持页（仅 https；其它返回 failed 不解析）。
///
/// 返回详细结果：总开关关闭时由 [PlatformChannel.openUrlResult] 返回
/// networkDisabled，调用方据此给专属提示而非当作打开失败。
Future<PlatformActionResult> openHttpsSupportUri(String? uri) async {
  if (!isValidHttpsUrl(uri)) return PlatformActionResult.failed;
  return PlatformChannel.openUrlResult(uri!.trim());
}

bool _looksLikeTokenSegment(String segment) {
  if (segment.length < 16) return false;
  if (RegExp(r'^[A-Za-z0-9_%~-]+$').hasMatch(segment)) return true;
  // 形如 <token>.json 的长段：按主干判断，避免把 token 连同扩展名一起展示。
  final dot = segment.lastIndexOf('.');
  if (dot >= 16) {
    final stem = segment.substring(0, dot);
    if (RegExp(r'^[A-Za-z0-9_%~-]+$').hasMatch(stem)) return true;
  }
  return false;
}
