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
  ),
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: '1.5.0',
    githubUrl: null,
  ),
];

const List<SkillDownloadLink> _filledLinks = <SkillDownloadLink>[
  SkillDownloadLink(
    kind: SkillKind.ruleAuthor,
    version: '1.1.0',
    githubUrl: 'https://example.test/github/rule',
  ),
  SkillDownloadLink(
    kind: SkillKind.ledgerConverter,
    version: '1.5.0',
    githubUrl: 'https://example.test/github/converter',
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
  test('Skill URL 只接受非空绝对 HTTPS 地址，默认两个 Skill 各留一个独立 GitHub 仓库链接', () {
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
      'https://github.com/SSRYLJRSS/rstar-rule-author',
    );
    expect(
      kLedgerConverterSkillGithubUrl,
      'https://github.com/SSRYLJRSS/rstar-ledger-converter',
    );
    expect(kSkillDownloadLinks.length, 2);
    final rule = kSkillDownloadLinks[0];
    expect(rule.kind, SkillKind.ruleAuthor);
    expect(rule.version, _readSkillVersion('rstar-rule-author'));
    expect(rule.version, '1.1.0');
    expect(rule.githubUrl, kRuleAuthorSkillGithubUrl);
    expect(skillDownloadUrlOrNull(rule.githubUrl), kRuleAuthorSkillGithubUrl);

    final converter = kSkillDownloadLinks[1];
    expect(converter.kind, SkillKind.ledgerConverter);
    expect(converter.version, _readSkillVersion('rstar-ledger-converter'));
    expect(converter.version, '1.5.0');
    expect(converter.githubUrl, kLedgerConverterSkillGithubUrl);
    expect(
      skillDownloadUrlOrNull(converter.githubUrl),
      kLedgerConverterSkillGithubUrl,
    );
  });

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), const RstarStringsZh()),
    (const Locale('en'), const RstarStringsEn()),
  ]) {
    testWidgets('${locale.languageCode} 空链接保留两个 Skill 各一个 GitHub 占位，均不可点', (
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
      expect(find.text('v1.5.0'), findsOneWidget);
      expect(
        find.textContaining(strings.skillSourcePreparing('GitHub')),
        findsNWidgets(2),
      );
      expect(find.textContaining('SkillHub'), findsNothing);
      expect(find.byType(OutlinedButton), findsNWidgets(2));
      for (final key in <String>[
        'skill_link_ruleAuthor_github',
        'skill_link_ledgerConverter_github',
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
      expect(
        find.byKey(const ValueKey<String>('skill_link_ruleAuthor_skillhub')),
        findsNothing,
      );
      expect(
        find.byKey(
          const ValueKey<String>('skill_link_ledgerConverter_skillhub'),
        ),
        findsNothing,
      );
      await tester.pump();
      expect(copyCalls, 0);
    });
  }

  testWidgets('已填 URL 的两个 Skill 只复制 GitHub 链接并提示', (tester) async {
    const expected = <String, String>{
      'skill_link_ruleAuthor_github': 'https://example.test/github/rule',
      'skill_link_ledgerConverter_github':
          'https://example.test/github/converter',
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
      expect(find.textContaining('SkillHub'), findsNothing);
      expect(find.byType(OutlinedButton), findsNWidgets(2));

      for (final entry in expected.entries) {
        final finder = find.byKey(ValueKey<String>(entry.key));
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(copied.last, entry.value, reason: entry.key);
        expect(find.text(strings.skillLinkCopied), findsOneWidget);
      }
      expect(copied.length, 2);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('默认常量：每个 Skill 只有 GitHub 按钮可用并复制独立仓库链接', (tester) async {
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
    expect(find.text('v1.5.0'), findsOneWidget);
    expect(
      find.textContaining(strings.skillSourcePreparing('GitHub')),
      findsNothing,
    );
    expect(find.textContaining('SkillHub'), findsNothing);
    expect(find.byType(OutlinedButton), findsNWidgets(2));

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
    expect(copied, <String>[
      'https://github.com/SSRYLJRSS/rstar-rule-author',
      'https://github.com/SSRYLJRSS/rstar-ledger-converter',
    ]);

    for (final key in <String>[
      'skill_link_ruleAuthor_skillhub',
      'skill_link_ledgerConverter_skillhub',
    ]) {
      expect(find.byKey(ValueKey<String>(key)), findsNothing, reason: key);
    }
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

  test('兼容性拆分常量：规则与转换 Skill 各自只有单一 GitHub 仓库入口', () {
    expect(kRuleAuthorSkillLinks, hasLength(1));
    final rule = kRuleAuthorSkillLinks.single;
    expect(rule.kind, SkillKind.ruleAuthor);
    expect(rule.version, _readSkillVersion('rstar-rule-author'));
    expect(rule.version, '1.1.0');
    expect(rule.githubUrl, kRuleAuthorSkillGithubUrl);

    expect(kLedgerConverterSkillLinks, hasLength(1));
    final converter = kLedgerConverterSkillLinks.single;
    expect(converter.kind, SkillKind.ledgerConverter);
    expect(converter.version, _readSkillVersion('rstar-ledger-converter'));
    expect(converter.version, '1.5.0');
    expect(converter.githubUrl, kLedgerConverterSkillGithubUrl);

    for (final link in <SkillDownloadLink>[
      ...kRuleAuthorSkillLinks,
      ...kLedgerConverterSkillLinks,
    ]) {
      final url = skillDownloadUrlOrNull(link.githubUrl);
      expect(url, isNotNull);
      expect(url, startsWith('https://github.com/SSRYLJRSS/'));
      expect(url!.toLowerCase(), isNot(contains('skillhub')));
    }
    expect(
      kRuleAuthorSkillLinks.single.githubUrl,
      isNot(kLedgerConverterSkillLinks.single.githubUrl),
    );
  });

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), const RstarStringsZh()),
    (const Locale('en'), const RstarStringsEn()),
  ]) {
    testWidgets(
      '${locale.languageCode} RuleAuthorSkillCard 展示标题版本说明并只复制 GitHub 链接',
      (tester) async {
        final copied = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            theme: buildLightTheme(),
            locale: locale,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            home: Scaffold(
              body: SingleChildScrollView(
                child: RuleAuthorSkillCard(
                  copyText: (url) async {
                    copied.add(url);
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text(strings.autoRuleSkillTitle), findsOneWidget);
        expect(
          find.text(
            strings.autoRuleSkillVersion(
              _readSkillVersion('rstar-rule-author'),
            ),
          ),
          findsOneWidget,
        );
        expect(find.text(strings.autoRuleSkillDescription), findsOneWidget);
        expect(find.textContaining('SkillHub'), findsNothing);
        expect(find.byType(OutlinedButton), findsOneWidget);
        final button = find.byKey(
          const ValueKey<String>('auto_rule_skill_copy'),
        );
        expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);

        await tester.tap(button);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(copied, <String>[kRuleAuthorSkillGithubUrl]);
        expect(find.text(strings.autoRuleSkillCopied), findsOneWidget);
      },
    );
  }

  testWidgets('RuleAuthorSkillCard 窄屏与 2 倍字体下中英文均无布局溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final locale in const <Locale>[Locale('zh'), Locale('en')]) {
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
          home: const Scaffold(
            body: SingleChildScrollView(child: RuleAuthorSkillCard()),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: locale.languageCode);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
