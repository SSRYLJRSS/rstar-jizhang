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

/// 最近记录最大条数（与天数同时生效，默认 6，1..50）。
const String kHomeRecentLimitKey = 'home_recent_limit';

/// 首页区块顺序（`recent` / `budget` / `quick`）。
const String kHomeCardOrderKey = 'home_card_order';

/// 首页快捷入口顺序（路由列表）。
const String kHomeQuickEntriesKey = 'home_quick_entries';

/// 首页快捷入口 v2 迁移状态键（`pending` = 已切换待关闭提示；`1` = 已完成/新装静默）。
const String kHomeQuickMigratedV2Key = 'home_quick_migrated_v2';

/// 首页快捷入口已显式保存标记（区分「从未配置」与「显式保存空值」）。
const String kHomeQuickCustomizedKey = 'home_quick_customized';

/// B07 迁移前的旧默认快捷入口字符串（逗号分隔）。
const String kHomeQuickLegacyDefaultRaw =
    '/list,/charts,/accounts,/categories,/settings';

/// B07 迁移前的旧默认快捷入口列表。
const List<String> kHomeLegacyDefaultQuickEntries = <String>[
  '/list',
  '/charts',
  '/accounts',
  '/categories',
  '/settings',
];

/// 首页可选区块 key。
const String kHomeBlockRecent = 'recent';
const String kHomeBlockBudget = 'budget';
const String kHomeBlockQuick = 'quick';

/// 首页快捷入口可选池（顺序即设置页展示顺序）。
///
/// 隐藏停用后：`/tags-shops` 与 `/members` 从候选池移除；旧配置里的
/// 这两个路由在 [normalizeHomePrefs] 中按未知路由静默丢弃。
const List<String> kHomeQuickRoutes = <String>[
  '/list',
  '/charts',
  '/accounts',
  '/categories',
  '/books',
  '/settings',
  '/search',
  '/calendar',
  '/budgets',
  '/cycles',
  '/reimburse',
  '/receivable',
  '/links',
  '/backup',
  '/import-export',
  '/cloud',
  '/recycle',
  '/auto-bookkeeping',
  '/home-settings',
  '/create-settings',
];

/// 首页默认快捷入口（B07：移除与底部 Tab 重复的图表/账户，设置留抽屉）。
const List<String> kHomeDefaultQuickEntries = <String>[
  '/list',
  '/calendar',
  '/budgets',
  '/categories',
  '/auto-bookkeeping',
];

/// 首页最多展示的快捷入口数。
const int kHomeQuickMax = 5;

/// 首页展示偏好快照。
class HomePrefs {
  /// 创建偏好快照。
  const HomePrefs({
    this.showBudget = true,
    this.recentDays = 3,
    this.recentLimit = 6,
    this.cardOrder = const <String>[
      kHomeBlockRecent,
      kHomeBlockBudget,
      kHomeBlockQuick,
    ],
    this.quickEntries = kHomeDefaultQuickEntries,
  });

  /// 是否展示预算卡。
  final bool showBudget;

  /// 最近记录日分组上限。
  final int recentDays;

  /// 最近记录明细条数上限（与 [recentDays] 同时生效）。
  final int recentLimit;

  /// 区块顺序。
  final List<String> cardOrder;

  /// 快捷入口顺序（最多 [kHomeQuickMax] 个；其余在设置页的候选池里）。
  final List<String> quickEntries;

  /// 复制并替换字段。
  HomePrefs copyWith({
    bool? showBudget,
    int? recentDays,
    int? recentLimit,
    List<String>? cardOrder,
    List<String>? quickEntries,
  }) => HomePrefs(
    showBudget: showBudget ?? this.showBudget,
    recentDays: recentDays ?? this.recentDays,
    recentLimit: recentLimit ?? this.recentLimit,
    cardOrder: cardOrder ?? this.cardOrder,
    quickEntries: quickEntries ?? this.quickEntries,
  );
}

/// 读取首页偏好（生产环境走 bridge；脏值逐项回退）。
Future<HomePrefs> loadHomePrefs() async {
  final budget = await getConfig(key: kHomeShowBudgetKey);
  final days = int.tryParse(await getConfig(key: kHomeRecentDaysKey));
  final limit = int.tryParse(await getConfig(key: kHomeRecentLimitKey));
  final order = _parseList(await getConfig(key: kHomeCardOrderKey));
  final quick = _parseList(await getConfig(key: kHomeQuickEntriesKey));
  return normalizeHomePrefs(
    HomePrefs(
      showBudget: budget.isEmpty ? true : budget == '1',
      recentDays: days ?? 3,
      recentLimit: limit ?? 6,
      cardOrder:
          order ??
          const <String>[kHomeBlockRecent, kHomeBlockBudget, kHomeBlockQuick],
      quickEntries: quick ?? kHomeDefaultQuickEntries,
    ),
  );
}

/// 保存首页偏好（一次性写六个键，含 `home_quick_customized` 区分显式清空与缺键）。
Future<void> saveHomePrefs(HomePrefs prefs) async {
  await setConfig(key: kHomeShowBudgetKey, value: prefs.showBudget ? '1' : '0');
  await setConfig(key: kHomeRecentDaysKey, value: '${prefs.recentDays}');
  await setConfig(key: kHomeRecentLimitKey, value: '${prefs.recentLimit}');
  await setConfig(key: kHomeCardOrderKey, value: jsonEncode(prefs.cardOrder));
  await setConfig(
    key: kHomeQuickEntriesKey,
    value: jsonEncode(prefs.quickEntries),
  );
  await setConfig(key: kHomeQuickCustomizedKey, value: '1');
}

/// 首页快捷入口 v2 迁移结果。
enum HomeQuickMigrationAction {
  /// 不迁移、不提示。
  none,

  /// 全新安装：直接用新默认，静默标记完成且不弹提示。
  freshInstallSilent,

  /// 老库缺键或恰等于旧默认：切新默认并展示一次性可关闭提示。
  migrateAndHint,

  /// 已切换但用户尚未关闭提示：保持当前配置不变，继续展示提示。
  keepHintPending,
}

/// 纯函数判定 B07 首页快捷入口 v2 迁移策略。
///
/// - [rawQuickEntries]：`null` 表示键缺失；`''` 或 `'[]'` 表示用户显式清空，绝不迁移；
/// - [isLegacyDb]：存在历史账单或已有 `configs.home_quick_entries`；
/// - [migratedState]：`configs.home_quick_migrated_v2` 的原始值（`''` / `'pending'` / `'1'`）。
HomeQuickMigrationAction evaluateHomeQuickMigrationV2({
  required String? rawQuickEntries,
  required bool isLegacyDb,
  required String migratedState,
}) {
  if (migratedState == '1') return HomeQuickMigrationAction.none;
  if (migratedState == 'pending') {
    return HomeQuickMigrationAction.keepHintPending;
  }
  if (rawQuickEntries == null) {
    return isLegacyDb
        ? HomeQuickMigrationAction.migrateAndHint
        : HomeQuickMigrationAction.freshInstallSilent;
  }
  if (rawQuickEntries.isEmpty || rawQuickEntries == '[]') {
    return HomeQuickMigrationAction.none;
  }
  if (rawQuickEntries == kHomeQuickLegacyDefaultRaw) {
    return HomeQuickMigrationAction.migrateAndHint;
  }
  final parsed = _parseList(rawQuickEntries);
  if (parsed != null &&
      _sameRouteList(parsed, kHomeLegacyDefaultQuickEntries)) {
    return HomeQuickMigrationAction.migrateAndHint;
  }
  return HomeQuickMigrationAction.none;
}

bool _sameRouteList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 清理脏值：未知区块丢弃、缺失区块补到末尾；天数 1..5、条数 1..50、
/// 快捷入口最多 5 个。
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
    if (kHomeQuickRoutes.contains(route) &&
        !quick.contains(route) &&
        quick.length < kHomeQuickMax) {
      quick.add(route);
    }
  }
  return HomePrefs(
    showBudget: prefs.showBudget,
    recentDays: prefs.recentDays.clamp(1, 5),
    recentLimit: prefs.recentLimit.clamp(1, 50),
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
