// ADR-0081 v12 迁移清理公告对话框：按 cleanup_items/combo_split_details 逐条渲染，
// 无空分区；确认失败本地化并可重试；根级阻塞不可返回关闭。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/migration_preview_dialog.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

MigrationPreviewDto _preview({
  List<DeletedDetailDto> deleted = const <DeletedDetailDto>[],
  List<MigrationCleanupItemDto> cleanup = const <MigrationCleanupItemDto>[],
  List<ComboSplitDetailDto> combos = const <ComboSplitDetailDto>[],
  bool hasChanges = true,
  bool announcementRequired = true,
}) => MigrationPreviewDto(
  sourceSchemaVersion: 11,
  sourceDigest: 'src-digest',
  previewDigest: 'preview-digest',
  confirmToken: 'token-1',
  deletedDetails: deleted,
  deletedLiveCount: deleted.length,
  deletedRecycleCount: 0,
  remainingDetailsCount: 2,
  remainingAmountSum: 200,
  sourceDetailsCount: 2 + deleted.length,
  sourceAmountSum: 200 + deleted.fold<int>(0, (sum, d) => sum + d.amountCents),
  tagsRemovedCount: 0,
  shopsRemovedCount: 0,
  tagGroupsRemovedCount: 0,
  shopGroupsRemovedCount: 0,
  detailTagsRemovedCount: 0,
  detailsWithShopClearedCount: 0,
  budgetItemsCleaned: const <String>[],
  savedFiltersCleanedCount: 0,
  templatesCleanedCount: 0,
  autoMapsRemovedCount: 0,
  loanCounterpartiesNormalizedCount: 0,
  loanCounterpartiesClearedCount: 0,
  singleDefaultNormalizedCount: 0,
  comboGroupsSplitClearedCount: combos.length,
  deletedWithPhotosCount: 0,
  comboSplitDetails: combos,
  cleanupItems: cleanup,
  hasChanges: hasChanges,
  announcementRequired: announcementRequired,
);

DeletedDetailDto _deleted({
  int id = 9,
  int detailType = 0,
  int amountCents = 1500,
  String bookName = '合成账本',
  String currencyName = '',
  String shareSummary = '甲: 10.00 / 乙: 5.00',
  String reasonCode = 'legacy_split',
}) => DeletedDetailDto(
  id: id,
  bookName: bookName,
  timeMs: DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
  detailType: detailType,
  amountCents: amountCents,
  currencyId: 0,
  currencyName: currencyName,
  currencyAmountCents: 0,
  accountName: '现金',
  targetAccountName: '',
  groupName: '餐饮',
  categoryName: '午餐',
  remark: '旧分摊记录',
  shareSummary: shareSummary,
  reasonCode: reasonCode,
);

ComboSplitDetailDto _combo({
  int amountCents = 8000,
  String comboName = '聚餐',
  String counterpartyMemberName = '旧友',
  bool counterpartyMemberDeleted = true,
}) => ComboSplitDetailDto(
  id: 11,
  bookName: '合成账本',
  timeMs: DateTime(2026, 12, 2, 18, 0).millisecondsSinceEpoch,
  detailType: 3,
  amountCents: amountCents,
  currencyId: 0,
  currencyName: '',
  currencyAmountCents: 0,
  accountName: '现金',
  targetAccountName: '',
  groupName: '借贷',
  categoryName: '借出',
  remark: '旧组合借贷',
  comboGroupId: 11,
  comboName: comboName,
  counterpartyMemberId: 3,
  counterpartyMemberName: counterpartyMemberName,
  counterpartyMemberDeleted: counterpartyMemberDeleted,
);

Widget _host(
  Widget child, {
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
  Key? key,
}) => MaterialApp(
  key: key,
  locale: locale,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildLightTheme(),
  builder: (BuildContext context, Widget? home) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: home ?? const SizedBox.shrink(),
  ),
  home: Scaffold(body: Center(child: child)),
);

/// 模拟根作用域位于 Navigator 之上：对话框路由仍能读到 [CurrencyScope]。
Widget _scopeHost(Widget child, CurrencyInfo currency) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildLightTheme(),
  builder: (BuildContext context, Widget? home) => CurrencyScope(
    currency: currency,
    legacyAuditReadOnly: false,
    child: home ?? const SizedBox.shrink(),
  ),
  home: Scaffold(body: Center(child: child)),
);

Future<void> _saveShot(WidgetTester tester, GlobalKey key, String name) async {
  final object = key.currentContext?.findRenderObject();
  if (object is! RenderRepaintBoundary) {
    throw StateError('screenshot boundary missing: $name');
  }
  final dir = Directory('${Directory.current.path}/../build-cache/shots');
  final file = File('${dir.path}/$name');
  await tester.runAsync(() async {
    final image = await object.toImage(pixelRatio: 1.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw StateError('screenshot encoding failed: $name');
    dir.createSync(recursive: true);
    file.writeAsBytesSync(data.buffer.asUint8List());
  });
  expect(file.existsSync(), isTrue);
  expect(file.lengthSync(), greaterThan(0));
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  testWidgets('退款子单显示退款标签，分摊金额按已格式化文本展示', (tester) async {
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(
          detailType: 4,
          amountCents: 2000,
          shareSummary: '自己:50.00, 朋友:50.00',
          reasonCode: 'refund_cascade',
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('退款 ·'), findsOneWidget);
    expect(find.textContaining('自己:50.00, 朋友:50.00'), findsOneWidget);
    expect(find.textContaining('支出 ·'), findsNothing);

    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          key: UniqueKey(),
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Refund ·'), findsOneWidget);
    expect(find.textContaining('Expense ·'), findsNothing);
  });

  test('P2-7: detailTypeName(4) 仅在退款语义下标退款，其余显示系统', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    // 回收站 / 无来源字段的系统行不被误标为退款。
    expect(detailTypeName(4, zh), zh.typeSystem);
    expect(detailTypeName(4, en), en.typeSystem);
    // 首页对账差额等非退款系统行（fromSrc != 5）不被误标为退款。
    expect(detailTypeName(4, zh, fromSrc: 7), zh.typeSystem);
    expect(detailTypeName(4, en, fromSrc: 0), en.typeSystem);
    // 明确退款语义仍显示退款。
    expect(detailTypeName(4, zh, fromSrc: 5), zh.refundLabel);
    expect(detailTypeName(4, en, fromSrc: 5), en.refundLabel);
    expect(detailTypeName(4, zh, reasonCode: 'refund_cascade'), zh.refundLabel);
    expect(detailTypeName(4, en, reasonCode: 'refund_cascade'), en.refundLabel);
  });

  testWidgets('仅标签清理的用户也弹公告，只显示标签商家分区', (tester) async {
    final preview = _preview(
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>['旧标签'],
        ),
        MigrationCleanupItemDto(
          kind: 'detail_tag_links_removed',
          count: 2,
          names: <String>[],
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('数据升级确认'), findsOneWidget);
    expect(find.text('不会删除任何账单明细'), findsOneWidget);
    expect(find.text('会被清理的旧功能关联'), findsOneWidget);
    expect(find.textContaining('不会删除任何账单明细'), findsWidgets);
    expect(find.text('标签与商家'), findsOneWidget);
    expect(find.textContaining('用户自建空分组也计入'), findsOneWidget);
    expect(find.textContaining('关联清理，账单保留'), findsWidgets);
    expect(find.textContaining('删除标签'), findsOneWidget);
    expect(find.textContaining('共 1 项设置 · 旧标签'), findsOneWidget);
    expect(find.textContaining('删除明细标签关联'), findsOneWidget);
    expect(find.textContaining('共 2 条关联'), findsOneWidget);
    expect(find.textContaining('笔'), findsNothing);
    expect(find.textContaining('重记'), findsNothing);
    // 无删除记录/预算/组合拆单：对应分区不显示。
    expect(find.textContaining('将删除'), findsNothing);
    expect(find.textContaining('不可恢复'), findsNothing);
    expect(find.text('旧预算隐藏范围'), findsNothing);
    expect(find.textContaining('组合记账组已拆分'), findsNothing);
    expect(find.text('暂不升级，退出'), findsOneWidget);
    expect(find.text('我已了解，继续升级'), findsOneWidget);
  });

  testWidgets('有删除：醒目分区写清将删除 N 笔账单明细并提示截图/不可恢复，其余关联清理单列', (tester) async {
    final preview = _preview(
      deleted: <DeletedDetailDto>[_deleted()],
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'non_borrow_split_records_deleted',
          count: 1,
          amountCents: 1500,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'member_split_links_cleaned',
          count: 2,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>['旧标签'],
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('将删除 1 笔账单明细'), findsOneWidget);
    expect(find.textContaining('若需保留请先截图/导出'), findsOneWidget);
    expect(find.textContaining('删除后不可恢复'), findsWidgets);
    expect(find.textContaining('12-01 12:30'), findsOneWidget);
    expect(find.text('不会删除任何账单明细'), findsNothing);
    expect(find.text('其余关联清理（不删除账单）'), findsOneWidget);
    expect(find.text('这些关联清理不删除账单。'), findsOneWidget);
    expect(find.textContaining('共 2 条关联'), findsOneWidget);
    expect(find.textContaining('共 1 项设置 · 旧标签'), findsOneWidget);
    // deleted_details 汇总项不再在关联清理里重复出现。
    expect(find.textContaining('旧成员分摊记录 · 共'), findsNothing);
  });

  testWidgets('只含旧 BORROW 组合组被拆单：显示组合拆分项/组合名与明细', (tester) async {
    final preview = _preview(
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'combo_groups_split_cleared',
          count: 1,
          names: <String>['聚餐'],
        ),
      ],
      combos: <ComboSplitDetailDto>[_combo()],
    );
    await tester.pumpWidget(
      _host(MigrationPreviewDialog(preview: preview, onConfirm: () async {})),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('组合记账组已拆分'), findsOneWidget);
    expect(find.textContaining('共 1 项设置 · 聚餐'), findsOneWidget);
    expect(find.textContaining('笔'), findsNothing);
    expect(find.textContaining('借出'), findsOneWidget);
    expect(find.textContaining('旧友（已删除）'), findsOneWidget);
    expect(find.textContaining('旧组合借贷'), findsOneWidget);
    expect(find.text('标签与商家'), findsNothing);
    expect(find.textContaining('将删除'), findsNothing);
  });

  testWidgets('全清单：删除记录/成员分摊/预算/筛选模板/自动映射逐条显示', (tester) async {
    final preview = _preview(
      deleted: <DeletedDetailDto>[_deleted()],
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'non_borrow_split_records_deleted',
          count: 1,
          amountCents: 1500,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'member_split_links_cleaned',
          count: 3,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'loan_counterparties_cleared',
          count: 1,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'budget_items_scope_cleaned',
          count: 2,
          names: <String>['餐饮预算'],
        ),
        MigrationCleanupItemDto(
          kind: 'saved_filter_fields_cleaned',
          count: 1,
          names: <String>['我的筛选'],
        ),
        MigrationCleanupItemDto(
          kind: 'template_fields_cleaned',
          count: 1,
          names: <String>['早餐模板'],
        ),
        MigrationCleanupItemDto(
          kind: 'auto_maps_removed',
          count: 4,
          names: <String>[],
        ),
      ],
    );
    await tester.pumpWidget(
      _host(MigrationPreviewDialog(preview: preview, onConfirm: () async {})),
    );
    await tester.pumpAndSettle();

    expect(find.text('将删除 1 笔账单明细'), findsOneWidget);
    expect(find.textContaining('若需保留请先截图/导出'), findsOneWidget);
    expect(find.textContaining('删除后不可恢复'), findsWidgets);
    expect(find.textContaining('12-01 12:30'), findsOneWidget);
    expect(find.textContaining('旧分摊记录'), findsOneWidget);
    expect(find.textContaining('甲: 10.00 / 乙: 5.00'), findsOneWidget);
    expect(find.textContaining('旧成员分摊记录'), findsWidgets);
    expect(find.text('其余关联清理（不删除账单）'), findsOneWidget);
    expect(find.text('这些关联清理不删除账单。'), findsOneWidget);
    expect(find.textContaining('成员分摊关联（关联清理，账单保留）'), findsOneWidget);
    expect(find.textContaining('共 3 条关联'), findsOneWidget);
    expect(find.textContaining('借贷对方（关联清理，账单保留）'), findsOneWidget);
    expect(find.textContaining('共 1 条关联'), findsOneWidget);
    expect(find.text('旧预算隐藏范围'), findsOneWidget);
    expect(find.textContaining('餐饮预算'), findsOneWidget);
    expect(find.textContaining('保存的筛选'), findsOneWidget);
    expect(find.textContaining('我的筛选'), findsOneWidget);
    expect(find.textContaining('模板'), findsWidgets);
    expect(find.textContaining('早餐模板'), findsOneWidget);
    expect(find.textContaining('自动映射'), findsOneWidget);
    expect(find.textContaining('共 4 项设置'), findsOneWidget);
    // 没有标签/商家/组合拆单项时不显示分区。
    expect(find.text('标签与商家'), findsNothing);
    expect(find.textContaining('组合记账组已拆分'), findsNothing);
  });

  testWidgets('确认失败显示本地化错误并可重试；成功后再次确认', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: _preview(
            cleanup: const <MigrationCleanupItemDto>[
              MigrationCleanupItemDto(
                kind: 'tags_removed',
                count: 1,
                names: <String>[],
              ),
            ],
          ),
          onConfirm: () async {
            calls += 1;
            if (calls == 1) {
              throw const BridgeError(
                message: '非法数据: MIGRATION_ERR:preview_changed: secret',
              );
            }
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('数据已发生变化，请重新预览后再确认'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.textContaining('MIGRATION_ERR'), findsNothing);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await tester.pumpAndSettle();
    expect(calls, 2);
  });

  testWidgets('showMigrationPreviewDialog：不可返回关闭，确认/取消返回结果', (tester) async {
    final preview = _preview(
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>['旧标签'],
        ),
      ],
      hasChanges: true,
      announcementRequired: true,
    );
    bool? result;
    var confirmed = 0;
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) => TextButton(
            onPressed: () async {
              result = await showMigrationPreviewDialog(
                context,
                preview: preview,
                onConfirm: () async => confirmed += 1,
                onCancel: () async {},
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('migration-preview-dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(confirmed, 1);
    expect(find.byKey(const Key('migration-preview-dialog')), findsNothing);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('migration-preview-cancel')));
    await tester.pumpAndSettle();
    expect(result, isFalse);
  });

  testWidgets('英文文案：标签文字/分区/按钮', (tester) async {
    final preview = _preview(
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          names: <String>['Old tag'],
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Confirm data upgrade'), findsOneWidget);
    expect(find.text('No entries will be deleted'), findsOneWidget);
    expect(find.text('Legacy feature links to be cleaned'), findsOneWidget);
    expect(find.text('Tags and merchants'), findsOneWidget);
    expect(find.textContaining('1 settings · Old tag'), findsOneWidget);
    expect(find.textContaining('entries kept'), findsWidgets);
    expect(find.text('I understand, continue'), findsOneWidget);
    expect(find.text('Not now, exit'), findsOneWidget);
  });

  testWidgets('英文有删除文案：将删除 N 笔与不可恢复提示', (tester) async {
    final preview = _preview(
      deleted: <DeletedDetailDto>[_deleted()],
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'member_split_links_cleaned',
          count: 2,
          names: <String>[],
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          onConfirm: () async {},
          onCancel: () async {},
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 entry will be deleted'), findsOneWidget);
    expect(
      find.textContaining('Take screenshots or export first'),
      findsOneWidget,
    );
    expect(find.textContaining('cannot be undone'), findsWidgets);
    expect(
      find.text('Other link cleanup (no entries deleted)'),
      findsOneWidget,
    );
    expect(
      find.text('These link cleanups do not delete any entries.'),
      findsOneWidget,
    );
    expect(find.textContaining('2 links'), findsOneWidget);
  });

  testWidgets('空清单（零变化）无空分区，不崩', (tester) async {
    final preview = _preview(hasChanges: false, announcementRequired: false);
    await tester.pumpWidget(
      _host(MigrationPreviewDialog(preview: preview, onConfirm: () async {})),
    );
    await tester.pumpAndSettle();
    expect(find.text('数据升级确认'), findsOneWidget);
    expect(find.textContaining('将删除'), findsNothing);
    expect(find.text('会被清理的旧功能关联'), findsNothing);
    expect(find.text('将被清理的数据'), findsNothing);
    expect(find.text('标签与商家'), findsNothing);
    expect(find.text('旧预算隐藏范围'), findsNothing);
    expect(find.textContaining('组合记账组已拆分'), findsNothing);
  });

  testWidgets('显式 0 位币种：删除/清理/组合金额整数 half-up，保留 currencyName', (tester) async {
    const jpy = CurrencyInfo(id: 7, code: 'JPY', symbol: '¥', decimals: 0);
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(amountCents: 12350, currencyName: 'JPY', shareSummary: ''),
      ],
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 1,
          amountCents: 12350,
          names: <String>['旧标签'],
        ),
      ],
      combos: <ComboSplitDetailDto>[_combo(amountCents: 12350)],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          currency: jpy,
          onConfirm: () async {},
          onCancel: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('124 JPY'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
    expect(find.textContaining('.00'), findsNothing);
    // 清理汇总项与组合拆单行同按 0 位整数展示。
    expect(find.textContaining('旧标签 · 124'), findsOneWidget);
    expect(find.textContaining('124'), findsWidgets);
  });

  testWidgets('未显式传币种时读取 CurrencyScope；无 scope 兜底 2 位', (tester) async {
    const jpy = CurrencyInfo(id: 7, code: 'JPY', symbol: '¥', decimals: 0);
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(amountCents: 12350, shareSummary: ''),
      ],
    );
    await tester.pumpWidget(
      _host(
        CurrencyScope(
          currency: jpy,
          legacyAuditReadOnly: false,
          child: MigrationPreviewDialog(
            preview: preview,
            onConfirm: () async {},
            onCancel: () async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('124'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);

    await tester.pumpWidget(
      _host(MigrationPreviewDialog(preview: preview, onConfirm: () async {})),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('123.50'), findsOneWidget);
  });

  testWidgets('showMigrationPreviewDialog 透传 currency；未传时按当前 scope 兜底', (
    tester,
  ) async {
    const jpy = CurrencyInfo(id: 7, code: 'JPY', symbol: '¥', decimals: 0);
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(amountCents: 12350, shareSummary: ''),
      ],
    );
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) => TextButton(
            onPressed: () => showMigrationPreviewDialog(
              context,
              preview: preview,
              currency: jpy,
            ),
            child: const Text('open-explicit'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-explicit'));
    await tester.pumpAndSettle();
    expect(find.textContaining('124'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
    await tester.tap(find.byKey(const Key('migration-preview-confirm')));
    await tester.pumpAndSettle();

    // 恢复路径未改 DTO：不传 currency 时按当前作用域币种兜底 0 位。
    await tester.pumpWidget(
      _scopeHost(
        Builder(
          builder: (BuildContext context) => TextButton(
            onPressed: () =>
                showMigrationPreviewDialog(context, preview: preview),
            child: const Text('open-scope'),
          ),
        ),
        jpy,
      ),
    );
    await tester.tap(find.text('open-scope'));
    await tester.pumpAndSettle();
    expect(find.textContaining('124'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
    await tester.tap(find.byKey(const Key('migration-preview-cancel')));
    await tester.pumpAndSettle();
  });

  testWidgets('多账本混合行仍共用单个币种 decimals（已知限制锁定）', (tester) async {
    const jpy = CurrencyInfo(id: 7, code: 'JPY', symbol: '¥', decimals: 0);
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(
          id: 9,
          amountCents: 12350,
          bookName: '账本A',
          currencyName: 'JPY',
          shareSummary: '',
        ),
        _deleted(
          id: 10,
          amountCents: 23450,
          bookName: '账本B',
          currencyName: '旧币',
          shareSummary: '',
        ),
      ],
    );
    await tester.pumpWidget(
      _host(
        MigrationPreviewDialog(
          preview: preview,
          currency: jpy,
          onConfirm: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('124 JPY'), findsOneWidget);
    expect(find.textContaining('235 旧币'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
    expect(find.textContaining('234.50'), findsNothing);
  });

  test('RstarStringsEn 标签文案与中文不同', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    expect(zh.migrationV12CleanupComboSplit, '组合记账组已拆分（账单保留）');
    expect(
      en.migrationV12CleanupComboSplit,
      isNot(zh.migrationV12CleanupComboSplit),
    );
  });

  testWidgets('迁移对话框长清单 320dp 1.5x 不溢出并输出合成截图', (tester) async {
    final preview = _preview(
      deleted: <DeletedDetailDto>[
        _deleted(),
        _deleted(id: 10, reasonCode: 'corrupt_share'),
      ],
      cleanup: const <MigrationCleanupItemDto>[
        MigrationCleanupItemDto(
          kind: 'non_borrow_split_records_deleted',
          count: 2,
          amountCents: 3000,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'member_split_links_cleaned',
          count: 3,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'loan_counterparties_cleared',
          count: 1,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'tags_removed',
          count: 2,
          names: <String>['旧标签', '工作'],
        ),
        MigrationCleanupItemDto(
          kind: 'shops_removed',
          count: 1,
          names: <String>['老店'],
        ),
        MigrationCleanupItemDto(
          kind: 'budget_items_scope_cleaned',
          count: 1,
          names: <String>['餐饮预算'],
        ),
        MigrationCleanupItemDto(
          kind: 'saved_filter_fields_cleaned',
          count: 1,
          names: <String>['我的筛选'],
        ),
        MigrationCleanupItemDto(
          kind: 'template_fields_cleaned',
          count: 1,
          names: <String>['早餐模板'],
        ),
        MigrationCleanupItemDto(
          kind: 'auto_maps_removed',
          count: 2,
          names: <String>[],
        ),
        MigrationCleanupItemDto(
          kind: 'combo_groups_split_cleared',
          count: 1,
          names: <String>['聚餐'],
        ),
      ],
      combos: <ComboSplitDetailDto>[_combo()],
    );
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final shotKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: _host(
          MigrationPreviewDialog(
            preview: preview,
            onConfirm: () async {},
            onCancel: () async {},
          ),
          textScale: 1.5,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _saveShot(tester, shotKey, 'SCOPE59_migration_dialog_320_1_5x.png');
  });
}
