// schema v11 升级提示与备份页常驻说明（ADR-0077）。
//
// 合成配置与空备份快照，不触碰真实数据库/文件。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/upgrade_notice.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: child,
);

void main() {
  testWidgets('v11_upgrade_notice_shown_once', (tester) async {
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

    final first = showV11UpgradeNoticeIfNeeded(
      context: ctx,
      readConfig: readConfig,
      writeConfig: writeConfig,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsOneWidget);
    expect(find.text(RstarStringsZh().upgradeNoticeTitle), findsOneWidget);

    await tester.tap(find.byKey(const Key('v11-upgrade-notice-close')));
    await tester.pumpAndSettle();
    expect(await first, isTrue);
    expect(config[kV11UpgradeNoticeKey], '0', reason: '关闭后清除一次性标记');

    final second = showV11UpgradeNoticeIfNeeded(
      context: ctx,
      readConfig: readConfig,
      writeConfig: writeConfig,
    );
    await tester.pumpAndSettle();
    expect(await second, isFalse, reason: '重开不得再次弹出');
    expect(find.byKey(const Key('v11-upgrade-notice-dialog')), findsNothing);
  });

  testWidgets('启动升级提示不触碰联网汇率同意/开关键', (tester) async {
    final config = <String, String>{
      kV11UpgradeNoticeKey: '1',
      'fx_consent_version': '1',
      'fx_enabled': '0',
    };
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
    await tester.tap(find.byKey(const Key('v11-upgrade-notice-close')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('single-currency-notice-close')));
    await tester.pumpAndSettle();
    await done;

    expect(config[kV11UpgradeNoticeKey], '0');
    expect(config[kSingleCurrencyNoticeKey], '0');
    expect(config['fx_consent_version'], '1');
    expect(config['fx_enabled'], '0');
  });

  testWidgets('backup_page_shows_upgrade_notice', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _host(
        BackupPage(
          loadSnapshot: () async => const BackupSnapshot(
            dir: '/tmp/backups',
            files: <BackupFileDto>[],
            auto: false,
            intervalHours: 24,
            keep: 5,
            lastMs: 0,
          ),
          loadCloud: () async => const CloudSummary(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    await tester.tap(find.byKey(const Key('backup-help')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text(RstarStringsZh().backupUpgradeNotice), findsOneWidget);
    expect(RstarStringsZh().backupUpgradeNotice, contains('升级前请先备份'));
  });
}
