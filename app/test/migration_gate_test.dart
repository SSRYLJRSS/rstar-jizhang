// v12 根级迁移确认回归：真实 RstarApp/MaterialApp.builder 结构下确认失败必须
// 显示稳定码对应的本地化文案（不能因 MaterialApp 之上的 context 取 Localizations
// 抛空指针而回退通用文案）；空 token 与确认成功流程不崩，且原始诊断继续入日志。

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';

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
        return Future<String>.value('');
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

MigrationPreviewDto _preview({String confirmToken = 'token-1'}) =>
    MigrationPreviewDto(
      sourceSchemaVersion: 11,
      sourceDigest: 'src-digest',
      previewDigest: 'preview-digest',
      confirmToken: confirmToken,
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
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>[],
        ),
      ],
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

  Future<void> pumpGate(WidgetTester tester, _GateApi api) async {
    RustLib.initMock(api: api);
    await tester.pumpWidget(const RstarApp());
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

  testWidgets('确认成功后离开迁移闸门，不因 Localizations 崩溃', (tester) async {
    final api = _GateApi(
      preview: _preview(),
      openDb: (dir, call) => _appInfo(pending: call == 0),
      onConfirm: (dir, token) async => _appInfo(pending: false),
    );
    await pumpGate(tester, api);
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);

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
    expect(tester.takeException(), isNull);
  });
}
