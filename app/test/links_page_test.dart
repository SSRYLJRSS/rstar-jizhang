// 关联页引导回归（事项 64）：空态步骤、新建后引导、组内空态与去明细列表入口。
//
// 只改展示与引导，不改数据与后端；全部使用注入的合成 loader，不触达 bridge。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/empty_state.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/links_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

DetailLinkDto _link({int id = 1, String name = 'Trip', int detailCount = 0}) =>
    DetailLinkDto(
      id: id,
      bookId: 7,
      name: name,
      detailCount: detailCount,
      incomeCents: 0,
      expenseCents: 0,
    );

DetailDto _detail({int id = 1}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: 1000,
  amountCents: 100,
  sign: '-',
  categoryName: 'Food',
  accountName: 'Card',
  remark: '',
  groupId: 0,
  categoryId: 0,
  accountId: 0,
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

Widget _host({
  required LinksLoader loadLinks,
  Future<List<DetailDto>> Function(int linkId)? loadDetails,
  LinkCreateLoader? createLink,
}) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  onGenerateRoute: (settings) => MaterialPageRoute<void>(
    settings: settings,
    builder: (_) => const Scaffold(body: Text('LIST_ROUTE')),
  ),
  home: LinksPage(
    loadLinks: loadLinks,
    loadDetails: loadDetails,
    createLink: createLink,
  ),
);

void main() {
  const s = RstarStringsEn();

  testWidgets('空态只展示 EmptyState 与去明细列表按钮并可跳转', (tester) async {
    await tester.pumpWidget(_host(loadLinks: () async => <DetailLinkDto>[]));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('linksEmptyGuide')), findsOneWidget);
    expect(find.byType(EmptyState), findsOneWidget);
    expect(find.text(s.noLinks), findsOneWidget);
    expect(find.text(s.linksIntro), findsNothing);
    expect(find.text(s.linksStep1), findsNothing);
    expect(find.text(s.linksStep2), findsNothing);
    expect(find.text(s.linksStep3), findsNothing);
    expect(find.byKey(const Key('linksGoDetails')), findsOneWidget);

    await tester.tap(find.byKey(const Key('linksGoDetails')));
    await tester.pumpAndSettle();
    expect(find.text('LIST_ROUTE'), findsOneWidget);
  });

  testWidgets('新建关联后弹出引导且不自动跳转，可去明细列表', (tester) async {
    final links = <DetailLinkDto>[];
    await tester.pumpWidget(
      _host(
        loadLinks: () async => List<DetailLinkDto>.of(links),
        createLink: (name) async {
          links.add(_link(id: 1, name: name));
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(s.newLink));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Trip');
    await tester.tap(find.text(s.save));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('linkCreatedDialog')), findsOneWidget);
    expect(find.text(s.linkCreatedHint('Trip')), findsOneWidget);
    expect(find.text('LIST_ROUTE'), findsNothing);
    expect(find.text('Trip'), findsOneWidget);
    expect(find.text(s.goToDetails), findsOneWidget);

    await tester.tap(find.text(s.goToDetails));
    await tester.pumpAndSettle();
    expect(find.text('LIST_ROUTE'), findsOneWidget);
  });

  testWidgets('组内明细空态展示简短引导与按钮，点击后关闭 sheet 并跳转', (tester) async {
    await tester.pumpWidget(
      _host(
        loadLinks: () async => <DetailLinkDto>[_link(detailCount: 0)],
        loadDetails: (linkId) async => <DetailDto>[],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(s.linksIntro), findsNothing);
    expect(find.byType(EmptyState), findsNothing);
    await tester.tap(find.text('Trip'));
    await tester.pumpAndSettle();
    final sheetFinder = find.byWidgetPredicate((w) => w is PickerSheet);
    expect(
      sheetFinder,
      findsOneWidget,
      reason: '_LinkDetailsSheet 必须复用 PickerSheet',
    );
    final sheet = tester.widget<PickerSheet>(sheetFinder);
    expect(sheet.title, 'Trip');
    expect(sheet.scrollable, isFalse);
    expect(find.byKey(const Key('linkDetailsEmptyGuide')), findsOneWidget);
    expect(find.text(s.linkDetailsEmptyHint), findsOneWidget);
    expect(find.byKey(const Key('linkDetailsGoDetails')), findsOneWidget);

    await tester.tap(find.byKey(const Key('linkDetailsGoDetails')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('linkDetailsEmptyGuide')), findsNothing);
    expect(find.text('LIST_ROUTE'), findsOneWidget);
  });

  testWidgets('组内明细非空时不显示空态引导', (tester) async {
    await tester.pumpWidget(
      _host(
        loadLinks: () async => <DetailLinkDto>[_link(detailCount: 1)],
        loadDetails: (linkId) async => <DetailDto>[_detail()],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trip'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('linkDetailsEmptyGuide')), findsNothing);
    expect(find.text(s.linkDetailsEmptyHint), findsNothing);
  });
}
