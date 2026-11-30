// 阿里云盘客户端（WP-23c，ADR-0019 D4/D5）。
//
// 协议逐条对照原版 SDK（reference/jadx/com/alicloud/databox/opensdk）：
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

import 'package:flutter/foundation.dart' show debugPrint;

import '../rust/api.dart';

/// 配置键。
const String kAlipanClientId = 'alipan_client_id';
const String kAlipanClientSecret = 'alipan_client_secret';
const String kAlipanAccessToken = 'alipan_access_token';
const String kAlipanRefreshToken = 'alipan_refresh_token';
const String kAlipanExpiresMs = 'alipan_expires_ms';
const String kAlipanDriveId = 'alipan_drive_id';
const String kAlipanFolderId = 'alipan_folder_id';
const String kAlipanCodeVerifier = 'alipan_code_verifier';
/// 本次授权会话的一次性 state（RP-42：回调必须匹配，成功后立即失效）。
const String kAlipanAuthState = 'alipan_auth_state';
/// 自动上传开关。
const String kAlipanAuto = 'alipan_auto';
/// 云端保留份数。
const String kAlipanKeep = 'alipan_keep';

/// 云端备份目录名（阿里云盘根目录下；新上传只写这里）。
const String kAlipanFolderName = 'R星记账备份';
/// 旧品牌云端目录：只读并入列表，改名前的云端备份仍可下载恢复。
const String kAlipanLegacyFolderName = '小星记账备份';

/// 内置应用凭据（开放平台「R星记账」应用，开发者统一申请后随安装包分发）。
///
/// 终端用户不需要（也不应该需要）申请或填写自己的 client_id/secret；
/// configs 里的同名键仅作开发期覆盖用，空时一律回落到这里。
/// 注意：secret 只出现在源码与本机 configs，禁止写进日志/文档/截图。
const String kAlipanBuiltinClientId = '0189a14ebbc547b69eb1852efc1ec09f';
const String kAlipanBuiltinClientSecret = 'ac7a91d488e24b6d9e0b27372738cfa8';

/// 云盘操作异常（message 为面向上级的中文提示）。
class AlipanException implements Exception {
  /// 创建异常。
  AlipanException(this.message);

  /// 提示文案。
  final String message;

  @override
  String toString() => message;
}

/// 云端文件。
class AlipanFile {
  /// 创建文件描述。
  AlipanFile({
    required this.fileId,
    required this.name,
    required this.size,
    required this.createdAt,
  });

  /// 文件 id
  final String fileId;
  /// 文件名
  final String name;
  /// 字节大小
  final int size;
  /// 创建时间（原样字符串，仅展示）
  final String createdAt;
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

/// 阿里云盘客户端（静态方法，token 在 configs 里）。
class AlipanClient {
  AlipanClient._();

  static const String base = 'https://openapi.alipan.com';
  static const String scope = 'user:base,file:all:read,file:all:write';
  static const Duration _timeout = Duration(seconds: 30);

  // ---- 凭据 ----

  /// 应用内置的 client_id（configs 仅开发期覆盖，通常为空 → 内置值）。
  static Future<String> clientId() async {
    final saved = await getConfig(key: kAlipanClientId);
    return saved.isNotEmpty ? saved : kAlipanBuiltinClientId;
  }

  /// 应用内置的 client_secret（同 [clientId]，终端用户无需感知）。
  static Future<String> clientSecret() async {
    final saved = await getConfig(key: kAlipanClientSecret);
    return saved.isNotEmpty ? saved : kAlipanBuiltinClientSecret;
  }

  /// 是否已有可用凭据（内置值恒为 true；保留给诊断/测试）。
  static Future<bool> configured() async => (await clientId()).isNotEmpty;

  /// 是否已连接（有 refresh/access token）。
  static Future<bool> connected() async =>
      (await getConfig(key: kAlipanRefreshToken)).isNotEmpty;

  /// 保存应用凭据（client_id 必需，secret 可选）。
  static Future<void> saveCredentials(String clientId, String secret) async {
    await setConfig(key: kAlipanClientId, value: clientId.trim());
    await setConfig(key: kAlipanClientSecret, value: secret.trim());
  }

  /// 断开连接（保留 client_id，清 token）。
  static Future<void> disconnect() async {
    for (final k in <String>[
      kAlipanAccessToken,
      kAlipanRefreshToken,
      kAlipanExpiresMs,
      kAlipanDriveId,
      kAlipanFolderId,
      kAlipanCodeVerifier,
      kAlipanAuthState,
    ]) {
      await setConfig(key: k, value: '');
    }
  }

  // ---- OAuth（oob + PKCE） ----

  /// 生成一次新的 PKCE verifier（30 字节 hex，同原版）。
  ///
  /// 每次授权都重新生成并覆盖：确保「本次 authorize 用的 challenge」与
  /// 「本次换 token 用的 verifier」严格属于同一次授权，不复用旧会话。
  static Future<String> _newVerifier() async {
    final rnd = Random.secure();
    final bytes = List<int>.generate(30, (_) => rnd.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await setConfig(key: kAlipanCodeVerifier, value: hex);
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
    await setConfig(key: kAlipanAuthState, value: state);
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
      await setConfig(key: kAlipanCodeVerifier, value: '');
      debugPrint('[alipan] authorize(confidential client, no PKCE)');
    }
    final url = '$base/oauth/authorize?${Uri(queryParameters: query).query}';
    return AlipanAuthSession(url: url, state: state);
  }

  /// 生成 n 字节加密随机 hex（state/verifier 通用）。
  static String _randomHex(int bytes) {
    final rnd = Random.secure();
    return List<int>.generate(bytes, (_) => rnd.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// 校验并消费一次性 state；不匹配或已使用时返回 false。
  static Future<bool> _consumeAuthState(String state) async {
    if (!authStateMatches(await getConfig(key: kAlipanAuthState), state)) {
      return false;
    }
    await setConfig(key: kAlipanAuthState, value: '');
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
    final code = extractCode(input);
    if (code.isEmpty) throw AlipanException('未识别到授权码');
    if (state == null || !await _consumeAuthState(state)) {
      throw AlipanException('授权会话无效或已使用，请重新授权');
    }
    final id = await clientId();
    final secret = await clientSecret();
    final verifier = await getConfig(key: kAlipanCodeVerifier);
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
    await setConfig(key: kAlipanCodeVerifier, value: '');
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

  static Future<void> _storeToken(Map<String, dynamic> json) async {
    final access = (json['access_token'] ?? '').toString();
    final refresh = (json['refresh_token'] ?? '').toString();
    final expiresIn = int.tryParse('${json['expires_in'] ?? 7200}') ?? 7200;
    if (access.isEmpty) throw AlipanException('授权失败：未返回 access_token');
    await setConfig(key: kAlipanAccessToken, value: access);
    if (refresh.isNotEmpty) {
      await setConfig(key: kAlipanRefreshToken, value: refresh);
    }
    await setConfig(
      key: kAlipanExpiresMs,
      value: '${DateTime.now().millisecondsSinceEpoch + (expiresIn - 120) * 1000}',
    );
  }

  /// 确保 access_token 有效（过期前 2 分钟刷新；refresh_token 轮换后落库）。
  static Future<String> _token() async {
    final access = await getConfig(key: kAlipanAccessToken);
    final expires = int.tryParse(await getConfig(key: kAlipanExpiresMs)) ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (access.isNotEmpty && expires > now + 60 * 1000) return access;
    final refresh = await getConfig(key: kAlipanRefreshToken);
    if (refresh.isEmpty) throw AlipanException('未连接阿里云盘');
    final id = await clientId();
    final secret = await clientSecret();
    final body = <String, dynamic>{
      'client_id': id,
      'grant_type': 'refresh_token',
      'refresh_token': refresh,
    };
    if (secret.isNotEmpty) body['client_secret'] = secret;
    final json = await _post('/oauth/access_token', body, auth: false);
    await _storeToken(json);
    return (json['access_token'] ?? '').toString();
  }

  // ---- 空间/目录 ----

  /// 默认 drive_id（缓存到 configs）。
  static Future<String> driveId() async {
    final saved = await getConfig(key: kAlipanDriveId);
    if (saved.isNotEmpty) return saved;
    final token = await _token();
    // 阿里云盘 getDriveInfo 只接受 POST（GET 返回 HttpRequestMethodNotSupported）
    final json = await _post(
      '/adrive/v1.0/user/getDriveInfo',
      const <String, dynamic>{},
      token: token,
    );
    final id = (json['default_drive_id'] ??
            json['resource_drive_id'] ??
            json['backup_drive_id'] ??
            '')
        .toString();
    if (id.isEmpty) throw AlipanException('获取云盘空间失败');
    await setConfig(key: kAlipanDriveId, value: id);
    return id;
  }

  /// 确保备份目录存在，返回目录 file_id（缓存到 configs）。
  static Future<String> ensureFolder() async {
    final saved = await getConfig(key: kAlipanFolderId);
    if (saved.isNotEmpty) return saved;
    final token = await _token();
    final drive = await driveId();
    try {
      final got = await _post('/adrive/v1.0/openFile/get_by_path', <String, dynamic>{
        'drive_id': drive,
        'file_path': '/$kAlipanFolderName',
      }, token: token);
      final id = (got['file_id'] ?? '').toString();
      if (id.isNotEmpty) {
        await setConfig(key: kAlipanFolderId, value: id);
        return id;
      }
    } on AlipanException {
      // 不存在 → 走创建
    }
    final created = await _post('/adrive/v1.0/openFile/create', <String, dynamic>{
      'drive_id': drive,
      'parent_file_id': 'root',
      'name': kAlipanFolderName,
      'type': 'folder',
      'check_name_mode': 'refuse',
    }, token: token);
    final id = (created['file_id'] ?? '').toString();
    if (id.isEmpty) throw AlipanException('创建云盘备份目录失败');
    await setConfig(key: kAlipanFolderId, value: id);
    return id;
  }

  // ---- 文件 ----

  /// 上传本地文件到备份目录（同名覆盖）。
  static Future<void> upload(String localPath, {String? name}) async {
    final token = await _token();
    final drive = await driveId();
    final folder = await ensureFolder();
    final file = File(localPath);
    if (!await file.exists()) throw AlipanException('本地备份文件不存在');
    final size = await file.length();
    final fileName = name ?? localPath.split(Platform.pathSeparator).last;
    final created =
        await _post('/adrive/v1.0/openFile/create', <String, dynamic>{
      'drive_id': drive,
      'parent_file_id': folder,
      'name': fileName,
      'type': 'file',
      'size': size,
      // 开放平台只接受 ignore / auto_rename / refuse / check_name_and_hash
      //（overwrite 会返回 InvalidParameter.CheckNameMode）；备份名带时间戳，
      // 用 auto_rename 保证并发/重试时不覆盖旧快照。
      'check_name_mode': 'auto_rename',
    }, token: token);
    final fileId = (created['file_id'] ?? '').toString();
    final uploadId = (created['upload_id'] ?? '').toString();
    final parts = (created['part_info_list'] as List<dynamic>?) ?? const [];
    if (fileId.isEmpty) throw AlipanException('创建云端文件失败');
    // 秒传/同名已存在：服务端直接返回文件，无需上传分片
    final rapid = created['rapid_upload'] == true || parts.isEmpty;
    if (!rapid) {
      final url = ((parts.first as Map<String, dynamic>)['upload_url'] ?? '')
          .toString();
      if (url.isEmpty) throw AlipanException('上传地址为空');
      await _putFile(url, file, size);
      await _post('/adrive/v1.0/openFile/complete', <String, dynamic>{
        'drive_id': drive,
        'file_id': fileId,
        'upload_id': uploadId,
      }, token: token);
    }
  }

  /// 列出备份目录内的文件（新→旧）。
  ///
  /// 新目录为 `R星记账备份`；旧 `小星记账备份` 目录存在时只读并入（改名兼容，
  /// 改名前的云端快照仍可恢复），按 file_id 去重后按创建时间倒序。
  static Future<List<AlipanFile>> listFiles() async {
    final token = await _token();
    final drive = await driveId();
    final folder = await ensureFolder();
    final seen = <String>{};
    final out = <AlipanFile>[];
    void take(List<AlipanFile> files) {
      for (final f in files) {
        if (seen.add(f.fileId)) out.add(f);
      }
    }

    take(await _listFolder(token, drive, folder));
    final legacy = await _findFolder(token, drive, kAlipanLegacyFolderName);
    if (legacy != null && legacy != folder) {
      // 旧目录可能混有原版 App 的其它文件（config/apk 等），只并入本应用能
      // 恢复的 .db 快照，避免列出无法恢复的条目。
      final old = await _safeList(token, drive, legacy);
      take(old.where((f) => f.name.endsWith('.db')).toList());
    }
    out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return out;
  }

  /// 列目录（失败按空列表处理，不影响新目录结果）。
  static Future<List<AlipanFile>> _safeList(
    String token,
    String drive,
    String folder,
  ) async {
    try {
      return await _listFolder(token, drive, folder);
    } on AlipanException {
      return const <AlipanFile>[];
    }
  }

  /// 按路径查目录 file_id（不存在或失败返回 null）。
  static Future<String?> _findFolder(
    String token,
    String drive,
    String name,
  ) async {
    try {
      final got = await _post('/adrive/v1.0/openFile/get_by_path', <String, dynamic>{
        'drive_id': drive,
        'file_path': '/$name',
      }, token: token);
      final id = (got['file_id'] ?? '').toString();
      return id.isEmpty ? null : id;
    } on AlipanException {
      return null;
    }
  }

  /// 列出一个目录下的文件。
  static Future<List<AlipanFile>> _listFolder(
    String token,
    String drive,
    String folder,
  ) async {
    final json = await _post('/adrive/v1.0/openFile/list', <String, dynamic>{
      'drive_id': drive,
      'parent_file_id': folder,
      'limit': 100,
      'order_by': 'created_at',
      'order_direction': 'DESC',
      'fields': '*',
    }, token: token);
    final items = (json['items'] as List<dynamic>?) ?? const [];
    return items
        .whereType<Map<String, dynamic>>()
        .where((m) => (m['type'] ?? 'file') == 'file')
        .map((m) => AlipanFile(
              fileId: (m['file_id'] ?? '').toString(),
              name: (m['name'] ?? '').toString(),
              size: int.tryParse('${m['size'] ?? 0}') ?? 0,
              createdAt: (m['created_at'] ?? '').toString(),
            ))
        .toList();
  }

  /// 下载云端文件到本地路径。
  static Future<void> download(String fileId, String destPath) async {
    final token = await _token();
    final drive = await driveId();
    final json = await _post('/adrive/v1.0/openFile/getDownloadUrl', <String, dynamic>{
      'drive_id': drive,
      'file_id': fileId,
      'expire_sec': 900,
    }, token: token);
    final url = (json['url'] ?? '').toString();
    if (url.isEmpty) throw AlipanException('获取下载地址失败');
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(_timeout);
      if (resp.statusCode != HttpStatus.ok) {
        throw AlipanException('下载失败（HTTP ${resp.statusCode}）');
      }
      final sink = File(destPath).openWrite();
      await resp.pipe(sink);
    } finally {
      client.close(force: true);
    }
  }

  /// 删除云端文件。
  static Future<void> delete(String fileId) async {
    final token = await _token();
    final drive = await driveId();
    await _post('/adrive/v1.0/openFile/delete', <String, dynamic>{
      'drive_id': drive,
      'file_id': fileId,
    }, token: token);
  }

  /// 按保留份数清理云端旧备份（名称以 `rstar-` 开头）。
  static Future<void> prune(int keep) async {
    if (keep <= 0) return;
    final list = (await listFiles()).where((f) => f.name.startsWith('rstar-'));
    final all = list.toList();
    for (final f in all.skip(keep)) {
      await delete(f.fileId);
    }
  }

  // ---- HTTP ----

  static Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    String? token,
    bool auth = true,
  }) async {
    final t = auth ? (token ?? await _token()) : token;
    return _request('POST', path, body: body, token: t);
  }

  static Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? token,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final uri = Uri.parse(path.startsWith('http') ? path : '$base$path');
      final req = method == 'GET' ? await client.getUrl(uri) : await client.postUrl(uri);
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
          await setConfig(key: kAlipanAccessToken, value: '');
        }
        throw AlipanException(
          msg.isNotEmpty ? '$msg（$code）' : '云盘请求失败（HTTP ${resp.statusCode}）',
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

  static Future<void> _putFile(String url, File file, int size) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final req = await client.putUrl(Uri.parse(url));
      // 不要设置 Content-Type：阿里云盘返回的是 OSS 预签名 URL，额外头部会使
      // 签名校验失败（实测带 application/octet-stream 会 403，缺省则 200）。
      req.contentLength = size;
      await req.addStream(file.openRead());
      final resp = await req.close().timeout(const Duration(minutes: 5));
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw AlipanException('上传失败（HTTP ${resp.statusCode}）');
      }
    } finally {
      client.close(force: true);
    }
  }

  // ---- SHA-256（PKCE 用，避免引入 crypto 依赖） ----

  /// 纯 Dart SHA-256（FIPS 180-4；仅用于 PKCE 的 code_challenge）。
  static List<int> sha256Bytes(List<int> data) {
    const k = <int>[
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
      0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
      0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
      0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
      0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
      0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
      0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
      0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
      0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];
    final h = <int>[
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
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
        w[i] = (msg[chunk + i * 4] << 24) |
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
