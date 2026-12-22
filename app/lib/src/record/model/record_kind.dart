// 记账类型四档（支出/收入/转账/借贷）：首页页签与面板共用中立法。
library;

/// 记账类型四档（对照旧 UI EntryKind；顺序即页签顺序）。
enum EntryKind { expense, income, transfer, loan }

/// 共享模型层别名（语义同 [EntryKind]）。
typedef RecordEntryKind = EntryKind;

/// 记账类型 → `details.detail_type` 存储常量（0 支出 / 1 收入 / 2 转账 / 3 借贷）。
extension EntryKindDetailType on EntryKind {
  /// 当前档位对应的存储常量。
  int get detailType => switch (this) {
    EntryKind.expense => 0,
    EntryKind.income => 1,
    EntryKind.transfer => 2,
    EntryKind.loan => 3,
  };
}
