// 首页展示偏好（F3-03）：卡片顺序、最近记录天数、预算卡与快捷入口。
//
// 只存展示偏好，不改任何账务口径；配置键沿用 configs 表（键值字符串），
// 列表用 JSON 数组，读取失败一律回退默认值，保证旧库/脏值不炸首页。
library;

import 'dart:convert';

import 'rust/api.dart';

/// 预算卡开关。
const String kHomeShowBudgetKey = 'home_show_budget';

/// 最近记录展示天数（首页日分组上限，1..5）。
const String kHomeRecentDaysKey = 'home_recent_days';

/// 首页区块顺序（`recent` / `budget` / `quick`）。
const String kHomeCardOrderKey = 'home_card_order';

/// 首页快捷入口顺序（路由列表）。
const String kHomeQuickEntriesKey = 'home_quick_entries';

/// 首页可选区块 key。
const String kHomeBlockRecent = 'recent';
const String kHomeBlockBudget = 'budget';
const String kHomeBlockQuick = 'quick';

/// 快捷入口可选路由（顺序即默认展示顺序）。
const List<String> kHomeQuickRoutes = <String>[
  '/list',
  '/charts',
  '/accounts',
  '/categories',
  '/books',
];

/// 首页展示偏好快照。
class HomePrefs {
  /// 创建偏好快照。
  const HomePrefs({
    this.showBudget = true,
    this.recentDays = 3,
    this.cardOrder = const <String>[
      kHomeBlockRecent,
      kHomeBlockBudget,
      kHomeBlockQuick,
    ],
    this.quickEntries = kHomeQuickRoutes,
  });

  /// 是否展示预算卡。
  final bool showBudget;

  /// 最近记录日分组上限。
  final int recentDays;

  /// 区块顺序。
  final List<String> cardOrder;

  /// 快捷入口顺序（可少于全集 = 隐藏其余）。
  final List<String> quickEntries;

  /// 复制并替换字段。
  HomePrefs copyWith({
    bool? showBudget,
    int? recentDays,
    List<String>? cardOrder,
    List<String>? quickEntries,
  }) => HomePrefs(
    showBudget: showBudget ?? this.showBudget,
    recentDays: recentDays ?? this.recentDays,
    cardOrder: cardOrder ?? this.cardOrder,
    quickEntries: quickEntries ?? this.quickEntries,
  );
}

/// 读取首页偏好（生产环境走 bridge；脏值逐项回退）。
Future<HomePrefs> loadHomePrefs() async {
  final budget = await getConfig(key: kHomeShowBudgetKey);
  final days = int.tryParse(await getConfig(key: kHomeRecentDaysKey));
  final order = _parseList(await getConfig(key: kHomeCardOrderKey));
  final quick = _parseList(await getConfig(key: kHomeQuickEntriesKey));
  return normalizeHomePrefs(
    HomePrefs(
      showBudget: budget.isEmpty ? true : budget == '1',
      recentDays: days ?? 3,
      cardOrder:
          order ??
          const <String>[kHomeBlockRecent, kHomeBlockBudget, kHomeBlockQuick],
      quickEntries: quick ?? kHomeQuickRoutes,
    ),
  );
}

/// 保存首页偏好（一次性写四个键）。
Future<void> saveHomePrefs(HomePrefs prefs) async {
  await setConfig(key: kHomeShowBudgetKey, value: prefs.showBudget ? '1' : '0');
  await setConfig(key: kHomeRecentDaysKey, value: '${prefs.recentDays}');
  await setConfig(key: kHomeCardOrderKey, value: jsonEncode(prefs.cardOrder));
  await setConfig(
    key: kHomeQuickEntriesKey,
    value: jsonEncode(prefs.quickEntries),
  );
}

/// 清理脏值：未知区块丢弃、缺失区块补到末尾；天数夹在 1..5。
HomePrefs normalizeHomePrefs(HomePrefs prefs) {
  const known = <String>[kHomeBlockRecent, kHomeBlockBudget, kHomeBlockQuick];
  final order = <String>[];
  for (final key in prefs.cardOrder) {
    if (known.contains(key) && !order.contains(key)) order.add(key);
  }
  for (final key in known) {
    if (!order.contains(key)) order.add(key);
  }
  final quick = <String>[];
  for (final route in prefs.quickEntries) {
    if (kHomeQuickRoutes.contains(route) && !quick.contains(route)) {
      quick.add(route);
    }
  }
  return HomePrefs(
    showBudget: prefs.showBudget,
    recentDays: prefs.recentDays.clamp(1, 5),
    cardOrder: order,
    quickEntries: quick,
  );
}

List<String>? _parseList(String raw) {
  if (raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded.whereType<String>().toList(growable: false);
    }
  } catch (_) {
    // 脏值回退默认
  }
  return null;
}
