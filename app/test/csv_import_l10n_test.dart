// 标准 CSV/XLSX 行错误文案测试（合成数据，不连桥）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';

const _reasonKeys = <String>[
  // 标准 18 列导入错误码（tabular_import.rs）
  'column_count',
  'type_invalid',
  'date_invalid',
  'group_required',
  'group_ambiguous',
  'group_not_found',
  'category_not_allowed',
  'category_ambiguous',
  'category_not_found',
  'account_required',
  'account_ambiguous',
  'account_not_found',
  'target_account_required',
  'target_account_ambiguous',
  'target_account_not_found',
  'target_account_same',
  'target_account_not_allowed',
  'bx_invalid',
  'bx_not_allowed',
  'not_include_invalid',
  'budget_exclude_invalid',
  'paid_invalid',
  'paid_not_allowed',
  'member_ambiguous',
  'member_not_found',
  'member_not_allowed',
  'remark_invalid',
  'preferential_invalid',
  'preferential_not_allowed',
  'fee_invalid',
  'fee_not_allowed',
  'currency_ambiguous',
  'foreign_row_invalid',
  // 币种/金额/汇率稳定码（标准导入与历史兼容共用）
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

  test('csvRowIssueText 中英都把全部稳定错误键映射为本地文案', () {
    for (final s in <RstarStrings>[zh, en]) {
      for (final key in _reasonKeys) {
        final text = s.csvRowIssueText(key);
        expect(text, isNotEmpty, reason: key);
        expect(text, isNot(key), reason: key);
        expect(text.contains('csv_'), isFalse, reason: key);
        expect(text.contains('_'), isFalse, reason: key);
      }
    }
    expect(zh.csvRowIssueText('group_not_found'), '未找到对应大类（不会自动新建）');
    expect(
      en.csvRowIssueText('group_not_found'),
      'Category group not found (will not auto-create)',
    );
    expect(zh.csvRowIssueText('csv_currency_unknown'), '未知币种');
    expect(zh.csvRowIssueText('csv_v2_rate_mismatch'), '汇率与金额不一致');
    expect(en.csvRowIssueText('csv_currency_unknown'), 'Unknown currency');
    expect(
      en.csvRowIssueText('csv_v2_source_base_mismatch'),
      'Source book base currency does not match this book',
    );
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
}
