// 帮助与数据安全页（F3-03）：静态说明，不做假入口。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../design/components/responsive_body.dart';

/// 帮助页。
class HelpPage extends StatelessWidget {
  /// 创建帮助页。
  const HelpPage({super.key});

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.helpTitle)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            Text(s.helpIntro, style: theme.textTheme.titleMedium),
            SectionHeader(s.helpDataTitle),
            AppCard(
              child: Text(
                s.helpDataBody,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            SectionHeader(s.helpBackupTitle),
            AppCard(
              child: Text(
                s.helpBackupBody,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            SectionHeader(s.helpImportTitle),
            AppCard(
              child: Text(
                s.helpImportBody,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
