// `.rstar` 规则恢复页文案与结果回归（M5 / ADR-0082 Q4-B）。
//
// 全部用合成 DTO 与假 Rust 桥；不碰真实备份/数据库。
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/storage_space_test_support.dart';

import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

const MethodChannel _pathProviderChannel = MethodChannel(
  'plugins.flutter.io/path_provider',
);

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: 'Test',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

RstarRestorePreviewDto _preview({
  bool targetExists = true,
  int formatVersion = 3,
  bool rulesInBackup = true,
  bool overridePresent = true,
  int subscriptionCount = 2,
  RstarRulesRestoreMode mode = RstarRulesRestoreMode.replace,
}) => RstarRestorePreviewDto(
  ticket: 'ticket-1',
  sourceDigest: 'a' * 64,
  createdMs: 0,
  schemaVersion: 12,
  detailCount: 3,
  amountSumCents: 100,
  photoCount: 1,
  bookCount: 1,
  currentBookId: 1,
  targetExists: targetExists,
  targetDetailCount: 0,
  targetBookCount: 0,
  warnings: const <String>[],
  encrypted: formatVersion == 3,
  migrationRequired: false,
  targetDigest: 'b' * 64,
  formatVersion: formatVersion,
  rulesInBackup: rulesInBackup,
  ruleOverridePresent: overridePresent,
  ruleSubscriptionCount: subscriptionCount,
  rulesRestoreMode: mode,
  domains: const <RstarBackupDomain>[RstarBackupDomain.ledger],
  photosMode: RstarBackupPhotosMode.embedded,
  photoScope: RstarPhotoScope.detailsAndAvatars,
  photoManifestVersion: 0,
  photoKeySetSha256: '',
  deviceName: null,
  installId: null,
  externalStagingDir: null,
  domainSelectionSupported: false,
  externalPhotoManifestRequired: false,
);

class _FakeRestoreApi implements RustLibApi {
  _FakeRestoreApi(this.preview, {this.commitError});

  RstarRestorePreviewDto preview;
  Object? commitError;
  final Map<String, String> configs = <String, String>{};
  int inspectCalls = 0;
  int commitCalls = 0;
  int cancelCalls = 0;
  int reloadCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #crateApiGetConfig) {
      final key = invocation.namedArguments[#key] as String;
      return Future<String>.value(configs[key] ?? '');
    }
    if (name == #crateApiSetConfig) {
      final key = invocation.namedArguments[#key] as String;
      configs[key] = invocation.namedArguments[#value] as String;
      return Future<void>.value();
    }
    if (name == #crateApiRstarPackageEncrypted) {
      return Future<bool>.value(false);
    }
    if (name == #crateApiInspectRstarBackup) {
      inspectCalls++;
      return Future<RstarRestorePreviewDto>.value(preview);
    }
    if (name == #crateApiCommitRstarRestore) {
      commitCalls++;
      final error = commitError;
      if (error != null) return Future<AppInfo>.error(error);
      return Future<AppInfo>.value(_appInfo);
    }
    if (name == #crateApiCancelRstarRestore) {
      cancelCalls++;
      return Future<void>.value();
    }
    if (name == #crateApiReloadSubscriptions) {
      reloadCalls++;
      return Future<SubscriptionsReloadDto>.value(
        SubscriptionsReloadDto(
          snapshotVersion: BigInt.one,
          packCount: 0,
          watch: const <String>[],
          notice: const <String>[],
          ocr: const <String>[],
          warnings: const <String>[],
        ),
      );
    }
    if (name == #crateApiOpenDb) {
      return Future<AppInfo>.value(_appInfo);
    }
    return super.noSuchMethod(invocation);
  }
}

Widget _app(Widget home, {required String locale}) => MaterialApp(
  theme: buildLightTheme(),
  locale: Locale(locale),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

BackupSnapshot _snapshot({String bundlePath = '/tmp/backup.rstar'}) =>
    BackupSnapshot(
      dir: '/tmp/backups',
      files: const <BackupFileDto>[],
      auto: false,
      intervalHours: 24,
      keep: 5,
      lastMs: 0,
      bundles: <RstarFileInfo>[
        RstarFileInfo(
          path: bundlePath,
          name: 'rstar-20260101-000000.rstar',
          sizeBytes: 2048,
          createdMs: 0,
          encrypted: false,
        ),
      ],
    );

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeRestoreApi api, {
  String locale = 'zh',
  BackupSnapshot? snapshot,
  Future<PickedFile> Function()? pickFile,
}) async {
  RustLib.initMock(api: api);
  await tester.pumpWidget(
    _app(
      BackupPage(
        loadSnapshot: () async => snapshot ?? _snapshot(),
        loadCloud: () async => const CloudSummary(),
        pickFile: pickFile,
      ),
      locale: locale,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _openRestorePreview(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('backup-record-restore-latest')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _tapConfirmRestore(WidgetTester tester, String label) async {
  await tester.tap(find.widgetWithText(FilledButton, label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  // 恢复提交后的 ensureDb/照片代刷新含真实 dart:io；交替 pump 与 runAsync
  // 让对话框退场、提交链与 IO 都有机会推进。
  for (var i = 0; i < 10; i++) {
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
  }
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Future<AppInfo> Function(String) previousOpener;
  late Future<String> Function() previousDirProvider;

  setUpAll(() async {
    installGenerousStorageFreeBytes();
    root = await Directory.systemTemp.createTemp('rstar-rules-restore-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, (call) async {
          switch (call.method) {
            case 'getTemporaryDirectory':
            case 'getExternalStorageDirectory':
            case 'getApplicationSupportDirectory':
              return root.path;
          }
          return null;
        });
  });

  tearDownAll(() async {
    removeStorageFreeBytesMock();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() {
    AlipanClient.resetAuthDebugForTest();
    previousOpener = replaceOpenerForTest((_) async => _appInfo);
    previousDirProvider = replaceDirectoryProviderForTest(
      () async => root.path,
    );
    resetInflightForTest();
  });

  tearDown(() {
    AlipanClient.resetAuthDebugForTest();
    replaceOpenerForTest(previousOpener);
    replaceDirectoryProviderForTest(previousDirProvider);
    resetInflightForTest();
    RustLib.dispose();
  });

  group('预览摘要拼接（静态标签 + 数字/标点）', () {
    test('count 0/1/N × present 真/假 的中英拼接结果', () {
      const zh = RstarStringsZh();
      const en = RstarStringsEn();
      for (final entry in <(bool, int, String)>[
        (true, 0, '规则与订阅：覆盖项：有 · 订阅数 0（将整体替换本机规则设置）'),
        (true, 1, '规则与订阅：覆盖项：有 · 订阅数 1（将整体替换本机规则设置）'),
        (false, 5, '规则与订阅：覆盖项：无 · 订阅数 5（将整体替换本机规则设置）'),
        (false, 0, '规则与订阅：覆盖项：无 · 订阅数 0（将整体替换本机规则设置）'),
      ]) {
        expect(
          rstarPreviewRulesLine(
            zh,
            overridePresent: entry.$1,
            subscriptionCount: entry.$2,
            chinese: true,
          ),
          entry.$3,
        );
      }
      expect(
        rstarPreviewRulesLine(
          en,
          overridePresent: true,
          subscriptionCount: 1,
          chinese: false,
        ),
        'Rules and subscriptions: Override: included · Subscriptions: 1 '
        '(replaces local rule settings)',
      );
      expect(
        rstarPreviewRulesLine(
          en,
          overridePresent: false,
          subscriptionCount: 0,
          chinese: false,
        ),
        'Rules and subscriptions: Override: none · Subscriptions: 0 '
        '(replaces local rule settings)',
      );
    });
  });

  testWidgets('中文 v3/v4 且 targetExists=false：仍显示规则摘要与替换后果确认', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(
      _preview(
        targetExists: false,
        formatVersion: 4,
        overridePresent: true,
        subscriptionCount: 3,
      ),
    );
    await _pumpPage(tester, api);
    await _openRestorePreview(tester);

    final zh = const RstarStringsZh();
    expect(find.text(zh.rstarPreviewTitle), findsOneWidget);
    expect(
      find.text(
        rstarPreviewRulesLine(
          zh,
          overridePresent: true,
          subscriptionCount: 3,
          chinese: true,
        ),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.rstarRestoreConfirmWithRules), findsOneWidget);
    expect(find.text(zh.rstarRestoreConfirmLegacy), findsNothing);
    expect(find.textContaining('规则与订阅也会一起恢复'), findsOneWidget);
    expect(find.textContaining('高级 auto_rules.ini 不受影响'), findsOneWidget);
    expect(find.textContaining('本机有而备份没有的订阅会被移除'), findsOneWidget);
  });

  testWidgets('英文 v3/v4 targetExists=true：显示规则后果确认', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(
      _preview(
        targetExists: true,
        formatVersion: 3,
        overridePresent: false,
        subscriptionCount: 0,
      ),
    );
    await _pumpPage(tester, api, locale: 'en');
    await _openRestorePreview(tester);

    final en = const RstarStringsEn();
    expect(
      find.text(
        rstarPreviewRulesLine(
          en,
          overridePresent: false,
          subscriptionCount: 0,
          chinese: false,
        ),
      ),
      findsOneWidget,
    );
    expect(find.text(en.rstarRestoreConfirmWithRules), findsOneWidget);
    expect(find.textContaining('rules and subscriptions'), findsWidgets);
  });

  testWidgets('旧版 v1/v2：targetExists=false 也显示保留本机规则提示', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(
      _preview(
        targetExists: false,
        formatVersion: 1,
        rulesInBackup: false,
        overridePresent: false,
        subscriptionCount: 0,
        mode: RstarRulesRestoreMode.keepLocalLegacy,
      ),
    );
    await _pumpPage(tester, api);
    await _openRestorePreview(tester);

    final zh = const RstarStringsZh();
    expect(find.text(zh.rstarPreviewRulesLegacy), findsOneWidget);
    expect(find.text(zh.rstarRestoreConfirmLegacy), findsOneWidget);
    expect(find.text(zh.rstarRestoreConfirmWithRules), findsNothing);
    expect(find.textContaining('本机规则设置保持不变'), findsOneWidget);
  });

  testWidgets('从文件选择 .rstar：走同一规则感知预览，取消调用取消票据', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(_preview(targetExists: false));
    await _pumpPage(
      tester,
      api,
      pickFile: () async => const PickedFile(
        path: '/data/app/cache/picked-1-0.rstar',
        name: 'picked.rstar',
      ),
    );

    await tester.tap(
      find.widgetWithText(
        OutlinedButton,
        const RstarStringsZh().backupFromFile,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    final zh = const RstarStringsZh();
    expect(api.inspectCalls, 1);
    expect(find.text(zh.rstarPreviewTitle), findsOneWidget);
    expect(find.text(zh.rstarRestoreConfirmWithRules), findsOneWidget);
    expect(api.commitCalls, 0);

    await tester.tap(find.widgetWithText(TextButton, zh.cancel));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(api.cancelCalls, 1);
  });

  testWidgets('提交成功后刷新订阅/规则缓存并提示成功', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(_preview());
    await _pumpPage(tester, api);
    await _openRestorePreview(tester);
    await _tapConfirmRestore(tester, const RstarStringsZh().backupRestore);

    expect(api.commitCalls, 1);
    expect(api.reloadCalls, 1);
    expect(api.cancelCalls, 0);
    expect(
      find.text(const RstarStringsZh().backupRestoreCloudRelogin),
      findsOneWidget,
    );
  });

  testWidgets('RollbackIncomplete 按失败展示：不置成功、不刷新订阅', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(
      _preview(),
      commitError: const BridgeError(
        message: 'rollback_incomplete: 规则回滚不完整，请使用安全副本救援并停止写入',
      ),
    );
    await _pumpPage(tester, api);
    await _openRestorePreview(tester);
    await _tapConfirmRestore(tester, const RstarStringsZh().backupRestore);

    final zh = const RstarStringsZh();
    expect(api.commitCalls, 1);
    expect(api.reloadCalls, 0);
    expect(find.textContaining(zh.rstarRestoreFailed), findsOneWidget);
    expect(find.textContaining(zh.rescueErrRollbackIncomplete), findsOneWidget);
    expect(find.textContaining('rollback_incomplete'), findsNothing);
    expect(find.text(zh.backupRestoreCloudRelogin), findsNothing);
    expect(find.text(zh.backupRestoreCloudKept), findsNothing);
  });

  testWidgets('提交返回规则稳定错误码：用 l10n 文案而非原文', (tester) async {
    _tallSurface(tester);
    final api = _FakeRestoreApi(
      _preview(),
      commitError: const BridgeError(message: 'rules_target_changed'),
    );
    await _pumpPage(tester, api);
    await _openRestorePreview(tester);
    await _tapConfirmRestore(tester, const RstarStringsZh().backupRestore);

    final zh = const RstarStringsZh();
    expect(
      find.textContaining(zh.backupRulesErrorTargetChanged),
      findsOneWidget,
    );
    expect(find.textContaining('rules_target_changed'), findsNothing);
  });

  test('备份服务错误码映射到本地化文案（创建超限）', () {
    expect(
      backupRulesErrorText('rules_backup_too_large', const RstarStringsZh()),
      const RstarStringsZh().backupRulesErrorTooLarge,
    );
    expect(
      backupRulesErrorText('rules_backup_too_many', const RstarStringsEn()),
      const RstarStringsEn().backupRulesErrorTooMany,
    );
  });
}
