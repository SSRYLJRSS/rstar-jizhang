// Skill 下载入口：集中常量、URL 可空规则、复制反馈与中英文展示。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/skill_links.dart';

String _readSkillVersion(String slug) {
  for (final candidate in <String>[
    '../skills/$slug/VERSION',
    '../../skills/$slug/VERSION',
  ]) {
    final file = File(candidate);
    if (file.existsSync()) {
      return file.readAsStringSync().trim();
    }
  }
  throw StateError('Missing skills/$slug/VERSION');
}

const List<SkillDownloadLink> _emptyLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ruleAuthor,
    version: '1.1.0',
    githubUrl: null,
    skillHubUrl: null,
  ),
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: '1.4.0',
    githubUrl: null,
    skillHubUrl: null,
  ),
];

const List<SkillDownloadLink> _filledLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ruleAuthor,
    version: '1.1.0',
    githubUrl: 'https://example.test/github/rule',
    skillHubUrl: 'https://example.test/skillhub/rule',
  ),
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: '1.4.0',
    githubUrl: 'https://example.test/github/converter',
    skillHubUrl: 'https://example.test/skillhub/converter',
  ),
];

Future<void> _pumpCard(
  WidgetTester tester, {
  required Locale locale,
  required List<SkillDownloadLink> links,
  SkillLinkCopier? copyText,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildLightTheme(),
      locale: locale,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      home: Scaffold(
        body: SingleChildScrollView(
          child: SkillLinksCard(links: links, copyText: copyText),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  test('Skill URL 只接受非空绝对 HTTPS 地址，默认两个版本各留两个来源', () {
    expect(skillDownloadUrlOrNull(null), isNull);
    expect(skillDownloadUrlOrNull(''), isNull);
    expect(skillDownloadUrlOrNull('   '), isNull);
    expect(skillDownloadUrlOrNull('not-a-url'), isNull);
    expect(skillDownloadUrlOrNull('http://example.test/skill'), isNull);
    expect(skillDownloadUrlOrNull('https://'), isNull);
    expect(
      skillDownloadUrlOrNull('  https://example.test/skill  '),
      'https://example.test/skill',
    );

    expect(
      kRuleAuthorSkillGithubUrl,
      'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-rule-author-v1.0.0',
    );
    expect(kRuleAuthorSkillSkillHubUrl, isNull);
    expect(
      kLedgerConverterSkillGithubUrl,
      'https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-ledger-converter-v1.4.0',
    );
    expect(kLedgerConverterSkillSkillHubUrl, isNull);
    expect(kSkillDownloadLinks.length, 2);
    final rule = kSkillDownloadLinks[0];
    expect(rule.kind, SkillKind.ruleAuthor);
    expect(rule.version, _readSkillVersion('rstar-rule-author'));
    expect(rule.version, '1.1.0');
    expect(rule.githubUrl, kRuleAuthorSkillGithubUrl);
    expect(rule.skillHubUrl, isNull);
    expect(skillDownloadUrlOrNull(rule.githubUrl), kRuleAuthorSkillGithubUrl);

    final converter = kSkillDownloadLinks[1];
    expect(converter.kind, SkillKind.ledgerConverter);
    expect(converter.version, _readSkillVersion('rstar-ledger-converter'));
    expect(converter.githubUrl, kLedgerConverterSkillGithubUrl);
    expect(converter.skillHubUrl, isNull);
    expect(
      skillDownloadUrlOrNull(converter.githubUrl),
      kLedgerConverterSkillGithubUrl,
    );
  });

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), const RstarStringsZh()),
    (const Locale('en'), const RstarStringsEn()),
  ]) {
    testWidgets('${locale.languageCode} 空链接保留两 Skill 四个占位，均不可点', (
      tester,
    ) async {
      var copyCalls = 0;
      await _pumpCard(
        tester,
        locale: locale,
        links: _emptyLinks,
        copyText: (url) async {
          copyCalls++;
        },
      );

      expect(find.text(strings.skillRuleAuthorTitle), findsOneWidget);
      expect(find.text(strings.skillLedgerConverterTitle), findsOneWidget);
      expect(find.text('v1.1.0'), findsOneWidget);
      expect(find.text('v1.4.0'), findsOneWidget);
      expect(
        find.textContaining(strings.skillSourcePreparing('GitHub')),
        findsNWidgets(2),
      );
      expect(
        find.textContaining(strings.skillSourcePreparing('SkillHub')),
        findsNWidgets(2),
      );
      for (final key in <String>[
        'skill_link_ruleAuthor_github',
        'skill_link_ruleAuthor_skillhub',
        'skill_link_ledgerConverter_github',
        'skill_link_ledgerConverter_skillhub',
      ]) {
        final button = tester.widget<OutlinedButton>(
          find.byKey(ValueKey<String>(key)),
        );
        expect(button.onPressed, isNull, reason: key);
        await tester.tap(
          find.byKey(ValueKey<String>(key)),
          warnIfMissed: false,
        );
      }
      await tester.pump();
      expect(copyCalls, 0);
    });
  }

  testWidgets('已填 URL 的两个 Skill 四个来源分别复制正确内容并提示', (tester) async {
    const expected = <String, String>{
      'skill_link_ruleAuthor_github': 'https://example.test/github/rule',
      'skill_link_ruleAuthor_skillhub': 'https://example.test/skillhub/rule',
      'skill_link_ledgerConverter_github':
          'https://example.test/github/converter',
      'skill_link_ledgerConverter_skillhub':
          'https://example.test/skillhub/converter',
    };
    for (final (locale, strings) in <(Locale, RstarStrings)>[
      (const Locale('zh'), const RstarStringsZh()),
      (const Locale('en'), const RstarStringsEn()),
    ]) {
      final copied = <String>[];
      await _pumpCard(
        tester,
        locale: locale,
        links: _filledLinks,
        copyText: (url) async {
          copied.add(url);
        },
      );
      expect(
        find.textContaining(strings.skillSourcePreparing('GitHub')),
        findsNothing,
      );
      expect(
        find.textContaining(strings.skillSourcePreparing('SkillHub')),
        findsNothing,
      );

      for (final entry in expected.entries) {
        final finder = find.byKey(ValueKey<String>(entry.key));
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(copied.last, entry.value, reason: entry.key);
        expect(find.text(strings.skillLinkCopied), findsOneWidget);
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('默认常量：GitHub 按钮可用并复制真实 Release 链接，SkillHub 保持禁用', (tester) async {
    const strings = RstarStringsZh();
    final copied = <String>[];
    await _pumpCard(
      tester,
      locale: const Locale('zh'),
      links: kSkillDownloadLinks,
      copyText: (url) async {
        copied.add(url);
      },
    );

    expect(find.text('v1.1.0'), findsOneWidget);
    expect(find.text('v1.4.0'), findsOneWidget);
    expect(
      find.textContaining(strings.skillSourcePreparing('GitHub')),
      findsNothing,
    );
    expect(
      find.textContaining(strings.skillSourcePreparing('SkillHub')),
      findsNWidgets(2),
    );

    final githubExpected = <String, String>{
      'skill_link_ruleAuthor_github': kRuleAuthorSkillGithubUrl,
      'skill_link_ledgerConverter_github': kLedgerConverterSkillGithubUrl,
    };
    for (final entry in githubExpected.entries) {
      final finder = find.byKey(ValueKey<String>(entry.key));
      final button = tester.widget<OutlinedButton>(finder);
      expect(button.onPressed, isNotNull, reason: entry.key);
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(copied.last, entry.value, reason: entry.key);
      expect(find.text(strings.skillLinkCopied), findsOneWidget);
    }
    expect(copied.length, 2);

    for (final key in <String>[
      'skill_link_ruleAuthor_skillhub',
      'skill_link_ledgerConverter_skillhub',
    ]) {
      final button = tester.widget<OutlinedButton>(
        find.byKey(ValueKey<String>(key)),
      );
      expect(button.onPressed, isNull, reason: key);
      await tester.tap(find.byKey(ValueKey<String>(key)), warnIfMissed: false);
    }
    await tester.pump();
    expect(copied.length, 2);
  });

  testWidgets('剪贴板写入失败时显示失败提示，不假装复制成功', (tester) async {
    const strings = RstarStringsEn();
    await _pumpCard(
      tester,
      locale: const Locale('en'),
      links: _filledLinks,
      copyText: (url) async {
        throw StateError('clipboard unavailable');
      },
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('skill_link_ruleAuthor_github')),
    );
    await tester.pump();
    expect(find.text(strings.skillLinkCopyFailed), findsOneWidget);
    expect(find.text(strings.skillLinkCopied), findsNothing);
  });

  testWidgets('窄屏与 2 倍字体下中英文 Skill 卡均无布局溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final locale in const <Locale>[Locale('zh'), Locale('en')]) {
      for (final links in <List<SkillDownloadLink>>[
        _emptyLinks,
        _filledLinks,
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            locale: locale,
            theme: buildLightTheme(),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2.0)),
              child: child!,
            ),
            home: Scaffold(
              body: SingleChildScrollView(child: SkillLinksCard(links: links)),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: locale.languageCode);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    }
  });
}
