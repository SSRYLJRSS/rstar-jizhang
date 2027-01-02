// B4 外壳快速同步二选一流程：恢复云端/保留本机覆盖/稍后处理，以及启动时
// 照片同步/提醒不等待长上传（NB17）。全部合成配置与注入回调，不联网。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/backup_settings.dart';
import 'package:rstar_flutter/src/cloud/backup_coordinator.dart';
import 'package:rstar_flutter/src/cloud/backup_quick_sync.dart';
import 'package:rstar_flutter/src/cloud/photo_sync.dart' show CloudFile;
import 'package:rstar_flutter/src/cloud/photo_sync_service.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/fx/fx_consent.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/reminder_planner.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';
import 'package:rstar_flutter/src/upgrade_notice.dart';

import 'support/network_gate_test_support.dart';

const _zh = RstarStringsZh();

const String _remoteName = 'rstar-Pixel-8-a1b2-20260105-000000-auto.rstar';
const String _oldName = 'rstar-Pixel-8-a1b2-20260104-000000-auto.rstar';

AppInfo _appInfo() => const AppInfo(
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

class _ShellMockApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  final List<String> configReads = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiOpenDb:
        return Future<AppInfo>.value(_appInfo());
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String;
        configReads.add(key);
        return Future<String>.value(configs[key] ?? '');
      case #crateApiSetConfig:
        final key = invocation.namedArguments[#key] as String;
        final val = invocation.namedArguments[#value] as String;
        configs[key] = val;
        return Future<void>.value();
      case #crateApiListBooks:
        return Future<List<BookDto>>.value(const <BookDto>[]);
      case #crateApiListCurrencies:
        return Future<List<CurrencyDto>>.value(const <CurrencyDto>[]);
      case #crateApiListCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
      case #crateApiListAccountsFull:
        return Future<AccountsPageDto>.value(
          const AccountsPageDto(accounts: <AccountRowDto>[], netTotalCents: 0),
        );
      case #crateApiListCycles:
        return Future<CyclesPageDto>.value(
          const CyclesPageDto(rows: <CycleRowDto>[], accounts: <AccountDto>[]),
        );
      case #crateApiHomeSummaryWindow:
        return Future<HomeSummary>.value(
          const HomeSummary(
            todayExpenseCents: 0,
            todayIncomeCents: 0,
            monthExpenseCents: 0,
            monthIncomeCents: 0,
            monthTransferCents: 0,
            monthStartMs: 0,
            monthEndMs: 1,
          ),
        );
      case #crateApiChartSummaryWindow:
        return Future<ChartDto>.value(
          ChartDto(
            expenseCents: 0,
            incomeCents: 0,
            transferCents: 0,
            categories: const <ChartCategoryDto>[],
            trend: Int64List(0),
            trendUnit: 1,
          ),
        );
      case #crateApiExpenseTrendWindows:
        final starts = invocation.namedArguments[#windowStarts] as Int64List;
        return Future<Int64List>.value(
          Int64List.fromList(<int>[for (final _ in starts) 0]),
        );
      case #crateApiListGroups:
        return Future<List<CategoryGroupDto>>.value(const <CategoryGroupDto>[]);
      case #crateApiListAccounts:
        return Future<List<AccountDto>>.value(const <AccountDto>[]);
      case #crateApiDayGroupsWindow:
        return Future<MonthDetailDto>.value(
          const MonthDetailDto(
            year: 2026,
            month: 12,
            monthStartMs: 0,
            monthEndMs: 1,
            expenseCents: 0,
            incomeCents: 0,
            transferCents: 0,
            days: <DayGroupDto>[],
          ),
        );
      default:
        return Future<void>.value();
    }
  }
}

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: CurrencyScope(
    currency: CurrencyInfo.cny,
    legacyAuditReadOnly: false,
    currencies: const <int, CurrencyInfo>{0: CurrencyInfo.cny},
    catalogReady: true,
    catalogFailed: false,
    child: child,
  ),
);

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  int attempts = 160,
}) async {
  for (var i = 0; i < attempts; i++) {
    if (ready()) return;
    // 启动链路含真实文件 IO：交替推进真实事件循环与帧。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
}

QuickSyncCheckResult _needsChoice({int dirtySeq = 2}) => QuickSyncCheckResult(
  results: <QuickSyncTargetResult>[
    QuickSyncTargetResult(
      targetId: kBackupSyncTargetAlipan,
      result: QuickSyncResult(
        action: QuickSyncAction.needsUserChoice,
        dirtySeq: dirtySeq,
        remote: const BackupSyncedId(name: _remoteName),
        lastSynced: const BackupSyncedId(name: _oldName),
      ),
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  final mockApi = _ShellMockApi();

  late Future<String> Function() origDirProvider;
  late Future<AppInfo> Function(String dir) origOpener;

  setUpAll(() {
    RustLib.initMock(api: mockApi);
  });

  setUp(() {
    BackupCoordinator.instance.resetForTest();
    mockApi.configs
      ..clear()
      ..addAll(<String, String>{
        kV11UpgradeNoticeKey: '0',
        kSingleCurrencyNoticeKey: '0',
        kFxConsentVersionKey: '1',
        kAutoBackupKey: '0',
        kBackupQuickSyncKey: '0',
        kBackupWifiOnlyKey: '1',
        kBackupDbDirtySeqKey: '2',
      });
    mockApi.configReads.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
          if (call.method == 'getApplicationSupportDirectory') {
            return '/synthetic/b4-shell';
          }
          return null;
        });
    origDirProvider = replaceDirectoryProviderForTest(
      () async => '/synthetic/b4-shell',
    );
    origOpener = replaceOpenerForTest((String dir) async => _appInfo());
    useNetworkGateForTest();
    resetInflightForTest();
  });

  tearDown(() {
    debugQuickSyncRestore = null;
    BackupCoordinator.instance.resetForTest();
    replaceDirectoryProviderForTest(origDirProvider);
    replaceOpenerForTest(origOpener);
    resetInflightForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
  });

  testWidgets('快速同步二选一：恢复云端 → 按远端可读 meta 回写游标，下次 evaluate upToDate', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final coordinator = BackupCoordinator.instance;
    coordinator.debugEnsureReady = () async {};
    coordinator.debugLoadSettings = () async => const BackupSettings(
      autoBackup: false,
      quickSync: false,
      wifiOnly: true,
    );
    coordinator.debugNowMs = () => 1766300000000;
    coordinator.quickSyncState.value = _needsChoice();
    var restoreCalls = 0;
    debugQuickSyncRestore = (ctx, choice) async {
      restoreCalls++;
      await coordinator.recordRestoredRemote(
        targetId: choice.targetId,
        remote: choice.result.remote!,
        dirtySeq: await BackupQuickSync.readDirtySeq(),
      );
      return true;
    };

    await tester.pumpWidget(_host(const AppShell(initialIndex: 2)));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('quick-sync-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.text(_zh.quickSyncDialogTitle), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-restore')));
    await _pumpUntil(
      tester,
      () =>
          restoreCalls == 1 &&
          coordinator.quickSyncState.value == null &&
          find
              .byKey(const ValueKey<String>('quick-sync-dialog'))
              .evaluate()
              .isEmpty,
    );
    expect(restoreCalls, 1);

    final stored = await BackupQuickSync.loadLastSyncedId(
      target: kBackupSyncTargetAlipan,
    );
    expect(stored, isNotNull);
    expect(stored!.name, _remoteName);
    expect(stored.etag, '');
    expect(stored.sha256, '');
    expect(stored.dirtySeq, 2);

    final next = BackupQuickSync.evaluate(
      remoteFiles: const <CloudFile>[
        CloudFile(fileId: _remoteName, name: _remoteName, size: 0, etag: ''),
      ],
      lastSynced: stored,
      dirtySeq: await BackupQuickSync.readDirtySeq(),
      metaSha256ByName: const <String, String>{},
    );
    expect(next.action, QuickSyncAction.upToDate);
    expect(next.needsUserChoice, isFalse);
  });

  testWidgets('快速同步二选一：保留本机覆盖 → 移动网络确认后上传一次并清除待选', (tester) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    useWifiForTest(false);
    final coordinator = BackupCoordinator.instance;
    coordinator.debugEnsureReady = () async {};
    coordinator.debugLoadSettings = () async => const BackupSettings(
      autoBackup: false,
      quickSync: false,
      wifiOnly: true,
    );
    coordinator.debugNowMs = () => 1766300000000;
    final uploads = <BackupTargetKind>[];
    coordinator.debugManualCloudUpload = (target) async {
      uploads.add(target);
      return const CloudUploadOutcome(rstarName: _remoteName);
    };
    coordinator.quickSyncState.value = _needsChoice();

    await tester.pumpWidget(_host(const AppShell(initialIndex: 2)));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('quick-sync-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-keep')));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('mobile-upload-confirm-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    expect(
      find.byKey(const ValueKey<String>('mobile-upload-confirm-dialog')),
      findsOneWidget,
    );
    expect(uploads, isEmpty);

    // 取消移动网络确认：不上传，保留待选择状态。
    await tester.tap(find.widgetWithText(TextButton, _zh.cancel));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('mobile-upload-confirm-dialog'))
          .evaluate()
          .isEmpty,
    );
    expect(uploads, isEmpty);
    expect(coordinator.quickSyncState.value, isNotNull);

    // 重新触发并确认：上传一次，清除该目标待选择状态。
    coordinator.quickSyncState.value = null;
    coordinator.quickSyncState.value = _needsChoice();
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('quick-sync-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-keep')));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('mobile-upload-confirm-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('mobile-upload-confirm')),
    );
    await _pumpUntil(
      tester,
      () =>
          uploads.length == 1 &&
          coordinator.quickSyncState.value == null &&
          find
              .byKey(const ValueKey<String>('quick-sync-dialog'))
              .evaluate()
              .isEmpty &&
          find
              .byKey(const ValueKey<String>('mobile-upload-confirm-dialog'))
              .evaluate()
              .isEmpty,
    );
    expect(uploads, <BackupTargetKind>[BackupTargetKind.alipan]);
    expect(coordinator.quickSyncState.value, isNull);
  });

  testWidgets('快速同步二选一：稍后处理清除待选状态且不恢复/上传', (tester) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final coordinator = BackupCoordinator.instance;
    coordinator.debugEnsureReady = () async {};
    coordinator.debugLoadSettings = () async => const BackupSettings(
      autoBackup: false,
      quickSync: false,
      wifiOnly: true,
    );
    coordinator.debugNowMs = () => 1766300000000;
    var restoreCalls = 0;
    var uploadCalls = 0;
    debugQuickSyncRestore = (ctx, choice) async {
      restoreCalls++;
      return true;
    };
    coordinator.debugManualCloudUpload = (target) async {
      uploadCalls++;
      return const CloudUploadOutcome(rstarName: _remoteName);
    };
    coordinator.quickSyncState.value = _needsChoice();

    await tester.pumpWidget(_host(const AppShell(initialIndex: 2)));
    await _pumpUntil(
      tester,
      () => find
          .byKey(const ValueKey<String>('quick-sync-dialog'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.tap(find.byKey(const ValueKey<String>('quick-sync-later')));
    await _pumpUntil(
      tester,
      () =>
          coordinator.quickSyncState.value == null &&
          find
              .byKey(const ValueKey<String>('quick-sync-dialog'))
              .evaluate()
              .isEmpty,
    );
    expect(restoreCalls, 0);
    expect(uploadCalls, 0);
    expect(coordinator.quickSyncState.value, isNull);
  });

  testWidgets('NB17：长上传阻塞自动备份时照片同步与提醒仍已启动', (tester) async {
    tester.view.physicalSize = const Size(1100, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gate = Completer<void>();
    final coordinator = BackupCoordinator.instance;
    coordinator.debugEnsureReady = () => gate.future;
    coordinator.debugLoadSettings = () async =>
        const BackupSettings(autoBackup: true, quickSync: true, wifiOnly: true);
    coordinator.debugLocalAuto = () async => false;
    coordinator.debugNowMs = () => 1766300000000;

    await tester.pumpWidget(_host(const AppShell(initialIndex: 2)));
    await _pumpUntil(
      tester,
      () =>
          mockApi.configReads.contains(kPhotoSyncEnabledKey) &&
          mockApi.configReads.contains(kRemindRepayKey),
    );
    expect(mockApi.configReads, contains(kPhotoSyncEnabledKey));
    expect(mockApi.configReads, contains(kRemindRepayKey));
    expect(gate.isCompleted, isFalse);

    gate.complete();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
  });
}
