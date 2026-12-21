// 单币种口径一次性提示（ADR-0083）。
//
// 合成配置，不触碰真实数据库/文件；与 v11 升级提示互不覆盖。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_consent.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/upgrade_notice.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: child,
);

void main() {
  setUp(useNetworkGateForTest);

  test('shouldShowSingleCurrencyNotice：仅 0 关闭，缺失/非 0 均展示', () {
    expect(shouldShowSingleCurrencyNotice(null), isTrue);
    expect(shouldShowSingleCurrencyNotice(''), isTrue);
    expect(shouldShowSingleCurrencyNotice('1'), isTrue);
    expect(shouldShowSingleCurrencyNotice('0'), isFalse);
  });

  testWidgets('缺失键首次展示原句，关闭写 0；再次调用不再弹且不触碰 v11 键', (tester) async {
    final config = <String, String>{kV11UpgradeNoticeKey: '1'};
    Future<String> readConfig(String key) async => config[key] ?? '';
    Future<void> writeConfig(String key, String value) async {
      config[key] = value;
    }

    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final first = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: readConfig,
      writeConfig: writeConfig,
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    expect(
      find.text(RstarStringsZh().singleCurrencyNoticeTitle),
      findsOneWidget,
    );
    expect(
      find.text('虽然现在支持多个货币，但一个账本只能用一个货币'),
      findsOneWidget,
      reason: '正文必须是 owner 原句',
    );
    expect(
      find.text(RstarStringsZh().singleCurrencyNoticeAction),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(await first, isTrue);
    expect(config[kSingleCurrencyNoticeKey], '0');
    expect(config[kV11UpgradeNoticeKey], '1', reason: '单币种提示不得清除 v11 升级提示标记');

    final second = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: readConfig,
      writeConfig: writeConfig,
    );
    await tester.pumpAndSettle();
    expect(await second, isFalse);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
    );
    expect(config[kV11UpgradeNoticeKey], '1');
  });

  testWidgets("配置为 '1' 时展示", (tester) async {
    final config = <String, String>{kSingleCurrencyNoticeKey: '1'};
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final shown = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        config[key] = value;
      },
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(await shown, isTrue);
    expect(config[kSingleCurrencyNoticeKey], '0');
  });

  testWidgets("配置为 '0' 时不展示也不写入", (tester) async {
    final config = <String, String>{kSingleCurrencyNoticeKey: '0'};
    var writes = 0;
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final shown = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        writes += 1;
        config[key] = value;
      },
    );
    await tester.pumpAndSettle();
    expect(await shown, isFalse);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
    );
    expect(writes, 0);
  });

  testWidgets('读取配置失败：不弹窗、不写标记、不崩', (tester) async {
    var writes = 0;
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final shown = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => throw Exception('read failed'),
      writeConfig: (String key, String value) async {
        writes += 1;
      },
    );
    await tester.pumpAndSettle();
    expect(await shown, isFalse);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
    );
    expect(writes, 0);
  });

  testWidgets('关闭后写入失败：不崩，仍返回已展示；下次可再次提示', (tester) async {
    final config = <String, String>{};
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final first = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async =>
          throw Exception('write failed'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(await first, isTrue);
    expect(tester.takeException(), isNull);
    expect(config.containsKey(kSingleCurrencyNoticeKey), isFalse);

    // 写失败后标记未清除，下次启动仍会提示。
    final second = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        config[key] = value;
      },
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(await second, isTrue);
    expect(config[kSingleCurrencyNoticeKey], '0');
  });

  testWidgets('启动串行：v11 关闭后才弹单币种提示，不叠弹', (tester) async {
    final config = <String, String>{kV11UpgradeNoticeKey: '1'};
    Future<String> readConfig(String key) async => config[key] ?? '';
    Future<void> writeConfig(String key, String value) async {
      config[key] = value;
    }

    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final done = showStartupUpgradeNotices(
      context: ctx,
      readConfig: readConfig,
      writeConfig: writeConfig,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsOneWidget);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
      reason: 'v11 提示未关闭前不得叠弹单币种提示',
    );

    await tester.tap(find.byKey(const Key('v11-upgrade-notice-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsNothing);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    expect(find.text('虽然现在支持多个货币，但一个账本只能用一个货币'), findsOneWidget);

    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    await done;
    expect(config[kV11UpgradeNoticeKey], '0');
    expect(config[kSingleCurrencyNoticeKey], '0');
  });

  testWidgets('三提示串行：v11 → 单币种 → 联网汇率同意，一次只弹一个', (tester) async {
    final config = <String, String>{kV11UpgradeNoticeKey: '1'};
    Future<String> readConfig(String key) async => config[key] ?? '';
    Future<void> writeConfig(String key, String value) async {
      config[key] = value;
    }

    var accepted = 0;
    var settingsWrites = 0;
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final done = () async {
      await showStartupUpgradeNotices(
        context: ctx,
        readConfig: readConfig,
        writeConfig: writeConfig,
      );
      if (!ctx.mounted) return;
      await showFxConsentIfNeeded(
        context: ctx,
        acceptOnly: true,
        readConfig: readConfig,
        loadSettings: () async => makeFxSettings(),
        acceptConsent: () async {
          accepted += 1;
          return makeFxSettings(enabled: true, consentVersion: 1);
        },
        updateSettings:
            ({
              required bool enabled,
              required String selfHostUrl,
              required List<String> sourceOrder,
            }) async {
              settingsWrites += 1;
              return makeFxSettings(
                enabled: enabled,
                selfHostUrl: selfHostUrl,
                sourceOrder: sourceOrder,
              );
            },
      );
    }();

    await tester.pumpAndSettle();
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsOneWidget);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('v11-upgrade-notice-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsNothing);
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('fx.consentDialog')),
      findsOneWidget,
      reason: '联网汇率同意排在升级提示之后',
    );

    await tester.tap(find.byKey(const ValueKey<String>('fx.consentAgree')));
    await tester.pumpAndSettle();
    await done;
    expect(accepted, 1);
    expect(settingsWrites, 0, reason: '启动同意只调 acceptConsent');
    expect(config[kV11UpgradeNoticeKey], '0');
    expect(config[kSingleCurrencyNoticeKey], '0');
    expect(config.containsKey('fx_consent_version'), isFalse);
  });

  testWidgets('弹窗不可点击遮罩关闭', (tester) async {
    final config = <String, String>{};
    late BuildContext ctx;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) {
            ctx = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final shown = showSingleCurrencyNoticeIfNeeded(
      context: ctx,
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        config[key] = value;
      },
    );
    await tester.pumpAndSettle();
    // 点击对话框外遮罩不得关闭。
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('single-currency-notice-dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    expect(await shown, isTrue);
  });
}
