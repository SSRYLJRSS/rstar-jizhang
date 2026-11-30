// 展示层纯函数（时间/标签格式化；WP-12）。
//
// 时间口径：bridge 交付 int 毫秒 UTC（ADR-8），此处用本地时区 DateTime 仅做
// 渲染换算，不影响存储；聚合/日分组在 Rust 侧完成（Dart 只渲染）。
library;

import 'l10n.dart';
import 'rust/api.dart' show BridgeError, DetailDto;

// 分 → 元文案随本文件一并导出（页面只需 import format.dart）
export 'amount.dart' show formatCents;

/// 异常 → 人读文本（bridge 错误取 message，避免 `Instance of 'BridgeError'`）。
String errorText(Object e) => e is BridgeError ? e.message : '$e';

/// UTC 毫秒 → 本地 `HH:mm`（明细行时间列）。
String localHhmm(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${two(t.hour)}:${two(t.minute)}';
}

/// UTC 毫秒 → 本地 `MM-dd HH:mm`（首页最近行）。
String localMmddHhmm(int ms) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// 月标题 `YYYY-MM`（明细页月导航；year/month 由 bridge 按窗口起点给出）。
String monthTitle(int year, int month) => '$year-${two(month)}';

/// 日组头日期 `MM-DD`。
String dayHeaderText(int month, int day) => '${two(month)}-${two(day)}';

/// 明细类型 → 类型标签（口径同旧 UI `list::type_label`）。
String detailTypeName(int detailType, RstarStrings s) => switch (detailType) {
  0 => s.kindExpense,
  1 => s.kindIncome,
  2 => s.kindTransfer,
  3 => s.kindLoan,
  _ => s.kindExpense, // 系统行正常不会出现在记账流；兜底无碍
};

/// 明细行是否可进编辑流（仅支出/收入/转账；借贷/系统行只读，
/// 口径同旧 UI `list::editable_type`——避免被记账页改坏语义）。
bool detailEditable(int detailType) => detailType >= 0 && detailType <= 2;

/// 明细行账户列文本：转账行拼 `转出 →转入`（口径同旧 UI reload_list）。
String accountText(DetailDto d) {
  if (d.detailType == 2 && d.targetAccountName.isNotEmpty) {
    return '${d.accountName} →${d.targetAccountName}';
  }
  return d.accountName;
}

String two(int n) => n.toString().padLeft(2, '0');
