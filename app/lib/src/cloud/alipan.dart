// 阿里云盘客户端（WP-23c，ADR-0019 D4/D5）。
//
// 协议逐条对照原版内置 SDK 的只读反编译核对（不保留本地反编译路径）：
// - 授权：GET /oauth/authorize?client_id&scope&redirect_uri=oob&response_type=code
//         &code_challenge&code_challenge_method=S256（PKCE，verifier=30 字节 hex）
// - 换 token：POST /oauth/access_token {client_id, grant_type:"authorization_code", code, code_verifier}
// - 刷新：POST /oauth/access_token {client_id, grant_type:"refresh_token", refresh_token}
// - 业务：/adrive/v1.0/openFile/{list,create,get_by_path,complete,getDownloadUrl,delete}
//         /adrive/v1.0/user/getDriveInfo
//
// 走 dart:io HttpClient（SDK 内置），不引入任何 pub/网络依赖。
// 凭据与 token 存 configs（明文，ADR-0019 D5 已留档）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../network_gate.dart';
import '../platform/channel.dart';
import '../rust/api.dart';
import 'secure_secret_store.dart';

/// 配置键。
const String kAlipanClientId = 'alipan_client_id';
const String kAlipanClientSecret = 'alipan_client_secret';
const String kAlipanAccessToken = 'alipan_access_token';
const String kAlipanRefreshToken = 'alipan_refresh_token';
const String kAlipanExpiresMs = 'alipan_expires_ms';

/// 单键 token 包：access/refresh/expires/needs_reauth 同一次写入，避免半套。
const String kAlipanTokenBundle = 'alipan_token_bundle';

/// 刷新被拒后标记：暂停自动同步，等待用户重新登录。
const String kAlipanNeedsReauth = 'alipan_needs_reauth';

/// 旧单键包代次/退出中墓碑标记键：写回退旧包前记录本次随机代次（仅供无纪元
/// 旧数据兼容判断），或值 `logging_out` 表示正在退出。以 `alipan_last_` 为前缀，
/// 随备份排除清单自动剔除，不进入备份包。
const String kAlipanLastTokenLegacyMarkerKey =
    'alipan_last_token_legacy_marker';

/// 退出中墓碑值：读取遇到它一律按未连接，不迁移旧 token 回槽。
const String _kAlipanLoggingOutMarker = 'logging_out';

/// 凭据槽瞬态不可用/读取失败的可重试错误码（不得据此标记重新登录）。
const String kAlipanKeystoreUnavailable = 'keystore_unavailable';
const String kAlipanDriveId = 'alipan_drive_id';
const String kAlipanFolderId = 'alipan_folder_id';
const String kAlipanCodeVerifier = 'alipan_code_verifier';

/// 本次授权会话的一次性 state（RP-42：回调必须匹配，成功后立即失效）。
const String kAlipanAuthState = 'alipan_auth_state';

/// 自动上传开关。
const String kAlipanAuto = 'alipan_auto';

/// 云端保留份数。
const String kAlipanKeep = 'alipan_keep';

/// 上次**成功**上传时间（毫秒）；每日节奏 24h 只看这个值。
const String kAlipanLastUploadMsKey = 'alipan_last_upload_ms';

/// 上次成功上传的云端文件名（展示/诊断）。
const String kAlipanLastUploadNameKey = 'alipan_last_upload_name';

/// 云上传错误（人读；`backup_last_error` 只留本地备份错误）。
const String kAlipanLastErrorKey = 'alipan_last_error';

/// 上次尝试上传时间（毫秒，成功/失败都写）：失败短退避用。
const String kAlipanLastAttemptMsKey = 'alipan_last_attempt_ms';

/// 云端备份目录名（阿里云盘根目录下；旧版 App 只扫根目录，保持只读兼容）。
const String kAlipanFolderName = 'R星记账备份';

/// 新云端目录名：新版 `.rstar` 上传只写 `R星记账备份/v5/`，与旧版 App 隔离。
const String kAlipanV5FolderName = 'v5';

/// `v5/` 目录的云端绝对路径。
const String kAlipanV5FolderPath = '/$kAlipanFolderName/$kAlipanV5FolderName';

/// 内置应用凭据（开放平台应用，构建时注入）。
///
/// 终端用户不需要申请自己的 client_id/secret；取值优先级：
/// configs 同名键（开发期覆盖） → `--dart-define` → Android resValue
/// （Gradle 从 `android/local.properties` 的 `alipan.client.id/secret` 生成）。
/// 源码/仓库不保存真实 secret。
const String kAlipanBuiltinClientId = String.fromEnvironment(
  'ALIPAN_CLIENT_ID',
);
const String kAlipanBuiltinClientSecret = String.fromEnvironment(
  'ALIPAN_CLIENT_SECRET',
);

/// 云盘操作异常（message 为面向上级的中文提示）。
///
/// [statusCode]/[code] 保留服务端原始信息，供上层区分限流（429/403）、
/// 同名冲突（409）与不存在（404）；不把它们拼进面向用户的文案。
class AlipanException implements Exception {
  /// 创建异常。
  AlipanException(this.message, {this.statusCode, this.code});

  /// 提示文案。
  final String message;

  /// HTTP 状态码（网络层未拿到响应时为 null）。
  final int? statusCode;

  /// 服务端错误码（如 `TooManyRequests`、`FileAlreadyExists`）。
  final String? code;

  @override
  String toString() => message;
}

/// 联网总开关关闭时的阿里云盘异常（可读 message + 稳定 code）。
Never _throwNetworkDisabled() {
  throw AlipanException('联网总开关已关闭', code: NetworkDisabledException.code);
}

/// 发起任何云盘网络动作前的统一守卫；把 gate 异常转成可读的 [AlipanException]。
Future<void> _guardAlipanNetwork() async {
  try {
    await NetworkGate.instance.guard();
  } on NetworkDisabledException {
    _throwNetworkDisabled();
  }
}

/// 云端文件。
class AlipanFile {
  /// 创建文件描述。
  AlipanFile({
    required this.fileId,
    required this.name,
    required this.size,
    required this.createdAt,
    this.type = 'file',
  });

  /// 文件 id
  final String fileId;

  /// 文件名
  final String name;

  /// 字节大小
  final int size;

  /// 创建时间（原样字符串，仅展示）
  final String createdAt;

  /// `file` / `folder`。
  final String type;

  /// 是否目录。
  bool get isFolder => type == 'folder';
}

/// 一次授权会话：授权地址 + 一次性 state。
class AlipanAuthSession {
  /// 创建会话。
  const AlipanAuthSession({required this.url, required this.state});

  /// 应用内授权页地址。
  final String url;

  /// 本次会话的一次性随机 state。
  final String state;
}

/// 云盘网络层抽象：生产走 `dart:io HttpClient`，单测注入 fake（RP-13）。
abstract class AlipanTransport {
  /// POST JSON 到 `path`（相对 openapi 域或绝对 URL）。
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  });

  /// PUT 本地文件 `[start, start+length)` 到预签名地址。
  Future<void> putBytes(String url, File file, int start, int length);
}

/// 一个上传分片计划（字节区间，左闭右开）。
class UploadPart {
  /// 创建分片计划。
  const UploadPart({
    required this.partNumber,
    required this.start,
    required this.length,
  });

  /// 分片序号（从 1 开始）。
  final int partNumber;

  /// 起始字节偏移。
  final int start;

  /// 分片字节数。
  final int length;
}

/// 分片大小：官方允许 100KB~5GB；取 4 MiB（社区/旧版 SDK 的常用值，
/// 大备份请求数可控且不会触发最小分片限制）。
const int kAlipanPartSize = 4 * 1024 * 1024;

/// 官方单文件最大分片数。
const int kAlipanMaxParts = 10000;

/// 列表每页条数（官方上限）。
const int kAlipanListPageSize = 100;

/// 列表翻页上限（防服务端 next_marker 异常导致无限循环）。
const int kAlipanMaxListPages = 1000;

/// 纯函数：按文件大小生成分片计划。
///
/// 空文件返回空列表（create 不传 `part_info_list`）；非空文件末片可能小于
/// [partSize]。超过官方 10000 片上限直接拒绝，避免构造非法请求。
List<UploadPart> planUploadParts(int size, {int partSize = kAlipanPartSize}) {
  if (size <= 0) return const <UploadPart>[];
  if (partSize <= 0) {
    throw AlipanException('分片大小必须大于 0');
  }
  final count = (size + partSize - 1) ~/ partSize;
  if (count > kAlipanMaxParts) {
    throw AlipanException('文件过大：需要 $count 个分片（上限 $kAlipanMaxParts）');
  }
  return <UploadPart>[
    for (var i = 0; i < count; i++)
      UploadPart(
        partNumber: i + 1,
        start: i * partSize,
        length: (size - i * partSize).clamp(0, partSize),
      ),
  ];
}

/// 一次读出的 token 状态（新包优先，旧分键只读回退）。
class _AlipanTokens {
  const _AlipanTokens({
    this.access = '',
    this.refresh = '',
    this.expiresMs = 0,
    this.needsReauth = false,
    this.epochMs = 0,
    this.legacyGeneration = '',
  });

  final String access;
  final String refresh;
  final int expiresMs;
  final bool needsReauth;

  /// 槽与旧包共用的单调纪元（毫秒时间戳，写入时保证严格递增）。
  /// 旧数据缺省按 0 走无纪元兼容路径。
  final int epochMs;

  /// 旧单键包内的随机代次（仅用于无纪元旧数据的 marker 兼容判断）。
  final String legacyGeneration;
}

/// 阿里云盘客户端（静态方法，token 在 configs 里）。
class AlipanClient {
  AlipanClient._();

  static const String base = 'https://openapi.alipan.com';
  static const String scope = 'user:base,file:all:read,file:all:write';
  static const Duration _timeout = Duration(seconds: 30);

  /// 生产传输层（供 `AlipanCloud` 包装节流/退避后复用）。
  static const AlipanTransport defaultTransport = _HttpAlipanTransport();

  // ---- 测试注入（生产全部为 null） ----

  /// 内存配置表（替代 Rust configs）。
  @visibleForTesting
  static Map<String, String>? debugConfigs;

  /// 假网络传输层。
  @visibleForTesting
  static AlipanTransport? debugTransport;

  /// 可控制的时钟（毫秒 UTC）。
  @visibleForTesting
  static int Function()? debugNowMs;

  /// 可注入的写失败（验证 token 包原子落库）。
  @visibleForTesting
  static Future<void> Function(String key, String value)? debugWriteOverride;

  /// 测试注入的内存槽位表（替代 Keystore；null = 用生产 `SecureSecrets`）。
  @visibleForTesting
  static Map<String, String>? debugSecrets;

  /// 仅注入 `debugConfigs` 且未注入 `debugSecrets` 时的默认内存槽位：
  /// 避免真机单测摸到真实 Keystore；随 `debugConfigs` 实例切换而重置。
  static Map<String, String>? _defaultDebugSecrets;
  static Map<String, String>? _defaultDebugSecretsFor;

  /// 并发刷新单飞 Future（同一时刻只允许一次 refresh_token 交换）。
  static Future<String>? _refreshInFlight;

  /// token 持久化/迁移操作的串行尾链（读改写、迁移与写入不交错）；
  /// 队列空闲时为 null，避免跨 zone 复用已完成的旧 Future。
  static Future<void>? _tokenOpTail;

  static Future<T> _serializeTokenOp<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    Future<void> run() async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }

    final previous = _tokenOpTail;
    late final Future<void> tail;
    tail = (previous == null ? run() : previous.then((_) => run()))
        .whenComplete(() {
          if (identical(_tokenOpTail, tail)) _tokenOpTail = null;
        });
    _tokenOpTail = tail;
    return completer.future;
  }

  static Future<String> _get(String key) async {
    final debug = debugConfigs;
    if (debug != null) return debug[key] ?? '';
    return getConfig(key: key);
  }

  static Future<void> _set(String key, String value) async {
    final override = debugWriteOverride;
    if (override != null) return override(key, value);
    final debug = debugConfigs;
    if (debug != null) {
      debug[key] = value;
      return;
    }
    await setConfig(key: key, value: value);
  }

  static int _nowMs() =>
      debugNowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;

  /// 生成严格大于上一纪元的单调毫秒纪元（同毫秒写入递增 1）。
  static int _nextEpochMs(int previous) {
    final now = _nowMs();
    return previous >= now ? previous + 1 : now;
  }

  /// 测试用：清空注入与单飞状态（不改配置内容）。
  @visibleForTesting
  static void resetAuthDebugForTest() {
    debugConfigs = null;
    debugTransport = null;
    debugNowMs = null;
    debugWriteOverride = null;
    debugSecrets = null;
    _defaultDebugSecrets = null;
    _defaultDebugSecretsFor = null;
    _refreshInFlight = null;
    _tokenOpTail = null;
  }

  /// 测试用：模拟进程重启（只清内存中的单飞 Future，配置与槽位保留）。
  @visibleForTesting
  static void resetAuthRuntimeForTest() {
    _refreshInFlight = null;
    _tokenOpTail = null;
  }

  /// 测试用：触发 access token 读取/刷新。
  @visibleForTesting
  static Future<String> accessTokenForTest() => _token();

  /// 测试用：走一次带认证的 POST（验证 401→刷新→重试）。
  @visibleForTesting
  static Future<Map<String, dynamic>> postForTest(
    String path,
    Map<String, dynamic> body,
  ) => _post(path, body);

  /// 测试用：直接落 token（验证轮换原子性）。
  @visibleForTesting
  static Future<void> storeTokenForTest(Map<String, dynamic> json) =>
      _storeToken(json);

  // ---- 凭据 ----

  /// 应用内置的 client_id（configs 仅开发期覆盖，通常为空 → 内置值）。
  static Future<String> clientId() async {
    final saved = await _get(kAlipanClientId);
    if (saved.isNotEmpty) return saved;
    if (kAlipanBuiltinClientId.isNotEmpty) return kAlipanBuiltinClientId;
    final builtin = await PlatformChannel.alipanCredentials();
    return builtin['id'] ?? '';
  }

  /// 应用内置的 client_secret（同 [clientId]，终端用户无需感知）。
  static Future<String> clientSecret() async {
    final saved = await _get(kAlipanClientSecret);
    if (saved.isNotEmpty) return saved;
    if (kAlipanBuiltinClientSecret.isNotEmpty) {
      return kAlipanBuiltinClientSecret;
    }
    final builtin = await PlatformChannel.alipanCredentials();
    return builtin['secret'] ?? '';
  }

  /// 是否已有可用凭据（内置值恒为 true；保留给诊断/测试）。
  static Future<bool> configured() async => (await clientId()).isNotEmpty;

  /// 是否已连接：有 refresh token 且未被标记为需要重新登录。
  ///
  /// token 在 configs 里，进程重启后仍为 true；自动同步只认这个结果。
  static Future<bool> connected() async {
    final tokens = await _readTokens();
    return tokens.refresh.isNotEmpty && !tokens.needsReauth;
  }

  /// 刷新被拒（invalid_grant 等）后为 true；重新登录成功后自动清除。
  static Future<bool> needsReauth() async => (await _readTokens()).needsReauth;

  /// 保存应用凭据（client_id 必需，secret 可选）。
  static Future<void> saveCredentials(String clientId, String secret) async {
    await _set(kAlipanClientId, clientId.trim());
    await _set(kAlipanClientSecret, secret.trim());
  }

  /// 退出账号（保留偏好与 client_id，清登录信息与云状态键）。
  ///
  /// 偏好（`alipan_auto` / `alipan_keep` / `alipan_upload_mode` / 加密包开关）
  /// 不是登录信息，重新登录后继续生效。只清 `alipan_token` 槽，不碰备份密码与
  /// WebDAV 槽位。
  static Future<void> disconnect() => _serializeTokenOp(() async {
    final store = _secretStore();
    final markerBefore = await _get(kAlipanLastTokenLegacyMarkerKey);
    final previous = <String, String>{};
    for (final key in _legacyTokenKeys) {
      previous[key] = await _get(key);
    }
    // 先写退出中墓碑：旧键清理中途失败/中断后，下次读取按未连接处理且不迁移旧键。
    await _set(kAlipanLastTokenLegacyMarkerKey, _kAlipanLoggingOutMarker);
    for (final key in _legacyTokenKeys) {
      await _set(key, '');
      if ((await _get(key)).isNotEmpty) {
        throw AlipanException(
          '退出登录失败：凭据清除失败，请重试',
          code: kAlipanKeystoreUnavailable,
        );
      }
    }
    // 先清旧 token 键并读回为空，再清槽；槽清除失败回滚旧键与标记，保留登录态供重试。
    var cleared = false;
    try {
      cleared = await store.clear(SecureSecretSlots.alipanToken);
    } catch (_) {
      cleared = false;
    }
    if (!cleared) {
      for (final entry in previous.entries) {
        try {
          await _set(entry.key, entry.value);
        } catch (_) {
          // 回滚尽力而为；正常回滚后保留原有登录态供重试。
        }
      }
      try {
        await _set(kAlipanLastTokenLegacyMarkerKey, markerBefore);
      } catch (_) {
        // 标记回滚失败不掩盖退出失败本身。
      }
      throw AlipanException(
        '退出登录失败：凭据清除失败，请重试',
        code: kAlipanKeystoreUnavailable,
      );
    }
    for (final k in <String>[
      kAlipanDriveId,
      kAlipanFolderId,
      kAlipanCodeVerifier,
      kAlipanAuthState,
      kAlipanLastUploadMsKey,
      kAlipanLastUploadNameKey,
      kAlipanLastErrorKey,
      kAlipanLastAttemptMsKey,
    ]) {
      await _set(k, '');
    }
    // 全部清理成功后才清退出中墓碑。
    await _set(kAlipanLastTokenLegacyMarkerKey, '');
  });

  // ---- OAuth（oob + PKCE） ----

  /// 生成一次新的 PKCE verifier（30 字节 hex，同原版）。
  ///
  /// 每次授权都重新生成并覆盖：确保「本次 authorize 用的 challenge」与
  /// 「本次换 token 用的 verifier」严格属于同一次授权，不复用旧会话。
  static Future<String> _newVerifier() async {
    final rnd = Random.secure();
    final bytes = List<int>.generate(30, (_) => rnd.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await _set(kAlipanCodeVerifier, hex);
    return hex;
  }

  /// 开始一次新的授权会话（含 `state` 与可选 PKCE）。
  ///
  /// 每次授权都生成独立、加密随机的 `state` 并只保存一次：原生回调必须
  /// 带回同一个 state，`exchangeCode` 验证后立即失效，禁止重放（RP-42）。
  static Future<AlipanAuthSession> beginAuth() async {
    final id = await clientId();
    final secret = await clientSecret();
    final state = _randomHex(24);
    await _set(kAlipanAuthState, state);
    final query = <String, String>{
      'client_id': id,
      'scope': scope,
      'redirect_uri': 'oob',
      'response_type': 'code',
      'state': state,
    };
    if (secret.isEmpty) {
      final verifier = await _newVerifier();
      final challenge = base64Url
          .encode(sha256Bytes(utf8.encode(verifier)))
          .replaceAll('=', '');
      query['code_challenge'] = challenge;
      query['code_challenge_method'] = 'S256';
      debugPrint(
        '[alipan] authorize(PKCE) verifierLen=${verifier.length} '
        'challenge=${challenge.substring(0, 12)}…',
      );
    } else {
      // 机密客户端：清掉历史 verifier，换 token 只认 client_secret
      await _set(kAlipanCodeVerifier, '');
      debugPrint('[alipan] authorize(confidential client, no PKCE)');
    }
    final url = '$base/oauth/authorize?${Uri(queryParameters: query).query}';
    return AlipanAuthSession(url: url, state: state);
  }

  /// 清理一次未完成授权留下的 state 与 PKCE verifier。
  ///
  /// 两项独立 best-effort：任一项写失败仍继续清理另一项，最后再抛出首个错误。
  static Future<void> clearAuthSession() async {
    Object? firstError;
    StackTrace? firstStack;
    try {
      await _set(kAlipanAuthState, '');
    } catch (e, st) {
      firstError = e;
      firstStack = st;
    }
    try {
      await _set(kAlipanCodeVerifier, '');
    } catch (e, st) {
      firstError ??= e;
      firstStack ??= st;
    }
    final error = firstError;
    if (error != null) {
      Error.throwWithStackTrace(error, firstStack ?? StackTrace.current);
    }
  }

  /// 生成 n 字节加密随机 hex（state/verifier 通用）。
  static String _randomHex(int bytes) {
    final rnd = Random.secure();
    return List<int>.generate(
      bytes,
      (_) => rnd.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 校验并消费一次性 state；不匹配或已使用时返回 false。
  static Future<bool> _consumeAuthState(String state) async {
    if (!authStateMatches(await _get(kAlipanAuthState), state)) {
      return false;
    }
    await _set(kAlipanAuthState, '');
    return true;
  }

  /// 授权 state 是否匹配（纯函数，便于单测；空值一律不匹配）。
  static bool authStateMatches(String saved, String incoming) =>
      saved.isNotEmpty && incoming.isNotEmpty && saved == incoming;

  /// 用授权码换 token（同时取 drive_id 与备份目录）。
  ///
  /// [state] 为原生回调带回的会话 state；必须与 [beginAuth] 保存的一次性
  /// 值一致，否则拒绝，防止伪造/重放回调（RP-42）。
  static Future<void> exchangeCode(String input, {String? state}) async {
    await _guardAlipanNetwork();
    final code = extractCode(input);
    if (code.isEmpty) throw AlipanException('未识别到授权码');
    if (state == null || !await _consumeAuthState(state)) {
      throw AlipanException('授权会话无效或已使用，请重新授权');
    }
    final id = await clientId();
    final secret = await clientSecret();
    final verifier = await _get(kAlipanCodeVerifier);
    final body = <String, dynamic>{
      'client_id': id,
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': 'oob',
    };
    if (secret.isNotEmpty) {
      body['client_secret'] = secret;
    } else {
      if (verifier.isEmpty) {
        throw AlipanException('授权会话已失效，请重新打开授权页');
      }
      body['code_verifier'] = verifier;
    }
    debugPrint(
      '[alipan] exchange codeLen=${code.length} '
      'mode=${secret.isNotEmpty ? 'secret' : 'pkce'} verifierLen=${verifier.length}',
    );
    final json = await _post('/oauth/access_token', body, auth: false);
    await _storeToken(json);
    await _set(kAlipanCodeVerifier, '');
    await ensureFolder();
  }

  /// 从粘贴文本中提取授权码（支持裸 code 与完整回调 URL）。
  static String extractCode(String text) {
    final t = text.trim();
    if (t.isEmpty) return '';
    final uri = Uri.tryParse(t);
    if (uri != null && uri.queryParameters.containsKey('code')) {
      return uri.queryParameters['code']!.trim();
    }
    final m = RegExp(r'code=([^&\s]+)').firstMatch(t);
    if (m != null) return m.group(1)!.trim();
    return t;
  }

  /// 旧 SQLite token 键（迁移与写入校验完成后才清）。
  static const List<String> _legacyTokenKeys = <String>[
    kAlipanTokenBundle,
    kAlipanAccessToken,
    kAlipanRefreshToken,
    kAlipanExpiresMs,
    kAlipanNeedsReauth,
  ];

  static SecureSecretStore _secretStore() {
    final debug = debugSecrets;
    if (debug != null) return _DebugSecretStore(debug);
    final configs = debugConfigs;
    if (configs != null && SecureSecrets.store is PlatformSecureSecretStore) {
      if (!identical(_defaultDebugSecretsFor, configs)) {
        _defaultDebugSecretsFor = configs;
        _defaultDebugSecrets = <String, String>{};
      }
      return _DebugSecretStore(_defaultDebugSecrets!);
    }
    return SecureSecrets.store;
  }

  static Never _throwKeystoreUnavailable() {
    throw AlipanException('凭据存储暂时不可用，请稍后重试', code: kAlipanKeystoreUnavailable);
  }

  static bool _hasMeaningfulLegacyTokens(_AlipanTokens t) =>
      t.access.isNotEmpty || t.refresh.isNotEmpty || t.needsReauth;

  /// 仅在槽子系统正常且 `clear` 返回 true 时才视为已清；失败/不可用保留旧包与标记。
  static Future<bool> _clearSlotIfUsable(SecureSecretStore store) async {
    try {
      final status = await store.status(SecureSecretSlots.alipanToken);
      if (!status.usable) return false;
      return await store.clear(SecureSecretSlots.alipanToken);
    } catch (_) {
      return false;
    }
  }

  static String _encodeTokens(
    _AlipanTokens tokens, {
    String legacyGeneration = '',
  }) => jsonEncode(<String, dynamic>{
    'access': tokens.access,
    'refresh': tokens.refresh,
    'expires_ms': tokens.expiresMs,
    'needs_reauth': tokens.needsReauth,
    'epoch_ms': tokens.epochMs,
    if (legacyGeneration.isNotEmpty) 'legacy_generation': legacyGeneration,
  });

  static _AlipanTokens? _parseTokens(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final map = Map<String, dynamic>.from(decoded);
        final epoch = int.tryParse('${map['epoch_ms'] ?? 0}') ?? 0;
        return _AlipanTokens(
          access: (map['access'] ?? '').toString(),
          refresh: (map['refresh'] ?? '').toString(),
          expiresMs: int.tryParse('${map['expires_ms'] ?? 0}') ?? 0,
          needsReauth: map['needs_reauth'] == true,
          epochMs: epoch > 0 ? epoch : 0,
          legacyGeneration: (map['legacy_generation'] ?? '').toString(),
        );
      }
    } catch (_) {
      // 损坏的包按缺失处理；旧键回退路径仍可用。
    }
    return null;
  }

  static bool _sameTokens(_AlipanTokens a, _AlipanTokens b) =>
      a.access == b.access &&
      a.refresh == b.refresh &&
      a.expiresMs == b.expiresMs &&
      a.needsReauth == b.needsReauth &&
      a.epochMs == b.epochMs;

  /// 读取旧版 SQLite token（单键优先，旧分键只读回退）。
  static Future<_AlipanTokens> _readLegacyTokens() async {
    final raw = await _get(kAlipanTokenBundle);
    if (raw.isNotEmpty) {
      final parsed = _parseTokens(raw);
      if (parsed != null) return parsed;
    }
    return _AlipanTokens(
      access: await _get(kAlipanAccessToken),
      refresh: await _get(kAlipanRefreshToken),
      expiresMs: int.tryParse(await _get(kAlipanExpiresMs)) ?? 0,
      needsReauth: await _get(kAlipanNeedsReauth) == '1',
    );
  }

  static Future<bool> _hasLegacyTokenData() async {
    for (final key in _legacyTokenKeys) {
      if ((await _get(key)).isNotEmpty) return true;
    }
    return false;
  }

  /// 旧单键包是否严格新于槽内副本：优先比较共享单调纪元；旧数据无纪元
  /// （均为 0）保留 marker==legacy_generation 兼容判据。槽损坏/为空由调用方处理。
  static Future<bool> _isLegacyNewerThan(
    _AlipanTokens legacy,
    _AlipanTokens slot,
  ) async {
    if (!_hasMeaningfulLegacyTokens(legacy)) return false;
    if (legacy.epochMs != slot.epochMs) {
      return legacy.epochMs > slot.epochMs;
    }
    if (legacy.epochMs > 0) return false;
    if (legacy.legacyGeneration.isEmpty) return false;
    return await _get(kAlipanLastTokenLegacyMarkerKey) ==
        legacy.legacyGeneration;
  }

  /// 槽写失败/读回不一致时先持久化代次标记再写旧单键包。
  ///
  /// 新包内含可比较 epoch_ms，读路径纪元比较优先于 marker；bundle 写失败仍
  /// best-effort 恢复 markerBefore，以保住 `logging_out` 墓碑与无纪元旧数据的
  /// marker 兼容判据。
  static Future<void> _persistLegacyFallbackLocked(_AlipanTokens tokens) async {
    final markerBefore = await _get(kAlipanLastTokenLegacyMarkerKey);
    final generation = _randomHex(8);
    await _set(kAlipanLastTokenLegacyMarkerKey, generation);
    try {
      await _set(
        kAlipanTokenBundle,
        _encodeTokens(tokens, legacyGeneration: generation),
      );
    } catch (_) {
      try {
        await _set(kAlipanLastTokenLegacyMarkerKey, markerBefore);
      } catch (_) {
        // 恢复失败不掩盖原写入错误；纪元比较仍保护更高纪元槽位。
      }
      rethrow;
    }
  }

  /// 两阶段迁移（调用方持有 token 串行锁）：set 前复查槽 → 写 Keystore →
  /// 读回比对 → 才删旧 SQLite 键与标记；任一步失败保留旧键。
  ///
  /// 复查发现槽已被其它路径写入时返回槽内 token，绝不用旧数据覆盖新 token；
  /// 仅旧包纪元严格更新（无纪元旧数据按 marker 兼容判据）或槽包损坏时才允许
  /// 覆写槽位，且只在读回一致后清旧键。
  static Future<_AlipanTokens?> _migrateLegacyTokensLocked(
    _AlipanTokens legacy,
    SecureSecretStore store, {
    bool overwriteExisting = false,
  }) async {
    final payload = _encodeTokens(legacy);
    try {
      final recheck = await store.status(SecureSecretSlots.alipanToken);
      if (!recheck.usable) return null;
      if (recheck.has) {
        String? existingRaw;
        try {
          existingRaw = await store.get(SecureSecretSlots.alipanToken);
        } catch (_) {
          _throwKeystoreUnavailable();
        }
        if (existingRaw == null) _throwKeystoreUnavailable();
        final existing = _parseTokens(existingRaw);
        final canOverwrite =
            overwriteExisting ||
            existing == null ||
            await _isLegacyNewerThan(legacy, existing);
        if (!canOverwrite) {
          // 并发路径已写入不旧于旧包的槽位：保留该槽值，不用旧键覆盖。
          return existing;
        }
        if (existing != null && _sameTokens(existing, legacy)) {
          await _clearLegacyTokenKeysLocked();
          return null;
        }
        // legacy 纪元严格更新（或槽包损坏）：继续覆写槽位并读回校验。
      }
      final written = await store.set(SecureSecretSlots.alipanToken, payload);
      if (!written) return null;
      final readback = await store.get(SecureSecretSlots.alipanToken);
      final parsed = readback == null ? null : _parseTokens(readback);
      if (parsed == null || !_sameTokens(parsed, legacy)) {
        // 读回不一致：只清可用的新槽；旧键与标记保留到下次回试迁移。
        await _clearSlotIfUsable(store);
        return null;
      }
      // 只有槽读回与 legacy 完全一致后才清旧键与标记。
      await _clearLegacyTokenKeysLocked();
      return null;
    } on AlipanException {
      rethrow;
    } catch (_) {
      // 迁移失败不阻断登录态读取，下一次读仍会重试迁移。
      return null;
    }
  }

  /// 尽力清理旧 SQLite token 键与代次/墓碑标记（调用方持有 token 串行锁）。
  ///
  /// 槽位此时已持有权威副本（读回一致或纪元不旧于旧包），逐键清空并读回验证；
  /// 单键失败不恢复旧 marker/bundle，残留项由后续读按纪元比较后再次清理。
  static Future<void> _clearLegacyTokenKeysLocked() async {
    for (final key in <String>[
      kAlipanLastTokenLegacyMarkerKey,
      ..._legacyTokenKeys,
    ]) {
      try {
        await _set(key, '');
        if ((await _get(key)).isNotEmpty) {
          throw StateError('legacy token key not cleared: $key');
        }
      } catch (_) {
        // 清不掉不影响槽位读取，留待下次读再清。
      }
    }
  }

  /// 读取 token 包（串行）：退出中墓碑 → Keystore 槽优先 → 槽空回退旧键并按需迁移。
  ///
  /// 旧包纪元严格大于槽（无纪元旧数据按 marker 兼容判据）时优先旧包并回试写回槽；
  /// 槽包损坏且有旧键时回退旧键并修复槽。
  /// 瞬时 unavailable/状态读取异常不当作空 token：旧键有可用 token 时只读回退
  /// （不迁移），否则抛可重试错误；槽内有值但 get 瞬时失败同样上抛重试。
  static Future<_AlipanTokens> _readTokens() =>
      _serializeTokenOp(_readTokensLocked);

  static Future<_AlipanTokens> _readTokensLocked() async {
    // 退出中墓碑优先于槽位与旧键：阻止已退出账号的残留旧键被迁移回槽。
    if (await _get(kAlipanLastTokenLegacyMarkerKey) ==
        _kAlipanLoggingOutMarker) {
      return const _AlipanTokens();
    }
    final store = _secretStore();
    SecureSecretStatus status;
    try {
      status = await store.status(SecureSecretSlots.alipanToken);
    } catch (_) {
      status = const SecureSecretStatus(
        has: false,
        error: kSecureSecretUnavailable,
      );
    }
    if (!status.usable) {
      final legacy = await _readLegacyTokens();
      if (status.error == kSecureSecretInvalid) {
        // 槽确认失效（原生已清该槽）：有旧键则回退，否则按未登录。
        return legacy;
      }
      // 瞬时不可用/状态异常：绝不当空 token 触发 needs_reauth 或清槽。
      if (await _hasLegacyTokenData() && _hasMeaningfulLegacyTokens(legacy)) {
        return legacy;
      }
      _throwKeystoreUnavailable();
    }
    if (status.has) {
      String? raw;
      try {
        raw = await store.get(SecureSecretSlots.alipanToken);
      } catch (_) {
        _throwKeystoreUnavailable();
      }
      if (raw == null) {
        // 状态称槽有效但读取暂时失败/被清：按可重试不可用处理，不当空 token。
        _throwKeystoreUnavailable();
      }
      final parsed = _parseTokens(raw);
      if (parsed == null) {
        // 槽包损坏：存在待迁移旧键时回退读取并用其修复槽，不能直接判未登录。
        final legacy = await _readLegacyTokens();
        if (!await _hasLegacyTokenData() ||
            !_hasMeaningfulLegacyTokens(legacy)) {
          return const _AlipanTokens();
        }
        await _migrateLegacyTokensLocked(
          legacy,
          store,
          overwriteExisting: true,
        );
        return legacy;
      }
      if (await _hasLegacyTokenData()) {
        final legacy = await _readLegacyTokens();
        if (await _isLegacyNewerThan(legacy, parsed)) {
          if (_sameTokens(parsed, legacy)) {
            await _clearLegacyTokenKeysLocked();
            return parsed;
          }
          // 旧包纪元严格大于槽：优先返回旧包并回试覆写槽；
          // 槽读回与旧包一致前不清旧键与标记（由迁移路径保证）。
          await _migrateLegacyTokensLocked(
            legacy,
            store,
            overwriteExisting: true,
          );
          return legacy;
        }
        // 槽纪元 >= 旧包：槽内容优先，残留旧键/标记仅 best-effort 清理。
        await _clearLegacyTokenKeysLocked();
      }
      return parsed;
    }
    final legacy = await _readLegacyTokens();
    if (!await _hasLegacyTokenData()) return legacy;
    final migratedSlot = await _migrateLegacyTokensLocked(legacy, store);
    return migratedSlot ?? legacy;
  }

  /// 两阶段写入（调用方持有 token 串行锁）：槽写成功并读回一致后才清旧 SQLite
  /// 键与标记；写槽失败先写较新标记与旧单键包，再清可用旧槽；读回不一致先回退
  /// 标记+旧键包保护唯一新副本。
  static Future<void> _writeTokensLocked(_AlipanTokens tokens) async {
    final store = _secretStore();
    final payload = _encodeTokens(tokens);
    var written = false;
    try {
      written = await store.set(SecureSecretSlots.alipanToken, payload);
    } catch (_) {
      written = false;
    }
    if (!written) {
      // 回退写也失败时原样抛出，且不碰旧槽密文（可能是唯一有效副本）。
      await _persistLegacyFallbackLocked(tokens);
      // 仅清可用的槽；清失败/不可用时标记与旧包保留，下次读取优先旧包并回试迁移。
      await _clearSlotIfUsable(store);
      return;
    }
    String? readback;
    try {
      readback = await store.get(SecureSecretSlots.alipanToken);
    } catch (_) {
      readback = null;
    }
    final parsed = readback == null ? null : _parseTokens(readback);
    if (parsed == null || !_sameTokens(parsed, tokens)) {
      var legacySaved = false;
      try {
        await _persistLegacyFallbackLocked(tokens);
        legacySaved = true;
      } catch (_) {
        legacySaved = false;
      }
      if (legacySaved) {
        // 新 token 已有持久副本与较新标记；清槽失败也由标记保护，下次读取回试迁移。
        await _clearSlotIfUsable(store);
      }
      // 回退写也失败时保留槽位原密文（可能是 set 成功但读回瞬态失败的唯一副本）。
      throw AlipanException('登录凭据写入校验失败，请重试');
    }
    await _clearLegacyTokenKeysLocked();
  }

  static Future<void> _storeToken(Map<String, dynamic> json) =>
      _serializeTokenOp(() => _storeTokenLocked(json));

  static Future<void> _storeTokenLocked(Map<String, dynamic> json) async {
    final access = (json['access_token'] ?? '').toString();
    final refresh = (json['refresh_token'] ?? '').toString();
    final expiresIn = int.tryParse('${json['expires_in'] ?? 7200}') ?? 7200;
    if (access.isEmpty) throw AlipanException('授权失败：未返回 access_token');
    final old = await _readTokensLocked();
    final nextRefresh = refresh.isNotEmpty ? refresh : old.refresh;
    await _writeTokensLocked(
      _AlipanTokens(
        access: access,
        refresh: nextRefresh,
        expiresMs: _nowMs() + (expiresIn - 120) * 1000,
        needsReauth: false,
        epochMs: _nextEpochMs(old.epochMs),
      ),
    );
  }

  /// 确保 access_token 有效（过期前 2 分钟刷新；单飞避免并发轮换）。
  static Future<String> _token() async {
    final tokens = await _readTokens();
    if (tokens.needsReauth) {
      throw AlipanException('需要重新登录阿里云盘', code: 'needs_reauth');
    }
    final now = _nowMs();
    if (tokens.access.isNotEmpty && tokens.expiresMs > now + 60 * 1000) {
      return tokens.access;
    }
    return _refreshAccessToken();
  }

  /// 单飞刷新：并发调用共享同一个 refresh_token 交换，避免轮换后旧 token 失效。
  static Future<String> _refreshAccessToken() {
    final pending = _refreshInFlight;
    if (pending != null) return pending;
    final future = _doRefreshAccessToken();
    _refreshInFlight = future;
    return future.whenComplete(() {
      if (identical(_refreshInFlight, future)) _refreshInFlight = null;
    });
  }

  static Future<String> _doRefreshAccessToken() async {
    await _guardAlipanNetwork();
    final tokens = await _readTokens();
    if (tokens.refresh.isEmpty) {
      await _markNeedsReauth();
      throw AlipanException('未连接阿里云盘', code: 'invalid_grant');
    }
    final id = await clientId();
    final secret = await clientSecret();
    final body = <String, dynamic>{
      'client_id': id,
      'grant_type': 'refresh_token',
      'refresh_token': tokens.refresh,
    };
    if (secret.isNotEmpty) body['client_secret'] = secret;
    Map<String, dynamic> json;
    try {
      json = await _post('/oauth/access_token', body, auth: false);
    } on AlipanException catch (e) {
      if (_isInvalidGrant(e)) {
        await _markNeedsReauth();
        throw AlipanException(
          '需要重新登录阿里云盘',
          statusCode: e.statusCode,
          code: e.code ?? 'invalid_grant',
        );
      }
      rethrow;
    }
    await _storeToken(json);
    final access = (json['access_token'] ?? '').toString();
    if (access.isEmpty) throw AlipanException('刷新登录失败：未返回 access_token');
    return access;
  }

  static Future<void> _markNeedsReauth() => _serializeTokenOp(() async {
    try {
      final old = await _readTokensLocked();
      await _writeTokensLocked(
        _AlipanTokens(
          access: '',
          refresh: old.refresh,
          expiresMs: 0,
          needsReauth: true,
          epochMs: _nextEpochMs(old.epochMs),
        ),
      );
    } catch (_) {
      // 标记失败仍抛出原始错误；下次启动 connected() 可能仍为 true，但刷新会再次失败。
    }
  });

  static Future<void> _clearAccessToken() => _serializeTokenOp(() async {
    try {
      final old = await _readTokensLocked();
      if (old.access.isEmpty && old.expiresMs == 0) return;
      await _writeTokensLocked(
        _AlipanTokens(
          access: '',
          refresh: old.refresh,
          expiresMs: 0,
          needsReauth: old.needsReauth,
          epochMs: _nextEpochMs(old.epochMs),
        ),
      );
    } catch (_) {
      // 清理失败不掩盖原始 401。
    }
  });

  static bool _isInvalidGrant(AlipanException e) {
    final code = (e.code ?? '').toLowerCase();
    return code.contains('invalid_grant') ||
        code.contains('invalidgrant') ||
        code.contains('invalid_refresh_token') ||
        code.contains('invalid_token');
  }

  static bool _isAuthInvalid(AlipanException e) {
    final code = (e.code ?? '').toLowerCase();
    return e.statusCode == 401 ||
        code == 'accesstokenexpired' ||
        code.contains('invalidaccesstoken') ||
        code.contains('invalid_access_token') ||
        code.contains('tokenexpired') ||
        code.contains('access_token_expired');
  }

  // ---- 错误分类（供同步/恢复映射为 CloudNotFound/Conflict/Throttled） ----

  /// 是否「文件/目录不存在」。
  static bool isNotFound(AlipanException e) {
    final code = (e.code ?? '').toLowerCase();
    return e.statusCode == 404 ||
        code.contains('notfound') ||
        code.contains('not_found') ||
        code.contains('filenotfound');
  }

  /// 是否 `refuse` 撞上同名文件/目录。
  static bool isNameConflict(AlipanException e) {
    final code = (e.code ?? '').toLowerCase();
    return e.statusCode == 409 ||
        code.contains('alreadyexists') ||
        code.contains('already_exists') ||
        code.contains('nameconflict') ||
        code.contains('fileexist');
  }

  /// 是否限流/临时拒绝（429，或开放平台常用的 403 限流）。
  ///
  /// 403 在开放平台也用于限流；这里按「可退避」处理，退避耗尽后由上层报错。
  static bool isThrottled(AlipanException e) {
    final code = (e.code ?? '').toLowerCase();
    return e.statusCode == 429 ||
        e.statusCode == 403 ||
        code.contains('toomanyrequests') ||
        code.contains('throttl') ||
        code.contains('ratelimit') ||
        code.contains('rate_limit');
  }

  // ---- 空间/目录 ----

  /// 默认 drive_id（缓存到 configs）。
  static Future<String> driveId({AlipanTransport? transport}) async {
    final saved = await getConfig(key: kAlipanDriveId);
    if (saved.isNotEmpty) return saved;
    final token = await _token();
    // 阿里云盘 getDriveInfo 只接受 POST（GET 返回 HttpRequestMethodNotSupported）
    final json = await _post(
      '/adrive/v1.0/user/getDriveInfo',
      const <String, dynamic>{},
      token: token,
      transport: transport,
    );
    final id =
        (json['default_drive_id'] ??
                json['resource_drive_id'] ??
                json['backup_drive_id'] ??
                '')
            .toString();
    if (id.isEmpty) throw AlipanException('获取云盘空间失败');
    await setConfig(key: kAlipanDriveId, value: id);
    return id;
  }

  /// 确保备份目录存在，返回目录 file_id（缓存到 configs）。
  ///
  /// `verifyCached` 为 true 时按路径复核缓存：目录不存在/已换账号时清缓存重解析
  /// （修 `.db` 快照把旧手机的 `alipan_folder_id` 带过来导致列错目录）。
  /// 网络/限流等临时错误保留缓存，不因一次校验失败阻断。
  static Future<String> ensureFolder({
    AlipanTransport? transport,
    bool verifyCached = false,
  }) async {
    final saved = await getConfig(key: kAlipanFolderId);
    if (saved.isNotEmpty && !verifyCached) return saved;
    final token = await _token();
    final drive = await driveId(transport: transport);
    if (saved.isNotEmpty) {
      try {
        final resolved = await _folderIdByPath(token, drive, transport);
        if (resolved == saved) return saved;
        if (resolved != null) {
          await setConfig(key: kAlipanFolderId, value: resolved);
          return resolved;
        }
        await setConfig(key: kAlipanFolderId, value: '');
      } on AlipanException catch (e) {
        if (!isNotFound(e)) return saved;
        await setConfig(key: kAlipanFolderId, value: '');
      }
    }
    final existing = await _folderIdByPath(token, drive, transport);
    if (existing != null) {
      await setConfig(key: kAlipanFolderId, value: existing);
      return existing;
    }
    try {
      final created = await _post(
        '/adrive/v1.0/openFile/create',
        <String, dynamic>{
          'drive_id': drive,
          'parent_file_id': 'root',
          'name': kAlipanFolderName,
          'type': 'folder',
          'check_name_mode': 'refuse',
        },
        token: token,
        transport: transport,
      );
      final id = (created['file_id'] ?? '').toString();
      if (id.isEmpty) throw AlipanException('创建云盘备份目录失败');
      await setConfig(key: kAlipanFolderId, value: id);
      return id;
    } on AlipanException catch (e) {
      // 并发创建时 refuse 会报已存在：按路径再解析一次。
      if (!isNameConflict(e)) rethrow;
      final id = await _folderIdByPath(token, drive, transport);
      if (id == null) rethrow;
      await setConfig(key: kAlipanFolderId, value: id);
      return id;
    }
  }

  /// 按绝对路径解析目录 id；不存在返回 null。
  static Future<String?> _folderIdByPath(
    String token,
    String drive,
    AlipanTransport? transport,
  ) async {
    try {
      final got = await _post(
        '/adrive/v1.0/openFile/get_by_path',
        <String, dynamic>{
          'drive_id': drive,
          'file_path': '/$kAlipanFolderName',
        },
        token: token,
        transport: transport,
      );
      final id = (got['file_id'] ?? '').toString();
      return id.isEmpty ? null : id;
    } on AlipanException catch (e) {
      if (isNotFound(e)) return null;
      rethrow;
    }
  }

  /// 按绝对路径解析文件/目录；不存在返回 null。
  static Future<AlipanFile?> getByPath(
    String path, {
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    try {
      final json = await _post(
        '/adrive/v1.0/openFile/get_by_path',
        <String, dynamic>{'drive_id': d, 'file_path': path},
        token: t,
        transport: transport,
      );
      final id = (json['file_id'] ?? '').toString();
      if (id.isEmpty) return null;
      return AlipanFile(
        fileId: id,
        name: (json['name'] ?? '').toString(),
        size: int.tryParse('${json['size'] ?? 0}') ?? 0,
        createdAt: (json['created_at'] ?? '').toString(),
        type: (json['type'] ?? 'file').toString(),
      );
    } on AlipanException catch (e) {
      if (isNotFound(e)) return null;
      rethrow;
    }
  }

  /// 在 `parentId` 下确保名为 [name] 的目录存在，返回目录 id。
  ///
  /// `get_by_path` 只接受绝对路径，无法按父 id 拼接（目录可能被改名/移动）；
  /// 因此先列父目录，不存在再 `refuse` 创建，冲突时再列一次。
  static Future<String> ensureSubfolder({
    required String parentId,
    required String name,
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    Future<String?> find() async {
      final items = await listFolderById(
        parentId,
        includeFolders: true,
        transport: transport,
        token: t,
        drive: d,
      );
      for (final item in items) {
        if (item.isFolder && item.name == name) return item.fileId;
      }
      return null;
    }

    final existing = await find();
    if (existing != null) return existing;
    try {
      final created = await _post(
        '/adrive/v1.0/openFile/create',
        <String, dynamic>{
          'drive_id': d,
          'parent_file_id': parentId,
          'name': name,
          'type': 'folder',
          'check_name_mode': 'refuse',
        },
        token: t,
        transport: transport,
      );
      final id = (created['file_id'] ?? '').toString();
      if (id.isEmpty) throw AlipanException('创建云盘目录失败：$name');
      return id;
    } on AlipanException catch (e) {
      if (!isNameConflict(e)) rethrow;
      final raced = await find();
      if (raced != null) return raced;
      rethrow;
    }
  }

  /// 列出目录内容（默认只文件；`includeFolders` 用于目录解析）。
  static Future<List<AlipanFile>> listFolderById(
    String folderId, {
    bool includeFolders = false,
    AlipanTransport? transport,
    String? token,
    String? drive,
    int maxPages = kAlipanMaxListPages,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    return listFolderWith(
      transport ?? debugTransport ?? defaultTransport,
      token: t,
      drive: d,
      folder: folderId,
      includeFolders: includeFolders,
      maxPages: maxPages,
    );
  }

  // ---- 文件 ----

  /// 上传本地文件到备份目录（默认 `auto_rename`，统一管线请用
  /// [uploadToBackupFolder] 并显式 `refuse`）。
  static Future<void> upload(
    String localPath, {
    String? name,
    String checkNameMode = 'auto_rename',
  }) async {
    final token = await _token();
    final drive = await driveId();
    final folder = await ensureFolder();
    final file = File(localPath);
    if (!await file.exists()) throw AlipanException('本地备份文件不存在');
    final fileName = name ?? localPath.split(Platform.pathSeparator).last;
    await uploadWithTransport(
      transport: defaultTransport,
      token: token,
      drive: drive,
      folder: folder,
      file: file,
      fileName: fileName,
      checkNameMode: checkNameMode,
    );
  }

  /// 上传到备份根目录（旧版兼容路径）；同名策略默认 `refuse`，绝不自动改名。
  static Future<AlipanFile> uploadToBackupFolder({
    required File file,
    required String name,
    String checkNameMode = 'refuse',
  }) async {
    final token = await _token();
    final drive = await driveId();
    // 目录缓存按路径复核：旧手机带来的 folder_id 不会把上传引到错误目录。
    final folder = await ensureFolder(verifyCached: true);
    return uploadToFolder(
      folderId: folder,
      file: file,
      fileName: name,
      checkNameMode: checkNameMode,
      token: token,
      drive: drive,
    );
  }

  /// 只读解析 `v5/` 目录 id；目录不存在返回 null（不会创建目录）。
  static Future<String?> findV5Folder({
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    final got = await getByPath(
      kAlipanV5FolderPath,
      transport: transport,
      token: t,
      drive: d,
    );
    if (got == null || !got.isFolder) return null;
    return got.fileId;
  }

  /// 确保 `v5/` 目录存在并返回目录 id（仅上传路径调用）。
  static Future<String> ensureV5Folder({
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    final existing = await findV5Folder(
      transport: transport,
      token: t,
      drive: d,
    );
    if (existing != null) return existing;
    final root = await ensureFolder(transport: transport, verifyCached: true);
    return ensureSubfolder(
      parentId: root,
      name: kAlipanV5FolderName,
      transport: transport,
      token: t,
      drive: d,
    );
  }

  /// 上传到 `v5/` 目录（新 `.rstar` 云上传统一入口）；同名策略默认 `refuse`。
  static Future<AlipanFile> uploadToV5Folder({
    required File file,
    required String name,
    String checkNameMode = 'refuse',
  }) async {
    final token = await _token();
    final drive = await driveId();
    final folder = await ensureV5Folder(token: token, drive: drive);
    return uploadToFolder(
      folderId: folder,
      file: file,
      fileName: name,
      checkNameMode: checkNameMode,
      token: token,
      drive: drive,
    );
  }

  /// 上传到指定目录并返回云端文件；同步产物必须 `refuse`，不覆盖同名。
  static Future<AlipanFile> uploadToFolder({
    required String folderId,
    required File file,
    required String fileName,
    String checkNameMode = 'refuse',
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    if (!await file.exists()) throw AlipanException('本地文件不存在：$fileName');
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    return uploadWithTransport(
      transport: transport ?? debugTransport ?? defaultTransport,
      token: t,
      drive: d,
      folder: folderId,
      file: file,
      fileName: fileName,
      checkNameMode: checkNameMode,
    );
  }

  /// 上传编排（可注入传输层）：create 申请分片 → 逐片 PUT → complete。
  ///
  /// 契约（RP-13）：
  /// - create 请求携带 `part_info_list[].part_number`（官方选填字段，最大 10000 片）；
  /// - 响应每片 `upload_url` 只上传自己对应的字节区间，不再把整文件塞进 `parts.first`；
  /// - 全部 PUT 成功后才调用 `complete`（v1 契约只要求 drive_id/file_id/upload_id；
  ///   若后续契约要求分片 etag，需在此保存 PUT 响应头并回传）；
  /// - `rapid_upload`/无分片（秒传）保持原行为：不 PUT、不 complete。
  @visibleForTesting
  static Future<AlipanFile> uploadWithTransport({
    required AlipanTransport transport,
    required String token,
    required String drive,
    required String folder,
    required File file,
    required String fileName,
    String checkNameMode = 'auto_rename',
  }) async {
    await _guardAlipanNetwork();
    final size = await file.length();
    final plans = planUploadParts(size);
    final created = await transport.postJson(
      '/adrive/v1.0/openFile/create',
      <String, dynamic>{
        'drive_id': drive,
        'parent_file_id': folder,
        'name': fileName,
        'type': 'file',
        'size': size,
        // 开放平台只接受 ignore / auto_rename / refuse / check_name_and_hash
        //（overwrite 会返回 InvalidParameter.CheckNameMode）。同步产物用
        // refuse：同名时让调用方决定复用还是删旧，绝不让服务端悄悄改名。
        'check_name_mode': checkNameMode,
        if (plans.isNotEmpty)
          'part_info_list': <Map<String, dynamic>>[
            for (final p in plans)
              <String, dynamic>{'part_number': p.partNumber},
          ],
      },
      token: token,
    );
    final fileId = (created['file_id'] ?? '').toString();
    final uploadId = (created['upload_id'] ?? '').toString();
    final partsJson = (created['part_info_list'] as List<dynamic>?) ?? const [];
    if (fileId.isEmpty) throw AlipanException('创建云端文件失败');
    AlipanFile result() => AlipanFile(
      fileId: fileId,
      name: (created['name'] ?? fileName).toString(),
      size: int.tryParse('${created['size'] ?? size}') ?? size,
      createdAt: (created['created_at'] ?? '').toString(),
    );
    // 秒传/同名已存在：服务端直接返回文件，无需上传分片
    final rapid = created['rapid_upload'] == true || partsJson.isEmpty;
    if (rapid) return result();

    // 按 part_number 建索引；重复/缺失/额外都视为契约异常，不能错位上传。
    final urls = <int, String>{};
    for (final raw in partsJson) {
      if (raw is! Map) continue;
      final n = int.tryParse('${raw['part_number'] ?? 0}') ?? 0;
      final url = (raw['upload_url'] ?? '').toString();
      if (n <= 0 || url.isEmpty) {
        throw AlipanException('上传分片信息不完整（part_number=$n）');
      }
      if (urls.containsKey(n)) {
        throw AlipanException('上传分片信息重复（part_number=$n）');
      }
      urls[n] = url;
    }
    if (urls.length != plans.length) {
      throw AlipanException(
        '云盘返回分片数 ${urls.length} 与文件大小所需的 ${plans.length} 不一致',
      );
    }
    for (final part in plans) {
      await _guardAlipanNetwork();
      final url = urls[part.partNumber];
      if (url == null) throw AlipanException('缺少分片 ${part.partNumber} 的上传地址');
      // 任一分片失败直接抛出：不调用 complete，界面可安全重试。
      await transport.putBytes(url, file, part.start, part.length);
    }
    await transport.postJson(
      '/adrive/v1.0/openFile/complete',
      <String, dynamic>{
        'drive_id': drive,
        'file_id': fileId,
        'upload_id': uploadId,
      },
      token: token,
    );
    return result();
  }

  /// 列出旧备份根目录内的文件（新→旧），按 file_id 去重后按创建时间倒序。
  ///
  /// 保持旧根目录语义（`prune` 与旧版 App 共用）；`v5/` 用 [listV5Files]。
  static Future<List<AlipanFile>> listFiles({
    AlipanTransport? transport,
  }) async {
    final token = await _token();
    final drive = await driveId(transport: transport);
    // 缓存按路径复核，避免旧手机 folder_id 跨机污染。
    final folder = await ensureFolder(transport: transport, verifyCached: true);
    final all = <AlipanFile>[
      ...await listFolderWith(
        transport ?? debugTransport ?? defaultTransport,
        token: token,
        drive: drive,
        folder: folder,
      ),
    ];
    return mergeFiles(all);
  }

  /// 列出 `v5/` 目录内的文件（新→旧）；目录不存在返回空列表（只读，不创建）。
  static Future<List<AlipanFile>> listV5Files({
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    final folder = await findV5Folder(transport: transport, token: t, drive: d);
    if (folder == null) return const <AlipanFile>[];
    final all = await listFolderWith(
      transport ?? debugTransport ?? defaultTransport,
      token: t,
      drive: d,
      folder: folder,
    );
    return mergeFiles(all);
  }

  /// 旧根目录 + `v5/` 合并备份列表（只读展示/恢复候选用，不参与 `prune`）。
  ///
  /// 只保留 `.db` / `.rstar`，避免无关文件被页面当成最新备份。
  static Future<List<AlipanFile>> listAllBackupFiles({
    AlipanTransport? transport,
  }) async {
    final root = await listFiles(transport: transport);
    final v5 = await listV5Files(transport: transport);
    bool isBackup(AlipanFile f) {
      final lower = f.name.toLowerCase();
      return lower.endsWith('.db') || lower.endsWith('.rstar');
    }

    return mergeFiles(<AlipanFile>[
      ...root.where(isBackup),
      ...v5.where(isBackup),
    ]);
  }

  static Future<void> download(
    String fileId,
    String destPath, {
    int? expectedSize,
    AlipanTransport? transport,
  }) async {
    await _guardAlipanNetwork();
    final token = await _token();
    final drive = await driveId(transport: transport);
    final json = await _post(
      '/adrive/v1.0/openFile/getDownloadUrl',
      <String, dynamic>{
        'drive_id': drive,
        'file_id': fileId,
        'expire_sec': 900,
      },
      token: token,
      transport: transport,
    );
    final url = (json['url'] ?? '').toString();
    if (url.isEmpty) throw AlipanException('获取下载地址失败');
    final declared = int.tryParse('${json['size'] ?? 0}') ?? 0;
    final expected = expectedSize ?? declared;
    final tmp = File(
      '$destPath.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}',
    );
    // 在途翻转：拿到下载地址后、真正建连前再查一次。
    await _guardAlipanNetwork();
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(_timeout);
      if (resp.statusCode != HttpStatus.ok) {
        throw AlipanException('下载失败（HTTP ${resp.statusCode}）');
      }
      final sink = tmp.openWrite();
      try {
        await resp.pipe(sink);
      } finally {
        await sink.close();
      }
      final actual = await tmp.length();
      if (expected > 0 && actual != expected) {
        throw AlipanException('下载文件大小不符（$actual/$expected）');
      }
      await tmp.rename(destPath);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {
        // 清理失败不掩盖原始错误
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  /// 断点续传下载：从 [startAt] 字节继续写 [destPath]。
  ///
  /// 与 [download] 的「临时文件 + rename」不同，这里直接写目标文件并在失败时
  /// 保留已写部分，供下次从文件长度续传；调用方负责最终大小/哈希校验。
  static Future<void> downloadRange(
    String fileId,
    String destPath, {
    int startAt = 0,
    int? expectedSize,
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    await _guardAlipanNetwork();
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    final json = await _post(
      '/adrive/v1.0/openFile/getDownloadUrl',
      <String, dynamic>{'drive_id': d, 'file_id': fileId, 'expire_sec': 900},
      token: t,
      transport: transport,
    );
    final url = (json['url'] ?? '').toString();
    if (url.isEmpty) throw AlipanException('获取下载地址失败');
    final expected =
        expectedSize ?? (int.tryParse('${json['size'] ?? 0}') ?? 0);
    final dest = File(destPath);
    await dest.parent.create(recursive: true);
    var offset = startAt < 0 ? 0 : startAt;
    if (expected > 0 && offset > expected) {
      if (await dest.exists()) await dest.delete();
      offset = 0;
    }
    if (expected > 0 && offset == expected && await dest.exists()) return;

    // 在途翻转：拿到下载地址/准备目录后、真正建连前再查一次。
    await _guardAlipanNetwork();
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      if (offset > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      }
      final resp = await req.close().timeout(_timeout);
      if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        await resp.drain<void>();
        if (expected > 0 &&
            await dest.exists() &&
            await dest.length() == expected) {
          return;
        }
        throw AlipanException('下载断点无效（HTTP 416）');
      }
      if (resp.statusCode != HttpStatus.ok &&
          resp.statusCode != HttpStatus.partialContent) {
        await resp.drain<void>();
        throw AlipanException(
          '下载失败（HTTP ${resp.statusCode}）',
          statusCode: resp.statusCode,
        );
      }
      // 服务端忽略 Range 返回 200 时，必须从头覆盖，不能把完整内容追加到断点后。
      final append = offset > 0 && resp.statusCode == HttpStatus.partialContent;
      final sink = dest.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      try {
        await resp.pipe(sink);
      } finally {
        await sink.close();
      }
      final actual = await dest.length();
      if (expected > 0 && actual != expected) {
        throw AlipanException('下载文件大小不符（$actual/$expected）');
      }
    } finally {
      client.close(force: true);
    }
  }

  /// 按 file_id 去重并按创建时间倒序（纯函数，分页测试与列表共用）。
  @visibleForTesting
  static List<AlipanFile> mergeFiles(Iterable<AlipanFile> files) {
    final seen = <String>{};
    final out = <AlipanFile>[];
    for (final f in files) {
      if (seen.add(f.fileId)) out.add(f);
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  /// 列出一个目录下的全部文件（跟随 `next_marker` 翻页）。
  ///
  /// 异常保护：`next_marker` 与上一页相同/重复、或页数超过上限时抛错，
  /// 不静默返回部分列表（RP-13）。
  @visibleForTesting
  static Future<List<AlipanFile>> listFolderWith(
    AlipanTransport transport, {
    required String token,
    required String drive,
    required String folder,
    bool includeFolders = false,
    int maxPages = kAlipanMaxListPages,
  }) async {
    await _guardAlipanNetwork();
    final out = <AlipanFile>[];
    final seenMarkers = <String>{};
    var marker = '';
    for (var page = 0; page < maxPages; page++) {
      await _guardAlipanNetwork();
      final json = await transport.postJson(
        '/adrive/v1.0/openFile/list',
        <String, dynamic>{
          'drive_id': drive,
          'parent_file_id': folder,
          'limit': kAlipanListPageSize,
          'order_by': 'created_at',
          'order_direction': 'DESC',
          'fields': '*',
          if (marker.isNotEmpty) 'marker': marker,
        },
        token: token,
      );
      final items = (json['items'] as List<dynamic>?) ?? const [];
      for (final m in items.whereType<Map<String, dynamic>>()) {
        final type = (m['type'] ?? 'file').toString();
        if (type != 'file' && !(includeFolders && type == 'folder')) continue;
        out.add(
          AlipanFile(
            fileId: (m['file_id'] ?? '').toString(),
            name: (m['name'] ?? '').toString(),
            size: int.tryParse('${m['size'] ?? 0}') ?? 0,
            createdAt: (m['created_at'] ?? '').toString(),
            type: type,
          ),
        );
      }
      final next = (json['next_marker'] ?? '').toString();
      if (next.isEmpty) return out;
      if (next == marker || !seenMarkers.add(next)) {
        throw AlipanException('云盘分页标记重复，已中止（避免死循环）');
      }
      marker = next;
    }
    throw AlipanException('云盘分页超过上限（$maxPages 页），已中止');
  }

  /// 删除云端文件。
  ///
  /// 开放平台 `openFile/delete` 的回收站/物理销毁语义尚未在真机真账号实测；
  /// 对外文案只写「本应用无法撤回」，不声称物理销毁。
  static Future<void> delete(
    String fileId, {
    AlipanTransport? transport,
    String? token,
    String? drive,
  }) async {
    final t = token ?? await _token();
    final d = drive ?? await driveId(transport: transport);
    await _post(
      '/adrive/v1.0/openFile/delete',
      <String, dynamic>{'drive_id': d, 'file_id': fileId},
      token: t,
      transport: transport,
    );
  }

  /// 按保留份数清理云端旧备份：`.db` 快照与 `.rstar` 包**分池**，各保留 [keep]。
  ///
  /// - 删除 `.db` 时成对删 `meta/<base>.meta.json`（存在才删，缺失忽略）；
  /// - 分池避免即时上传的快照把手工/加密包挤出保留池。
  static Future<void> prune(int keep) async {
    if (keep <= 0) return;
    final fresh = await listFiles();
    final snapshots = fresh
        .where((f) => f.name.toLowerCase().endsWith('.db'))
        .toList(growable: false);
    final bundles = fresh
        .where((f) => f.name.toLowerCase().endsWith('.rstar'))
        .toList(growable: false);
    for (final file in snapshots.skip(keep)) {
      await delete(file.fileId);
      await _deleteMetaFor(file.name);
    }
    for (final file in bundles.skip(keep)) {
      await delete(file.fileId);
    }
  }

  /// 删除 `meta/<base>.meta.json`（不存在/失败都忽略）。
  static Future<void> _deleteMetaFor(String ledgerName) async {
    final lower = ledgerName.toLowerCase();
    if (!lower.endsWith('.db')) return;
    final base = ledgerName.substring(0, ledgerName.length - 3);
    try {
      final meta = await getByPath('/$kAlipanFolderName/meta/$base.meta.json');
      if (meta != null && !meta.isFolder) {
        await delete(meta.fileId);
      }
    } catch (_) {
      // meta 不是恢复前置条件：删不到不影响快照清理。
    }
  }

  // ---- HTTP ----

  static Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    String? token,
    bool auth = true,
    AlipanTransport? transport,
  }) async {
    await _guardAlipanNetwork();
    final t = auth ? (token ?? await _token()) : token;
    final tr = transport ?? debugTransport;
    try {
      return await _send(path, body, token: t, transport: tr);
    } on AlipanException catch (e) {
      if (!auth || !_isAuthInvalid(e)) rethrow;
      // 401/无效 token：强制刷新一次后重试原请求；仍失败就报错。
      final fresh = await _refreshAccessToken();
      return _send(path, body, token: fresh, transport: tr);
    }
  }

  static Future<Map<String, dynamic>> _send(
    String path,
    Map<String, dynamic> body, {
    String? token,
    AlipanTransport? transport,
  }) async {
    await _guardAlipanNetwork();
    if (transport != null) {
      return transport.postJson(path, body, token: token);
    }
    return _request('POST', path, body: body, token: token);
  }

  static Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? token,
  }) async {
    await _guardAlipanNetwork();
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final uri = Uri.parse(path.startsWith('http') ? path : '$base$path');
      final req = method == 'GET'
          ? await client.getUrl(uri)
          : await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.headers.set('Accept', 'application/json');
      if (token != null && token.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $token');
      }
      if (body != null) {
        req.add(utf8.encode(jsonEncode(body)));
      }
      final resp = await req.close().timeout(_timeout);
      final text = await resp.transform(utf8.decoder).join();
      Map<String, dynamic> json = <String, dynamic>{};
      if (text.isNotEmpty) {
        try {
          json = jsonDecode(text) as Map<String, dynamic>;
        } catch (_) {
          throw AlipanException('云盘返回了无法解析的数据（HTTP ${resp.statusCode}）');
        }
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final code = (json['code'] ?? '').toString();
        final msg = (json['message'] ?? '').toString();
        if (code == 'AccessTokenExpired' || resp.statusCode == 401) {
          await _clearAccessToken();
        }
        throw AlipanException(
          msg.isNotEmpty ? '$msg（$code）' : '云盘请求失败（HTTP ${resp.statusCode}）',
          statusCode: resp.statusCode,
          code: code.isEmpty ? null : code,
        );
      }
      return json;
    } on SocketException catch (e) {
      throw AlipanException('网络不可用：${e.message}');
    } on TimeoutException {
      throw AlipanException('云盘请求超时');
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _putRange(
    String url,
    File file,
    int start,
    int length,
  ) async {
    await _guardAlipanNetwork();
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.putUrl(Uri.parse(url));
      // 不要设置 Content-Type：阿里云盘返回的是 OSS 预签名 URL，额外头部会使
      // 签名校验失败（实测带 application/octet-stream 会 403，缺省则 200）。
      req.contentLength = length;
      await req.addStream(file.openRead(start, start + length));
      final resp = await req.close().timeout(const Duration(minutes: 5));
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw AlipanException('上传分片失败（HTTP ${resp.statusCode}）');
      }
    } finally {
      client.close(force: true);
    }
  }

  // ---- SHA-256（PKCE 用，避免引入 crypto 依赖） ----
  /// 纯 Dart SHA-256（FIPS 180-4；仅用于 PKCE 的 code_challenge）。
  static List<int> sha256Bytes(List<int> data) {
    const k = <int>[
      0x428a2f98,
      0x71374491,
      0xb5c0fbcf,
      0xe9b5dba5,
      0x3956c25b,
      0x59f111f1,
      0x923f82a4,
      0xab1c5ed5,
      0xd807aa98,
      0x12835b01,
      0x243185be,
      0x550c7dc3,
      0x72be5d74,
      0x80deb1fe,
      0x9bdc06a7,
      0xc19bf174,
      0xe49b69c1,
      0xefbe4786,
      0x0fc19dc6,
      0x240ca1cc,
      0x2de92c6f,
      0x4a7484aa,
      0x5cb0a9dc,
      0x76f988da,
      0x983e5152,
      0xa831c66d,
      0xb00327c8,
      0xbf597fc7,
      0xc6e00bf3,
      0xd5a79147,
      0x06ca6351,
      0x14292967,
      0x27b70a85,
      0x2e1b2138,
      0x4d2c6dfc,
      0x53380d13,
      0x650a7354,
      0x766a0abb,
      0x81c2c92e,
      0x92722c85,
      0xa2bfe8a1,
      0xa81a664b,
      0xc24b8b70,
      0xc76c51a3,
      0xd192e819,
      0xd6990624,
      0xf40e3585,
      0x106aa070,
      0x19a4c116,
      0x1e376c08,
      0x2748774c,
      0x34b0bcb5,
      0x391c0cb3,
      0x4ed8aa4a,
      0x5b9cca4f,
      0x682e6ff3,
      0x748f82ee,
      0x78a5636f,
      0x84c87814,
      0x8cc70208,
      0x90befffa,
      0xa4506ceb,
      0xbef9a3f7,
      0xc67178f2,
    ];
    final h = <int>[
      0x6a09e667,
      0xbb67ae85,
      0x3c6ef372,
      0xa54ff53a,
      0x510e527f,
      0x9b05688c,
      0x1f83d9ab,
      0x5be0cd19,
    ];
    final msg = List<int>.from(data)..add(0x80);
    while (msg.length % 64 != 56) {
      msg.add(0);
    }
    final bitLen = data.length * 8;
    for (var i = 7; i >= 0; i--) {
      msg.add((bitLen >> (i * 8)) & 0xff);
    }
    int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;
    final w = List<int>.filled(64, 0);
    for (var chunk = 0; chunk < msg.length; chunk += 64) {
      for (var i = 0; i < 16; i++) {
        w[i] =
            (msg[chunk + i * 4] << 24) |
            (msg[chunk + i * 4 + 1] << 16) |
            (msg[chunk + i * 4 + 2] << 8) |
            msg[chunk + i * 4 + 3];
      }
      for (var i = 16; i < 64; i++) {
        final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
      }
      var a = h[0], b = h[1], c = h[2], d = h[3];
      var e = h[4], f = h[5], g = h[6], hh = h[7];
      for (var i = 0; i < 64; i++) {
        final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        final ch = (e & f) ^ ((~e) & g);
        final t1 = (hh + s1 + ch + k[i] + w[i]) & 0xffffffff;
        final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final t2 = (s0 + maj) & 0xffffffff;
        hh = g;
        g = f;
        f = e;
        e = (d + t1) & 0xffffffff;
        d = c;
        c = b;
        b = a;
        a = (t1 + t2) & 0xffffffff;
      }
      h[0] = (h[0] + a) & 0xffffffff;
      h[1] = (h[1] + b) & 0xffffffff;
      h[2] = (h[2] + c) & 0xffffffff;
      h[3] = (h[3] + d) & 0xffffffff;
      h[4] = (h[4] + e) & 0xffffffff;
      h[5] = (h[5] + f) & 0xffffffff;
      h[6] = (h[6] + g) & 0xffffffff;
      h[7] = (h[7] + hh) & 0xffffffff;
    }
    final out = <int>[];
    for (final v in h) {
      out
        ..add((v >> 24) & 0xff)
        ..add((v >> 16) & 0xff)
        ..add((v >> 8) & 0xff)
        ..add(v & 0xff);
    }
    return out;
  }
}

/// 生产传输层：复用 `AlipanClient` 的 dart:io 实现。
/// 测试内存槽位存储：模拟原生多槽隔离（未知槽拒绝、空值不落槽）。
class _DebugSecretStore implements SecureSecretStore {
  _DebugSecretStore(this.values);

  final Map<String, String> values;

  @override
  Future<SecureSecretStatus> status(String slot) async {
    if (!SecureSecretSlots.all.contains(slot)) {
      return const SecureSecretStatus(
        has: false,
        error: kSecureSecretUnknownSlot,
      );
    }
    final value = values[slot] ?? '';
    return SecureSecretStatus(has: value.isNotEmpty);
  }

  @override
  Future<String?> get(String slot) async {
    final value = values[slot];
    return value == null || value.isEmpty ? null : value;
  }

  @override
  Future<bool> set(String slot, String value) async {
    if (!SecureSecretSlots.all.contains(slot) || value.isEmpty) return false;
    values[slot] = value;
    return true;
  }

  @override
  Future<bool> clear(String slot) async {
    if (!SecureSecretSlots.all.contains(slot)) return false;
    values.remove(slot);
    return true;
  }
}

class _HttpAlipanTransport implements AlipanTransport {
  const _HttpAlipanTransport();

  @override
  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) => AlipanClient._post(path, body, token: token);

  @override
  Future<void> putBytes(String url, File file, int start, int length) =>
      AlipanClient._putRange(url, file, start, length);
}
