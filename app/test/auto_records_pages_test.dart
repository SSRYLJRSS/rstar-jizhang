// 自动记账记录页：独立草稿箱/历史页的空态、文案与基本操作。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_drafts_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_saved_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

Widget _page(Widget home, String locale) => MaterialApp(
  locale: Locale(locale),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: home,
);

AutoDraftDto _draft() => AutoDraftDto(
  id: 1,
  pkg: 'com.example.pay',
  kind: 0,
  amountCents: 1234,
  timeMs: 1700000000000,
  accountName: 'Cash',
  targetName: '',
  categoryName: 'Dinner',
  note: 'Lunch',
  createdMs: 1700000000000,
);

void main() {
  testWidgets('草稿箱与历史页的空态中英文一致且简洁', (tester) async {
    for (final (String locale, RstarStrings strings)
        in <(String, RstarStrings)>[
          ('zh', const RstarStringsZh()),
          ('en', const RstarStringsEn()),
        ]) {
      await tester.pumpWidget(
        _page(
          AutoDraftsPage(
            drafts: const <AutoDraftDto>[],
            onConfirmDraft: (_) async => true,
            onDiscardDraft: (_) async => true,
          ),
          locale,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(strings.autoDraftEmpty), findsOneWidget);

      await tester.pumpWidget(
        _page(
          AutoSavedPage(
            saved: const <DetailDto>[],
            onOpenSaved: (_) async => const <DetailDto>[],
          ),
          locale,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(strings.autoSavedEmpty), findsOneWidget);
    }
  });

  testWidgets('英文草稿页保留编辑、确认、删除动作并可在确认后清空', (tester) async {
    var confirmed = 0;
    await tester.pumpWidget(
      _page(
        AutoDraftsPage(
          drafts: <AutoDraftDto>[_draft()],
          onConfirmDraft: (_) async {
            confirmed++;
            return true;
          },
          onDiscardDraft: (_) async => true,
          onEditAndConfirmDraft: (_) async => true,
        ),
        'en',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Draft box'), findsOneWidget);
    expect(find.text('Dinner'), findsOneWidget);
    expect(find.text('Edit & confirm'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(confirmed, 1);
    expect(find.text('No pending drafts'), findsOneWidget);
  });
}
