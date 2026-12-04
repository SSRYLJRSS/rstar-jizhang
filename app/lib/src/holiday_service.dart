// 法定节假日/调休（v6）：优先读本地缓存，缺失时请求 timor.tech 年度接口。
//
// 接口免费、无需 key；必须带浏览器 User-Agent 才返回 JSON。请求失败/断网时
// 返回空表，日历只显示公历+农历，不把周一至周五冒充法定工作日。
library;

import 'dart:convert';
import 'dart:io';

import 'rust/api.dart';

/// 年度节假日覆盖：key 为 `MM-DD`，value `true` = 放假、`false` = 调休补班。
typedef HolidayOverrides = Map<String, bool>;

/// 年度节假日覆盖结果。
///
/// `available=false` 表示既无本地缓存也未成功请求（断网/接口异常）；调用方
/// 必须据此拒绝「法定工作日」的保存/执行，不能退化成周一到周五。
class HolidayYearData {
  /// 创建结果。
  const HolidayYearData({required this.overrides, required this.available});

  /// 覆盖表（`MM-DD` → true 放假 / false 调休补班）。
  final HolidayOverrides overrides;

  /// 是否拿到可用数据（缓存或网络）。
  final bool available;
}

/// 节假日服务。
abstract final class HolidayService {
  /// 读取某年覆盖表（缓存优先；失败返回空表）。
  static Future<HolidayOverrides> loadYear(int year) async =>
      (await loadYearData(year)).overrides;

  /// 只读本地缓存（启动/回前台补跑用）：不触发网络，缺失时 `available=false`。
  ///
  /// 首页补跑不能因为拉取节假日数据阻塞启动；缺数据时跳过法定工作日周期，
  /// 等用户进入周期页（会联网补齐缓存）后的下一次补跑再追赶。
  static Future<HolidayYearData> loadYearDataCached(int year) async {
    try {
      final cached = await getConfig(key: 'holiday_$year');
      if (cached.isNotEmpty) {
        final parsed = _parse(cached);
        if (parsed != null) {
          return HolidayYearData(overrides: parsed, available: true);
        }
      }
    } catch (_) {}
    return const HolidayYearData(overrides: <String, bool>{}, available: false);
  }

  /// 读取某年覆盖表并返回可用性。
  static Future<HolidayYearData> loadYearData(int year) async {
    final key = 'holiday_$year';
    String? cached;
    try {
      cached = await getConfig(key: key);
    } catch (_) {}
    if (cached != null && cached.isNotEmpty) {
      final parsed = _parse(cached);
      if (parsed != null) {
        return HolidayYearData(overrides: parsed, available: true);
      }
    }
    try {
      final raw = await _fetch(year);
      if (raw != null) {
        final parsed = _parse(raw);
        if (parsed != null) {
          try {
            await setConfig(key: key, value: raw);
          } catch (_) {}
          return HolidayYearData(overrides: parsed, available: true);
        }
      }
    } catch (_) {
      // 断网/接口异常：静默降级为不可用
    }
    return const HolidayYearData(overrides: <String, bool>{}, available: false);
  }

  static Future<String?> _fetch(int year) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse('https://timor.tech/api/holiday/year/$year');
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode != 200) return null;
      return await response.transform(utf8.decoder).join();
    } finally {
      client.close(force: true);
    }
  }

  static HolidayOverrides? _parse(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return null;
      final holiday = json['holiday'];
      if (holiday is! Map) return null;
      final out = <String, bool>{};
      holiday.forEach((key, value) {
        if (value is Map && value['holiday'] is bool) {
          out['$key'] = value['holiday'] as bool;
        }
      });
      return out;
    } catch (_) {
      return null;
    }
  }
}
