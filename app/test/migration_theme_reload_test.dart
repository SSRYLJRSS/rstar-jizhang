// 迁移确认/救援后重新加载 ThemeController：DB 未就绪时首轮主题读取失败，
// DB 就绪后必须在发布主界面前重试并生效，且成功/读取中不重复读配置。

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';
import 'package:rstar_flutter/src/theme_controller.dart';
import 'package:rstar_flutter/src/update/update_flow.dart';

AppInfo _appInfo({required bool pending}) => AppInfo(
  bookId: 1,
  bookName: '合成账本',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: pending,
);

MigrationPreviewDto _preview() => MigrationPreviewDto(
  sourceSchemaVersion: 11,
  sourceDigest: 'src-digest',
  previewDigest: 'preview-digest',
  confirmToken: 'token-1',
  deletedDetails: const <DeletedDetailDto>[],
  deletedLiveCount: 0,
  deletedRecycleCount: 0,
  remainingDetailsCount: 2,
  remainingAmountSum: 200,
  sourceDetailsCount: 2,
  sourceAmountSum: 200,
  tagsRemovedCount: 1,
  shopsRemovedCount: 0,
  tagGroupsRemovedCount: 0,
  shopGroupsRemovedCount: 0,
  detailTagsRemovedCount: 0,
  detailsWithShopClearedCount: 0,
  budgetItemsCleaned: const <String>[],
  savedFiltersCleanedCount: 0,
  templatesCleanedCount: 0,
  autoMapsRemovedCount: 0,
  loanCounterpartiesNormalizedCount: 0,
  loanCounterpartiesClearedCount: 0,
  singleDefaultNormalizedCount: 0,
  comboGroupsSplitClearedCount: 0,
  deletedWithPhotosCount: 0,
  comboSplitDetails: const <ComboSplitDetailDto>[],
  cleanupItems: const <MigrationCleanupItemDto>[
    MigrationCleanupItemDto(kind: 'tags_removed', count: 1, names: <String>[]),
  ],
  hasChanges: true,
  announcementRequired: true,
);

class _ThemeGateApi implements RustLibApi {
  bool dbReady = false;
  bool confirmCalled = false;
  int openDbCalls = 0;
  int failedReads = 0;
  final Map<String, int> readyReads = <String, int>{};

  final Map<String, String> themeConfig = <String, String>{
    ThemeController.keyThemeMode: 'dark',
    ThemeController.keyAppLanguage: ThemeController.appLanguageEn,
    ThemeController.keyFontScaleMode: ThemeController.fontScaleModeFixedL,
  };

  static const List<String> _themeKeys = <String>[
    ThemeController.keyThemeMode,
    ThemeController.keyDynamicTheme,
    ThemeController.keyAmountColorSwap,
    ThemeController.keyAmountFont,
    ThemeController.keyFontScaleMode,
    ThemeController.keyNavOrder,
    ThemeController.keyBottomNav,
    ThemeController.keyDetailListStyle,
    ThemeController.keyHideSystemBill,
    ThemeController.keyThemeSeed,
    ThemeController.keyAppLanguage,
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiOpenDb:
        openDbCalls++;
        return Future<AppInfo>.value(_appInfo(pending: !dbReady));
      case #crateApiGetMigrationPreview:
        return Future<MigrationPreviewDto>.value(_preview());
      case #crateApiConfirmMigration:
        confirmCalled = true;
        dbReady = true;
        return Future<AppInfo>.value(_appInfo(pending: false));
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String?;
        if (!dbReady) {
          failedReads++;
          return Future<String>.error(
            const BridgeError(message: 'DB_ERR:not_ready'),
          );
        }
        if (key != null && _themeKeys.contains(key)) {
          readyReads[key] = (readyReads[key] ?? 0) + 1;
        }
        return Future<String>.value(
          key == null ? '' : (themeConfig[key] ?? ''),
        );
      case #crateApiListBooks:
        return Future<List<BookDto>>.value(const <BookDto>[]);
      case #crateApiListCurrencies:
        return Future<List<CurrencyDto>>.value(const <CurrencyDto>[]);
      case #crateApiListCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
      default:
        return Future<void>.value();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');
  late Future<String> Function() previousDirectory;

  setUp(() {
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    PlatformChannel.debugForceNative = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          platformChannel,
          (MethodCall call) async => null,
        );
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-theme-reload-test',
    );
  });

  tearDown(() {
    replaceDirectoryProviderForTest(previousDirectory);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
    PlatformChannel.debugForceNative = null;
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    RustLib.dispose();
  });

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready) async {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
      if (ready()) return;
    }
  }

  testWidgets('迁移确认后 DB 就绪重读主题/语言/字号，发布主界面前生效且不重复读', (tester) async {
    final api = _ThemeGateApi();
    RustLib.initMock(api: api);
    addTearDown(() {
      UpdateFlow.instance.resetForTest();
      NetworkGate.instance.resetForTest();
    });
    await tester.pumpWidget(const RstarApp());
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('migration-preview-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);
    // 等首轮主题读取在 DB 未就绪时明确失败，确认后重试路径才被真正覆盖。
    await pumpUntil(tester, () => api.failedReads > 0);
    expect(api.failedReads, greaterThan(0));
    expect(api.readyReads, isEmpty);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(
      tester,
      () => find.byType(AppShell).evaluate().isNotEmpty && api.confirmCalled,
    );

    final settings = ThemeController.instance.settings.value;
    expect(settings.themeMode, ThemeMode.dark);
    expect(settings.appLanguage, ThemeController.appLanguageEn);
    expect(settings.fontScaleMode, ThemeController.fontScaleModeFixedL);
    for (final key in _ThemeGateApi._themeKeys) {
      expect(api.readyReads[key], 1, reason: 'post-confirm read count $key');
    }
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.themeMode, ThemeMode.dark);
    expect(app.locale, const Locale('en'));
    final scaler = MediaQuery.textScalerOf(
      tester.element(find.byType(AppShell)),
    );
    expect(scaler.scale(10) / 10, closeTo(1.10, 1e-9));
    expect(tester.takeException(), isNull);

    // 成功后再次 load 走缓存，不产生第二轮配置读取。
    await tester.runAsync(() => ThemeController.instance.load());
    for (final key in _ThemeGateApi._themeKeys) {
      expect(api.readyReads[key], 1, reason: 'cached load $key');
    }
  });
}
