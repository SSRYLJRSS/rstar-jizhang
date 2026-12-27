// v12 根级迁移确认回归：真实 RstarApp/MaterialApp.builder 结构下确认失败必须
// 显示稳定码对应的本地化文案（不能因 MaterialApp 之上的 context 取 Localizations
// 抛空指针而回退通用文案）；空 token 与确认成功流程不崩，且原始诊断继续入日志。

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';
import 'package:rstar_flutter/src/update/update_flow.dart';

import 'support/l10n_test_harness.dart';

class _GateApi implements RustLibApi {
  _GateApi({
    required this.preview,
    required this.openDb,
    required this.onConfirm,
  });

  MigrationPreviewDto preview;
  final AppInfo Function(String dir, int call) openDb;
  Future<AppInfo> Function(String dir, String token) onConfirm;
  int openDbCalls = 0;
  int previewCalls = 0;
  int confirmCalls = 0;
  int networkEnabledReads = 0;
  String getConfigValue = '';

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiOpenDb:
        final dir = invocation.namedArguments[#dir] as String;
        return Future<AppInfo>.value(openDb(dir, openDbCalls++));
      case #crateApiGetMigrationPreview:
        previewCalls++;
        return Future<MigrationPreviewDto>.value(preview);
      case #crateApiConfirmMigration:
        confirmCalls++;
        final dir = invocation.namedArguments[#dir] as String;
        final token = invocation.namedArguments[#confirmToken] as String;
        return onConfirm(dir, token);
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String?;
        if (key == kNetworkEnabledKey) networkEnabledReads++;
        return Future<String>.value(getConfigValue);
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

AppInfo _appInfo({
  required bool pending,
  int currencyId = 0,
  String displayCurrencyCode = 'CNY',
  String displayCurrencySymbol = '¥',
  int displayCurrencyDecimals = 2,
}) => AppInfo(
  bookId: 1,
  bookName: '合成账本',
  currencyId: currencyId,
  monthStart: 1,
  displayCurrencyCode: displayCurrencyCode,
  displayCurrencySymbol: displayCurrencySymbol,
  displayCurrencyDecimals: displayCurrencyDecimals,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: pending,
);

MigrationPreviewDto _preview({
  String confirmToken = 'token-1',
  List<DeletedDetailDto> deleted = const <DeletedDetailDto>[],
  List<MigrationCleanupItemDto> cleanup = const <MigrationCleanupItemDto>[
    MigrationCleanupItemDto(kind: 'tags_removed', count: 1, names: <String>[]),
  ],
}) => MigrationPreviewDto(
  sourceSchemaVersion: 11,
  sourceDigest: 'src-digest',
  previewDigest: 'preview-digest',
  confirmToken: confirmToken,
  deletedDetails: deleted,
  deletedLiveCount: deleted.length,
  deletedRecycleCount: 0,
  remainingDetailsCount: 2,
  remainingAmountSum: 200,
  sourceDetailsCount: 2 + deleted.length,
  sourceAmountSum: 200 + deleted.fold<int>(0, (sum, d) => sum + d.amountCents),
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
  cleanupItems: cleanup,
  hasChanges: true,
  announcementRequired: true,
);

const zh = RstarStringsZh();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');
  TestDefaultBinaryMessenger messenger() =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Future<String> Function() previousDirectory;
  late List<String> diagLines;

  setUp(() {
    setTestPlatformLocale(kTestLocaleZh);
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    diagLines = <String>[];
    PlatformChannel.debugForceNative = true;
    messenger().setMockMethodCallHandler(platformChannel, (
      MethodCall call,
    ) async {
      if (call.method == 'writeDiagLog') {
        final args = call.arguments as Map;
        diagLines.add(args['message'] as String? ?? '');
        return true;
      }
      return null;
    });
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/rstar-gate-test',
    );
  });

  tearDown(() {
    clearTestPlatformLocale();
    replaceDirectoryProviderForTest(previousDirectory);
    messenger().setMockMethodCallHandler(platformChannel, null);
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

  // addTearDown 必须在 testWidgets 回调体内注册：它晚于 binding.postTest 注册，
  // 因而先于不变量校验执行，能取消 UpdateFlow 启动调度留下的 Timer。
  void cleanupGateAndUpdateFlow() {
    addTearDown(() {
      UpdateFlow.instance.resetForTest();
      NetworkGate.instance.resetForTest();
    });
  }

  Future<void> pumpRstarApp(WidgetTester tester) async {
    cleanupGateAndUpdateFlow();
    await tester.pumpWidget(const RstarApp());
  }

  Future<void> pumpGate(WidgetTester tester, _GateApi api) async {
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('migration-preview-dialog'))
          .evaluate()
          .isNotEmpty,
    );
  }

  testWidgets('确认抛 MIGRATION_ERR:preview_changed 显示本地化文案并写诊断日志', (
    tester,
  ) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => _appInfo(pending: true),
      onConfirm: (dir, token) async => throw const BridgeError(
        message: 'MIGRATION_ERR:preview_changed: secret',
      ),
    );
    await pumpGate(tester, api);
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(
      tester,
      () =>
          diagLines.isNotEmpty ||
          find.text(zh.migrationErrPreviewChanged).evaluate().isNotEmpty ||
          find.text(zh.migrationErrConfirmationRequired).evaluate().isNotEmpty,
    );
    await tester.pump();

    expect(find.text(zh.migrationErrPreviewChanged), findsOneWidget);
    expect(find.text(zh.migrationErrGeneric), findsNothing);
    expect(find.textContaining('secret'), findsNothing);
    expect(
      diagLines.any(
        (line) =>
            line.contains('stage=confirm') &&
            line.contains('MIGRATION_ERR:preview_changed'),
      ),
      isTrue,
      reason: '确认失败原始错误必须进入诊断日志：$diagLines',
    );
  });

  testWidgets('空确认令牌显示 confirmation_required 文案且不崩', (tester) async {
    final api = _GateApi(
      preview: _preview(confirmToken: ''),
      openDb: (dir, call) => _appInfo(pending: true),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    await pumpGate(tester, api);
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(tester, () => diagLines.isNotEmpty);
    await tester.pump();

    expect(find.text(zh.migrationErrConfirmationRequired), findsOneWidget);
    expect(find.text(zh.migrationErrGeneric), findsNothing);
    expect(api.confirmCalls, 0);
    expect(diagLines.any((line) => line.contains('stage=token')), isTrue);
  });

  testWidgets('根闸门按待确认库有效显示币种 0 位格式化预览金额', (tester) async {
    final api = _GateApi(
      preview: _preview(
        deleted: <DeletedDetailDto>[
          DeletedDetailDto(
            id: 9,
            bookName: '合成账本',
            timeMs: DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
            detailType: 0,
            amountCents: 12350,
            currencyId: 0,
            currencyName: 'JPY',
            currencyAmountCents: 0,
            accountName: '现金',
            targetAccountName: '',
            groupName: '餐饮',
            categoryName: '午餐',
            remark: '',
            shareSummary: '',
            reasonCode: 'legacy_split',
          ),
        ],
        cleanup: const <MigrationCleanupItemDto>[
          MigrationCleanupItemDto(
            kind: 'tags_removed',
            count: 1,
            amountCents: 12350,
            names: <String>[],
          ),
        ],
      ),
      openDb: (dir, call) => _appInfo(
        pending: true,
        currencyId: 7,
        displayCurrencyCode: 'JPY',
        displayCurrencySymbol: '¥',
        displayCurrencyDecimals: 0,
      ),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    await pumpGate(tester, api);
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);
    expect(find.textContaining('124 JPY'), findsOneWidget);
    expect(find.textContaining('共 1 项设置 · 124'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
  });

  testWidgets('确认成功后离开迁移闸门，不因 Localizations 崩溃', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => _appInfo(pending: call == 0),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    await pumpGate(tester, api);
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);
    expect(NetworkGate.instance.storeReady, isFalse);
    expect(NetworkGate.instance.isLoadedForRestore, isFalse);
    expect(api.networkEnabledReads, 0);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(
      tester,
      () =>
          api.confirmCalls >= 1 &&
          find.byKey(const Key('migration-preview-dialog')).evaluate().isEmpty,
    );

    expect(api.confirmCalls, 1);
    expect(find.byKey(const Key('migration-preview-dialog')), findsNothing);
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(NetworkGate.instance.storeReady, isTrue);
    expect(NetworkGate.instance.isLoadedForRestore, isTrue);
    expect(NetworkGate.instance.enabled, isTrue);
    expect(api.networkEnabledReads, greaterThanOrEqualTo(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('正常打开数据库：先 attach/reload 完成再发布 AppShell', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => _appInfo(pending: false),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(tester, () => find.byType(AppShell).evaluate().isNotEmpty);
    expect(NetworkGate.instance.storeReady, isTrue);
    expect(NetworkGate.instance.isLoadedForRestore, isTrue);
    expect(NetworkGate.instance.enabled, isTrue);
    expect(api.networkEnabledReads, greaterThanOrEqualTo(1));
    expect(find.byKey(const Key('migration-preview-dialog')), findsNothing);
  });

  testWidgets('正常打开数据库且 config=0：发布 AppShell 时 gate 已加载关闭', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => _appInfo(pending: false),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    )..getConfigValue = '0';
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(tester, () => find.byType(AppShell).evaluate().isNotEmpty);
    expect(NetworkGate.instance.storeReady, isTrue);
    expect(NetworkGate.instance.isLoadedForRestore, isTrue);
    expect(NetworkGate.instance.enabled, isFalse);
    expect(NetworkGate.instance.wasLoadedOff, isTrue);
    expect(api.networkEnabledReads, greaterThanOrEqualTo(1));
  });

  testWidgets('确认直接透传首屏 token，preview_changed 后刷新预览需二次确认', (tester) async {
    var callIdx = 0;
    final sentTokens = <String>[];
    final api = _GateApi(
      preview: _preview(confirmToken: 'token-v1'),
      openDb: (dir, call) => _appInfo(pending: call == 0),
      onConfirm: (dir, token) async {
        sentTokens.add(token);
        callIdx++;
        if (callIdx == 1) {
          throw const BridgeError(
            message: 'MIGRATION_ERR:preview_changed: changed',
          );
        }
        return _appInfo(pending: false);
      },
    );
    await pumpGate(tester, api);
    expect(api.previewCalls, 1);

    // 修改服务端将返回的新预览，确认首次点击仍传首屏 token-v1，不重拉预览覆盖 sidecar。
    api.preview = _preview(confirmToken: 'token-v2');
    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(
      tester,
      () => find.text(zh.migrationErrPreviewChanged).evaluate().isNotEmpty,
    );
    expect(sentTokens, <String>['token-v1']);
    expect(api.previewCalls, 2);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await pumpUntil(
      tester,
      () =>
          api.confirmCalls == 2 &&
          find.byKey(const Key('migration-preview-dialog')).evaluate().isEmpty,
    );
    expect(sentTokens, <String>['token-v1', 'token-v2']);
  });

  testWidgets('启动错误分流：RESCUE_ERR 阻塞并支持重试', (tester) async {
    var calls = 0;
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) {
        calls++;
        throw const BridgeError(
          message: 'RESCUE_ERR:corrupt_candidate: bad candidate',
        );
      },
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('startup-rescue-blocked-page'))
          .evaluate()
          .isNotEmpty,
    );
    expect(
      find.byKey(const Key('startup-rescue-blocked-page')),
      findsOneWidget,
    );
    expect(find.text(zh.startupRescueBlocked), findsOneWidget);
    expect(find.textContaining('bad candidate'), findsNothing);

    await tester.tap(find.byKey(const Key('startup-error-retry')));
    await pumpUntil(tester, () => calls >= 2);
    expect(calls, greaterThanOrEqualTo(2));
  });

  testWidgets('启动错误分流：future_version 只读不可重试', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => throw const BridgeError(
        message: 'MIGRATION_ERR:future_version: db v99',
      ),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('startup-future-version-page'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.text(zh.migrationErrFutureVersion), findsOneWidget);
    expect(find.byKey(const Key('startup-error-retry')), findsNothing);
    expect(find.byKey(const Key('startup-error-quit')), findsOneWidget);
  });

  testWidgets('启动错误分流：普通异常显示可重试启动错误页', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => throw Exception('io exploded'),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('startup-error-retry-page'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.text(zh.startupOpenFailed), findsOneWidget);
    expect(find.textContaining('io exploded'), findsNothing);
    expect(find.byKey(const Key('startup-error-retry')), findsOneWidget);
  });

  testWidgets('启动错误分流：MIGRATION_ERR:pending 异常进入迁移门不放行 AppShell', (
    tester,
  ) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => throw const BridgeError(
        message: 'MIGRATION_ERR:pending: database awaits confirmation',
      ),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    RustLib.initMock(api: api);
    await pumpRstarApp(tester);
    await pumpUntil(
      tester,
      () => find
          .byKey(const Key('migration-preview-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);
  });
}
