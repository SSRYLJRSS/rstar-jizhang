// 图文包 photo-package-v1 l10n 与高风险文案回归（合成数据，不含真实账单）。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  test('全部导入/导出稳定错误码有中英文日常文案且不泄露原始码/路径/异常/金额', () {
    final messages = <String>[
      for (final code in photoPackageImportErrorCodes) ...<String>[
        zh.photoImportError(code),
        en.photoImportError(code),
      ],
      for (final code in photoPackageExportErrorCodes) ...<String>[
        zh.photoExportError(code),
        en.photoExportError(code),
      ],
    ];
    expect(
      messages,
      hasLength(
        (photoPackageImportErrorCodes.length +
                photoPackageExportErrorCodes.length) *
            2,
      ),
    );
    for (final message in messages) {
      expect(message.trim(), isNotEmpty);
      expect(message, isNot(contains('PHOTO_PKG_ERR')));
      expect(message, isNot(contains('PHOTO_EXPORT_ERR')));
      expect(message, isNot(contains('/data/')));
      expect(message, isNot(contains(r'C:\')));
      expect(message, isNot(contains('Exception')));
      expect(message, isNot(contains('¥')));
      expect(message, isNot(contains(r'$')));
    }
  });

  test('photoPackageErrorText 映射全部稳定码并脱敏未知码', () {
    for (final code in photoPackageImportErrorCodes) {
      final error = BridgeError(
        message: 'PHOTO_PKG_ERR:$code: detail /data/x ¥1',
      );
      expect(photoPackageErrorText(error, zh), zh.photoImportError(code));
      expect(photoPackageErrorText(error, en), en.photoImportError(code));
      expect(photoPackageDiagnosticCode(error), 'PHOTO_PKG_ERR:$code');
    }
    for (final code in photoPackageExportErrorCodes) {
      final error = BridgeError(
        message: 'PHOTO_EXPORT_ERR:$code: detail C:\\secret ¥1',
      );
      expect(photoPackageErrorText(error, zh), zh.photoExportError(code));
      expect(photoPackageErrorText(error, en), en.photoExportError(code));
      expect(photoPackageDiagnosticCode(error), 'PHOTO_EXPORT_ERR:$code');
    }
    final unknownImport = BridgeError(
      message: 'PHOTO_PKG_ERR:future_code: /data/private ¥9',
    );
    expect(photoPackageErrorText(unknownImport, zh), '导出/导入失败，请稍后重试');
    expect(
      photoPackageErrorText(unknownImport, en),
      'Import/export failed. Please try again later.',
    );
    expect(
      photoPackageDiagnosticCode(unknownImport),
      'PHOTO_PKG_ERR:internal_error',
    );
    expect(photoPackageDiagnosticCode('raw /data/private'), isNull);
  });

  test('§0.1 冻结文案关键事实（中英文）', () {
    expect(
      zh.rulesConsentSummary,
      '从 4 个下载服务获取官方记账规则；约每 24 小时检查一次；第三方服务能看到你的 IP 地址、请求时间与固定 App 标识；规则检查不会读取账单、账户或截图，也不会把这些内容发送给上述服务；已下载规则可离线使用；可关闭自动更新、暂停联网或撤回同意。',
    );
    expect(
      en.rulesConsentSummary,
      'Official bookkeeping rules are downloaded from four services, about once every 24 hours. Those services can see your IP address, request time and a fixed app identifier. Rule checks do not read your ledgers, accounts or screenshots or send them to those services. Downloaded rules work offline. You can turn off auto-update, pause networking, or withdraw consent.',
    );
    expect(zh.rulesConsentSummary, contains('4 个下载服务'));
    expect(zh.rulesConsentSummary, contains('约每 24 小时'));
    expect(zh.rulesConsentSummary, contains('不会读取账单、账户或截图'));
    expect(zh.rulesConsentSummary, contains('已下载规则可离线使用'));
    expect(en.rulesConsentSummary, contains('four services'));
    expect(en.rulesConsentSummary, contains('24 hours'));
    expect(en.rulesConsentSummary, contains('IP address'));
    expect(en.rulesConsentSummary, contains('request time'));
    expect(en.rulesConsentSummary, contains('fixed app identifier'));
    expect(
      en.rulesConsentSummary,
      contains('do not read your ledgers, accounts or screenshots'),
    );
    expect(en.rulesConsentSummary, contains('work offline'));
    expect(en.rulesConsentSummary, contains('withdraw consent'));
    expect(
      zh.rulesStopSemantics,
      '关闭自动更新只停止定时检查；关闭「联网控制」会暂停全部联网，但不算撤回同意，可再打开；撤回规则联网同意后停止一切规则联网，已下载规则仍可离线使用。',
    );
    expect(
      en.rulesStopSemantics,
      'Turning off auto-update only stops scheduled checks. Turning off Network control pauses all networking without withdrawing consent, and can be turned back on. Withdrawing rule-network consent stops all rule networking; downloaded rules still work offline.',
    );
    expect(zh.rulesWithdrawInFlight, '撤回后不再发起新请求；已发出的响应不会被采用。');
    expect(
      en.rulesWithdrawInFlight,
      'After withdrawal, no new requests are sent. Responses already in flight will not be used.',
    );
    expect(
      zh.rulesReagreeKeepSwitches,
      '重新同意只恢复规则联网同意；不会自动打开联网总开关，也不会自动打开自动更新开关。',
    );
    expect(
      en.rulesReagreeKeepSwitches,
      'Giving consent again only restores rule-network consent. It does not turn on the main Network switch or any auto-update switch.',
    );
    expect(zh.rulesNetworkPaused, '联网总开关已关闭，规则检查已暂停，不会发起请求或推进重试。');
    expect(
      en.rulesNetworkPaused,
      'The main Network switch is off. Rule checks are paused and will not send requests or advance retries.',
    );

    expect(
      zh.photoSupplementConflict(3, 2),
      '其中 3 行已有图片，2 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入。',
    );
    expect(
      en.photoSupplementConflict(3, 2),
      '3 rows already have photos and 2 rows have damaged photo records (photo records could not be read). This package cannot be used to add photos to the existing import. Cancel or import it as a new ledger.',
    );
    expect(zh.photoSupplementConflict(3, 2), contains('（无法读取图片记录）'));
    expect(
      en.photoSupplementConflict(3, 2),
      contains('(photo records could not be read)'),
    );
    expect(
      zh.photoSupplementConflictFallback,
      '目标账单已有图片或图片记录异常，本包不能用于补图；可取消或作为新账单导入。',
    );
    expect(
      en.photoSupplementConflictFallback,
      'The target ledger already has photos or damaged photo records, so this package cannot be used to add photos. Cancel or import it as a new ledger.',
    );
    expect(
      zh.photoImportError('supplement_target_has_photos'),
      zh.photoSupplementConflictFallback,
    );
    expect(
      en.photoImportError('supplement_target_has_photos'),
      en.photoSupplementConflictFallback,
    );
    expect(zh.photoSupplementInvalidPosition, '位置未知（图片记录损坏）');
    expect(
      en.photoSupplementInvalidPosition,
      'Position unknown (photo record damaged)',
    );
    expect(
      zh.photoImportError('supplement_batch_not_found'),
      contains('补图要求账单文件与之前导入的原文件完全一致'),
    );
    expect(
      en.photoImportError('supplement_batch_not_found'),
      contains('exact same original import file'),
    );

    expect(zh.photoUndoConfirm(5), contains('会移除本次补上的 5 行图片'));
    expect(zh.photoUndoConfirm(5), contains('未被其他记录引用的图片文件会从 App 删除'));
    expect(zh.photoUndoConfirm(5), contains('撤销记录会保留供审计'));
    expect(
      en.photoUndoConfirm(5),
      contains('removes the photos added to 5 rows'),
    );
    expect(en.photoUndoConfirm(5), contains('deleted from the app'));
    expect(en.photoUndoConfirm(5), contains('kept for audit'));

    expect(zh.photoExportNoPhotos, '账单已导出（这本账没有图片）');
    expect(
      en.photoExportNoPhotos,
      'Ledger exported (this ledger has no photos)',
    );
    expect(zh.photoExportAllSkipped(4), '账单已导出，图片 0 张，有 4 张未放入（查看原因）');
    expect(en.photoExportAllSkipped(4), contains('0 photos'));
    expect(en.photoExportAllSkipped(4), contains('4 photos were not included'));
    expect(zh.photoExportDone(3), '账单已导出（放入 3 张图片）');
    expect(en.photoExportDone(3), 'Ledger exported (3 photos included)');
    expect(zh.photoExportFinalizing, '正在完成写入，不能取消');
    expect(
      en.photoExportFinalizing,
      'Finishing the write; it cannot be canceled',
    );
    expect(zh.photoExportCanceling, '正在取消…');
    expect(en.photoExportCanceling, 'Canceling…');
    expect(zh.photoExportPrivacy, contains('App 不会自动上传这个导出包'));
    expect(zh.photoExportPrivacy, contains('只想保留在本机请选本地文件夹'));
    expect(
      en.photoExportPrivacy,
      contains('does not automatically upload this export'),
    );
    expect(en.photoExportPrivacy, contains('Choose a local folder'));
    expect(zh.photoExportLimitExceeded, contains('没有生成文件'));
    expect(zh.photoExportLimitExceeded, contains('5,000'));
    expect(en.photoExportLimitExceeded, contains('no file was created'));
    expect(zh.photoExportReason('photo_too_large'), '这张图片超过 8 MB，未放入导出包');
    expect(zh.photoExportReason('missing_file'), '文件缺失');
    expect(zh.photoExportReason('invalid_img_json'), '图片记录损坏');
  });

  testWidgets('主界面不显示原始稳定码与内部字段，诊断区只显示脱敏码', (tester) async {
    final gateway = PhotoPackageGateway(
      openDbFn: () async => const AppInfo(
        bookId: 1,
        bookName: 'test',
        currencyId: 0,
        monthStart: 1,
        displayCurrencyCode: 'CNY',
        displayCurrencySymbol: '¥',
        displayCurrencyDecimals: 2,
        currencyAudit: 0,
        legacyAuditReadOnly: false,
        pendingMigration: false,
      ),
      listBatchesFn: (_, _) async => const <ImportBatchDto>[],
      nowMsFn: () => 1766300000000,
      utcOffsetMsFn: () => 8 * 3600 * 1000,
      exportProbeFn:
          ({
            required bookId,
            required utcOffsetMs,
            required exportedAtMs,
          }) async {
            throw const BridgeError(
              message: 'PHOTO_EXPORT_ERR:internal_error: /data/private detail',
            );
          },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: ImportExportPage(gateway: gateway),
      ),
    );
    await tester.pump();
    await tester.tap(find.text(en.ioTabExport));
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.photoExportPackageTitle));
    await tester.pumpAndSettle();

    expect(find.textContaining('PHOTO_EXPORT_ERR'), findsNothing);
    expect(find.textContaining('/data/private'), findsNothing);
    expect(find.textContaining('data_row'), findsNothing);
    expect(find.textContaining('detail_id'), findsNothing);
    expect(find.textContaining('source_batch_id'), findsNothing);
    expect(
      find.textContaining(en.photoExportError('internal_error')),
      findsOneWidget,
    );

    await tester.tap(find.text(en.photoDiagnosticsTitle));
    await tester.pumpAndSettle();
    expect(find.text('PHOTO_EXPORT_ERR:internal_error'), findsOneWidget);
    expect(find.textContaining('/data/private'), findsNothing);
  });

  testWidgets('导入错误主界面只显示日常文案，诊断区只显示脱敏码', (tester) async {
    final dir = Directory.systemTemp.createTempSync('rstar-photo-import-err-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/picked.zip')..writeAsStringSync('zip');
    const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(platformChannel, (call) async {
      if (call.method == 'pickFile') {
        return <String, Object?>{
          'path': file.path,
          'name': '错误包.zip',
          'cached': false,
        };
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(platformChannel, null),
    );

    final gateway = PhotoPackageGateway(
      openDbFn: () async => const AppInfo(
        bookId: 1,
        bookName: 'test',
        currencyId: 0,
        monthStart: 1,
        displayCurrencyCode: 'CNY',
        displayCurrencySymbol: '¥',
        displayCurrencyDecimals: 2,
        currencyAudit: 0,
        legacyAuditReadOnly: false,
        pendingMigration: false,
      ),
      listBatchesFn: (_, _) async => const <ImportBatchDto>[],
      nowMsFn: () => 1766300000000,
      importProbeFn: (path) async {
        throw const BridgeError(
          message: 'PHOTO_PKG_ERR:invalid_zip: /data/private detail',
        );
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: ImportExportPage(gateway: gateway),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text(en.photoImportTitle),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(en.photoImportTitle));
    await tester.pumpAndSettle();

    expect(find.textContaining('PHOTO_PKG_ERR'), findsNothing);
    expect(find.textContaining('/data/private'), findsNothing);
    expect(find.textContaining('data_row'), findsNothing);
    expect(find.textContaining('detail_id'), findsNothing);
    expect(find.textContaining('source_batch_id'), findsNothing);
    expect(
      find.textContaining(en.photoImportError('invalid_zip')),
      findsOneWidget,
    );

    await tester.tap(find.text(en.photoDiagnosticsTitle));
    await tester.pumpAndSettle();
    expect(find.text('PHOTO_PKG_ERR:invalid_zip'), findsOneWidget);
    expect(find.textContaining('/data/private'), findsNothing);
  });
}
