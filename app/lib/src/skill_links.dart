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

/// 一个 Skill 的版本与 GitHub 仓库链接。
@immutable
class SkillDownloadLink {
  /// 创建 Skill 入口描述；[githubUrl] 为 null 时保留入口但禁用复制按钮。
  const SkillDownloadLink({
    required this.kind,
    required this.version,
    required this.githubUrl,
  });

  /// Skill 类型。
  final SkillKind kind;

  /// 展示给用户的 SemVer 版本。
  final String version;

  /// GitHub 仓库地址；未配置时为 null。
  final String? githubUrl;
}

/// 规则作者 Skill 的独立 GitHub 仓库链接。
const String kRuleAuthorSkillGithubUrl =
    'https://github.com/SSRYLJRSS/rstar-rule-author';

/// 账单转换 Skill 的独立 GitHub 仓库链接。
const String kLedgerConverterSkillGithubUrl =
    'https://github.com/SSRYLJRSS/rstar-ledger-converter';

/// 规则作者 Skill 展示版本；须与 skills/rstar-rule-author/VERSION 保持一致。
const String kRuleAuthorSkillVersion = '1.1.0';

/// 账单转换 Skill 展示版本；须与 skills/rstar-ledger-converter/VERSION 保持一致。
const String kLedgerConverterSkillVersion = '1.5.0';

/// 自动记账规则 Skill 的单一 GitHub 仓库入口。
const List<SkillDownloadLink> kRuleAuthorSkillLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ruleAuthor,
    version: kRuleAuthorSkillVersion,
    githubUrl: kRuleAuthorSkillGithubUrl,
  ),
];

/// 账单转换 Skill 的单一 GitHub 仓库入口。
const List<SkillDownloadLink> kLedgerConverterSkillLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: kLedgerConverterSkillVersion,
    githubUrl: kLedgerConverterSkillGithubUrl,
  ),
];

/// 导入导出页展示的两个 Skill 入口；与拆分后的单 Skill 常量共享同一版本与链接来源。
const List<SkillDownloadLink> kSkillDownloadLinks = <SkillDownloadLink>[
  ...kRuleAuthorSkillLinks,
  ...kLedgerConverterSkillLinks,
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
/// 每个 Skill 只保留 GitHub 仓库链接复制按钮；链接未配置时按钮禁用并显示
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
                        ],
                      ),
                      if (githubUrl == null) ...<Widget>[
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
                                strings.skillSourcePreparing('GitHub'),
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

/// 自动记账规则 Skill 的卡片内容，供宿主页面放入 [AppCard] 使用。
///
/// 只展示并复制规则作者 Skill 的 GitHub 仓库链接；不提供其它来源或占位入口。
class RuleAuthorSkillCard extends StatelessWidget {
  /// 创建规则作者 Skill 卡片内容。
  const RuleAuthorSkillCard({
    super.key,
    this.links = kRuleAuthorSkillLinks,
    this.copyText,
  });

  /// 规则作者 Skill 入口；默认使用单一 GitHub 仓库常量。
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
      _showSnackBar(context, strings.autoRuleSkillCopied);
    } catch (_) {
      if (!context.mounted) return;
      _showSnackBar(context, strings.autoRuleSkillCopyFailed);
    }
  }

  void _showSnackBar(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  SkillDownloadLink? get _link {
    for (final item in links) {
      if (item.kind == SkillKind.ruleAuthor) return item;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final strings = stringsOf(context);
    final link = _link;
    final url = skillDownloadUrlOrNull(link?.githubUrl);
    final version = link?.version;
    return Padding(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.rule_outlined,
                size: Tokens.iconLg,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: Tokens.s8,
                      runSpacing: Tokens.s4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          strings.autoRuleSkillTitle,
                          style: theme.textTheme.titleMedium,
                        ),
                        if (version != null)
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
                              strings.autoRuleSkillVersion(version),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      strings.autoRuleSkillDescription,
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
          OutlinedButton(
            key: const ValueKey<String>('auto_rule_skill_copy'),
            onPressed: url == null ? null : () => _copy(context, strings, url),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, Tokens.touchTarget),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Icon(Icons.copy_outlined, size: Tokens.iconSm),
                const SizedBox(width: Tokens.s8),
                Flexible(child: Text(strings.autoRuleSkillCopyGithub)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
