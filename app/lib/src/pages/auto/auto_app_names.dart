// 自动记账内置应用的显示名与图标（设置页与诊断页共用）。
//
// key 来自 Rust `AUTO_APPS`，是稳定的持久化标识；显示名只能经 l10n 解析，
// 不允许在 Rust 或页面里写死第二份用户文案。
library;

import 'package:material_ui/material_ui.dart' show IconData, Icons;

import '../../l10n.dart';

/// 规则目录中的 10 个 canonical App key（固定顺序，用于探测与聚合）。
const List<String> kCanonicalAppKeys = <String>[
  'alipay',
  'wechat',
  'jd',
  'taobao',
  'meituan',
  'pdd',
  'dcep',
  'unionpay',
  'douyin',
  'mybank',
];

/// key → 本地化应用名（未知 key 原样显示，便于发现新增未翻译项）。
String autoAppName(String key, RstarStrings s) => switch (key) {
  'alipay' => s.autoAppAlipay,
  'wechat' => s.autoAppWechat,
  'jd' => s.autoAppJd,
  'taobao' => s.autoAppTaobao,
  'meituan' => s.autoAppMeituan,
  'pdd' => s.autoAppPdd,
  'dcep' => s.autoAppDcep,
  'unionpay' => s.autoAppUnionpay,
  'douyin' => s.autoAppDouyin,
  'mybank' => s.autoAppMybank,
  _ => key,
};

/// key → 列表图标（未知 key 用通用图标）。
IconData autoAppIcon(String key) => switch (key) {
  'alipay' => Icons.account_balance_wallet_outlined,
  'wechat' => Icons.chat_bubble_outline,
  'jd' => Icons.shopping_bag_outlined,
  'taobao' => Icons.storefront_outlined,
  'meituan' => Icons.restaurant_outlined,
  'pdd' => Icons.shopping_cart_outlined,
  'dcep' => Icons.payments_outlined,
  'unionpay' => Icons.credit_card_outlined,
  'douyin' => Icons.music_note_outlined,
  'mybank' => Icons.account_balance_outlined,
  _ => Icons.apps,
};
