// Item 73A 日期时间滚轮纯函数回归：日历边界、初值逐列钳位、分钟整点与高度预算表。
//
// 全部使用合成日期，不触碰真实账单与平台通道。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_math.dart';

void main() {
  group('daysInMonth / clampSelectedDay', () {
    test('闰年、平年与大小月天数', () {
      expect(daysInMonth(2024, 2), 29);
      expect(daysInMonth(2025, 2), 28);
      expect(daysInMonth(2100, 2), 28);
      expect(daysInMonth(2026, 4), 30);
      expect(daysInMonth(2026, 12), 31);
    });

    test('日钳位到合法范围', () {
      expect(clampSelectedDay(31, 2026, 2), 28);
      expect(clampSelectedDay(31, 2024, 2), 29);
      expect(clampSelectedDay(31, 2026, 4), 30);
      expect(clampSelectedDay(31, 2026, 1), 31);
      expect(clampSelectedDay(0, 2026, 1), 1);
    });
  });

  group('clampInitialWheelValue', () {
    test('1999-12-31 与 2101-01-01 按年钳位且不写回输入', () {
      final low = DateTime(1999, 12, 31, 23, 59, 45, 678);
      final lowValue = clampInitialWheelValue(
        initialMs: low.millisecondsSinceEpoch,
      );
      expect(
        lowValue,
        const DateTimeWheelValue(
          year: 2000,
          month: 12,
          day: 31,
          hour: 23,
          minute: 59,
        ),
      );

      final high = DateTime(2101, 1, 1, 0, 0);
      final highValue = clampInitialWheelValue(
        initialMs: high.millisecondsSinceEpoch,
      );
      expect(
        highValue,
        const DateTimeWheelValue(
          year: 2100,
          month: 1,
          day: 1,
          hour: 0,
          minute: 0,
        ),
      );
    });

    test('闰年 2/29 与平年 2/28 正常显示', () {
      final leap = clampInitialWheelValue(
        initialMs: DateTime(2024, 2, 29, 8, 7).millisecondsSinceEpoch,
      );
      expect(
        leap,
        const DateTimeWheelValue(
          year: 2024,
          month: 2,
          day: 29,
          hour: 8,
          minute: 7,
        ),
      );
      final normal = clampInitialWheelValue(
        initialMs: DateTime(2025, 2, 28, 8, 7).millisecondsSinceEpoch,
      );
      expect(normal.day, 28);
    });

    test('0 与负值回退到 now，避免展示 1970/负数索引', () {
      final now = DateTime(2026, 12, 21, 14, 5);
      for (final raw in <int>[0, -1, -86400000]) {
        final value = clampInitialWheelValue(initialMs: raw, now: now);
        expect(
          value,
          const DateTimeWheelValue(
            year: 2026,
            month: 12,
            day: 21,
            hour: 14,
            minute: 5,
          ),
          reason: 'initialMs=$raw',
        );
      }
    });

    test('回退的 now 越界时同样按年与日历钳位', () {
      final value = clampInitialWheelValue(
        initialMs: 0,
        now: DateTime(1995, 6, 15, 9, 30),
      );
      expect(value.year, 2000);
      expect(value.month, 6);
      expect(value.day, 15);
    });

    test('非零秒/毫秒只取到分钟显示，不改变调用方原值', () {
      final original = DateTime(2026, 12, 1, 12, 30, 45, 678);
      final rawMs = original.millisecondsSinceEpoch;
      final value = clampInitialWheelValue(initialMs: rawMs);
      expect(value.hour, 12);
      expect(value.minute, 30);
      expect(rawMs, original.millisecondsSinceEpoch);
    });
  });

  group('buildEpochMs', () {
    test('确认新值固定分钟整点毫秒（秒/毫秒清零）', () {
      final original = DateTime(2026, 12, 1, 12, 30, 45, 678);
      final shown = clampInitialWheelValue(
        initialMs: original.millisecondsSinceEpoch,
      );
      final ms = buildEpochMs(
        year: shown.year,
        month: shown.month,
        day: shown.day,
        hour: shown.hour,
        minute: shown.minute,
      );
      expect(ms, DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch);
      expect(ms % 60000, 0);
      expect(original.millisecondsSinceEpoch % 60000, isNot(0));
    });

    test('跨年/跨月按本地日历构造，返回 UTC 毫秒', () {
      final ms = buildEpochMs(
        year: 2026,
        month: 12,
        day: 31,
        hour: 23,
        minute: 59,
      );
      expect(ms, DateTime(2026, 12, 31, 23, 59).millisecondsSinceEpoch);
      expect(ms % 60000, 0);
      final next = DateTime.fromMillisecondsSinceEpoch(ms + 60000);
      expect(next, DateTime(2027, 1, 1, 0, 0));
    });

    test('固定时区下 DST 空洞归一为已知 epoch 且非假时刻', () {
      // 固定 America/New_York（EST UTC-5 / EDT UTC-4）墙钟解析器，不依赖测试机器时区；
      // 2026-03-08 02:00..02:59 不存在，按本地日历前移为 03:xx EDT。
      DateTime newYork(int year, int month, int day, int hour, int minute) {
        final wall = DateTime.utc(year, month, day, hour, minute);
        final dstStart = DateTime.utc(2026, 3, 8, 2);
        final dstEnd = DateTime.utc(2026, 11, 1, 2);
        if (year == 2026 && month == 3 && day == 8 && hour == 2) {
          return DateTime.utc(
            year,
            month,
            day,
            hour + 1,
            minute,
          ).add(const Duration(hours: 4));
        }
        final offsetHours = !wall.isBefore(dstStart) && wall.isBefore(dstEnd)
            ? 4
            : 5;
        return wall.add(Duration(hours: offsetHours));
      }

      final gap = buildEpochMs(
        year: 2026,
        month: 3,
        day: 8,
        hour: 2,
        minute: 30,
        localDateTime: newYork,
      );
      // 不存在的 02:30 归一为 03:30 EDT（UTC-4），即 07:30 UTC。
      expect(gap, DateTime.utc(2026, 3, 8, 7, 30).millisecondsSinceEpoch);
      expect(gap % 60000, 0);
      expect(
        gap,
        isNot(DateTime.utc(2026, 3, 8, 2, 30).millisecondsSinceEpoch),
      );

      // 冬令时与空洞后的正常时刻也落到明确已知 epoch。
      expect(
        buildEpochMs(
          year: 2026,
          month: 1,
          day: 15,
          hour: 9,
          minute: 5,
          localDateTime: newYork,
        ),
        DateTime.utc(2026, 1, 15, 14, 5).millisecondsSinceEpoch,
      );
      expect(
        buildEpochMs(
          year: 2026,
          month: 3,
          day: 8,
          hour: 3,
          minute: 30,
          localDateTime: newYork,
        ),
        DateTime.utc(2026, 3, 8, 7, 30).millisecondsSinceEpoch,
      );
    });
  });

  group('DateTimeWheelLayout 预算表', () {
    test('常规留白按黄金分割阶梯 8/13/21 排列且 chrome 与阶梯一致', () {
      const regular = DateTimeWheelSpacing.regular;
      expect(regular.outerMargin, dateTimeWheelTightGap);
      expect(regular.titleGap, dateTimeWheelTightGap);
      expect(regular.headerGap, dateTimeWheelTightGap);
      expect(regular.previewGap, dateTimeWheelMediumGap);
      expect(regular.groupGap, dateTimeWheelSectionGap);
      expect(regular.actionsGap, dateTimeWheelSectionGap);
      expect(
        dateTimeWheelMediumGap / dateTimeWheelTightGap,
        closeTo(dateTimeWheelGoldenRatio, 0.01),
      );
      expect(
        dateTimeWheelSectionGap / dateTimeWheelMediumGap,
        closeTo(dateTimeWheelGoldenRatio, 0.01),
      );
      expect(
        dateTimeWheelSectionGap / dateTimeWheelTightGap,
        closeTo(dateTimeWheelGoldenRatio * dateTimeWheelGoldenRatio, 0.02),
      );
      expect(regular.chromeWithoutPreview, 218);
      expect(regular.chromeWithPreview, 253);
      expect(DateTimeWheelSpacing.compact.chromeWithoutPreview, 152);
      expect(DateTimeWheelSpacing.compact.chromeWithPreview, 176);
    });

    test('320×568 top=24 bottom=48 → 509', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 320,
        screenHeight: 568,
        topInset: 24,
        bottomInset: 48,
        leftInset: 0,
        rightInset: 0,
      );
      expect(layout.maxSheetHeight, 511);
      expect(layout.targetRows, 3);
      expect(layout.showPreview, isTrue);
      expect(layout.spacing, same(DateTimeWheelSpacing.regular));
      expect(layout.chrome, 253);
      expect(layout.rows, 2);
      expect(layout.itemExtent, 46);
      expect(layout.viewportHeight, 92);
      expect(layout.contentHeight, 509);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
      expect(layout.contentWidth, 288);
      expect(layout.fits, isTrue);
    });

    test('320×568 top=32 bottom=48 → 509', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 320,
        screenHeight: 568,
        topInset: 32,
        bottomInset: 48,
        leftInset: 0,
        rightInset: 0,
      );
      expect(layout.maxSheetHeight, 511);
      expect(layout.chrome, 253);
      expect(layout.rows, 2);
      expect(layout.itemExtent, 44);
      expect(layout.viewportHeight, 88);
      expect(layout.contentHeight, 509);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
    });

    test('568×320 cutout=24 bottom=48 → 288（横屏隐预览、1 行 44dp）', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 568,
        screenHeight: 320,
        topInset: 0,
        bottomInset: 48,
        leftInset: 24,
        rightInset: 24,
      );
      expect(layout.maxSheetHeight, 288);
      expect(layout.targetRows, 1);
      expect(layout.showPreview, isFalse);
      expect(layout.spacing, same(DateTimeWheelSpacing.compact));
      expect(layout.chrome, 152);
      expect(layout.rows, 1);
      expect(layout.itemExtent, 44);
      expect(layout.viewportHeight, 44);
      expect(layout.contentHeight, 288);
      expect(layout.contentWidth, 488);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
    });

    test('568×320 cutout=32 bottom=24 → 272', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 568,
        screenHeight: 320,
        topInset: 0,
        bottomInset: 24,
        leftInset: 32,
        rightInset: 32,
      );
      expect(layout.maxSheetHeight, 288);
      expect(layout.showPreview, isFalse);
      expect(layout.rows, 1);
      expect(layout.itemExtent, 48);
      expect(layout.contentHeight, 272);
      expect(layout.contentWidth, 472);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
    });

    test('360×720 top=32 bottom=48 → 621（targetRows=4，预算取 3 行）', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 360,
        screenHeight: 720,
        topInset: 32,
        bottomInset: 48,
        leftInset: 0,
        rightInset: 0,
      );
      expect(layout.maxSheetHeight, 648);
      expect(layout.targetRows, 4);
      expect(layout.showPreview, isTrue);
      expect(layout.chrome, 253);
      expect(layout.rows, 3);
      expect(layout.itemExtent, 48);
      expect(layout.viewportHeight, 144);
      expect(layout.contentHeight, 621);
      expect(layout.contentWidth, 328);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
    });

    test('宽屏不设 640 上限，内容宽按全宽扣安全区与 32dp', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 800,
        screenHeight: 600,
        topInset: 0,
        bottomInset: 0,
        leftInset: 0,
        rightInset: 0,
      );
      expect(layout.maxSheetHeight, 540);
      expect(layout.contentWidth, 768);
      expect(layout.contentHeight, 535);
      expect(layout.contentHeight, lessThanOrEqualTo(layout.maxSheetHeight));
    });

    test('IME 打开时预算取屏高减键盘高度，不溢出', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 360,
        screenHeight: 720,
        topInset: 32,
        bottomInset: 48,
        leftInset: 0,
        rightInset: 0,
        imeBottom: 300,
      );
      expect(layout.maxSheetHeight, 420);
      expect(layout.targetRows, 1);
      expect(layout.spacing, same(DateTimeWheelSpacing.compact));
      expect(layout.contentHeight, 328);
      expect(layout.contentHeight, lessThanOrEqualTo(420));
      expect(layout.contentHeight + 300, lessThanOrEqualTo(720));
    });

    test('极端矮可用区退化到 1 行且不溢出', () {
      final layout = DateTimeWheelLayout.compute(
        screenWidth: 320,
        screenHeight: 200,
        topInset: 0,
        bottomInset: 0,
        leftInset: 0,
        rightInset: 0,
      );
      expect(layout.maxSheetHeight, 180);
      expect(layout.showPreview, isFalse);
      expect(layout.fits, isFalse);
      expect(layout.rows, 1);
      expect(layout.contentHeight, lessThanOrEqualTo(180));
    });

    test('各尺寸档位视口恒为 rows×itemExtent 且不超 90% 高度', () {
      final cases =
          <
            ({
              double width,
              double height,
              double top,
              double bottom,
              double left,
              double right,
            })
          >[
            (width: 320, height: 568, top: 24, bottom: 48, left: 0, right: 0),
            (width: 320, height: 568, top: 32, bottom: 48, left: 0, right: 0),
            (width: 568, height: 320, top: 0, bottom: 48, left: 24, right: 24),
            (width: 568, height: 320, top: 0, bottom: 24, left: 32, right: 32),
            (width: 360, height: 720, top: 32, bottom: 48, left: 0, right: 0),
            (width: 393, height: 852, top: 24, bottom: 34, left: 0, right: 0),
            (width: 800, height: 600, top: 0, bottom: 0, left: 0, right: 0),
            (width: 320, height: 200, top: 0, bottom: 0, left: 0, right: 0),
          ];
      for (final c in cases) {
        final layout = DateTimeWheelLayout.compute(
          screenWidth: c.width,
          screenHeight: c.height,
          topInset: c.top,
          bottomInset: c.bottom,
          leftInset: c.left,
          rightInset: c.right,
        );
        final reason = '${c.width}×${c.height}';
        expect(
          layout.viewportHeight,
          layout.rows * layout.itemExtent,
          reason: reason,
        );
        expect(
          layout.contentHeight,
          lessThanOrEqualTo(layout.maxSheetHeight),
          reason: reason,
        );
      }
    });
  });
}
