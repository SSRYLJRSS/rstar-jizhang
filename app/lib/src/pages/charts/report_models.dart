// 报表纯 Dart 聚合与模型（UI-08）。
//
// 依据 `docs/ui-migration-v5/03-data-contracts.md` §2–§5：
// - 输入永远是显式窗口 `[startMs, endMs)` 内的完整 `DetailDto` 记录，不读分页前 N 条；
// - 普通收支只累计 `countsInRegularStats == true` 且 `detailType` 为 0 支出 / 1 收入的
//   记录（该标记由 Rust 按余额/月报同一口径给出：排除不计入、待报销/已报销、未结算
//   预记；前端不再自行推导，避免两套口径漂移）；
// - 金额按「原额 - 退款」净贡献累计，与后端 `regular_stat_delta` 一致；
// - 转账 / 借贷 / 系统类不进入收支；
// - 标签与成员是多归属：一条记录有两个标签则两个标签各计整笔金额，不去重跨行；
//   同一行重复 id 先按行去重；
// - 金额全程 int 分，不使用 double 参与账务聚合。
//
// 本文件不依赖 Flutter UI，可被纯 Dart 单测直接覆盖。
library;

import '../../calendar.dart';
import '../../rust/api.dart';

/// 支出/收入六维构成维度。
enum ReportDimension {
  /// 大类（一级分类组）。
  group,

  /// 小类（二级分类）。
  category,

  /// 标签（多归属）。
  tag,

  /// 角色/成员（多归属）。
  member,

  /// 账户。
  account,

  /// 商家。
  shop;

  /// 空值桶钻取参数（`/list` 的 `emptyDimension`）。
  String get emptyDimensionKey => name;

  /// 是否多归属维度（占比分母为全部归属桶之和）。
  bool get isMultiAttribution =>
      this == ReportDimension.tag || this == ReportDimension.member;
}

/// 报表字典（分类组、标签、成员、账户、商家名称）。
///
/// 同一账本会话缓存；账本切换或字典编辑返回后由页面负责失效。
class ReportDictionaries {
  /// 创建字典（默认全空，UI 用未知项兜底）。
  const ReportDictionaries({
    this.groups = const <int, String>{},
    this.accounts = const <int, String>{},
    this.tags = const <int, String>{},
    this.members = const <int, String>{},
    this.shops = const <int, String>{},
  });

  /// 一级分类组 id → 名称。
  final Map<int, String> groups;

  /// 账户 id → 名称。
  final Map<int, String> accounts;

  /// 标签 id → 名称。
  final Map<int, String> tags;

  /// 成员 id → 名称。
  final Map<int, String> members;

  /// 商家 id → 名称。
  final Map<int, String> shops;

  /// 维度对应的名称表（分类维度没有字典，名称来自明细行快照）。
  Map<int, String> namesOf(ReportDimension dimension) => switch (dimension) {
    ReportDimension.group => groups,
    ReportDimension.account => accounts,
    ReportDimension.tag => tags,
    ReportDimension.member => members,
    ReportDimension.shop => shops,
    ReportDimension.category => const <int, String>{},
  };
}

/// 一个构成桶（排行与环图共用同一份列表）。
class ReportBucket {
  /// 创建桶。
  const ReportBucket({
    required this.dimension,
    required this.id,
    required this.amountCents,
    this.name = '',
    this.isEmpty = false,
    this.isOther = false,
  });

  /// 所属维度。
  final ReportDimension dimension;

  /// 桶对应 id：有效 id > 0；空值桶 = 0；合并的「其他」= -1。
  final int id;

  /// 金额（分，整数）。
  final int amountCents;

  /// 名称快照（空串 = 字典缺失，UI 显示已删除/未知项）。
  final String name;

  /// 是否空值桶（未设置分类 / 无标签 / 未设置成员 / 未设置账户 / 未填写商家）。
  final bool isEmpty;

  /// 是否由 Top5 之外的桶合并而来。
  final bool isOther;
}

/// 折线/柱状趋势的一个点（窗口 + 收入/支出）。
class TrendPoint {
  /// 创建趋势点。
  const TrendPoint({
    required this.window,
    required this.expenseCents,
    required this.incomeCents,
  });

  /// 该点对应的显式窗口（账单月或自然月）。
  final TimeWindow window;

  /// 支出（分）。
  final int expenseCents;

  /// 收入（分）。
  final int incomeCents;

  /// 结余 = 收入 − 支出（可能为负）。
  int get balanceCents => incomeCents - expenseCents;
}

/// 每日支出点（仅月模式）。
class DailyExpensePoint {
  /// 创建每日支出点。
  const DailyExpensePoint({required this.day, required this.expenseCents});

  /// 本地自然日（00:00）。
  final DateTime day;

  /// 当日支出（分）。
  final int expenseCents;
}

/// 报表请求代际：只有最新代际的响应允许写回页面。
class RequestGeneration {
  int _current = 0;

  /// 当前代际。
  int get current => _current;

  /// 开始新一轮请求并返回新代际。
  int next() => ++_current;

  /// 该代际是否仍是最新。
  bool isCurrent(int generation) => generation == _current;
}

/// 有界并发执行（默认最多 3 个并发请求）。
///
/// 趋势 12 个窗口若一次全部发出会产生无控请求；这里保持顺序结果并限制并发。
Future<List<T>> runBounded<T>(
  List<Future<T> Function()> tasks, {
  int limit = 3,
}) async {
  if (tasks.isEmpty) return <T>[];
  final results = List<T?>.filled(tasks.length, null);
  final effective = limit < 1 ? 1 : limit;
  var cursor = 0;
  Future<void> worker() async {
    while (true) {
      final index = cursor;
      cursor++;
      if (index >= tasks.length) return;
      results[index] = await tasks[index]();
    }
  }

  await Future.wait(<Future<void>>[
    for (var i = 0; i < effective && i < tasks.length; i++) worker(),
  ]);
  return <T>[for (final item in results) item as T];
}

/// 展开月视图全部明细行（完整窗口记录）。
List<DetailDto> flattenMonth(MonthDetailDto month) => <DetailDto>[
  for (final day in month.days) ...day.rows,
];

/// 普通支出总额（分）。转账/借贷/系统/不计入/待报销/未结算预记一律排除。
int expenseTotal(Iterable<DetailDto> rows) {
  var total = 0;
  for (final row in rows) {
    if (row.countsInRegularStats && row.detailType == 0) {
      total += row.amountCents - row.refundCents;
    }
  }
  return total;
}

/// 普通收入总额（分）。
int incomeTotal(Iterable<DetailDto> rows) {
  var total = 0;
  for (final row in rows) {
    if (row.countsInRegularStats && row.detailType == 1) {
      total += row.amountCents - row.refundCents;
    }
  }
  return total;
}

/// 汇总一组金额（int 分）。
int sumAmounts(Iterable<int> amounts) {
  var total = 0;
  for (final amount in amounts) {
    total += amount;
  }
  return total;
}

/// 六维构成聚合。
///
/// - [rows] 必须是当前显式窗口的完整记录；
/// - [detailType] 默认 0 支出（收入来源摘要传 1）；
/// - 空值进入独立桶；字典缺失的 id 保留桶并用空名称交给 UI 显示未知项；
/// - 标签/成员逐行按 id 去重，但跨行不做全局去重（一行计一次完整金额）。
List<ReportBucket> aggregateBreakdown({
  required Iterable<DetailDto> rows,
  required ReportDimension dimension,
  required ReportDictionaries dictionaries,
  int detailType = 0,
}) {
  final sums = <int, int>{};
  final names = <int, String>{};

  void addAmount(int id, int amount, String name) {
    sums[id] = (sums[id] ?? 0) + amount;
    if (name.isNotEmpty && (names[id] ?? '').isEmpty) names[id] = name;
  }

  for (final row in rows) {
    if (!row.countsInRegularStats) continue;
    if (row.detailType != detailType) continue;
    // 与后端普通收支同一口径：按「原额 - 退款」的净贡献聚合，
    // 否则有退款时构成/每日值会与总览差一笔。
    final amount = row.amountCents - row.refundCents;
    switch (dimension) {
      case ReportDimension.group:
        final id = row.groupId;
        addAmount(id, amount, dictionaries.groups[id] ?? '');
      case ReportDimension.category:
        final id = row.categoryId;
        addAmount(id, amount, row.categoryName);
      case ReportDimension.tag:
        final ids = <int>{for (final id in row.tagIds) id.toInt()};
        if (ids.isEmpty) {
          addAmount(0, amount, '');
        } else {
          for (final id in ids) {
            addAmount(id, amount, dictionaries.tags[id] ?? '');
          }
        }
      case ReportDimension.member:
        final ids = <int>{for (final id in row.memberIds) id.toInt()};
        if (ids.isEmpty) {
          addAmount(0, amount, '');
        } else {
          for (final id in ids) {
            addAmount(id, amount, dictionaries.members[id] ?? '');
          }
        }
      case ReportDimension.account:
        final id = row.accountId;
        addAmount(id, amount, dictionaries.accounts[id] ?? row.accountName);
      case ReportDimension.shop:
        final id = row.shopId;
        addAmount(id, amount, dictionaries.shops[id] ?? row.shopName);
    }
  }

  final buckets = <ReportBucket>[
    for (final entry in sums.entries)
      ReportBucket(
        dimension: dimension,
        id: entry.key,
        amountCents: entry.value,
        name: names[entry.key] ?? '',
        isEmpty: entry.key == 0,
      ),
  ];
  buckets.sort(compareBuckets);
  return buckets;
}

/// 桶排序：金额降序；同额按名称、再按稳定 id 升序。
int compareBuckets(ReportBucket a, ReportBucket b) {
  final byAmount = b.amountCents.compareTo(a.amountCents);
  if (byAmount != 0) return byAmount;
  final byName = a.name.compareTo(b.name);
  if (byName != 0) return byName;
  return a.id.compareTo(b.id);
}

/// 默认 Top5 + 「其他」；不足或等于 TopN 时原样返回。
List<ReportBucket> topWithOther(List<ReportBucket> buckets, {int topN = 5}) {
  if (buckets.length <= topN) return List<ReportBucket>.unmodifiable(buckets);
  final otherAmount = sumAmounts(<int>[
    for (var i = topN; i < buckets.length; i++) buckets[i].amountCents,
  ]);
  return List<ReportBucket>.unmodifiable(<ReportBucket>[
    ...buckets.take(topN),
    ReportBucket(
      dimension: buckets.first.dimension,
      id: -1,
      amountCents: otherAmount,
      isOther: true,
    ),
  ]);
}

/// 整数百分比（合计恒为 100，且不产生负数）。
///
/// 常规情况：前 N−1 项四舍五入，最后一项吸收 `100 − 已显示项之和`。
/// 极端比例下最后一项可能为负（例如 50.5% / 49.5% / 0%），此时不能硬截为 0，
/// 改用最大余数法重新分配，保证合计 100 且没有负数。
List<int> integerPercents(List<int> amounts) {
  if (amounts.isEmpty) return const <int>[];
  final safe = <int>[for (final amount in amounts) amount < 0 ? 0 : amount];
  final total = sumAmounts(safe);
  if (total <= 0) return List<int>.filled(amounts.length, 0);
  final result = <int>[];
  var used = 0;
  for (var i = 0; i + 1 < safe.length; i++) {
    final part = (safe[i] * 100 + total ~/ 2) ~/ total;
    result.add(part);
    used += part;
  }
  final last = 100 - used;
  if (last >= 0) {
    result.add(last);
    return result;
  }
  // 最后一项会出现负数：改用最大余数法。
  final floors = <int>[];
  final remainders = <int>[];
  var assigned = 0;
  for (final amount in safe) {
    final exact = amount * 100;
    final floor = exact ~/ total;
    floors.add(floor);
    remainders.add(exact % total);
    assigned += floor;
  }
  final order = <int>[for (var i = 0; i < amounts.length; i++) i]
    ..sort((a, b) {
      final byRemainder = remainders[b].compareTo(remainders[a]);
      return byRemainder != 0 ? byRemainder : a.compareTo(b);
    });
  var remaining = 100 - assigned;
  for (final index in order) {
    if (remaining <= 0) break;
    floors[index] += 1;
    remaining -= 1;
  }
  return floors;
}

/// 较上期变化（千分位，整数）。上期为 0 时返回 null（零分母不计算、不产生 NaN）。
int? deltaPermille(int current, int previous) {
  if (previous == 0) return null;
  return ((current - previous) * 1000) ~/ previous.abs();
}

/// 由窗口序列与支出/收入序列构造趋势点；缺失值补 0。
List<TrendPoint> buildTrendPoints({
  required List<TimeWindow> windows,
  required List<int> expenses,
  required List<int> incomes,
}) {
  return <TrendPoint>[
    for (var i = 0; i < windows.length; i++)
      TrendPoint(
        window: windows[i],
        expenseCents: i < expenses.length ? expenses[i] : 0,
        incomeCents: i < incomes.length ? incomes[i] : 0,
      ),
  ];
}

/// 窗口内每日支出（仅累计支出且计入收支的记录）。
///
/// 输出覆盖窗口内每个本地自然日（无记录为 0），顺序旧→新。
List<DailyExpensePoint> dailyExpenses({
  required Iterable<DetailDto> rows,
  required TimeWindow window,
}) {
  final start = window.startLocal;
  final end = window.endLocal;
  final first = DateTime(start.year, start.month, start.day);
  final last = DateTime(end.year, end.month, end.day);
  final sums = <DateTime, int>{};
  for (
    var day = first;
    day.isBefore(last);
    day = DateTime(day.year, day.month, day.day + 1)
  ) {
    sums[day] = 0;
  }
  for (final row in rows) {
    if (!row.countsInRegularStats || row.detailType != 0) continue;
    final local = DateTime.fromMillisecondsSinceEpoch(row.timeMs);
    final key = DateTime(local.year, local.month, local.day);
    final current = sums[key];
    if (current == null) continue;
    sums[key] = current + row.amountCents - row.refundCents;
  }
  return <DailyExpensePoint>[
    for (final entry in sums.entries)
      DailyExpensePoint(day: entry.key, expenseCents: entry.value),
  ];
}
