// WP-09 回归：A17 启动救援路由四分支 + DbRescuePage 脱敏展示 / 校验 / 预览 /
// 二次确认恢复 / 清理或保留现场 / 失败重试 / 放弃救援 / 规则阻塞引导。

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/db_rescue_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';
import 'package:rstar_flutter/src/update/update_flow.dart';

import 'support/l10n_test_harness.dart';

const zh = RstarStringsZh();

AppInfo _appInfo({int bookId = 1, String name = '测试账本'}) => AppInfo(
  bookId: bookId,
  bookName: name,
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

DbRescueInfoDto _rescueInfo({
  String reason = 'corrupt_candidate',
  bool rollbackIncomplete = false,
  bool rulesRescueBlocked = false,
  bool hasPendingJournal = false,
  bool quarantinePresent = false,
  List<DbRescueCandidateDto> candidates = const <DbRescueCandidateDto>[],
  String abandonToken = 'ra_test_01',
}) => DbRescueInfoDto(
  reason: reason,
  rollbackIncomplete: rollbackIncomplete,
  rulesRescueBlocked: rulesRescueBlocked,
  hasPendingJournal: hasPendingJournal,
  quarantinePresent: quarantinePresent,
  candidates: candidates,
  abandonToken: abandonToken,
);

DbRescueCandidateDto _candidate({
  String id = 'rc_safe_01',
  String source = 'db_rollback',
  int sizeBytes = 4096,
  int modifiedMs = 1760000000000,
}) => DbRescueCandidateDto(
  candidateId: id,
  source: source,
  sizeBytes: sizeBytes,
  modifiedMs: modifiedMs,
);

RescueVerifyDto _verifyResult({
  String candidateId = 'rc_safe_01',
  String confirmToken = 'rt_confirm_01',
  bool quickCheckOk = true,
  int schemaVersion = 12,
  int targetSchemaVersion = 13,
  bool needsUpgrade = true,
  int booksCount = 2,
  int detailsCount = 45,
  String sha256Prefix = 'abcdef0123456789',
}) => RescueVerifyDto(
  candidateId: candidateId,
  confirmToken: confirmToken,
  quickCheckOk: quickCheckOk,
  schemaVersion: schemaVersion,
  targetSchemaVersion: targetSchemaVersion,
  needsUpgrade: needsUpgrade,
  booksCount: booksCount,
  detailsCount: detailsCount,
  sizeBytes: 4096,
  modifiedMs: 1760000000000,
  sha256Prefix: sha256Prefix,
);

class _DelegatingApi implements RustLibApi {
  Future<AppInfo> Function(String dir)? onOpenDb;
  Future<DbRescueInfoDto> Function(String dir)? onInspect;
  String getConfigValue = '';

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiOpenDb:
        return onOpenDb!(invocation.namedArguments[#dir] as String);
      case #crateApiInspectDbRescue:
        final inspect = onInspect;
        if (inspect != null) {
          return inspect(invocation.namedArguments[#dir] as String);
        }
        return Future<DbRescueInfoDto>.error(
          const BridgeError(
            message: 'RESCUE_ERR:corrupt_candidate: mock inspect failed',
          ),
        );
      case #crateApiGetConfig:
        return Future<String>.value(getConfigValue);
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
      case #crateApiListRecycle:
        return Future<RecycleDto>.value(
          const RecycleDto(
            details: <RecycleRowDto>[],
            accounts: <RecycleRowDto>[],
            groups: <RecycleRowDto>[],
            categories: <RecycleRowDto>[],
            books: <RecycleRowDto>[],
            budgetGroups: <RecycleRowDto>[],
            budgets: <RecycleRowDto>[],
            cycles: <RecycleRowDto>[],
          ),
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
      case #crateApiListBudgetsWindow:
        return Future<BudgetsPageDto>.value(
          const BudgetsPageDto(
            month: '2026-12',
            rows: <BudgetRowDto>[],
            totalLimitCents: 0,
            monthSpentCents: 0,
            hasTotalBudget: false,
            groups: <CategoryGroupDto>[],
            categories: <CategoryDto>[],
          ),
        );
      default:
        return Future<void>.value();
    }
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  int maxTurns = 100,
}) async {
  for (var i = 0; i < maxTurns; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
    if (predicate()) return;
  }
}

Widget _wrapRescue(Widget child) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: child,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');

  late Future<String> Function() origDirProvider;
  late Future<AppInfo> Function(String dir) origOpener;
  final mockApi = _DelegatingApi();

  setUpAll(() {
    RustLib.initMock(api: mockApi);
  });

  setUp(() {
    setTestPlatformLocale(kTestLocaleZh);
    mockApi.onOpenDb = (_) async => _appInfo();
    mockApi.onInspect = null;
    mockApi.getConfigValue = '';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          platformChannel,
          (MethodCall call) async => null,
        );
    origDirProvider = replaceDirectoryProviderForTest(
      () async => '/synthetic/app/files',
    );
    origOpener = replaceOpenerForTest((String dir) => openDb(dir: dir));
    resetInflightForTest();
    PlatformChannel.onSystemDateChanged = null;
  });

  // addTearDown 必须在 testWidgets 回调体内注册：它晚于 binding.postTest 注册，
  // 因而先于不变量校验执行，能取消 UpdateFlow 启动调度留下的 Timer。
  Future<void> pumpRstarApp(WidgetTester tester) async {
    addTearDown(() {
      UpdateFlow.instance.resetForTest();
      NetworkGate.instance.resetForTest();
    });
    await tester.pumpWidget(const RstarApp());
  }

  tearDown(() {
    clearTestPlatformLocale();
    replaceDirectoryProviderForTest(origDirProvider);
    replaceOpenerForTest(origOpener);
    resetInflightForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
  });

  group('启动错误分类函数与四分支路由', () {
    test('classifyStartupErrorMessage 精确区分四类分支', () {
      expect(
        classifyStartupErrorMessage(
          const BridgeError(message: 'RESCUE_ERR:corrupt_candidate: bad db'),
        ),
        'rescue',
      );
      expect(
        classifyStartupErrorMessage(
          Exception('found .rollback-incomplete marker'),
        ),
        'rescue',
      );
      expect(
        classifyStartupErrorMessage(
          Exception('subscription::rescue_blocked() active'),
        ),
        'rescue',
      );
      expect(
        classifyStartupErrorMessage(
          const BridgeError(message: 'MIGRATION_ERR:future_version: v99'),
        ),
        'future_version',
      );
      expect(
        classifyStartupErrorMessage(
          const BridgeError(message: 'MIGRATION_ERR:pending: confirm'),
        ),
        'pending',
      );
      expect(
        classifyStartupErrorMessage(Exception('generic disk io failure')),
        'other',
      );
    });

    testWidgets('RESCUE_ERR:* 阻断进入 AppShell 并挂载 DbRescuePage', (tester) async {
      mockApi.onOpenDb = (_) async => throw const BridgeError(
        message: 'RESCUE_ERR:corrupt_candidate: /secret/ledger.db',
      );
      mockApi.onInspect = (_) async => _rescueInfo(
        hasPendingJournal: true,
        candidates: <DbRescueCandidateDto>[_candidate()],
      );
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () => find.text(zh.rescueJournalPendingNotice).evaluate().isNotEmpty,
      );
      expect(find.byType(DbRescuePage), findsOneWidget);
      expect(find.byType(AppShell), findsNothing);
      expect(find.textContaining('/secret/ledger.db'), findsNothing);
      expect(find.text(zh.rescueJournalPendingNotice), findsOneWidget);
    });

    testWidgets('.rollback-incomplete 阻断进入 AppShell 并展示回滚未完成原因', (
      tester,
    ) async {
      mockApi.onOpenDb = (_) async =>
          throw Exception('marker .rollback-incomplete detected');
      mockApi.onInspect = (_) async =>
          _rescueInfo(reason: 'rollback_incomplete', rollbackIncomplete: true);
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () =>
            find.text(zh.rescueReasonRollbackIncomplete).evaluate().isNotEmpty,
      );
      expect(find.byType(DbRescuePage), findsOneWidget);
      expect(find.byType(AppShell), findsNothing);
      expect(find.text(zh.rescueReasonRollbackIncomplete), findsOneWidget);
    });

    testWidgets('rescue_blocked 阻断进入 AppShell 并展示规则恢复阻塞指引', (tester) async {
      mockApi.onOpenDb = (_) async =>
          throw Exception('subscription::rescue_blocked()');
      mockApi.onInspect = (_) async =>
          _rescueInfo(reason: 'rules_rescue_blocked', rulesRescueBlocked: true);
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () => find.text(zh.rescueRulesGuideTitle).evaluate().isNotEmpty,
      );
      expect(find.byType(DbRescuePage), findsOneWidget);
      expect(find.byType(AppShell), findsNothing);
      expect(find.text(zh.rescueRulesGuideTitle), findsOneWidget);
      expect(find.text(zh.rescueRulesGuideBody), findsOneWidget);
    });

    testWidgets('普通 IO 错误保持既有可重试错误页，不进救援页也不进 AppShell', (tester) async {
      mockApi.onOpenDb = (_) async => throw Exception('io disk error');
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () => find
            .byKey(const Key('startup-error-retry-page'))
            .evaluate()
            .isNotEmpty,
      );
      expect(find.byType(DbRescuePage), findsNothing);
      expect(find.byType(AppShell), findsNothing);
      expect(find.text(zh.startupOpenFailed), findsOneWidget);
      expect(find.textContaining('io disk error'), findsNothing);
    });

    testWidgets('正常打开数据库放行进入 AppShell', (tester) async {
      mockApi.onOpenDb = (_) async => _appInfo();
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () => find.byType(AppShell).evaluate().isNotEmpty,
      );
      expect(find.byType(AppShell), findsOneWidget);
      expect(find.byType(DbRescuePage), findsNothing);
      expect(NetworkGate.instance.storeReady, isTrue);
      expect(NetworkGate.instance.isLoadedForRestore, isTrue);
      expect(NetworkGate.instance.enabled, isTrue);
    });

    testWidgets('正常打开数据库且 config=0：放行 AppShell 时 gate 已加载关闭', (tester) async {
      // 注入 config=0，验证发布 AppShell 前已完成 attach/reload。
      mockApi.getConfigValue = '0';
      await pumpRstarApp(tester);
      await _pumpUntil(
        tester,
        () => find.byType(AppShell).evaluate().isNotEmpty,
      );
      expect(NetworkGate.instance.storeReady, isTrue);
      expect(NetworkGate.instance.isLoadedForRestore, isTrue);
      expect(NetworkGate.instance.enabled, isFalse);
      expect(NetworkGate.instance.wasLoadedOff, isTrue);
    });
  });

  group('DbRescuePage 脱敏展示与完整流程', () {
    testWidgets('脱敏候选不暴露绝对路径；含斜杠的脏 ID 亦不回显', (tester) async {
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/private/user/path/db',
            onRetryStartup: () async {},
            onContinueToApp: (_) async {},
            onQuit: () {},
            inspector: (_) async => _rescueInfo(
              candidates: <DbRescueCandidateDto>[
                _candidate(
                  id: 'rc_clean_01',
                  source: 'restore_journal_rollback',
                ),
                _candidate(id: '/abs/secret/path.db', source: 'v13_safety'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(zh.rescuePrivacyRedactedHint), findsOneWidget);
      expect(find.text(zh.rescueSourceJournalRollback), findsOneWidget);
      expect(find.text(zh.rescueSourceV13Safety), findsOneWidget);
      expect(find.text('rc_clean_01'), findsOneWidget);
      expect(find.textContaining('/private/user/path'), findsNothing);
      expect(find.textContaining('/abs/secret/path.db'), findsNothing);
    });

    testWidgets('空候选与扫描失败重试均可恢复', (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/synthetic/dir',
            onRetryStartup: () async {},
            onContinueToApp: (_) async {},
            onQuit: () {},
            inspector: (_) async {
              calls++;
              if (calls == 1) {
                throw const BridgeError(
                  message: 'RESCUE_ERR:io: /secret/scan_err',
                );
              }
              return _rescueInfo(candidates: const <DbRescueCandidateDto>[]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(zh.rescueLoadFailed), findsOneWidget);
      expect(find.textContaining('/secret/scan_err'), findsNothing);
      await tester.tap(find.byKey(rescueScanRetryKey));
      await tester.pumpAndSettle();

      expect(calls, 2);
      expect(find.text(zh.rescueCandidatesEmpty), findsOneWidget);
    });

    testWidgets('完整恢复流程：校验 → 预览 → 取消确认 → 二次确认恢复 → 清理现场 → 进入账本', (tester) async {
      final calls = <String>[];
      AppInfo? continuedInfo;
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/synthetic/dir',
            onRetryStartup: () async {},
            onContinueToApp: (info) async => continuedInfo = info,
            onQuit: () {},
            inspector: (_) async => _rescueInfo(
              quarantinePresent: true,
              candidates: <DbRescueCandidateDto>[_candidate()],
            ),
            verifier: (dir, cid) async {
              calls.add('verify:$cid');
              return _verifyResult(candidateId: cid);
            },
            committer: (dir, cid, token) async {
              calls.add('commit:$cid:$token');
              return _appInfo(name: '已恢复账本');
            },
            discarder: (dir, token) async {
              calls.add('discard:$token');
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(zh.rescueQuarantinePresentNotice), findsOneWidget);

      // 1. 校验
      await tester.tap(find.byKey(rescueVerifyButtonKey('rc_safe_01')));
      await tester.pumpAndSettle();

      expect(find.text(zh.rescuePreviewQuickCheckOk), findsOneWidget);
      expect(find.text(zh.rescuePreviewSchema(12)), findsOneWidget);
      expect(
        find.text(zh.rescuePreviewUpgradeRequired(12, 13)),
        findsOneWidget,
      );
      expect(find.text(zh.rescuePreviewCounts(2, 45)), findsOneWidget);
      expect(
        find.text(zh.rescuePreviewFingerprint('abcdef0123456789')),
        findsOneWidget,
      );

      // 2. 打开二次确认弹窗并取消，不调用 commit
      await tester.ensureVisible(find.byKey(rescueRestoreButtonKey));
      await tester.tap(find.byKey(rescueRestoreButtonKey));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescueRestoreConfirmTitle), findsOneWidget);
      await tester.tap(find.text(zh.cancel));
      await tester.pumpAndSettle();
      expect(calls, <String>['verify:rc_safe_01']);

      // 3. 再次确认恢复
      await tester.ensureVisible(find.byKey(rescueRestoreButtonKey));
      await tester.tap(find.byKey(rescueRestoreButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueRestoreConfirmKey));
      await tester.pumpAndSettle();
      expect(calls, <String>[
        'verify:rc_safe_01',
        'commit:rc_safe_01:rt_confirm_01',
      ]);
      expect(find.text(zh.rescueRestoreDone), findsOneWidget);

      // 4. 清理损坏现场（需二次确认）
      await tester.tap(find.byKey(rescueCleanupButtonKey));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescueCleanupConfirmTitle), findsOneWidget);
      await tester.tap(find.byKey(rescueCleanupConfirmKey));
      await tester.pumpAndSettle();
      expect(calls, <String>[
        'verify:rc_safe_01',
        'commit:rc_safe_01:rt_confirm_01',
        'discard:rt_confirm_01',
      ]);
      expect(find.text(zh.rescueCleanupDone), findsNWidgets(2));

      // 5. 继续进入账本
      await tester.tap(find.byKey(rescueContinueButtonKey));
      await tester.pumpAndSettle();
      expect(continuedInfo?.bookName, '已恢复账本');
    });

    testWidgets('恢复成功后取消并保留现场：不调用 discard 且可继续进入账本', (tester) async {
      var discardCalls = 0;
      AppInfo? continuedInfo;
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/synthetic/dir',
            onRetryStartup: () async {},
            onContinueToApp: (info) async => continuedInfo = info,
            onQuit: () {},
            inspector: (_) async =>
                _rescueInfo(candidates: <DbRescueCandidateDto>[_candidate()]),
            verifier: (_, cid) async => _verifyResult(candidateId: cid),
            committer: (_, _, _) async => _appInfo(),
            discarder: (_, _) async => discardCalls++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(rescueVerifyButtonKey('rc_safe_01')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(rescueRestoreButtonKey));
      await tester.tap(find.byKey(rescueRestoreButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueRestoreConfirmKey));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(rescueCleanupKeepKey));
      await tester.pumpAndSettle();
      expect(discardCalls, 0);
      expect(find.text(zh.rescueCleanupKept), findsNWidgets(2));

      await tester.tap(find.byKey(rescueContinueButtonKey));
      await tester.pumpAndSettle();
      expect(continuedInfo, isNotNull);
    });

    testWidgets('校验失败、恢复失败、清理失败均不卡死且允许重试', (tester) async {
      var verifyCalls = 0;
      var commitCalls = 0;
      var discardCalls = 0;
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/synthetic/dir',
            onRetryStartup: () async {},
            onContinueToApp: (_) async {},
            onQuit: () {},
            inspector: (_) async =>
                _rescueInfo(candidates: <DbRescueCandidateDto>[_candidate()]),
            verifier: (_, cid) async {
              verifyCalls++;
              if (verifyCalls == 1) {
                throw const BridgeError(
                  message: 'RESCUE_ERR:corrupt_candidate: /bad/path',
                );
              }
              return _verifyResult(candidateId: cid);
            },
            committer: (_, _, _) async {
              commitCalls++;
              if (commitCalls == 1) {
                throw const BridgeError(
                  message: 'RESCUE_ERR:corrupt_candidate: /commit/fail',
                );
              }
              return _appInfo();
            },
            discarder: (_, _) async {
              discardCalls++;
              if (discardCalls == 1) {
                throw const BridgeError(message: 'RESCUE_ERR:io: disk full');
              }
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 首次校验失败
      await tester.tap(find.byKey(rescueVerifyButtonKey('rc_safe_01')));
      await tester.pumpAndSettle();
      expect(find.textContaining(zh.rescueVerifyFailed), findsOneWidget);
      expect(find.textContaining('/bad/path'), findsNothing);

      // 重试校验成功
      await tester.tap(find.byKey(rescueVerifyButtonKey('rc_safe_01')));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescuePreviewQuickCheckOk), findsOneWidget);

      // 首次恢复失败
      await tester.ensureVisible(find.byKey(rescueRestoreButtonKey));
      await tester.tap(find.byKey(rescueRestoreButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueRestoreConfirmKey));
      await tester.pumpAndSettle();
      expect(find.textContaining(zh.rescueRestoreFailed), findsOneWidget);
      expect(find.textContaining('/commit/fail'), findsNothing);

      // 重试恢复成功
      await tester.ensureVisible(find.byKey(rescueRestoreButtonKey));
      await tester.tap(find.byKey(rescueRestoreButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueRestoreConfirmKey));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescueRestoreDone), findsOneWidget);

      // 首次清理失败 -> 保留待清理按钮可重试
      await tester.tap(find.byKey(rescueCleanupButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueCleanupConfirmKey));
      await tester.pumpAndSettle();
      expect(find.textContaining(zh.rescueCleanupFailed), findsOneWidget);
      expect(find.byKey(rescueCleanupButtonKey), findsOneWidget);

      // 重试清理成功
      await tester.tap(find.byKey(rescueCleanupButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(rescueCleanupConfirmKey));
      await tester.pumpAndSettle();
      expect(discardCalls, 2);
      expect(find.text(zh.rescueCleanupDone), findsNWidgets(2));
    });

    testWidgets('quick_check 未通过时禁止提交恢复；放弃救援需二次确认传 abandonToken', (
      tester,
    ) async {
      String? abandonedToken;
      await tester.pumpWidget(
        _wrapRescue(
          DbRescuePage(
            dir: '/synthetic/dir',
            onRetryStartup: () async {},
            onContinueToApp: (_) async {},
            onQuit: () {},
            inspector: (_) async => _rescueInfo(
              abandonToken: 'ra_abandon_99',
              candidates: <DbRescueCandidateDto>[_candidate()],
            ),
            verifier: (_, cid) async =>
                _verifyResult(candidateId: cid, quickCheckOk: false),
            discarder: (_, token) async => abandonedToken = token,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(rescueVerifyButtonKey('rc_safe_01')));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescuePreviewQuickCheckFailed), findsNWidgets(2));
      expect(find.byKey(rescueRestoreButtonKey), findsNothing);

      await tester.ensureVisible(find.byKey(rescueAbandonButtonKey));
      await tester.tap(find.byKey(rescueAbandonButtonKey));
      await tester.pumpAndSettle();
      expect(find.text(zh.rescueAbandonConfirmTitle), findsOneWidget);
      await tester.tap(find.byKey(rescueAbandonConfirmKey));
      await tester.pumpAndSettle();
      expect(abandonedToken, 'ra_abandon_99');
    });
  });
}
