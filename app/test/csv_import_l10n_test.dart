// C9 映射页与 CSV 行错误文案测试（合成数据，不连桥）。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const _reasonKeys = <String>[
  'csv_currency_unknown',
  'csv_currency_disabled',
  'csv_currency_decimals_unsupported',
  'csv_v1_foreign_currency',
  'csv_amount_overflow',
  'csv_v2_source_base_unknown',
  'csv_v2_source_base_mismatch',
  'csv_v2_base_row_invalid',
  'csv_v2_foreign_row_invalid',
  'csv_v2_rate_invalid',
  'csv_v2_rate_mismatch',
  'csv_v2_rate_underflow',
];

void main() {
  const zh = RstarStringsZh();
  const en = RstarStringsEn();

  test('csvRowIssueText 中英都把稳定错误键映射为本地文案', () {
    for (final s in <RstarStrings>[zh, en]) {
      for (final key in _reasonKeys) {
        final text = s.csvRowIssueText(key);
        expect(text, isNotEmpty, reason: key);
        expect(text, isNot(key), reason: key);
        expect(text.contains('csv_'), isFalse, reason: key);
      }
    }
    expect(zh.csvRowIssueText('csv_currency_unknown'), '未知币种');
    expect(zh.csvRowIssueText('csv_v2_rate_mismatch'), '汇率与金额不一致');
    expect(en.csvRowIssueText('csv_currency_unknown'), 'Unknown currency');
    expect(
      en.csvRowIssueText('csv_v2_source_base_mismatch'),
      'Source book base currency does not match this book',
    );
    // 未知原因不丢原文，不伪装成稳定键文案。
    expect(zh.csvRowIssueText('自定义原因'), '自定义原因');
    expect(en.csvRowIssueText('custom reason'), 'custom reason');
  });

  test('importIssueLine 使用本地化行错误文案且不回显稳定键', () {
    final zhLine = zh.importIssueLine(
      7,
      zh.csvRowIssueText('csv_v2_rate_mismatch'),
    );
    expect(zhLine, '第 7 行：汇率与金额不一致');
    expect(zhLine.contains('csv_v2_rate_mismatch'), isFalse);

    final enLine = en.importIssueLine(
      3,
      en.csvRowIssueText('csv_amount_overflow'),
    );
    expect(enLine, 'Line 3: Amount cannot be parsed or is out of range');
    expect(enLine.contains('csv_amount_overflow'), isFalse);
  });

  testWidgets('CsvMappingSheet 保持 v1/v2 字段且不出现 v3 目标字段', (tester) async {
    tester.view.physicalSize = const Size(900, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const columns = <String>[
      '类型',
      '日期',
      '大类',
      '小类',
      '金额',
      '账户',
      '账户2',
      '报销',
      '备注',
      '币种',
      '商家',
      '基准金额',
      '原币金额',
      '汇率x1000',
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        home: const Scaffold(
          body: CsvMappingSheet(columns: columns, strings: zh),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.byType(DropdownButtonFormField<String>), findsNWidgets(14));
    for (final label in <String>[
      '类型 *',
      '日期 *',
      '金额 *',
      '账户 *',
      '币种',
      '基准金额',
      '原币金额',
      '汇率x1000',
    ]) {
      expect(find.text(label), findsAtLeastNWidgets(1), reason: label);
    }
    for (final v3Label in <String>['币种代码', '汇率e8', '汇率日期', '汇率来源']) {
      expect(find.text(v3Label), findsNothing, reason: v3Label);
    }
  });

  test('CsvColumnMappingDto 保持既有 14 字段契约', () {
    const mapping = CsvColumnMappingDto(
      detailType: '类型',
      date: '日期',
      group: '大类',
      category: '小类',
      amount: '金额',
      account: '账户',
      targetAccount: '账户2',
      reimburse: '报销',
      remark: '备注',
      currency: '币种',
      shop: '商家',
      baseAmount: '基准金额',
      originalAmount: '原币金额',
      rate: '汇率x1000',
    );
    expect(mapping.detailType, '类型');
    expect(mapping.currency, '币种');
    expect(mapping.baseAmount, '基准金额');
    expect(mapping.originalAmount, '原币金额');
    expect(mapping.rate, '汇率x1000');
  });

  test('重复导入提示文案保持不变', () {
    expect(zh.importDuplicateTitle, '该文件已导入过');
    expect(zh.importDuplicateConfirm, '仍要导入');
    expect(en.importDuplicateTitle, 'This file was already imported');
    expect(en.importDuplicateConfirm, 'Import anyway');
  });
}
