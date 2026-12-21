// UI-06 回归：账户页 v5.2 布局、掩码、折叠与真实额度口径。
//
// 依据 docs/ui-migration-v5/02-page-specs.md §5 / 04-work-packages.md UI-06：
// - 摘要卡与首个分组、相邻分组均为实测 12dp；
// - 眼睛隐藏时统一显示 `••••`，且不改变 Hero 高度；
// - 折叠只隐藏账户行，净资产与组内合计不变；
// - 320dp 下长账户名不横向溢出；
// - 零账户显示真实空态；
// - 信用卡只在真实额度 > 0 时显示「已用 / 额度」。
//
// 测试直接注入合成 AccountsPageDto（展示层与 bridge 加载已分离），不触碰真实账单。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/delayed_drag_start_listener.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/accounts_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

/// 合成账户。
AccountRowDto _account({
  required int id,
  required String name,
  required int kind,
  required int balanceCents,
  int limitCents = 0,
  bool includeInNet = true,
  int billingDate = 0,
  int repayDate = 0,
  int repayDayType = 0,
  int hideType = 0,
  int sort = 0,
  String cardNum = '',
  int billingDayMode = 0,
  String sharedLimitGroup = '',
  bool checked = false,
}) => AccountRowDto(
  id: id,
  name: name,
  kind: kind,
  balanceCents: balanceCents,
  limitCents: limitCents,
  maxLimitCents: 0,
  cardNum: cardNum,
  icon: '',
  expireDateMs: 0,
  sharedLimitGroup: sharedLimitGroup,
  billingDayMode: billingDayMode,
  includeInNet: includeInNet,
  billingDate: billingDate,
  repayDate: repayDate,
  repayDayType: repayDayType,
  hideType: hideType,
  sort: sort,
  currencyId: 0,
  checked: checked,
);

/// 现金 1,000.00 + 信用 -200.00（额度 5,000.00），净资产 800.00。
AccountsPageDto _twoGroupsPage() => AccountsPageDto(
  accounts: <AccountRowDto>[
    _account(id: 1, name: 'Cash wallet', kind: 0, balanceCents: 100000),
    _account(
      id: 2,
      name: 'Credit card',
      kind: 2,
      balanceCents: -20000,
      limitCents: 500000,
    ),
  ],
  netTotalCents: 80000,
);

Widget _host(Widget child, {bool dark = false}) => MaterialApp(
  theme: dark ? buildDarkTheme() : buildLightTheme(),
  home: Scaffold(body: child),
);

/// 可变状态的展示层宿主（模拟页面状态：眼睛与折叠）。
class _ViewHarness extends StatefulWidget {
  const _ViewHarness({required this.page});

  final AccountsPageDto page;

  @override
  State<_ViewHarness> createState() => _ViewHarnessState();
}

class _ViewHarnessState extends State<_ViewHarness> {
  bool _hidden = false;
  bool _showHidden = false;
  final Set<int> _collapsed = <int>{};

  @override
  Widget build(BuildContext context) => AccountsView(
    page: widget.page,
    hideAmount: _hidden,
    collapsed: _collapsed,
    showHidden: _showHidden,
    onToggleShowHidden: () => setState(() => _showHidden = !_showHidden),
    onToggleHide: () => setState(() => _hidden = !_hidden),
    onToggleGroup: (index) => setState(() {
      if (!_collapsed.remove(index)) _collapsed.add(index);
    }),
    onEditAccount: (_) {},
  );
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(393, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(_host(child));
  await tester.pumpAndSettle();
}

/// 从一条真实路由里打开 Sheet：保存成功后表单会 `pop`，直接作为根路由会破坏导航。
Future<void> _pumpSheet(
  WidgetTester tester,
  Widget sheet, {
  CurrencyInfo currency = const CurrencyInfo(
    id: 0,
    code: 'CNY',
    symbol: '¥',
    decimals: 2,
  ),
}) async {
  tester.view.physicalSize = const Size(400, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildLightTheme(),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                builder: (_) => CurrencyScope(
                  currency: currency,
                  legacyAuditReadOnly: false,
                  child: sheet,
                ),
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

var _robotoLoaded = false;

Future<void> _ensureRoboto() async {
  if (_robotoLoaded) return;
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent.path;
  final sep = Platform.pathSeparator;
  final loader = FontLoader('Roboto');
  for (final name in const <String>[
    'roboto-regular.ttf',
    'roboto-medium.ttf',
    'roboto-bold.ttf',
  ]) {
    final bytes = File('$artifacts${sep}material_fonts$sep$name')
        .readAsBytesSync();
    loader.addFont(Future<ByteData>.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
  _robotoLoaded = true;
}

List<({double width, Rect rect})> _amountSlots(
  WidgetTester tester,
  Finder scope,
) {
  final slots = find.descendant(
    of: scope,
    matching: find.byType(TrailingAmountColumn),
  );
  final out = <({double width, Rect rect})>[];
  for (var i = 0; i < slots.evaluate().length; i++) {
    final slot = slots.at(i);
    final width = tester.widget<TrailingAmountColumn>(slot).width;
    final rich = find.descendant(of: slot, matching: find.byType(RichText));
    expect(rich, findsOneWidget);
    out.add((width: width, rect: tester.getRect(rich)));
  }
  return out;
}

void main() {
  group('账户页 · 间距与布局', () {
    testWidgets('摘要卡→首个分组、相邻分组均为 12dp', (tester) async {
      await _pump(tester, _ViewHarness(page: _twoGroupsPage()));
      final net = tester.getRect(find.byKey(accountsNetCardKey));
      final first = tester.getRect(find.byKey(accountGroupCardKey(0)));
      final second = tester.getRect(find.byKey(accountGroupCardKey(2)));
      expect(first.top - net.bottom, closeTo(Tokens.s12, 0.01));
      expect(second.top - first.bottom, closeTo(Tokens.s12, 0.01));
    });

    testWidgets('320dp 下长账户名不横向溢出', (tester) async {
      final longName = 'A very long savings account name for narrow screens';
      await _pump(
        tester,
        _ViewHarness(
          page: AccountsPageDto(
            accounts: <AccountRowDto>[
              _account(id: 1, name: longName, kind: 1, balanceCents: 123456789),
            ],
            netTotalCents: 123456789,
          ),
        ),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);
      final nameText = tester.widget<Text>(find.text(longName));
      expect(nameText.maxLines, 1);
      expect(nameText.overflow, TextOverflow.ellipsis);
    });

    testWidgets('零账户显示真实空态', (tester) async {
      await _pump(
        tester,
        _ViewHarness(
          page: const AccountsPageDto(
            accounts: <AccountRowDto>[],
            netTotalCents: 0,
          ),
        ),
      );
      expect(find.byType(EmptyState), findsOneWidget);
      expect(find.byKey(accountGroupCardKey(0)), findsNothing);
    });

    testWidgets('隐藏零余额账户默认不显示，可手动展开', (tester) async {
      await _pump(
        tester,
        _ViewHarness(
          page: AccountsPageDto(
            accounts: <AccountRowDto>[
              _account(
                id: 1,
                name: 'Cash wallet',
                kind: 0,
                balanceCents: 100000,
              ),
              _account(
                id: 2,
                name: 'Dormant card',
                kind: 0,
                balanceCents: 0,
                hideType: 1,
              ),
            ],
            netTotalCents: 100000,
          ),
        ),
      );

      expect(find.text('Dormant card'), findsNothing);
      await tester.tap(find.text('Show zero-balance accounts'));
      await tester.pumpAndSettle();
      expect(find.text('Dormant card'), findsOneWidget);
      expect(find.text('Hide zero-balance accounts'), findsOneWidget);
    });
  });

  group('账户页 · 掩码与折叠', () {
    testWidgets('眼睛切换统一掩码，且不改变 Hero 高度与总计', (tester) async {
      await _pump(tester, _ViewHarness(page: _twoGroupsPage()));
      final heightBefore = tester
          .getSize(find.byKey(accountsNetCardKey))
          .height;
      expect(find.text('800.00'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.visibility_outlined));
      await tester.pumpAndSettle();

      expect(find.text('••••'), findsWidgets);
      expect(find.text('800.00'), findsNothing);
      expect(find.text('1,000.00'), findsNothing);
      final heightAfter = tester.getSize(find.byKey(accountsNetCardKey)).height;
      expect(heightAfter, closeTo(heightBefore, 0.01));
    });

    testWidgets('折叠不改变净资产与组内合计，只隐藏账户行', (tester) async {
      await _pump(tester, _ViewHarness(page: _twoGroupsPage()));
      expect(find.byKey(accountRowKey(2)), findsOneWidget);
      // 组头合计 + 账户行余额各一处。
      expect(find.text('-200.00'), findsNWidgets(2));
      expect(find.text('800.00'), findsOneWidget);

      await tester.tap(find.byKey(accountGroupHeaderKey(2)));
      await tester.pumpAndSettle();

      expect(find.byKey(accountRowKey(2)), findsNothing);
      expect(find.text('-200.00'), findsOneWidget);
      expect(find.text('800.00'), findsOneWidget);
    });
  });

  group('账户页 · 信用卡真实额度', () {
    testWidgets('额度未设置时不显示「已用 / 额度」', (tester) async {
      await _pump(
        tester,
        _ViewHarness(
          page: AccountsPageDto(
            accounts: <AccountRowDto>[
              _account(
                id: 1,
                name: 'No limit card',
                kind: 2,
                balanceCents: -100,
              ),
            ],
            netTotalCents: -100,
          ),
        ),
      );
      expect(find.textContaining('Used'), findsNothing);
      expect(find.text('Credit card'), findsOneWidget);
    });

    testWidgets('额度存在时显示已用 / 额度', (tester) async {
      await _pump(tester, _ViewHarness(page: _twoGroupsPage()));
      expect(find.text('Used 200.00 / Credit limit 5,000.00'), findsOneWidget);
    });

    testWidgets('已设置的账单日 / 还款日追加到副行', (tester) async {
      await _pump(
        tester,
        _ViewHarness(
          page: AccountsPageDto(
            accounts: <AccountRowDto>[
              _account(
                id: 1,
                name: 'Dated card',
                kind: 2,
                balanceCents: -100,
                billingDate: 5,
                repayDate: 25,
              ),
            ],
            netTotalCents: -100,
          ),
        ),
      );
      expect(
        find.text('Credit card · Billing day 5 · Due date 25'),
        findsOneWidget,
      );
    });
  });

  group('账户表单 · 卡内输入框与隐藏字段', () {
    testWidgets('紧凑键盘右列是等高的删除 / 确认两格，确认只收起键盘', (tester) async {
      var collapsed = 0;
      await tester.pumpWidget(
        _host(
          SizedBox(
            width: 393,
            height: 300,
            child: KeyPad(
              mode: KeyPadMode.compact,
              onDigit: (_) {},
              onBackspace: () {},
              againLabel: 'Again',
              saveLabel: 'Save',
              onCollapse: () => collapsed++,
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
      final deleteKey = find.ancestor(
        of: find.byIcon(Icons.backspace_outlined),
        matching: find.byType(InkWell),
      );
      final confirmKey = find.ancestor(
        of: find.text('Confirm'),
        matching: find.byType(InkWell),
      );
      expect(deleteKey, findsOneWidget);
      expect(confirmKey, findsOneWidget);

      final deleteRect = tester.getRect(deleteKey);
      final confirmRect = tester.getRect(confirmKey);
      expect(deleteRect.width, confirmRect.width);
      expect(deleteRect.height, confirmRect.height);
      expect(confirmRect.height, greaterThanOrEqualTo(Tokens.touchTarget));
      expect(
        confirmRect.top - deleteRect.bottom,
        closeTo(Tokens.s4, 0.01),
        reason: '两格中间 4dp 间隙',
      );

      // 确认格只收起键盘，不触发保存。
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      expect(collapsed, 1);
    });

    testWidgets('键盘传 onToggleSign 时左下角是 ±，不传时仍是计算器键', (tester) async {
      await tester.pumpWidget(
        _host(KeyPad(onDigit: (_) {}, againLabel: 'Again', saveLabel: 'Save')),
      );
      expect(find.byIcon(Icons.calculate_outlined), findsOneWidget);
      expect(find.text('±'), findsNothing);

      await tester.pumpWidget(
        _host(
          KeyPad(
            onDigit: (_) {},
            againLabel: 'Again',
            saveLabel: 'Save',
            onToggleSign: () {},
          ),
        ),
      );
      expect(find.text('±'), findsOneWidget);
      expect(find.byIcon(Icons.calculate_outlined), findsNothing);
    });

    testWidgets('新建表单：名称框关闭主题灰底，± 只给非现金类型的初始余额行', (tester) async {
      await _pumpSheet(tester, const AccountFormSheet(bookId: 1));
      final nameField = tester
          .widgetList<TextField>(find.byType(TextField))
          .first;
      expect(nameField.decoration!.filled, isFalse);
      expect(nameField.decoration!.border, InputBorder.none);

      // 进表单不弹键盘（_activeField 初始为 null）。
      expect(find.byType(KeyPad), findsNothing);
      expect(find.text('±'), findsNothing);

      // 切到信用卡：键盘仍未展开；点初始余额才出现。
      await tester.tap(find.text('Credit card'));
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsNothing);
      await tester.tap(find.text('Initial balance'));
      await tester.pumpAndSettle();
      expect(find.text('±'), findsOneWidget);

      // 切到信用额度行：负额度会被 bridge 静默变成「无额度」，因此不提供 ±。
      await tester.tap(find.text('Credit limit'));
      await tester.pumpAndSettle();
      expect(find.text('±'), findsNothing);
      await tester.tap(find.text('Initial balance'));
      await tester.pumpAndSettle();
      expect(find.text('±'), findsOneWidget);

      // 再点同一行收起键盘。
      await tester.tap(find.text('Initial balance'));
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsNothing);
    });

    testWidgets('编辑表单：尾部输入框右对齐无内缩，三个隐藏字段原值回传', (tester) async {
      final edit = _account(
        id: 7,
        name: 'Old card',
        kind: 3,
        balanceCents: 0,
        cardNum: '6222',
        billingDayMode: 1,
        repayDayType: 1,
        sort: 9,
        sharedLimitGroup: 'family',
      );
      AccountSaveInput? captured;
      await _pumpSheet(
        tester,
        AccountFormSheet(
          bookId: 1,
          edit: edit,
          save: (input) async => captured = input,
        ),
      );

      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();
      expect(fields.length, 3); // 名称 + 共享额度组 + 最大额度（排序已改为拖动）
      for (final field in fields.skip(1)) {
        expect(field.textAlign, TextAlign.end);
        expect(field.decoration!.filled, isFalse);
        expect(field.decoration!.contentPadding, EdgeInsets.zero);
      }

      await tester.enterText(find.byType(TextField).first, 'Renamed');
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(captured, isNotNull);
      expect(captured!.name, 'Renamed');
      // 卡号 / 账单日归属 / 还款日类型已无 UI，但必须把原值带回去，否则会被 bridge 清零。
      expect(captured!.cardNum, '6222');
      expect(captured!.billingDayMode, 1);
      expect(captured!.repayDayType, 1);
    });

    testWidgets('0 位币种：余额输入纯数字无单位，保存按主单位落分', (tester) async {
      AccountSaveInput? captured;
      await _pumpSheet(
        tester,
        AccountFormSheet(bookId: 1, save: (input) async => captured = input),
        currency: const CurrencyInfo(
          id: 3,
          code: 'JPY',
          symbol: 'JP¥',
          decimals: 0,
        ),
      );

      await tester.enterText(find.byType(TextField).first, 'Yen wallet');
      await tester.tap(find.text('Initial balance'));
      await tester.pumpAndSettle();
      expect(find.text('0.00'), findsNothing);
      expect(find.text('0'), findsWidgets);
      expect(find.textContaining('¥'), findsNothing);
      expect(find.textContaining('JPY'), findsNothing);

      await tester.tap(find.text('1'));
      await tester.pump();
      await tester.tap(find.text('2'));
      await tester.pump();
      await tester.tap(find.text('.'), warnIfMissed: false);
      await tester.pump();
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(captured, isNotNull);
      expect(captured!.name, 'Yen wallet');
      expect(captured!.initialBalanceCents, 1200);
      expect(captured!.limitCents, 0);
    });
  });

  group('账户页 · 行手势', () {
    testWidgets('单击账户行进入账户流水路由（B01）', (tester) async {
      Object? pushedArgs;
      String? pushedRoute;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          routes: <String, WidgetBuilder>{
            '/list': (context) {
              final settings = ModalRoute.of(context)?.settings;
              pushedRoute = settings?.name;
              pushedArgs = settings?.arguments;
              return const Scaffold(body: Text('account-ledger-route'));
            },
          },
          home: Scaffold(
            body: AccountsPage(
              embedded: true,
              loadSnapshot: () async => const AccountsSnapshot(
                page: AccountsPageDto(
                  accounts: <AccountRowDto>[
                    AccountRowDto(
                      id: 1,
                      name: 'Cash wallet',
                      kind: 0,
                      balanceCents: 10000,
                      limitCents: 0,
                      maxLimitCents: 0,
                      cardNum: '',
                      icon: '',
                      expireDateMs: 0,
                      sharedLimitGroup: '',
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
                  ],
                  netTotalCents: 10000,
                ),
                hideAmount: false,
                collapsed: <int>{},
                info: AppInfo(
                  bookId: 1,
                  bookName: 'Test book',
                  currencyId: 0,
                  monthStart: 1,
                  displayCurrencyCode: 'CNY',
                  displayCurrencySymbol: '¥',
                  displayCurrencyDecimals: 2,
                  currencyAudit: 0,
                  legacyAuditReadOnly: false,
                  pendingMigration: false,
                ),
              ),
              reorderAccounts: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(accountRowKey(1)));
      await tester.pumpAndSettle();

      expect(pushedRoute, '/list');
      expect(pushedArgs, <String, Object>{
        'accountId': 1,
        'title': 'Cash wallet',
      });
      expect(find.text('account-ledger-route'), findsOneWidget);
    });

    testWidgets('对账 / 核对 / 年费在属性表单里，行长按不再弹菜单', (tester) async {
      await _pumpSheet(
        tester,
        AccountFormSheet(
          bookId: 1,
          edit: _account(
            id: 2,
            name: 'Card',
            kind: 2,
            balanceCents: 0,
            checked: true,
          ),
          onReconcile: () async => true,
          onUndoReconcile: () async => true,
          onSetChecked: (_) async => true,
          onAnnualFee: () async => true,
        ),
      );

      expect(find.text('Edit account'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('accountForm.reconcile')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('accountForm.undoReconcile')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('accountForm.markChecked')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('accountForm.annualFee')),
        findsOneWidget,
      );
      // 已核对状态在属性里可见，并可直接撤销。
      expect(find.text('Unmark checked'), findsOneWidget);
      expect(find.text('Undo reconciliation'), findsOneWidget);

      // 关闭属性表单后再挂载账户页，确认长按账户行只用于拖动、不再弹动作菜单。
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: buildLightTheme(),
          home: Scaffold(
            body: AccountsPage(
              embedded: true,
              loadSnapshot: () async => AccountsSnapshot(
                page: AccountsPageDto(
                  accounts: <AccountRowDto>[
                    _account(
                      id: 2,
                      name: 'Card',
                      kind: 2,
                      balanceCents: 0,
                      checked: true,
                    ),
                  ],
                  netTotalCents: 0,
                ),
                hideAmount: false,
                collapsed: const <int>{},
              ),
              reorderAccounts: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(accountRowKey(2)));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    });
  });

  group('账户页 · 拖动排序（ADR-0071）', () {
    testWidgets('长按账户行拖动改变组内顺序并调用桥接', (tester) async {
      var accounts = <AccountRowDto>[
        _account(id: 1, name: 'Alpha', kind: 1, balanceCents: 100, sort: 10),
        _account(id: 2, name: 'Beta', kind: 1, balanceCents: 200, sort: 20),
        _account(id: 3, name: 'Gamma', kind: 1, balanceCents: 300, sort: 30),
      ];
      List<int>? captured;
      await tester.pumpWidget(
        _host(
          AccountsPage(
            embedded: true,
            loadSnapshot: () async => AccountsSnapshot(
              page: AccountsPageDto(accounts: accounts, netTotalCents: 600),
              hideAmount: false,
              collapsed: const <int>{},
            ),
            reorderAccounts: (ids) async {
              captured = ids;
              final byId = <int, AccountRowDto>{
                for (final a in accounts) a.id: a,
              };
              accounts = <AccountRowDto>[for (final id in ids) byId[id]!];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byType(DelayedReorderableDragStartListener),
        findsNWidgets(3),
      );

      // 长按第三行约 300ms 后向上拖到第一行之上。
      final row = find.byKey(accountRowKey(3));
      final gesture = await tester.startGesture(tester.getCenter(row));
      await tester.pump(const Duration(milliseconds: 350));
      await gesture.moveBy(const Offset(0, -90));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -90));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(captured, isNotNull);
      expect(captured!.toSet(), <int>{1, 2, 3});
      expect(
        captured!.indexOf(3),
        lessThan(captured!.indexOf(1)),
        reason: '拖动后 Gamma 应排在 Alpha 之前：$captured',
      );
      final gammaTop = tester.getTopLeft(find.byKey(accountRowKey(3))).dy;
      final alphaTop = tester.getTopLeft(find.byKey(accountRowKey(1))).dy;
      expect(gammaTop, lessThan(alphaTop), reason: '列表顺序应随拖动改变');
    });

    testWidgets('有隐藏账户（筛选态）时禁止拖动，展开全部后恢复', (tester) async {
      final accounts = <AccountRowDto>[
        _account(id: 1, name: 'Visible', kind: 0, balanceCents: 100, sort: 1),
        _account(
          id: 2,
          name: 'Dormant',
          kind: 0,
          balanceCents: 0,
          hideType: 1,
          sort: 2,
        ),
      ];
      var called = false;
      await tester.pumpWidget(
        _host(
          AccountsPage(
            embedded: true,
            loadSnapshot: () async => AccountsSnapshot(
              page: AccountsPageDto(accounts: accounts, netTotalCents: 100),
              hideAmount: false,
              collapsed: const <int>{},
            ),
            reorderAccounts: (_) async => called = true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 可见账户只有一行；筛选态不提供拖动监听。
      expect(find.byType(DelayedReorderableDragStartListener), findsNothing);

      // 显示全部账户后恢复可拖。
      await tester.tap(find.text('Show zero-balance accounts'));
      await tester.pumpAndSettle();
      expect(
        find.byType(DelayedReorderableDragStartListener),
        findsNWidgets(2),
      );
      expect(called, isFalse);
    });
  });

  group('账户页 · 加载注入与偏好持久化', () {
    testWidgets('眼睛与折叠写入 hide_amount / account_collapsed_kinds', (
      tester,
    ) async {
      final writes = <String, String>{};
      await tester.pumpWidget(
        _host(
          AccountsPage(
            embedded: true,
            loadSnapshot: () async => AccountsSnapshot(
              page: _twoGroupsPage(),
              hideAmount: false,
              collapsed: const <int>{},
            ),
            saveConfig: (key, value) async => writes[key] = value,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.visibility_outlined));
      await tester.pumpAndSettle();
      expect(writes['hide_amount'], '1');

      await tester.tap(find.byKey(accountGroupHeaderKey(2)));
      await tester.pumpAndSettle();
      expect(writes['account_collapsed_kinds'], '2');
    });
  });

  group('账户页 · 金额列固定槽（Item 72B）', () {
    setUpAll(_ensureRoboto);

    testWidgets('320dp：组头合计与账户余额共用同一 A、右缘对齐、组头箭头在左', (tester) async {
      await _pump(
        tester,
        _ViewHarness(page: _twoGroupsPage()),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);

      for (final index in const <int>[0, 2]) {
        final card = find.byKey(accountGroupCardKey(index));
        expect(card, findsOneWidget);
        final cardRect = tester.getRect(card);
        final slots = _amountSlots(tester, card);
        expect(slots.length, 2, reason: '组头合计 + 1 行余额');
        final a = slots.first.width;
        expect(a, inInclusiveRange(88, 100));
        for (final s in slots) {
          expect(s.width, closeTo(a, 0.001));
          expect(s.rect.right, closeTo(slots.first.rect.right, 0.5));
          expect(s.rect.right, closeTo(cardRect.right - Tokens.s16, 0.5));
        }
        // 组头箭头在标题左侧（组头首项），不再贴金额右侧。
        final header = find.byKey(accountGroupHeaderKey(index));
        final arrow = find.descendant(
          of: header,
          matching: find.byIcon(Icons.expand_more),
        );
        expect(arrow, findsOneWidget);
        final title = find.descendant(of: header, matching: find.byType(Text));
        expect(title, findsWidgets);
        final arrowRect = tester.getRect(arrow);
        final titleRect = tester.getRect(title.first);
        expect(arrowRect.right, lessThanOrEqualTo(titleRect.left + 0.01));
        expect(arrowRect.left, closeTo(cardRect.left + Tokens.s16, 0.5));
      }
    });

    testWidgets('320dp 隐藏金额：组头与账户行掩码仍共用同一 A 且右缘不变', (tester) async {
      await _pump(
        tester,
        _ViewHarness(page: _twoGroupsPage()),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);
      final before = <int, List<({double width, Rect rect})>>{
        for (final index in const <int>[0, 2])
          index: _amountSlots(tester, find.byKey(accountGroupCardKey(index))),
      };
      await tester.tap(find.byIcon(Icons.visibility_outlined));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final index in const <int>[0, 2]) {
        final after = _amountSlots(
          tester,
          find.byKey(accountGroupCardKey(index)),
        );
        expect(after.length, before[index]!.length);
        for (var i = 0; i < after.length; i++) {
          expect(after[i].width, closeTo(before[index]![i].width, 0.001));
          expect(
            after[i].rect.right,
            closeTo(before[index]![i].rect.right, 0.5),
          );
        }
        expect(
          find.descendant(
            of: find.byKey(accountGroupCardKey(index)),
            matching: find.text('••••'),
          ),
          findsNWidgets(2),
        );
      }
    });

    testWidgets('320dp 2.0x 长账户名不溢出且金额槽右缘对齐', (tester) async {
      final longName = 'A very long savings account name for narrow screens';
      await _pump(
        tester,
        Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2.0)),
            child: _ViewHarness(
              page: AccountsPageDto(
                accounts: <AccountRowDto>[
                  _account(
                    id: 1,
                    name: longName,
                    kind: 1,
                    balanceCents: 123456789,
                  ),
                ],
                netTotalCents: 123456789,
              ),
            ),
          ),
        ),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);
      final nameText = tester.widget<Text>(find.text(longName));
      expect(nameText.maxLines, 1);
      expect(nameText.overflow, TextOverflow.ellipsis);
      final slots = _amountSlots(tester, find.byKey(accountGroupCardKey(1)));
      expect(slots.length, 2);
      expect(slots.first.width, inInclusiveRange(88, 100));
      expect(slots[1].width, closeTo(slots.first.width, 0.001));
      expect(slots[1].rect.right, closeTo(slots.first.rect.right, 0.5));
    });
  });
}
