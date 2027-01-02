// B4 备份/账单包轻量嗅探与导入页互跳：只读 ZIP 中央目录，不解析照片/不解压。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/backup_file_sniffer.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/zip_test_utils.dart';

const _zh = RstarStringsZh();

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: '测试账本',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

Widget _app(Widget home, {Map<String, WidgetBuilder>? routes}) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  routes: routes ?? const <String, WidgetBuilder>{},
  home: home,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('rstar-b4-sniff-');
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  File writeZip(String fileName, List<String> entries) {
    final file = File('${dir.path}${Platform.pathSeparator}$fileName')
      ..writeAsBytesSync(buildTestZip(entries));
    return file;
  }

  group('BackupFileSniffer', () {
    test('ZIP 中央目录：标准账单包与整机备份互认，不看扩展名', () {
      final ledgerCsv = writeZip('anything.bin', const <String>['ledger.csv']);
      expect(
        BackupFileSniffer.sniff(ledgerCsv.path, name: 'anything.bin'),
        BackupFileKind.ledgerPackage,
      );
      final ledgerXlsx = writeZip('a.zip', const <String>['ledger.xlsx']);
      expect(
        BackupFileSniffer.sniff(ledgerXlsx.path, name: 'a.zip'),
        BackupFileKind.ledgerPackage,
      );
      final accounts = writeZip('b.zip', const <String>['accounts.csv']);
      expect(
        BackupFileSniffer.sniff(accounts.path, name: 'b.zip'),
        BackupFileKind.ledgerPackage,
      );
      // 内容嗅探优先于扩展名：名为 .db 的账单包仍识别为 ledgerPackage。
      final mislabeled = writeZip('looks-like.db', const <String>[
        'ledger.csv',
      ]);
      expect(
        BackupFileSniffer.sniff(mislabeled.path, name: 'looks-like.db'),
        BackupFileKind.ledgerPackage,
      );

      final rstarZip = writeZip('mislabeled.zip', const <String>[
        'manifest.json',
        'ledger/db.sqlite',
      ]);
      expect(
        BackupFileSniffer.sniff(rstarZip.path, name: 'mislabeled.zip'),
        BackupFileKind.rstar,
      );
      final rstarPhotos = writeZip('photos.zip', const <String>[
        'manifest.json',
        'photos/book_1/a.jpg',
      ]);
      expect(
        BackupFileSniffer.sniff(rstarPhotos.path, name: 'photos.zip'),
        BackupFileKind.rstar,
      );
      final rstarPrefs = writeZip('prefs.zip', const <String>[
        'manifest.json',
        'settings/prefs.json',
      ]);
      expect(
        BackupFileSniffer.sniff(rstarPrefs.path, name: 'prefs.zip'),
        BackupFileKind.rstar,
      );
      // 名为 .rstar 的整机备份 ZIP 同样判 rstar。
      final namedRstar = writeZip('real.rstar', const <String>[
        'manifest.json',
        'rules/auto_overrides.ini',
      ]);
      expect(
        BackupFileSniffer.sniff(namedRstar.path, name: 'real.rstar'),
        BackupFileKind.rstar,
      );
    });

    test('非 ZIP 回退扩展名：.db / .rstar / 未知 / 缺失文件', () {
      final db = File('${dir.path}${Platform.pathSeparator}legacy.db')
        ..writeAsBytesSync(<int>[1, 2, 3]);
      expect(
        BackupFileSniffer.sniff(db.path, name: 'legacy.db'),
        BackupFileKind.legacyDb,
      );
      final rstar = File('${dir.path}${Platform.pathSeparator}old.rstar')
        ..writeAsBytesSync(<int>[1, 2, 3]);
      expect(
        BackupFileSniffer.sniff(rstar.path, name: 'old.rstar'),
        BackupFileKind.rstar,
      );
      final unknown = File('${dir.path}${Platform.pathSeparator}note.txt')
        ..writeAsStringSync('hello');
      expect(
        BackupFileSniffer.sniff(unknown.path, name: 'note.txt'),
        BackupFileKind.unknown,
      );
      expect(
        BackupFileSniffer.sniff(
          '${dir.path}${Platform.pathSeparator}missing.rstar',
          name: 'missing.rstar',
        ),
        BackupFileKind.rstar,
      );
    });
  });

  testWidgets('导入页误选备份包（即使名为 .zip）：弹窗并一键跳转 /backup', (tester) async {
    tester.view.physicalSize = const Size(1100, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final zip = writeZip('mislabeled.zip', const <String>[
      'manifest.json',
      'ledger/db.sqlite',
    ]);
    await tester.pumpWidget(
      _app(
        ImportExportPage(
          gateway: PhotoPackageGateway(
            openDbFn: () async => _appInfo,
            listBatchesFn: (_, _) async => const <ImportBatchDto>[],
            refreshPhotoCacheFn: () async {},
            storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
            nowMsFn: () => 1766300000000,
            utcOffsetMsFn: () => 8 * 3600 * 1000,
            pickFileFn: () async =>
                PickedFile(path: zip.path, name: 'mislabeled.zip'),
          ),
        ),
        routes: <String, WidgetBuilder>{
          '/backup': (_) => const Scaffold(body: Text('BACKUP_ROUTE')),
        },
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text(_zh.ledgerPackageImportTitle));
    await tester.tap(find.text(_zh.ledgerPackageImportTitle));
    await tester.pump();
    // 弹窗等待选择期间页面仍有加载指示器，不能用 pumpAndSettle。
    await tester.pump(const Duration(milliseconds: 400));

    expect(
      find.byKey(const ValueKey<String>('ledger-backup-detected-dialog')),
      findsOneWidget,
    );
    expect(find.text(_zh.ledgerBackupDetectedTitle), findsOneWidget);
    expect(find.text(_zh.ledgerBackupDetectedBody), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('ledger-backup-go')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('BACKUP_ROUTE'), findsOneWidget);
  });

  testWidgets('导入页按内容直通标准账单包：任意扩展名的 ledger.csv 包进入预检', (tester) async {
    tester.view.physicalSize = const Size(1100, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final zip = writeZip('export-data.bin', const <String>['ledger.csv']);
    var ledgerPreflights = 0;
    await tester.pumpWidget(
      _app(
        ImportExportPage(
          gateway: PhotoPackageGateway(
            openDbFn: () async => _appInfo,
            listBatchesFn: (_, _) async => const <ImportBatchDto>[],
            refreshPhotoCacheFn: () async {},
            storageFreeBytesFn: (_) async => 200 * 1024 * 1024,
            nowMsFn: () => 1766300000000,
            utcOffsetMsFn: () => 8 * 3600 * 1000,
            pickFileFn: () async =>
                PickedFile(path: zip.path, name: 'export-data.bin'),
            ledgerImportPreflightFn:
                ({
                  required String path,
                  required int nowMs,
                  required int utcOffsetMs,
                }) async {
                  ledgerPreflights++;
                  throw StateError('expected-stop-after-preflight');
                },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text(_zh.ledgerPackageImportTitle));
    await tester.tap(find.text(_zh.ledgerPackageImportTitle));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(ledgerPreflights, 1);
    expect(
      find.byKey(const ValueKey<String>('ledger-backup-detected-dialog')),
      findsNothing,
    );
  });
}
