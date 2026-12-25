// 账户初始化清单审阅/确认与导出（93-P2-11）widget 测试。
//
// 覆盖：预检只读与取消零写入、目标/计数/items/openingIgnored 展示、
// updateCandidate 勾选 trim/去重/顺序、提交参数与成功/拒绝/异常、
// 版本拒绝与缓存副本清理、导出成功/取消/同名阻断、小屏与 2000 行虚拟列表。

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const int _fixedNow = 1766300000000;
const int _offsetMs = 8 * 3600 * 1000;

RstarStrings _strings(String locale) =>
    locale == 'zh' ? const RstarStringsZh() : const RstarStringsEn();

AppInfo _appInfo({int bookId = 1, String bookName = '日常账本'}) => AppInfo(
  bookId: bookId,
  bookName: bookName,
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

CsvRowIssueDto _issue(int line, String code, {String reason = ''}) =>
    CsvRowIssueDto(line: line, code: code, reason: reason);

AccountInitPlanItemDto _item(
  int line,
  String name, {
  int kind = 0,
  String icon = '',
  String currencyCode = 'CNY',
  int opening = 0,
  int limit = 0,
  int billing = 0,
  int repay = 0,
  bool includeInNet = true,
  AccountInitActionDto action = AccountInitActionDto.create,
  bool openingIgnored = false,
}) => AccountInitPlanItemDto(
  line: line,
  name: name,
  kind: kind,
  icon: icon,
  currencyCode: currencyCode,
  openingBalanceCents: opening,
  limitCents: limit,
  billingDate: billing,
  repayDate: repay,
  includeInNet: includeInNet,
  action: action,
  openingIgnored: openingIgnored,
);

AccountInitPreflightDto _preflight({
  String bookName = '日常账本',
  String formatVersion = 'rstar-account-init-v1',
  String sourceSha256 = 'sha-account-init-1',
  int total = 1,
  int createCount = 1,
  int keepCount = 0,
  int updateCandidateCount = 0,
  int invalidRows = 0,
  List<CsvRowIssueDto> issues = const <CsvRowIssueDto>[],
  List<AccountInitPlanItemDto>? items,
}) => AccountInitPreflightDto(
  bookId: 1,
  bookName: bookName,
  formatVersion: formatVersion,
  sourceSha256: sourceSha256,
  total: total,
  createCount: createCount,
  keepCount: keepCount,
  updateCandidateCount: updateCandidateCount,
  invalidRows: invalidRows,
  issues: issues,
  items:
      items ??
      (total > 0 && invalidRows == 0
          ? <AccountInitPlanItemDto>[_item(3, '现金')]
          : const <AccountInitPlanItemDto>[]),
);

AccountInitReportDto _report({
  int bookId = 1,
  int total = 1,
  int created = 1,
  int updated = 0,
  int kept = 0,
  int invalidRows = 0,
  List<CsvRowIssueDto> issues = const <CsvRowIssueDto>[],
}) => AccountInitReportDto(
  bookId: bookId,
  total: total,
  created: created,
  updated: updated,
  kept: kept,
  invalidRows: invalidRows,
  issues: issues,
);

AccountInitExportDto _exportDto(String path, {int accounts = 3}) =>
    AccountInitExportDto(
      path: path,
      accounts: accounts,
      formatVersion: 'rstar-account-init-v1',
    );

class _PreflightCall {
  _PreflightCall(this.path);
  final String path;
}

class _CommitCall {
  _CommitCall({
    required this.path,
    required this.expectedSourceSha256,
    required this.updateExistingNames,
  });
  final String path;
  final String expectedSourceSha256;
  final List<String> updateExistingNames;
}

class _ExportCall {
  _ExportCall(this.dir, this.bookId);
  final String dir;
  final int bookId;
}

class _Capture {
  final List<_PreflightCall> preflightCalls = <_PreflightCall>[];
  final List<_CommitCall> commitCalls = <_CommitCall>[];
  final List<_ExportCall> exportCalls = <_ExportCall>[];
  final List<String> saveNames = <String>[];
  final List<String> savePaths = <String>[];
  int pickCalls = 0;
  int listBatchesCalls = 0;
  int saveCalls = 0;
}

PhotoPackageGateway _gateway(
  _Capture cap, {
  Future<PickedFile> Function()? pickFile,
  Future<AccountInitPreflightDto> Function(String path)? preflight,
  Future<AccountInitReportDto> Function(_CommitCall call)? commit,
  Future<AccountInitExportDto> Function(_ExportCall call)? exportAccountInit,
  Future<bool?> Function(String path, String name)? saveFileAs,
  String? backupDir,
  AppInfo? appInfo,
}) => PhotoPackageGateway(
  openDbFn: () async => appInfo ?? _appInfo(),
  listBatchesFn: (bookId, limit) async {
    cap.listBatchesCalls++;
    return const <ImportBatchDto>[];
  },
  refreshPhotoCacheFn: () async {},
  pickFileFn: () async {
    cap.pickCalls++;
    final handler = pickFile;
    if (handler == null) throw StateError('unexpected pickFile');
    return handler();
  },
  accountInitPreflightFn: (path) async {
    cap.preflightCalls.add(_PreflightCall(path));
    final handler = preflight;
    if (handler == null) throw StateError('unexpected accountInitPreflight');
    return handler(path);
  },
  accountInitCommitFn:
      ({
        required String path,
        required String expectedSourceSha256,
        required List<String> updateExistingNames,
      }) async {
        final call = _CommitCall(
          path: path,
          expectedSourceSha256: expectedSourceSha256,
          updateExistingNames: <String>[...updateExistingNames],
        );
        cap.commitCalls.add(call);
        final handler = commit;
        if (handler == null) throw StateError('unexpected accountInitCommit');
        return handler(call);
      },
  accountInitExportFn: ({required String dir, required int bookId}) async {
    final call = _ExportCall(dir, bookId);
    cap.exportCalls.add(call);
    final handler = exportAccountInit;
    if (handler == null) throw StateError('unexpected accountInitExport');
    return handler(call);
  },
  backupDirFn: () async => backupDir ?? Directory.systemTemp.path,
  saveFileAsFn: (path, name) async {
    cap.saveCalls++;
    cap.savePaths.add(path);
    cap.saveNames.add(name);
    final handler = saveFileAs;
    if (handler == null) return true;
    return handler(path, name);
  },
  nowMsFn: () => _fixedNow,
  utcOffsetMsFn: () => _offsetMs,
);

Future<PickedFile> _pick(
  String path, {
  String name = '合成账户清单.csv',
  bool cacheCopy = false,
}) async => PickedFile(path: path, name: name, cacheCopy: cacheCopy);

Future<void> _pumpPage(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
  CurrencyInfo? currency,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final page = ImportExportPage(gateway: gateway);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      locale: Locale(locale),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: buildLightTheme(),
      home: currency == null
          ? page
          : CurrencyScope(
              currency: currency,
              legacyAuditReadOnly: false,
              child: page,
            ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 400));
}

Finder _key(String key) => find.byKey(ValueKey<String>(key));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _tapKey(WidgetTester tester, String key) =>
    _tap(tester, _key(key));

Future<void> _openAccountReview(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
  CurrencyInfo? currency,
}) async {
  await _pumpPage(
    tester,
    gateway,
    locale: locale,
    size: size,
    currency: currency,
  );
  await _tapKey(tester, 'account_init_import_entry');
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
}

Future<void> _openExportTab(
  WidgetTester tester,
  PhotoPackageGateway gateway, {
  String locale = 'zh',
  Size size = const Size(1100, 4000),
}) async {
  await _pumpPage(tester, gateway, locale: locale, size: size);
  final s = _strings(locale);
  await tester.tap(find.text(s.ioTabExport));
  await tester.pumpAndSettle();
}

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

File _syntheticFile(Directory dir, String name) {
  final f = File('${dir.path}${Platform.pathSeparator}$name');
  f.writeAsStringSync('synthetic content');
  return f;
}

List<String> _mockClipboard() {
  final copied = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments;
      if (args is Map) {
        final text = args['text'];
        if (text is String) copied.add(text);
      }
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  testWidgets('预检只读展示目标/计数/items/openingIgnored，确认前零提交，取消清理缓存副本', (
    tester,
  ) async {
    final dir = _tempDir('rstar-account-init-basic-');
    final file = _syntheticFile(dir, '账户清单.csv');
    final cap = _Capture();
    final pre = _preflight(
      bookName: '旅行账本',
      sourceSha256: 'sha-basic-1',
      total: 4,
      createCount: 1,
      keepCount: 1,
      updateCandidateCount: 2,
      items: <AccountInitPlanItemDto>[
        _item(
          3,
          '现金',
          icon: '',
          opening: 12345,
          limit: 0,
          billing: 0,
          repay: 0,
          includeInNet: true,
          action: AccountInitActionDto.create,
        ),
        _item(
          4,
          '信用卡',
          kind: 2,
          icon: '💳',
          currencyCode: 'USD',
          opening: -500,
          limit: 1000000,
          billing: 12,
          repay: 25,
          includeInNet: false,
          action: AccountInitActionDto.updateCandidate,
          openingIgnored: true,
        ),
        _item(
          5,
          '招行',
          kind: 1,
          icon: '🏦',
          opening: 0,
          limit: 0,
          billing: 0,
          repay: 0,
          includeInNet: true,
          action: AccountInitActionDto.keepExisting,
        ),
        _item(
          6,
          '花呗',
          kind: 7,
          icon: '🧾',
          opening: 800,
          limit: 0,
          billing: 0,
          repay: 0,
          includeInNet: false,
          action: AccountInitActionDto.updateCandidate,
          openingIgnored: true,
        ),
      ],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, name: '账户清单.csv', cacheCopy: true),
      preflight: (path) async => pre,
    );
    await _openAccountReview(tester, gateway);

    expect(cap.pickCalls, 1);
    expect(cap.preflightCalls, hasLength(1));
    expect(cap.preflightCalls.single.path, file.path);
    expect(cap.commitCalls, isEmpty);
    expect(cap.listBatchesCalls, 1);

    expect(
      tester.widget<Text>(_key('account_init_target_book')).data,
      '将应用到：旅行账本',
    );
    final confirmTarget = tester.widget<CheckboxListTile>(
      _key('account_init_confirm_target'),
    );
    expect(confirmTarget.value, isFalse);
    expect(
      find.descendant(
        of: _key('account_init_confirm_target'),
        matching: find.text(zh.accountInitConfirmTarget),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _key('account_init_file_name'),
        matching: find.text('账户清单.csv'),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.accountInitTotalCount(4)), findsOneWidget);
    expect(find.text(zh.accountInitCreateCount(1)), findsOneWidget);
    expect(find.text(zh.accountInitKeepCount(1)), findsOneWidget);
    expect(find.text(zh.accountInitUpdateCount(2)), findsOneWidget);
    expect(find.text(zh.accountInitInvalidCount(0)), findsOneWidget);
    expect(
      tester.widget<Text>(_key('account_init_sequential_hint')).data,
      zh.accountInitSequentialHint,
    );
    expect(
      tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
      isNull,
    );
    expect(_key('account_init_items_list'), findsOneWidget);
    expect(_key('account_init_item_3'), findsOneWidget);
    expect(_key('account_init_item_icon_3'), findsNothing);
    expect(_key('account_init_item_icon_4'), findsOneWidget);
    expect(tester.widget<Text>(_key('account_init_item_name_3')).data, '现金');
    expect(
      tester.widget<Text>(_key('account_init_item_line_3')).data,
      zh.accountInitItemLine(3),
    );
    expect(
      tester.widget<Text>(_key('account_init_action_3')).data,
      zh.accountInitActionCreate,
    );
    expect(find.text(zh.accountInitActionKeep), findsOneWidget);
    expect(find.text(zh.accountInitActionUpdate), findsNWidgets(2));
    expect(
      tester.widget<Text>(_key('account_init_item_kind_3')).data,
      zh.accountKindName(0),
    );
    expect(
      tester.widget<Text>(_key('account_init_item_kind_4')).data,
      zh.accountKindName(2),
    );
    expect(find.text(zh.accountInitCurrency('USD')), findsOneWidget);
    expect(find.text(zh.accountInitOpeningLabel('123.45')), findsOneWidget);
    expect(find.text(zh.accountInitOpeningLabel('-5.00')), findsOneWidget);
    expect(
      find.text(zh.accountInitLimitLabel(zh.accountInitNone)),
      findsNWidgets(3),
    );
    expect(find.text(zh.accountInitLimitLabel('10000.00')), findsOneWidget);
    expect(find.text(zh.accountInitBillingDay(0)), findsNWidgets(3));
    expect(find.text(zh.accountInitBillingDay(12)), findsOneWidget);
    expect(find.text(zh.accountInitRepayDay(0)), findsNWidgets(3));
    expect(find.text(zh.accountInitRepayDay(25)), findsOneWidget);
    expect(find.text(zh.accountInitIncludeInNet(true)), findsNWidgets(2));
    expect(find.text(zh.accountInitIncludeInNet(false)), findsNWidgets(2));
    expect(find.text(zh.accountInitOpeningIgnored), findsNWidgets(2));
    expect(_key('account_init_opening_ignored_4'), findsOneWidget);
    expect(_key('account_init_opening_ignored_6'), findsOneWidget);
    expect(_key('account_init_opening_ignored_3'), findsNothing);

    // 只有 UpdateCandidate 有独立复选框，默认未勾选。
    expect(_key('account_init_update_4'), findsOneWidget);
    expect(_key('account_init_update_6'), findsOneWidget);
    expect(_key('account_init_update_3'), findsNothing);
    expect(_key('account_init_update_5'), findsNothing);
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_4')).value,
      isFalse,
    );
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_6')).value,
      isFalse,
    );

    // 未确认账本 -> 仍禁用；确认后启用，但取消不提交并清理缓存副本。
    await _tapKey(tester, 'account_init_confirm_target');
    await _tapKey(tester, 'account_init_cancel');
    await _flush(tester);
    expect(cap.commitCalls, isEmpty);
    expect(_key('account_init_review_section'), findsNothing);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('勾选更新项按 items 顺序 trim 去重提交，成功显示 created/updated/kept，无批次/无撤销', (
    tester,
  ) async {
    final dir = _tempDir('rstar-account-init-submit-');
    final file = _syntheticFile(dir, '更新混合.csv');
    final cap = _Capture();
    final pre = _preflight(
      sourceSha256: 'sha-submit-1',
      total: 5,
      createCount: 1,
      keepCount: 1,
      updateCandidateCount: 3,
      items: <AccountInitPlanItemDto>[
        _item(
          3,
          '  乙  ',
          action: AccountInitActionDto.updateCandidate,
          openingIgnored: true,
        ),
        _item(
          4,
          '甲',
          action: AccountInitActionDto.updateCandidate,
          openingIgnored: true,
        ),
        _item(
          5,
          '乙 ',
          action: AccountInitActionDto.updateCandidate,
          openingIgnored: true,
        ),
        _item(6, '新账户', action: AccountInitActionDto.create),
        _item(7, '旧账户', action: AccountInitActionDto.keepExisting),
      ],
    );
    final completer = Completer<AccountInitReportDto>();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      commit: (call) => completer.future,
    );
    await _openAccountReview(tester, gateway);
    final batchesBefore = cap.listBatchesCalls;

    expect(_key('account_init_update_6'), findsNothing);
    expect(_key('account_init_update_7'), findsNothing);
    // 故意乱序勾选并包含 trim 后重名项（嵌套列表虚拟构建，按项滚动）。
    final nestedScrollable = find.descendant(
      of: _key('account_init_items_list'),
      matching: find.byType(Scrollable),
    );
    await _tapKey(tester, 'account_init_update_3');
    await tester.pump();
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_3')).value,
      isTrue,
    );
    await tester.scrollUntilVisible(
      _key('account_init_update_4'),
      80,
      scrollable: nestedScrollable,
    );
    await _tapKey(tester, 'account_init_update_4');
    await tester.pump();
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_4')).value,
      isTrue,
    );
    await tester.scrollUntilVisible(
      _key('account_init_update_5'),
      120,
      scrollable: nestedScrollable,
    );
    // 第 5 行 trim 后同名：同一次选择只收录一次（去重）。
    await tester.pump();
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_5')).value,
      isTrue,
    );

    await _tapKey(tester, 'account_init_confirm_target');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
      isNotNull,
    );
    await _tapKey(tester, 'account_init_confirm');
    await tester.pump();
    expect(cap.commitCalls, hasLength(1));
    final call = cap.commitCalls.single;
    expect(call.path, file.path);
    expect(call.expectedSourceSha256, 'sha-submit-1');
    expect(call.updateExistingNames, <String>['乙', '甲']);
    expect(_key('account_init_submitting'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('account_init_submitting')).data,
      '${zh.accountInitApplying}…',
    );
    expect(
      tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(_key('account_init_cancel')).onPressed,
      isNull,
    );
    expect(
      tester
          .widget<CheckboxListTile>(_key('account_init_confirm_target'))
          .onChanged,
      isNull,
    );
    expect(
      tester.widget<CheckboxListTile>(_key('account_init_update_5')).onChanged,
      isNull,
    );
    await tester.tap(_key('account_init_confirm'), warnIfMissed: false);
    await tester.pump();
    expect(cap.commitCalls, hasLength(1));

    completer.complete(
      _report(total: 5, created: 1, updated: 2, kept: 1, invalidRows: 0),
    );
    await _flush(tester);

    expect(cap.commitCalls, hasLength(1));
    expect(cap.listBatchesCalls, batchesBefore);
    expect(_key('account_init_review_section'), findsNothing);
    expect(_key('account_init_result_card'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('account_init_result_summary')).data,
      '新建 1，更新 2，保持不动 1',
    );
    expect(
      tester.widget<Text>(_key('account_init_result_total')).data,
      zh.accountInitResultTotal(5),
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitDone(1, 2, 1)),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.undoImport), findsNothing);
    expect(_key('account_init_result_undo'), findsNothing);
    expect(file.existsSync(), isFalse);

    await _tapKey(tester, 'account_init_result_close');
    await tester.pump();
    expect(_key('account_init_result_card'), findsNothing);
  });

  testWidgets('invalidRows>0 展示脱敏 issues 可展开、无跳过勾选并禁用提交', (tester) async {
    final dir = _tempDir('rstar-account-init-invalid-');
    final file = _syntheticFile(dir, '有错清单.csv');
    final cap = _Capture();
    final pre = _preflight(
      sourceSha256: 'sha-invalid-1',
      total: 4,
      createCount: 1,
      keepCount: 0,
      updateCandidateCount: 0,
      invalidRows: 3,
      issues: <CsvRowIssueDto>[
        _issue(4, 'account_name_invalid', reason: '后端脱敏原因文本'),
        _issue(5, 'FX_ERR:currency_invalid', reason: 'FX_ERR:currency_invalid'),
        _issue(6, 'unknown_row_code', reason: '未知码脱敏说明'),
      ],
      items: <AccountInitPlanItemDto>[_item(3, '现金')],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
    );
    await _openAccountReview(tester, gateway);

    expect(
      tester.widget<Text>(_key('account_init_invalid_notice')).data,
      '清单有错误，修正源文件后重新导入',
    );
    expect(_key('account_init_issues_card'), findsOneWidget);
    expect(_key('account_init_issues_list'), findsOneWidget);
    final issuesCard = _key('account_init_issues_card');
    expect(
      find.descendant(of: issuesCard, matching: find.byType(Checkbox)),
      findsNothing,
    );
    expect(
      find.descendant(of: issuesCard, matching: find.byType(CheckboxListTile)),
      findsNothing,
    );
    expect(
      find.text(zh.importIssueLine(4, zh.accountInitErrNameInvalid)),
      findsOneWidget,
    );
    expect(
      find.text(zh.importIssueLine(5, zh.accountInitErrCurrencyInvalid)),
      findsOneWidget,
    );
    expect(find.text(zh.importIssueLine(6, '未知码脱敏说明')), findsOneWidget);
    expect(find.textContaining('unknown_row_code'), findsNothing);
    expect(find.textContaining('FX_ERR:'), findsNothing);
    expect(_key('account_init_issue_reason_6'), findsNothing);
    await _tapKey(tester, 'account_init_issue_toggle_6');
    expect(
      tester.widget<Text>(_key('account_init_issue_reason_6')).data,
      contains('未知码脱敏说明'),
    );
    expect(
      tester.widget<Text>(_key('account_init_issue_reason_6')).data,
      isNot(contains('unknown_row_code')),
    );

    await _tapKey(tester, 'account_init_confirm_target');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
      isNull,
    );
    expect(cap.commitCalls, isEmpty);
    expect(_key('account_init_result_card'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitDone(0, 0, 0)),
      ),
      findsNothing,
    );

    await _tapKey(tester, 'account_init_cancel');
    await _flush(tester);
    expect(_key('account_init_review_section'), findsNothing);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('空清单禁用提交并提示没有账户；顺序提示无同事务合并/撤销承诺', (tester) async {
    final dir = _tempDir('rstar-account-init-empty-');
    final file = _syntheticFile(dir, '空清单.csv');
    final cap = _Capture();
    final pre = _preflight(
      total: 0,
      createCount: 0,
      keepCount: 0,
      updateCandidateCount: 0,
      invalidRows: 0,
      items: const <AccountInitPlanItemDto>[],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path),
      preflight: (path) async => pre,
    );
    await _openAccountReview(tester, gateway);

    expect(
      tester.widget<Text>(_key('account_init_empty_notice')).data,
      zh.accountInitEmptyNotice,
    );
    expect(
      tester.widget<Text>(_key('account_init_sequential_hint')).data,
      '先导入账户初始化清单，再导入标准流水；账户清单单独提交，不会和流水合并在一起',
    );
    expect(find.textContaining('同事务'), findsNothing);
    expect(find.textContaining('撤销'), findsNothing);
    await _tapKey(tester, 'account_init_confirm_target');
    await tester.pump();
    expect(
      tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
      isNull,
    );
    expect(cap.commitCalls, isEmpty);
    expect(_key('account_init_items_list'), findsNothing);
    // cacheCopy=false：取消保留用户源文件。
    await _tapKey(tester, 'account_init_cancel');
    await _flush(tester);
    expect(file.existsSync(), isTrue);
  });

  testWidgets('提交返回 invalidRows>0 报告按失败处理，无成功 toast/结果卡，展示 issues 可关闭', (
    tester,
  ) async {
    final dir = _tempDir('rstar-account-init-reject-');
    final file = _syntheticFile(dir, '拒绝.csv');
    final cap = _Capture();
    final copied = _mockClipboard();
    final pre = _preflight(
      sourceSha256: 'sha-reject-1',
      total: 1,
      createCount: 1,
      items: <AccountInitPlanItemDto>[_item(3, '现金')],
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => pre,
      commit: (call) async => _report(
        total: 1,
        created: 0,
        updated: 0,
        kept: 0,
        invalidRows: 1,
        issues: <CsvRowIssueDto>[
          _issue(3, 'account_ambiguous', reason: '同名账户不止一个'),
        ],
      ),
    );
    await _openAccountReview(tester, gateway);
    await _tapKey(tester, 'account_init_confirm_target');
    await _tapKey(tester, 'account_init_confirm');
    await _flush(tester);

    expect(cap.commitCalls, hasLength(1));
    expect(
      tester.widget<Text>(_key('account_init_error')).data,
      zh.accountInitRejected,
    );
    expect(_key('account_init_error_card'), findsOneWidget);
    expect(
      find.text(zh.importIssueLine(3, zh.accountInitErrAmbiguous)),
      findsOneWidget,
    );
    expect(_key('account_init_result_card'), findsNothing);
    expect(find.text(zh.accountInitResultSummary(0, 0, 0)), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitDone(0, 0, 0)),
      ),
      findsNothing,
    );
    expect(find.textContaining('account_ambiguous'), findsNothing);
    expect(_key('account_init_error_copy'), findsOneWidget);
    expect(_key('account_init_close'), findsOneWidget);
    expect(_key('account_init_repreflight'), findsOneWidget);

    await _tapKey(tester, 'account_init_error_copy');
    await _flush(tester);
    expect(copied, hasLength(1));
    expect(copied.single, contains(zh.accountInitRejected));
    expect(copied.single, isNot(contains('account_ambiguous')));

    await _tapKey(tester, 'account_init_close');
    await _flush(tester);
    expect(_key('account_init_review_section'), findsNothing);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('提交抛错按稳定码本地化、不回显原始码/路径；stale 可重新预检', (tester) async {
    final cases = <(String, String)>[
      (
        'preflight_stale: /secret/path token=abc',
        zh.accountInitErrPreflightStale,
      ),
      (
        'CSV_ERR:update_selection_invalid: /secret/path',
        zh.accountInitErrUpdateSelectionInvalid,
      ),
      (
        'CSV_ERR:account_dup_in_file: /secret/path raw',
        zh.accountInitErrDupInFile,
      ),
      (
        'CSV_ERR:account_ambiguous: /secret/path raw',
        zh.accountInitErrAmbiguous,
      ),
      (
        'FX_ERR:currency_invalid: /secret/path raw',
        zh.accountInitErrCurrencyInvalid,
      ),
      (
        'CSV_ERR:invalid_header: /secret/path raw',
        zh.accountInitErrInvalidHeader,
      ),
      ('CSV_ERR:invalid_utf8: /secret/path raw', zh.accountInitErrInvalidUtf8),
      ('CSV_ERR:too_many_rows: /secret/path raw', zh.accountInitErrTooManyRows),
      ('CSV_ERR:io: /secret/path raw', zh.accountInitErrIo),
      (
        'CSV_ERR:unknown_secret_code: /secret/path raw',
        zh.accountInitErrGeneric,
      ),
    ];
    for (var i = 0; i < cases.length; i++) {
      final (message, expected) = cases[i];
      final dir = _tempDir('rstar-account-init-error-$i-');
      final file = _syntheticFile(dir, '错误$i.csv');
      final cap = _Capture();
      final pre = _preflight(
        sourceSha256: 'sha-error-$i',
        total: 1,
        createCount: 1,
        items: <AccountInitPlanItemDto>[_item(3, '现金')],
      );
      final gateway = _gateway(
        cap,
        pickFile: () async => _pick(file.path, cacheCopy: true),
        preflight: (path) async => pre,
        commit: (call) async => throw BridgeError(message: message),
      );
      await _openAccountReview(tester, gateway);
      await _tapKey(tester, 'account_init_confirm_target');
      await _tapKey(tester, 'account_init_confirm');
      await _flush(tester);

      expect(cap.commitCalls, hasLength(1), reason: message);
      expect(
        tester.widget<Text>(_key('account_init_error')).data,
        expected,
        reason: message,
      );
      expect(
        find.textContaining('/secret/path'),
        findsNothing,
        reason: message,
      );
      expect(find.textContaining('token=abc'), findsNothing, reason: message);
      expect(find.textContaining('unknown_secret_code'), findsNothing);
      expect(find.textContaining('account_dup_in_file'), findsNothing);
      expect(_key('account_init_result_card'), findsNothing, reason: message);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(zh.accountInitDone(0, 0, 0)),
        ),
        findsNothing,
        reason: message,
      );
      expect(_key('account_init_repreflight'), findsOneWidget);
      if (i == 0) {
        final preBefore = cap.preflightCalls.length;
        await _tapKey(tester, 'account_init_repreflight');
        await _flush(tester);
        expect(cap.preflightCalls, hasLength(preBefore + 1));
        expect(_key('account_init_error_card'), findsNothing);
        expect(
          tester
              .widget<CheckboxListTile>(_key('account_init_confirm_target'))
              .value,
          isFalse,
        );
        expect(
          tester.widget<FilledButton>(_key('account_init_confirm')).onPressed,
          isNull,
        );
        await _tapKey(tester, 'account_init_cancel');
      } else {
        await _tapKey(tester, 'account_init_close');
      }
      await _flush(tester);
      expect(_key('account_init_review_section'), findsNothing);
      expect(file.existsSync(), isFalse, reason: message);
    }
  });

  testWidgets('提交版本拒绝（含未知版本后缀）显示短提示与稳定 key，无原始码', (tester) async {
    final cases = <(String, String)>[
      (
        'CSV_ERR:account_init_version_unsupported: /secret/path',
        zh.accountInitErrVersionUnsupported,
      ),
      (
        'CSV_ERR:future_account_version_unsupported: /secret/path',
        zh.accountInitErrVersionUnsupported,
      ),
    ];
    for (var i = 0; i < cases.length; i++) {
      final (message, expected) = cases[i];
      final dir = _tempDir('rstar-account-init-version-$i-');
      final file = _syntheticFile(dir, '版本$i.csv');
      final cap = _Capture();
      final gateway = _gateway(
        cap,
        pickFile: () async => _pick(file.path, cacheCopy: true),
        preflight: (path) async => _preflight(sourceSha256: 'sha-version-$i'),
        commit: (call) async => throw BridgeError(message: message),
      );
      await _openAccountReview(tester, gateway);
      await _tapKey(tester, 'account_init_confirm_target');
      await _tapKey(tester, 'account_init_confirm');
      await _flush(tester);

      expect(tester.widget<Text>(_key('account_init_error')).data, expected);
      expect(_key('version_rejected_notice'), findsOneWidget);
      expect(find.text(expected), findsOneWidget);
      expect(find.textContaining('_version_unsupported'), findsNothing);
      expect(find.textContaining('/secret/path'), findsNothing);
      expect(_key('account_init_result_card'), findsNothing);
      await _tapKey(tester, 'account_init_close');
      await _flush(tester);
      expect(file.existsSync(), isFalse);
    }
  });

  testWidgets('预检版本拒绝不进审阅、全局提示为短句且不显示原始码；缓存副本清理', (tester) async {
    final dir = _tempDir('rstar-account-init-preflight-version-');
    final file = _syntheticFile(dir, '预检版本.csv');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path, cacheCopy: true),
      preflight: (path) async => throw const BridgeError(
        message: 'CSV_ERR:account_init_version_unsupported: /secret/path #rstar-account-init-v9',
      ),
    );
    await _pumpPage(tester, gateway);
    await _tapKey(tester, 'account_init_import_entry');
    await _flush(tester);

    expect(_key('version_rejected_notice'), findsOneWidget);
    expect(
      tester.widget<Text>(_key('page_error_message')).data,
      zh.accountInitErrVersionUnsupported,
    );
    expect(find.text(zh.accountInitErrVersionUnsupported), findsOneWidget);
    expect(find.textContaining('_version_unsupported'), findsNothing);
    expect(find.textContaining('/secret/path'), findsNothing);
    expect(find.textContaining('#rstar-account-init-v9'), findsNothing);
    expect(_key('account_init_review_section'), findsNothing);
    expect(cap.commitCalls, isEmpty);
    expect(file.existsSync(), isFalse);
  });

  testWidgets('缓存副本仅在 cacheCopy=true 时取消清理；用户源文件保留', (tester) async {
    final dir = _tempDir('rstar-account-init-cache-');
    final cacheFile = _syntheticFile(dir, 'cache.csv');
    final userFile = _syntheticFile(dir, 'user.csv');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(cacheFile.path, cacheCopy: true),
      preflight: (path) async => _preflight(),
    );
    await _openAccountReview(tester, gateway);
    await _tapKey(tester, 'account_init_cancel');
    await _flush(tester);
    expect(cacheFile.existsSync(), isFalse);

    final gateway2 = _gateway(
      cap,
      pickFile: () async => _pick(userFile.path, cacheCopy: false),
      preflight: (path) async => _preflight(),
    );
    await _openAccountReview(tester, gateway2);
    await _tapKey(tester, 'account_init_cancel');
    await _flush(tester);
    expect(userFile.existsSync(), isTrue);
  });

  testWidgets('账户初始化导出成功保存/清理、取消保存清理、同名阻断零保存零文件', (tester) async {
    final backup = _tempDir('rstar-account-init-backup-');
    final outDir = _tempDir('rstar-account-init-out-');
    final cap = _Capture();
    final gateway = _gateway(
      cap,
      backupDir: backup.path,
      appInfo: _appInfo(bookId: 42, bookName: '旅行账本'),
      exportAccountInit: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}account-init.csv';
        File(path).writeAsStringSync('synthetic csv');
        return _exportDto(path, accounts: 3);
      },
    );
    await _openExportTab(tester, gateway);
    await _tapKey(tester, 'account_init_export_entry');
    await _flush(tester);

    expect(cap.exportCalls, hasLength(1));
    expect(cap.exportCalls.single.dir, backup.path);
    expect(cap.exportCalls.single.bookId, 42);
    expect(cap.saveCalls, 1);
    expect(cap.saveNames.single, 'rstar-account-init-v1.csv');
    expect(File(cap.savePaths.single).existsSync(), isFalse);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitExportDone(3)),
      ),
      findsOneWidget,
    );
    expect(_key('page_error_message'), findsNothing);

    // 保存取消：清理临时文件，不显示成功。
    final cap2 = _Capture();
    String? canceledTemp;
    final gateway2 = _gateway(
      cap2,
      backupDir: backup.path,
      exportAccountInit: (call) async {
        final path = '${outDir.path}${Platform.pathSeparator}cancel.csv';
        canceledTemp = path;
        File(path).writeAsStringSync('synthetic csv');
        return _exportDto(path, accounts: 5);
      },
      saveFileAs: (path, name) async => false,
    );
    await _openExportTab(tester, gateway2);
    await _tapKey(tester, 'account_init_export_entry');
    await _flush(tester);
    expect(cap2.saveCalls, 1);
    expect(canceledTemp, isNotNull);
    expect(File(canceledTemp!).existsSync(), isFalse);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.exportCancelled),
      ),
      findsOneWidget,
    );
    expect(find.text(zh.accountInitExportDone(5)), findsNothing);

    // 同名阻断：字面码无前缀 -> 本地化短句；不调保存、不留文件、不显示成功。
    final cap3 = _Capture();
    final gateway3 = _gateway(
      cap3,
      backupDir: backup.path,
      exportAccountInit: (call) async =>
          throw const BridgeError(message: 'account_export_duplicate_name'),
    );
    await _openExportTab(tester, gateway3);
    await _tapKey(tester, 'account_init_export_entry');
    await _flush(tester);
    expect(cap3.exportCalls, hasLength(1));
    expect(cap3.saveCalls, 0);
    expect(
      tester.widget<Text>(_key('page_error_message')).data,
      '有同名存活账户，请先到账户管理改名或合并后再导出',
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitErrExportDuplicateName),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('account_export_duplicate_name'), findsNothing);
    expect(find.text(zh.accountInitExportDone(0)), findsNothing);

    // 非主币存活账户阻断：字面码无前缀 -> 本地化短句；不调保存、不显示成功。
    final cap3b = _Capture();
    final gateway3b = _gateway(
      cap3b,
      backupDir: backup.path,
      exportAccountInit: (call) async =>
          throw const BridgeError(message: 'account_export_foreign_currency'),
    );
    await _openExportTab(tester, gateway3b);
    await _tapKey(tester, 'account_init_export_entry');
    await _flush(tester);
    expect(cap3b.exportCalls, hasLength(1));
    expect(cap3b.saveCalls, 0);
    expect(
      tester.widget<Text>(_key('page_error_message')).data,
      zh.accountInitErrExportForeignCurrency,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(zh.accountInitErrExportForeignCurrency),
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('account_export_foreign_currency'),
      findsNothing,
    );
    expect(find.text(zh.accountInitExportDone(0)), findsNothing);

    // 其他导出错误兜底本地化短句，不回显原始异常/路径。
    final cap4 = _Capture();
    final gateway4 = _gateway(
      cap4,
      backupDir: backup.path,
      exportAccountInit: (call) async => throw const BridgeError(
        message: 'account_init_export_io: /secret/path raw-detail',
      ),
    );
    await _openExportTab(tester, gateway4);
    await _tapKey(tester, 'account_init_export_entry');
    await _flush(tester);
    expect(cap4.saveCalls, 0);
    expect(
      tester.widget<Text>(_key('page_error_message')).data,
      zh.accountInitExportFailed,
    );
    expect(find.textContaining('/secret/path'), findsNothing);
    expect(find.textContaining('raw-detail'), findsNothing);
  });

  testWidgets('2000 行账户清单虚拟滚动、小屏 360x640 可滚动不溢出', (tester) async {
    final dir = _tempDir('rstar-account-init-small-');
    final file = _syntheticFile(dir, '大清单.csv');
    final cap = _Capture();
    final items = <AccountInitPlanItemDto>[
      for (var i = 0; i < 2000; i++)
        _item(
          i + 3,
          '合成账户${i + 1}',
          kind: i % 8,
          icon: i == 0 ? '' : '💳',
          opening: i * 100,
          limit: i % 8 == 2 ? 500000 : 0,
          billing: i % 8 == 2 ? 10 : 0,
          repay: i % 8 == 2 ? 20 : 0,
          includeInNet: i.isEven,
          action: i % 3 == 0
              ? AccountInitActionDto.updateCandidate
              : i % 3 == 1
              ? AccountInitActionDto.keepExisting
              : AccountInitActionDto.create,
          openingIgnored: i % 3 == 0,
        ),
    ];
    final pre = _preflight(
      total: 2000,
      createCount: 666,
      keepCount: 667,
      updateCandidateCount: 667,
      items: items,
    );
    final gateway = _gateway(
      cap,
      pickFile: () async => _pick(file.path),
      preflight: (path) async => pre,
    );
    await _openAccountReview(tester, gateway, size: const Size(360, 640));

    expect(tester.takeException(), isNull);
    expect(_key('account_init_target_book'), findsOneWidget);
    expect(_key('account_init_items_list'), findsOneWidget);
    final listView = tester.widget<ListView>(_key('account_init_items_list'));
    expect(listView.semanticChildCount, 2000);
    expect(_key('account_init_item_3'), findsOneWidget);
    // 后续行由 builder 按需构建，不会一次性铺满 2000 行。
    expect(
      find.byKey(const ValueKey<String>('account_init_item_2002')),
      findsNothing,
    );
    await tester.ensureVisible(_key('account_init_items_list'));
    await tester.pump();
    await tester.drag(_key('account_init_items_list'), const Offset(0, -600));
    await tester.pump();
    expect(tester.takeException(), isNull);
    // 页面外层可滚动到操作区。
    await tester.ensureVisible(_key('account_init_confirm'));
    await tester.pump();
    expect(_key('account_init_confirm'), findsOneWidget);
    expect(_key('account_init_cancel'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('0 位币种（JPY/KRW）审阅列表的期初与额度按整数主单位展示', (tester) async {
    for (final entry in <(String, String)>[('JPY', '¥'), ('KRW', '₩')]) {
      final dir = _tempDir('rstar-account-init-zero-');
      final file = _syntheticFile(dir, '零位币种.csv');
      final cap = _Capture();
      final currency = CurrencyInfo(
        id: 7,
        code: entry.$1,
        symbol: entry.$2,
        decimals: 0,
      );
      final pre = _preflight(
        total: 1,
        createCount: 1,
        keepCount: 0,
        updateCandidateCount: 0,
        items: <AccountInitPlanItemDto>[
          _item(
            3,
            '日元现金',
            kind: 0,
            opening: 1234500,
            limit: 0,
            includeInNet: true,
            action: AccountInitActionDto.create,
          ),
          _item(
            4,
            '日元卡',
            kind: 2,
            opening: -5000,
            limit: 5000000,
            billing: 5,
            repay: 25,
            currencyCode: entry.$1,
            action: AccountInitActionDto.create,
          ),
        ],
      );
      final gateway = _gateway(
        cap,
        pickFile: () async => _pick(file.path),
        preflight: (path) async => pre,
      );
      await _openAccountReview(tester, gateway, currency: currency);
      final opening3 = tester.widget<Text>(_key('account_init_item_opening_3'));
      expect(opening3.data, contains('12345'), reason: entry.$1);
      expect(opening3.data, isNot(contains('.00')), reason: entry.$1);
      final opening4 = tester.widget<Text>(_key('account_init_item_opening_4'));
      expect(opening4.data, contains('-50'), reason: entry.$1);
      expect(opening4.data, isNot(contains('.00')), reason: entry.$1);
      final limit4 = tester.widget<Text>(_key('account_init_item_limit_4'));
      expect(limit4.data, contains('50000'), reason: entry.$1);
      expect(limit4.data, isNot(contains('.00')), reason: entry.$1);
    }
  });

  test('账户初始化问题/错误映射收敛到本地化短句且不回显原始码', () {
    expect(accountInitIssueText('unknown_code', '后端脱敏说明', zh), '后端脱敏说明');
    expect(
      accountInitIssueText('FX_ERR:currency_invalid', 'raw', zh),
      zh.accountInitErrCurrencyInvalid,
    );
    expect(
      accountInitIssueText('account_name_invalid', 'raw', zh),
      zh.accountInitErrNameInvalid,
    );
    expect(
      accountInitIssueText('unknown_code', 'unknown_code', zh),
      zh.accountInitErrGeneric,
    );
    expect(
      accountInitErrorText(
        const BridgeError(message: 'preflight_stale /secret/path'),
        zh,
      ),
      zh.accountInitErrPreflightStale,
    );
    expect(
      accountInitErrorText(
        const BridgeError(message: 'CSV_ERR:too_many_rows: /secret/path'),
        zh,
      ),
      zh.accountInitErrTooManyRows,
    );
    expect(
      accountInitErrorText(
        const BridgeError(message: 'account_export_duplicate_name'),
        en,
      ),
      en.accountInitErrExportDuplicateName,
    );
    expect(
      accountInitErrorText(
        const BridgeError(message: 'account_export_foreign_currency'),
        en,
      ),
      en.accountInitErrExportForeignCurrency,
    );
    final unknown = accountInitErrorText(
      const BridgeError(message: 'CSV_ERR:totally_unknown: /secret/path'),
      zh,
    );
    expect(unknown, zh.accountInitErrGeneric);
    expect(unknown, isNot(contains('totally_unknown')));
    expect(unknown, isNot(contains('/secret/path')));
  });
}
