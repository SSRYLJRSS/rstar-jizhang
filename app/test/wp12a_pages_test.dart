// WP-12a 页面回归：
// - SettingsPage：节假日联网开关默认关、同意弹窗披露 timor.tech、切换写配置；
// - CalendarPage：休/班键无硬编码中文、Divider、点击编辑、补记 FAB、
//   高热力休/班高对比度、_loadGen 竞态保护、默认关闭不发起联网；
// - CyclesPage：缺节假日缓存横幅、闪电提前执行确认、3 表单内联报错、
//   _CycleFormSheet 恢复 KeyPadMode.compact + 固定保存栏；
// - ReminderPage：回前台刷新权限、拒绝反馈、删除确认、自定义弹窗校验。

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/holiday_service.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/pages/cycles_page.dart';
import 'package:rstar_flutter/src/pages/reminder_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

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
  test('calendar_page 不含硬编码 休/班 后缀', () {
    final source = File('lib/src/pages/calendar_page.dart').readAsStringSync();
    expect(source.contains("' 休'"), isFalse);
    expect(source.contains("' 班'"), isFalse);
  });

  testWidgets('SettingsPage：节假日开关默认关、同意弹窗披露 timor.tech、切换写配置', (tester) async {
    _tallView(tester, size: const Size(420, 1400));
    final configs = <String, String>{};
    await tester.pumpWidget(
      _app(
        SettingsPage(
          showUnfinished: false,
          readHolidayOnline: (k) async => configs[k] ?? '',
          writeHolidayOnline: (k, v) async => configs[k] = v,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final swFinder = find.byKey(
      const ValueKey<String>('holiday-online-switch'),
    );
    await tester.scrollUntilVisible(swFinder, 200);
    expect(tester.widget<SwitchListTile>(swFinder).value, isFalse);

    // 点开 → 同意弹窗含 timor.tech；点取消保持关闭且不写 '1'。
    await tester.tap(swFinder);
    await tester.pumpAndSettle();
    expect(find.textContaining('timor.tech'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(swFinder).value, isFalse);
    expect(configs[kHolidayOnlineEnabledKey], isNull);

    // 再次点开 → 同意并开启。
    await tester.tap(swFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('同意并开启'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(swFinder).value, isTrue);
    expect(configs[kHolidayOnlineEnabledKey], '1');

    // 关闭无需弹窗，直接落 '0'。
    await tester.tap(swFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(swFinder).value, isFalse);
    expect(configs[kHolidayOnlineEnabledKey], '0');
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
    final pad = tester.widget<KeyPad>(find.byType(KeyPad));
    expect(pad.mode, KeyPadMode.compact);

    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('cycle-form-inline-error')),
      findsOneWidget,
    );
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

    // 初始同时显示通知权限与精确闹钟横幅。
    expect(find.text('通知权限'), findsOneWidget);
    expect(find.text('精确提醒权限'), findsOneWidget);

    // 权限被拒时打开每日提醒 → 展示被拒提示与去设置入口。
    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pumpAndSettle();
    expect(find.text('去设置开启'), findsWidgets);

    // 模拟用户到系统设置授权后回前台 → 自动刷新并隐藏横幅。
    notifGranted = true;
    exactOk = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('通知权限'), findsNothing);
    expect(find.text('精确提醒权限'), findsNothing);

    // 打开新增自定义提醒弹窗：空名称内联报错，输入合法名称后添加。
    await tester.tap(find.byTooltip('新增提醒'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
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
}
