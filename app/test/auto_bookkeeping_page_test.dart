// UI-11：自动记账 Flutter 设置页状态测试。
//
// 页面通过 [AutoBookkeepingGateway] 注入合成数据，不加载原生库：
// - 应用内总开关与系统无障碍授权是两个独立事实；
// - 默认账户 0 显示「未设置（按支付页识别）」，不自动选第一个账户；
// - 开关写回失败回退原状态并在页面内提示；
// - 统计、草稿列表与逐项开关来自注入的真实数据。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_view.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto_bookkeeping_page.dart';
import 'package:rstar_flutter/src/pages/create/create_tabs.dart';
import 'package:rstar_flutter/src/record/widgets/record_account_row.dart';
import 'package:rstar_flutter/src/record/widgets/record_amount_block.dart';
import 'package:rstar_flutter/src/record/widgets/record_category_section.dart';
import 'package:rstar_flutter/src/record/widgets/record_chip.dart';
import 'package:rstar_flutter/src/record/widgets/record_field_feedback.dart';
import 'package:rstar_flutter/src/record/widgets/record_media_section.dart';
import 'package:rstar_flutter/src/record/widgets/record_remark_row.dart';
import 'package:rstar_flutter/src/record/widgets/record_time_row.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_picker.dart';

import 'support/auto_rules_fakes.dart';

const List<AutoAppDto> _apps = <AutoAppDto>[
  AutoAppDto(
    key: 'alipay',
    pkgs: <String>['com.eg.android.AlipayGphone'],
    enabled: true,
  ),
  AutoAppDto(key: 'wechat', pkgs: <String>['com.tencent.mm'], enabled: true),
  AutoAppDto(
    key: 'jd',
    pkgs: <String>['com.jingdong.app.mall'],
    enabled: false,
  ),
  AutoAppDto(key: 'taobao', pkgs: <String>['com.taobao.taobao'], enabled: true),
  AutoAppDto(
    key: 'meituan',
    pkgs: <String>['com.sankuai.meituan'],
    enabled: true,
  ),
];

AutoPageData _data({
  bool enabled = false,
  bool accessibility = false,
  bool notifEnabled = false,
  bool notifConnected = false,
  bool entryEnabled = true,
  bool paused = false,
  bool permission = true,
  bool channel = true,
  int defaultAccountId = 0,
  int today = 13,
  int month = 27,
  int total = 99,
  List<AutoDraftDto> drafts = const <AutoDraftDto>[],
  List<AccountDto> accounts = const <AccountDto>[
    AccountDto(id: 2, name: '现金', kind: 0, balanceCents: 0),
  ],
}) => AutoPageData(
  settings: AutoSettingsDto(
    targetBookDeleted: false,
    targetBookName: '',
    enabled: enabled,
    notify: true,
    bookId: 1,
    defaultAccountId: defaultAccountId,
    disabledApps: const <String>['jd'],
    todayCount: today,
    monthCount: month,
    totalCount: total,
    draftMode: true,
  ),
  apps: _apps,
  saved: const <DetailDto>[],
  drafts: drafts,
  books: const <BookDto>[
    BookDto(
      id: 1,
      name: '日常账本',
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
  accounts: accounts,
  accessibilityEnabled: accessibility,
  notificationListenerEnabled: notifEnabled,
  notificationListenerConnected: notifConnected,
  entryEnabled: entryEnabled,
  paused: paused,
  notificationPermissionGranted: permission,
  keepaliveChannelEnabled: channel,
);

AutoDraftDto _draft({
  int id = 1,
  int kind = 0,
  int amount = 1234,
  String account = '现金',
  String category = '餐饮',
  String note = '午饭',
  int timeMs = 1700000000000,
}) => AutoDraftDto(
  id: id,
  pkg: 'com.eg.android.AlipayGphone',
  kind: kind,
  amountCents: amount,
  timeMs: timeMs,
  accountName: account,
  targetName: '',
  categoryName: category,
  note: note,
  createdMs: timeMs,
);

class _FakeGateway implements AutoBookkeepingGateway {
  _FakeGateway(this.data);

  AutoPageData data;
  bool failSave = false;
  Completer<void>? saveGate;
  int saveCalls = 0;
  bool previewShown = true;
  int openListenerCalls = 0;
  int entryCalls = 0;
  int pausedCalls = 0;
  int clearPauseCalls = 0;
  int requestNotificationCalls = 0;
  int openNotificationSettingsCalls = 0;
  int loadCalls = 0;
  int? mirrorValue;
  final List<AutoDraftDto> confirmedDrafts = <AutoDraftDto>[];

  @override
  Future<bool> isNotificationListenerEnabled() async =>
      data.notificationListenerEnabled;

  @override
  Future<bool> isNotificationListenerConnected() async =>
      data.notificationListenerConnected;

  @override
  Future<bool> openNotificationListenerSettings() async {
    openListenerCalls++;
    return true;
  }

  @override
  Future<AutoPageData> load() async {
    loadCalls++;
    return data;
  }

  @override
  Future<void> saveSettings({
    required bool enabled,
    required bool notify,
    required int bookId,
    required int defaultAccountId,
    required List<String> disabledApps,
    required bool draftMode,
  }) async {
    saveCalls++;
    final gate = saveGate;
    if (gate != null) await gate.future;
    if (failSave) throw StateError('save failed');
    final current = data.settings;
    data = AutoPageData(
      settings: AutoSettingsDto(
        targetBookDeleted: false,
        targetBookName: '',
        enabled: enabled,
        notify: notify,
        bookId: bookId,
        defaultAccountId: defaultAccountId,
        disabledApps: disabledApps,
        todayCount: current.todayCount,
        monthCount: current.monthCount,
        totalCount: current.totalCount,
        draftMode: draftMode,
      ),
      apps: data.apps,
      saved: data.saved,
      drafts: data.drafts,
      books: data.books,
      accounts: data.accounts,
      accessibilityEnabled: data.accessibilityEnabled,
      notificationListenerEnabled: data.notificationListenerEnabled,
      notificationListenerConnected: data.notificationListenerConnected,
      entryEnabled: data.entryEnabled,
      paused: data.paused,
      notificationPermissionGranted: data.notificationPermissionGranted,
      keepaliveChannelEnabled: data.keepaliveChannelEnabled,
    );
  }

  @override
  Future<void> setAppEnabled({
    required String key,
    required bool enabled,
  }) async {
    if (failSave) throw StateError('save failed');
    data = AutoPageData(
      settings: data.settings,
      apps: <AutoAppDto>[
        for (final app in data.apps)
          AutoAppDto(
            key: app.key,
            pkgs: app.pkgs,
            enabled: app.key == key ? enabled : app.enabled,
          ),
      ],
      saved: data.saved,
      drafts: data.drafts,
      books: data.books,
      accounts: data.accounts,
      accessibilityEnabled: data.accessibilityEnabled,
      notificationListenerEnabled: data.notificationListenerEnabled,
      notificationListenerConnected: data.notificationListenerConnected,
      entryEnabled: data.entryEnabled,
      paused: data.paused,
      notificationPermissionGranted: data.notificationPermissionGranted,
      keepaliveChannelEnabled: data.keepaliveChannelEnabled,
    );
  }

  @override
  Future<void> confirmDraft(AutoDraftDto draft) async {
    confirmedDrafts.add(draft);
    data = AutoPageData(
      settings: data.settings,
      apps: data.apps,
      saved: data.saved,
      drafts: <AutoDraftDto>[
        for (final item in data.drafts)
          if (item.id != draft.id) item,
      ],
      books: data.books,
      accounts: data.accounts,
      accessibilityEnabled: data.accessibilityEnabled,
      notificationListenerEnabled: data.notificationListenerEnabled,
      notificationListenerConnected: data.notificationListenerConnected,
      entryEnabled: data.entryEnabled,
      paused: data.paused,
      notificationPermissionGranted: data.notificationPermissionGranted,
      keepaliveChannelEnabled: data.keepaliveChannelEnabled,
    );
  }

  @override
  Future<void> discardDraft(AutoDraftDto draft) async {
    await confirmDraft(draft);
  }

  @override
  Future<bool> isAccessibilityEnabled() async => data.accessibilityEnabled;

  @override
  Future<bool> openAccessibilitySettings() async => true;

  @override
  Future<bool> openAccessibilityServiceDetails() async => true;

  @override
  Future<bool> isAccessibilityRunning() async => data.accessibilityEnabled;

  @override
  Future<bool> ensureNotificationPermission() async {
    notifyPermissionCalls++;
    return false; // 模拟用户拒绝：记账开关仍应保持开启
  }

  int notifyPermissionCalls = 0;

  AutoPageData _with({bool? entryEnabled, bool? paused}) => AutoPageData(
    settings: data.settings,
    apps: data.apps,
    saved: data.saved,
    drafts: data.drafts,
    books: data.books,
    accounts: data.accounts,
    accessibilityEnabled: data.accessibilityEnabled,
    notificationListenerEnabled: data.notificationListenerEnabled,
    notificationListenerConnected: data.notificationListenerConnected,
    entryEnabled: entryEnabled ?? data.entryEnabled,
    paused: paused ?? data.paused,
    notificationPermissionGranted: data.notificationPermissionGranted,
    keepaliveChannelEnabled: data.keepaliveChannelEnabled,
  );

  @override
  Future<void> setEntryEnabled(bool enabled) async {
    entryCalls++;
    if (failSave) throw StateError('save failed');
    data = _with(entryEnabled: enabled);
  }

  @override
  Future<void> setPaused(bool paused) async {
    pausedCalls++;
    data = _with(paused: paused);
  }

  @override
  Future<void> clearPause() async {
    clearPauseCalls++;
    data = _with(paused: false);
  }

  @override
  Future<void> setAutoEnabledMirror(int value) async {
    mirrorValue = value;
  }

  @override
  Future<bool> requestNotificationPermissionOnce() async {
    requestNotificationCalls++;
    return data.notificationPermissionGranted;
  }

  @override
  Future<bool> openNotificationSettings() async {
    openNotificationSettingsCalls++;
    return true;
  }

  @override
  Future<bool> previewPanel() async => previewShown;
}

/// 已保存明细行（真实页面只用到展示字段）。
DetailDto _savedDetail({int id = 7, String category = '交通'}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: 1700000000000,
  amountCents: 2500,
  sign: '-',
  categoryName: category,
  accountName: '现金',
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 2,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 1,
  bxState: 1,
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

Widget _app(
  _FakeGateway gateway, {
  AutoRulesGateway? rulesGateway,
  AutoSubscriptionGateway? subscriptionGateway,
  double textScale = 1.0,
  Future<void> Function(AutoDraftDto draft, AutoDraftEditedValues edited)?
  onConfirmEditedDraft,
}) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: AutoBookkeepingPage(
      gateway: gateway,
      rulesGateway: rulesGateway,
      subscriptionGateway: subscriptionGateway,
      onConfirmEditedDraft: onConfirmEditedDraft,
    ),
  ),
);

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void _useSmallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Semantics _wheelColumn(WidgetTester tester, String name) =>
    tester.widget<Semantics>(
      find.byKey(ValueKey<String>('dateTimeWheel.column.$name')),
    );

Future<void> _stepWheel(WidgetTester tester, String name, int delta) async {
  final properties = _wheelColumn(tester, name).properties;
  if (delta > 0) {
    properties.onIncrease!();
  } else {
    properties.onDecrease!();
  }
  await tester.pumpAndSettle();
}

class _RecordingConfirmApi implements RustLibApi {
  final List<({int draftId, int occurredAtMs, String langTag})> calls =
      <({int draftId, int occurredAtMs, String langTag})>[];

  int _asInt(Object? value) =>
      value is int ? value : (value! as BigInt).toInt();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiAutoConfirmDraft) {
      final named = invocation.namedArguments;
      calls.add((
        draftId: _asInt(named[#draftId]),
        occurredAtMs: _asInt(named[#occurredAtMs]),
        langTag: named[#langTag]! as String,
      ));
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  testWidgets('总开关开启、无障碍未授权：两个事实独立渲染', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(enabled: true, accessibility: false));
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    final master = tester.widget<Switch>(
      find.byKey(AutoBookkeepingView.autoSwitchKey),
    );
    expect(master.value, isTrue);
    expect(find.text('系统无障碍服务'), findsOneWidget);
    expect(find.text('无障碍服务未开启'), findsOneWidget);
    expect(find.text('去开启'), findsOneWidget);
    // 服务未开启时不给预览入口，避免谎称系统已展示。
    expect(find.text('预览悬浮窗'), findsNothing);
  });

  testWidgets('通知监听兜底：未授权可跳设置，已连接显示状态', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data());
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('通知监听兜底'), findsOneWidget);
    expect(find.textContaining('未授权'), findsOneWidget);
    expect(find.text('去授权'), findsOneWidget);
    // 与无障碍的「去开启」是两个独立事实，文案不能复用。
    expect(find.text('去开启'), findsOneWidget);

    await tester.tap(find.text('去授权'));
    await tester.pumpAndSettle();
    expect(gateway.openListenerCalls, 1);

    gateway.data = _data(notifEnabled: true, notifConnected: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.textContaining('已连接'), findsOneWidget);
    expect(find.text('去授权'), findsNothing);
  });

  // ADR-0069：通知权限不再只在打开自动记账时申请；页面加载发现未授予就申请一次。
  testWidgets('首次加载权限未授予时申请通知权限，拒绝不阻断开关', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(enabled: false, permission: false));
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(gateway.requestNotificationCalls, 1);
    expect(gateway.notifyPermissionCalls, 0);
    expect(find.text('没有通知权限，通知栏卡片和记账后通知都不会出现'), findsOneWidget);

    await tester.tap(find.byKey(AutoBookkeepingView.autoSwitchKey));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<Switch>(find.byKey(AutoBookkeepingView.autoSwitchKey))
          .value,
      isTrue,
    );
    expect(gateway.mirrorValue, 1);
    expect(gateway.clearPauseCalls, greaterThanOrEqualTo(1));
  });

  testWidgets('自动记账关闭、无障碍已授权：服务状态不随自动开关变化', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(enabled: false, accessibility: true));
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    final master = tester.widget<Switch>(
      find.byKey(AutoBookkeepingView.autoSwitchKey),
    );
    expect(master.value, isFalse);
    expect(find.text('无障碍服务已开启'), findsOneWidget);
    expect(find.text('去开启'), findsNothing);
    expect(find.text('预览悬浮窗'), findsOneWidget);
  });

  testWidgets('默认账户 0 显示未设置，不自动选择第一个账户', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(defaultAccountId: 0));
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('未设置（按支付页识别）'), findsOneWidget);
    expect(find.text('现金'), findsNothing);
  });

  testWidgets('开关写回失败回退原状态并显示页面内提示', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(enabled: false, accessibility: true));
    final gate = Completer<void>();
    gateway
      ..saveGate = gate
      ..failSave = true;
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(AutoBookkeepingView.autoSwitchKey));
    await tester.pump();

    // 写回期间：临时显示新值且禁用重复提交。
    final pending = tester.widget<Switch>(
      find.byKey(AutoBookkeepingView.autoSwitchKey),
    );
    expect(pending.value, isTrue);
    expect(pending.onChanged, isNull);
    expect(find.text('设置未保存，请重试'), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();

    // 失败后恢复真实状态，并在页面内（非仅 toast）提示。
    final restored = tester.widget<Switch>(
      find.byKey(AutoBookkeepingView.autoSwitchKey),
    );
    expect(restored.value, isFalse);
    expect(restored.onChanged, isNotNull);
    expect(find.text('设置未保存，请重试'), findsOneWidget);
    expect(gateway.saveCalls, 1);
  });

  testWidgets('统计与草稿箱来自注入数据', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        today: 13,
        month: 27,
        total: 99,
        drafts: <AutoDraftDto>[
          _draft(),
          _draft(
            id: 2,
            kind: 1,
            amount: 5678,
            account: '',
            category: '工资',
            note: '',
          ),
        ],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('13'), findsOneWidget);
    expect(find.text('27'), findsOneWidget);
    expect(find.text('99'), findsOneWidget);
    expect(find.text('2 条待确认'), findsOneWidget);
    expect(find.text('餐饮'), findsOneWidget);
    expect(find.text('-12.34'), findsOneWidget);
    expect(find.text('+56.78'), findsOneWidget);
    expect(find.textContaining('现金'), findsWidgets);
    expect(find.textContaining('午饭'), findsOneWidget);
  });

  testWidgets('逐项应用开关与已保存明细来自注入数据', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(enabled: true, accessibility: true, drafts: <AutoDraftDto>[]),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('暂无待确认草稿'), findsOneWidget);
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_app_switch_alipay')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<Switch>(
            find.byKey(const ValueKey<String>('auto_app_switch_jd')),
          )
          .value,
      isFalse,
    );
    // 5 个内置应用开关 + 2 个设置开关 + 2 个顶部开关。
    expect(find.byType(Switch), findsNWidgets(9));

    // 已保存明细空态（注入空列表，不伪造行）。
    expect(find.text('当前暂无自动识别的数据'), findsOneWidget);
  });

  testWidgets('已保存明细行来自注入数据', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      AutoPageData(
        settings: _data(enabled: true, accessibility: true).settings,
        apps: _apps,
        saved: <DetailDto>[_savedDetail()],
        drafts: const <AutoDraftDto>[],
        books: _data().books,
        accounts: _data().accounts,
        accessibilityEnabled: true,
        entryEnabled: true,
        paused: false,
        notificationPermissionGranted: true,
        keepaliveChannelEnabled: true,
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('交通'), findsOneWidget);
    expect(find.textContaining('现金'), findsWidgets);
    expect(find.textContaining('25.00'), findsOneWidget);
  });

  // ADR-0069：通知栏总开关与自动记账是两个独立事实。
  testWidgets('通知栏总开关关闭不改变自动记账开关', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(enabled: false, entryEnabled: true, accessibility: true),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    // 进页面/状态同步不弹提示；只有手动关闭才弹。
    expect(find.text('通知栏卡片已关闭'), findsNothing);

    await tester.tap(find.byKey(AutoBookkeepingView.entrySwitchKey));
    await tester.pumpAndSettle();

    expect(gateway.entryCalls, 1);
    expect(
      tester
          .widget<Switch>(find.byKey(AutoBookkeepingView.entrySwitchKey))
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Switch>(find.byKey(AutoBookkeepingView.autoSwitchKey))
          .value,
      isFalse,
    );
    expect(find.text('通知栏卡片已关闭'), findsOneWidget);
    expect(find.textContaining('省电策略/自启动'), findsOneWidget);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('通知栏卡片已关闭'), findsNothing);
  });

  // ADR-0069：状态行与卡片共用 paused；自动开时给出恢复入口。
  testWidgets('已暂停时状态行显示恢复，点击后回到运行中', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(enabled: true, paused: true, accessibility: true),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('恢复'), findsOneWidget);

    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();

    expect(gateway.pausedCalls, 1);
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);
  });

  // 自动关时不提供暂停，避免「自动关但仍可暂停」的未定义状态。
  testWidgets('自动记账关闭时状态行不提供暂停', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data(enabled: false));
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('已关闭'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('恢复'), findsNothing);
  });

  // 权限/渠道异常必须可见，并能跳到系统通知设置。
  testWidgets('权限与渠道异常显示警告并可跳系统设置', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(accessibility: true, permission: false, channel: false),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('没有通知权限，通知栏卡片和记账后通知都不会出现'), findsOneWidget);
    expect(find.text('「自动记账运行中」通知渠道已被关闭，卡片不会出现'), findsOneWidget);

    await tester.tap(find.text('去开启'));
    await tester.pumpAndSettle();
    expect(gateway.openNotificationSettingsCalls, 1);
  });

  testWidgets('系统状态区合并为一个分组卡片并保留全部原有操作；规则入口打开规则管理页', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(enabled: true, accessibility: false, notifEnabled: false),
    );
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[]),
      match: const InstalledMatchResult(),
    );
    final subs = FakeAutoSubscriptionGateway();
    await tester.pumpWidget(
      _app(gateway, rulesGateway: rules, subscriptionGateway: subs),
    );
    await tester.pumpAndSettle();

    expect(find.text('系统授权与诊断'), findsOneWidget);
    expect(find.text('系统无障碍服务'), findsOneWidget);
    expect(find.text('通知监听兜底'), findsOneWidget);
    expect(find.text('自动记账规则管理'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_entry')),
      findsOneWidget,
    );
    // 合并后不再有独立的状态分组标题。
    expect(find.text('自动记账规则管理'), findsOneWidget);

    final loadsBefore = gateway.loadCalls;
    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_entry')));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_tab_apps')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
      findsOneWidget,
    );
    expect(rules.loadCalls, 1);

    // 返回后自动记账页刷新（详情页可能重新开启了应用）。
    final navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    navigator.pop();
    await tester.pumpAndSettle();
    expect(gateway.loadCalls, greaterThan(loadsBefore));
    expect(
      find.byKey(const ValueKey<String>('auto_rules_entry')),
      findsOneWidget,
    );
  });

  testWidgets('320dp + 1.5x 文本：自动记账页 smoke 不溢出', (tester) async {
    _useSmallSurface(tester);
    final gateway = _FakeGateway(
      _data(enabled: true, accessibility: false, notifEnabled: false),
    );
    await tester.pumpWidget(
      _app(
        gateway,
        rulesGateway: FakeAutoRulesGateway(
          catalog: catalogDto(<RuleAppDto>[]),
          match: const InstalledMatchResult(),
        ),
        subscriptionGateway: FakeAutoSubscriptionGateway(),
        textScale: 1.5,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.drag(find.byType(ListView).first, const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('草稿编辑时间：未打开时 AutoDraftEditedValues 逐毫秒保留原值', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;

    AutoDraftEditedValues? submitted;
    final hookGateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(
      _app(
        hookGateway,
        onConfirmEditedDraft: (_, edited) async => submitted = edited,
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    expect(
      find.byKey(const ValueKey<String>('auto_draft_edit_time')),
      findsOneWidget,
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(submitted?.timeMs, originalMs);
    expect(submitted!.timeMs % 60000, isNot(0));
  });

  testWidgets('草稿编辑时间：未修改提交时 gateway 收到原毫秒', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(gateway.confirmedDrafts.single.timeMs, originalMs);
  });

  testWidgets('草稿编辑滚轮：同一 picker、本地 controller，取消/遮罩/返回保留原毫秒', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;

    for (final mode in <String>['cancel', 'barrier', 'back']) {
      AutoDraftEditedValues? submitted;
      final gateway = _FakeGateway(
        _data(
          enabled: true,
          accessibility: true,
          drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
        ),
      );
      await tester.pumpWidget(
        _app(
          gateway,
          onConfirmEditedDraft: (_, edited) async => submitted = edited,
        ),
      );
      await tester.pumpAndSettle();
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('auto_draft_edit_1')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('auto_draft_edit_time')),
      );
      expect(
        find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
        findsOneWidget,
      );
      final wheel = tester.widget<DateTimeWheelSheet>(
        find.byType(DateTimeWheelSheet),
      );
      expect(wheel.exitController.sessionId, 0);
      expect(wheel.initialMs, originalMs);

      switch (mode) {
        case 'cancel':
          await tester.tap(
            find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
          );
        case 'barrier':
          await tester.tapAt(const Offset(10, 10));
        case 'back':
          await tester.binding.handlePopRoute();
      }
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
        findsNothing,
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
      );
      expect(submitted?.timeMs, originalMs, reason: mode);
    }
  });

  testWidgets('草稿编辑滚轮确认：写所选分钟整点毫秒，秒/毫秒清零', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_time')),
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    final wheel = tester.widget<DateTimeWheelSheet>(
      find.byType(DateTimeWheelSheet),
    );
    expect(wheel.exitController.sessionId, 0);
    await _stepWheel(tester, 'hour', 1);
    await _stepWheel(tester, 'minute', 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.text('2026-12-01 13:31'), findsOneWidget);

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    final received = gateway.confirmedDrafts.single.timeMs;
    expect(received, DateTime(2026, 12, 1, 13, 31).millisecondsSinceEpoch);
    expect(received % 60000, 0);
    expect(received, isNot(originalMs));
  });

  testWidgets('草稿普通确认不写回编辑弹层新选时间，保留原毫秒', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_time')),
    );
    await _stepWheel(tester, 'minute', 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text('2026-12-01 12:31'), findsOneWidget);

    await _tapVisible(tester, find.text('取消').last);
    expect(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      findsNothing,
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_confirm_1')),
    );
    expect(gateway.confirmedDrafts.single.timeMs, originalMs);
  });

  testWidgets('草稿编辑复用共享记录组件且不渲染首页专有字段', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft()],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );

    expect(find.byType(RecordAmountBlock), findsOneWidget);
    expect(find.byType(RecordAccountRow), findsOneWidget);
    expect(find.byType(RecordTimeRow), findsOneWidget);
    expect(find.byType(RecordRemarkRow), findsOneWidget);
    expect(find.byType(CreateTabs), findsOneWidget);
    expect(find.byType(RecordCategoryRow), findsNothing);
    expect(find.byType(RecordMediaSection), findsNothing);
    expect(find.byType(AttrChip), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);
    expect(find.textContaining('¥'), findsNothing);
    expect(find.text('报销'), findsNothing);
    expect(find.text('计入预算'), findsNothing);

    await tester.tap(
      find.descendant(of: find.byType(CreateTabs), matching: find.text('转账')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(RecordTransferAccountRow), findsOneWidget);
    expect(find.byType(RecordAccountRow), findsNothing);
  });

  testWidgets('草稿编辑错误 liveRegion，金额/备注系统输入后提交保留字段范围', (tester) async {
    _useTallSurface(tester);
    final handle = tester.ensureSemantics();
    const zh = RstarStringsZh();
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    AutoDraftEditedValues? submitted;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(
      _app(
        gateway,
        onConfirmEditedDraft: (_, edited) async => submitted = edited,
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );

    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      '0',
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    final errorFinder = find.byKey(
      const ValueKey<String>('auto_draft_edit_error'),
    );
    expect(errorFinder, findsOneWidget);
    expect(find.byType(RecordFieldError), findsOneWidget);
    final errorNode = tester.getSemantics(
      find.bySemanticsLabel(zh.amountMustBePositive),
    );
    expect(errorNode.label, zh.amountMustBePositive);
    expect(errorNode.getSemanticsData().flagsCollection.isLiveRegion, isTrue);

    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      '25.50',
    );
    await tester.pumpAndSettle();
    expect(errorFinder, findsNothing);

    final remarkFinder = find.byKey(
      const ValueKey<String>('auto_draft_edit_remark'),
    );
    await tester.tap(remarkFinder);
    await tester.enterText(remarkFinder, '改后备注');
    final remarkEditable = tester.widget<EditableText>(
      find.descendant(of: remarkFinder, matching: find.byType(EditableText)),
    );
    expect(remarkEditable.focusNode.hasFocus, isTrue);

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(submitted?.kind, 0);
    expect(submitted?.amountCents, 2550);
    expect(submitted?.categoryId, 0);
    expect(submitted?.accountId, 2);
    expect(submitted?.targetAccountId, 0);
    expect(submitted?.remark, '改后备注');
    expect(submitted?.timeMs, originalMs);
    handle.dispose();
  });

  testWidgets('草稿编辑账户行复用共享选择器：选择/清空、语义与焦点返回', (tester) async {
    _useTallSurface(tester);
    final handle = tester.ensureSemantics();
    const zh = RstarStringsZh();
    AutoDraftEditedValues? submitted;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        accounts: const <AccountDto>[
          AccountDto(id: 2, name: '现金', kind: 0, balanceCents: 0),
          AccountDto(id: 3, name: '储蓄卡', kind: 1, balanceCents: 5000),
        ],
        drafts: <AutoDraftDto>[_draft()],
      ),
    );
    await tester.pumpWidget(
      _app(
        gateway,
        onConfirmEditedDraft: (_, edited) async => submitted = edited,
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    final row = find.byKey(const ValueKey<String>('auto_draft_edit_account'));
    expect(find.descendant(of: row, matching: find.text('现金')), findsOneWidget);

    await _tapVisible(tester, row);
    final noneFinder = find.byKey(const ValueKey<String>('accountPicker.none'));
    expect(noneFinder, findsOneWidget);
    final noneNode = tester.getSemantics(noneFinder);
    expect(noneNode.label, zh.autoAccountNone);
    expect(noneNode.getSemanticsData().flagsCollection.isButton, isTrue);
    await _tapVisible(tester, find.text('储蓄卡').last);
    expect(
      find.descendant(of: row, matching: find.text('储蓄卡')),
      findsOneWidget,
    );
    final ink = tester.widget<InkWell>(
      find.descendant(of: row, matching: find.byType(InkWell)).first,
    );
    expect(ink.focusNode?.hasFocus, isTrue);

    await _tapVisible(tester, row);
    await _tapVisible(tester, noneFinder);
    expect(
      find.descendant(of: row, matching: find.text(zh.autoAccountNone)),
      findsOneWidget,
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(submitted?.accountId, 0);
    handle.dispose();
  });

  testWidgets('草稿编辑时间滚轮旋转取消 route 并保留原毫秒', (tester) async {
    _useTallSurface(tester);
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    AutoDraftEditedValues? submitted;
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft(timeMs: originalMs)],
      ),
    );
    await tester.pumpWidget(
      _app(
        gateway,
        onConfirmEditedDraft: (_, edited) async => submitted = edited,
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_time')),
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );

    tester.view.physicalSize = const Size(4000, 1000);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.text('2026-12-01 12:30'), findsOneWidget);
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(submitted?.timeMs, originalMs);
  });

  testWidgets('草稿编辑保存失败保留草稿并显示失败文案', (tester) async {
    _useTallSurface(tester);
    const zh = RstarStringsZh();
    final gateway = _FakeGateway(
      _data(
        enabled: true,
        accessibility: true,
        drafts: <AutoDraftDto>[_draft()],
      ),
    );
    await tester.pumpWidget(
      _app(
        gateway,
        onConfirmEditedDraft: (_, _) async => throw StateError('save failed'),
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
    );
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    expect(find.text(zh.autoActionFailed), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_draft_edit_1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      findsNothing,
    );
  });

  test(
    'BridgeAutoBookkeepingGateway 将 draft.timeMs 透传为 occurredAtMs（分钟值与历史原毫秒）',
    () async {
      final api = _RecordingConfirmApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      const gateway = BridgeAutoBookkeepingGateway();
      final minuteMs = DateTime(2026, 12, 1, 13, 31).millisecondsSinceEpoch;
      final originalMs = DateTime(
        2026,
        12,
        1,
        12,
        30,
        45,
        678,
      ).millisecondsSinceEpoch;

      await gateway.confirmDraft(_draft(id: 1, timeMs: minuteMs));
      await gateway.confirmDraft(_draft(id: 1, timeMs: originalMs));

      expect(api.calls, hasLength(2));
      expect(api.calls[0].occurredAtMs, minuteMs);
      expect(api.calls[0].occurredAtMs % 60000, 0);
      expect(api.calls[1].occurredAtMs, originalMs);
      expect(api.calls[1].occurredAtMs % 60000, isNot(0));
    },
  );
}
