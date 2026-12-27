// 多币种/汇率错误码 → 本地化文案映射测试（ADR-0077 稳定错误码）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/fx/fx_transport.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

void main() {
  final expected = <String, String Function(RstarStrings)>{
    'rate_missing': (s) => s.fxErrorRateMissing,
    'rate_invalid': (s) => s.fxErrorRateInvalid,
    'decimals_unsupported': (s) => s.fxErrorDecimalsUnsupported,
    'decimals_immutable': (s) => s.fxErrorDecimalsImmutable,
    'amount_overflow': (s) => s.fxErrorAmountOverflow,
    'currency_not_found': (s) => s.fxErrorCurrencyNotFound,
    'currency_disabled': (s) => s.fxErrorCurrencyDisabled,
    'currency_read_only': (s) => s.fxErrorCurrencyReadOnly,
    'currency_exists': (s) => s.fxErrorCurrencyExists,
    'currency_invalid': (s) => s.fxErrorCurrencyInvalid,
    'book_not_found': (s) => s.fxErrorBookNotFound,
    'book_deleted': (s) => s.fxErrorBookNotFound,
    'legacy_audit_pending': (s) => s.fxErrorLegacyAuditPending,
    'invalid_url': (s) => s.fxErrorInvalidUrl,
    'consent_required': (s) => s.fxErrorConsentRequired,
    'consent_version': (s) => s.fxErrorConsentVersion,
    'master_disabled': (s) => s.fxErrorNetworkDisabled,
    'fx_network': (s) => s.fxErrorNetwork,
    'internal': (s) => s.fxErrorGeneric,
  };

  test('全部稳定错误码在中英文下映射到对应文案，且不泄露诊断串', () {
    for (final entry in expected.entries) {
      for (final s in <RstarStrings>[zh, en]) {
        for (final message in <String>[
          'FX_ERR:${entry.key}: secret detail 123',
          '非法数据: FX_ERR:${entry.key}: secret detail 123',
          'FX_ERR:${entry.key}',
        ]) {
          final text = fxErrorText(BridgeError(message: message), s);
          expect(text, entry.value(s), reason: '$message / ${s.runtimeType}');
          expect(text, isNot(contains('secret detail')));
          expect(text, isNot(contains('FX_ERR')));
        }
      }
    }
  });

  test('Dart FX 异常与字符串诊断同样映射，未知码/无前缀异常回退 generic', () {
    for (final s in <RstarStrings>[zh, en]) {
      expect(
        fxErrorText(const FxException('fx_network', 'socket down'), s),
        s.fxErrorNetwork,
      );
      expect(
        fxErrorText('FX_ERR:rate_missing: no rate for USD', s),
        s.fxErrorRateMissing,
      );
      final fallbacks = <Object>[
        const BridgeError(message: 'FX_ERR:future_code: detail'),
        const BridgeError(message: 'FX_ERR:: detail'),
        const BridgeError(message: '数据库错误: disk I/O error'),
        Exception('boom'),
        const FxException('unknown_code', 'secret'),
      ];
      for (final e in fallbacks) {
        final text = fxErrorText(e, s);
        expect(text, s.fxErrorGeneric);
        expect(text, isNot(contains('disk I/O')));
        expect(text, isNot(contains('boom')));
        expect(text, isNot(contains('secret')));
      }
    }
  });

  test('汇率定点 e8 十进制展示不经过浮点（整数显示）', () {
    expect(formatFxRateE8(100000000), '1');
    expect(formatFxRateE8(712340000), '7.1234');
    expect(formatFxRateE8(2419900000), '24.199');
    expect(formatFxRateE8(24000000), '0.24');
    expect(formatFxRateE8(28000), '0.00028');
    expect(formatFxRateE8(0), '0');
    expect(formatFxRateE8(123456789), '1.23456789');
    expect(formatFxRateE8(50000000), '0.5');
  });

  test('master_disabled 专用文案中英齐全，且不落入“检查网络”或子开关关闭文案', () {
    for (final s in <RstarStrings>[zh, en]) {
      final text = fxErrorText(
        const FxException('master_disabled', 'exchange rates blocked'),
        s,
      );
      expect(text, s.fxErrorNetworkDisabled);
      expect(text, isNot(s.fxErrorNetwork));
      expect(text, isNot(s.fxErrorGeneric));
    }
    expect(zh.fxErrorNetworkDisabled, contains('联网控制'));
    expect(en.fxErrorNetworkDisabled, contains('Network controls'));
  });
}
