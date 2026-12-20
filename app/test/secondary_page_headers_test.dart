// WP-13 C02：二级页面紧凑 AppBar(title:) + 16dp 正文外边距回归。
//
// 覆盖 backup / cloud / import-export / recycle / auto-bookkeeping 的
// 加载、错误与正常分支：标题只在 AppBar，正文不再出现 32sp 大标题。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_gateway.dart';
import 'package:rstar_flutter/src/pages/auto_bookkeeping_page.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const s = RstarStringsEn();

Widget _app(Widget home) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    themeAnimationDuration: Duration.zero,
    home: home,
  ),
);

void _expectCompactHeader(WidgetTester tester, String title) {
  final appBar = tester.widget<AppBar>(find.byType(AppBar));
  expect(appBar.title, isA<Text>());
  expect((appBar.title! as Text).data, title);
  expect(find.text(title), findsWidgets);
  expect(
    find.byWidgetPredicate(
      (w) => w is Text && w.style?.fontSize == Tokens.fontHeadline,
    ),
    findsNothing,
    reason: '正文不应再出现 32sp 大标题',
  );
}

void _expectMainPadding16(WidgetTester tester) {
  final listView = tester.widget<ListView>(
    find.byWidgetPredicate((w) => w is ListView && w.padding != null).first,
  );
  final padding = listView.padding! as EdgeInsets;
  expect(padding.left, Tokens.s16);
  expect(padding.right, Tokens.s16);
}

BackupSnapshot _backupSnapshot() => const BackupSnapshot(
  dir: '/tmp/backups',
  legacyDir: '',
  files: <BackupFileDto>[],
  auto: false,
  intervalHours: 24,
  keep: 5,
  lastMs: 0,
);

CloudSummary _noCloud() => const CloudSummary();

RecycleDto _emptyRecycle() => const RecycleDto(
  details: <RecycleRowDto>[],
  accounts: <RecycleRowDto>[],
  groups: <RecycleRowDto>[],
  categories: <RecycleRowDto>[],
  books: <RecycleRowDto>[],
  budgetGroups: <RecycleRowDto>[],
  budgets: <RecycleRowDto>[],
  cycles: <RecycleRowDto>[],
);

AutoPageData _autoData() => const AutoPageData(
  settings: AutoSettingsDto(
    enabled: false,
    notify: true,
    bookId: 1,
    defaultAccountId: 0,
    disabledApps: <String>[],
    todayCount: 0,
    monthCount: 0,
    totalCount: 0,
    draftMode: true,
    targetBookDeleted: false,
    targetBookName: '',
  ),
  apps: <AutoAppDto>[],
  saved: <DetailDto>[],
  drafts: <AutoDraftDto>[],
  books: <BookDto>[
    BookDto(
      id: 1,
      name: 'Daily',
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
  accounts: <AccountDto>[
    AccountDto(id: 2, name: 'Cash', kind: 0, balanceCents: 0),
  ],
  accessibilityEnabled: true,
  entryEnabled: true,
  paused: false,
  notificationPermissionGranted: true,
  keepaliveChannelEnabled: true,
);

class _HeaderAutoGateway extends AutoBookkeepingGateway {
  _HeaderAutoGateway({this.gate, this.fail = false});

  final Completer<AutoPageData>? gate;
  final bool fail;

  @override
  Future<AutoPageData> load() {
    if (gate != null) return gate!.future;
    if (fail) return Future<AutoPageData>.error(StateError('load failed'));
    return Future<AutoPageData>.value(_autoData());
  }

  @override
  Future<void> saveSettings({
    required bool enabled,
    required bool notify,
    required int bookId,
    required int defaultAccountId,
    required List<String> disabledApps,
    required bool draftMode,
  }) async {}

  @override
  Future<void> setAppEnabled({
    required String key,
    required bool enabled,
  }) async {}

  @override
  Future<void> confirmDraft(AutoDraftDto draft) async {}

  @override
  Future<void> discardDraft(AutoDraftDto draft) async {}

  @override
  Future<bool> isAccessibilityEnabled() async => true;

  @override
  Future<bool> openAccessibilitySettings() async => true;

  @override
  Future<bool> ensureNotificationPermission() async => true;

  @override
  Future<void> setEntryEnabled(bool enabled) async {}

  @override
  Future<void> setPaused(bool paused) async {}

  @override
  Future<void> clearPause() async {}

  @override
  Future<void> setAutoEnabledMirror(int value) async {}

  @override
  Future<bool> previewPanel() async => true;
}

void main() {
  group('备份页', () {
    testWidgets('加载分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      final gate = Completer<BackupSnapshot>();
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () => gate.future,
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      _expectCompactHeader(tester, s.drawerBackup);
      gate.complete(_backupSnapshot());
      await tester.pumpAndSettle();
    });

    testWidgets('错误分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => throw StateError('storage offline'),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      _expectCompactHeader(tester, s.drawerBackup);
    });

    testWidgets('主分支：紧凑 AppBar 标题、16dp 外边距且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(
          BackupPage(
            loadSnapshot: () async => _backupSnapshot(),
            loadCloud: () async => _noCloud(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      _expectCompactHeader(tester, s.drawerBackup);
      _expectMainPadding16(tester);
    });
  });

  group('云盘页', () {
    const emptySnap = CloudSnapshot(
      connected: false,
      configured: false,
      files: <AlipanFile>[],
      auto: false,
      keep: 5,
      localFiles: <BackupFileDto>[],
      localLastMs: 0,
    );

    testWidgets('加载分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      final gate = Completer<CloudSnapshot>();
      await tester.pumpWidget(_app(CloudPage(loadSnapshot: () => gate.future)));
      await tester.pump();
      _expectCompactHeader(tester, s.backupCloudTitle);
      gate.complete(emptySnap);
      await tester.pumpAndSettle();
    });

    testWidgets('错误分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(
          CloudPage(
            loadSnapshot: () async => throw StateError('storage offline'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      _expectCompactHeader(tester, s.backupCloudTitle);
    });

    testWidgets('主分支：紧凑 AppBar 标题、16dp 外边距且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(CloudPage(loadSnapshot: () async => emptySnap)),
      );
      await tester.pumpAndSettle();
      _expectCompactHeader(tester, s.backupCloudTitle);
      _expectMainPadding16(tester);
    });
  });

  group('导入导出页', () {
    testWidgets('紧凑 AppBar 标题、16dp 外边距且无正文大标题', (tester) async {
      await tester.pumpWidget(_app(const ImportExportPage()));
      await tester.pumpAndSettle();
      _expectCompactHeader(tester, s.drawerImportExport);
      _expectMainPadding16(tester);
    });
  });

  group('回收站页', () {
    testWidgets('加载分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      final gate = Completer<RecycleDto>();
      await tester.pumpWidget(_app(RecyclePage(loader: () => gate.future)));
      await tester.pump();
      _expectCompactHeader(tester, s.recycleTitle);
      gate.complete(_emptyRecycle());
      await tester.pumpAndSettle();
    });

    testWidgets('错误分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(
          RecyclePage(loader: () async => throw StateError('storage offline')),
        ),
      );
      await tester.pump();
      await tester.pump();
      _expectCompactHeader(tester, s.recycleTitle);
    });

    testWidgets('主分支：紧凑 AppBar 标题、16dp 外边距且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(RecyclePage(loader: () async => _emptyRecycle())),
      );
      await tester.pumpAndSettle();
      _expectCompactHeader(tester, s.recycleTitle);
      _expectMainPadding16(tester);
    });
  });

  group('自动记账页', () {
    testWidgets('加载分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      final gate = Completer<AutoPageData>();
      await tester.pumpWidget(
        _app(AutoBookkeepingPage(gateway: _HeaderAutoGateway(gate: gate))),
      );
      await tester.pump();
      _expectCompactHeader(tester, s.autoTitle);
      gate.complete(_autoData());
      await tester.pumpAndSettle();
    });

    testWidgets('错误分支：紧凑 AppBar 标题且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(AutoBookkeepingPage(gateway: _HeaderAutoGateway(fail: true))),
      );
      await tester.pump();
      await tester.pump();
      _expectCompactHeader(tester, s.autoTitle);
    });

    testWidgets('主分支：紧凑 AppBar 标题、16dp 外边距且无正文大标题', (tester) async {
      await tester.pumpWidget(
        _app(AutoBookkeepingPage(gateway: _HeaderAutoGateway())),
      );
      await tester.pumpAndSettle();
      _expectCompactHeader(tester, s.autoTitle);
      _expectMainPadding16(tester);
    });
  });
}
