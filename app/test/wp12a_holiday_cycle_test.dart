// WP-12a 单元回归：
// - A16 节假日隐私默认关闭、零联网、诚实 UA、YYYY-MM-DD 键归一化；
// - cycle_runner 三路径（关+有缓存 / 关+无缓存 / 开+无缓存）与恢复后自动清提示；
// - CT-06 跨年 [startYear..=now.year] 与 isError 过滤；
// - A10 预对齐与存量脏周期保历史对齐计划（纯计算，不动 addCount 与历史）；
// - ReminderPlanner.sync rethrowErrors true/false 与异常记录。

import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cycle_runner.dart';
import 'package:rstar_flutter/src/cycles.dart';
import 'package:rstar_flutter/src/holiday_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/reminder_planner.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

const AppInfo _testInfo = AppInfo(
  bookId: 1,
  bookName: 'synth',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

CycleRowDto _row({
  required int id,
  required int nextCreateMs,
  int period = kCyclePeriodDay,
  int workday = kCycleWorkdayLegal,
  int addCount = 5,
  bool isPause = false,
  bool isError = false,
  bool imported = false,
  int startMs = 0,
}) => CycleRowDto(
  id: id,
  name: 'Cycle $id',
  detailType: 0,
  amountCents: 1000,
  period: period,
  workday: workday,
  cycleType: 0,
  sort: 0,
  isError: isError,
  errorMsg: isError ? 'err' : '',
  planId: 0,
  planSeq: 0,
  planKind: 0,
  familyTargetCents: 0,
  familyFromAccountId: 0,
  num: 1,
  nextCreateMs: nextCreateMs,
  startMs: startMs == 0 ? nextCreateMs : startMs,
  endMs: 0,
  isPause: isPause,
  imported: imported,
  accountId: 1,
  groupId: 1,
  categoryId: 1,
  remark: '',
  endMode: 0,
  addCount: addCount,
  executeCount: 0,
);

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('HolidayService · A16 隐私与归一化', () {
    test('诚实 User-Agent 不含伪造浏览器标识', () {
      final ua = HolidayService.formatUserAgent('1.91.0');
      expect(ua, 'Rstar/1.91.0 (Android)');
      expect(ua, isNot(contains('Chrome')));
      expect(ua, isNot(contains('Mozilla')));
      expect(HolidayService.formatUserAgent(''), kFallbackHolidayUserAgent);
    });

    test('关闭联网且无缓存时不发任何网络请求', () async {
      final configs = <String, String>{};
      var fetchCalls = 0;
      final res = await HolidayService.loadYearData(
        2026,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        fetchRaw: (y) async {
          fetchCalls++;
          return '{"holiday":{"01-01":{"holiday":true}}}';
        },
      );
      expect(res.available, isFalse);
      expect(res.overrides, isEmpty);
      expect(fetchCalls, 0);
    });

    test('关闭联网但有本地缓存时直接读取且零联网', () async {
      final configs = <String, String>{
        'holiday_online_enabled': '0',
        'holiday_2026':
            '{"holiday":{"01-01":{"holiday":true,"date":"2026-01-01"},'
            '"01-04":{"holiday":false}}}',
      };
      var fetchCalls = 0;
      final res = await HolidayService.loadYearData(
        2026,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        fetchRaw: (y) async {
          fetchCalls++;
          return null;
        },
      );
      expect(res.available, isTrue);
      expect(res.overrides, <String, bool>{
        '2026-01-01': true,
        '2026-01-04': false,
      });
      expect(fetchCalls, 0);
    });

    test('开启联网且无缓存时拉取并按 YYYY-MM-DD 落缓存；失败降级不可用', () async {
      final configs = <String, String>{'holiday_online_enabled': '1'};
      final ok = await HolidayService.loadYearData(
        2026,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        fetchRaw: (y) async => '{"holiday":{"05-01":{"holiday":true}}}',
      );
      expect(ok.available, isTrue);
      expect(ok.overrides, <String, bool>{'2026-05-01': true});
      expect(configs['holiday_2026'], isNotEmpty);

      final fail = await HolidayService.loadYearData(
        2027,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        fetchRaw: (y) async => null, // 模拟 403/断网/超时
      );
      expect(fail.available, isFalse);
      expect(fail.overrides, isEmpty);
    });

    test('联网总开关关闭：子开关开启且无缓存也零请求、不写配置', () async {
      NetworkGate.instance.overrideForTest(enabled: false);
      final configs = <String, String>{kHolidayOnlineEnabledKey: '1'};
      final writes = <String>[];
      var fetchCalls = 0;
      final res = await HolidayService.loadYearData(
        2026,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async {
          writes.add('$k=$v');
          configs[k] = v;
        },
        fetchRaw: (y) async {
          fetchCalls++;
          return '{"holiday":{"05-01":{"holiday":true}}}';
        },
      );
      expect(res.available, isFalse);
      expect(res.overrides, isEmpty);
      expect(fetchCalls, 0);
      expect(writes, isEmpty);
      expect(configs[kHolidayOnlineEnabledKey], '1');
      expect(configs.containsKey('holiday_2026'), isFalse);
    });

    test('联网总开关关闭但本地有缓存仍可读，零请求且不改配置', () async {
      NetworkGate.instance.overrideForTest(enabled: false);
      final configs = <String, String>{
        kHolidayOnlineEnabledKey: '0',
        'holiday_2026':
            '{"holiday":{"01-01":{"holiday":true,"date":"2026-01-01"}}}',
      };
      var fetchCalls = 0;
      final writes = <String>[];
      final res = await HolidayService.loadYearData(
        2026,
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => writes.add('$k=$v'),
        fetchRaw: (y) async {
          fetchCalls++;
          return null;
        },
      );
      expect(res.available, isTrue);
      expect(res.overrides, <String, bool>{'2026-01-01': true});
      expect(fetchCalls, 0);
      expect(writes, isEmpty);
    });

    test('HolidayService._fetch 第二层守卫：总开关关闭时不创建 HttpClient', () async {
      NetworkGate.instance.overrideForTest(enabled: false);
      var clients = 0;
      await expectLater(
        HttpOverrides.runZoned(
          () => HolidayService.fetchForTest(2026),
          createHttpClient: (SecurityContext? _) {
            clients++;
            throw StateError('关闭时不应创建 HttpClient');
          },
        ),
        throwsA(isA<NetworkDisabledException>()),
      );
      expect(clients, 0);
    });
  });

  group('cycle_runner · 三路径与提示清除', () {
    test('路径①：开关关 + 缓存可用 → 零网络、正常执行推进并清旧提示', () async {
      final configs = <String, String>{
        kHolidayOnlineEnabledKey: '0',
        kCycleHolidaySkippedHintKey: '2026',
      };
      final executed = <CycleScheduleDto>[];
      final start = DateTime(2026, 1, 2, 8);
      final now = DateTime(2026, 1, 2, 20);
      final generated = await runDueCyclesForCurrentBook(
        now: now,
        loadInfo: () async => _testInfo,
        fetchCycles: (_) async => CyclesPageDto(
          rows: <CycleRowDto>[
            _row(id: 1, nextCreateMs: start.millisecondsSinceEpoch),
          ],
          accounts: const <AccountDto>[],
        ),
        loadHolidayCached: (y) async => const HolidayYearData(
          overrides: <String, bool>{'2026-01-01': true},
          available: true,
        ),
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        executeSchedule: (items, nowMs) async {
          executed.addAll(items);
          return CycleRunReportDto(
            generated: items.first.occurrenceMs.length,
            skippedImport: 0,
            skippedWorkday: 0,
          );
        },
      );
      expect(generated, 1);
      expect(executed, hasLength(1));
      expect(executed.first.cycleId, 1);
      expect(configs[kCycleHolidaySkippedHintKey], '');
    });

    test('路径②：开关关 + 缓存不可用 → 跳过、不推进、写 cycle_holiday_skipped_hint', () async {
      final configs = <String, String>{kHolidayOnlineEnabledKey: '0'};
      var executeCalls = 0;
      final start = DateTime(2025, 12, 30, 8);
      final now = DateTime(2026, 1, 5, 10);
      final generated = await runDueCyclesForCurrentBook(
        now: now,
        loadInfo: () async => _testInfo,
        fetchCycles: (_) async => CyclesPageDto(
          rows: <CycleRowDto>[
            _row(id: 2, nextCreateMs: start.millisecondsSinceEpoch),
          ],
          accounts: const <AccountDto>[],
        ),
        loadHolidayCached: (y) async => const HolidayYearData(
          overrides: <String, bool>{},
          available: false,
        ),
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        executeSchedule: (items, nowMs) async {
          executeCalls++;
          return const CycleRunReportDto(
            generated: 0,
            skippedImport: 0,
            skippedWorkday: 0,
          );
        },
      );
      expect(generated, 0);
      expect(executeCalls, 0);
      expect(configs[kCycleHolidaySkippedHintKey], '2025,2026');
    });

    test('路径③：开关开 + 缓存不可用 → 后台仍只读缓存、跳过不推进写提示；恢复后补跑清提示', () async {
      final configs = <String, String>{kHolidayOnlineEnabledKey: '1'};
      final start = DateTime(2026, 1, 2, 8);
      final now = DateTime(2026, 1, 2, 20);
      var executeCalls = 0;
      var cacheReady = false;

      Future<int> run() => runDueCyclesForCurrentBook(
        now: now,
        loadInfo: () async => _testInfo,
        fetchCycles: (_) async => CyclesPageDto(
          rows: <CycleRowDto>[
            _row(id: 3, nextCreateMs: start.millisecondsSinceEpoch),
          ],
          accounts: const <AccountDto>[],
        ),
        loadHolidayCached: (y) async => HolidayYearData(
          overrides: cacheReady
              ? const <String, bool>{'2026-01-01': true}
              : const <String, bool>{},
          available: cacheReady,
        ),
        readConfig: (k) async => configs[k] ?? '',
        writeConfig: (k, v) async => configs[k] = v,
        executeSchedule: (items, nowMs) async {
          executeCalls++;
          return const CycleRunReportDto(
            generated: 1,
            skippedImport: 0,
            skippedWorkday: 0,
          );
        },
      );

      expect(await run(), 0);
      expect(executeCalls, 0);
      expect(configs[kCycleHolidaySkippedHintKey], '2026');

      cacheReady = true;
      expect(await run(), 1);
      expect(executeCalls, 1);
      expect(configs[kCycleHolidaySkippedHintKey], '');
    });
  });

  group('CT-06 & A10 · 跨年、isError 过滤与保历史对齐计划', () {
    test('planDueCycleRow 与年份收集过滤 isError 行', () {
      final row = _row(
        id: 10,
        nextCreateMs: DateTime(2025, 12, 31, 8).millisecondsSinceEpoch,
        isError: true,
      );
      final now = DateTime(2026, 1, 5);
      expect(planDueCycleRow(row, now: now, holidaysAvailable: true), isNull);
      expect(
        requiredHolidayYearsForDueCycles(<CycleRowDto>[row], now),
        isEmpty,
      );
      expect(
        missingHolidayYearsForRow(
          row,
          now: now,
          holidayByYear: const <int, HolidayYearData>{},
        ),
        isEmpty,
      );
    });

    test('跨年法定工作日用 YYYY-MM-DD 键互不冲突', () {
      // 2025-12-31 放假、2026-01-01 不放假、2026-01-02 放假：若用 MM-DD 会撞键。
      final start = DateTime(2025, 12, 31, 8);
      final now = DateTime(2026, 1, 2, 20);
      final occ = planCycleOccurrences(
        nextMs: start.millisecondsSinceEpoch,
        startMs: start.millisecondsSinceEpoch,
        endMs: 0,
        endMode: 0,
        addCount: 0,
        executeCount: 0,
        period: kCyclePeriodDay,
        num: 1,
        now: now,
        workday: kCycleWorkdayLegal,
        holidays: const <String, bool>{
          '2025-12-31': true,
          '2026-01-01': false,
          '2026-01-02': true,
        },
      );
      expect(occ.map(DateTime.fromMillisecondsSinceEpoch).toList(), <DateTime>[
        DateTime(2026, 1, 1, 8),
      ]);
    });

    test('A10 保存预对齐与存量脏周期对齐计划保持 addCount 不变', () {
      // 2025-12-31（周三）设放假，2026-01-01（周四）设放假 → 顺延至 2026-01-02（周五）。
      final aligned = alignFirstRunForSave(
        DateTime(2025, 12, 31),
        period: kCyclePeriodDay,
        workday: kCycleWorkdayLegal,
        holidays: const <String, bool>{'2025-12-31': true, '2026-01-01': true},
      );
      expect(aligned, DateTime(2026, 1, 2));

      final dirty = _row(
        id: 7,
        nextCreateMs: DateTime(2025, 12, 31, 9).millisecondsSinceEpoch,
        addCount: 12,
      );
      final plans = planDirtyCycleAlignments(
        <CycleRowDto>[dirty],
        holidayByYear: const <int, HolidayYearData>{
          2025: HolidayYearData(
            overrides: <String, bool>{'2025-12-31': true},
            available: true,
          ),
          2026: HolidayYearData(
            overrides: <String, bool>{'2026-01-01': true},
            available: true,
          ),
        },
      );
      expect(plans, hasLength(1));
      expect(plans.first.cycleId, 7);
      expect(plans.first.preservedAddCount, 12);
      expect(
        DateTime.fromMillisecondsSinceEpoch(plans.first.alignedNextCreateMs),
        DateTime(2026, 1, 2, 9),
      );
    });

    test('A10 预对齐跨年：12/31 放假 → 次年 1/1 工作日', () {
      final aligned = alignFirstRunForSave(
        DateTime(2026, 12, 31),
        period: kCyclePeriodDay,
        workday: kCycleWorkdayLegal,
        holidays: const <String, bool>{'2026-12-31': true},
      );
      expect(aligned, DateTime(2027, 1, 1));
    });

    test(
      'holidayYearsForAlignment 与非错误跨年 requiredHolidayYearsForDueCycles',
      () {
        expect(holidayYearsForAlignment(DateTime(2026, 12, 31)), <int>{
          2026,
          2027,
        });
        final crossYear = _row(
          id: 11,
          nextCreateMs: DateTime(2024, 12, 20, 8).millisecondsSinceEpoch,
        );
        expect(
          requiredHolidayYearsForDueCycles(<CycleRowDto>[
            crossYear,
          ], DateTime(2026, 1, 5)),
          <int>{2024, 2025, 2026},
        );
      },
    );

    test('planDirtyCycleAlign / planDirtyCycleAlignments 全分支覆盖', () {
      // 空列表。
      expect(
        planDirtyCycleAlignments(
          const <CycleRowDto>[],
          holidayByYear: const <int, HolidayYearData>{},
        ),
        isEmpty,
      );

      // 无脏数据（落在工作日 2026-01-05 周一）。
      final clean = _row(
        id: 20,
        nextCreateMs: DateTime(2026, 1, 5, 8).millisecondsSinceEpoch,
      );
      expect(
        planDirtyCycleAlign(
          clean,
          holidays: const <String, bool>{'2026-01-01': true},
        ),
        isNull,
      );

      // isError / imported / isPause / period != day / workday == none。
      final holidayMs = DateTime(2026, 1, 1, 8).millisecondsSinceEpoch;
      expect(
        planDirtyCycleAlign(
          _row(id: 21, nextCreateMs: holidayMs, isError: true),
        ),
        isNull,
      );
      expect(
        planDirtyCycleAlign(
          _row(id: 22, nextCreateMs: holidayMs, imported: true),
        ),
        isNull,
      );
      expect(
        planDirtyCycleAlign(
          _row(id: 23, nextCreateMs: holidayMs, isPause: true),
        ),
        isNull,
      );
      expect(
        planDirtyCycleAlign(
          _row(id: 24, nextCreateMs: holidayMs, period: kCyclePeriodMonth),
        ),
        isNull,
      );
      expect(
        planDirtyCycleAlign(
          _row(id: 25, nextCreateMs: holidayMs, workday: kCycleWorkdayNone),
        ),
        isNull,
      );

      // 缺缓存（holidaysAvailable=false 或次年不可用）。
      expect(
        planDirtyCycleAlign(
          _row(id: 26, nextCreateMs: holidayMs),
          holidaysAvailable: false,
        ),
        isNull,
      );
      expect(
        planDirtyCycleAlignments(
          <CycleRowDto>[_row(id: 27, nextCreateMs: holidayMs)],
          holidayByYear: const <int, HolidayYearData>{
            2026: HolidayYearData(
              overrides: <String, bool>{'2026-01-01': true},
              available: true,
            ),
            // 2027 缺失
          },
        ),
        isEmpty,
      );
    });
  });

  group('ReminderPlanner.sync · 异常策略', () {
    test('默认参数（不传 rethrowErrors）记录日志且不抛异常（兼容 app_shell）', () async {
      final logs = <String?>[];
      final oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add(message);
      addTearDown(() => debugPrint = oldPrint);

      await ReminderPlanner.sync(
        const RstarStringsZh(),
        loadInfo: () async => throw StateError('default-boom'),
      );
      expect(logs.any((m) => m != null && m.contains('default-boom')), isTrue);
    });

    test('rethrowErrors=false 记录日志且不抛异常（兼容 app_shell）', () async {
      final logs = <String?>[];
      final oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add(message);
      addTearDown(() => debugPrint = oldPrint);

      await ReminderPlanner.sync(
        const RstarStringsZh(),
        rethrowErrors: false,
        loadInfo: () async => throw StateError('boom'),
      );
      expect(logs.any((m) => m != null && m.contains('boom')), isTrue);
    });

    test('rethrowErrors=true 记录日志并向上抛出异常', () async {
      final logs = <String?>[];
      final oldPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add(message);
      addTearDown(() => debugPrint = oldPrint);

      await expectLater(
        ReminderPlanner.sync(
          const RstarStringsZh(),
          rethrowErrors: true,
          loadInfo: () async => throw StateError('sync-fail'),
        ),
        throwsStateError,
      );
      expect(logs.any((m) => m != null && m.contains('sync-fail')), isTrue);
    });
  });
}
