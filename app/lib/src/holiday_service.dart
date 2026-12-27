// 法定节假日/调休（v6 / A16）：默认关闭联网，仅读本地缓存；
// 用户在设置页显式同意开启后，缺失时才请求 timor.tech 年度接口。
//
// 接口免费、无需 key；使用诚实 User-Agent `Rstar/<version> (Android)`。
// 关闭联网、断网或接口异常（含 403）时返回不可用（无静态内置表），
// 绝不把周一至周五冒充法定工作日，也绝不主动切到未批准的第三方源。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'network_gate.dart';
import 'platform/channel.dart';
import 'rust/api.dart';

/// 节假日联网开关配置键（`'1'` = 已同意开启；其余/缺失 = 默认关闭）。
const String kHolidayOnlineEnabledKey = 'holiday_online_enabled';

/// 后台周期补跑因缺节假日缓存跳过的年份提示键（逗号分隔年份，如 `'2025,2026'`）。
const String kCycleHolidaySkippedHintKey = 'cycle_holiday_skipped_hint';

/// 节假日请求超时（覆盖 getUrl + close + 读取响应体全流程）。
const Duration kHolidayFetchTimeout = Duration(seconds: 8);

/// 诚实 UA 兜底值（无法读取原生版本时使用，绝不伪造浏览器 UA）。
const String kFallbackHolidayUserAgent = 'Rstar/1.91.0 (Android)';

/// 年度节假日覆盖：key 统一为 `YYYY-MM-DD`，value `true` = 放假、`false` = 调休补班。
typedef HolidayOverrides = Map<String, bool>;

/// 配置读取函数（测试可注入内存存储）。
typedef HolidayConfigReader = Future<String> Function(String key);

/// 配置写入函数（测试可注入内存存储）。
typedef HolidayConfigWriter = Future<void> Function(String key, String value);

/// 原始年度节假日 JSON 拉取函数（测试可注入桩，断言零联网）。
typedef HolidayRawFetcher = Future<String?> Function(int year);

/// 把本地日期格式化为统一的 `YYYY-MM-DD` 节假日键。
String formatHolidayDateKey(DateTime day) =>
    '${day.year.toString().padLeft(4, '0')}-'
    '${day.month.toString().padLeft(2, '0')}-'
    '${day.day.toString().padLeft(2, '0')}';

/// 查询节假日联网开关是否已显式开启（默认关闭）。
Future<bool> isHolidayOnlineEnabled({HolidayConfigReader? readConfig}) async {
  try {
    final reader = readConfig ?? ((String key) => getConfig(key: key));
    return await reader(kHolidayOnlineEnabledKey) == '1';
  } catch (_) {
    return false;
  }
}

/// 年度节假日覆盖结果。
///
/// `available=false` 表示既无本地缓存也未成功请求（关闭联网/断网/接口异常）；
/// 调用方必须据此拒绝「法定工作日」的保存/执行，不能退化成周一到周五。
class HolidayYearData {
  /// 创建结果。
  const HolidayYearData({required this.overrides, required this.available});

  /// 覆盖表（`YYYY-MM-DD` → true 放假 / false 调休补班）。
  final HolidayOverrides overrides;

  /// 是否拿到可用数据（缓存或网络）。
  final bool available;
}

/// 节假日服务。
abstract final class HolidayService {
  static String? _cachedUserAgent;
  static final RegExp _isoDateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');
  static final RegExp _mmddRe = RegExp(r'^\d{2}-\d{2}$');

  /// 解析年度节假日 JSON（供单测核对 `YYYY-MM-DD` 键归一化）。
  @visibleForTesting
  static HolidayOverrides? parseYearJson(String raw, int year) =>
      _parse(raw, year);

  /// 生成诚实 User-Agent：`Rstar/<version> (Android)`。
  @visibleForTesting
  static String formatUserAgent(String? versionName) {
    final v = versionName?.trim() ?? '';
    if (v.isEmpty) return kFallbackHolidayUserAgent;
    return 'Rstar/$v (Android)';
  }

  /// 读取某年覆盖表（仅在缓存命中或用户已开启联网时返回数据）。
  static Future<HolidayOverrides> loadYear(
    int year, {
    HolidayConfigReader? readConfig,
    HolidayConfigWriter? writeConfig,
    HolidayRawFetcher? fetchRaw,
  }) async => (await loadYearData(
    year,
    readConfig: readConfig,
    writeConfig: writeConfig,
    fetchRaw: fetchRaw,
  )).overrides;

  /// 只读本地缓存（启动/回前台补跑及日历首屏用）：零网络，缺失时 `available=false`。
  static Future<HolidayYearData> loadYearDataCached(
    int year, {
    HolidayConfigReader? readConfig,
  }) async {
    try {
      final reader = readConfig ?? ((String key) => getConfig(key: key));
      final cached = await reader('holiday_$year');
      if (cached.isNotEmpty) {
        final parsed = _parse(cached, year);
        if (parsed != null) {
          return HolidayYearData(overrides: parsed, available: true);
        }
      }
    } catch (_) {}
    return const HolidayYearData(overrides: <String, bool>{}, available: false);
  }

  /// 读取某年覆盖表并返回可用性。
  ///
  /// 优先读缓存（无论开关开/关均零联网）；缓存缺失时先查联网总开关（关闭直接
  /// 返回不可用且绝不请求/不改写子开关），再检查 `holiday_online_enabled`（默认
  /// 关闭时同样直接返回不可用且绝不发起网络请求）。
  static Future<HolidayYearData> loadYearData(
    int year, {
    HolidayConfigReader? readConfig,
    HolidayConfigWriter? writeConfig,
    HolidayRawFetcher? fetchRaw,
  }) async {
    final key = 'holiday_$year';
    final reader = readConfig ?? ((String k) => getConfig(key: k));
    final writer =
        writeConfig ?? ((String k, String v) => setConfig(key: k, value: v));
    String? cached;
    try {
      cached = await reader(key);
    } catch (_) {}
    if (cached != null && cached.isNotEmpty) {
      final parsed = _parse(cached, year);
      if (parsed != null) {
        return HolidayYearData(overrides: parsed, available: true);
      }
    }
    // 联网总开关关闭/未就绪：在线能力按不可用处理，不请求也不改写子开关。
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return const HolidayYearData(
        overrides: <String, bool>{},
        available: false,
      );
    }
    final online = await isHolidayOnlineEnabled(readConfig: reader);
    if (!online) {
      return const HolidayYearData(
        overrides: <String, bool>{},
        available: false,
      );
    }
    try {
      final raw = await (fetchRaw ?? _fetch)(year);
      if (raw != null) {
        final parsed = _parse(raw, year);
        if (parsed != null) {
          try {
            await writer(key, raw);
          } catch (_) {}
          return HolidayYearData(overrides: parsed, available: true);
        }
      }
    } catch (_) {
      // 断网/超时/接口异常：降级为不可用，不退化为静态表。
    }
    return const HolidayYearData(overrides: <String, bool>{}, available: false);
  }

  static Future<String> _resolveUserAgent() async {
    final cached = _cachedUserAgent;
    if (cached != null) return cached;
    try {
      final version = await PlatformChannel.appVersion();
      final ua = formatUserAgent(version?.versionName);
      _cachedUserAgent = ua;
      return ua;
    } catch (_) {
      return kFallbackHolidayUserAgent;
    }
  }

  /// 全流程总超时（8s 覆盖 getUrl + close + body.join）。
  static Future<String?> _fetch(int year) async {
    await NetworkGate.instance.guard();
    final client = HttpClient();
    client.connectionTimeout = kHolidayFetchTimeout;
    try {
      return await _fetchWithClient(client, year).timeout(kHolidayFetchTimeout);
    } on TimeoutException {
      debugPrint('[holiday] fetch $year timed out');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 测试专用入口：直接验证 [_fetch] 的第二层联网总开关守卫。
  @visibleForTesting
  static Future<String?> fetchForTest(int year) => _fetch(year);

  static Future<String?> _fetchWithClient(HttpClient client, int year) async {
    await NetworkGate.instance.guard();
    final uri = Uri.parse('https://timor.tech/api/holiday/year/$year');
    final ua = await _resolveUserAgent();
    final request = await client.getUrl(uri);
    request.headers.set(HttpHeaders.userAgentHeader, ua);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close();
    if (response.statusCode == HttpStatus.forbidden) {
      // ADR-0047 D8（Q2 条件项）：仅 403 时报告触发换源评审，禁止自行换源。
      debugPrint('[holiday] timor.tech returned HTTP 403 for $year');
      await response.drain<void>();
      return null;
    }
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      return null;
    }
    return response.transform(utf8.decoder).join();
  }

  static HolidayOverrides? _parse(String raw, int year) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return null;
      final holiday = json['holiday'];
      if (holiday is! Map) return null;
      final out = <String, bool>{};
      holiday.forEach((key, value) {
        if (value is Map && value['holiday'] is bool) {
          final normalized = _normalizeDateKey('$key', value, year);
          if (normalized != null) {
            out[normalized] = value['holiday'] as bool;
          }
        }
      });
      return out;
    } catch (_) {
      return null;
    }
  }

  static String? _normalizeDateKey(
    String rawKey,
    Map<dynamic, dynamic> value,
    int year,
  ) {
    final dateField = value['date']?.toString().trim() ?? '';
    if (_isoDateRe.hasMatch(dateField)) return dateField;
    final trimmed = rawKey.trim();
    if (_isoDateRe.hasMatch(trimmed)) return trimmed;
    if (_mmddRe.hasMatch(trimmed)) {
      return '${year.toString().padLeft(4, '0')}-$trimmed';
    }
    return null;
  }
}
