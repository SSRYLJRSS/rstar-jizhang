// 悬浮记账面板新增文案：中英成对非空、结果码映射、英文无中文残留。
// 仅合成文案断言；不依赖 Rust/bridge。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';

const RstarStringsZh _zh = RstarStringsZh();
const RstarStringsEn _en = RstarStringsEn();

void main() {
  test('panel 新增 getter 中英齐全且非空', () {
    final getters = <String, String Function(RstarStrings)>{
      'recordPanelAutoTitle': (s) => s.recordPanelAutoTitle,
      'recordPanelQuickTitle': (s) => s.recordPanelQuickTitle,
      'recordPanelClose': (s) => s.recordPanelClose,
      'recordPanelAmountLabel': (s) => s.recordPanelAmountLabel,
      'recordPanelAutoChooseCategory': (s) => s.recordPanelAutoChooseCategory,
      'recordPanelQuickChooseCategory': (s) => s.recordPanelQuickChooseCategory,
      'recordPanelPhotos': (s) => s.recordPanelPhotos,
      'recordPanelPhotoAdd': (s) => s.recordPanelPhotoAdd,
      'recordPanelPhotoDelete': (s) => s.recordPanelPhotoDelete,
      'recordPanelPhotoLimit': (s) => s.recordPanelPhotoLimit,
      'recordPanelPhotoUnavailable': (s) => s.recordPanelPhotoUnavailable,
      'recordPanelPhotoEmpty': (s) => s.recordPanelPhotoEmpty,
      'recordPanelPhotoTooLarge': (s) => s.recordPanelPhotoTooLarge,
      'recordPanelPhotoFailed': (s) => s.recordPanelPhotoFailed,
      'recordPanelPhotoBusy': (s) => s.recordPanelPhotoBusy,
      'recordPanelSaveDraftConfirm': (s) => s.recordPanelSaveDraftConfirm,
      'recordPanelSaving': (s) => s.recordPanelSaving,
      'recordPanelActionFailed': (s) => s.recordPanelActionFailed,
      'recordPanelResultUnknown': (s) => s.recordPanelResultUnknown,
      'recordPanelInvalidPayload': (s) => s.recordPanelInvalidPayload,
      'recordPanelVersionMismatch': (s) => s.recordPanelVersionMismatch,
      'recordPanelOpenFailedTitle': (s) => s.recordPanelOpenFailedTitle,
      'recordPanelAutoResultOk': (s) => s.recordPanelAutoResultOk,
      'recordPanelAutoResultFailed': (s) => s.recordPanelAutoResultFailed,
      'recordPanelAutoResultBookCurrencyMismatch': (s) =>
          s.recordPanelAutoResultBookCurrencyMismatch,
      'recordPanelAutoResultCurrencyUnavailable': (s) =>
          s.recordPanelAutoResultCurrencyUnavailable,
      'recordPanelQuickResultOk': (s) => s.recordPanelQuickResultOk,
      'recordPanelQuickResultAmount': (s) => s.recordPanelQuickResultAmount,
      'recordPanelQuickResultBook': (s) => s.recordPanelQuickResultBook,
      'recordPanelQuickResultRefs': (s) => s.recordPanelQuickResultRefs,
      'recordPanelQuickResultCategory': (s) => s.recordPanelQuickResultCategory,
      'recordPanelQuickResultTransfer': (s) => s.recordPanelQuickResultTransfer,
      'recordPanelQuickResultStorage': (s) => s.recordPanelQuickResultStorage,
      'recordPanelQuickResultParam': (s) => s.recordPanelQuickResultParam,
    };
    final zhValues = <String, String>{};
    for (final entry in getters.entries) {
      final zhText = entry.value(_zh).trim();
      final enText = entry.value(_en).trim();
      expect(zhText, isNotEmpty, reason: '${entry.key} / zh');
      expect(enText, isNotEmpty, reason: '${entry.key} / en');
      expect(
        enText,
        isNot(matches(RegExp(r'[\u4e00-\u9fff]'))),
        reason: '${entry.key} / en 不应含中文',
      );
      zhValues[entry.key] = zhText;
    }
    // 英文结果文案之间保持可区分（期望重复的两项除外）。
    expect(_en.recordPanelAutoResultOk, isNot(_en.recordPanelAutoResultFailed));
    expect(
      _en.recordPanelAutoResultBookCurrencyMismatch,
      isNot(_en.recordPanelAutoResultCurrencyUnavailable),
    );
    expect(_zh.recordPanelAutoTitle, isNot(_zh.recordPanelQuickTitle));
    expect(_en.recordPanelAutoTitle, 'Auto bookkeeping');
    expect(_en.recordPanelQuickTitle, 'Quick entry');
    expect(_zh.recordPanelAutoTitle, '自动记账');
    expect(_zh.recordPanelQuickTitle, '快速记账');
  });

  test('自动结果码 0..3 映射，越界回退未知', () {
    expect(_zh.recordPanelAutoResultText(0), _zh.recordPanelAutoResultOk);
    expect(_zh.recordPanelAutoResultText(1), _zh.recordPanelAutoResultFailed);
    expect(
      _zh.recordPanelAutoResultText(2),
      _zh.recordPanelAutoResultBookCurrencyMismatch,
    );
    expect(
      _zh.recordPanelAutoResultText(3),
      _zh.recordPanelAutoResultCurrencyUnavailable,
    );
    for (final code in <int>[-1, 4, 99]) {
      expect(_zh.recordPanelAutoResultText(code), _zh.recordPanelResultUnknown);
      expect(_en.recordPanelAutoResultText(code), _en.recordPanelResultUnknown);
    }
    expect(_en.recordPanelAutoResultText(0), _en.recordPanelAutoResultOk);
    expect(_en.recordPanelAutoResultText(1), _en.recordPanelAutoResultFailed);
    expect(
      _en.recordPanelAutoResultText(2),
      _en.recordPanelAutoResultBookCurrencyMismatch,
    );
    expect(
      _en.recordPanelAutoResultText(3),
      _en.recordPanelAutoResultCurrencyUnavailable,
    );
  });

  test('快速结果码 0..7 映射，越界回退未知', () {
    final zhExpected = <String>[
      _zh.recordPanelQuickResultOk,
      _zh.recordPanelQuickResultAmount,
      _zh.recordPanelQuickResultBook,
      _zh.recordPanelQuickResultRefs,
      _zh.recordPanelQuickResultCategory,
      _zh.recordPanelQuickResultTransfer,
      _zh.recordPanelQuickResultStorage,
      _zh.recordPanelQuickResultParam,
    ];
    final enExpected = <String>[
      _en.recordPanelQuickResultOk,
      _en.recordPanelQuickResultAmount,
      _en.recordPanelQuickResultBook,
      _en.recordPanelQuickResultRefs,
      _en.recordPanelQuickResultCategory,
      _en.recordPanelQuickResultTransfer,
      _en.recordPanelQuickResultStorage,
      _en.recordPanelQuickResultParam,
    ];
    for (var code = 0; code <= 7; code++) {
      expect(_zh.recordPanelQuickResultText(code), zhExpected[code]);
      expect(_en.recordPanelQuickResultText(code), enExpected[code]);
    }
    for (final code in <int>[-1, 8, 42]) {
      expect(
        _zh.recordPanelQuickResultText(code),
        _zh.recordPanelResultUnknown,
      );
      expect(
        _en.recordPanelQuickResultText(code),
        _en.recordPanelResultUnknown,
      );
    }
  });

  test('英文面板文案不含旧术语守卫禁词', () {
    final texts = <String>[
      _en.recordPanelAutoTitle,
      _en.recordPanelQuickTitle,
      _en.recordPanelClose,
      _en.recordPanelAmountLabel,
      _en.recordPanelAutoChooseCategory,
      _en.recordPanelQuickChooseCategory,
      _en.recordPanelPhotos,
      _en.recordPanelPhotoAdd,
      _en.recordPanelPhotoDelete,
      _en.recordPanelPhotoLimit,
      _en.recordPanelPhotoUnavailable,
      _en.recordPanelPhotoEmpty,
      _en.recordPanelPhotoTooLarge,
      _en.recordPanelPhotoFailed,
      _en.recordPanelPhotoBusy,
      _en.recordPanelSaveDraftConfirm,
      _en.recordPanelSaving,
      _en.recordPanelActionFailed,
      _en.recordPanelResultUnknown,
      _en.recordPanelInvalidPayload,
      _en.recordPanelVersionMismatch,
      _en.recordPanelOpenFailedTitle,
      for (final code in <int>[0, 1, 2, 3]) _en.recordPanelAutoResultText(code),
      for (final code in <int>[0, 1, 2, 3, 4, 5, 6, 7])
        _en.recordPanelQuickResultText(code),
    ];
    for (final text in texts) {
      for (final forbidden in <String>[
        'ledger',
        'bill',
        'record',
        'remark',
        'alipan',
        'auto-bookkeeping',
      ]) {
        expect(
          text.toLowerCase(),
          isNot(contains(forbidden)),
          reason: '$forbidden in $text',
        );
      }
    }
  });
}
