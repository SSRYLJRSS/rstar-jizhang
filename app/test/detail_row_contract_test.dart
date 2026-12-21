// Item 72B 契约回归：DetailRow / DetailListRow 的 legacy（null）与对齐（非空）
// 两种金额列模式、amountMeta 位置、metaActions、trailingSlotWidth 与组合标识。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const RstarStringsEn _s = RstarStringsEn();

DetailDto _detail({
  int id = 1,
  int detailType = 0,
  int amountCents = 123456,
  String sign = '-',
  String categoryName = 'Food',
  String accountName = 'Card',
  String remark = 'note',
  int comboGroupId = 0,
  int fromSrc = 0,
  int targetAccountId = 0,
  String targetAccountName = '',
  int accountId = 1,
  bool includeInBudget = true,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: comboGroupId,
  id: id,
  detailType: detailType,
  timeMs: 1000,
  amountCents: amountCents,
  sign: sign,
  categoryName: categoryName,
  accountName: accountName,
  remark: remark,
  groupId: 0,
  categoryId: 0,
  accountId: accountId,
  targetAccountId: targetAccountId,
  targetAccountName: targetAccountName,
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: fromSrc,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  feeCents: 0,
  includeInBudget: includeInBudget,
  countsInRegularStats: includeInBudget,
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

Future<void> _loadRoboto() async {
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
}

Widget _host(
  Widget child, {
  double width = 320,
  double textScale = 1,
  bool dark = false,
}) => MaterialApp(
  theme: dark ? buildDarkTheme() : buildLightTheme(),
  builder: (BuildContext context, Widget? inner) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: inner!,
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: width, child: child),
    ),
  ),
);

bool _hasLegacyRightMax(WidgetTester tester, Finder amountRoot, double max) {
  final boxes = tester.widgetList<ConstrainedBox>(
    find.ancestor(of: amountRoot, matching: find.byType(ConstrainedBox)),
  );
  return boxes.any(
    (b) =>
        b.constraints.maxWidth.isFinite &&
        (b.constraints.maxWidth - max).abs() < 0.01,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadRoboto);

  group('DetailRow · legacy/null 与对齐/非空契约', () {
    testWidgets('null 走 legacy 48% 右列：amountMeta 在金额下方、trailing 紧跟右列', (
      tester,
    ) async {
      const width = 320.0;
      final legacyRightMax = 0.48 * (width - Tokens.s16 * 2);
      await tester.pumpWidget(
        _host(
          DetailRow(
            avatar: const SizedBox(width: 40, height: 40),
            title: 'Food',
            subtitle: '12:30 · shop',
            amountCents: 123456,
            amountKind: MoneyKind.expense,
            signed: true,
            amountMeta: 'Cash wallet',
            trailing: const Icon(
              Icons.autorenew,
              key: Key('legacy-trailing'),
              size: 16,
            ),
          ),
          width: width,
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(TrailingAmountColumn), findsNothing);
      expect(
        _hasLegacyRightMax(tester, find.byType(MoneyText), legacyRightMax),
        isTrue,
      );

      final amountRect = tester.getRect(find.byType(MoneyText));
      final metaRect = tester.getRect(find.text('Cash wallet'));
      final trailingRect = tester.getRect(
        find.byKey(const Key('legacy-trailing')),
      );
      // amountMeta 仍在金额下方且右对齐，trailing 在右列之后。
      expect(metaRect.top, greaterThanOrEqualTo(amountRect.bottom - 0.5));
      expect(metaRect.right, closeTo(amountRect.right, 0.5));
      expect(trailingRect.left, greaterThanOrEqualTo(amountRect.right - 0.01));
    });

    testWidgets('非空走对齐固定槽：amountMeta 移左列 subtitle 下方 caption，不影响 A 与右缘', (
      tester,
    ) async {
      const width = 320.0;
      Future<
        ({
          double slotWidth,
          double amountRight,
          Rect metaRect,
          Rect subtitleRect,
        })
      >
      pumpWithMeta(String meta) async {
        await tester.pumpWidget(
          _host(
            DetailRow(
              avatar: const SizedBox(width: 40, height: 40),
              title: 'Food',
              subtitle: '12:30 · shop',
              amountCents: 123456,
              amountKind: MoneyKind.expense,
              signed: true,
              amountMeta: meta,
              amountColumnWidth: 96,
            ),
            width: width,
          ),
        );
        expect(tester.takeException(), isNull);
        final column = find.byType(TrailingAmountColumn);
        expect(column, findsOneWidget);
        expect(tester.widget<TrailingAmountColumn>(column).width, 96);
        expect(
          _hasLegacyRightMax(
            tester,
            find.byType(MoneyText),
            0.48 * (width - Tokens.s16 * 2),
          ),
          isFalse,
        );
        final amountRect = tester.getRect(
          find.descendant(of: column, matching: find.byType(RichText)),
        );
        final metaRect = tester.getRect(find.text(meta));
        final subtitleRect = tester.getRect(find.text('12:30 · shop'));
        // amountMeta 不进入金额槽，位于左列 subtitle 下方。
        expect(
          find.descendant(of: column, matching: find.text(meta)),
          findsNothing,
        );
        expect(metaRect.left, closeTo(Tokens.s16 + 40 + Tokens.s12, 0.5));
        expect(metaRect.top, greaterThanOrEqualTo(subtitleRect.bottom - 0.5));
        return (
          slotWidth: 96.0,
          amountRight: amountRect.right,
          metaRect: metaRect,
          subtitleRect: subtitleRect,
        );
      }

      final short = await pumpWithMeta('Cash');
      final long = await pumpWithMeta(
        'A very long synthetic account name that must not affect the amount slot',
      );
      // 金额槽右缘 = 行内容右缘 x = W + s16 = 288 + 16 = 304。
      expect(short.amountRight, closeTo(304, 0.5));
      expect(long.amountRight, closeTo(304, 0.5));
      expect(long.metaRect.right, lessThanOrEqualTo(304 - 96 - 8 + 0.5));
    });

    testWidgets('metaActions 在左列 subtitle/amountMeta 下方、tags/marks 之前', (
      tester,
    ) async {
      await tester.pumpWidget(
        _host(
          DetailRow(
            title: 'Food',
            subtitle: '12:30 · shop',
            amountMeta: 'Card',
            metaActions: const <Widget>[
              SizedBox(key: Key('ma1'), width: 48, height: 48),
              SizedBox(key: Key('ma2'), width: 16, height: 16),
            ],
            tags: const <String>['tag'],
            marks: const <String>['Pending'],
            amountCents: 123456,
            amountKind: MoneyKind.expense,
            signed: true,
            amountColumnWidth: 96,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final subtitle = tester.getRect(find.text('12:30 · shop'));
      final meta = tester.getRect(find.text('Card'));
      final ma1 = tester.getRect(find.byKey(const Key('ma1')));
      final ma2 = tester.getRect(find.byKey(const Key('ma2')));
      final mark = tester.getRect(find.text('Pending'));
      final tag = tester.getRect(find.text('#tag'));
      expect(meta.top, greaterThanOrEqualTo(subtitle.bottom - 0.5));
      expect(ma1.top, greaterThanOrEqualTo(meta.bottom - 0.5));
      expect(mark.top, greaterThanOrEqualTo(ma1.bottom - 0.5));
      expect(tag.top, greaterThanOrEqualTo(ma1.bottom - 0.5));
      expect(ma1.left, closeTo(Tokens.s16, 0.5));
      expect(ma2.left, closeTo(Tokens.s16 + 48 + Tokens.s8, 0.5));
      expect(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byKey(const Key('ma1')),
        ),
        findsNothing,
      );
    });

    testWidgets(
      '对齐 trailingSlotWidth：预留槽含 s8、无 trailing 行亦留白；违约 debug assert 不渲染 trailing',
      (tester) async {
        const width = 320.0;
        await tester.pumpWidget(
          _host(
            Column(
              children: <Widget>[
                DetailRow(
                  title: 'With trailing',
                  amountCents: 123456,
                  amountKind: MoneyKind.expense,
                  signed: true,
                  amountColumnWidth: 88,
                  trailingSlotWidth: 28,
                  trailing: const SizedBox(
                    key: Key('aligned-trailing'),
                    width: 20,
                    height: 20,
                  ),
                ),
                DetailRow(
                  key: const Key('no-trailing-row'),
                  title: 'No trailing',
                  amountCents: 123456,
                  amountKind: MoneyKind.expense,
                  signed: true,
                  amountColumnWidth: 88,
                  trailingSlotWidth: 28,
                ),
              ],
            ),
            width: width,
          ),
        );
        expect(tester.takeException(), isNull);
        final columns = tester
            .widgetList<TrailingAmountColumn>(find.byType(TrailingAmountColumn))
            .toList();
        expect(columns, hasLength(2));
        expect(columns.map((c) => c.width), <double>[88, 88]);
        final slotFinder = find.byType(TrailingAmountColumn);
        final r1 = tester.getRect(slotFinder.at(0));
        final r2 = tester.getRect(slotFinder.at(1));
        // 两行金额槽右缘一致（无 trailing 行也预留 28dp）。
        expect(r1.right, closeTo(width - Tokens.s16 - 28, 0.5));
        expect(r2.right, closeTo(width - Tokens.s16 - 28, 0.5));
        final trailing = tester.getRect(
          find.byKey(const Key('aligned-trailing')),
        );
        expect(trailing.right, closeTo(width - Tokens.s16, 0.5));
        expect((trailing.left - r1.right), closeTo(8, 0.5));

        // 对齐模式 trailing != null 且 trailingSlotWidth <= 0：debug assert 且不渲染 trailing。
        await tester.pumpWidget(
          _host(
            DetailRow(
              title: 'Bad trailing',
              amountCents: 123456,
              amountColumnWidth: 88,
              trailing: const SizedBox(
                key: Key('bad-trailing'),
                width: 20,
                height: 20,
              ),
            ),
          ),
        );
        expect(tester.takeException(), isA<AssertionError>());
        expect(find.byKey(const Key('bad-trailing')), findsNothing);
      },
    );

    testWidgets('对齐 A=0（cap<0 兜底）不渲染金额槽，标题占满无异常', (tester) async {
      await tester.pumpWidget(
        _host(
          const DetailRow(
            avatar: SizedBox(width: 40, height: 40),
            title: 'Food',
            amountCents: 123456,
            amountKind: MoneyKind.expense,
            signed: true,
            amountColumnWidth: 0,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(TrailingAmountColumn), findsNothing);
      expect(find.byType(MoneyText), findsNothing);
    });
  });

  group('DetailListRow · 可空参数、副行账户、组合/周期与批量态', () {
    testWidgets('amountColumnWidth null 走 legacy 48%；非空走固定槽；账户名在 subtitle', (
      tester,
    ) async {
      const width = 320.0;
      final legacyRightMax = 0.48 * (width - Tokens.s16 * 2);
      final detail = _detail(accountName: 'Card', remark: 'Lunch note');

      await tester.pumpWidget(
        _host(DetailListRow(detail: detail), width: width),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(TrailingAmountColumn), findsNothing);
      expect(
        _hasLegacyRightMax(tester, find.byType(MoneyText), legacyRightMax),
        isTrue,
      );

      await tester.pumpWidget(
        _host(
          DetailListRow(detail: detail, amountColumnWidth: 96),
          width: width,
        ),
      );
      expect(tester.takeException(), isNull);
      final column = find.byType(TrailingAmountColumn);
      expect(column, findsOneWidget);
      expect(tester.widget<TrailingAmountColumn>(column).width, 96);
      expect(
        _hasLegacyRightMax(tester, find.byType(MoneyText), legacyRightMax),
        isFalse,
      );
      final amountRight = tester
          .getRect(find.descendant(of: column, matching: find.byType(RichText)))
          .right;
      expect(amountRight, closeTo(width - Tokens.s16, 0.5));

      // 副行：时间 · 账户 · 备注；账户在备注前，且账户名不进入金额槽。
      final subtitle = tester.widget<Text>(
        find.textContaining('Card · Lunch note'),
      );
      expect(subtitle.data, contains('Card · Lunch note'));
      expect(
        find.descendant(of: column, matching: find.textContaining('Card')),
        findsNothing,
      );
      expect(
        find.descendant(of: column, matching: find.byType(Text)),
        findsOneWidget,
      );
    });

    testWidgets('正常态组合入口 48×48 可点、语义标签、marks 无重复；周期 16dp 不可点且在副行', (
      tester,
    ) async {
      var combo = 0;
      final detail = _detail(
        comboGroupId: 5,
        fromSrc: 3,
        accountName: 'Card',
        remark: '',
      );
      await tester.pumpWidget(
        _host(
          DetailListRow(
            detail: detail,
            amountColumnWidth: 96,
            onComboTap: () => combo++,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel(_s.comboAccountTitle), findsOneWidget);
      expect(find.bySemanticsLabel(_s.markCycle), findsOneWidget);
      semantics.dispose();

      final comboIcon = find.byIcon(Icons.account_tree_outlined);
      expect(comboIcon, findsOneWidget);
      final comboInk = find.ancestor(
        of: comboIcon,
        matching: find.byType(InkWell),
      );
      expect(comboInk, findsOneWidget);
      final comboRect = tester.getRect(comboInk);
      expect(comboRect.width, greaterThanOrEqualTo(48));
      expect(comboRect.height, greaterThanOrEqualTo(48));
      expect(find.text(_s.comboAccount), findsNothing);

      await tester.tap(comboIcon);
      expect(combo, 1);

      final cycleIcon = find.byIcon(Icons.autorenew);
      expect(cycleIcon, findsOneWidget);
      expect(tester.getSize(cycleIcon), const Size(16, 16));
      expect(
        find.ancestor(of: cycleIcon, matching: find.byType(InkWell)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: cycleIcon,
        ),
        findsNothing,
      );
      await tester.tap(cycleIcon);
      expect(combo, 1);
    });

    testWidgets('批量态：Checkbox-only 前导（隐藏分类头像）、只读组合 mark 保留、无组合按钮', (
      tester,
    ) async {
      final detail = _detail(
        comboGroupId: 5,
        fromSrc: 3,
        accountName: 'Card',
        remark: '',
      );
      await tester.pumpWidget(
        _host(
          DetailListRow(
            detail: detail,
            amountColumnWidth: 88,
            selectable: true,
            selected: false,
            onSelectChanged: () {},
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(CategoryAvatar), findsNothing);
      final checkbox = find.byType(Checkbox);
      expect(checkbox, findsOneWidget);
      final checkboxSize = tester.getSize(checkbox);
      expect(checkboxSize.width, greaterThanOrEqualTo(48));
      expect(checkboxSize.height, greaterThanOrEqualTo(48));
      // 前导 48 + s12 = 60，标题起点 = s16 + 60 = 76（320dp 屏）。
      expect(
        tester.getTopLeft(find.text('Food')).dx,
        closeTo(Tokens.s16 + 48 + Tokens.s12, 0.5),
      );
      // 批量态 onComboTap==null：不渲染组合按钮，但保留只读组合 mark。
      expect(find.byIcon(Icons.account_tree_outlined), findsNothing);
      expect(find.text(_s.comboAccount), findsOneWidget);
      // 周期图标仍在副行 metaActions（16dp）。
      expect(find.byIcon(Icons.autorenew), findsOneWidget);
      expect(tester.getSize(find.byIcon(Icons.autorenew)), const Size(16, 16));
      expect(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: find.byIcon(Icons.autorenew),
        ),
        findsNothing,
      );
    });

    testWidgets('转账行副行账户用 accountText（转出 →转入）', (tester) async {
      final detail = _detail(
        detailType: 2,
        sign: '⇄',
        accountName: 'Cash',
        targetAccountId: 2,
        targetAccountName: 'Bank',
        remark: 'move',
      );
      await tester.pumpWidget(
        _host(DetailListRow(detail: detail, amountColumnWidth: 96)),
      );
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Cash →Bank · move'), findsOneWidget);
    });
  });

  group('核心页面调用契约', () {
    String readFile(String rel) =>
        File('${Directory.current.path}${Platform.pathSeparator}$rel')
            .readAsStringSync()
            .replaceAll('\r\n', '\n');

    test('生产调用传非空 amountColumnWidth（home/calendar/list/search）', () {
      for (final rel in const <String>[
        'lib/src/pages/home_page.dart',
        'lib/src/pages/calendar_page.dart',
        'lib/src/pages/list_page.dart',
        'lib/src/pages/search_page.dart',
      ]) {
        final fixed = readFile(rel);
        expect(
          fixed.contains('amountColumnWidth: amountColumnWidth'),
          isTrue,
          reason: '$rel 必须把父级算出的 amountColumnWidth 下传',
        );
      }
      // list_page 的 DetailRow 生产调用也下传非空（由 DetailListRow 内部传入）。
      final listSrc = readFile('lib/src/pages/list_page.dart');
      expect(listSrc.contains('DetailRow('), isTrue);
      expect(listSrc.contains('amountColumnWidth: amountColumnWidth'), isTrue);
    });
  });
}
