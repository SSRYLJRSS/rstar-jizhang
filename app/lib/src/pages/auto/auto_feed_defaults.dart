// 官方规则源默认常量、白名单镜像链与官方订阅身份判定（ADR-0099 / Item 77-A）。
//
// 本文件只放编译期常量与纯函数，不触碰 IO/网络；官方拉取顺序与已知来源 URL
// 必须与 rules-feed 生成物、脚本门禁及后续 Rust 常量逐项一致。
library;

/// 官方规则包 id。
const String kOfficialPackId = 'rstar.official';

/// 官方规则包默认显示名（写入首次导入的订阅 displayName）。
const String kOfficialPackDisplayName = 'Rstar 官方规则';

/// 官方规则包 canonical URL（第 3 条 GitHub raw；订阅 sourceUrl 首写目标）。
const String officialUrl =
    'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json';

/// 官方规则白名单拉取链（顺序写死：jsDelivr → jsdmirror → raw canonical → gh-proxy）。
const List<String> kOfficialFeedUrls = <String>[
  'https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json',
  'https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json',
  'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json',
  'https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json',
];

/// 已知官方来源 URL（规范化后 4 条白名单集合，用于官方身份识别/迁移）。
const List<String> kKnownOfficialSourceUrls = <String>[
  'https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json',
  'https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json',
  'https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json',
  'https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json',
];

/// 规则联网同意说明版本；说明内容/URL/镜像链/范围变化时递增。
const int kRulesFeedConsentVersion = 1;

/// 规则订阅抓取固定 User-Agent（不含版本、平台、设备/安装 ID、账户）。
const String kRulesFeedUserAgent = 'Rstar-Android (SSRYLJRSS/rstar-jizhang)';

/// 规则订阅抓取显式 Accept 头。
const String kRulesFeedAccept = 'application/json';

/// 归一化官方 URL：trim、scheme/host 小写、去默认 443 端口，保留精确 path/query/fragment。
///
/// 非法、非 https 或含 userinfo（`@`）返回 null；不猜别名、不改写重定向后的 URL。
String? normalizeOfficialUrl(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 2048) return null;
  final schemeEnd = trimmed.indexOf('://');
  if (schemeEnd <= 0) return null;
  final rest = trimmed.substring(schemeEnd + 3);
  final authorityEnd = rest.indexOf(RegExp(r'[/?#]'));
  final authority = authorityEnd < 0 ? rest : rest.substring(0, authorityEnd);
  if (authority.isEmpty || authority.contains('@')) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty) return null;
  if (uri.userInfo.isNotEmpty) return null;
  final host = uri.host.toLowerCase();
  final port = uri.hasPort && uri.port != 443 ? ':${uri.port}' : '';
  final path = uri.path;
  final query = uri.hasQuery ? '?${uri.query}' : '';
  final fragment = uri.hasFragment ? '#${uri.fragment}' : '';
  return 'https://$host$port$path$query$fragment';
}

final Set<String> _normalizedKnownOfficialSourceUrls = kKnownOfficialSourceUrls
    .map((String u) => normalizeOfficialUrl(u) ?? u)
    .toSet();

/// 规范化后的 URL 是否在已知官方来源白名单内（4 条任一）。
bool isKnownOfficialSourceUrl(String? raw) {
  final normalized = normalizeOfficialUrl(raw);
  return normalized != null &&
      _normalizedKnownOfficialSourceUrls.contains(normalized);
}

/// 官方订阅统一身份：包 id 固定 + sourceUrl 规范化后在白名单 4 条内。
bool isOfficialSubscription(String? packId, String? sourceUrl) =>
    packId == kOfficialPackId && isKnownOfficialSourceUrl(sourceUrl);
