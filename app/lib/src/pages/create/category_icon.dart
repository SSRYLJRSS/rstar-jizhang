// 分类图标映射（WP-18 记账页 / F3-04 落库样式）。
//
// 分类表 `icon/color` 由 F3-04 起真实读写；本文件提供按落库值渲染的图标候选，
// 并按分类名兜底（未设置样式或导入值为未知资源名时）。
//
// 种子分类的 `icon` 列存的是分类名本身，解析不出数字；因此按名匹配必须有一张
// 「种子分类名 → 图标」精确表，否则大量分类只能落到泛化的标签图标。精确表只
// 影响展示层，不写库；用户显式选过的图标仍以落库样式优先。
library;

import 'package:material_ui/material_ui.dart';

/// 分类图标候选（分类表单与按落库样式渲染共用；下标即存库 icon 值）。
///
/// 下标是落库协议的一部分：只能追加，不能重排或删除，否则已存数字图标的含义会漂移。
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

/// 分类名 → 图标（种子名精确表优先，其次关键词，兜底 `Icons.label_outline`）。
IconData categoryIconFor(String name) {
  if (name.isEmpty) return Icons.label_outline;
  final exact = categorySeedIcons[name];
  if (exact != null) return exact;
  // 顺序敏感：先匹配更具体的关键词（如「水电燃气」先于「水」）。
  for (final entry in categoryIconKeywords) {
    if (name.contains(entry.$1)) return entry.$2;
  }
  return Icons.label_outline;
}

/// 种子分类名 → 图标精确表（键与 `crates/rstar-storage/src/seed.rs` 的
/// `SEED_GROUPS` 二级分类名一致；重名分类共用一个键）。
///
/// 全部为 Material 线性图标，与首页功能图标同一套。语义不符的旧关键词命中
/// （例如「基金」曾落到饼图、「保险」曾落到盾牌）在此直接覆盖。
const Map<String, IconData> categorySeedIcons = <String, IconData>{
  // 餐饮
  '早餐': Icons.bakery_dining_outlined,
  '午餐': Icons.rice_bowl_outlined,
  '晚餐': Icons.dinner_dining_outlined,
  '夜宵': Icons.ramen_dining_outlined,
  '买菜原料': Icons.local_grocery_store_outlined,
  '饮料': Icons.local_drink_outlined,
  '水果': Icons.apple_outlined,
  '下午茶': Icons.local_cafe_outlined,
  '零食': Icons.icecream_outlined,
  '油盐酱醋': Icons.kitchen_outlined,
  '餐卡充值': Icons.payments_outlined,
  '伙食费': Icons.local_dining_outlined,
  '外卖会员': Icons.takeout_dining_outlined,
  '小吃': Icons.fastfood_outlined,
  '酒水': Icons.wine_bar_outlined,
  '餐饮其它': Icons.restaurant_outlined,
  // 交通
  '公交': Icons.directions_bus_outlined,
  '打车': Icons.local_taxi_outlined,
  '加油': Icons.local_gas_station_outlined,
  '充电': Icons.ev_station_outlined,
  '停车费': Icons.local_parking_outlined,
  '地铁': Icons.subway_outlined,
  '火车': Icons.train_outlined,
  '长途汽车': Icons.airport_shuttle_outlined,
  '飞机': Icons.flight_outlined,
  '自行车': Icons.pedal_bike_outlined,
  '船舶': Icons.sailing_outlined,
  '保养维修': Icons.car_repair_outlined,
  '过路过桥': Icons.toll_outlined,
  '罚款赔偿': Icons.gavel_outlined,
  '车款车贷': Icons.directions_car_outlined,
  '车险': Icons.shield_outlined,
  '洗车': Icons.local_car_wash_outlined,
  '公交卡充值': Icons.commute_outlined,
  '交通其它': Icons.alt_route_outlined,
  // 购物
  '服饰鞋包': Icons.checkroom_outlined,
  '家居百货': Icons.chair_outlined,
  '电器': Icons.devices_outlined,
  '生活用品': Icons.shopping_basket_outlined,
  '宝宝用品': Icons.child_care_outlined,
  '化妆护肤': Icons.spa_outlined,
  '烟酒': Icons.smoking_rooms_outlined,
  '电子数码': Icons.devices_other_outlined,
  '软件会员': Icons.subscriptions_outlined,
  '虚拟充值': Icons.cloud_outlined,
  '文具玩具': Icons.toys_outlined,
  '报刊书籍': Icons.auto_stories_outlined,
  '珠宝首饰': Icons.diamond_outlined,
  '家具家纺': Icons.bed_outlined,
  '保健用品': Icons.health_and_safety_outlined,
  '摄影文印': Icons.camera_alt_outlined,
  '配眼镜': Icons.visibility_outlined,
  '购物其它': Icons.shopping_bag_outlined,
  // 娱乐
  '电影': Icons.movie_outlined,
  '旅游度假': Icons.luggage_outlined,
  '网游电玩': Icons.sports_esports_outlined,
  '影视会员': Icons.live_tv_outlined,
  '麻将棋牌': Icons.casino_outlined,
  '洗浴足浴': Icons.shower_outlined,
  '运动健身': Icons.fitness_center_outlined,
  '花鸟宠物': Icons.pets_outlined,
  '聚会玩乐': Icons.celebration_outlined,
  '茶酒咖啡': Icons.coffee_outlined,
  'KTV': Icons.mic_outlined,
  '歌舞演出': Icons.theater_comedy_outlined,
  '亲子活动': Icons.family_restroom_outlined,
  '娱乐其它': Icons.interests_outlined,
  // 居家
  '水电燃气': Icons.water_drop_outlined,
  '住宿房租': Icons.home_outlined,
  '话费': Icons.phone_iphone_outlined,
  '美发美容': Icons.content_cut_outlined,
  '材料建材': Icons.handyman_outlined,
  '房款房贷': Icons.real_estate_agent_outlined,
  '快递邮政': Icons.local_shipping_outlined,
  '电脑宽带': Icons.router_outlined,
  '家政服务': Icons.cleaning_services_outlined,
  '物业费': Icons.apartment_outlined,
  '婚纱摄影': Icons.photo_camera_outlined,
  '运货搬家': Icons.moving_outlined,
  '手续费': Icons.percent_outlined,
  '漏记款': Icons.report_problem_outlined,
  '居家其它': Icons.house_outlined,
  // 医疗
  '医疗药品': Icons.medication_outlined,
  '挂号门诊': Icons.medical_information_outlined,
  '养身保健': Icons.self_improvement_outlined,
  '疫苗费': Icons.vaccines_outlined,
  '住院费': Icons.local_hospital_outlined,
  '体检费': Icons.monitor_heart_outlined,
  '产检费': Icons.pregnant_woman_outlined,
  '养老院': Icons.elderly_outlined,
  '洗牙补牙': Icons.face_outlined,
  '医疗其它': Icons.medical_services_outlined,
  // 教育
  '学杂教材': Icons.menu_book_outlined,
  '学费': Icons.school_outlined,
  '培训考试': Icons.quiz_outlined,
  '幼儿教育': Icons.child_friendly_outlined,
  '家教补习': Icons.psychology_outlined,
  '出国留学': Icons.language_outlined,
  '助学贷款': Icons.request_quote_outlined,
  '教育其它': Icons.school_outlined,
  // 投资
  '利息支出': Icons.percent_outlined,
  '保险': Icons.policy_outlined,
  '出资': Icons.handshake_outlined,
  '基金': Icons.candlestick_chart_outlined,
  '股票': Icons.show_chart_outlined,
  'P2P': Icons.account_tree_outlined,
  '数字货币': Icons.currency_bitcoin_outlined,
  '不动产': Icons.domain_outlined,
  '理财产品': Icons.workspace_premium_outlined,
  '投资贷款': Icons.request_quote_outlined,
  '银行存款': Icons.account_balance_outlined,
  '证券期货': Icons.candlestick_chart_outlined,
  '外汇': Icons.currency_exchange_outlined,
  '贵金属': Icons.workspace_premium_outlined,
  '收藏品': Icons.inventory_2_outlined,
  '投资其它': Icons.account_tree_outlined,
  // 人情
  '礼金红包': Icons.redeem_outlined,
  '物品': Icons.redeem_outlined,
  '孝敬': Icons.favorite_outlined,
  '请客': Icons.restaurant_outlined,
  '给予': Icons.volunteer_activism_outlined,
  '代付款': Icons.payments_outlined,
  '慈善捐款': Icons.groups_outlined,
  '人情其它': Icons.card_giftcard_outlined,
  // 生意
  '进货采购': Icons.inventory_2_outlined,
  '人工支出': Icons.badge_outlined,
  '材料辅助': Icons.construction_outlined,
  '办公费用': Icons.business_center_outlined,
  '交通运输': Icons.local_shipping_outlined,
  '工程付款': Icons.point_of_sale_outlined,
  '运营费': Icons.campaign_outlined,
  '会务费': Icons.event_outlined,
  '营销广告': Icons.campaign_outlined,
  '店面租金': Icons.storefront_outlined,
  '注册登记': Icons.description_outlined,
  '生意其它': Icons.work_outlined,
  // 收入
  '工资薪水': Icons.work_outlined,
  '兼职外快': Icons.work_history_outlined,
  '营业收入': Icons.point_of_sale_outlined,
  '红包': Icons.redeem_outlined,
  '利息': Icons.savings_outlined,
  '销售款': Icons.storefront_outlined,
  '退款返款': Icons.assignment_return_outlined,
  '报销款': Icons.receipt_long_outlined,
  '福利补贴': Icons.card_giftcard_outlined,
  '应收款': Icons.call_received_outlined,
  '生活费': Icons.account_balance_wallet_outlined,
  '奖金': Icons.emoji_events_outlined,
  '礼金': Icons.card_giftcard_outlined,
  '租金': Icons.cottage_outlined,
  '工程款': Icons.construction_outlined,
  '赔付款': Icons.handshake_outlined,
  '其它': Icons.label_outlined,
  // 转账
  '账户互转': Icons.sync_alt_outlined,
  '信用还款': Icons.credit_score_outlined,
  '理财买入': Icons.trending_up_outlined,
  '理财赎回': Icons.trending_down_outlined,
  // 借贷
  '借入': Icons.call_received_outlined,
  '借出': Icons.call_made_outlined,
  '还款': Icons.assignment_turned_in_outlined,
  '收款': Icons.call_received_outlined,
  // 系统
  '余额变更': Icons.price_check_outlined,
  '退款': Icons.assignment_return_outlined,
  '账单分期': Icons.credit_score_outlined,
};

/// 关键词 → 图标（顺序敏感；兜底种子精确表之外的自定义 / 导入分类）。
///
/// 全部为 Material 线性图标；旧表里的实心变体已换成 `_outlined`。
const List<(String, IconData)> categoryIconKeywords = <(String, IconData)>[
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
  ('餐卡充值', Icons.payments_outlined),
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
  ('工资', Icons.work_outlined),
  ('奖金', Icons.emoji_events_outlined),
  ('红包', Icons.redeem_outlined),
  ('利息', Icons.savings_outlined),
  ('退款', Icons.assignment_return_outlined),
  ('报销', Icons.receipt_long_outlined),
  ('投资', Icons.trending_up_outlined),
  ('股票', Icons.show_chart_outlined),
  ('基金', Icons.candlestick_chart_outlined),
  ('保险', Icons.policy_outlined),
  ('房租', Icons.home_outlined),
  ('人情', Icons.card_giftcard_outlined),
  ('借入', Icons.call_received_outlined),
  ('借出', Icons.call_made_outlined),
  ('还款', Icons.assignment_turned_in_outlined),
  ('收款', Icons.call_received_outlined),
  ('转账', Icons.sync_alt_outlined),
  ('账户互转', Icons.sync_alt_outlined),
  ('信用还款', Icons.credit_score_outlined),
  ('理财', Icons.account_balance_outlined),
];
