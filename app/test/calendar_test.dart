// RP-02：本地日历窗口测试（不依赖固定时区；全部用本地 DateTime 断言）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/calendar.dart';

void main() {
  group('localDay', () {
    test('本地日窗口是 [当天 0 点, 次日 0 点)', () {
      final w = CalendarWindows.localDay(DateTime(2026, 8, 1, 0, 30));
      expect(w.startMs, DateTime(2026, 8, 1).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2026, 8, 2).millisecondsSinceEpoch);
    });
  });

  group('billingMonth（月起算日）', () {
    test('月初 00:30 属当月（东八区场景的本地语义）', () {
      final w = CalendarWindows.billingMonth(
        DateTime(2026, 8, 1, 0, 30),
        1,
      );
      expect(w.startMs, DateTime(2026, 8, 1).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2026, 9, 1).millisecondsSinceEpoch);
    });

    test('月起算日 15：8/14 23:59 与 8/15 00:00 分属两个账单月', () {
      final before = CalendarWindows.billingMonth(
        DateTime(2026, 8, 14, 23, 59),
        15,
      );
      final after = CalendarWindows.billingMonth(
        DateTime(2026, 8, 15, 0, 0),
        15,
      );
      expect(before.startMs, DateTime(2026, 7, 15).millisecondsSinceEpoch);
      expect(before.endMs, DateTime(2026, 8, 15).millisecondsSinceEpoch);
      expect(after.startMs, DateTime(2026, 8, 15).millisecondsSinceEpoch);
      expect(after.endMs, DateTime(2026, 9, 15).millisecondsSinceEpoch);
      expect(before.endMs, after.startMs, reason: '左闭右开相邻窗口无缝');
    });

    test('小月 clamp：月起 31 在 4 月用 4 月最后一天，不错进 5 月', () {
      final w = CalendarWindows.billingMonth(DateTime(2026, 4, 30, 12), 31);
      expect(w.startMs, DateTime(2026, 4, 30).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2026, 5, 31).millisecondsSinceEpoch);
    });

    test('月起 31 在 2 月夹到 28/29 日', () {
      final w = CalendarWindows.billingMonth(DateTime(2026, 2, 28, 12), 31);
      expect(w.startMs, DateTime(2026, 2, 28).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2026, 3, 31).millisecondsSinceEpoch);
    });

    test('年界：2026-01-01 归入 2026 年 1 月窗口', () {
      final w = CalendarWindows.billingMonth(DateTime(2026, 1, 1, 0, 0), 1);
      expect(w.startMs, DateTime(2026, 1, 1).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2026, 2, 1).millisecondsSinceEpoch);
      expect(CalendarWindows.monthLabel(w), '2026-01');
    });

    test('窗口右端属于下一个窗口（左闭右开）', () {
      final w = CalendarWindows.billingMonth(DateTime(2026, 8, 20), 15);
      final next = CalendarWindows.billingMonthAt(w.endMs, 15);
      expect(next.startMs, w.endMs);
      expect(next.endMs, greaterThan(next.startMs));
    });
  });

  group('lastBillingMonths（12 桶趋势）', () {
    test('月起 15 时 12 个账单月连续、不重不漏，当前月保留', () {
      final current = CalendarWindows.billingMonth(
        DateTime(2026, 9, 20),
        15,
      );
      final windows = CalendarWindows.lastBillingMonths(current, 12, 15);
      expect(windows.length, 12);
      // 窗口首尾相接
      for (var i = 0; i + 1 < windows.length; i++) {
        expect(windows[i].endMs, windows[i + 1].startMs);
      }
      // 当前月 9/20 落在最后一个窗口（旧实现会因跨 13 个自然月被丢掉）
      final last = windows.last;
      final probe = DateTime(2026, 9, 20).millisecondsSinceEpoch;
      expect(probe >= last.startMs && probe < last.endMs, isTrue);
      // 上一个账单月的 8/20 落在倒数第二个
      final prevProbe = DateTime(2026, 8, 20).millisecondsSinceEpoch;
      final prev = windows[windows.length - 2];
      expect(prevProbe >= prev.startMs && prevProbe < prev.endMs, isTrue);
      // 12 个账单月跨 13 个自然月
      final firstLocal =
          DateTime.fromMillisecondsSinceEpoch(windows.first.startMs);
      expect(firstLocal.year, 2025);
      expect(firstLocal.month, 10);
    });

    test('count <= 0 返回空', () {
      final w = CalendarWindows.billingMonth(DateTime(2026, 8, 1), 1);
      expect(CalendarWindows.lastBillingMonths(w, 0, 1), isEmpty);
    });
  });

  group('civilYear', () {
    test('自然年窗口按本地 1/1 到次年 1/1', () {
      final w = CalendarWindows.civilYear(2026);
      expect(w.startMs, DateTime(2026, 1, 1).millisecondsSinceEpoch);
      expect(w.endMs, DateTime(2027, 1, 1).millisecondsSinceEpoch);
    });
  });
}
