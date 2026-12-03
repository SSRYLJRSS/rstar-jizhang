// 报表数据读取口（UI-08）。
//
// 生产实现只调用现有 bridge 接口；页面测试可注入假实现，不打开数据库。
// 所有窗口都是 Dart 用 `calendar.dart` 算好的显式 `[startMs, endMs)`，不传 0 占位。
library;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;

import '../../calendar.dart';
import '../../db.dart';
import '../../rust/api.dart';
import 'report_models.dart';

/// 报表页需要的数据读取能力。
abstract class ReportDataLoader {
  /// 当前账本信息（bookId / monthStart）。
  Future<AppInfo> ensureInfo();

  /// 显式窗口的收支汇总。
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  });

  /// 显式窗口的完整明细（六维构成与每日支出的输入）。
  Future<MonthDetailDto> loadMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  });

  /// 多窗口支出序列（只优化支出）。
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  });

  /// 当前账单月预算（仅月模式使用）。
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  });

  /// 账户与净资产（资产构成卡）。
  Future<AccountsPageDto> loadAccounts({required int bookId});

  /// 分类组/标签/成员/商家/账户名称字典。
  Future<ReportDictionaries> loadDictionaries({required int bookId});
}

/// production 实现：全部走现有 bridge。
class BridgeReportDataLoader implements ReportDataLoader {
  /// 创建 bridge 读取器。
  const BridgeReportDataLoader();

  @override
  Future<AppInfo> ensureInfo() => ensureDb();

  @override
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) => chartSummary(
    bookId: bookId,
    startMs: startMs,
    endMs: endMs,
    utcOffsetMs: utcOffsetMs,
  );

  @override
  Future<MonthDetailDto> loadMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  }) => dayGroupsWindow(
    bookId: bookId,
    startMs: startMs,
    endMs: endMs,
    year: year,
    month: month,
    utcOffsetMs: utcOffsetMs,
  );

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async {
    final values = await expenseTrendWindows(
      bookId: bookId,
      windowStarts: Int64List.fromList(<int>[
        for (final window in windows) window.startMs,
      ]),
      windowEnds: Int64List.fromList(<int>[
        for (final window in windows) window.endMs,
      ]),
    );
    return <int>[for (final value in values) value.toInt()];
  }

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) => listBudgetsWindow(
    bookId: bookId,
    monthStartMs: window.startMs,
    monthEndMs: window.endMs,
    monthText: CalendarWindows.monthLabel(window),
  );

  @override
  Future<AccountsPageDto> loadAccounts({required int bookId}) =>
      listAccountsFull(bookId: bookId);

  @override
  Future<ReportDictionaries> loadDictionaries({required int bookId}) async {
    // 先同时发出，再逐个 await，避免串行等待。
    // 支出与收入一级分类都读：支出构成和收入来源摘要共用同一份字典。
    final expenseGroupsFuture = listGroups(bookId: bookId, detailType: 0);
    final incomeGroupsFuture = listGroups(bookId: bookId, detailType: 1);
    final tagsFuture = listTags(bookId: bookId);
    final membersFuture = listMembers(bookId: bookId);
    final shopsFuture = listShops(bookId: bookId);
    final accountsFuture = listAccounts(bookId: bookId);
    final groups = <CategoryGroupDto>[
      ...await expenseGroupsFuture,
      ...await incomeGroupsFuture,
    ];
    final tags = await tagsFuture;
    final members = await membersFuture;
    final shops = await shopsFuture;
    final accounts = await accountsFuture;
    return ReportDictionaries(
      groups: <int, String>{for (final group in groups) group.id: group.name},
      tags: <int, String>{for (final tag in tags) tag.id: tag.name},
      members: <int, String>{for (final m in members) m.id: m.name},
      shops: <int, String>{for (final shop in shops) shop.id: shop.name},
      accounts: <int, String>{for (final a in accounts) a.id: a.name},
    );
  }
}
