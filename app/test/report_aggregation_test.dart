// UI-08 纯 Dart 报表测试：窗口、六维、空值桶、多归属、百分比、趋势与代际。
//
// 全部使用合成数据，不打开数据库、不调用 bridge。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/rust/api.dart';

/// 合成明细行；只填报表聚合关心的字段。
DetailDto detail({
  int id = 1,
  int detailType = 0,
  int? timeMs,
  int amountCents = 0,
  int groupId = 0,
  int categoryId = 0,
  String categoryName = '',
  int accountId = 0,
  String accountName = '',
  int shopId = 0,
  String shopName = '',
  List<int> tagIds = const <int>[],
  List<int> memberIds = const <int>[],
  bool includeInBudget = true,
  bool? countsInRegularStats,
  int refundCents = 0,
}) {
  return DetailDto(
    comboGroupId: 0,
    id: id,
    detailType: detailType,
    timeMs: timeMs ?? DateTime(2026, 1, 15, 12).millisecondsSinceEpoch,
    amountCents: amountCents,
    sign: '',
    categoryName: categoryName,
    accountName: accountName,
    remark: '',
    groupId: groupId,
    categoryId: categoryId,
    accountId: accountId,
    targetAccountId: 0,
    targetAccountName: '',
    currencyAmountCents: 0,
    currencyId: 0,
    currencyRateX1000: 1000,
    currencyNote: '',
    fromSrc: 0,
    bxState: 0,
    tagIds: Int64List.fromList(tagIds),
    memberIds: Int64List.fromList(memberIds),
    shopId: shopId,
    shopName: shopName,
    preferentialCents: 0,
    refundCents: refundCents,
    feeCents: 0,
    includeInBudget: includeInBudget,
    countsInRegularStats: countsInRegularStats ?? includeInBudget,
    paid: true,
    dueDateMs: 0,
    photoCount: 0,
    address: '',
    linkId: 0,
    checked: false,
    imgJson: '',

    comboName: '',

    splitParentId: 0,

    mergedIntoId: 0,

    importBatchId: 0,
  );
}

/// 一组覆盖六维与排除规则的合成记录。
List<DetailDto> sampleRows() => <DetailDto>[
  // 100：两个标签、两个成员、完整分类/账户/商家。
  detail(
    id: 1,
    amountCents: 100,
    groupId: 1,
    categoryId: 11,
    categoryName: '早餐',
    accountId: 1,
    accountName: '现金',
    shopId: 1,
    shopName: '小店',
    tagIds: <int>[1, 2],
    memberIds: <int>[1, 2],
  ),
  // 50：无分类/无账户/无商家/无标签/无成员。
  detail(id: 2, amountCents: 50),
  // 收入不计入支出构成。
  detail(id: 3, detailType: 1, amountCents: 999, groupId: 1, categoryId: 11),
  // 不计入收支。
  detail(
    id: 4,
    amountCents: 70,
    groupId: 1,
    categoryId: 11,
    accountId: 1,
    includeInBudget: false,
  ),
  // 转账。
  detail(id: 5, detailType: 2, amountCents: 80, accountId: 1),
  // 借贷。
  detail(id: 6, detailType: 3, amountCents: 30, groupId: 1),
  // 历史 id 已从字典消失（group 999），带一个标签与账户/商家。
  detail(
    id: 7,
    amountCents: 20,
    groupId: 999,
    categoryId: 999,
    accountId: 2,
    accountName: '旧账户',
    shopId: 2,
    shopName: '旧商家',
    tagIds: <int>[1],
  ),
  // 行内重复 id：tag 1 / member 1 只计一次完整金额 10。
  detail(
    id: 8,
    amountCents: 10,
    groupId: 1,
    categoryId: 12,
    categoryName: '午餐',
    accountId: 1,
    accountName: '现金',
    shopId: 1,
    shopName: '小店',
    tagIds: <int>[1, 1],
    memberIds: <int>[1, 1],
  ),
];

const ReportDictionaries sampleDictionaries = ReportDictionaries(
  groups: <int, String>{1: '餐饮'},
  accounts: <int, String>{1: '现金', 2: '旧账户'},
  tags: <int, String>{1: '出差', 2: '报销'},
  members: <int, String>{1: '自己', 2: '同事'},
  shops: <int, String>{1: '小店', 2: '旧商家'},
);

Map<int, int> amountById(List<ReportBucket> buckets) => <int, int>{
  for (final bucket in buckets) bucket.id: bucket.amountCents,
};

void main() {
  group('月窗口（账单月）', () {
    test('月初 1 日、月中、月末、31 日都落在正确账单月', () {
      for (final day in <int>[1, 15, 28, 31]) {
        final anchor = DateTime(2026, 1, day, 12);
        final window = CalendarWindows.billingMonthAt(
          anchor.millisecondsSinceEpoch,
          1,
        );
        expect(
          window.startMs,
          DateTime(2026, 1, 1).millisecondsSinceEpoch,
          reason: '2026-01-$day 应属于 1 月账单月',
        );
        expect(window.endMs, DateTime(2026, 2, 1).millisecondsSinceEpoch);
      }
    });

    test('短月 clamp：月起 31 在 2 月夹到 28 日，不跨进 3 月', () {
      final window = CalendarWindows.billingMonth(
        DateTime(2026, 2, 28, 12),
        31,
      );
      expect(window.startMs, DateTime(2026, 2, 28).millisecondsSinceEpoch);
      expect(window.endMs, DateTime(2026, 3, 31).millisecondsSinceEpoch);
      expect(CalendarWindows.civilYear(2026).startMs, lessThan(window.startMs));
    });

    test('短月 clamp：4 月 30 日，起点 31 落到 4 月最后一天', () {
      final window = CalendarWindows.billingMonth(
        DateTime(2026, 4, 30, 12),
        31,
      );
      expect(window.startMs, DateTime(2026, 4, 30).millisecondsSinceEpoch);
      expect(window.endMs, DateTime(2026, 5, 31).millisecondsSinceEpoch);
    });

    test('跨年：1 月初属于当年 1 月，12 月末起算日 15 跨到次年 1 月', () {
      final jan = CalendarWindows.billingMonth(DateTime(2026, 1, 1), 1);
      expect(jan.startMs, DateTime(2026, 1, 1).millisecondsSinceEpoch);
      final dec = CalendarWindows.billingMonth(DateTime(2025, 12, 20), 15);
      expect(dec.startMs, DateTime(2025, 12, 15).millisecondsSinceEpoch);
      expect(dec.endMs, DateTime(2026, 1, 15).millisecondsSinceEpoch);
    });

    test('[start, end)：右端点属于下一个账单月', () {
      final window = CalendarWindows.billingMonth(DateTime(2026, 8, 20), 15);
      final next = CalendarWindows.billingMonthAt(window.endMs, 15);
      expect(next.startMs, window.endMs);
      expect(window.endMs, greaterThan(window.startMs));
    });

    test('上一期/下一期与当前窗口首尾相接，且可逆', () {
      final current = CalendarWindows.billingMonth(DateTime(2026, 3, 10), 15);
      final prev = CalendarWindows.shiftBillingMonth(current, -1, 15);
      final next = CalendarWindows.shiftBillingMonth(current, 1, 15);
      expect(prev.endMs, current.startMs);
      expect(next.startMs, current.endMs);
      expect(
        CalendarWindows.shiftBillingMonth(prev, 1, 15).startMs,
        current.startMs,
      );
      expect(
        CalendarWindows.shiftBillingMonth(next, -1, 15).startMs,
        current.startMs,
      );
    });

    test('lastBillingMonths 12 个账单月可跨 13 个自然月且首尾相接', () {
      final current = CalendarWindows.billingMonth(DateTime(2026, 9, 20), 15);
      final windows = CalendarWindows.lastBillingMonths(current, 12, 15);
      expect(windows.length, 12);
      for (var i = 0; i + 1 < windows.length; i++) {
        expect(windows[i].endMs, windows[i + 1].startMs);
      }
      expect(windows.last.startMs, current.startMs);
    });
  });

  group('年窗口（自然年 12 个自然月）', () {
    test('恰好 12 个自然月，首末边界与自然年一致', () {
      final year = CalendarWindows.civilYear(2026);
      final months = CalendarWindows.civilYearMonths(2026);
      expect(months.length, 12);
      expect(months.first.startMs, year.startMs);
      expect(months.first.startMs, DateTime(2026, 1, 1).millisecondsSinceEpoch);
      expect(months.last.endMs, DateTime(2027, 1, 1).millisecondsSinceEpoch);
      expect(months.last.endMs, year.endMs);
      for (var i = 0; i + 1 < months.length; i++) {
        expect(months[i].endMs, months[i + 1].startMs);
      }
    });

    test('12 个自然月点合计等于年窗口合计（每条记录恰好落在一个窗口）', () {
      final rows = <DetailDto>[
        detail(
          id: 1,
          amountCents: 10,
          timeMs: DateTime(2026, 1, 1).millisecondsSinceEpoch,
        ),
        detail(
          id: 2,
          amountCents: 20,
          timeMs: DateTime(2026, 6, 30, 23, 59).millisecondsSinceEpoch,
        ),
        detail(
          id: 3,
          amountCents: 30,
          timeMs: DateTime(2026, 12, 31, 23, 59).millisecondsSinceEpoch,
        ),
      ];
      final year = CalendarWindows.civilYear(2026);
      final months = CalendarWindows.civilYearMonths(2026);
      var monthSum = 0;
      for (final row in rows) {
        final matches = months
            .where((w) => row.timeMs >= w.startMs && row.timeMs < w.endMs)
            .length;
        expect(matches, 1, reason: '记录 ${row.id} 必须恰好落在一个自然月');
      }
      for (final month in months) {
        monthSum += expenseTotal(
          rows.where(
            (row) => row.timeMs >= month.startMs && row.timeMs < month.endMs,
          ),
        );
      }
      final yearTotal = expenseTotal(
        rows.where(
          (row) => row.timeMs >= year.startMs && row.timeMs < year.endMs,
        ),
      );
      expect(monthSum, yearTotal);
      expect(yearTotal, 60);
    });
  });

  group('退款净额', () {
    test('构成与每日支出都按「原额 − 退款」计', () {
      final rows = <DetailDto>[
        detail(
          id: 1,
          amountCents: 10000,
          refundCents: 3000,
          groupId: 1,
          categoryId: 1,
          categoryName: '餐饮',
          accountId: 1,
        ),
      ];
      final group = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.group,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(group), <int, int>{1: 7000});
      final window = TimeWindow(
        DateTime(2026, 1, 15).millisecondsSinceEpoch,
        DateTime(2026, 1, 16).millisecondsSinceEpoch,
      );
      final daily = dailyExpenses(rows: rows, window: window);
      expect(
        daily.fold<int>(0, (sum, p) => sum + p.expenseCents),
        7000,
        reason: '每日值之和必须与总览净额一致',
      );
    });

    test('未结算预记/报销/不计入不进入任何报表口径', () {
      final rows = <DetailDto>[
        // 普通支出 10000，退 3000 → 7000
        detail(id: 1, amountCents: 10000, refundCents: 3000, groupId: 1),
        // 未结算预记：后端标记不计入普通统计
        detail(
          id: 2,
          amountCents: 5000,
          groupId: 1,
          countsInRegularStats: false,
        ),
        // 待报销/已报销：同样不计入
        detail(
          id: 3,
          amountCents: 800,
          groupId: 1,
          countsInRegularStats: false,
        ),
        // 不计入收支
        detail(
          id: 4,
          amountCents: 600,
          groupId: 1,
          includeInBudget: false,
        ),
      ];
      expect(expenseTotal(rows), 7000);
      final group = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.group,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(group), <int, int>{1: 7000});
      final window = TimeWindow(
        DateTime(2026, 1, 15).millisecondsSinceEpoch,
        DateTime(2026, 1, 16).millisecondsSinceEpoch,
      );
      final daily = dailyExpenses(rows: rows, window: window);
      expect(daily.fold<int>(0, (sum, p) => sum + p.expenseCents), 7000);
    });
  });

  group('六维构成', () {
    test('大类/小类/账户/商家：含空值桶与未知 id', () {
      final rows = sampleRows();
      final group = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.group,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(group), <int, int>{1: 110, 0: 50, 999: 20});
      expect(group.first.name, '餐饮');
      final unknown = group.firstWhere((b) => b.id == 999);
      expect(unknown.name, isEmpty, reason: '字典缺失保留未知项，不静默丢弃');

      final category = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.category,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(category), <int, int>{11: 100, 0: 50, 999: 20, 12: 10});

      final account = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.account,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(account), <int, int>{1: 110, 0: 50, 2: 20});

      final shop = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.shop,
        dictionaries: sampleDictionaries,
      );
      expect(amountById(shop), <int, int>{1: 110, 0: 50, 2: 20});
    });

    test('标签/成员：多归属完整金额，空值独立桶，行内重复 id 去重', () {
      final rows = sampleRows();
      final tag = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.tag,
        dictionaries: sampleDictionaries,
      );
      // tag1 = 100(r1) + 20(r7) + 10(r8) = 130；tag2 = 100(r1)；空 = 50(r2)
      expect(amountById(tag), <int, int>{1: 130, 2: 100, 0: 50});
      expect(
        sumAmounts(tag.map((b) => b.amountCents)),
        280,
        reason: '多归属桶合计可以大于支出总额',
      );

      final member = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.member,
        dictionaries: sampleDictionaries,
      );
      // member1 = 100 + 10 = 110；member2 = 100；空 = 50(r2) + 20(r7)
      expect(amountById(member), <int, int>{1: 110, 2: 100, 0: 70});
      expect(sumAmounts(member.map((b) => b.amountCents)), 280);
      expect(tag.first.isMultiAttributionForTest, isTrue);
    });

    test('排除规则：收入/转账/借贷/不计入收支都不进支出构成', () {
      final rows = sampleRows();
      expect(expenseTotal(rows), 180);
      expect(incomeTotal(rows), 999);
      final buckets = aggregateBreakdown(
        rows: rows,
        dimension: ReportDimension.group,
        dictionaries: sampleDictionaries,
      );
      expect(sumAmounts(buckets.map((b) => b.amountCents)), 180);
      expect(buckets.any((b) => b.amountCents == 80), isFalse);
      expect(buckets.any((b) => b.amountCents == 30), isFalse);
      expect(buckets.any((b) => b.amountCents == 70), isFalse);
    });

    test('收入维度只统计收入记录', () {
      final buckets = aggregateBreakdown(
        rows: sampleRows(),
        dimension: ReportDimension.category,
        dictionaries: sampleDictionaries,
        detailType: 1,
      );
      expect(amountById(buckets), <int, int>{11: 999});
    });
  });

  group('排行、其他与整数百分比', () {
    test('空数据为 0 个桶；空桶百分比全 0', () {
      final buckets = aggregateBreakdown(
        rows: const <DetailDto>[],
        dimension: ReportDimension.group,
        dictionaries: sampleDictionaries,
      );
      expect(buckets, isEmpty);
      expect(integerPercents(<int>[0, 0]), <int>[0, 0]);
      expect(integerPercents(const <int>[]), isEmpty);
    });

    test('单桶 100%', () {
      expect(integerPercents(<int>[1234]), <int>[100]);
    });

    test('Top5 + 其他：默认 6 项，其他金额为剩余合计', () {
      final buckets = <ReportBucket>[
        for (var i = 0; i < 7; i++)
          ReportBucket(
            dimension: ReportDimension.group,
            id: i + 1,
            amountCents: (7 - i) * 10,
          ),
      ];
      final top = topWithOther(buckets);
      expect(top.length, 6);
      expect(top.last.isOther, isTrue);
      expect(top.last.id, -1);
      expect(top.last.amountCents, 30);
      expect(
        sumAmounts(top.map((b) => b.amountCents)),
        sumAmounts(buckets.map((b) => b.amountCents)),
      );
    });

    test('整数百分比合计恒为 100，极端比例不出现负数', () {
      for (final amounts in <List<int>>[
        <int>[101, 99, 0],
        <int>[1, 1, 1],
        <int>[333, 333, 334],
        <int>[50, 50],
        <int>[1],
        <int>[0, 1],
      ]) {
        final percents = integerPercents(amounts);
        expect(percents.fold<int>(0, (a, b) => a + b), 100);
        expect(percents.every((p) => p >= 0), isTrue);
      }
      expect(integerPercents(<int>[101, 99, 0]), <int>[51, 49, 0]);
    });

    test('同金额稳定排序：按名称再按 id，不随插入顺序跳动', () {
      final buckets = <ReportBucket>[
        const ReportBucket(
          dimension: ReportDimension.group,
          id: 3,
          amountCents: 100,
          name: '乙',
        ),
        const ReportBucket(
          dimension: ReportDimension.group,
          id: 2,
          amountCents: 100,
          name: '甲',
        ),
        const ReportBucket(
          dimension: ReportDimension.group,
          id: 1,
          amountCents: 100,
          name: '乙',
        ),
      ]..sort(compareBuckets);
      // 同金额先按名称升序（'乙' < '甲'），同名再按 id 升序。
      expect(buckets.map((b) => b.id).toList(), <int>[1, 3, 2]);
    });
  });

  group('趋势', () {
    test('结余 = 收入 − 支出，负结余保留', () {
      final windows = CalendarWindows.lastBillingMonths(
        CalendarWindows.billingMonth(DateTime(2026, 3, 1), 1),
        2,
        1,
      );
      final points = buildTrendPoints(
        windows: windows,
        expenses: <int>[100, 500],
        incomes: <int>[300, 200],
      );
      expect(points.length, 2);
      expect(points[0].balanceCents, 200);
      expect(points[1].balanceCents, -300);
    });

    test('无记录月补 0，缺失序列不越界', () {
      final windows = CalendarWindows.civilYearMonths(2026);
      final points = buildTrendPoints(
        windows: windows,
        expenses: <int>[10],
        incomes: const <int>[],
      );
      expect(points.length, 12);
      expect(points.first.expenseCents, 10);
      expect(points.first.incomeCents, 0);
      expect(points.last.expenseCents, 0);
      expect(points.last.balanceCents, 0);
    });

    test('较上期：零分母返回 null，不产生 NaN/除零', () {
      expect(deltaPermille(100, 0), isNull);
      expect(deltaPermille(0, 0), isNull);
      expect(deltaPermille(150, 100), 500);
      expect(deltaPermille(50, 100), -500);
    });

    test('每日支出只累计支出且计入收支，覆盖窗口内每一天', () {
      final window = CalendarWindows.billingMonth(DateTime(2026, 2, 1), 1);
      final rows = <DetailDto>[
        detail(
          id: 1,
          amountCents: 10,
          timeMs: DateTime(2026, 2, 3, 10).millisecondsSinceEpoch,
        ),
        detail(
          id: 2,
          detailType: 2,
          amountCents: 999,
          timeMs: DateTime(2026, 2, 3, 11).millisecondsSinceEpoch,
        ),
        detail(
          id: 3,
          amountCents: 7,
          includeInBudget: false,
          timeMs: DateTime(2026, 2, 3, 12).millisecondsSinceEpoch,
        ),
        detail(
          id: 4,
          amountCents: 5,
          timeMs: DateTime(2026, 2, 4, 9).millisecondsSinceEpoch,
        ),
      ];
      final days = dailyExpenses(rows: rows, window: window);
      expect(days.length, 28);
      expect(days[2].expenseCents, 10);
      expect(days[3].expenseCents, 5);
      expect(sumAmounts(days.map((d) => d.expenseCents)), 15);
    });
  });

  group('竞态与有界并发', () {
    test('旧 generation 不再是最新，不能覆盖新期间', () {
      final generation = RequestGeneration();
      final first = generation.next();
      final second = generation.next();
      expect(generation.isCurrent(first), isFalse);
      expect(generation.isCurrent(second), isTrue);
    });

    test('runBounded 保持顺序且并发不超过上限', () async {
      var running = 0;
      var peak = 0;
      final tasks = <Future<int> Function()>[
        for (var i = 0; i < 7; i++)
          () async {
            running++;
            if (running > peak) peak = running;
            await Future<void>.delayed(const Duration(milliseconds: 1));
            running--;
            return i;
          },
      ];
      final result = await runBounded(tasks, limit: 3);
      expect(result, <int>[0, 1, 2, 3, 4, 5, 6]);
      expect(peak, lessThanOrEqualTo(3));
    });
  });
}

extension on ReportBucket {
  /// 只用于断言维度语义的测试别名（不改变生产模型）。
  bool get isMultiAttributionForTest => dimension.isMultiAttribution;
}
