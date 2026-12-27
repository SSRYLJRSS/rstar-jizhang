// 检查点纯函数回归：不依赖网络、状态文件或时钟系统，全部用显式本地 DateTime。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/update/update_schedule.dart';
import 'package:rstar_flutter/src/update/update_state.dart';

import 'support/network_gate_test_support.dart';

int _ms(DateTime local) => local.millisecondsSinceEpoch;

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('最近检查点', () {
    final cases = <String, (DateTime, DateTime)>{
      '08:59 → 前一天 16:00': (
        DateTime(2026, 12, 14, 8, 59),
        DateTime(2026, 12, 13, 16),
      ),
      '09:00 整 → 当天 09:00': (
        DateTime(2026, 12, 14, 9),
        DateTime(2026, 12, 14, 9),
      ),
      '15:59 → 当天 09:00': (
        DateTime(2026, 12, 14, 15, 59),
        DateTime(2026, 12, 14, 9),
      ),
      '16:00 整 → 当天 16:00': (
        DateTime(2026, 12, 14, 16),
        DateTime(2026, 12, 14, 16),
      ),
      '23:59 → 当天 16:00': (
        DateTime(2026, 12, 14, 23, 59),
        DateTime(2026, 12, 14, 16),
      ),
      '次日 00:00 → 前一天 16:00': (
        DateTime(2026, 12, 15),
        DateTime(2026, 12, 14, 16),
      ),
      '跨月 01-01 08:00 → 12-31 16:00': (
        DateTime(2027, 1, 1, 8),
        DateTime(2026, 12, 31, 16),
      ),
      '跨年 01-01 08:00 → 前一年 12-31 16:00': (
        DateTime(2026, 1, 1, 8),
        DateTime(2025, 12, 31, 16),
      ),
    };
    cases.forEach((String name, (DateTime now, DateTime expected) testCase) {
      test(name, () {
        expect(latestUpdateCheckpoint(testCase.$1), testCase.$2);
      });
    });
  });

  group('下一个检查点（严格晚于当前时间）', () {
    final cases = <String, (DateTime, DateTime)>{
      '08:59 → 09:00': (
        DateTime(2026, 12, 14, 8, 59),
        DateTime(2026, 12, 14, 9),
      ),
      '09:00 整 → 16:00': (
        DateTime(2026, 12, 14, 9),
        DateTime(2026, 12, 14, 16),
      ),
      '15:59 → 16:00': (
        DateTime(2026, 12, 14, 15, 59),
        DateTime(2026, 12, 14, 16),
      ),
      '16:00 整 → 次日 09:00': (
        DateTime(2026, 12, 14, 16),
        DateTime(2026, 12, 15, 9),
      ),
      '00:30 → 当天 09:00': (
        DateTime(2026, 12, 14, 0, 30),
        DateTime(2026, 12, 14, 9),
      ),
      '跨年夜 23:30 → 次日 09:00': (
        DateTime(2026, 12, 31, 23, 30),
        DateTime(2027, 1, 1, 9),
      ),
    };
    cases.forEach((String name, (DateTime now, DateTime expected) testCase) {
      test(name, () {
        expect(nextUpdateCheckpoint(testCase.$1), testCase.$2);
      });
    });
  });

  test('检查点键是本地墙钟 yyyy-MM-ddTHH:mm', () {
    expect(updateCheckpointKey(DateTime(2026, 1, 2, 9)), '2026-01-02T09:00');
    expect(updateCheckpointKey(DateTime(2026, 12, 14, 16)), '2026-12-14T16:00');
  });

  group('是否该自动检查', () {
    test('从未成功检查 → 要查', () {
      expect(
        isUpdateCheckDue(
          const UpdateState(),
          DateTime(2026, 12, 14, 10),
          _ms(DateTime(2026, 12, 14, 10)),
        ),
        isTrue,
      );
    });

    test('关闭自动检查 → 不查', () {
      expect(
        isUpdateCheckDue(
          const UpdateState(autoCheck: false),
          DateTime(2026, 12, 14, 10),
          _ms(DateTime(2026, 12, 14, 10)),
        ),
        isFalse,
      );
    });

    test('同一检查点已查过 → 不查', () {
      final now = DateTime(2026, 12, 14, 15);
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(DateTime(2026, 12, 14, 9, 5))),
          now,
          _ms(now),
        ),
        isFalse,
      );
    });

    test('进入下一个检查点 → 要查', () {
      final now = DateTime(2026, 12, 14, 16, 5);
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(DateTime(2026, 12, 14, 9, 5))),
          now,
          _ms(now),
        ),
        isTrue,
      );
    });

    test('午夜后按前一天 16:00 判断', () {
      final now = DateTime(2026, 12, 15, 0, 30);
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(DateTime(2026, 12, 14, 9, 5))),
          now,
          _ms(now),
        ),
        isTrue,
      );
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(DateTime(2026, 12, 14, 16, 5))),
          now,
          _ms(now),
        ),
        isFalse,
      );
    });

    test('记录在未来超过 1 小时 → 补查一次', () {
      final now = DateTime(2026, 12, 14, 10);
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(now) + 2 * 3600000),
          now,
          _ms(now),
        ),
        isTrue,
      );
    });

    test('记录在未来 10 分钟（容差内）→ 按检查点不查', () {
      final now = DateTime(2026, 12, 14, 10);
      expect(
        isUpdateCheckDue(
          UpdateState(lastCheckMs: _ms(now) + 10 * 60000),
          now,
          _ms(now),
        ),
        isFalse,
      );
    });
  });
}
