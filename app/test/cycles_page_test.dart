// UI-09 回归：周期账单页的展示与启停状态。
//
// 依据 v5 迁移期页面规格与工作包（内部文档已清理）：
// - 突出下次执行、周期、金额、账户与真实启停状态；
// - 状态用文字徽标 + 颜色表达，不只靠颜色；
// - 导入历史行只读并标注「需重建」；
// - 空态提供真实「新建任务」动作（不造假按钮）；
// - 320dp 不横向溢出。
//
// 只注入合成 CyclesPageDto，不触达 bridge，也不改周期状态机。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/pill_tabs.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/pages/cycles_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

/// 合成周期行。
CycleRowDto _cycle({
  required int id,
  String name = 'Rent',
  int detailType = 0,
  int amountCents = 120000,
  int period = 2,
  int nextCreateMs = 0,
  bool isPause = false,
  bool imported = false,
  int accountId = 1,
  String remark = '',
  int cycleType = 0,
  int familyTargetCents = 0,
  int familyFromAccountId = 0,
}) => CycleRowDto(
  id: id,
  name: name,
  detailType: detailType,
  amountCents: amountCents,
  period: period,
  workday: 0,
  cycleType: cycleType,
  sort: 0,
  isError: false,
  errorMsg: '',
  planId: 0,
  planSeq: 0,
  planKind: 0,
  familyTargetCents: familyTargetCents,
  familyFromAccountId: familyFromAccountId,
  num: 1,
  nextCreateMs: nextCreateMs,
  startMs: nextCreateMs,
  endMs: 0,
  isPause: isPause,
  imported: imported,
  accountId: accountId,
  groupId: 1,
  categoryId: 1,
  remark: remark,
  endMode: 0,
  addCount: 0,
  executeCount: 0,
);

const AccountDto _cash = AccountDto(
  id: 1,
  name: 'Cash wallet',
  kind: 0,
  balanceCents: 100000,
);

Widget _host(Widget child) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  home: child,
);

Future<void> _pumpPage(
  WidgetTester tester,
  CyclesPageDto page, {
  Size size = const Size(393, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_host(CyclesPage(loadPage: () async => page)));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  final nextMs = DateTime(2026, 3, 15, 9).millisecondsSinceEpoch;

  group('周期 · 状态与信息', () {
    testWidgets('突出下次执行 / 周期 / 金额 / 账户与启停状态', (tester) async {
      await _pumpPage(
        tester,
        CyclesPageDto(
          rows: <CycleRowDto>[
            _cycle(id: 1, nextCreateMs: nextMs),
            _cycle(id: 2, name: 'Gym', isPause: true, nextCreateMs: nextMs),
          ],
          accounts: const <AccountDto>[_cash],
        ),
      );

      // 金额（支出语义色）与金额文本
      expect(find.text('1,200.00'), findsNWidgets(2));
      // 下次执行（本地渲染）与周期、账户
      expect(find.text(localMmddHhmm(nextMs)), findsNWidgets(2));
      expect(find.text('Monthly'), findsNWidgets(2));
      expect(find.text('Cash wallet'), findsNWidgets(2));
      // 启停状态同时有文字与开关真实状态
      expect(find.text('On'), findsOneWidget);
      expect(find.text('Paused'), findsOneWidget);
      expect(
        tester.widget<Switch>(find.byKey(cycleSwitchKey(1))).value,
        isTrue,
      );
      expect(
        tester.widget<Switch>(find.byKey(cycleSwitchKey(2))).value,
        isFalse,
      );
    });

    testWidgets('导入历史行只读并标注需重建', (tester) async {
      await _pumpPage(
        tester,
        CyclesPageDto(
          rows: <CycleRowDto>[
            _cycle(id: 1, imported: true, period: -1, amountCents: 0),
          ],
          accounts: const <AccountDto>[_cash],
        ),
      );

      expect(find.text('Needs rebuild'), findsOneWidget);
      expect(find.byKey(cycleSwitchKey(1)), findsNothing);
      expect(find.text('Imported history, needs rebuild'), findsOneWidget);
    });

    testWidgets('320dp 下长名称不横向溢出', (tester) async {
      await _pumpPage(
        tester,
        CyclesPageDto(
          rows: <CycleRowDto>[
            _cycle(
              id: 1,
              name: 'A very long recurring bill name for narrow screens',
              amountCents: 999999999,
              nextCreateMs: nextMs,
            ),
          ],
          accounts: const <AccountDto>[_cash],
        ),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('周期 · 亲情卡', () {
    testWidgets('亲情卡页签只列亲情卡并显示目标余额', (tester) async {
      await _pumpPage(
        tester,
        CyclesPageDto(
          rows: <CycleRowDto>[
            _cycle(id: 1, name: 'Rent', nextCreateMs: nextMs),
            _cycle(
              id: 2,
              name: 'FamilyCard',
              cycleType: 3,
              amountCents: 0,
              familyTargetCents: 50000,
              familyFromAccountId: 2,
              nextCreateMs: nextMs,
            ),
          ],
          accounts: const <AccountDto>[_cash],
        ),
      );
      await tester.drag(find.byType(PillTabs), const Offset(-260, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Family'));
      await tester.pumpAndSettle();
      expect(find.text('FamilyCard'), findsOneWidget);
      expect(find.text('Rent'), findsNothing);
      expect(find.textContaining('Target balance'), findsOneWidget);
      expect(
        find.widgetWithText(FloatingActionButton, 'New family card'),
        findsOneWidget,
      );
    });

    testWidgets('亲情卡编辑：≥1000 CNY 预填无千分位，保存校验不因逗号失败', (tester) async {
      await _pumpPage(
        tester,
        CyclesPageDto(
          rows: <CycleRowDto>[
            _cycle(
              id: 2,
              name: 'FamilyCard',
              cycleType: 3,
              amountCents: 0,
              familyTargetCents: 123456,
              familyFromAccountId: 2,
              nextCreateMs: nextMs,
            ),
          ],
          accounts: const <AccountDto>[
            _cash,
            AccountDto(id: 2, name: 'Savings', kind: 1, balanceCents: 0),
          ],
        ),
      );
      await tester.drag(find.byType(PillTabs), const Offset(-260, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Family'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();

      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();
      expect(fields[1].controller?.text, '1234.56');
      expect(fields[1].decoration?.suffixText, isNull);
      expect(fields[1].decoration?.suffix, isNull);

      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(find.text('Enter an amount'), findsNothing);
    });
  });

  group('周期 · 空态', () {
    testWidgets('空态只保留一个新建入口（FAB）', (tester) async {
      await _pumpPage(
        tester,
        const CyclesPageDto(rows: <CycleRowDto>[], accounts: <AccountDto>[]),
      );

      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.text('No tasks'), findsOneWidget);
      // RP-35：同屏两个「New task」重复，空态动作移除，只留页面级 FAB
      expect(find.widgetWithText(FilledButton, 'New task'), findsNothing);
      expect(
        find.widgetWithText(FloatingActionButton, 'New task'),
        findsOneWidget,
      );
    });
  });

  group('周期 · 新建表单键盘', () {
    testWidgets('新建周期首帧不弹数字键盘；点金额展开，点名称收起', (tester) async {
      await _pumpPage(
        tester,
        const CyclesPageDto(
          rows: <CycleRowDto>[],
          accounts: <AccountDto>[_cash],
        ),
      );

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsNothing);

      await tester.tap(find.text('Amount per period').last);
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsOneWidget);

      await tester.tap(find.byType(TextField).first);
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsNothing);
    });
  });
}
