// Skill 入口的链接常量与卡片。链接只复制，不在 App 内直接打开或发起网络请求。
library;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'design/components/app_card.dart';
import 'design/components/grouped_list_tile.dart';
import 'design/tokens.dart';
import 'l10n.dart';

/// 一个 Skill 的版本与 GitHub 仓库链接。
@immutable
class SkillDownloadLink {
  /// 创建 Skill 入口描述；[githubUrl] 为 null 时保留入口但禁用复制按钮。
  const SkillDownloadLink({required this.version, required this.githubUrl});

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
const String kRuleAuthorSkillVersion = '2.1.0';

/// 账单转换 Skill 展示版本；须与 skills/rstar-ledger-converter/VERSION 保持一致。
const String kLedgerConverterSkillVersion = '3.0.1';

/// 自动记账规则 Skill 的单一 GitHub 仓库入口。
const List<SkillDownloadLink> kRuleAuthorSkillLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    version: kRuleAuthorSkillVersion,
    githubUrl: kRuleAuthorSkillGithubUrl,
  ),
];

/// 账单转换 Skill 的单一 GitHub 仓库入口。
const List<SkillDownloadLink> kLedgerConverterSkillLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    version: kLedgerConverterSkillVersion,
    githubUrl: kLedgerConverterSkillGithubUrl,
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

/// 导入导出页的账单转换 Skill 卡片。
///
/// 只保留 GitHub 仓库链接复制按钮；链接未配置时按钮禁用并显示「链接准备中」，
/// 不会复制假链接。复制成功后在当前页面显示轻提示。
class SkillLinksCard extends StatelessWidget {
  /// 创建 Skill 链接卡片。
  const SkillLinksCard({
    super.key,
    this.links = kLedgerConverterSkillLinks,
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

  Widget _sourceButton({
    required BuildContext context,
    required RstarStrings strings,
    required String source,
    required String keySuffix,
    required String? rawUrl,
  }) {
    final url = skillDownloadUrlOrNull(rawUrl);
    return _SkillCopyButton(
      buttonKey: ValueKey<String>('skill_link_ledgerConverter_$keySuffix'),
      label: strings.skillCopyLink,
      tooltip: strings.skillCopySource(source),
      onPressed: url == null ? null : () => _copy(context, strings, url),
    );
  }

  @override
  Widget build(BuildContext context) {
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
                final subtitle = githubUrl == null
                    ? 'v${link.version} · '
                          '${strings.skillSourcePreparing('GitHub')}'
                    : 'v${link.version} · GitHub';
                return GroupedListTile(
                  key: const ValueKey<String>('skill_entry_ledgerConverter'),
                  icon: Icons.swap_horiz_outlined,
                  title: strings.skillLedgerConverterTitle,
                  subtitle: subtitle,
                  subtitleMaxLines: 1,
                  trailingMaxWidthFactor: 0.6,
                  trailing: _sourceButton(
                    context: context,
                    strings: strings,
                    source: 'GitHub',
                    keySuffix: 'github',
                    rawUrl: githubUrl,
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
    return links.isEmpty ? null : links.first;
  }

  @override
  Widget build(BuildContext context) {
    final strings = stringsOf(context);
    final link = _link;
    final url = skillDownloadUrlOrNull(link?.githubUrl);
    final version = link?.version;
    final subtitle = version == null
        ? (url == null ? strings.skillSourcePreparing('GitHub') : 'GitHub')
        : (url == null
              ? 'v$version · ${strings.skillSourcePreparing('GitHub')}'
              : 'v$version · GitHub');
    return GroupedListTile(
      icon: Icons.rule_outlined,
      title: strings.autoRuleSkillTitle,
      subtitle: subtitle,
      subtitleMaxLines: 1,
      trailingMaxWidthFactor: 0.6,
      trailing: _SkillCopyButton(
        buttonKey: const ValueKey<String>('auto_rule_skill_copy'),
        label: strings.skillCopyLink,
        tooltip: strings.autoRuleSkillCopyGithub,
        onPressed: url == null ? null : () => _copy(context, strings, url),
      ),
    );
  }
}

/// 紧凑胶囊复制按钮：用于单行 Skill 卡右侧，保留 ≥48dp 触控高度。
class _SkillCopyButton extends StatelessWidget {
  const _SkillCopyButton({
    required this.buttonKey,
    required this.label,
    required this.tooltip,
    required this.onPressed,
  });

  final Key buttonKey;
  final String label;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: OutlinedButton(
        key: buttonKey,
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, Tokens.touchTarget),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
          shape: const StadiumBorder(),
          textStyle: const TextStyle(
            fontSize: Tokens.fontLabel,
            fontWeight: FontWeight.w600,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.copy_outlined, size: Tokens.iconSm),
            const SizedBox(width: Tokens.s4),
            Flexible(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
      ),
    );
  }
}
