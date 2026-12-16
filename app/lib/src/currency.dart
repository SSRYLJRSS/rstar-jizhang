// 币种显示信息与当前账本会话作用域（多国货币 Stage 1 / C5）。
//
// 口径（ADR-0077 §7）：
// - 币种代码/符号/小数位只从 bridge DTO（`currencies` / `BookDto` / `AppInfo`）下发，
//   Dart 不维护第二张币种或小数位映射表；
// - 有效显示币种的判定唯一在 Rust `display_currency_for_book`；本文件
//   `displayCurrencyForBook` 只把 DTO 的 `display_currency_*` 字段映射为
//   [CurrencyInfo]，不二次判断币种，因此重复调用幂等；
// - `CurrencyScope` 挂在根 `MaterialApp.builder`，由 [CurrencySessionController]
//   在 ensureDb / switchBook / restore 后刷新；跨账本钻取/对比显式传目标账本
//   `displayCurrencyForBook` 的结果，绝不直接拼名义 `currencyCode`。
library;

import 'package:material_ui/material_ui.dart';

import 'rust/api.dart' show AppInfo, BookDto, CurrencyDto;

/// 最近使用币种在 configs 中的键（随备份）。
const String kFxRecentCurrencyIdsKey = 'fx_recent_currency_ids';

/// 最近使用币种上限（轮盘「最近」分组）。
const int kFxRecentCurrencyLimit = 8;

/// 解析 `fx_recent_currency_ids`（逗号分隔的币种 id；非法项忽略、保序去重）。
List<int> parseRecentCurrencyIds(String raw) {
  final out = <int>[];
  for (final part in raw.split(',')) {
    final id = int.tryParse(part.trim());
    if (id == null || id < 0 || out.contains(id)) continue;
    out.add(id);
    if (out.length >= kFxRecentCurrencyLimit) break;
  }
  return out;
}

/// 编码最近使用币种 id 列表（逗号分隔）。
String encodeRecentCurrencyIds(List<int> ids) => ids.join(',');

/// 把 [id] 置为最近使用首位（去重并截断到上限）。
List<int> bumpRecentCurrencyId(List<int> ids, int id) => <int>[
  id,
  ...ids.where((e) => e != id),
].take(kFxRecentCurrencyLimit).toList(growable: false);

/// 币种是否可被新选择/新写入：启用、0/2 位、小数位非未知。
///
/// 3 位小数、`decimals_unknown=1`、管理页停用的币种一律不出现在选择器中；
/// 列表本身仍由 bridge 返回全部币种供管理页使用。
bool isSelectableCurrency(CurrencyDto c) =>
    c.enabled && !c.decimalsUnknown && (c.decimals == 0 || c.decimals == 2);

/// 过滤出可选择币种（保持输入顺序）。
List<CurrencyDto> selectableCurrencies(List<CurrencyDto> list) =>
    list.where(isSelectableCurrency).toList(growable: false);

/// 展示层币种信息。
@immutable
class CurrencyInfo {
  /// 创建币种信息。
  const CurrencyInfo({
    required this.id,
    required this.code,
    required this.symbol,
    required this.decimals,
  });

  /// 币种 id（0 = 人民币基准币）。
  final int id;

  /// ISO 代码（如 `CNY`、`USD`、`JPY`）。
  final String code;

  /// 符号（可为空串；为空时显示退化代码）。
  final String symbol;

  /// 小数位（仅 0 或 2）。
  final int decimals;

  /// 统一展示单位：`符号 + 空格 + ISO 代码`；符号为空时只用代码。
  String get unit => symbol.isEmpty ? code : '$symbol $code';

  /// 人民币兜底（无作用域/旧测试兼容时使用）。
  static const CurrencyInfo cny = CurrencyInfo(
    id: 0,
    code: 'CNY',
    symbol: '¥',
    decimals: 2,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CurrencyInfo &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          code == other.code &&
          symbol == other.symbol &&
          decimals == other.decimals;

  @override
  int get hashCode => Object.hash(id, code, symbol, decimals);

  @override
  String toString() => 'CurrencyInfo($id, $code, $symbol, $decimals)';
}

/// 把账本 DTO 的有效显示字段映射为 [CurrencyInfo]。
///
/// 入参固定为 DTO 的 `display_currency_*` 名义字段；这里只做字段映射，
/// 不重新判定「旧非 RMB 是否按 CNY 显示」（判定唯一在 Rust）。
/// 对同一 DTO 重复调用返回等值结果（幂等）。
CurrencyInfo displayCurrencyForBook({
  required int currencyId,
  required int currencyAudit,
  required String displayCurrencyCode,
  required String displayCurrencySymbol,
  required int displayCurrencyDecimals,
}) => CurrencyInfo(
  id: currencyId,
  code: displayCurrencyCode,
  symbol: displayCurrencySymbol,
  decimals: displayCurrencyDecimals,
);

/// 旧非 RMB 待审计账本只读判定：`currency_id != 0 && currency_audit == 1`。
bool legacyAuditReadOnlyForBook({
  required int currencyId,
  required int currencyAudit,
}) => currencyId != 0 && currencyAudit == 1;

/// [AppInfo] → 有效显示币种（字段映射委托 [displayCurrencyForBook]）。
CurrencyInfo displayCurrencyForAppInfo(AppInfo info) => displayCurrencyForBook(
  currencyId: info.currencyId.toInt(),
  currencyAudit: info.currencyAudit.toInt(),
  displayCurrencyCode: info.displayCurrencyCode,
  displayCurrencySymbol: info.displayCurrencySymbol,
  displayCurrencyDecimals: info.displayCurrencyDecimals.toInt(),
);

/// [BookDto] → 有效显示币种（字段映射委托 [displayCurrencyForBook]）。
CurrencyInfo displayCurrencyForBookDto(BookDto book) => displayCurrencyForBook(
  currencyId: book.currencyId.toInt(),
  currencyAudit: book.currencyAudit.toInt(),
  displayCurrencyCode: book.displayCurrencyCode,
  displayCurrencySymbol: book.displayCurrencySymbol,
  displayCurrencyDecimals: book.displayCurrencyDecimals.toInt(),
);

/// [BookDto] → 是否旧非 RMB 待审计只读。
bool legacyAuditReadOnlyForBookDto(BookDto book) => legacyAuditReadOnlyForBook(
  currencyId: book.currencyId.toInt(),
  currencyAudit: book.currencyAudit.toInt(),
);

/// 当前账本的显示币种会话快照。
@immutable
class CurrencySession {
  /// 创建快照。
  const CurrencySession({
    required this.currency,
    required this.legacyAuditReadOnly,
  });

  /// 当前账本有效显示币种。
  final CurrencyInfo currency;

  /// 当前账本是否旧非 RMB 待审计只读。
  final bool legacyAuditReadOnly;

  /// 初始兜底（CNY 可写）。
  static const CurrencySession defaults = CurrencySession(
    currency: CurrencyInfo.cny,
    legacyAuditReadOnly: false,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CurrencySession &&
          runtimeType == other.runtimeType &&
          currency == other.currency &&
          legacyAuditReadOnly == other.legacyAuditReadOnly;

  @override
  int get hashCode => Object.hash(currency, legacyAuditReadOnly);
}

/// 当前账本显示币种控制器：由 ensureDb / switchBook / restore 刷新。
class CurrencySessionController extends ValueNotifier<CurrencySession> {
  /// 创建控制器（初始 CNY 可写）。
  CurrencySessionController() : super(CurrencySession.defaults);

  /// 用最新 [AppInfo] 刷新根作用域；值不变时不通知。
  void updateFromAppInfo(AppInfo info) {
    final next = CurrencySession(
      currency: displayCurrencyForAppInfo(info),
      legacyAuditReadOnly: legacyAuditReadOnlyForBook(
        currencyId: info.currencyId.toInt(),
        currencyAudit: info.currencyAudit.toInt(),
      ),
    );
    if (next != value) value = next;
  }

  /// 重置为默认 CNY（测试用）。
  void reset() {
    if (value != CurrencySession.defaults) value = CurrencySession.defaults;
  }
}

/// 全应用共享的显示币种会话控制器。
final CurrencySessionController currencySessionController =
    CurrencySessionController();

/// 把 [AppInfo] 同步进共享会话控制器（会话打开/切换/恢复后调用）。
void syncCurrencySession(AppInfo info) =>
    currencySessionController.updateFromAppInfo(info);

/// 根作用域：向下提供当前账本有效显示币种与旧非 RMB 只读标记。
class CurrencyScope extends InheritedWidget {
  /// 创建币种作用域。
  const CurrencyScope({
    super.key,
    required this.currency,
    required this.legacyAuditReadOnly,
    required super.child,
  });

  /// 有效显示币种。
  final CurrencyInfo currency;

  /// 旧非 RMB 待审计只读标记。
  final bool legacyAuditReadOnly;

  /// 读取最近一层作用域（无则 null）。
  static CurrencyScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CurrencyScope>();

  /// 读取当前作用域币种；无作用域时返回 null（旧测试兼容走旧格式）。
  static CurrencyInfo? maybeCurrencyOf(BuildContext context) =>
      maybeOf(context)?.currency;

  /// 读取当前作用域币种；无作用域时兜底 CNY。
  static CurrencyInfo currencyOf(BuildContext context) =>
      maybeOf(context)?.currency ?? CurrencyInfo.cny;

  /// 当前作用域是否旧非 RMB 只读。
  static bool legacyAuditReadOnlyOf(BuildContext context) =>
      maybeOf(context)?.legacyAuditReadOnly ?? false;

  @override
  bool updateShouldNotify(CurrencyScope oldWidget) =>
      currency != oldWidget.currency ||
      legacyAuditReadOnly != oldWidget.legacyAuditReadOnly;
}
