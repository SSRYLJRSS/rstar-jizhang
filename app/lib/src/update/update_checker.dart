// Release 更新检查（仅 Android）：探针 + GitHub API 两步，只用 dart:io。
//
// 为什么不引入网络依赖：仓库只允许 SDK 内置的 dart:io（见 alipan.dart /
// holiday_service.dart 的先例）；这里也只用 HttpClient。
//
// 为什么不跟随 GitHub 的重定向找 tag 再拼 URL：重定向目标必须来自我们信任的
// 仓库页，且下载入口始终是常量 `kReleasePageUrl`。远端 tag 只用于展示与
// 比对版本，绝不参与拼接下载 URL。
//
// 探针阶段的失败归并为 [UpdateUnknown]；探针已确认更高 tag 后，详情 API 失败
// 按「有新版本、大小/说明未知」处理，不把已确认的更新降级掉。检查更新是附加
// 动作，任何异常都不能冒到 UI 或阻塞记账。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../network_gate.dart';
import '../platform/channel.dart';
import 'update_schedule.dart';
import 'update_state.dart';

/// 仓库 slug（唯一可信来源）。
const String kRepoSlug = 'SSRYLJRSS/rstar-jizhang';

/// Release 页（「去下载 / 查看 Release 页」只用这个常量）。
const String kReleasePageUrl =
    'https://github.com/SSRYLJRSS/rstar-jizhang/releases/latest';

/// 探针地址：GitHub 会 302 到 `/releases/tag/<tag>`，由重定向暴露最新 tag。
const String kLatestReleaseProbeUrl = kReleasePageUrl;

/// GitHub API 地址：只在判定有新版本后请求，用于取大小与说明。
const String kLatestReleaseApiUrl =
    'https://api.github.com/repos/SSRYLJRSS/rstar-jizhang/releases/latest';

/// 可信 GitHub 主机（严格等于，不做后缀匹配）。
const String kGitHubHost = 'github.com';

/// GitHub 加速镜像前缀，集中维护；按顺序在直连失败后尝试。
///
/// 前缀直接拼在完整目标 URL 前（如 `https://gh-proxy.com/https://api.github.com/…`）。
/// 代理需支持 `api.github.com`；`github.com` 的 Release 页通常不被代理，
/// 探针失效时由 API 的 `tag_name` 兜底。
const List<String> kGitHubMirrorPrefixes = <String>['https://gh-proxy.com/'];

/// 响应体上限（GitHub Release JSON 远小于此值；超限视为异常响应）。
const int kMaxUpdateResponseBytes = 256 * 1024;

/// 建立连接的超时。
const Duration kUpdateConnectTimeout = Duration(seconds: 5);

/// 单次请求（含读完 body）的超时。
const Duration kUpdateRequestTimeout = Duration(seconds: 8);

/// 确定失败后的自动重试静默期。
const Duration kAutoRetryBlock = Duration(minutes: 10);

/// 手动检查的去抖窗口。
const Duration kManualCheckDebounce = Duration(seconds: 5);

/// 重定向 Location 的最大长度。
const int kMaxRedirectLocationLength = 512;

/// 一次 HTTP 响应的最小快照（transport 可注入，测试不联网）。
class UpdateHttpResponse {
  /// 创建响应。
  const UpdateHttpResponse({
    required this.statusCode,
    this.headers = const <String, String>{},
    this.body = '',
  });

  /// HTTP 状态码。
  final int statusCode;

  /// 响应头（键名大小写不敏感，由读取方归一）。
  final Map<String, String> headers;

  /// 响应体文本（非 JSON 时也原样带回）。
  final String body;
}

/// 更新检查的传输层抽象。
abstract class UpdateTransport {
  /// 发 GET；[followRedirects] 为 false 时不跟随重定向（探针依赖 Location）。
  Future<UpdateHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = true,
  });
}

/// 生产传输层：`dart:io HttpClient`，带建连/整体超时与体积上限。
class HttpUpdateTransport implements UpdateTransport {
  /// 创建传输层。
  const HttpUpdateTransport();

  @override
  Future<UpdateHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = true,
  }) async {
    await NetworkGate.instance.guard();
    final client = HttpClient()..connectionTimeout = kUpdateConnectTimeout;
    try {
      // 整体超时覆盖 getUrl、close 与读完 body；超时后 finally 关连接中止请求。
      return await _perform(
        client,
        uri,
        headers,
        followRedirects,
      ).timeout(kUpdateRequestTimeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<UpdateHttpResponse> _perform(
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
    if (response.contentLength > kMaxUpdateResponseBytes) {
      throw const UpdateTransportException(UpdateUnknownReason.badResponse);
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
      // 分块传输的服务端不声明长度，累计到上限立即中止。
      if (bytes.length > kMaxUpdateResponseBytes) {
        throw const UpdateTransportException(UpdateUnknownReason.badResponse);
      }
    }
    final responseHeaders = <String, String>{};
    response.headers.forEach((String name, List<String> values) {
      responseHeaders[name.toLowerCase()] = values.join(',');
    });
    return UpdateHttpResponse(
      statusCode: response.statusCode,
      headers: responseHeaders,
      body: utf8.decode(bytes, allowMalformed: true),
    );
  }
}

/// 传输层内部失败（携带已归并的原因）。
class UpdateTransportException implements Exception {
  /// 创建异常。
  const UpdateTransportException(this.reason);

  /// 归并后的原因。
  final UpdateUnknownReason reason;

  @override
  String toString() => 'UpdateTransportException($reason)';
}

/// 检查结果的三态。
sealed class UpdateResult {
  const UpdateResult();
}

/// 有新版本。
class UpdateAvailable extends UpdateResult {
  /// 创建结果。
  const UpdateAvailable({
    required this.version,
    required this.tag,
    this.sizeBytes,
    this.notes,
    this.url = kReleasePageUrl,
  });

  /// 规范化版本号（点分数字段，可带预发布后缀，不带 `v`）。
  final String version;

  /// 远端 tag 原文（如 `v1.2.0`），只用于校验资产名与展示，不拼 URL。
  final String tag;

  /// 安装包字节数；资产缺失/无效时为 null。
  final int? sizeBytes;

  /// Release 说明原文（展示前由 UI 去 Markdown 并截断）。
  final String? notes;

  /// 下载入口（恒为常量页面）。
  final String url;
}

/// 已是最新（含本地版本更高、用户忽略的版本）。
class UpToDate extends UpdateResult {
  /// 创建结果。
  ///
  /// [skippedVersion] 非空表示远端版本就是用户忽略过的那个版本；关于页据此
  /// 显示「已忽略 vX.Y.Z」而不是误报「已是最新」。
  const UpToDate({this.skippedVersion});

  /// 被用户忽略的远端版本号（`X.Y.Z`）；null 表示确实已是最新。
  final String? skippedVersion;
}

/// 无法确定（网络/限流/异常响应/本地版本不可解析）。
class UpdateUnknown extends UpdateResult {
  /// 创建结果。
  const UpdateUnknown(this.reason);

  /// 原因。
  final UpdateUnknownReason reason;
}

/// 无法确定的原因（UI 负责翻译成人话）。
enum UpdateUnknownReason {
  /// 网络不可用（断网、超时、TLS 失败、HTTP 层异常）。
  network,

  /// GitHub 限流（403 + x-ratelimit-remaining=0，或 429）。
  rateLimited,

  /// 响应异常（非重定向、非 GitHub 地址、非 JSON、资产结构不对等）。
  badResponse,

  /// 本地版本名无法解析成 `X.Y.Z`。
  versionUnknown,

  /// 联网总开关已关闭或执行中关闭（ADR-0091）。
  networkDisabled,
}

// 版本号按「点分数字段」解析，段数不固定（`1.50`、`1.2.1`、`1.2.3.4` 都合法）。
// 后缀是预发布标记（`1.50-beta`）：同一数字版本下它低于正式版。
final RegExp _versionPattern = RegExp(
  r'^(\d+(?:\.\d+)*)(?:-([0-9A-Za-z][0-9A-Za-z.-]*))?(?:\+[0-9A-Za-z.-]+)?$',
);
// 远端 tag 允许前导 `v`；其余规则与本地版本一致。
final RegExp _tagPattern = RegExp(
  r'^v?(\d+(?:\.\d+)*)(?:-([0-9A-Za-z][0-9A-Za-z.-]*))?(?:\+[0-9A-Za-z.-]+)?$',
);
final RegExp _releasePathPattern = RegExp(
  r'^/SSRYLJRSS/rstar-jizhang/releases/tag/([^/]+)$',
);
const Set<int> _redirectStatuses = <int>{301, 302, 303, 307, 308};

/// 解析后的版本：点分数字段 + 预发布标识（空 = 正式版）。
class ParsedVersion {
  /// 创建版本。
  const ParsedVersion(this.numbers, [this.preRelease = const <String>[]]);

  /// 数字段（至少一段）。
  final List<int> numbers;

  /// 预发布标识（按 `.` 切分；空列表表示正式版）。
  final List<String> preRelease;

  /// 是否为预发布（如 `1.50-beta`）。
  bool get isPreRelease => preRelease.isNotEmpty;

  /// 规范化数字文本（只含数字段，不带 `v`/后缀）。
  String get text => numbers.join('.');

  /// 规范化展示文本（数字段 + 预发布后缀，不带 `v`）。
  String get display => isPreRelease ? '$text-${preRelease.join('.')}' : text;
}

ParsedVersion? _parseVersionCore(String? raw, {required bool allowV}) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) return null;
  final match = (allowV ? _tagPattern : _versionPattern).firstMatch(text);
  if (match == null) return null;
  final numbers = <int>[];
  for (final part in match.group(1)!.split('.')) {
    final value = int.tryParse(part);
    if (value == null) return null;
    numbers.add(value);
  }
  final suffix = match.group(2);
  return ParsedVersion(
    numbers,
    suffix == null || suffix.isEmpty ? const <String>[] : suffix.split('.'),
  );
}

/// 解析本地 versionName（点分数字段，可带预发布后缀；不接受前导 `v`）。
ParsedVersion? parseVersion(String? text) =>
    _parseVersionCore(text, allowV: false);

/// 解析远端 tag（允许前导 `v`，其余同 [parseVersion]）。
ParsedVersion? parseTagVersion(String? tag) =>
    _parseVersionCore(tag, allowV: true);

/// 按段比较数字版本并处理预发布后缀（返回负/零/正）。
///
/// 缺失的段按 0 补齐，因此 `1.50 == 1.50.0` 且 `1.50 > 1.2.1`；
/// 数字段相同时正式版高于预发布版（`1.50 > 1.50-beta`）。
int compareVersions(ParsedVersion a, ParsedVersion b) {
  final count = a.numbers.length > b.numbers.length
      ? a.numbers.length
      : b.numbers.length;
  for (var i = 0; i < count; i++) {
    final left = i < a.numbers.length ? a.numbers[i] : 0;
    final right = i < b.numbers.length ? b.numbers[i] : 0;
    if (left != right) return left < right ? -1 : 1;
  }
  return _comparePreRelease(a.preRelease, b.preRelease);
}

int _comparePreRelease(List<String> a, List<String> b) {
  if (a.isEmpty && b.isEmpty) return 0;
  if (a.isEmpty) return 1;
  if (b.isEmpty) return -1;
  final count = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < count; i++) {
    final left = a[i];
    final right = b[i];
    final leftNumber = int.tryParse(left);
    final rightNumber = int.tryParse(right);
    if (leftNumber != null && rightNumber != null) {
      if (leftNumber != rightNumber) {
        return leftNumber < rightNumber ? -1 : 1;
      }
    } else if (leftNumber != null) {
      return -1;
    } else if (rightNumber != null) {
      return 1;
    } else {
      final diff = left.compareTo(right);
      if (diff != 0) return diff.sign;
    }
  }
  return a.length.compareTo(b.length).sign;
}

/// 从探针重定向中提取可信 tag；任何不符都返回 null。
///
/// 约束：解析后的 URL 必须是 https、host 严格等于 github.com、端口缺省或 443、
/// 路径完全等于 `/SSRYLJRSS/rstar-jizhang/releases/tag/<tag>`，且 tag 能按
/// [parseTagVersion] 解析成版本。
String? tagFromRedirect(Uri requestUri, String? location) {
  final loc = location?.trim() ?? '';
  if (loc.isEmpty || loc.length > kMaxRedirectLocationLength) return null;
  Uri resolved;
  try {
    resolved = requestUri.resolve(loc);
  } catch (_) {
    return null;
  }
  if (resolved.scheme != 'https') return null;
  if (resolved.host != kGitHubHost) return null;
  if (resolved.userInfo.isNotEmpty) return null;
  if (resolved.hasPort && resolved.port != 443) return null;
  // 带查询/片段的地址不是 GitHub 的 tag 页形态，直接拒绝。
  if (resolved.query.isNotEmpty || resolved.fragment.isNotEmpty) return null;
  final match = _releasePathPattern.firstMatch(resolved.path);
  if (match == null) return null;
  final tag = match.group(1)!;
  // 只有能解析成版本的 tag 才采信；格式不认识时上游按「无法确定」处理。
  if (parseTagVersion(tag) == null) return null;
  return tag;
}

/// 读取响应头（键名大小写不敏感）。
String? headerValue(UpdateHttpResponse response, String name) {
  final target = name.toLowerCase();
  for (final entry in response.headers.entries) {
    if (entry.key.toLowerCase() == target) return entry.value;
  }
  return null;
}

/// 直连 + 镜像候选：先原始 URL，再依次拼上镜像前缀。
Iterable<Uri> _githubCandidates(Uri direct) sync* {
  yield direct;
  for (final prefix in kGitHubMirrorPrefixes) {
    yield Uri.parse('$prefix$direct');
  }
}

/// 探针重定向里的 tag：直连看 github.com，镜像允许 Location 带前缀。
///
/// 镜像 Location 剥掉已知前缀后仍按 [tagFromRedirect] 的严格规则校验，
/// 不接受任意主机/路径。
String? tagFromProbeRedirect(Uri requestUri, String? location) {
  final directTag = tagFromRedirect(requestUri, location);
  if (directTag != null) return directTag;
  final loc = location?.trim() ?? '';
  if (loc.isEmpty) return null;
  final direct = Uri.parse(kLatestReleaseProbeUrl);
  for (final prefix in kGitHubMirrorPrefixes) {
    if (!loc.startsWith(prefix)) continue;
    if (loc.length > kMaxRedirectLocationLength + prefix.length) return null;
    return tagFromRedirect(direct, loc.substring(prefix.length));
  }
  return null;
}

/// 候选请求失败归并；未知错误返回 null，由调用方原样抛出。
UpdateUnknownReason? _transportFailureReason(Object error) {
  if (error is UpdateTransportException) return error.reason;
  if (error is SocketException ||
      error is HandshakeException ||
      error is HttpException ||
      error is TimeoutException) {
    return UpdateUnknownReason.network;
  }
  if (error is FormatException) return UpdateUnknownReason.badResponse;
  return null;
}

/// 去 Markdown 并截断到 800 字（弹窗摘要；纯函数）。
String sanitizeReleaseNotes(String raw) {
  var text = raw
      .replaceAll(RegExp(r'```[\s\S]*?```'), ' ')
      .replaceAllMapped(
        RegExp(r'!\[([^\]]*)\]\([^)]*\)'),
        (Match m) => m.group(1) ?? '',
      )
      .replaceAllMapped(
        RegExp(r'\[([^\]]*)\]\([^)]*\)'),
        (Match m) => m.group(1) ?? '',
      )
      .replaceAll(RegExp(r'<[^>]*>'), ' ')
      .replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '')
      .replaceAll(RegExp(r'^\s*[-*+]\s+', multiLine: true), '')
      .replaceAllMapped(RegExp(r'`([^`]*)`'), (Match m) => m.group(1) ?? '')
      .replaceAll(RegExp(r'[*_~]{1,3}'), '')
      .replaceAll(RegExp(r'\r\n?'), '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  if (text.length > 800) text = text.substring(0, 800).trimRight();
  return text;
}

/// 检查器：注入 transport / 状态文件 / 本地版本 / 时钟，解析与判定保持纯函数。
class UpdateChecker {
  /// 创建检查器。
  UpdateChecker({
    UpdateTransport? transport,
    UpdateStateStore? stateStore,
    Future<String?> Function()? localVersionName,
    DateTime Function()? now,
  }) : _transport = transport ?? const HttpUpdateTransport(),
       _store = stateStore ?? UpdateStateStore(),
       _localVersionName = localVersionName ?? _defaultLocalVersionName,
       _now = now ?? DateTime.now;

  final UpdateTransport _transport;
  final UpdateStateStore _store;
  final Future<String?> Function() _localVersionName;
  final DateTime Function() _now;

  Future<UpdateResult?>? _inflight;
  int _lastManualStartMs = 0;

  static Future<String?> _defaultLocalVersionName() async =>
      (await PlatformChannel.appVersion())?.versionName;

  /// 执行检查。
  ///
  /// 返回 null 表示本次被节流跳过（自动检查未到间隔 / 关闭了自动检查 /
  /// 手动检查处于去抖窗口）；此时不应改变 UI。并发调用共享同一个 Future。
  Future<UpdateResult?> check({bool manual = false}) {
    final pending = _inflight;
    if (pending != null) return pending;
    late final Future<UpdateResult?> run;
    run = _guardThenRunCheck(manual).whenComplete(() {
      if (identical(_inflight, run)) _inflight = null;
    });
    _inflight = run;
    return run;
  }

  Future<UpdateResult?> _guardThenRunCheck(bool manual) async {
    await NetworkGate.instance.guard();
    final now = _now();
    final nowMs = now.millisecondsSinceEpoch;
    if (manual) {
      final delta = nowMs - _lastManualStartMs;
      if (delta >= 0 && delta < kManualCheckDebounce.inMilliseconds) {
        return null;
      }
      _lastManualStartMs = nowMs;
    }
    return _runCheck(manual, now, nowMs);
  }

  /// 读取当前本地状态（自动开关、待投递提示等 UI 需要）。
  Future<UpdateState> readState() => _store.load();

  /// 记录「忽略此版本」；下次同版本不再提示，并清掉待投递提示。
  Future<void> skipVersion(String version) async {
    final state = await _store.load();
    await _store.save(
      state.copyWith(skippedVersion: version, pendingPromptVersion: ''),
    );
  }

  /// 保存「自动检查更新」开关；关闭时清掉待投递提示。
  Future<void> setAutoCheck(bool enabled) async {
    final state = await _store.load();
    await _store.save(
      state.copyWith(
        autoCheck: enabled,
        pendingPromptVersion: enabled ? state.pendingPromptVersion : '',
      ),
    );
  }

  /// 清掉待投递的自动提示（展示过或用户已处理）。
  Future<void> clearPendingPrompt() async {
    final state = await _store.load();
    if (state.pendingPromptVersion.isEmpty) return;
    await _store.save(state.copyWith(pendingPromptVersion: ''));
  }

  Future<UpdateResult?> _runCheck(bool manual, DateTime now, int nowMs) async {
    UpdateState? loadedState;
    String? pendingSnapshot;
    var clearedPending = false;
    try {
      await NetworkGate.instance.guard();
      var state = await _store.load();
      loadedState = state;
      pendingSnapshot = state.pendingPromptVersion;
      await NetworkGate.instance.guard();
      if (!manual) {
        if (!isUpdateCheckDue(state, now.toLocal(), nowMs)) return null;
        if (_within(nowMs, state.lastAttemptMs, kAutoRetryBlock)) return null;
      } else if (state.pendingPromptVersion.isNotEmpty) {
        // 手动检查先记快照再清盘；执行中翻转时恢复该快照。
        clearedPending = true;
        state = state.copyWith(pendingPromptVersion: '');
        await _store.save(state);
        await NetworkGate.instance.guard();
      }

      final localRaw = await _safeLocalVersion();
      await NetworkGate.instance.guard();
      final local = parseVersion(localRaw);
      if (local == null) {
        // 本地版本不可解析时不能判「已是最新」：宁可说无法确定。
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.versionUnknown);
      }

      try {
        final tag = await _probeTag();
        await NetworkGate.instance.guard();
        final remote = parseTagVersion(tag);
        if (remote == null) {
          await _markFailure(state, nowMs);
          await NetworkGate.instance.guard();
          return const UpdateUnknown(UpdateUnknownReason.badResponse);
        }
        final versionText = remote.display;
        final ignored = versionText == state.skippedVersion;
        if (compareVersions(remote, local) <= 0 || ignored) {
          // 已是最新（含用户忽略的版本）：清掉旧的新版本缓存，避免下次 304
          // 拿旧版本信息误导 UI。保留被忽略的版本号，让手动检查能说清楚原因。
          await _markSuccess(
            state,
            nowMs,
            replaceKnownAvailable: true,
            pendingPromptVersion: '',
          );
          await NetworkGate.instance.guard();
          return UpToDate(skippedVersion: ignored ? versionText : null);
        }

        // 探针已确认远端 tag 高于本地。详情请求只负责补齐大小与说明；网络或
        // API 失败时不能把已确认的新版本降级成 Unknown（国内常见探针可用、
        // 详情 API 被墙），按「有新版本、详情未知」返回，仍可打开 Release 页。
        _ReleaseDetails? details;
        try {
          details = await _fetchRelease(tag, state);
        } on NetworkDisabledException {
          rethrow;
        } catch (error) {
          if (_transportFailureReason(error) == null) rethrow;
          details = null;
        }
        await NetworkGate.instance.guard();
        final pendingPrompt = manual ? '' : versionText;
        if (details == null) {
          // 304 只代表 API 内容没变，不代表本地已是最新：探针已确认远端 tag
          // 高于本地，必须沿用已知的新版本结论，不能降级成 UpToDate。
          // 详情请求失败同样落到这里：有同 tag 缓存就沿用，没有就只报版本号。
          final cached = state.knownAvailableTag == tag;
          await _markSuccess(
            state,
            nowMs,
            replaceKnownAvailable: true,
            knownAvailableTag: tag,
            knownAvailableSizeBytes: cached
                ? state.knownAvailableSizeBytes
                : null,
            knownAvailableNotes: cached ? state.knownAvailableNotes : null,
            pendingPromptVersion: pendingPrompt,
          );
          await NetworkGate.instance.guard();
          return UpdateAvailable(
            version: versionText,
            tag: tag,
            sizeBytes: cached ? state.knownAvailableSizeBytes : null,
            notes: cached ? state.knownAvailableNotes : null,
            url: kReleasePageUrl,
          );
        }
        await _markSuccess(
          state,
          nowMs,
          etag: details.etag ?? state.etag,
          replaceKnownAvailable: true,
          knownAvailableTag: tag,
          knownAvailableSizeBytes: details.sizeBytes,
          knownAvailableNotes: details.notes,
          pendingPromptVersion: pendingPrompt,
        );
        await NetworkGate.instance.guard();
        return UpdateAvailable(
          version: versionText,
          tag: tag,
          sizeBytes: details.sizeBytes,
          notes: details.notes,
          url: kReleasePageUrl,
        );
      } on NetworkDisabledException {
        rethrow;
      } on UpdateTransportException catch (error) {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return UpdateUnknown(error.reason);
      } on SocketException {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.network);
      } on HandshakeException {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.network);
      } on HttpException {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.network);
      } on TimeoutException {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.network);
      } on FormatException {
        await _markFailure(state, nowMs);
        await NetworkGate.instance.guard();
        return const UpdateUnknown(UpdateUnknownReason.badResponse);
      }
    } on NetworkDisabledException {
      if (clearedPending && loadedState != null && pendingSnapshot != null) {
        try {
          await _store.save(
            loadedState.copyWith(pendingPromptVersion: pendingSnapshot),
          );
        } catch (_) {
          // 快照恢复失败不改变 networkDisabled 结论。
        }
      }
      return const UpdateUnknown(UpdateUnknownReason.networkDisabled);
    }
  }

  Future<String?> _safeLocalVersion() async {
    try {
      return await _localVersionName();
    } catch (_) {
      return null;
    }
  }

  Map<String, String> _baseHeaders() => <String, String>{
    HttpHeaders.userAgentHeader: 'Rstar-Android ($kRepoSlug)',
  };

  Map<String, String> _apiHeaders() => <String, String>{
    ..._baseHeaders(),
    HttpHeaders.acceptHeader: 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
  };

  Future<String> _probeTag() async {
    UpdateUnknownReason? lastReason;
    final direct = Uri.parse(kLatestReleaseProbeUrl);
    for (final uri in _githubCandidates(direct)) {
      await NetworkGate.instance.guard();
      try {
        final response = await _transport.get(
          uri,
          headers: _baseHeaders(),
          followRedirects: false,
        );
        if (_redirectStatuses.contains(response.statusCode)) {
          final tag = tagFromProbeRedirect(
            uri,
            headerValue(response, HttpHeaders.locationHeader),
          );
          if (tag != null) return tag;
        }
        lastReason = UpdateUnknownReason.badResponse;
      } catch (error) {
        final reason = _transportFailureReason(error);
        if (reason == null) rethrow;
        lastReason = reason;
      }
    }
    // 探针（含镜像）都没给出可信 tag：改用 API 的 tag_name 兜底，
    // 与详情请求共用同一套直连→镜像候选。仍失败才归并为 Unknown。
    try {
      return await _discoverTagViaApi();
    } catch (error) {
      final reason = _transportFailureReason(error);
      if (reason == null) rethrow;
      lastReason = reason;
    }
    throw UpdateTransportException(lastReason);
  }

  /// 用 `releases/latest` 的 `tag_name` 兜底探针。
  Future<String> _discoverTagViaApi() => _withApiCandidates<String>((response) {
    final decoded = _decodeRelease(response);
    final tag = decoded['tag_name'];
    if (tag is! String || parseTagVersion(tag) == null) {
      throw const UpdateTransportException(UpdateUnknownReason.badResponse);
    }
    return tag;
  }, headers: _apiHeaders());

  /// 依次尝试直连与镜像；只有可用的响应交给 [parse]，解析失败也换下一个。
  Future<T> _withApiCandidates<T>(
    T Function(UpdateHttpResponse response) parse, {
    required Map<String, String> headers,
  }) async {
    UpdateUnknownReason? lastReason;
    final direct = Uri.parse(kLatestReleaseApiUrl);
    for (final uri in _githubCandidates(direct)) {
      await NetworkGate.instance.guard();
      try {
        final response = await _transport.get(uri, headers: headers);
        final failure = _apiStatusFailure(response);
        if (failure != null) {
          lastReason = failure;
          continue;
        }
        return parse(response);
      } catch (error) {
        final reason = _transportFailureReason(error);
        if (reason == null) rethrow;
        lastReason = reason;
      }
    }
    throw UpdateTransportException(lastReason ?? UpdateUnknownReason.network);
  }

  /// 200/304 之外的响应在候选之间可继续尝试，归并出原因。
  UpdateUnknownReason? _apiStatusFailure(UpdateHttpResponse response) {
    if (response.statusCode == HttpStatus.ok ||
        response.statusCode == HttpStatus.notModified) {
      return null;
    }
    if (response.statusCode == HttpStatus.tooManyRequests ||
        (response.statusCode == HttpStatus.forbidden &&
            headerValue(response, 'x-ratelimit-remaining') == '0')) {
      return UpdateUnknownReason.rateLimited;
    }
    return UpdateUnknownReason.badResponse;
  }

  /// 把 Release JSON 解出来；HTML/坏 JSON 一律视为异常响应。
  Map<String, dynamic> _decodeRelease(UpdateHttpResponse response) {
    final contentType =
        headerValue(response, HttpHeaders.contentTypeHeader)?.toLowerCase() ??
        '';
    final body = response.body.trimLeft();
    if (!contentType.contains('json') || !body.startsWith('{')) {
      throw const UpdateTransportException(UpdateUnknownReason.badResponse);
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const UpdateTransportException(UpdateUnknownReason.badResponse);
    }
    return decoded;
  }

  /// 返回 null 表示 304（无变化）。
  Future<_ReleaseDetails?> _fetchRelease(String tag, UpdateState state) {
    final etag = state.etag;
    // 只有该 tag 的已知新版本信息可复用时才发条件请求：否则 304 只能给出
    // 一个没有大小/说明的结论，不如正常取 200 补齐详情。
    final conditional =
        state.knownAvailableTag == tag && etag != null && etag.isNotEmpty;
    final headers = <String, String>{
      ..._apiHeaders(),
      if (conditional) HttpHeaders.ifNoneMatchHeader: etag,
    };
    return _withApiCandidates<_ReleaseDetails?>((response) {
      if (response.statusCode == HttpStatus.notModified) return null;
      final decoded = _decodeRelease(response);
      return _ReleaseDetails(
        sizeBytes: _assetSize(decoded, tag),
        notes: _releaseNotes(decoded),
        etag: headerValue(response, HttpHeaders.etagHeader),
      );
    }, headers: headers);
  }

  /// 只认 `rstar-<tag>.apk` 且 size > 0；否则视为不可安装（仍算有新版本）。
  int? _assetSize(Map<String, dynamic> json, String tag) {
    final assets = json['assets'];
    if (assets is! List) return null;
    final expected = 'rstar-$tag.apk';
    for (final asset in assets) {
      if (asset is! Map) continue;
      if (asset['name'] != expected) continue;
      final size = asset['size'];
      if (size is int && size > 0) return size;
    }
    return null;
  }

  static String? _releaseNotes(Map<String, dynamic> json) {
    final body = json['body'];
    if (body is! String || body.trim().isEmpty) return null;
    return body;
  }

  Future<void> _markSuccess(
    UpdateState state,
    int nowMs, {
    String? etag,
    bool replaceKnownAvailable = false,
    String knownAvailableTag = '',
    int? knownAvailableSizeBytes,
    String? knownAvailableNotes,
    required String pendingPromptVersion,
  }) async {
    await NetworkGate.instance.guard();
    await _store.save(
      state.copyWith(
        lastCheckMs: nowMs,
        etag: etag,
        knownAvailableTag: knownAvailableTag,
        knownAvailableSizeBytes: knownAvailableSizeBytes,
        knownAvailableNotes: knownAvailableNotes,
        resetKnownAvailable: replaceKnownAvailable,
        pendingPromptVersion: pendingPromptVersion,
      ),
    );
  }

  Future<void> _markFailure(UpdateState state, int nowMs) async {
    await NetworkGate.instance.guard();
    await _store.save(state.copyWith(lastAttemptMs: nowMs));
  }

  static bool _within(int nowMs, int lastMs, Duration window) {
    if (lastMs <= 0) return false;
    final delta = nowMs - lastMs;
    // delta < 0 表示时钟回拨：视为过期，立即重查。
    return delta >= 0 && delta < window.inMilliseconds;
  }
}

class _ReleaseDetails {
  const _ReleaseDetails({this.sizeBytes, this.notes, this.etag});

  final int? sizeBytes;
  final String? notes;
  final String? etag;
}
