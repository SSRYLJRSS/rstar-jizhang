// WP-12b 回归：导出本月 month_start=15 跨月边界 / 副标题起止日 / SAF 取消·失败·成功 /
// 备份取消清理临时文件 / 自动记账草稿丢弃确认·编辑并确认·targetBookDeleted 横幅。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_bookkeeping_view.dart';
import 'package:rstar_flutter/src/pages/auto_bookkeeping_page.dart';
import 'package:rstar_flutter/src/pages/backup_page.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

class _AutoGateway implements AutoBookkeepingGateway {
  _AutoGateway(this.data);

  AutoPageData data;
  int discarded = 0;

  @override
  Future<AutoPageData> load() async => data;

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
  Future<void> discardDraft(AutoDraftDto draft) async {
    discarded++;
    data = AutoPageData(
      settings: data.settings,
      apps: data.apps,
      saved: data.saved,
      drafts: data.drafts.where((d) => d.id != draft.id).toList(),
      books: data.books,
      accounts: data.accounts,
      accessibilityEnabled: data.accessibilityEnabled,
      entryEnabled: data.entryEnabled,
      paused: data.paused,
      notificationPermissionGranted: data.notificationPermissionGranted,
      keepaliveChannelEnabled: data.keepaliveChannelEnabled,
    );
  }

  @override
  Future<bool> isAccessibilityEnabled() async => true;
  @override
  Future<bool> openAccessibilitySettings() async => true;
  @override
  Future<bool> openAccessibilityServiceDetails() async => true;
  @override
  Future<bool> isAccessibilityRunning() async => true;
  @override
  Future<bool> ensureNotificationPermission() async => true;
  @override
  Future<bool> isNotificationListenerEnabled() async => false;
  @override
  Future<bool> isNotificationListenerConnected() async => false;
  @override
  Future<bool> openNotificationListenerSettings() async => false;
  @override
  Future<void> setEntryEnabled(bool enabled) async {}
  @override
  Future<void> setPaused(bool paused) async {}
  @override
  Future<void> clearPause() async {}
  @override
  Future<void> setAutoEnabledMirror(int value) async {}
  @override
  Future<bool> requestNotificationPermissionOnce() async => true;
  @override
  Future<bool> openNotificationSettings() async => true;
  @override
  Future<bool> previewPanel() async => true;
}

AutoPageData _autoData({
  bool targetBookDeleted = false,
  String targetBookName = '',
  List<AutoDraftDto> drafts = const <AutoDraftDto>[],
}) => AutoPageData(
  settings: AutoSettingsDto(
    enabled: true,
    notify: false,
    bookId: 1,
    defaultAccountId: 0,
    disabledApps: const <String>[],
    todayCount: 0,
    monthCount: 0,
    totalCount: 0,
    draftMode: true,
    targetBookDeleted: targetBookDeleted,
    targetBookName: targetBookName,
  ),
  apps: const <AutoAppDto>[],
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
  accounts: const <AccountDto>[
    AccountDto(id: 2, name: '现金', kind: 0, balanceCents: 0),
    AccountDto(id: 3, name: '招商银行', kind: 0, balanceCents: 0),
  ],
  accessibilityEnabled: true,
  entryEnabled: true,
  paused: false,
  notificationPermissionGranted: true,
  keepaliveChannelEnabled: true,
);

Widget _host(Widget child) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    home: child,
  ),
);

void main() {
  test('A14 导出本月窗口按 month_start=15 跨月计算并格式化本地起止日', () {
    final before = exportBillingMonthWindow(DateTime(2026, 3, 10), 15);
    expect(formatExportLocalDate(before.startMs), '2026-02-15');
    expect(formatExportLocalDate(before.endMs - 1), '2026-03-14');

    final after = exportBillingMonthWindow(DateTime(2026, 3, 20), 15);
    expect(formatExportLocalDate(after.startMs), '2026-03-15');
    expect(formatExportLocalDate(after.endMs - 1), '2026-04-14');

    const s = RstarStringsZh();
    expect(
      s.exportRangeMonthSubtitle(
        formatExportLocalDate(before.startMs),
        formatExportLocalDate(before.endMs - 1),
      ),
      '当前账单月：2026-02-15 至 2026-03-14',
    );
  });

  testWidgets('BackupPage SAF 另存区分取消 / 失败 / 成功', (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> pumpAndSave(BackupSaveResult result, String expected) async {
      final snap = BackupSnapshot(
        dir: '/tmp/b',
        files: const <BackupFileDto>[
          BackupFileDto(
            path: '/tmp/b/latest.db',
            name: 'latest.db',
            sizeBytes: 10,
            createdMs: 2000,
            detailCount: 0,
            amountSumCents: 0,
            schemaVersion: 13,
            valid: true,
            legacy: false,
          ),
          BackupFileDto(
            path: '/tmp/b/older.db',
            name: 'older.db',
            sizeBytes: 10,
            createdMs: 1000,
            detailCount: 0,
            amountSumCents: 0,
            schemaVersion: 13,
            valid: true,
            legacy: false,
          ),
        ],
        auto: false,
        intervalHours: 24,
        keep: 5,
        lastMs: 2000,
      );
      await tester.pumpWidget(
        _host(
          BackupPage(
            key: UniqueKey(),
            loadSnapshot: () async => snap,
            loadCloud: () async => const CloudSummary(),
            saveFileAs: (_, _) async => result,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('backup-record-menu-older.db')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('backup-action-save-older.db')));
      await tester.pumpAndSettle();

      expect(find.text(expected), findsOneWidget);
      if (result == BackupSaveResult.cancelled) {
        expect(find.text('备份失败'), findsNothing);
      }
    }

    await pumpAndSave(BackupSaveResult.cancelled, '已取消保存');
    await pumpAndSave(BackupSaveResult.failed, '另存备份失败，请重试');
    await pumpAndSave(BackupSaveResult.saved, '已保存：older.db');
  });

  test('A14 runExportWithTempCleanup 在成功 / 取消 / 异常路径均清理临时文件', () async {
    final tmpDir = await Directory.systemTemp.createTemp('wp12b-export-');
    try {
      // 1. 成功路径
      final okFile = File('${tmpDir.path}/ok.csv')..writeAsStringSync('a,b');
      final okResult = await runExportWithTempCleanup(
        exportTempFile: () async => okFile.path,
        saveFile: (_) async => true,
      );
      expect(okResult, isTrue);
      expect(await okFile.exists(), isFalse);

      // 2. 取消路径
      final cancelFile = File('${tmpDir.path}/cancel.xlsx')
        ..writeAsBytesSync(<int>[1, 2, 3]);
      final cancelResult = await runExportWithTempCleanup(
        exportTempFile: () async => cancelFile.path,
        saveFile: (_) async => false,
      );
      expect(cancelResult, isFalse);
      expect(await cancelFile.exists(), isFalse);

      // 3. 异常路径（异常正常向上抛，临时文件仍被清理）
      final failFile = File('${tmpDir.path}/fail.csv')
        ..writeAsStringSync('x,y');
      await expectLater(
        runExportWithTempCleanup(
          exportTempFile: () async => failFile.path,
          saveFile: (_) async => throw StateError('save failed'),
        ),
        throwsStateError,
      );
      expect(await failFile.exists(), isFalse);
    } finally {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    }
  });

  test('BackupPage cleanupTempBackupFile 清理 rstar-import-*.db 临时副本', () async {
    final tmpDir = await Directory.systemTemp.createTemp('wp12b-backup-');
    try {
      final importTmp = File('${tmpDir.path}/rstar-import-123456.db');
      await importTmp.writeAsBytes(<int>[1, 2, 3, 4]);
      expect(await importTmp.exists(), isTrue);

      await cleanupTempBackupFile(importTmp.path);
      expect(await importTmp.exists(), isFalse);

      // 不存在路径与 null 幂等不报错
      await cleanupTempBackupFile(importTmp.path);
      await cleanupTempBackupFile(null);
    } finally {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    }
  });

  testWidgets('自动记账目标账本已软删显示重选横幅并触发选账本（A07）', (tester) async {
    tester.view.physicalSize = const Size(1000, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _host(
        AutoBookkeepingPage(
          gateway: _AutoGateway(
            _autoData(targetBookDeleted: true, targetBookName: '旧账本'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(AutoBookkeepingView.targetBookDeletedBannerKey),
      findsOneWidget,
    );
    expect(find.textContaining('旧账本'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_reselect_book_button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('日常账本'), findsWidgets);
  });

  testWidgets('自动记账草稿丢弃补确认，编辑并确认支持校验与提交（B10）', (tester) async {
    tester.view.physicalSize = const Size(1000, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const draft = AutoDraftDto(
      id: 7,
      pkg: 'com.eg.android.AlipayGphone',
      kind: 0,
      amountCents: 1234,
      timeMs: 1700000000000,
      accountName: '现金',
      targetName: '',
      categoryName: '餐饮',
      note: '午饭',
      createdMs: 1700000000000,
    );
    const discardDraft = AutoDraftDto(
      id: 8,
      pkg: 'com.tencent.mm',
      kind: 0,
      amountCents: 560,
      timeMs: 1700000001000,
      accountName: '现金',
      targetName: '',
      categoryName: '交通',
      note: '地铁',
      createdMs: 1700000001000,
    );
    final gateway = _AutoGateway(
      _autoData(drafts: const <AutoDraftDto>[draft, discardDraft]),
    );
    AutoDraftEditedValues? submitted;
    await tester.pumpWidget(
      _host(
        AutoBookkeepingPage(
          gateway: gateway,
          onConfirmEditedDraft: (_, edited) async => submitted = edited,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 草稿箱从主设置页入口进入，列表不再外露在主设置页。
    expect(
      find.byKey(const ValueKey<String>('auto_draft_discard_8')),
      findsNothing,
    );
    await tester.tap(find.byKey(AutoBookkeepingView.draftsEntryKey));
    await tester.pumpAndSettle();

    // 丢弃 → 取消不删除
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_draft_discard_8')),
    );
    await tester.pumpAndSettle();
    expect(find.text('丢弃此草稿？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(gateway.discarded, 0);

    // 编辑并确认 → 非法金额报错 → 修正提交
    await tester.tap(find.byKey(const ValueKey<String>('auto_draft_edit_7')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      '0',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_draft_edit_error')),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_draft_edit_amount')),
      '25.50',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_draft_edit_remark')),
      '改后备注',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_draft_edit_submit')),
    );
    await tester.pumpAndSettle();
    expect(submitted?.amountCents, 2550);
    expect(submitted?.remark, '改后备注');
    expect(submitted?.timeMs, draft.timeMs.toInt());

    // 丢弃 → 确认删除
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_draft_discard_8')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('丢弃'));
    await tester.pumpAndSettle();
    expect(gateway.discarded, 1);
  });
}
