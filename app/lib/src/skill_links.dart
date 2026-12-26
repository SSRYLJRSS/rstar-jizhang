// Skill 入口的链接常量与卡片。链接只复制，不在 App 内直接打开或发起网络请求。
library;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'design/components/app_card.dart';
import 'design/tokens.dart';
import 'l10n.dart';

/// Skill 类型；用于选择本地化标题、说明和稳定的测试键。
enum SkillKind {
  /// 自动记账规则编写 Skill。
  ruleAuthor,

  /// 旧账单与带图片账单包转换 Skill。
  ledgerConverter,
}

/// 一个 Skill 的版本与两个下载来源。
@immutable
class SkillDownloadLink {
  /// 创建 Skill 入口描述；任一来源为 null 时保留入口但禁用对应按钮。
  const SkillDownloadLink({
    required this.kind,
    required this.version,
    required this.githubUrl,
    required this.skillHubUrl,
  });

  /// Skill 类型。
  final SkillKind kind;

  /// 展示给用户的 SemVer 版本。
  final String version;

  /// GitHub 页面或发布资产地址；未准备好时为 null。
  final String? githubUrl;

  /// SkillHub 页面地址；未回链时为 null。
  final String? skillHubUrl;
}

/// GitHub 规则 Skill Release 页面链接（含说明、校验值、快速上手链接与 ZIP / SHA256SUMS 资产）。
const String kRuleAuthorSkillGithubUrl =
    'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-rule-author-v1.0.0';

/// GitHub 转换 Skill Release 页面链接（含说明、校验值、快速上手链接与 ZIP / SHA256SUMS 资产）。
const String kLedgerConverterSkillGithubUrl =
    'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-ledger-converter-v1.4.0';

/// SkillHub 回链核验前保持空值，避免暴露猜测的页面。
const String? kRuleAuthorSkillSkillHubUrl = null;

/// SkillHub 回链核验前保持空值，避免暴露猜测的页面。
const String? kLedgerConverterSkillSkillHubUrl = null;

/// 导入导出页展示的两个 Skill 入口（版本须与 skills/*/VERSION 保持一致）。
const List<SkillDownloadLink> kSkillDownloadLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ruleAuthor,
    version: '1.1.0',
    githubUrl: kRuleAuthorSkillGithubUrl,
    skillHubUrl: kRuleAuthorSkillSkillHubUrl,
  ),
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: '1.4.0',
    githubUrl: kLedgerConverterSkillGithubUrl,
    skillHubUrl: kLedgerConverterSkillSkillHubUrl,
  ),
];

/// 只有非空且为绝对 HTTPS 地址时才视为可复制链接。
String? skillDownloadUrlOrNull(String? raw) {
  final value = raw?.trim();
  if (value == null || value.isEmpty) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.isAbsolute ||
      uri.scheme != 'https' ||
      uri.host.isEmpty) {
    return null;
  }
  return value;
}

/// 复制链接的依赖注入点；生产默认写入系统剪贴板。
typedef SkillLinkCopier = Future<void> Function(String url);

/// 导入导出页的「Skill 下载 / 使用」卡片。
///
/// 每个 Skill 保留 GitHub 与 SkillHub 两个按钮；链接未配置时按钮禁用并显示
/// 「链接准备中」，不会复制假链接。复制成功后在当前页面显示轻提示。
class SkillLinksCard extends StatelessWidget {
  /// 创建 Skill 链接卡片。
  const SkillLinksCard({
    super.key,
    this.links = kSkillDownloadLinks,
    this.copyText,
  });

  /// 要展示的 Skill 入口；测试可替换成已填或全部空置的链接。
  final List<SkillDownloadLink> links;

  /// 可选的剪贴板写入实现；null 时使用系统剪贴板。
  final SkillLinkCopier? copyText;

  Future<void> _copy(
    BuildContext context,
    RstarStrings strings,
    String url,
  ) async {
    try {
      final copier = copyText;
      if (copier != null) {
        await copier(url);
      } else {
        await Clipboard.setData(ClipboardData(text: url));
      }
      if (!context.mounted) return;
      _showSnackBar(context, strings.skillLinkCopied);
    } catch (_) {
      if (!context.mounted) return;
      _showSnackBar(context, strings.skillLinkCopyFailed);
    }
  }

  void _showSnackBar(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _title(RstarStrings strings, SkillKind kind) => switch (kind) {
    SkillKind.ruleAuthor => strings.skillRuleAuthorTitle,
    SkillKind.ledgerConverter => strings.skillLedgerConverterTitle,
  };

  String _hint(RstarStrings strings, SkillKind kind) => switch (kind) {
    SkillKind.ruleAuthor => strings.skillRuleAuthorHint,
    SkillKind.ledgerConverter => strings.skillLedgerConverterHint,
  };

  IconData _icon(SkillKind kind) => switch (kind) {
    SkillKind.ruleAuthor => Icons.rule_outlined,
    SkillKind.ledgerConverter => Icons.swap_horiz_outlined,
  };

  Widget _sourceButton({
    required BuildContext context,
    required RstarStrings strings,
    required SkillDownloadLink link,
    required String source,
    required String keySuffix,
    required String? rawUrl,
  }) {
    final url = skillDownloadUrlOrNull(rawUrl);
    return Tooltip(
      message: strings.skillCopySource(source),
      child: OutlinedButton.icon(
        key: ValueKey<String>('skill_link_${link.kind.name}_$keySuffix'),
        onPressed: url == null ? null : () => _copy(context, strings, url),
        icon: const Icon(Icons.copy_outlined, size: Tokens.iconSm),
        label: Text(source),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, Tokens.touchTarget),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final strings = stringsOf(context);
    return AppCard(
      key: const ValueKey<String>('skill_links_card'),
      padding: EdgeInsets.zero,
      child: Column(
        children: <Widget>[
          for (var i = 0; i < links.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: Tokens.borderWidth,
                thickness: Tokens.borderWidth,
                indent: Tokens.s16,
                endIndent: Tokens.s16,
                color: Tokens.hairlineOf(context),
              ),
            Builder(
              builder: (BuildContext context) {
                final link = links[i];
                final githubUrl = skillDownloadUrlOrNull(link.githubUrl);
                final skillHubUrl = skillDownloadUrlOrNull(link.skillHubUrl);
                final preparing = <String>[
                  if (githubUrl == null) strings.skillSourcePreparing('GitHub'),
                  if (skillHubUrl == null)
                    strings.skillSourcePreparing('SkillHub'),
                ];
                return Padding(
                  key: ValueKey<String>('skill_entry_${link.kind.name}'),
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Icon(
                            _icon(link.kind),
                            size: Tokens.iconLg,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: Tokens.s12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Expanded(
                                      child: Text(
                                        _title(strings, link.kind),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleMedium,
                                      ),
                                    ),
                                    const SizedBox(width: Tokens.s8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: Tokens.s8,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: scheme.surfaceContainerHighest,
                                        borderRadius: Tokens.br8,
                                      ),
                                      child: Text(
                                        'v${link.version}',
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: Tokens.s4),
                                Text(
                                  _hint(strings, link.kind),
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Tokens.s12),
                      Wrap(
                        spacing: Tokens.s8,
                        runSpacing: Tokens.s8,
                        children: <Widget>[
                          _sourceButton(
                            context: context,
                            strings: strings,
                            link: link,
                            source: 'GitHub',
                            keySuffix: 'github',
                            rawUrl: githubUrl,
                          ),
                          _sourceButton(
                            context: context,
                            strings: strings,
                            link: link,
                            source: 'SkillHub',
                            keySuffix: 'skillhub',
                            rawUrl: skillHubUrl,
                          ),
                        ],
                      ),
                      if (preparing.isNotEmpty) ...<Widget>[
                        const SizedBox(height: Tokens.s8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(
                              Icons.schedule_outlined,
                              size: Tokens.iconSm,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: Tokens.s4),
                            Expanded(
                              child: Text(
                                preparing.join(' · '),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}
