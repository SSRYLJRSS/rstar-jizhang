// WP-14 UI-07 + WP-15 B03：320dp × 640dp + 系统字体 2.0x 下核心页面/组件零 RenderFlex 溢出回归（含英文全核心页）。
//
// 全部使用合成数据，不触碰真实账单、数据库或原生库；所有可见滚动区域都会
// 被逐段滚动到末尾，确保懒加载与屏幕外区块也参与布局。

import 'dart:convert';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/backup_service.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/cloud/backup_password_store.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/fx/fx_service.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/accounts_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_view.dart';
import 'package:rstar_flutter/src/pages/books/book_form_sheet.dart';
import 'package:rstar_flutter/src/pages/books_page.dart';
import 'package:rstar_flutter/src/pages/budgets_page.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts/report_views.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/categories_page.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/pages/create_settings_page.dart';
import 'package:rstar_flutter/src/pages/cycles_page.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/pages/home_settings_page.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';
import 'package:rstar_flutter/src/pages/receivable_page.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/pages/reimburse_page.dart';
import 'package:rstar_flutter/src/pages/report_custom_page.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/pages/theme_settings_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/theme_controller.dart';
import 'package:rstar_flutter/src/widgets/currency_wheel_picker.dart';

import 'support/fx_test_support.dart';
import 'support/network_gate_test_support.dart';

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: locale,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: const TextScaler.linear(2.0)),
      child: child ?? const SizedBox.shrink(),
    ),
    home: home,
  ),
);

void _set320(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

bool _isVertical(ScrollableState state) {
  final position = state.position;
  if (!position.hasPixels || !position.hasContentDimensions) return false;
  return position.axisDirection == AxisDirection.down ||
      position.axisDirection == AxisDirection.up;
}

List<ScrollableState> _verticalScrollables() => <ScrollableState>[
  for (final element in find.byType(Scrollable).evaluate())
    if (element is StatefulElement &&
        element.state is ScrollableState &&
        _isVertical(element.state as ScrollableState))
      element.state as ScrollableState,
];

/// 逐段滚动所有纵向 [Scrollable] 并检查每次布局都无异常。
///
/// 懒加载列表/嵌套弹层会在滚动到某一屏后才构建出新的纵向滚动区，因此每一轮
/// 都在滚动前重新发现当前全部纵向 [Scrollable]，直到一整轮没有新滚动区出现；
/// 结束后把所有滚动区归零，便于后续断言。
Future<void> _scrollThrough(WidgetTester tester, {String? reason}) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull, reason: reason);
  final seen = <ScrollableState>{};
  for (var round = 0; round < 16; round++) {
    final before = seen.length;
    final states = _verticalScrollables();
    for (final state in states) {
      if (!state.mounted) continue;
      seen.add(state);
      final position = state.position;
      final max = position.maxScrollExtent;
      if (!max.isFinite || max <= 0) continue;
      position.jumpTo(0);
      await tester.pump();
      final step = position.viewportDimension * 0.8;
      var offset = 0.0;
      while (offset < max) {
        offset = (offset + step).clamp(0.0, max);
        position.jumpTo(offset);
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: '${reason ?? ''} 滚动到 $offset/$max 时溢出',
        );
      }
    }
    await tester.pump();
    expect(tester.takeException(), isNull, reason: reason);
    // 上一轮滚动后没有发现新的纵向滚动区，说明懒加载区间已全部覆盖。
    if (seen.length == before) break;
  }
  for (final state in _verticalScrollables()) {
    if (!state.mounted) continue;
    final position = state.position;
    if (position.pixels != 0) {
      position.jumpTo(0);
      await tester.pump();
    }
  }
  expect(tester.takeException(), isNull, reason: reason);
}

/// 通过按钮打开生产同款全屏高度 bottom sheet，用于 2.0x 表单溢出回归。
Future<void> _openSheet(WidgetTester tester, WidgetBuilder builder) async {
  await tester.pumpWidget(
    _app(
      Builder(
        builder: (BuildContext context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                backgroundColor: Tokens.transparent,
                builder: builder,
              ),
              child: const Text('open-sheet'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open-sheet'));
  await tester.pumpAndSettle();
}

DetailDto _detail({
  required int id,
  int detailType = 0,
  String sign = '-',
  int amountCents = 123456789012,
  int timeMs = 1700000000000,
  String categoryName = '超长分类名称用于验证极端宽度下不溢出',
  String accountName = '超长账户名称用于验证极端宽度下不溢出',
  String remark = '超长备注文本用于验证极端宽度下不溢出',
  int currencyId = 0,
  int currencyAmountCents = 0,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: timeMs,
  amountCents: amountCents,
  sign: sign,
  categoryName: categoryName,
  accountName: accountName,
  remark: remark,
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: 0,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: '',
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: '合成账本名称很长用于验证溢出',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

class _FakeReportLoader implements ReportDataLoader {
  @override
  Future<AppInfo> ensureInfo() async => _info;

  @override
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) async => ChartDto(
    expenseCents: 987654321098,
    incomeCents: 123456789876,
    transferCents: 0,
    categories: const <ChartCategoryDto>[],
    trend: Int64List(0),
    trendUnit: 1,
  );

  @override
  Future<MonthDetailDto> loadMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  }) async => MonthDetailDto(
    year: year,
    month: month,
    monthStartMs: startMs,
    monthEndMs: endMs,
    expenseCents: 987654321098,
    incomeCents: 123456789876,
    transferCents: 0,
    days: <DayGroupDto>[
      DayGroupDto(
        year: year,
        month: month,
        day: 1,
        weekdayIndex: 0,
        expenseCents: 987654321098,
        incomeCents: 123456789876,
        rows: <DetailDto>[
          _detail(id: 1),
          _detail(id: 2, detailType: 1, sign: '+'),
        ],
      ),
    ],
  );

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async => <int>[for (final _ in windows) 987654321098];

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) async => BudgetsPageDto(
    month: '2026-11',
    rows: <BudgetRowDto>[
      BudgetRowDto(
        id: 1,
        month: '2026-11',
        kind: 0,
        limitCents: 500000,
        spentCents: 987654321098,
        remainingCents: 500000 - 987654321098,
        overspent: true,
        classGroupId: 0,
        classCategoryId: 0,
        name: '超长总预算分组名称用于验证宽度',
      ),
    ],
    totalLimitCents: 500000,
    monthSpentCents: 987654321098,
    hasTotalBudget: true,
    groups: const <CategoryGroupDto>[],
    categories: const <CategoryDto>[],
  );

  @override
  Future<AccountsPageDto> loadAccounts({required int bookId}) async =>
      const AccountsPageDto(accounts: <AccountRowDto>[], netTotalCents: 0);

  @override
  Future<ReportDictionaries> loadDictionaries({required int bookId}) async =>
      const ReportDictionaries(groups: <int, String>{7: '超长分类分组名称用于验证布局溢出'});
}

class _FakePrefs implements ReportPreferencesSource {
  _FakePrefs(this.prefs);
  ReportPreferences prefs;

  @override
  Future<ReportPreferences> load() async => prefs;

  @override
  Future<void> save(ReportPreferences next) async {
    prefs = next;
  }
}

class _FakeCreateSource implements CreateDataSource {
  final Map<String, String> configs = <String, String>{};

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #openDatabase:
        return Future<AppInfo>.value(_info);
      case #switchToBook:
        return Future<AppInfo>.value(_info);
      case #loadBooks:
        return Future<List<BookDto>>.value(const <BookDto>[
          BookDto(
            id: 1,
            name: '合成账本名称很长用于验证溢出',
            currencyId: 0,
            currencyCode: 'CNY',
            monthStart: 1,
            icon: '',
            isCurrent: true,
            displayCurrencyCode: 'CNY',
            displayCurrencySymbol: '¥',
            displayCurrencyDecimals: 2,
            currencyAudit: 0,
            legacyAuditReadOnly: false,
          ),
        ]);
      case #loadMembers:
        return Future<List<MemberDto>>.value(const <MemberDto>[]);
      case #loadRecentRemarks:
        return Future<List<String>>.value(const <String>['超长常用备注文本']);
      case #loadAccounts:
        return Future<List<AccountDto>>.value(const <AccountDto>[
          AccountDto(id: 1, name: '超长账户名称用于验证溢出', kind: 0, balanceCents: 0),
          AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 0),
        ]);
      case #loadGroups:
        final type = invocation.namedArguments[#detailType] as int;
        return Future<List<CategoryGroupDto>>.value(<CategoryGroupDto>[
          CategoryGroupDto(id: 10, name: '长分类组$type', detailType: type),
        ]);
      case #loadCategoryTree:
        final type = invocation.namedArguments[#storageType] as int;
        return Future<List<CategoryGroupTreeDto>>.value(<CategoryGroupTreeDto>[
          CategoryGroupTreeDto(
            id: 10,
            name: '超长分类组名称用于验证溢出',
            detailType: type,
            categories: <CategoryDto>[
              for (var i = 0; i < 12; i++)
                CategoryDto(id: 100 + i, groupId: 10, name: '超长分类名称$i用于验证溢出'),
            ],
          ),
        ]);
      case #loadCategoriesByGroup:
        return Future<List<CategoryDto>>.value(<CategoryDto>[
          for (var i = 0; i < 12; i++)
            CategoryDto(id: 100 + i, groupId: 10, name: '超长分类名称$i用于验证溢出'),
        ]);
      case #loadCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
      case #loadConfig:
        final key = invocation.namedArguments[#key] as String;
        return Future<String>.value(configs[key] ?? '');
      case #loadTemplates:
        return Future<List<TemplateDto>>.value(const <TemplateDto>[]);
      case #saveConfig:
        final key = invocation.namedArguments[#key] as String;
        final value = invocation.namedArguments[#value] as String;
        configs[key] = value;
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

const AutoSettingsDto _autoSettings = AutoSettingsDto(
  targetBookDeleted: false,
  targetBookName: '',
  enabled: true,
  notify: true,
  bookId: 1,
  defaultAccountId: 1,
  disabledApps: <String>[],
  todayCount: 123,
  monthCount: 456,
  totalCount: 789,
  draftMode: true,
);

AutoBookkeepingView _autoView() => AutoBookkeepingView(
  settings: _autoSettings,
  apps: const <AutoAppDto>[
    AutoAppDto(
      key: 'alipay',
      pkgs: <String>['com.eg.android.AlipayGphone'],
      enabled: true,
    ),
    AutoAppDto(key: 'wechat', pkgs: <String>['com.tencent.mm'], enabled: true),
  ],
  drafts: <AutoDraftDto>[
    for (var i = 0; i < 4; i++)
      AutoDraftDto(
        id: i + 1,
        pkg: 'com.eg.android.AlipayGphone',
        kind: 0,
        amountCents: 987654321098,
        timeMs: 1700000000000,
        accountName: '超长账户名称用于验证极端宽度下不溢出',
        targetName: '',
        categoryName: '超长分类名称用于验证极端宽度下不溢出',
        note: '超长自动记账草稿备注文本用于验证极端宽度下不溢出',
        createdMs: 1700000000000,
      ),
  ],
  saved: <DetailDto>[
    _detail(id: 1),
    _detail(id: 2, detailType: 1, sign: '+'),
  ],
  books: const <BookDto>[
    BookDto(
      id: 1,
      name: '超长账本名称用于验证自动记账目标行溢出',
      currencyId: 0,
      currencyCode: 'CNY',
      monthStart: 1,
      icon: '',
      isCurrent: true,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    ),
  ],
  accounts: const <AccountDto>[
    AccountDto(id: 1, name: '超长账户名称用于验证极端宽度下不溢出', kind: 0, balanceCents: 0),
  ],
  accessibilityEnabled: true,
  notificationListenerEnabled: true,
  notificationListenerConnected: true,
  entryEnabled: true,
  paused: false,
  notificationPermissionGranted: true,
  keepaliveChannelEnabled: true,
  enabled: true,
  draftMode: true,
  notify: true,
  nonRmbBook: true,
  busy: false,
  onToggleEntry: (_) {},
  onToggleEnabled: (_) {},
  onTogglePaused: (_) {},
  onToggleDraftMode: (_) {},
  onToggleNotify: (_) {},
  onToggleApp: (String _, bool _) {},
  onOpenAccessibility: () {},
  onOpenNotificationSettings: () {},
  onOpenDiagnostics: () {},
  onOpenNotificationListener: () {},
  onRefresh: () {},
  onPreview: () {},
  onPickBook: () {},
  onPickAccount: () {},
  onConfirmDraft: (_) {},
  onDiscardDraft: (_) {},
  onOpenSaved: (_) {},
  onOpenRules: () {},
);

class _FeeApi extends FakeFxApi {
  _FeeApi({super.currencies, super.books});

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiGetCreditFee:
        return Future<CreditFeeDto?>.value(
          const CreditFeeDto(
            id: 1,
            accountId: 2,
            feeType: 1,
            valueCount: 6,
            valueCents: 0,
            startMs: 0,
          ),
        );
      case #crateApiCreditFeeProgress:
        return Future<CreditFeeProgressDto>.value(
          const CreditFeeProgressDto(
            feeType: 1,
            current: 2,
            target: 6,
            met: false,
          ),
        );
      case #crateApiListImportBatches:
        return Future<List<ImportBatchDto>>.value(const <ImportBatchDto>[
          ImportBatchDto(
            id: 1,
            source: 'csv',
            fileName:
                'very-long-import-file-name-for-narrow-english-screen.csv',
            createdMs: 1764000000000,
            total: 120,
            imported: 118,
            skipped: 2,
            status: 1,
          ),
          ImportBatchDto(
            id: 2,
            source: 'xxjz-lch',
            fileName: '',
            createdMs: 1764000000000,
            total: 2,
            imported: 1,
            skipped: 1,
            status: 2,
          ),
        ]);
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

class _OverflowPasswordStore implements BackupPasswordStore {
  const _OverflowPasswordStore();

  @override
  Future<BackupPasswordStatus> status() async =>
      const BackupPasswordStatus(has: false);

  @override
  Future<bool> setPassword(String password) async => true;

  @override
  Future<String?> getPassword() async => null;

  @override
  Future<bool> clearPassword() async => true;
}

RecycleDto _overflowRecycle() => RecycleDto(
  details: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 0,
      id: 1,
      title: 'Very long expense category name for narrow English layout',
      amountText: '-123,456.78',
      timeMs: 1764000000000,
      detailType: 0,
      remark:
          'A very long synthetic note used to verify narrow-screen overflow',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  accounts: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 1,
      id: 2,
      title: 'Long deleted account name for overflow verification',
      amountText: '987,654.32',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  groups: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 2,
      id: 3,
      title: 'Long deleted category group name for overflow verification',
      amountText: '',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  categories: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 3,
      id: 4,
      title: 'Long deleted subcategory name for overflow verification',
      amountText: '',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  books: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 4,
      id: 5,
      title: 'Long deleted book name for overflow verification',
      amountText: '',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 5,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  budgetGroups: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 5,
      id: 6,
      title: 'Long deleted budget group name for overflow verification',
      amountText: '',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  budgets: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 6,
      id: 7,
      title: '2026-12 long deleted budget name for overflow verification',
      amountText: '123,456.78',
      timeMs: 0,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
  cycles: <RecycleRowDto>[
    const RecycleRowDto(
      tab: 7,
      id: 8,
      title: 'Long deleted recurring entry name for overflow verification',
      amountText: '123,456.78',
      timeMs: 1764000000000,
      detailType: 0,
      remark: '',
      kind: 0,
      monthStart: 0,
      isPause: false,
      period: 0,
      imported: false,
    ),
  ],
);

BackupFileDto _overflowBackupFile() => const BackupFileDto(
  path: '/tmp/backups/rstar-2026-11-30-very-long-backup-name.db',
  name: 'rstar-2026-11-30-very-long-backup-name-for-narrow-screen.db',
  sizeBytes: 12345678,
  createdMs: 1764000000000,
  detailCount: 128,
  amountSumCents: -123456789,
  schemaVersion: 1,
  valid: true,
  legacy: false,
);

RstarFileInfo _overflowBundle() => const RstarFileInfo(
  path: '/tmp/backups/rstar-2026-11-30-very-long-bundle-name.rstar',
  name: 'rstar-2026-11-30-very-long-bundle-name.rstar',
  sizeBytes: 3456789,
  createdMs: 1764000000000,
  encrypted: true,
);

BackupSnapshot _overflowBackupSnapshot() => BackupSnapshot(
  dir: '/tmp/backups',
  legacyDir: '',
  files: <BackupFileDto>[_overflowBackupFile()],
  auto: true,
  intervalHours: 72,
  keep: 5,
  lastMs: 1764000000000,
  bundles: <RstarFileInfo>[_overflowBundle()],
  hasPassword: true,
);

CloudSnapshot _overflowCloudSnapshot() => CloudSnapshot(
  connected: true,
  files: <AlipanFile>[
    AlipanFile(
      fileId: 'f1',
      name: 'rstar-2026-11-30-very-long-cloud-backup-name.db',
      size: 12345678,
      createdAt: '2026-11-30 10:00',
    ),
  ],
  auto: true,
  keep: 5,
  localFiles: <BackupFileDto>[_overflowBackupFile()],
  localLastMs: 1764000000000,
  configured: true,
  uploadMode: kAlipanUploadInstant,
  bundles: <RstarFileInfo>[_overflowBundle()],
  hasPassword: true,
  latestBundleMs: 1764000000000,
);

AccountRowDto _creditAccount() => const AccountRowDto(
  id: 2,
  name: '超长信用卡账户名称用于验证年费 Sheet 标题不溢出',
  kind: 2,
  balanceCents: -987654321098,
  limitCents: 999999999999,
  maxLimitCents: 999999999999,
  cardNum: '6222000000000000000',
  icon: '',
  expireDateMs: 0,
  sharedLimitGroup: '超长共享额度组名称用于验证极端宽度',
  billingDayMode: 0,
  includeInNet: true,
  billingDate: 5,
  repayDate: 25,
  repayDayType: 0,
  hideType: 0,
  sort: 0,
  currencyId: 0,
  checked: false,
);

HomeSnapshot _homeSnapshot({bool empty = false}) {
  final now = DateTime.now();
  final monthStart = DateTime(now.year, now.month).millisecondsSinceEpoch;
  final monthEnd = DateTime(now.year, now.month + 1).millisecondsSinceEpoch;
  return HomeSnapshot(
    summary: HomeSummary(
      todayExpenseCents: empty ? 0 : 987654321098,
      todayIncomeCents: empty ? 0 : 123456789012,
      monthExpenseCents: empty ? 0 : 987654321098,
      monthIncomeCents: empty ? 0 : 123456789012,
      monthTransferCents: 0,
      monthStartMs: monthStart,
      monthEndMs: monthEnd,
    ),
    month: MonthDetailDto(
      year: now.year,
      month: now.month,
      monthStartMs: monthStart,
      monthEndMs: monthEnd,
      expenseCents: empty ? 0 : 987654321098,
      incomeCents: empty ? 0 : 123456789012,
      transferCents: 0,
      days: empty
          ? const <DayGroupDto>[]
          : <DayGroupDto>[
              DayGroupDto(
                year: now.year,
                month: now.month,
                day: now.day,
                weekdayIndex: 0,
                expenseCents: 987654321098,
                incomeCents: 0,
                rows: <DetailDto>[_detail(id: 1)],
              ),
            ],
    ),
    budgets: BudgetsPageDto(
      month: '${now.year}-${now.month.toString().padLeft(2, '0')}',
      rows: empty
          ? const <BudgetRowDto>[]
          : <BudgetRowDto>[
              BudgetRowDto(
                id: 1,
                month: '2026-11',
                kind: 0,
                limitCents: 500000,
                spentCents: 987654321098,
                remainingCents: 500000 - 987654321098,
                overspent: true,
                classGroupId: 0,
                classCategoryId: 0,
                name: '超长总预算分组名称用于验证宽度',
              ),
            ],
      totalLimitCents: empty ? 0 : 500000,
      monthSpentCents: empty ? 0 : 987654321098,
      hasTotalBudget: !empty,
      groups: const <CategoryGroupDto>[],
      categories: const <CategoryDto>[],
    ),
    showQuickMigratedHint: empty,
  );
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('首页', () {
    testWidgets('320×640 @2.0x 首页（预算超支/快捷入口/最近记录）不溢出', (tester) async {
      _set320(tester);
      final now = DateTime.now();
      final snapshot = HomeSnapshot(
        summary: HomeSummary(
          todayExpenseCents: 987654321098,
          todayIncomeCents: 123456789012,
          monthExpenseCents: 987654321098,
          monthIncomeCents: 123456789012,
          monthTransferCents: 0,
          monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
          monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
        ),
        month: MonthDetailDto(
          year: now.year,
          month: now.month,
          monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
          monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
          expenseCents: 987654321098,
          incomeCents: 123456789012,
          transferCents: 0,
          days: <DayGroupDto>[
            DayGroupDto(
              year: now.year,
              month: now.month,
              day: now.day,
              weekdayIndex: 0,
              expenseCents: 987654321098,
              incomeCents: 0,
              rows: <DetailDto>[_detail(id: 1)],
            ),
          ],
        ),
        budgets: BudgetsPageDto(
          month: '${now.year}-${now.month.toString().padLeft(2, '0')}',
          rows: <BudgetRowDto>[
            BudgetRowDto(
              id: 1,
              month: '2026-11',
              kind: 0,
              limitCents: 500000,
              spentCents: 987654321098,
              remainingCents: 500000 - 987654321098,
              overspent: true,
              classGroupId: 0,
              classCategoryId: 0,
              name: '超长总预算分组名称用于验证宽度',
            ),
          ],
          totalLimitCents: 500000,
          monthSpentCents: 987654321098,
          hasTotalBudget: true,
          groups: const <CategoryGroupDto>[],
          categories: const <CategoryDto>[],
        ),
      );
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => snapshot,
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '首页');
    });

    testWidgets('320×640 @2.0x 首页空态（本月还没有记录）不溢出', (tester) async {
      _set320(tester);
      final now = DateTime.now();
      final snapshot = HomeSnapshot(
        summary: HomeSummary(
          todayExpenseCents: 0,
          todayIncomeCents: 0,
          monthExpenseCents: 0,
          monthIncomeCents: 0,
          monthTransferCents: 0,
          monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
          monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
        ),
        month: MonthDetailDto(
          year: now.year,
          month: now.month,
          monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
          monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
          expenseCents: 0,
          incomeCents: 0,
          transferCents: 0,
          days: const <DayGroupDto>[],
        ),
        budgets: const BudgetsPageDto(
          month: '2026-11',
          rows: <BudgetRowDto>[],
          totalLimitCents: 0,
          monthSpentCents: 0,
          hasTotalBudget: false,
          groups: <CategoryGroupDto>[],
          categories: <CategoryDto>[],
        ),
        showQuickMigratedHint: true,
      );
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => snapshot,
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '首页空态');
    });
  });

  testWidgets('320×640 @2.0x 记一笔页不溢出', (tester) async {
    _set320(tester);
    await tester.pumpWidget(_app(CreatePage(dataSource: _FakeCreateSource())));
    await _scrollThrough(tester, reason: '记一笔');
  });

  testWidgets('320×640 @2.0x 记一笔页日期时间滚轮不溢出、按钮可点', (tester) async {
    _set320(tester);
    await tester.pumpWidget(_app(CreatePage(dataSource: _FakeCreateSource())));
    await tester.pumpAndSettle();
    const RstarStringsZh zh = RstarStringsZh();
    final timeLabel = find.text(zh.timeLabel);
    await tester.ensureVisible(timeLabel);
    await tester.pumpAndSettle();
    await tester.tap(timeLabel);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')).hitTestable(),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  group('设置与表单', () {
    testWidgets('320×640 @2.0x GroupedListTile 多控件尾部不被 48% 限宽挤压', (
      tester,
    ) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ListView(
              children: <Widget>[
                GroupedListTile(
                  key: const Key('multi-trailing'),
                  icon: Icons.grid_view_outlined,
                  title: '常用分类数量',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        tooltip: '减少',
                        onPressed: () {},
                        icon: const Icon(Icons.remove_circle_outline),
                      ),
                      const Text('50 个'),
                      IconButton(
                        tooltip: '增加',
                        onPressed: () {},
                        icon: const Icon(Icons.add_circle_outline),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '多控件尾部');
    });

    testWidgets('320×640 @2.0x 记账设置页（多控件尾部/常用备注）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          CreateSettingsPage(
            bookId: 1,
            loadAccounts: (_) async => <AccountRowDto>[_creditAccount()],
            loadConfig: (String key) async =>
                key == kCreateCommonCategoryCountKey
                ? '12'
                : key == kCreateCommonRemarksKey
                ? '["超长常用备注文本用于验证窄屏大字号下不溢出","第二条常用备注"]'
                : '',
            saveConfig: (_, _) async {},
          ),
        ),
      );
      await _scrollThrough(tester, reason: '记账设置页');
    });

    testWidgets('320×640 @2.0x 首页设置页（两位数步进/快捷入口）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          HomeSettingsPage(
            load: () async => const HomePrefs(recentDays: 5, recentLimit: 50),
            save: (_) async {},
          ),
        ),
      );
      await _scrollThrough(tester, reason: '首页设置页');
    });

    testWidgets('320×640 @2.0x 账户编辑表单（保存/删除按钮）不溢出', (tester) async {
      _set320(tester);
      await _openSheet(
        tester,
        (_) => AccountFormSheet(
          bookId: 1,
          edit: _creditAccount(),
          save: (_) async {},
        ),
      );
      await _scrollThrough(tester, reason: '账户编辑表单');
    });

    testWidgets('320×640 @2.0x 分类编辑表单（图标/颜色网格）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          CategoriesPage(
            load: (_) async => (
              info: _info,
              tree: const <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 10,
                  name: '餐饮',
                  detailType: 0,
                  categories: <CategoryDto>[
                    CategoryDto(id: 100, groupId: 10, name: '午餐'),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('午餐'));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '分类编辑表单');
    });

    testWidgets('320×640 @2.0x 分类组编辑表单不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          CategoriesPage(
            load: (_) async => (
              info: _info,
              tree: const <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 10,
                  name: '餐饮',
                  detailType: 0,
                  categories: <CategoryDto>[
                    CategoryDto(id: 100, groupId: 10, name: '午餐'),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('餐饮'));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('餐饮'));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '分类组编辑表单');
    });

    testWidgets('320×640 @2.0x 预算表单（分组胶囊/保存按钮）不溢出', (tester) async {
      _set320(tester);
      await _openSheet(
        tester,
        (_) => buildBudgetFormSheetForTest(
          initialKind: 1,
          monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
          monthText: '2026-03',
          groups: const <CategoryGroupDto>[
            CategoryGroupDto(
              id: 10,
              name: '超长分类分组名称用于验证预算表单窄屏大字号不溢出',
              detailType: 0,
            ),
          ],
          categories: const <CategoryDto>[],
        ),
      );
      await _scrollThrough(tester, reason: '预算表单');
    });

    testWidgets('320×640 @2.0x 账本表单（封面/图标/币种）不溢出', (tester) async {
      _set320(tester);
      await _openSheet(
        tester,
        (_) => BookFormSheet(
          currencies: <CurrencyDto>[
            makeCny(),
            makeCurrency(
              id: 1,
              code: 'USD',
              name: '美元超长名称用于验证账本表单窄屏大字号不溢出',
              symbol: r'US$',
              rateE8: 712340000,
            ),
          ],
        ),
      );
      await _scrollThrough(tester, reason: '账本表单');
    });

    testWidgets('320×640 @2.0x 周期表单不溢出', (tester) async {
      _set320(tester);
      const page = CyclesPageDto(
        rows: <CycleRowDto>[],
        accounts: <AccountDto>[
          AccountDto(
            id: 1,
            name: '超长账户名称用于验证周期表单窄屏大字号不溢出',
            kind: 0,
            balanceCents: 0,
          ),
        ],
      );
      await tester.pumpWidget(_app(CyclesPage(loadPage: () async => page)));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '周期表单');
    });
  });

  group('报表', () {
    testWidgets('320×640 @2.0x 页内报表（预算底栏/收支对比）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ChartsPage(
              embedded: true,
              loader: _FakeReportLoader(),
              prefsSource: _FakePrefs(const ReportPreferences()),
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '报表');
    });

    testWidgets('320×640 @2.0x 独立 /charts AppBar 不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        _app(
          ChartsPage(
            embedded: false,
            loader: _FakeReportLoader(),
            prefsSource: _FakePrefs(const ReportPreferences()),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '独立报表');
      expect(find.byType(AppBar), findsOneWidget);
    });
  });

  testWidgets('320×640 @2.0x 多账本大金额对比卡（已选两本）不溢出', (tester) async {
    _set320(tester);
    const book2 = BookDto(
      id: 2,
      name: '账本二',
      currencyId: 0,
      currencyCode: 'CNY',
      monthStart: 1,
      icon: '',
      isCurrent: false,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    );
    const book3 = BookDto(
      id: 3,
      name: '账本三',
      currencyId: 0,
      currencyCode: 'CNY',
      monthStart: 1,
      icon: '',
      isCurrent: false,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
    );
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ChartsPage(
            embedded: true,
            loader: _FakeReportLoader(),
            prefsSource: _FakePrefs(const ReportPreferences()),
            booksLoader: () async => const <BookDto>[book2, book3],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('选择账本'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('选择账本'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(book2.name).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(book3.name).last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text(book2.name), findsOneWidget);
    expect(find.text(book3.name), findsOneWidget);
    await _scrollThrough(tester, reason: '多账本对比卡');
  });

  testWidgets('320×640 @2.0x 账户页不溢出', (tester) async {
    _set320(tester);
    final page = AccountsPageDto(
      accounts: <AccountRowDto>[
        const AccountRowDto(
          id: 1,
          name: '超长现金账户名称用于验证极端宽度下不溢出',
          kind: 0,
          balanceCents: 987654321098,
          limitCents: 0,
          maxLimitCents: 0,
          cardNum: '',
          icon: '',
          expireDateMs: 0,
          sharedLimitGroup: '超长共享额度组名称用于验证极端宽度',
          billingDayMode: 0,
          includeInNet: true,
          billingDate: 0,
          repayDate: 0,
          repayDayType: 0,
          hideType: 0,
          sort: 0,
          currencyId: 0,
          checked: false,
        ),
        _creditAccount(),
      ],
      netTotalCents: 987654321098,
    );
    await tester.pumpWidget(
      _app(
        AccountsPage(
          loadSnapshot: () async => AccountsSnapshot(
            page: page,
            hideAmount: false,
            collapsed: const <int>{},
            info: _info,
            sharedLimits: const <SharedLimitDto>[
              SharedLimitDto(
                groupName: '超长共享额度组名称用于验证极端宽度',
                limitCents: 999999999999,
                usedCents: 987654321098,
                accountCount: 2,
              ),
            ],
          ),
        ),
      ),
    );
    await _scrollThrough(tester, reason: '账户页');
    // 账户组在 CustomScrollView 的懒加载 sliver 里；_scrollThrough 会回到顶部，
    // 320×640 @2.0x 下组卡此时不在视口内会被回收，滚到组卡后再断言槽宽。
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).first,
    );
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pump();
    final accountSlots = tester
        .widgetList<TrailingAmountColumn>(find.byType(TrailingAmountColumn))
        .toList();
    expect(accountSlots, isNotEmpty);
    for (final slot in accountSlots) {
      expect(slot.width, inInclusiveRange(88, 100));
    }
  });

  testWidgets('320×640 @2.0x 筛选页（日期行/限额行/PillChip）不溢出', (tester) async {
    _set320(tester);
    await tester.pumpWidget(
      _app(
        SearchFilterPage(
          initial: const SearchFilterResult(
            filter: SearchFilterDto(
              minCents: 123456789012,
              maxCents: 987654321098,
              startMs: 0,
              endMs: 0,
              groupId: 0,
              categoryId: 0,
              accountId: 0,
              currencyId: -1,
              bxState: -1,
              hasPhoto: false,
              hasRefund: false,
              hasPreferential: false,
              notIncludeOnly: false,
              sortByAmount: 0,
            ),
            bookId: 1,
            bookName: '合成账本名称很长用于验证溢出',
          ),
          loadData: (int bookId, String bookName) async =>
              const SearchFilterData(
                accounts: <AccountDto>[
                  AccountDto(
                    id: 1,
                    name: '超长账户名称用于验证溢出',
                    kind: 0,
                    balanceCents: 0,
                  ),
                ],
              ),
          loadCount: (int bookId, SearchFilterDto filter) async => 123,
        ),
      ),
    );
    await _scrollThrough(tester, reason: '筛选页');
  });

  testWidgets('320×640 @2.0x 搜索页不溢出', (tester) async {
    _set320(tester);
    await tester.pumpWidget(
      _app(
        SearchPage(
          initialInfo: _info,
          loadPage:
              (
                int bookId,
                String keyword,
                SearchFilterDto filter,
                int limit,
                int offset,
              ) async => SearchPageDto(
                rows: <DetailDto>[_detail(id: 1)],
                hasMore: false,
                totalCount: 37,
                expenseCents: 987654321098,
                incomeCents: 123456789012,
                matchedNetCents: 0,
              ),
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, '关键字');
    await tester.pump(const Duration(milliseconds: 300));
    await _scrollThrough(tester, reason: '搜索页');
    final searchRows = tester
        .widgetList<DetailListRow>(find.byType(DetailListRow))
        .toList();
    expect(searchRows, isNotEmpty);
    for (final row in searchRows) {
      expect(row.amountColumnWidth, isNotNull);
      expect(row.amountColumnWidth, inInclusiveRange(88, 100));
    }
    final searchSlots = tester
        .widgetList<TrailingAmountColumn>(find.byType(TrailingAmountColumn))
        .toList();
    expect(searchSlots, isNotEmpty);
    for (final slot in searchSlots) {
      expect(slot.width, closeTo(searchRows.first.amountColumnWidth!, 0.001));
    }
  });

  testWidgets('320×640 @2.0x 预算页不溢出', (tester) async {
    _set320(tester);
    final now = DateTime.now();
    final dto = BudgetsPageDto(
      month: '${now.year}-${now.month.toString().padLeft(2, '0')}',
      rows: <BudgetRowDto>[
        BudgetRowDto(
          id: 1,
          month: '2026-11',
          kind: 0,
          limitCents: 500000,
          spentCents: 987654321098,
          remainingCents: 500000 - 987654321098,
          overspent: true,
          classGroupId: 0,
          classCategoryId: 0,
          name: '超长总预算分组名称用于验证宽度',
        ),
        BudgetRowDto(
          id: 2,
          month: '2026-11',
          kind: 1,
          limitCents: 500000,
          spentCents: 987654321098,
          remainingCents: 500000 - 987654321098,
          overspent: true,
          classGroupId: 10,
          classCategoryId: 101,
          name: '超长分类预算名称用于验证极端宽度下不溢出',
        ),
      ],
      totalLimitCents: 500000,
      monthSpentCents: 987654321098,
      hasTotalBudget: true,
      groups: const <CategoryGroupDto>[],
      categories: const <CategoryDto>[],
    );
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: BudgetsView(
            page: dto,
            monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
            monthEndMs: DateTime(
              now.year,
              now.month + 1,
            ).millisecondsSinceEpoch,
            now: now,
            onSetBudget: () {},
            onEditTotal: (_) {},
            onAddCategory: () {},
            onOpenRow: (_) {},
          ),
        ),
      ),
    );
    await _scrollThrough(tester, reason: '预算页');
  });

  testWidgets('320×640 @2.0x 周期页不溢出', (tester) async {
    _set320(tester);
    final nextMs = DateTime(2026, 3, 15, 9).millisecondsSinceEpoch;
    final page = CyclesPageDto(
      rows: <CycleRowDto>[
        CycleRowDto(
          id: 1,
          name: '超长周期账单名称用于验证极端宽度下不溢出',
          detailType: 0,
          amountCents: 987654321098,
          period: 2,
          workday: 0,
          cycleType: 0,
          sort: 0,
          isError: false,
          errorMsg: '',
          planId: 0,
          planSeq: 0,
          planKind: 0,
          familyTargetCents: 0,
          familyFromAccountId: 0,
          num: 1,
          nextCreateMs: nextMs,
          startMs: nextMs,
          endMs: 0,
          isPause: false,
          imported: false,
          accountId: 1,
          groupId: 1,
          categoryId: 1,
          remark: '超长周期备注文本用于验证极端宽度下不溢出',
          endMode: 0,
          addCount: 0,
          executeCount: 0,
        ),
      ],
      accounts: const <AccountDto>[
        AccountDto(id: 1, name: '超长账户名称用于验证溢出', kind: 0, balanceCents: 0),
      ],
    );
    await tester.pumpWidget(_app(CyclesPage(loadPage: () async => page)));
    await _scrollThrough(tester, reason: '周期页');
  });

  testWidgets('320×640 @2.0x 自动记账页不溢出', (tester) async {
    _set320(tester);
    await tester.pumpWidget(_app(_autoView()));
    await _scrollThrough(tester, reason: '自动记账页');
  });

  testWidgets('320×640 @2.0x 币种滚轮选择器不溢出', (tester) async {
    _set320(tester);
    final currencies = <CurrencyDto>[
      makeCny(),
      makeCurrency(
        id: 1,
        code: 'USD',
        name: '美元超长名称用于验证极端宽度下不溢出',
        symbol: r'US$',
        rateE8: 712340000,
      ),
      makeCurrency(
        id: 2,
        code: 'JPY',
        name: '日元超长名称用于验证极端宽度下不溢出',
        symbol: '¥',
        decimals: 0,
      ),
    ];
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: CurrencyWheelPicker(
            currencies: currencies,
            selectedId: 1,
            mainCurrencyId: 0,
            recentIds: const <int>[2],
            notice: '超长提示文本用于验证币种滚轮的顶部提示区域在窄屏大字号下不溢出',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '币种滚轮');
  });

  group('英文全核心页（WP-15 B03）', () {
    Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
    const RstarStringsEn en = RstarStringsEn();

    testWidgets('320×640 @2.0x 首页（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => _homeSnapshot(),
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文首页');
    });

    testWidgets('320×640 @2.0x 首页空态（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => _homeSnapshot(empty: true),
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文首页空态');
    });

    testWidgets('320×640 @2.0x 记一笔页（英文）不溢出，键盘确认/再记可缩放', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(CreatePage(dataSource: _FakeCreateSource())),
      );
      await _scrollThrough(tester, reason: '英文记一笔');
      final keyPad = find.byType(KeyPad);
      expect(keyPad, findsOneWidget);
      expect(
        find.descendant(of: keyPad, matching: find.byType(FittedBox)),
        findsAtLeastNWidgets(2),
      );
      expect(find.text(en.confirm), findsWidgets);
      expect(find.text(en.keyAgain), findsWidgets);
    });

    testWidgets('320×640 @2.0x 记一笔页日期时间滚轮（英文）不溢出、无 AM/PM', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(CreatePage(dataSource: _FakeCreateSource())),
      );
      await tester.pumpAndSettle();
      final timeLabel = find.text(en.timeLabel);
      await tester.ensureVisible(timeLabel);
      await tester.pumpAndSettle();
      await tester.tap(timeLabel);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
        findsOneWidget,
      );
      expect(find.textContaining(RegExp(r'AM|PM|上午|下午')), findsNothing);
      expect(tester.takeException(), isNull);
      expect(
        find
            .byKey(const ValueKey<String>('dateTimeWheel.confirm'))
            .hitTestable(),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('320×640 @2.0x 键盘长英文标签（Save and add another）缩放不溢出', (
      tester,
    ) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: Column(
              children: <Widget>[
                const Expanded(child: SizedBox.shrink()),
                KeyPad(
                  againLabel: 'Save and add another',
                  saveLabel: 'Save and add another',
                  onDigit: (int _) {},
                  onBackspace: () {},
                  onSave: () {},
                  onSaveAndAgain: () {},
                ),
                KeyPad(
                  mode: KeyPadMode.compact,
                  againLabel: 'Again',
                  saveLabel: 'Save and add another',
                  onDigit: (int _) {},
                  onBackspace: () {},
                  onCollapse: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byType(KeyPad),
          matching: find.byType(FittedBox),
        ),
        findsAtLeastNWidgets(3),
      );
    });

    testWidgets('320×640 @2.0x 设置页与语言弹层（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(appEn(const SettingsPage(showUnfinished: false)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '英文设置页');
      await tester.scrollUntilVisible(
        find.byKey(settingsLanguageEntryKey),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Follow system'), findsOneWidget);
      await tester.tap(find.byKey(settingsLanguageEntryKey));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '英文语言弹层');
      expect(find.text('Chinese (Simplified)'), findsOneWidget);
      expect(find.text('English'), findsOneWidget);
      expect(find.textContaining('Android 13'), findsOneWidget);
      await _scrollThrough(tester, reason: '英文语言弹层');
    });

    testWidgets('320×640 @2.0x 联网控制页（中英，开/关态）不溢出', (tester) async {
      _set320(tester);
      Widget pageZh() => _app(
        NetworkControlPage(
          readHolidayOnline: (String _) async => '1',
          writeHolidayOnline: (String _, String _) async {},
        ),
      );
      Widget pageEn() => appEn(
        NetworkControlPage(
          readHolidayOnline: (String _) async => '1',
          writeHolidayOnline: (String _, String _) async {},
        ),
      );

      await tester.pumpWidget(pageZh());
      await _scrollThrough(tester, reason: '联网控制中文开');
      await tester.pumpWidget(pageEn());
      await _scrollThrough(tester, reason: '联网控制英文开');

      // 关态有补充说明与原因提示，文字更长，也要零溢出。
      NetworkGate.instance.overrideForTest(enabled: false);
      await tester.pump();
      await _scrollThrough(tester, reason: '联网控制英文关');
      await tester.pumpWidget(pageZh());
      await _scrollThrough(tester, reason: '联网控制中文关');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('320×640 @2.0x 记账设置页/首页设置页（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          CreateSettingsPage(
            bookId: 1,
            loadAccounts: (_) async => <AccountRowDto>[_creditAccount()],
            loadConfig: (String key) async =>
                key == kCreateCommonCategoryCountKey
                ? '12'
                : key == kCreateCommonRemarksKey
                ? '["Long common note used to verify narrow-screen overflow","second note"]'
                : '',
            saveConfig: (_, _) async {},
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文记账设置页');

      await tester.pumpWidget(
        appEn(
          HomeSettingsPage(
            load: () async => const HomePrefs(recentDays: 5, recentLimit: 50),
            save: (_) async {},
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文首页设置页');
    });

    testWidgets('320×640 @2.0x 分类/账户/预算/账本表单（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          CategoriesPage(
            load: (_) async => (
              info: _info,
              tree: const <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 10,
                  name: 'Food and dining out with a very long group name',
                  detailType: 0,
                  categories: <CategoryDto>[
                    CategoryDto(id: 100, groupId: 10, name: 'Lunch'),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lunch'));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文分类编辑表单');

      await _openSheet(
        tester,
        (_) => AccountFormSheet(
          bookId: 1,
          edit: _creditAccount(),
          save: (_) async {},
        ),
      );
      await _scrollThrough(tester, reason: '英文账户编辑表单');

      await _openSheet(
        tester,
        (_) => buildBudgetFormSheetForTest(
          initialKind: 1,
          monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
          monthText: '2026-03',
          groups: const <CategoryGroupDto>[
            CategoryGroupDto(
              id: 10,
              name: 'Long category group name used for budget form overflow',
              detailType: 0,
            ),
          ],
          categories: const <CategoryDto>[],
        ),
      );
      await _scrollThrough(tester, reason: '英文预算表单');

      await _openSheet(
        tester,
        (_) => BookFormSheet(
          currencies: <CurrencyDto>[
            makeCny(),
            makeCurrency(
              id: 1,
              code: 'USD',
              name: 'US Dollar with a very long currency name for overflow',
              symbol: r'US$',
              rateE8: 712340000,
            ),
          ],
        ),
      );
      await _scrollThrough(tester, reason: '英文账本表单');
    });

    testWidgets('320×640 @2.0x 报表页（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: ChartsPage(
              embedded: true,
              loader: _FakeReportLoader(),
              prefsSource: _FakePrefs(const ReportPreferences()),
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文报表');

      await tester.pumpWidget(
        appEn(
          ChartsPage(
            embedded: false,
            loader: _FakeReportLoader(),
            prefsSource: _FakePrefs(const ReportPreferences()),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文独立报表');
      expect(find.byType(AppBar), findsOneWidget);
    });

    testWidgets('320×640 @2.0x 账户页/筛选页/搜索页（英文）不溢出', (tester) async {
      _set320(tester);
      await tester.pumpWidget(
        appEn(
          AccountsPage(
            loadSnapshot: () async => AccountsSnapshot(
              page: AccountsPageDto(
                accounts: <AccountRowDto>[
                  const AccountRowDto(
                    id: 1,
                    name: 'Long cash account name used to verify overflow',
                    kind: 0,
                    balanceCents: 987654321098,
                    limitCents: 0,
                    maxLimitCents: 0,
                    cardNum: '',
                    icon: '',
                    expireDateMs: 0,
                    sharedLimitGroup:
                        'Long shared limit group name for overflow',
                    billingDayMode: 0,
                    includeInNet: true,
                    billingDate: 0,
                    repayDate: 0,
                    repayDayType: 0,
                    hideType: 0,
                    sort: 0,
                    currencyId: 0,
                    checked: false,
                  ),
                  _creditAccount(),
                ],
                netTotalCents: 987654321098,
              ),
              hideAmount: false,
              collapsed: const <int>{},
              info: _info,
              sharedLimits: const <SharedLimitDto>[
                SharedLimitDto(
                  groupName: 'Long shared limit group name for overflow',
                  limitCents: 999999999999,
                  usedCents: 987654321098,
                  accountCount: 2,
                ),
              ],
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文账户页');

      await tester.pumpWidget(
        appEn(
          SearchFilterPage(
            initial: const SearchFilterResult(
              filter: SearchFilterDto(
                minCents: 123456789012,
                maxCents: 987654321098,
                startMs: 0,
                endMs: 0,
                groupId: 0,
                categoryId: 0,
                accountId: 0,
                currencyId: -1,
                bxState: -1,
                hasPhoto: false,
                hasRefund: false,
                hasPreferential: false,
                notIncludeOnly: false,
                sortByAmount: 0,
              ),
              bookId: 1,
              bookName: 'Synthetic book name long enough to verify overflow',
            ),
            loadData: (int bookId, String bookName) async =>
                const SearchFilterData(
                  accounts: <AccountDto>[
                    AccountDto(
                      id: 1,
                      name: 'Long account name used for overflow',
                      kind: 0,
                      balanceCents: 0,
                    ),
                  ],
                ),
            loadCount: (int bookId, SearchFilterDto filter) async => 123,
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文筛选页');

      await tester.pumpWidget(
        appEn(
          SearchPage(
            initialInfo: _info,
            loadPage:
                (
                  int bookId,
                  String keyword,
                  SearchFilterDto filter,
                  int limit,
                  int offset,
                ) async => SearchPageDto(
                  rows: <DetailDto>[_detail(id: 1)],
                  hasMore: false,
                  totalCount: 37,
                  expenseCents: 987654321098,
                  incomeCents: 123456789012,
                  matchedNetCents: 0,
                ),
          ),
        ),
      );
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, 'keyword');
      await tester.pump(const Duration(milliseconds: 300));
      await _scrollThrough(tester, reason: '英文搜索页');
    });

    testWidgets('320×640 @2.0x 预算/周期/自动记账/币种滚轮（英文）不溢出', (tester) async {
      _set320(tester);
      final now = DateTime.now();
      final dto = BudgetsPageDto(
        month: '${now.year}-${now.month.toString().padLeft(2, '0')}',
        rows: <BudgetRowDto>[
          BudgetRowDto(
            id: 1,
            month: '2026-11',
            kind: 0,
            limitCents: 500000,
            spentCents: 987654321098,
            remainingCents: 500000 - 987654321098,
            overspent: true,
            classGroupId: 0,
            classCategoryId: 0,
            name: 'Long total budget group name used to verify overflow',
          ),
          BudgetRowDto(
            id: 2,
            month: '2026-11',
            kind: 1,
            limitCents: 500000,
            spentCents: 987654321098,
            remainingCents: 500000 - 987654321098,
            overspent: true,
            classGroupId: 10,
            classCategoryId: 101,
            name: 'Long category budget name used to verify overflow',
          ),
        ],
        totalLimitCents: 500000,
        monthSpentCents: 987654321098,
        hasTotalBudget: true,
        groups: const <CategoryGroupDto>[],
        categories: const <CategoryDto>[],
      );
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: BudgetsView(
              page: dto,
              monthStartMs: DateTime(
                now.year,
                now.month,
              ).millisecondsSinceEpoch,
              monthEndMs: DateTime(
                now.year,
                now.month + 1,
              ).millisecondsSinceEpoch,
              now: now,
              onSetBudget: () {},
              onEditTotal: (_) {},
              onAddCategory: () {},
              onOpenRow: (_) {},
            ),
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文预算页');

      final nextMs = DateTime(2026, 3, 15, 9).millisecondsSinceEpoch;
      final cycles = CyclesPageDto(
        rows: <CycleRowDto>[
          CycleRowDto(
            id: 1,
            name: 'Long recurring bill name used to verify overflow',
            detailType: 0,
            amountCents: 987654321098,
            period: 2,
            workday: 0,
            cycleType: 0,
            sort: 0,
            isError: false,
            errorMsg: '',
            planId: 0,
            planSeq: 0,
            planKind: 0,
            familyTargetCents: 0,
            familyFromAccountId: 0,
            num: 1,
            nextCreateMs: nextMs,
            startMs: nextMs,
            endMs: 0,
            isPause: false,
            imported: false,
            accountId: 1,
            groupId: 1,
            categoryId: 1,
            remark: 'Long recurring remark used to verify overflow',
            endMode: 0,
            addCount: 0,
            executeCount: 0,
          ),
        ],
        accounts: const <AccountDto>[
          AccountDto(
            id: 1,
            name: 'Long account name used for overflow',
            kind: 0,
            balanceCents: 0,
          ),
        ],
      );
      await tester.pumpWidget(appEn(CyclesPage(loadPage: () async => cycles)));
      await _scrollThrough(tester, reason: '英文周期页');
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文周期表单');

      await tester.pumpWidget(appEn(_autoView()));
      await _scrollThrough(tester, reason: '英文自动记账页');

      final currencies = <CurrencyDto>[
        makeCny(),
        makeCurrency(
          id: 1,
          code: 'USD',
          name: 'US Dollar with a very long name used to verify overflow',
          symbol: r'US$',
          rateE8: 712340000,
        ),
        makeCurrency(
          id: 2,
          code: 'JPY',
          name: 'Japanese Yen with a very long name used to verify overflow',
          symbol: '¥',
          decimals: 0,
        ),
      ];
      await tester.pumpWidget(
        appEn(
          Scaffold(
            body: CurrencyWheelPicker(
              currencies: currencies,
              selectedId: 1,
              mainCurrencyId: 0,
              recentIds: const <int>[2],
              notice: 'Long notice text used to verify the currency wheel header does not overflow',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '英文币种滚轮');
    });

    testWidgets('320×640 @2.0x 明细/报销/应收应付页（英文）不溢出', (tester) async {
      _set320(tester);
      final now = DateTime.now();
      final monthData = MonthDetailDto(
        year: now.year,
        month: now.month,
        monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
        monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
        expenseCents: 987654321098,
        incomeCents: 123456789012,
        transferCents: 0,
        days: <DayGroupDto>[
          DayGroupDto(
            year: now.year,
            month: now.month,
            day: now.day,
            weekdayIndex: 0,
            expenseCents: 987654321098,
            incomeCents: 0,
            rows: <DetailDto>[_detail(id: 1)],
          ),
        ],
      );
      await tester.pumpWidget(
        appEn(
          ListPage(
            initialInfo: _info,
            loadStyles: (_) async => const <CategoryStyleDto>[],
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => monthData,
          ),
        ),
      );
      await _scrollThrough(tester, reason: '英文明细页');
      final listRows = tester
          .widgetList<DetailListRow>(find.byType(DetailListRow))
          .toList();
      expect(listRows, isNotEmpty);
      for (final row in listRows) {
        expect(row.amountColumnWidth, isNotNull);
        expect(row.amountColumnWidth, inInclusiveRange(88, 100));
      }
      final listSlots = tester
          .widgetList<TrailingAmountColumn>(find.byType(TrailingAmountColumn))
          .toList();
      expect(listSlots, isNotEmpty);
      for (final slot in listSlots) {
        expect(slot.width, closeTo(listRows.first.amountColumnWidth!, 0.001));
      }

      await tester.pumpWidget(
        appEn(
          ReimbursePage(
            initialBookId: 1,
            loadPending: (int book, int limit, int offset) async =>
                ReimbursePageDto(
                  rows: <DetailDto>[_detail(id: 1)],
                  totalCents: 987654321098,
                  hasMore: false,
                  totalCount: 1,
                ),
            loadDone:
                (
                  int book,
                  SearchFilterDto filter,
                  int limit,
                  int offset,
                ) async => SearchPageDto(
                  rows: <DetailDto>[_detail(id: 2)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 987654321098,
                  incomeCents: 0,
                  matchedNetCents: 0,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文报销待处理');
      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文报销已处理');

      await tester.pumpWidget(
        appEn(
          ReceivablePage(
            initialBookId: 1,
            loader: (int bookId, int type) async => <DetailDto>[
              type == 1
                  ? _detail(id: 1, detailType: 1, sign: '+')
                  : _detail(id: 2),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文应收');
      await tester.tap(find.text(en.prePayTab));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文应付');
    });
  });

  group('需要 mock bridge 的页面', () {
    late FakeFxApi api;
    Future<String> Function()? previousDirectory;
    Future<AppInfo> Function(String dir)? previousOpener;

    setUp(() {
      resetInflightForTest();
      resetPhotoPathCacheForTest();
      api = _FeeApi(
        currencies: <CurrencyDto>[
          makeCny(),
          makeCurrency(
            id: 1,
            code: 'USD',
            name: '美元超长名称用于验证极端宽度下不溢出',
            symbol: r'US$',
            rateE8: 712340000,
            rateSource: 'frankfurter',
            rateDate: '2026-12-15',
          ),
          makeCurrency(
            id: 2,
            code: 'JPY',
            name: '日元超长名称用于验证极端宽度下不溢出',
            symbol: '¥',
            decimals: 0,
          ),
        ],
        books: const <BookDto>[
          BookDto(
            id: 1,
            name: '超长账本名称用于验证账本页列表与多币种行溢出',
            currencyId: 0,
            currencyCode: 'CNY',
            monthStart: 1,
            icon: '',
            isCurrent: true,
            displayCurrencyCode: 'CNY',
            displayCurrencySymbol: '¥',
            displayCurrencyDecimals: 2,
            currencyAudit: 0,
            legacyAuditReadOnly: false,
          ),
        ],
      );
      RustLib.initMock(api: api);
      previousDirectory = replaceDirectoryProviderForTest(
        () async => '/tmp/rstar-wp14-overflow-test',
      );
      previousOpener = replaceOpenerForTest((dir) async => makeAppInfo());
    });

    tearDown(() {
      replaceDirectoryProviderForTest(previousDirectory!);
      final opener = previousOpener;
      if (opener != null) replaceOpenerForTest(opener);
      resetInflightForTest();
      RustLib.dispose();
    });

    testWidgets('320×640 @2.0x 账本页（多币种行）不溢出', (tester) async {
      _set320(tester);
      final transport = FakeFxTransport((uri, headers) => fxOk('[]'));
      final fxService = FxService(
        transport: transport,
        now: () => DateTime(2026, 12, 15, 12),
        isForeground: () => true,
      );
      await tester.pumpWidget(
        _app(BooksPage(fxService: fxService, ready: () async => makeAppInfo())),
      );
      await _scrollThrough(tester, reason: '账本页');
    });

    testWidgets('320×640 @2.0x 信用卡年费 Sheet（含 IME/滚动）不溢出且限高 ≤0.9 屏高', (
      tester,
    ) async {
      _set320(tester);
      tester.view.viewInsets = const FakeViewPadding(bottom: 120);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (BuildContext context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showCreditFeeSheet(context, _creditAccount()),
                  child: const Text('open-fee'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-fee'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '年费 Sheet 打开');
      final sheet = find.byWidgetPredicate((Widget w) => w is PickerSheet);
      expect(sheet, findsOneWidget);
      // 外层 PickerSheet 的 Padding 会加上 IME 底部避让高度；被限高的是内部
      // ConstrainedBox / Material 本体，必须 ≤ 0.9 屏高。
      final body = find
          .descendant(of: sheet, matching: find.byType(ConstrainedBox))
          .first;
      final rect = tester.getRect(body);
      expect(rect.height, lessThanOrEqualTo(640 * 0.9 + 0.5));
      expect(
        find.descendant(
          of: sheet,
          matching: find.byType(SingleChildScrollView),
        ),
        findsWidgets,
      );
      await _scrollThrough(tester, reason: '年费 Sheet');
      await tester.tap(find.text('刷次数免年费'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '年费 Sheet 切换类型');
    });

    testWidgets('320×640 @2.0x 自定义报表页（已保存视图行）不溢出', (tester) async {
      _set320(tester);
      api.config[kReportViewsKey] = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'name': '超长自定义报表视图名称用于验证窄屏大字号溢出一二三四',
          'prefs': <String, String>{},
        },
        <String, Object?>{'name': '月度视图', 'prefs': <String, String>{}},
      ]);
      await tester.pumpWidget(
        _app(ReportCustomPage(source: _FakePrefs(const ReportPreferences()))),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '自定义报表页');
    });

    testWidgets('320×640 @2.0x 主题与显示页（值型行尾部）不溢出', (tester) async {
      _set320(tester);
      api.config[ThemeController.keyThemeMode] = 'dark';
      api.config[ThemeController.keyThemeSeed] = '4283215696';
      api.config[ThemeController.keyDetailListStyle] =
          ThemeController.detailStyleCompact;
      api.config[ThemeController.keyFontScaleMode] =
          ThemeController.fontScaleModeFixedM;
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
      });
      await tester.pumpWidget(_app(const ThemeSettingsPage()));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '主题与显示页');
    });

    testWidgets('320×640 @2.0x 英文账本页/年费 Sheet/自定义报表/主题页不溢出', (tester) async {
      _set320(tester);
      Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
      const RstarStringsEn en = RstarStringsEn();

      final transport = FakeFxTransport((uri, headers) => fxOk('[]'));
      final fxService = FxService(
        transport: transport,
        now: () => DateTime(2026, 12, 15, 12),
        isForeground: () => true,
      );
      await tester.pumpWidget(
        appEn(
          BooksPage(fxService: fxService, ready: () async => makeAppInfo()),
        ),
      );
      await _scrollThrough(tester, reason: '英文账本页');

      await tester.pumpWidget(
        appEn(
          Builder(
            builder: (BuildContext context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () =>
                      showCreditFeeSheet(context, _creditAccount()),
                  child: const Text('open-fee'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-fee'));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文年费 Sheet');
      await tester.ensureVisible(find.text(en.annualFeeTypeCount));
      await tester.pumpAndSettle();
      await tester.tap(find.text(en.annualFeeTypeCount));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '英文年费 Sheet 切换类型');
      expect(find.text(en.annualFeeCount), findsOneWidget);

      api.config[kReportViewsKey] = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'name': 'Long custom report view name used to verify narrow-screen overflow',
          'prefs': <String, String>{},
        },
        <String, Object?>{'name': 'Monthly view', 'prefs': <String, String>{}},
      ]);
      await tester.pumpWidget(
        appEn(ReportCustomPage(source: _FakePrefs(const ReportPreferences()))),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文自定义报表页');

      api.config[ThemeController.keyThemeMode] = 'dark';
      api.config[ThemeController.keyThemeSeed] = '4283215696';
      api.config[ThemeController.keyDetailListStyle] =
          ThemeController.detailStyleCompact;
      api.config[ThemeController.keyFontScaleMode] =
          ThemeController.fontScaleModeFixedM;
      await tester.runAsync(() async {
        await ThemeController.instance.reload();
      });
      await tester.pumpWidget(appEn(const ThemeSettingsPage()));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文主题与显示页');
    });

    testWidgets('320×640 @2.0x 英文回收站页不溢出', (tester) async {
      _set320(tester);
      Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
      await tester.pumpWidget(
        appEn(RecyclePage(loader: () async => _overflowRecycle())),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文回收站页');
      for (final key in <String>[
        'recycle-count-book',
        'recycle-count-account',
        'recycle-count-detail',
        'recycle-count-category',
        'recycle-count-budget',
        'recycle-count-cycle',
      ]) {
        await tester.tap(find.byKey(ValueKey<String>(key)));
        await tester.pumpAndSettle();
        await _scrollThrough(tester, reason: '英文回收站页 $key');
      }
    });

    testWidgets('320×640 @2.0x 英文备份页不溢出', (tester) async {
      _set320(tester);
      Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
      await tester.pumpWidget(
        appEn(
          BackupPage(
            loadSnapshot: () async => _overflowBackupSnapshot(),
            loadCloud: () async => const CloudSummary(),
            passwordStore: const _OverflowPasswordStore(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文备份页');
    });

    testWidgets('320×640 @2.0x 英文云备份页不溢出', (tester) async {
      _set320(tester);
      Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
      await tester.pumpWidget(
        appEn(CloudPage(loadSnapshot: () async => _overflowCloudSnapshot())),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文云备份页');
    });

    testWidgets('320×640 @2.0x 英文导入导出页不溢出', (tester) async {
      _set320(tester);
      const RstarStringsEn en = RstarStringsEn();
      Widget appEn(Widget home) => _app(home, locale: const Locale('en'));
      await tester.pumpWidget(appEn(const ImportExportPage()));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文导入导出页（导入）');
      await tester.tap(find.text(en.ioTabExport));
      await tester.pumpAndSettle();
      await _scrollThrough(tester, reason: '英文导入导出页（导出）');
    });
  });
}
