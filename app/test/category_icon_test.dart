// 分类图标体系回归（批次 1：A1 / A2 / F19 / F20 / F25）。
//
// 种子名来源：`crates/rstar-storage/src/seed.rs` 的 `SEED_GROUPS`
// （168 条 / 164 个唯一名；基金、保险、股票、漏记款各出现两次）。Rust 侧改名后
// 本测试不会自动发现，只能人肉同步。这里只放展示层断言，不写库。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/category_style.dart';
import 'package:rstar_flutter/src/pages/create/category_icon.dart';

/// 164 个唯一种子分类名（重复名只保留一次）。
const List<String> _seedNames = <String>[
  // 餐饮 16
  '早餐', '午餐', '晚餐', '夜宵', '买菜原料', '饮料', '水果', '下午茶',
  '零食', '油盐酱醋', '餐卡充值', '伙食费', '外卖会员', '小吃', '酒水', '餐饮其它',
  // 交通 19
  '公交', '打车', '加油', '充电', '停车费', '地铁', '火车', '长途汽车', '飞机',
  '自行车', '船舶', '保养维修', '过路过桥', '罚款赔偿', '车款车贷', '车险', '洗车',
  '公交卡充值', '交通其它',
  // 购物 18
  '服饰鞋包', '家居百货', '电器', '生活用品', '宝宝用品', '化妆护肤', '烟酒',
  '电子数码', '软件会员', '虚拟充值', '文具玩具', '报刊书籍', '珠宝首饰',
  '家具家纺', '保健用品', '摄影文印', '配眼镜', '购物其它',
  // 娱乐 14
  '电影', '旅游度假', '网游电玩', '影视会员', '麻将棋牌', '洗浴足浴', '运动健身',
  '花鸟宠物', '聚会玩乐', '茶酒咖啡', 'KTV', '歌舞演出', '亲子活动', '娱乐其它',
  // 居家 15
  '水电燃气', '住宿房租', '话费', '美发美容', '材料建材', '房款房贷', '快递邮政',
  '电脑宽带', '家政服务', '物业费', '婚纱摄影', '运货搬家', '手续费', '漏记款',
  '居家其它',
  // 医疗 10
  '医疗药品', '挂号门诊', '养身保健', '疫苗费', '住院费', '体检费', '产检费',
  '养老院', '洗牙补牙', '医疗其它',
  // 教育 8
  '学杂教材', '学费', '培训考试', '幼儿教育', '家教补习', '出国留学', '助学贷款',
  '教育其它',
  // 投资 16
  '利息支出', '保险', '出资', '基金', '股票', 'P2P', '数字货币', '不动产',
  '理财产品', '投资贷款', '银行存款', '证券期货', '外汇', '贵金属', '收藏品',
  '投资其它',
  // 人情 8
  '礼金红包', '物品', '孝敬', '请客', '给予', '代付款', '慈善捐款', '人情其它',
  // 生意 12
  '进货采购', '人工支出', '材料辅助', '办公费用', '交通运输', '工程付款', '运营费',
  '会务费', '营销广告', '店面租金', '注册登记', '生意其它',
  // 收入 17（21 条里 基金 / 股票 / 保险 / 漏记款 已在上面出现）
  '工资薪水', '兼职外快', '营业收入', '红包', '利息', '销售款', '退款返款',
  '报销款', '福利补贴', '应收款', '生活费', '奖金', '礼金', '租金', '工程款',
  '赔付款', '其它',
  // 转账 4
  '账户互转', '信用还款', '理财买入', '理财赎回',
  // 借贷 4
  '借入', '借出', '还款', '收款',
  // 系统 3
  '余额变更', '退款', '账单分期',
];

void main() {
  test('164 个唯一种子名都解析出非 label_outline 的图标', () {
    expect(_seedNames.toSet().length, 164);
    final missing = <String>[
      for (final name in _seedNames)
        if (categoryIconFor(name) == Icons.label_outline) name,
    ];
    expect(missing, isEmpty, reason: '这些种子名仍落到兜底图标: $missing');
  });

  test('种子精确表覆盖全部 164 个唯一名', () {
    final missing = <String>[
      for (final name in _seedNames)
        if (!categorySeedIcons.containsKey(name)) name,
    ];
    expect(missing, isEmpty, reason: '精确表缺少: $missing');
  });

  test('categoryIconChoices[0..13] 与基线逐一相等', () {
    // 与 `category_style.dart` 基线一致：下标是落库协议，只能追加、不能重排。
    expect(categoryIconChoices, <IconData>[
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
    ]);
  });

  test('精确表与关键词表里没有实心图标', () {
    // F25 里点名的 5 个实心变体；出现即说明又混进了旧式图标。
    final solid = <IconData>{
      Icons.trending_up,
      Icons.show_chart,
      Icons.call_received,
      Icons.call_made,
      Icons.swap_horiz,
    };
    for (final entry in categorySeedIcons.entries) {
      expect(
        solid.contains(entry.value),
        isFalse,
        reason: '${entry.key} 用了实心图标',
      );
    }
    for (final entry in categoryIconKeywords) {
      expect(
        solid.contains(entry.$2),
        isFalse,
        reason: '关键词「${entry.$1}」用了实心图标',
      );
    }
    // 精确表也不应把「未设置」显式写成兜底标签。
    expect(categorySeedIcons.values.contains(Icons.label_outline), isFalse);
  });

  test('共享解析：落库样式优先，未设置时按分类名匹配', () {
    final styled = CategoryStyle(
      icon: categoryIconChoices[3],
      iconText: '3',
      colorText: '',
    );
    expect(categoryIconOf(styled, '午餐'), categoryIconChoices[3]);
    expect(categoryIconOf(null, '午餐'), Icons.rice_bowl_outlined);
  });
}
