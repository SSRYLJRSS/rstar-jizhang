// 分类图标映射（WP-18 记账页 / F3-04 落库样式）。
//
// 分类表 `icon/color` 由 F3-04 起真实读写；本文件提供按落库值渲染的图标候选，
// 并按分类名关键词兜底（未设置样式或导入值为未知资源名时）。
library;

import 'package:material_ui/material_ui.dart';

/// 分类图标候选（分类表单与按落库样式渲染共用；下标即存库 icon 值）。
const List<IconData> categoryIconChoices = <IconData>[
  Icons.label_outline,
  Icons.restaurant_outlined,
  Icons.local_cafe_outlined,
  Icons.shopping_bag_outlined,
  Icons.directions_bus_outlined,
  Icons.home_outlined,
  Icons.medical_services_outlined,
  Icons.school_outlined,
  Icons.sports_esports_outlined,
  Icons.receipt_long_outlined,
  Icons.work_outline,
  Icons.card_giftcard_outlined,
  Icons.savings_outlined,
  Icons.pets_outlined,
];

/// 分类名 → 图标（关键词优先，兜底 `Icons.label_outline`）。
IconData categoryIconFor(String name) {
  if (name.isEmpty) return Icons.label_outline;
  // 顺序敏感：先匹配更具体的关键词（如「水电燃气」先于「水」）。
  for (final entry in _iconKeywords) {
    if (name.contains(entry.$1)) return entry.$2;
  }
  return Icons.label_outline;
}

/// 关键词 → 图标（顺序敏感）。
const List<(String, IconData)> _iconKeywords = <(String, IconData)>[
  ('水电燃气', Icons.water_drop_outlined),
  ('住宿房租', Icons.home_outlined),
  ('买菜原料', Icons.local_grocery_store_outlined),
  ('生活用品', Icons.shopping_basket_outlined),
  ('早餐', Icons.bakery_dining_outlined),
  ('午餐', Icons.rice_bowl_outlined),
  ('晚餐', Icons.dinner_dining_outlined),
  ('夜宵', Icons.ramen_dining_outlined),
  ('零食', Icons.icecream_outlined),
  ('下午茶', Icons.local_cafe_outlined),
  ('饮料', Icons.local_drink_outlined),
  ('水果', Icons.apple_outlined),
  ('油盐酱醋', Icons.kitchen_outlined),
  ('餐卡充值', Icons.credit_card_outlined),
  ('餐饮', Icons.restaurant_outlined),
  ('公交', Icons.directions_bus_outlined),
  ('打车', Icons.local_taxi_outlined),
  ('地铁', Icons.subway_outlined),
  ('加油', Icons.local_gas_station_outlined),
  ('停车', Icons.local_parking_outlined),
  ('火车', Icons.train_outlined),
  ('机票', Icons.flight_outlined),
  ('交通', Icons.directions_car_outlined),
  ('购物', Icons.shopping_bag_outlined),
  ('衣服', Icons.checkroom_outlined),
  ('数码', Icons.devices_outlined),
  ('娱乐', Icons.movie_outlined),
  ('游戏', Icons.sports_esports_outlined),
  ('旅行', Icons.luggage_outlined),
  ('医疗', Icons.medical_services_outlined),
  ('药', Icons.medication_outlined),
  ('教育', Icons.school_outlined),
  ('书', Icons.menu_book_outlined),
  ('学习', Icons.school_outlined),
  ('工资', Icons.work_outline),
  ('奖金', Icons.emoji_events_outlined),
  ('红包', Icons.redeem_outlined),
  ('利息', Icons.savings_outlined),
  ('退款', Icons.assignment_return_outlined),
  ('报销', Icons.receipt_long_outlined),
  ('投资', Icons.trending_up),
  ('股票', Icons.show_chart),
  ('基金', Icons.pie_chart_outline),
  ('保险', Icons.verified_user_outlined),
  ('房租', Icons.home_outlined),
  ('人情', Icons.card_giftcard_outlined),
  ('借入', Icons.call_received),
  ('借出', Icons.call_made),
  ('还款', Icons.assignment_turned_in_outlined),
  ('收款', Icons.call_received),
  ('转账', Icons.swap_horiz),
  ('账户互转', Icons.swap_horiz),
  ('信用还款', Icons.credit_score_outlined),
  ('理财', Icons.account_balance_outlined),
];
