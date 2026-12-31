// WP-12a 页面回归：
// - 设置页联网控制入口进入联网控制页（节假日开关已迁移）；
// - CalendarPage：休/班键无硬编码中文、Divider、点击编辑、补记 FAB、
//   高热力休/班高对比度、_loadGen 竞态保护、默认关闭不发起联网；
// - CyclesPage：缺节假日缓存横幅、闪电提前执行确认、3 表单内联报错、
//   _CycleFormSheet 恢复 KeyPadMode.compact + 固定保存栏；
// - ReminderPage：回前台刷新权限、拒绝反馈、删除确认、自定义弹窗校验。

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/holiday_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/pages/cycles_page.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';
import 'package:rstar_flutter/src/pages/reminder_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'synth',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

DetailDto _detail(int id, int timeMs, String name) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: timeMs,
  amountCents: 1000,
  sign: '-',
  categoryName: name,
  accountName: 'Cash',
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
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

CycleRowDto _cycleRow(int id, {String name = 'Rent', int workday = 0}) =>
    CycleRowDto(
      id: id,
      name: name,
      detailType: 0,
      amountCents: 10000,
      period: 2,
      workday: workday,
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
      nextCreateMs: DateTime(2026, 3, 15, 9).millisecondsSinceEpoch,
      startMs: DateTime(2026, 3, 15, 9).millisecondsSinceEpoch,
      endMs: 0,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '',
      endMode: 0,
      addCount: 0,
      executeCount: 0,
    );

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: home,
);

void _tallView(WidgetTester tester, {Size size = const Size(480, 1200)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  test('calendar_page 不含硬编码 休/班 后缀', () {
    final source = File('lib/src/pages/calendar_page.dart').readAsStringSync();
    expect(source.contains("' 休'"), isFalse);
    expect(source.contains("' 班'"), isFalse);
  });

  testWidgets('SettingsPage：联网控制入口进入联网控制页，两处均无旧节假日开关', (tester) async {
    _tallView(tester, size: const Size(420, 1400));
    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: false)));
    await tester.pumpAndSettle();

    // 设置页不再含旧节假日子开关；联网控制入口可滚动可见。
    expect(
      find.byKey(const ValueKey<String>('holiday-online-switch')),
      findsNothing,
    );
    final entry = find.byKey(settingsNetworkControlEntryKey);
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(entry, findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(NetworkControlPage), findsOneWidget);
    expect(find.byKey(networkMasterSwitchKey), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('holiday-online-switch')),
      findsNothing,
    );
  });

  testWidgets('CalendarPage：Divider、点击编辑、补记 FAB、高热力休班对比度与零外联', (tester) async {
    _tallView(tester, size: const Size(1080, 2400));
    DetailDto? edited;
    var addTapped = false;
    var onlineCalls = 0;

    await tester.pumpWidget(
      _app(
        CalendarPage(
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          readConfig: (k) async => '0',
          loadHolidayCached: (y) async => const HolidayYearData(
            overrides: <String, bool>{'2026-03-15': true},
            available: true,
          ),
          loadHolidayOnline: (y) async {
            onlineCalls++;
            return const HolidayYearData(
              overrides: <String, bool>{},
              available: false,
            );
          },
          onEditDetail: (d) async {
            edited = d;
            return false;
          },
          onAddEntry: (_) async {
            addTapped = true;
            return false;
          },
          loadMonth:
              ({
                required int bookId,
                required int startMs,
                required int endMs,
                required int year,
                required int month,
                required int utcOffsetMs,
              }) async => MonthDetailDto(
                year: 2026,
                month: 3,
                monthStartMs: startMs,
                monthEndMs: endMs,
                expenseCents: 2000,
                incomeCents: 0,
                transferCents: 0,
                days: <DayGroupDto>[
                  DayGroupDto(
                    year: 2026,
                    month: 3,
                    day: 15,
                    weekdayIndex: 6,
                    expenseCents: 2000, // ratio = 1.0 > 0.6
                    incomeCents: 0,
                    rows: <DetailDto>[
                      _detail(
                        1,
                        DateTime(2026, 3, 15, 9).millisecondsSinceEpoch,
                        'A',
                      ),
                      _detail(
                        2,
                        DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
                        'B',
                      ),
                    ],
                  ),
                ],
              ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(onlineCalls, 0);
    // 休后缀在高热力底色上应使用 onPrimary 且字号 >= 10。
    final restText = tester.widget<Text>(find.textContaining(' 休'));
    final scheme = Theme.of(tester.element(find.byType(CalendarPage)))
        .colorScheme;
    expect(restText.style?.color, scheme.onPrimary);
    expect(restText.style?.fontSize, greaterThanOrEqualTo(10));

    // 多条明细间有 Divider。
    expect(find.byType(Divider), findsOneWidget);

    // Item 72B：选中日明细走对齐固定金额槽，组内共用同一 A 且右缘一致。
    final detailRows = tester
        .widgetList<DetailRow>(find.byType(DetailRow))
        .toList();
    expect(detailRows, hasLength(2));
    for (final row in detailRows) {
      expect(row.amountColumnWidth, isNotNull);
    }
    final amountSlots = find.byType(TrailingAmountColumn);
    expect(amountSlots, findsNWidgets(2));
    final widths = tester
        .widgetList<TrailingAmountColumn>(amountSlots)
        .map((TrailingAmountColumn slot) => slot.width)
        .toSet();
    expect(widths, hasLength(1));
    final rights = <double>[
      for (var i = 0; i < 2; i++)
        tester
            .getRect(
              find.descendant(
                of: amountSlots.at(i),
                matching: find.byType(RichText),
              ),
            )
            .right,
    ];
    expect(rights[1], closeTo(rights[0], 0.5));

    // 点击明细触发编辑回调。
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    expect(edited?.id, 1);

    // 点击 FAB 触发补记回调。
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(addTapped, isTrue);
  });

  testWidgets('CalendarPage：_loadGen 丢弃过期月份响应防竞态', (tester) async {
    _tallView(tester, size: const Size(1080, 2400));
    final febCompleter = Completer<MonthDetailDto>();
    var call = 0;

    await tester.pumpWidget(
      _app(
        CalendarPage(
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          loadMonth:
              ({
                required int bookId,
                required int startMs,
                required int endMs,
                required int year,
                required int month,
                required int utcOffsetMs,
              }) {
                call++;
                if (call == 2) {
                  return febCompleter.future;
                }
                return Future<MonthDetailDto>.value(
                  MonthDetailDto(
                    year: year,
                    month: month,
                    monthStartMs: startMs,
                    monthEndMs: endMs,
                    expenseCents: 0,
                    incomeCents: 0,
                    transferCents: 0,
                    days: const <DayGroupDto>[],
                  ),
                );
              },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 先点上一区间（2 月慢返回），再点下一区间（4 月快返回）；2 月后到不得覆盖 4 月。
    await tester.tap(find.byTooltip('上一区间'));
    await tester.pump();
    await tester.tap(find.byTooltip('下一区间'));
    await tester.pumpAndSettle();
    expect(find.text('2026-04'), findsOneWidget);

    febCompleter.complete(
      MonthDetailDto(
        year: 2026,
        month: 2,
        monthStartMs: DateTime(2026, 2, 1).millisecondsSinceEpoch,
        monthEndMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
        expenseCents: 0,
        incomeCents: 0,
        transferCents: 0,
        days: const <DayGroupDto>[],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2026-04'), findsOneWidget);
    expect(find.text('2026-02'), findsNothing);
  });

  testWidgets('CyclesPage：缺节假日横幅、闪电确认、紧凑键盘与表单内联报错', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    final configs = <String, String>{
      kHolidayOnlineEnabledKey: '0',
      kCycleHolidaySkippedHintKey: '2026',
    };
    var executed = 0;

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => CyclesPageDto(
            rows: <CycleRowDto>[_cycleRow(1, name: '房租', workday: 2)],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          readConfig: (k) async => configs[k] ?? '',
          writeConfig: (k, v) async => configs[k] = v,
          loadHolidayOnline: (y) async => const HolidayYearData(
            overrides: <String, bool>{},
            available: true,
          ),
          onExecuteEarly: (c, nowMs, nextMs) async {
            executed++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 顶部横幅显示缺失年份，点操作按钮弹同意框并开启开关。
    expect(
      find.byKey(const ValueKey<String>('cycle-holiday-skipped-banner')),
      findsOneWidget,
    );
    expect(find.textContaining('2026'), findsOneWidget);
    await tester.tap(find.text('开启或查看'));
    await tester.pumpAndSettle();
    expect(find.textContaining('timor.tech'), findsOneWidget);
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(configs[kHolidayOnlineEnabledKey], '1');

    // 闪电提前执行需二次确认。
    await tester.tap(find.byIcon(Icons.flash_on_outlined));
    await tester.pumpAndSettle();
    expect(find.text('提前执行周期？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(executed, 0);

    await tester.tap(find.byIcon(Icons.flash_on_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即执行'));
    await tester.pumpAndSettle();
    expect(executed, 1);

    // 新建周期表单使用 KeyPadMode.compact 并以内联方式报错（不静默清零）。
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.byType(KeyPad), findsNothing);
    await tester.tap(find.text('每期金额').last);
    await tester.pumpAndSettle();
    final pad = tester.widget<KeyPad>(find.byType(KeyPad));
    expect(pad.mode, KeyPadMode.compact);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('cycle-form-inline-error')),
      findsOneWidget,
    );
  });

  testWidgets('CyclesPage：总开关关闭时横幅改为原因说明，点击只提示且零写配置/零请求', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    NetworkGate.instance.overrideForTest(enabled: false);
    final s = const RstarStringsZh();
    final configs = <String, String>{
      kHolidayOnlineEnabledKey: '0',
      kCycleHolidaySkippedHintKey: '2026',
    };
    final writes = <String>[];
    var onlineCalls = 0;

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => CyclesPageDto(
            rows: <CycleRowDto>[_cycleRow(1, name: '房租', workday: 2)],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          readConfig: (k) async => configs[k] ?? '',
          writeConfig: (k, v) async {
            writes.add('$k=$v');
            configs[k] = v;
          },
          loadHolidayOnline: (y) async {
            onlineCalls++;
            return const HolidayYearData(
              overrides: <String, bool>{},
              available: true,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('cycle-holiday-skipped-banner')),
      findsOneWidget,
    );
    expect(find.text(s.holidayNetworkDisabledReason), findsOneWidget);
    expect(find.textContaining('法定工作日周期'), findsNothing);

    // 点横幅按钮：只 toast 原因，不弹同意框、不写配置、不请求。
    await tester.tap(find.text(s.cycleHolidaySkippedAction));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(s.holidayNetworkDisabledReason), findsNWidgets(2));
    expect(writes, isEmpty);
    expect(configs[kHolidayOnlineEnabledKey], '0');
    expect(onlineCalls, 0);

    // 总开关重开：即时恢复原缺失横幅，仍不自动补跑/请求（Q3）。
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(find.textContaining('法定工作日周期'), findsOneWidget);
    expect(onlineCalls, 0);
    expect(writes, isEmpty);
  });

  testWidgets('ReminderPage：回前台刷新权限、拒绝提示、自定义删除确认与弹窗校验', (tester) async {
    _tallView(tester, size: const Size(420, 1000));
    final configs = <String, String>{};
    var notifGranted = false;
    var exactOk = false;

    await tester.pumpWidget(
      _app(
        ReminderPage(
          readConfig: (k) async => configs[k] ?? '',
          writeConfig: (k, v) async => configs[k] = v,
          loadDailyEnabled: () async => false,
          scheduleDaily: (h, m) async => notifGranted,
          cancelDaily: () async => true,
          canScheduleExact: () async => exactOk,
          openExactSettings: () async => true,
          loadNotificationState: () async => NotificationState(
            permissionGranted: notifGranted,
            channelEnabled: true,
          ),
          ensureNotifPermission: () async => notifGranted,
          openNotifSettings: () async => true,
          syncReminders: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 初始同时显示通知权限与精确闹钟横幅，此时尚无 SnackBar。
    expect(find.text('通知权限'), findsOneWidget);
    expect(find.text('精确提醒权限'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(SnackBarAction), findsNothing);

    // 权限被拒时打开每日提醒 → 确实弹出带「去设置开启」动作的 SnackBar。
    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('通知权限已被拒绝，提醒将无法弹出，请前往系统设置开启'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBarAction),
        matching: find.text('去设置开启'),
      ),
      findsOneWidget,
    );

    // 模拟用户到系统设置授权后回前台 → 自动刷新并隐藏横幅。
    notifGranted = true;
    exactOk = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('通知权限'), findsNothing);
    expect(find.text('精确提醒权限'), findsNothing);

    // 打开新增自定义提醒弹窗：空名称显示 s.enterName（非字段标签 reminderCustomName）。
    await tester.tap(find.byTooltip('新增提醒'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('请输入名称'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '交房租');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('交房租'), findsOneWidget);

    // 删除自定义提醒需要确认（B10）。
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除自定义提醒？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('交房租'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('交房租'), findsNothing);
  });

  testWidgets('CyclesPage：分期与亲情卡表单非法输入保留并内联报错', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => const CyclesPageDto(
            rows: <CycleRowDto>[],
            accounts: <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
              AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 20000),
            ],
          ),
          readConfig: (k) async => '',
          writeConfig: (k, v) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 分期表单：输入非法期数 '1' 并提交 → 内联报错且保留 '1'。
    await tester.tap(find.text('分期'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    final instFields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(instFields.at(2), '1');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('installment-form-inline-error')),
      findsOneWidget,
    );
    expect(tester.widget<TextField>(instFields.at(2)).controller?.text, '1');
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    // 亲情卡表单：输入非法金额 'abc' 并提交 → 内联报错且保留 'abc'。
    await tester.tap(find.text('亲情卡'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    final famFields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(famFields.at(1), 'abc');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('family-form-inline-error')),
      findsOneWidget,
    );
    expect(tester.widget<TextField>(famFields.at(1)).controller?.text, 'abc');
  });

  testWidgets('CalendarPage：无缓存时开关关闭零联网，开关开启才触发在线加载', (tester) async {
    _tallView(tester, size: const Size(1080, 2400));
    Future<MonthDetailDto> loader({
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
      expenseCents: 0,
      incomeCents: 0,
      transferCents: 0,
      days: const <DayGroupDto>[],
    );

    // 开关关闭 + 缓存不可用 → 在线加载器必须 0 次调用。
    var offCalls = 0;
    await tester.pumpWidget(
      _app(
        CalendarPage(
          key: const ValueKey<String>('cal-off'),
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          readConfig: (k) async => '0',
          loadHolidayCached: (y) async => const HolidayYearData(
            overrides: <String, bool>{},
            available: false,
          ),
          loadHolidayOnline: (y) async {
            offCalls++;
            return const HolidayYearData(
              overrides: <String, bool>{'2026-03-15': true},
              available: true,
            );
          },
          loadMonth: loader,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(offCalls, 0);
    expect(find.textContaining(' 休'), findsNothing);

    // 开关开启 + 缓存不可用 → 才触发在线加载并刷新休标。
    var onCalls = 0;
    await tester.pumpWidget(
      _app(
        CalendarPage(
          key: const ValueKey<String>('cal-on'),
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          readConfig: (k) async => '1',
          loadHolidayCached: (y) async => const HolidayYearData(
            overrides: <String, bool>{},
            available: false,
          ),
          loadHolidayOnline: (y) async {
            onCalls++;
            return const HolidayYearData(
              overrides: <String, bool>{'2026-03-15': true},
              available: true,
            );
          },
          loadMonth: loader,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(onCalls, 1);
    expect(find.textContaining(' 休'), findsOneWidget);

    // 总开关关闭：即使节假日子开关开启且缓存缺失，也零在线加载；重开不自动补拉。
    NetworkGate.instance.overrideForTest(enabled: false);
    var blockedCalls = 0;
    await tester.pumpWidget(
      _app(
        CalendarPage(
          key: const ValueKey<String>('cal-master-off'),
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          readConfig: (k) async => '1',
          loadHolidayCached: (y) async => const HolidayYearData(
            overrides: <String, bool>{},
            available: false,
          ),
          loadHolidayOnline: (y) async {
            blockedCalls++;
            return const HolidayYearData(
              overrides: <String, bool>{'2026-03-15': true},
              available: true,
            );
          },
          loadMonth: loader,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(blockedCalls, 0);
    expect(find.textContaining(' 休'), findsNothing);
    // 重开总开关只通知/刷新，不自动触发在线加载（Q3）。
    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(blockedCalls, 0);
  });

  testWidgets('CyclesPage B-1：编辑存量脏周期仅改名称/备注原样回传 startMs，不触发预对齐', (
    tester,
  ) async {
    _tallView(tester, size: const Size(420, 1200));
    final origStartMs = DateTime(2026, 1, 1, 8, 30).millisecondsSinceEpoch;
    final dirty = CycleRowDto(
      id: 9,
      name: '旧名称',
      detailType: 0,
      amountCents: 10000,
      period: 0, // day
      workday: 2, // legal workday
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
      nextCreateMs: origStartMs,
      startMs: origStartMs,
      endMs: 0,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '旧备注',
      endMode: 0,
      addCount: 8,
      executeCount: 0,
    );
    CycleSaveInput? savedInput;
    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => CyclesPageDto(
            rows: <CycleRowDto>[dirty],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          loadInfo: () async => _info,
          readConfig: (k) async => '0',
          writeConfig: (k, v) async {},
          loadHolidayOnline: (y) async => const HolidayYearData(
            overrides: <String, bool>{'2026-01-01': true},
            available: true,
          ),
          onSaveCycle: (input) async {
            savedInput = input;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    final sheetFields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(sheetFields.first, '新名称');
    await tester.enterText(sheetFields.last, '新备注');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(savedInput, isNotNull);
    expect(savedInput!.id, 9);
    expect(savedInput!.name, '新名称');
    expect(savedInput!.remark, '新备注');
    // 非调度编辑：原样回传 startMs 与全部调度字段，saveCycleV2 不会判定 schedule_changed。
    expect(savedInput!.firstRunMs.toInt(), origStartMs);
    expect(savedInput!.period, 0);
    expect(savedInput!.workday, 2);
    expect(savedInput!.num, 1);
    expect(savedInput!.endMode, 0);
    expect(savedInput!.endMs, 0);
    expect(savedInput!.executeCount, 0);
    expect(savedInput!.cycleType, 0);
  });

  testWidgets('CyclesPage B-2：跨年新建缺失次年缓存时阻断保存；双年可用时顺延对齐', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    CycleSaveInput? savedInput;
    var nextYearAvailable = false;

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => const CyclesPageDto(
            rows: <CycleRowDto>[],
            accounts: <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          loadInfo: () async => _info,
          initialFirstRun: DateTime(2026, 12, 31),
          readConfig: (k) async => '1',
          writeConfig: (k, v) async {},
          loadHolidayOnline: (y) async {
            if (y == 2026) {
              return const HolidayYearData(
                overrides: <String, bool>{'2026-12-31': true},
                available: true,
              );
            }
            return HolidayYearData(
              overrides: nextYearAvailable
                  ? const <String, bool>{'2027-01-01': true}
                  : const <String, bool>{},
              available: nextYearAvailable,
            );
          },
          onSaveCycle: (input) async {
            savedInput = input;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    final nameField = find
        .descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(TextField),
        )
        .first;
    await tester.enterText(nameField, '跨年任务');
    // 点金额行展开紧凑键盘后输入金额 5
    await tester.tap(find.text('每期金额').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(KeyPad), matching: find.text('5')),
    );
    await tester.pump();
    // 切换周期为「每天」并选择「法定工作日」
    await tester.tap(find.text('每天'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('法定工作日'));
    await tester.tap(find.text('法定工作日'));
    await tester.pumpAndSettle();

    // 次年 2027 缓存缺失 → 阻断保存且不调用 onSaveCycle。
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(savedInput, isNull);
    expect(
      find.byKey(const ValueKey<String>('cycle-form-inline-error')),
      findsOneWidget,
    );

    // 恢复次年缓存并重新切到法定工作日触发重拉 → 2026-12-31(休)+2027-01-01(休)+周末 → 2027-01-04(周一)。
    nextYearAvailable = true;
    await tester.tap(find.text('不限制'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('法定工作日'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(savedInput, isNotNull);
    expect(
      DateTime.fromMillisecondsSinceEpoch(savedInput!.firstRunMs.toInt()),
      DateTime(2027, 1, 4),
    );
  });

  testWidgets('CyclesPage B-2：非 day/非法定工作日不要求次年节假日缓存', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    var onlineCalls = 0;
    var saves = <CycleSaveInput>[];

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => const CyclesPageDto(
            rows: <CycleRowDto>[],
            accounts: <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          loadInfo: () async => _info,
          initialFirstRun: DateTime(2026, 12, 31),
          readConfig: (k) async => '1',
          writeConfig: (k, v) async {},
          loadHolidayOnline: (y) async {
            onlineCalls++;
            if (y == 2026) {
              return const HolidayYearData(
                overrides: <String, bool>{'2026-12-31': true},
                available: true,
              );
            }
            // 次年缓存缺失：只有 day+法定工作日才应被阻断。
            return const HolidayYearData(
              overrides: <String, bool>{},
              available: false,
            );
          },
          onSaveCycle: (input) async {
            saves.add(input);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 默认周期为「每月」：不依赖节假日缓存，可直接保存。
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    var fields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, '月度任务');
    await tester.tap(find.text('每期金额').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(KeyPad), matching: find.text('5')),
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(saves, hasLength(1));
    expect(
      DateTime.fromMillisecondsSinceEpoch(saves.first.firstRunMs.toInt()),
      DateTime(2026, 12, 31),
    );
    expect(onlineCalls, 0);

    // 「每天 + 普通工作日」同样不要求节假日缓存。
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    fields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, '普通工作日任务');
    await tester.tap(find.text('每期金额').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(KeyPad), matching: find.text('5')),
    );
    await tester.pump();
    await tester.tap(find.text('每天'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('周一至周五'));
    await tester.tap(find.text('周一至周五'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(saves, hasLength(2));
    expect(
      DateTime.fromMillisecondsSinceEpoch(saves.last.firstRunMs.toInt()),
      DateTime(2026, 12, 31),
    );
    expect(onlineCalls, 0);
  });

  testWidgets('CyclesPage B-3：真实 _runDueSchedule 缺缓存显横幅、开启恢复补跑后自动清横幅', (
    tester,
  ) async {
    _tallView(tester, size: const Size(420, 1200));
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 0, 0);
    final configs = <String, String>{kHolidayOnlineEnabledKey: '0'};
    var scheduleCalls = 0;

    final row = CycleRowDto(
      id: 42,
      name: '工作日打卡',
      detailType: 0,
      amountCents: 1000,
      period: 0, // day
      workday: 2, // legal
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
      nextCreateMs: today.millisecondsSinceEpoch,
      startMs: today.millisecondsSinceEpoch,
      endMs: 0,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '',
      endMode: 0,
      addCount: 0,
      executeCount: 0,
    );

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadInfo: () async => _info,
          listCyclesOverride: (_) async => CyclesPageDto(
            rows: <CycleRowDto>[row],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          readConfig: (k) async => configs[k] ?? '',
          writeConfig: (k, v) async => configs[k] = v,
          loadHolidayCached: (y) async => const HolidayYearData(
            overrides: <String, bool>{},
            available: false,
          ),
          loadHolidayOnline: (y) async => HolidayYearData(
            overrides: <String, bool>{formatHolidayDateKey(today): false},
            available: true,
          ),
          runScheduleOverride: (items, nowMs) async {
            scheduleCalls++;
            return const CycleRunReportDto(
              generated: 1,
              skippedImport: 0,
              skippedWorkday: 0,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 开关关闭+缺缓存 → 跳过补跑、写 hint、显横幅。
    expect(scheduleCalls, 0);
    expect(configs[kCycleHolidaySkippedHintKey], '${now.year}');
    expect(
      find.byKey(const ValueKey<String>('cycle-holiday-skipped-banner')),
      findsOneWidget,
    );

    // 点横幅同意开启 → _reload(runDue: true) 拉到缓存并成功补跑 → 自动清 hint 且横幅消失。
    await tester.tap(find.text('开启或查看'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();

    expect(configs[kHolidayOnlineEnabledKey], '1');
    expect(scheduleCalls, 1);
    expect(configs[kCycleHolidaySkippedHintKey], '');
    expect(
      find.byKey(const ValueKey<String>('cycle-holiday-skipped-banner')),
      findsNothing,
    );
  });

  testWidgets('CyclesPage B-3：无待补跑周期时缓存恢复自动清除旧横幅', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    final configs = <String, String>{
      kHolidayOnlineEnabledKey: '0',
      kCycleHolidaySkippedHintKey: '2025',
    };
    var clearWrites = 0;
    var scheduleCalls = 0;

    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadInfo: () async => _info,
          listCyclesOverride: (_) async => const CyclesPageDto(
            rows: <CycleRowDto>[],
            accounts: <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          readConfig: (k) async => configs[k] ?? '',
          writeConfig: (k, v) async {
            configs[k] = v;
            if (k == kCycleHolidaySkippedHintKey && v.isEmpty) clearWrites++;
          },
          runScheduleOverride: (items, nowMs) async {
            scheduleCalls++;
            return const CycleRunReportDto(
              generated: 0,
              skippedImport: 0,
              skippedWorkday: 0,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(scheduleCalls, 0);
    expect(clearWrites, 1);
    expect(configs[kCycleHolidaySkippedHintKey], '');
    expect(
      find.byKey(const ValueKey<String>('cycle-holiday-skipped-banner')),
      findsNothing,
    );
  });

  testWidgets('CyclesPage B-1：编辑存量脏周期修改调度字段时触发预对齐', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    final origStartMs = DateTime(2026, 1, 1, 8, 30).millisecondsSinceEpoch;
    final dirty = CycleRowDto(
      id: 10,
      name: '工作日脏周期',
      detailType: 0,
      amountCents: 10000,
      period: 0, // day
      workday: 0, // none → 修改为法定工作日应触发预对齐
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
      nextCreateMs: origStartMs,
      startMs: origStartMs,
      endMs: 0,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '',
      endMode: 0,
      addCount: 3,
      executeCount: 0,
    );
    CycleSaveInput? savedInput;
    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => CyclesPageDto(
            rows: <CycleRowDto>[dirty],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          loadInfo: () async => _info,
          readConfig: (k) async => '1',
          writeConfig: (k, v) async {},
          loadHolidayOnline: (y) async => HolidayYearData(
            overrides: y == 2026
                ? const <String, bool>{'2026-01-01': true}
                : const <String, bool>{},
            available: true,
          ),
          onSaveCycle: (input) async {
            savedInput = input;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('法定工作日'));
    await tester.tap(find.text('法定工作日'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(savedInput, isNotNull);
    expect(
      DateTime.fromMillisecondsSinceEpoch(savedInput!.firstRunMs.toInt()),
      DateTime(2026, 1, 2),
    );
  });

  testWidgets('CyclesPage B-3：周期表单非空非法输入保留并显示对应 errorText', (tester) async {
    _tallView(tester, size: const Size(420, 1400));
    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => const CyclesPageDto(
            rows: <CycleRowDto>[],
            accounts: <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          readConfig: (k) async => '',
          writeConfig: (k, v) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();

    final sheetFields = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(sheetFields.first, '自定义测试');
    await tester.tap(find.text('每期金额').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(KeyPad), matching: find.text('9')),
    );
    await tester.pump();
    // 切换自定义周期，填入非法天数 '0' → 提交后保留 '0' 且显示 errorText。
    await tester.ensureVisible(find.text('自定义'));
    await tester.tap(find.text('自定义'));
    await tester.pumpAndSettle();
    final customDaysField = sheetFields.at(1);
    await tester.enterText(customDaysField, '0');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(customDaysField).controller?.text, '0');
    expect(
      tester.widget<TextField>(customDaysField).decoration?.errorText,
      '间隔天数须为 1 至 3650 的整数',
    );

    // 切换「按执行次数」，填入非法期数 '0' → 提交后保留 '0' 且显示 errorText。
    await tester.ensureVisible(find.text('按执行次数'));
    await tester.tap(find.text('按执行次数'));
    await tester.pumpAndSettle();
    final countField = sheetFields.at(2);
    await tester.enterText(countField, '0');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(countField).controller?.text, '0');
    expect(tester.widget<TextField>(countField).decoration?.errorText, '执行次数');
  });

  testWidgets('CyclesPage B-3：周期表单结束日早于开始日阻断保存并保留日期', (tester) async {
    _tallView(tester, size: const Size(420, 1200));
    final startMs = DateTime(2026, 3, 1, 8, 30).millisecondsSinceEpoch;
    final endMs = DateTime(2026, 1, 1).millisecondsSinceEpoch;
    final row = CycleRowDto(
      id: 11,
      name: '日期倒置周期',
      detailType: 0,
      amountCents: 10000,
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
      nextCreateMs: startMs,
      startMs: startMs,
      endMs: endMs,
      isPause: false,
      imported: false,
      accountId: 1,
      groupId: 1,
      categoryId: 1,
      remark: '',
      endMode: 1,
      addCount: 0,
      executeCount: 0,
    );
    CycleSaveInput? savedInput;
    await tester.pumpWidget(
      _app(
        CyclesPage(
          loadPage: () async => CyclesPageDto(
            rows: <CycleRowDto>[row],
            accounts: const <AccountDto>[
              AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
            ],
          ),
          loadInfo: () async => _info,
          readConfig: (k) async => '0',
          writeConfig: (k, v) async {},
          onSaveCycle: (input) async {
            savedInput = input;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(savedInput, isNull);
    expect(find.byType(BottomSheet), findsOneWidget);
    final err = tester.widget<Text>(
      find.byKey(const ValueKey<String>('cycle-form-inline-error')),
    );
    expect(err.data, '结束日期不能早于开始日期');
    expect(find.text('2026-01-01'), findsOneWidget);
  });
}
