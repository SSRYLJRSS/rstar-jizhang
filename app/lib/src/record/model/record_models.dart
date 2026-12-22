// 共享记账组件的中立展示模型：不依赖 bridge DTO，由调用方从 DTO 适配后传入。
library;

import 'package:material_ui/material_ui.dart';

/// 分类展示样式（图标/颜色；为空时由组件按 id 兜底）。
class RecordCategoryStyle {
  /// 创建分类展示样式。
  const RecordCategoryStyle({this.icon, this.color});

  /// 分类图标。
  final IconData? icon;

  /// 分类主色。
  final Color? color;
}

/// 中立分类模型（分类选择器、常用网格与分类行共用）。
class RecordCategory {
  /// 创建分类模型。
  const RecordCategory({
    required this.id,
    required this.groupId,
    required this.name,
    this.style = const RecordCategoryStyle(),
  });

  /// 分类 id。
  final int id;

  /// 所属一级组 id。
  final int groupId;

  /// 分类名称。
  final String name;

  /// 图标/颜色样式。
  final RecordCategoryStyle style;

  /// 图标（未设置时为 null，由组件兜底）。
  IconData? get icon => style.icon;

  /// 主色（未设置时为 null，由组件兜底）。
  Color? get color => style.color;

  /// 复制并覆盖指定字段。
  RecordCategory copyWith({
    int? id,
    int? groupId,
    String? name,
    RecordCategoryStyle? style,
  }) => RecordCategory(
    id: id ?? this.id,
    groupId: groupId ?? this.groupId,
    name: name ?? this.name,
    style: style ?? this.style,
  );
}

/// 中立一级分类组模型（组序即展示顺序）。
class RecordCategoryGroup {
  /// 创建一级组模型。
  const RecordCategoryGroup({
    required this.id,
    required this.name,
    required this.categories,
  });

  /// 组 id。
  final int id;

  /// 组名称。
  final String name;

  /// 组内二级分类（按调用方给定顺序）。
  final List<RecordCategory> categories;

  /// 复制并覆盖指定字段。
  RecordCategoryGroup copyWith({
    int? id,
    String? name,
    List<RecordCategory>? categories,
  }) => RecordCategoryGroup(
    id: id ?? this.id,
    name: name ?? this.name,
    categories: categories ?? this.categories,
  );
}

/// 账户类型 → 线性图标（口径与账户页同类分组一致）。
IconData accountKindIcon(int kind) => switch (kind) {
  0 => Icons.payments_outlined, // 现金
  1 => Icons.account_balance_outlined, // 储蓄卡
  2 => Icons.credit_card_outlined, // 信用卡
  3 => Icons.pie_chart_outline, // 净资产账户
  4 => Icons.trending_up, // 投资
  5 => Icons.card_giftcard_outlined, // 储值卡
  6 => Icons.smartphone_outlined, // 虚拟账户
  _ => Icons.request_quote_outlined, // 借款负债
};

/// 中立账户模型（账户选择器与账户行共用；余额为缓存展示值）。
class RecordAccount {
  /// 创建账户模型。
  const RecordAccount({
    required this.id,
    required this.name,
    required this.kind,
    required this.balanceCents,
  });

  /// 账户 id。
  final int id;

  /// 账户名称。
  final String name;

  /// 账户类型（0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/其它借款负债）。
  final int kind;

  /// 账户余额（分，缓存展示值）。
  final int balanceCents;
}
