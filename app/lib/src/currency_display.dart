// 只读金额展示解析（3A-1）：把明细 DTO 与当前账本币种/目录解析成单行或两行展示。
//
// 为什么独立成纯函数：目录未就绪、同 code 防御、异常旧行与旧只读账本都必须在
// 组件外判定一次，组件只负责布局与排版；本文件不调用任何裸格式化函数，
// 只返回分/币种/符号供 CurrencyAmountBlock 渲染。
library;

import 'package:material_ui/material_ui.dart';

import 'currency.dart';
import 'design/components/money_text.dart' show MoneyKind;
import 'rust/api.dart' show DetailDto;

/// 明细金额解析状态。
enum CurrencyResolutionState {
  /// 可直接渲染（单行或原币 + 折算两行）。
  ready,

  /// 外币候选但目录未就绪：显示占位，不猜测也不回落主币。
  pending,

  /// 回落主币单行（异常/旧行或目录缺该币种）。
  fallbackMain,
}

/// 一条明细金额的展示解析结果。
@immutable
class CurrencyResolution {
  /// 创建解析结果。
  const CurrencyResolution({
    required this.state,
    required this.primaryCents,
    required this.primaryCurrency,
    this.convertedCents,
    this.convertedCurrency,
    this.explicitSign,
    this.kind = MoneyKind.neutral,
  });

  /// 解析状态。
  final CurrencyResolutionState state;

  /// 主行金额（分）。
  final int primaryCents;

  /// 主行币种。
  final CurrencyInfo primaryCurrency;

  /// 折算行金额（分，绝对值、无号）；null 表示单行。
  final int? convertedCents;

  /// 折算行币种；null 表示单行。
  final CurrencyInfo? convertedCurrency;

  /// 主行显式符号（`'-'` / `'+'` / `''`）。
  final String? explicitSign;

  /// 主行语义色档。
  final MoneyKind kind;

  /// 是否存在折算行。
  bool get hasConversion => convertedCents != null && convertedCurrency != null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CurrencyResolution &&
          runtimeType == other.runtimeType &&
          state == other.state &&
          primaryCents == other.primaryCents &&
          primaryCurrency == other.primaryCurrency &&
          convertedCents == other.convertedCents &&
          convertedCurrency == other.convertedCurrency &&
          explicitSign == other.explicitSign &&
          kind == other.kind;

  @override
  int get hashCode => Object.hash(
    state,
    primaryCents,
    primaryCurrency,
    convertedCents,
    convertedCurrency,
    explicitSign,
    kind,
  );

  @override
  String toString() =>
      'CurrencyResolution($state, $primaryCents ${primaryCurrency.code}, '
      'conv=$convertedCents ${convertedCurrency?.code}, '
      'sign=$explicitSign, kind=$kind)';
}

/// 明细类型 → 金额语义色档（0 支出 / 1 收入 / 其余中性）。
MoneyKind moneyKindForDetailType(int detailType) => switch (detailType) {
  0 => MoneyKind.expense,
  1 => MoneyKind.income,
  _ => MoneyKind.neutral,
};

String _explicitSignFor(String sign) => switch (sign) {
  '-' => '-',
  '+' => '+',
  _ => '',
};

/// 解析 [detail] 在 [displayCurrency] 账本下的只读金额展示。
///
/// 规则顺序（保证零/异常行不依赖目录）：
/// 1. [legacyAuditReadOnly] → 单行主币（按 CNY 显示，保留只读横幅）；
/// 2. `currencyId == 0` → 单行主币；`currencyAmountCents == 0` 的外币候选 →
///    直接 [CurrencyResolutionState.fallbackMain]（不查目录、不 pending）；
/// 3. 其余外币候选且目录未就绪 → [CurrencyResolutionState.pending]；
/// 4. 目录就绪：缺币种 → fallbackMain；原币 code 与显示币 code 相同 → 单行主币；
///    否则主行原币 + 折算行显示币（折算恒绝对值无号）。
CurrencyResolution resolveDetailAmount({
  required DetailDto detail,
  required CurrencyInfo displayCurrency,
  required Map<int, CurrencyInfo> catalog,
  required bool catalogReady,
  required bool legacyAuditReadOnly,
}) {
  final amountCents = detail.amountCents.toInt();
  final currencyId = detail.currencyId.toInt();
  final currencyAmountCents = detail.currencyAmountCents.toInt();
  final kind = moneyKindForDetailType(detail.detailType.toInt());
  final explicitSign = _explicitSignFor(detail.sign);

  CurrencyResolution single() => CurrencyResolution(
    state: CurrencyResolutionState.ready,
    primaryCents: amountCents,
    primaryCurrency: displayCurrency,
    explicitSign: explicitSign,
    kind: kind,
  );
  CurrencyResolution fallback() => CurrencyResolution(
    state: CurrencyResolutionState.fallbackMain,
    primaryCents: amountCents,
    primaryCurrency: displayCurrency,
    explicitSign: explicitSign,
    kind: kind,
  );

  if (legacyAuditReadOnly) return single();
  if (currencyId == 0) return single();
  if (currencyAmountCents == 0) return fallback();
  if (!catalogReady) {
    return CurrencyResolution(
      state: CurrencyResolutionState.pending,
      primaryCents: 0,
      primaryCurrency: displayCurrency,
      explicitSign: explicitSign,
      kind: kind,
    );
  }
  final original = catalog[currencyId];
  if (original == null) return fallback();
  if (original.code == displayCurrency.code) return single();
  return CurrencyResolution(
    state: CurrencyResolutionState.ready,
    primaryCents: currencyAmountCents,
    primaryCurrency: original,
    convertedCents: amountCents.abs(),
    convertedCurrency: displayCurrency,
    explicitSign: explicitSign,
    kind: kind,
  );
}
