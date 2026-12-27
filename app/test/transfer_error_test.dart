// 跨账本转移错误码 → 本地化文案映射（ADR-0075 §2/§7）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  final expected = <String, String Function(RstarStrings)>{
    'no_selection': (s) => s.transferNoSelection,
    'target_required': (s) => s.transferTargetRequired,
    'target_missing': (s) => s.transferTargetMissing,
    'same_book': (s) => s.transferSameBook,
    'currency_mismatch': (s) => s.transferCurrencyMismatch,
    'non_rmb': (s) => s.transferNonRmb,
    'source_missing': (s) => s.transferSourceMissing,
    'source_asset_missing': (s) => s.transferSourceAssetMissing,
    'source_invalid': (s) => s.transferSourceInvalid,
    'mixed_books': (s) => s.transferMixedBooks,
    'deleted': (s) => s.transferDeleted,
    'duplicate_account': (s) => s.transferDuplicate,
    'duplicate_shop': (s) => s.transferDuplicate,
    'duplicate_tag': (s) => s.transferDuplicate,
    'duplicate_category': (s) => s.transferDuplicate,
    'duplicate_category_group': (s) => s.transferDuplicate,
    'duplicate_tag_group': (s) => s.transferDuplicate,
    'duplicate_link': (s) => s.transferDuplicate,
    'unsupported_combo_refund': (s) => s.transferComboRefund,
    'unsupported_refund': (s) => s.transferRefund,
    'unsupported_split_merge': (s) => s.transferSplitMerge,
    'unsupported_member': (s) => s.transferMember,
    'counterparty_required': (s) => s.transferCounterpartyRequired,
    'unsupported_pre': (s) => s.transferPre,
    'unsupported_system': (s) => s.transferSystem,
    'photo_generation_missing': (s) => s.transferPhotoMissing,
    'photo_source_missing': (s) => s.transferPhotoMissing,
    'photo_invalid_path': (s) => s.transferPhotoInvalid,
    'photo_io': (s) => s.transferPhotoFailed,
    'internal': (s) => s.transferFailed,
  };

  test('ADR-0075 §7 全部错误码在中英文下映射到对应文案，不泄露诊断串', () {
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'TRANSFER_ERR:${entry.key}: secret detail 123',
          '非法数据: TRANSFER_ERR:${entry.key}: secret detail 123',
        ]) {
          final text = transferErrorText(BridgeError(message: message), s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('TRANSFER_ERR')));
        }
      }
    }
  });

  test('缺少后续冒号的合法码同样匹配', () {
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        transferErrorText(
          const BridgeError(message: 'TRANSFER_ERR:photo_io'),
          s,
        ),
        s.transferPhotoFailed,
      );
    }
  });

  test('未知码、无前缀异常与普通异常回退 transferFailed', () {
    final samples = <Object>[
      const BridgeError(message: 'TRANSFER_ERR:future_code: detail'),
      const BridgeError(message: 'TRANSFER_ERR:: detail'),
      const BridgeError(message: '数据库错误: disk I/O error'),
      Exception('boom'),
    ];
    for (final e in samples) {
      for (final s in <RstarStrings>[zh, en]) {
        final text = transferErrorText(e, s);
        expect(text, s.transferFailed);
        expect(text, isNot(contains('disk I/O')));
        expect(text, isNot(contains('boom')));
      }
    }
  });
}
