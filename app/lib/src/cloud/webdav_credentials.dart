// WebDAV 凭据、预设与自签证书指纹策略（备份改造 B3a）。
//
// 仅支持 HTTPS + HTTP Basic Auth（应用密码）；凭据走 `SecureSecretStore` 的
// 独立 WebDAV 槽。证书信任按 host:port 绑定 SHA-256 指纹，并核对证书自身的
// 有效期；指纹变化时阻断并给出待确认的新指纹，由调用方确认后更新槽位。
library;

import 'dart:convert';

import 'backup_remote_backend.dart'
    show kBackupRootFolderName, normalizeBackupRemotePath;
import 'secure_secret_store.dart';
import 'sha256.dart';

/// 坚果云 WebDAV 预设地址。
const String kWebDavNutstoreUrl = 'https://dav.jianguoyun.com/dav/';

/// 旧原生 WebDAV 槽 prefs 名（新槽 alias 为 `rstar_webdav_cred_v1`）。
const String kWebDavLegacySlotPrefs = 'rstar_webdav_cred';

/// WebDAV 稳定错误码（供 `format.dart` 映射文案与诊断）。
const String kWebDavErrInvalidEndpoint = 'webdav_invalid_endpoint';
const String kWebDavErrInsecureEndpoint = 'webdav_insecure_endpoint';
const String kWebDavErrInvalidCredentials = 'webdav_invalid_credentials';
const String kWebDavErrAuthFailed = 'webdav_auth_failed';
const String kWebDavErrForbidden = 'webdav_forbidden';
const String kWebDavErrNotFound = 'webdav_not_found';
const String kWebDavErrCertUntrusted = 'webdav_cert_untrusted';
const String kWebDavErrCertRotated = 'webdav_cert_rotated';
const String kWebDavErrCertExpired = 'webdav_cert_expired';
const String kWebDavErrCertNotYetValid = 'webdav_cert_not_yet_valid';
const String kWebDavErrCertInvalid = 'webdav_cert_invalid';
const String kWebDavErrCrossOriginRedirect = 'webdav_cross_origin_redirect';
const String kWebDavErrInsecureRedirect = 'webdav_insecure_redirect';
const String kWebDavErrTooManyRedirects = 'webdav_too_many_redirects';
const String kWebDavErrConnectTimeout = 'webdav_connect_timeout';
const String kWebDavErrIdleTimeout = 'webdav_idle_timeout';
const String kWebDavErrNetwork = 'webdav_network_error';
const String kWebDavErrTlsFailed = 'webdav_tls_failed';
const String kWebDavErrPropfindTooLarge = 'webdav_propfind_too_large';
const String kWebDavErrInvalidXml = 'webdav_invalid_xml';
const String kWebDavErrConflict = 'webdav_conflict';
const String kWebDavErrThrottled = 'webdav_throttled';
const String kWebDavErrRange = 'webdav_range_unsatisfied';
const String kWebDavErrVerifyFailed = 'webdav_verify_failed';
const String kWebDavErrHttp = 'webdav_http_error';
const String kWebDavErrUnsupported = 'webdav_unsupported';
const String kWebDavErrCredentialUnavailable = 'webdav_credential_unavailable';
const String kWebDavErrCredentialInvalid = 'webdav_credential_invalid';
const String kWebDavErrCredentialSaveFailed = 'webdav_credential_save_failed';
const String kWebDavErrProtocol = 'webdav_protocol_error';

/// WebDAV 全部稳定错误码（测试可遍历覆盖文案）。
const List<String> webdavErrorCodes = <String>[
  kWebDavErrInvalidEndpoint,
  kWebDavErrInsecureEndpoint,
  kWebDavErrInvalidCredentials,
  kWebDavErrAuthFailed,
  kWebDavErrForbidden,
  kWebDavErrNotFound,
  kWebDavErrCertUntrusted,
  kWebDavErrCertRotated,
  kWebDavErrCertExpired,
  kWebDavErrCertNotYetValid,
  kWebDavErrCertInvalid,
  kWebDavErrCrossOriginRedirect,
  kWebDavErrInsecureRedirect,
  kWebDavErrTooManyRedirects,
  kWebDavErrConnectTimeout,
  kWebDavErrIdleTimeout,
  kWebDavErrNetwork,
  kWebDavErrTlsFailed,
  kWebDavErrPropfindTooLarge,
  kWebDavErrInvalidXml,
  kWebDavErrConflict,
  kWebDavErrThrottled,
  kWebDavErrRange,
  kWebDavErrVerifyFailed,
  kWebDavErrHttp,
  kWebDavErrUnsupported,
  kWebDavErrCredentialUnavailable,
  kWebDavErrCredentialInvalid,
  kWebDavErrCredentialSaveFailed,
  kWebDavErrProtocol,
];

/// WebDAV 异常（message 仅用于诊断；用户文案由错误码映射）。
class WebDavException implements Exception {
  /// 创建。
  const WebDavException(
    this.code, {
    this.message = '',
    this.statusCode,
    this.certificate,
  });

  /// 稳定错误码。
  final String code;

  /// 诊断消息。
  final String message;

  /// HTTP 状态码（若有）。
  final int? statusCode;

  /// 触发证书阻断时的候选证书信息（供用户确认更新指纹）。
  final WebDavCertificateInfo? certificate;

  @override
  String toString() => message.isEmpty ? code : '$code: $message';
}

/// 一条 host:port 绑定的自签证书 SHA-256 指纹与证书有效期。
class WebDavCertificateInfo {
  /// 创建。
  const WebDavCertificateInfo({
    required this.host,
    required this.port,
    required this.sha256,
    required this.startValidityMs,
    required this.endValidityMs,
  });

  /// 证书主机（小写、不含 IPv6 方括号）。
  final String host;

  /// 证书端口。
  final int port;

  /// 小写十六进制 SHA-256 指纹。
  final String sha256;

  /// 证书生效时间（UTC 毫秒）。
  final int startValidityMs;

  /// 证书失效时间（UTC 毫秒）。
  final int endValidityMs;

  /// `host:port` 展示键。
  String get hostPort => '$host:$port';

  /// 是否与另一条记录指向同一 host:port。
  bool sameHostPort(WebDavCertificateInfo other) =>
      normalizeCertHost(host) == normalizeCertHost(other.host) &&
      port == other.port;

  /// 是否匹配同一 host:port 且同一指纹。
  bool matches(WebDavCertificateInfo other) =>
      sameHostPort(other) &&
      normalizeCertFingerprint(sha256) ==
          normalizeCertFingerprint(other.sha256);

  /// 序列化。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'host': host,
    'port': port,
    'sha256': sha256,
    'start_validity_ms': startValidityMs,
    'end_validity_ms': endValidityMs,
  };

  /// 反序列化；格式非法抛 [FormatException]。
  factory WebDavCertificateInfo.fromJson(Map<String, dynamic> json) {
    final host = normalizeCertHost((json['host'] ?? '').toString());
    final port = int.tryParse('${json['port'] ?? ''}') ?? 0;
    final fingerprint = normalizeCertFingerprint(
      (json['sha256'] ?? json['fingerprint'] ?? '').toString(),
    );
    final start = int.tryParse('${json['start_validity_ms'] ?? 0}') ?? 0;
    final end = int.tryParse('${json['end_validity_ms'] ?? 0}') ?? 0;
    validateCertFingerprint(fingerprint);
    if (host.isEmpty || port <= 0 || port > 65535) {
      throw const FormatException('证书 host/port 非法');
    }
    if (start <= 0 || end <= 0 || end < start) {
      throw const FormatException('证书有效期非法');
    }
    return WebDavCertificateInfo(
      host: host,
      port: port,
      sha256: fingerprint,
      startValidityMs: start,
      endValidityMs: end,
    );
  }
}

/// 规范化证书主机（小写、去掉 IPv6 方括号）。
String normalizeCertHost(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']') && value.length > 2) {
    value = value.substring(1, value.length - 1);
  }
  return value;
}

/// 规范化指纹文本（允许空格/冒号分隔，统一小写十六进制）。
String normalizeCertFingerprint(String value) =>
    value.replaceAll(RegExp(r'[\s:]+'), '').trim().toLowerCase();

/// 校验 SHA-256 指纹格式；非法抛 [WebDavException]。
void validateCertFingerprint(String fingerprint) {
  final normalized = normalizeCertFingerprint(fingerprint);
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(normalized)) {
    throw const WebDavException(
      kWebDavErrCertInvalid,
      message: '证书 SHA-256 指纹必须是 64 位十六进制',
    );
  }
}

/// 自签证书指纹校验策略（纯逻辑，便于单测有效期与轮换）。
class WebDavCertificatePolicy {
  /// 创建；[clock] 仅测试注入当前时间。
  const WebDavCertificatePolicy({this.clock});

  /// 测试注入的时钟（空 = 系统时间）。
  final DateTime Function()? clock;

  /// 用证书 DER 计算候选指纹（共享纯 Dart SHA-256）。
  WebDavCertificateInfo inspect({
    required String host,
    required int port,
    required List<int> der,
    required DateTime startValidity,
    required DateTime endValidity,
  }) {
    final fingerprint = sha256HexOf(der);
    return WebDavCertificateInfo(
      host: normalizeCertHost(host),
      port: port,
      sha256: fingerprint,
      startValidityMs: startValidity.toUtc().millisecondsSinceEpoch,
      endValidityMs: endValidity.toUtc().millisecondsSinceEpoch,
    );
  }

  /// 校验当前证书是否被 [trusted] 中同 host:port 的指纹信任且处于有效期。
  ///
  /// 失败抛带候选指纹的 [WebDavException]：未信任、已轮换、未生效或已过期。
  WebDavCertificateInfo verify({
    required WebDavCertificateInfo certificate,
    required Iterable<WebDavCertificateInfo> trusted,
    DateTime? now,
  }) {
    final current = (now ?? (clock ?? DateTime.now)()).toUtc();
    final start = DateTime.fromMillisecondsSinceEpoch(
      certificate.startValidityMs,
      isUtc: true,
    );
    final end = DateTime.fromMillisecondsSinceEpoch(
      certificate.endValidityMs,
      isUtc: true,
    );
    if (end.isBefore(start) || current.isBefore(start)) {
      throw WebDavException(
        kWebDavErrCertNotYetValid,
        message: '证书尚未生效',
        certificate: certificate,
      );
    }
    if (current.isAfter(end)) {
      throw WebDavException(
        kWebDavErrCertExpired,
        message: '证书已过期',
        certificate: certificate,
      );
    }
    final forHost = trusted
        .where(
          (pin) =>
              normalizeCertHost(pin.host) ==
                  normalizeCertHost(certificate.host) &&
              pin.port == certificate.port,
        )
        .toList(growable: false);
    if (forHost.isEmpty) {
      throw WebDavException(
        kWebDavErrCertUntrusted,
        message: '未信任的自签证书',
        certificate: certificate,
      );
    }
    if (!forHost.any((pin) => pin.matches(certificate))) {
      throw WebDavException(
        kWebDavErrCertRotated,
        message: '服务器证书指纹已变化',
        certificate: certificate,
      );
    }
    return certificate;
  }
}

/// WebDAV 预设（坚果云快捷入口 + 自定义）。
class WebDavPreset {
  const WebDavPreset({
    required this.id,
    required this.url,
    required this.isBuiltIn,
  });

  /// 坚果云。
  static const WebDavPreset nutstore = WebDavPreset(
    id: 'nutstore',
    url: kWebDavNutstoreUrl,
    isBuiltIn: true,
  );

  /// 自定义 WebDAV。
  static const WebDavPreset custom = WebDavPreset(
    id: 'custom',
    url: '',
    isBuiltIn: false,
  );

  /// 全部预设（顺序固定）。
  static const List<WebDavPreset> all = <WebDavPreset>[nutstore, custom];

  /// 稳定标识。
  final String id;

  /// 预设地址（自定义为空）。
  final String url;

  /// 是否内置预设。
  final bool isBuiltIn;
}

/// 规范并校验 WebDAV 服务地址（强制 HTTPS）。
String normalizeWebDavServerUrl(String input) {
  final raw = input.trim();
  if (raw.isEmpty) {
    throw const WebDavException(
      kWebDavErrInvalidEndpoint,
      message: 'WebDAV 地址不能为空',
    );
  }
  final Uri uri;
  try {
    uri = Uri.parse(raw);
  } on FormatException {
    throw const WebDavException(
      kWebDavErrInvalidEndpoint,
      message: 'WebDAV 地址格式非法',
    );
  }
  if (uri.scheme.isEmpty) {
    throw const WebDavException(
      kWebDavErrInvalidEndpoint,
      message: 'WebDAV 地址缺少协议',
    );
  }
  if (uri.scheme.toLowerCase() != 'https') {
    throw const WebDavException(
      kWebDavErrInsecureEndpoint,
      message: 'WebDAV 仅支持 HTTPS',
    );
  }
  if (uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.pathSegments.any((part) => part == '.' || part == '..')) {
    throw const WebDavException(
      kWebDavErrInvalidEndpoint,
      message: 'WebDAV 地址不能包含凭据、查询参数或片段',
    );
  }
  final path = uri.path.endsWith('/') ? uri.path : '${uri.path}/';
  final normalized = uri.replace(path: path.isEmpty ? '/' : path);
  final text = normalized.toString();
  return text.endsWith('/') ? text : '$text/';
}

/// WebDAV 连接凭据（Basic Auth 应用密码）。
class WebDavCredentials {
  /// 创建。
  const WebDavCredentials({
    required this.serverUrl,
    required this.username,
    required this.appPassword,
    this.rootFolder = kBackupRootFolderName,
    this.presetId = '',
    this.certificates = const <WebDavCertificateInfo>[],
  });

  /// 服务地址（HTTPS）。
  final String serverUrl;

  /// 用户名（应用账号，不含冒号）。
  final String username;

  /// 应用密码。
  final String appPassword;

  /// 应用在服务端使用的根目录名。
  final String rootFolder;

  /// 预设标识（`nutstore` / `custom` / 空）。
  final String presetId;

  /// 已确认的自签证书指纹。
  final List<WebDavCertificateInfo> certificates;

  /// 是否命中坚果云预设。
  bool get isNutstorePreset =>
      normalizeWebDavServerUrl(serverUrl) == kWebDavNutstoreUrl;

  /// 规范后的地址。
  String get normalizedServerUrl => normalizeWebDavServerUrl(serverUrl);

  /// 解析后的基础 URL。
  Uri get baseUri => Uri.parse(normalizedServerUrl);

  /// 规范后的应用根目录（非空相对路径）。
  String get normalizedRootFolder {
    final root = normalizeBackupRemotePath(rootFolder);
    return root.isEmpty ? kBackupRootFolderName : root;
  }

  /// 校验连接字段；非法抛 [WebDavException]。
  void validate() {
    normalizeWebDavServerUrl(serverUrl);
    try {
      normalizedRootFolder;
    } on FormatException catch (e) {
      throw WebDavException(kWebDavErrInvalidEndpoint, message: e.message);
    }
    final user = username.trim();
    if (user.isEmpty || user.contains(':') || _hasControl(user)) {
      throw const WebDavException(
        kWebDavErrInvalidCredentials,
        message: 'WebDAV 用户名不能为空或包含冒号/控制字符',
      );
    }
    if (appPassword.isEmpty || _hasControl(appPassword)) {
      throw const WebDavException(
        kWebDavErrInvalidCredentials,
        message: 'WebDAV 应用密码不能为空或包含控制字符',
      );
    }
    for (final cert in certificates) {
      validateCertFingerprint(cert.sha256);
      if (cert.host.isEmpty || cert.port <= 0 || cert.port > 65535) {
        throw const WebDavException(
          kWebDavErrCertInvalid,
          message: '证书指纹绑定的 host/port 非法',
        );
      }
    }
  }

  /// 返回更新了同 host:port 指纹的副本（轮换确认入口）。
  WebDavCredentials withCertificatePin(WebDavCertificateInfo next) {
    validateCertFingerprint(next.sha256);
    final pins =
        certificates
            .where((pin) => !pin.sameHostPort(next))
            .toList(growable: true)
          ..add(next);
    return copyWith(
      certificates: List<WebDavCertificateInfo>.unmodifiable(pins),
    );
  }

  /// 复制并替换字段。
  WebDavCredentials copyWith({
    String? serverUrl,
    String? username,
    String? appPassword,
    String? rootFolder,
    String? presetId,
    List<WebDavCertificateInfo>? certificates,
  }) => WebDavCredentials(
    serverUrl: serverUrl ?? this.serverUrl,
    username: username ?? this.username,
    appPassword: appPassword ?? this.appPassword,
    rootFolder: rootFolder ?? this.rootFolder,
    presetId: presetId ?? this.presetId,
    certificates: certificates ?? this.certificates,
  );

  /// 序列化到独立 Keystore 槽。
  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': 1,
    'server_url': normalizedServerUrl,
    'username': username,
    'app_password': appPassword,
    'root_folder': normalizedRootFolder,
    'preset': presetId.isEmpty
        ? (isNutstorePreset ? WebDavPreset.nutstore.id : WebDavPreset.custom.id)
        : presetId,
    'certificates': <Map<String, dynamic>>[
      for (final pin in certificates) pin.toJson(),
    ],
  };

  /// 从槽位 JSON 解析；兼容旧键名（`url`/`user`/`password` 等）。
  factory WebDavCredentials.fromJsonText(String text) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw const WebDavException(
        kWebDavErrCredentialInvalid,
        message: 'WebDAV 凭据格式非法',
      );
    }
    if (decoded is! Map) {
      throw const WebDavException(
        kWebDavErrCredentialInvalid,
        message: 'WebDAV 凭据不是对象',
      );
    }
    final json = Map<String, dynamic>.from(decoded);
    final rawUrl = _firstString(json, const <String>[
      'server_url',
      'serverUrl',
      'url',
    ]);
    final rawUser = _firstString(json, const <String>['username', 'user']);
    final rawPassword = _firstString(json, const <String>[
      'app_password',
      'appPassword',
      'password',
    ]);
    final rawRoot = _firstString(json, const <String>[
      'root_folder',
      'rootFolder',
      'root',
    ]);
    final preset = _firstString(json, const <String>['preset', 'presetId']);
    final certs = <WebDavCertificateInfo>[];
    for (final key in const <String>['certificates', 'certificate_pins']) {
      final raw = json[key];
      if (raw == null) continue;
      if (raw is! List) {
        throw const WebDavException(
          kWebDavErrCredentialInvalid,
          message: 'WebDAV 证书指纹列表格式非法',
        );
      }
      for (final item in raw) {
        if (item is! Map) {
          throw const WebDavException(
            kWebDavErrCredentialInvalid,
            message: 'WebDAV 证书指纹条目格式非法',
          );
        }
        try {
          certs.add(
            WebDavCertificateInfo.fromJson(Map<String, dynamic>.from(item)),
          );
        } on FormatException catch (e) {
          throw WebDavException(
            kWebDavErrCredentialInvalid,
            message: e.message,
          );
        } on WebDavException catch (e) {
          throw WebDavException(
            kWebDavErrCredentialInvalid,
            message: e.message,
          );
        }
      }
    }
    final String normalizedUrl;
    try {
      normalizedUrl = normalizeWebDavServerUrl(rawUrl);
    } on WebDavException catch (e) {
      throw WebDavException(kWebDavErrCredentialInvalid, message: e.message);
    }
    final credentials = WebDavCredentials(
      serverUrl: normalizedUrl,
      username: rawUser,
      appPassword: rawPassword,
      rootFolder: rawRoot.isEmpty ? kBackupRootFolderName : rawRoot,
      presetId: preset.isEmpty
          ? (normalizeWebDavServerUrlOrEmpty(rawUrl) == kWebDavNutstoreUrl
                ? WebDavPreset.nutstore.id
                : WebDavPreset.custom.id)
          : preset,
      certificates: List<WebDavCertificateInfo>.unmodifiable(certs),
    );
    try {
      credentials.validate();
    } on WebDavException catch (e) {
      throw WebDavException(kWebDavErrCredentialInvalid, message: e.message);
    }
    return credentials;
  }

  static String _firstString(Map<String, dynamic> json, List<String> keys) {
    for (final key in keys) {
      final value = json[key];
      if (value is String && value.isNotEmpty) return value;
    }
    return '';
  }
}

String normalizeWebDavServerUrlOrEmpty(String value) {
  if (value.trim().isEmpty) return '';
  try {
    return normalizeWebDavServerUrl(value);
  } on WebDavException {
    return '';
  }
}

bool _hasControl(String value) =>
    value.runes.any((rune) => rune < 0x20 || rune == 0x7f);

/// WebDAV 凭据存储：固定 `webdav_cred` 独立槽，不清其它槽位。
class WebDavCredentialStore {
  /// 创建；[store] 仅测试注入，生产走 [SecureSecrets.store]。
  const WebDavCredentialStore({
    this.store,
    this.slot = SecureSecretSlots.webdavCred,
  });

  /// 测试注入的槽位实现（空 = [SecureSecrets.store]）。
  final SecureSecretStore? store;

  /// 槽位名（原生映射 `rstar_webdav_cred` / `rstar_webdav_cred_v1`）。
  final String slot;

  SecureSecretStore get _secrets => store ?? SecureSecrets.store;

  /// 读取凭据；未设置返回 null；槽位不可用/损坏抛稳定错误码，不删密文。
  Future<WebDavCredentials?> load() async {
    final SecureSecretStatus status;
    try {
      status = await _secrets.status(slot);
    } catch (_) {
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: 'WebDAV 凭据槽暂时不可用',
      );
    }
    if (!status.usable) {
      if (status.error == kSecureSecretInvalid) {
        throw const WebDavException(
          kWebDavErrCredentialInvalid,
          message: 'WebDAV 凭据密文无法解密',
        );
      }
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: 'WebDAV 凭据槽暂时不可用',
      );
    }
    if (!status.has) return null;
    final String? raw;
    try {
      raw = await _secrets.get(slot);
    } catch (_) {
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: '读取 WebDAV 凭据失败',
      );
    }
    if (raw == null || raw.trim().isEmpty) return null;
    return WebDavCredentials.fromJsonText(raw);
  }

  /// 保存凭据到独立槽；写后读回比对，失败不清槽。
  Future<bool> save(WebDavCredentials credentials) async {
    credentials.validate();
    final encoded = jsonEncode(credentials.toJson());
    try {
      final ok = await _secrets.set(slot, encoded);
      if (!ok) return false;
      final readBack = await _secrets.get(slot);
      return readBack == encoded;
    } catch (_) {
      return false;
    }
  }

  /// 仅清除 WebDAV 槽位。
  Future<bool> clear() async {
    try {
      return await _secrets.clear(slot);
    } catch (_) {
      return false;
    }
  }

  /// 用户确认更新/首次信任证书指纹：只替换该 host:port 的条目并保存。
  Future<WebDavCredentials> confirmCertificate(
    WebDavCertificateInfo candidate,
  ) async {
    validateCertFingerprint(candidate.sha256);
    final current = await load();
    if (current == null) {
      throw const WebDavException(
        kWebDavErrCredentialUnavailable,
        message: '未保存 WebDAV 凭据，无法更新证书指纹',
      );
    }
    final next = current.withCertificatePin(candidate);
    if (!await save(next)) {
      throw const WebDavException(
        kWebDavErrCredentialSaveFailed,
        message: '保存证书指纹失败',
      );
    }
    return next;
  }
}
