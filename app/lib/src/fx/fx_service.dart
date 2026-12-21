// 汇率服务：设置/同意、来源顺序回退、12h 前台 TTL、目录同步与手动汇率入口。
//
// 换算/舍入/报价落库/白名单全在 Rust；这里只负责 Dart 侧网络编排与兜底：
// - 关闭联网时零 HTTP（报价、目录与手动刷新都不发请求）；
// - 隐私同意由 Rust 强制，本端只先引导调用 `fx_accept_consent`;
// - 自动同步仅前台且超过 TTL 才发请求；手动刷新忽略 TTL 但仍要求已开启；
// - 自托管地址固定追加来源路径并核对 scheme/host，仅 HTTPS、禁重定向。
library;

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import '../network_gate.dart';
import '../rust/api.dart';
import 'ecb_client.dart';
import 'frankfurter_client.dart';
import 'fx_json_scanner.dart';
import 'fx_transport.dart';

// 同意判定/弹窗随服务一并导出（页面只需 import fx_service.dart）。
export 'fx_consent.dart';

/// 隐私同意版本（与 Rust 侧一致）。
const int kFxConsentVersion = 1;

/// 默认缓存 TTL（小时）。
const int kFxDefaultTtlHours = 12;

/// 一次同步的结果状态。
enum FxSyncStatus {
  /// 成功写入并记录成功状态。
  success,

  /// 联网汇率子开关未开启（零请求）。
  skippedDisabled,

  /// 联网总开关已关闭（零请求；不复用子开关关闭文案）。
  masterDisabled,

  /// 尚未超过 TTL（零请求）。
  skippedNotDue,

  /// 应用不在前台（零请求）。
  skippedBackground,

  /// 没有启用且有效的外币（零请求）。
  skippedNoQuotes,

  /// 所有来源都失败。
  failed,
}

/// 同步结果。
class FxSyncOutcome {
  /// 创建结果。
  const FxSyncOutcome({
    required this.status,
    this.source = '',
    this.rateDate = '',
    this.error,
    this.stored = 0,
    this.skipped = 0,
    this.currenciesUpdated = 0,
  });

  /// 状态。
  final FxSyncStatus status;

  /// 成功来源（frankfurter/ecb）。
  final String source;

  /// 本次报价的最新日期。
  final String rateDate;

  /// 失败时的错误对象（供 `fxErrorText` 映射）。
  final Object? error;

  /// 写入历史报价行数。
  final int stored;

  /// 跳过输入条数。
  final int skipped;

  /// 缓存更新币种行数。
  final int currenciesUpdated;
}

/// 过滤并规范化来源顺序（仅 frankfurter/ecb；空则回落默认顺序）。
List<String> normalizeFxSourceOrder(Iterable<String> order) {
  final out = <String>[];
  for (final raw in order) {
    final item = raw.trim().toLowerCase();
    if ((item == 'frankfurter' || item == 'ecb') && !out.contains(item)) {
      out.add(item);
    }
  }
  if (out.isEmpty) out.addAll(kFxDefaultSourceOrder);
  return out;
}

/// 取需要向汇率源请求报价的币种代码：启用、有效小数位、非 CNY。
List<String> fxQuoteCodesForCurrencies(List<CurrencyDto> currencies) {
  final out = <String>[];
  for (final c in currencies) {
    if (c.id.toInt() == 0 || c.isBase) continue;
    final code = c.code.trim().toUpperCase();
    if (code == 'CNY' || !RegExp(r'^[A-Z]{3}$').hasMatch(code)) continue;
    if (!c.enabled || c.decimalsUnknown) continue;
    if (c.decimals.toInt() != 0 && c.decimals.toInt() != 2) continue;
    if (!out.contains(code)) out.add(code);
  }
  return out;
}

/// 本次是否到达自动同步时机（已开启且从未成功或超过 TTL）。
bool isFxSyncDue({required FxSettingsDto settings, required int nowMs}) {
  if (!settings.enabled) return false;
  final last = settings.lastSyncMs.toInt();
  if (last <= 0) return true;
  final ttlHoursRaw = settings.ttlHours.toInt();
  final ttlHours = ttlHoursRaw <= 0 ? kFxDefaultTtlHours : ttlHoursRaw;
  final delta = nowMs - last;
  // 时钟回拨视为已过期，立即重查。
  if (delta < 0) return true;
  return delta > ttlHours * 3600 * 1000;
}

/// 汇率日期是否按「已过期」展示：按工作日小时累计超过 48 小时或日期非法。
///
/// 只累计周一至周五的小时并跳过周六/周日，避免周五发布的汇率在周一被误标；
/// 48 小时边界本身不算过期，严格超过才返回 true。
bool isFxRateStale(String rateDate, {DateTime? now}) {
  final start = parseIsoDateOnly(rateDate);
  if (start == null) return true;
  final end = now ?? DateTime.now();
  if (!end.isAfter(start)) return false;
  const limitMicros = 48 * 3600 * 1000 * 1000;
  var totalMicros = 0;
  var cursor = start;
  while (cursor.isBefore(end)) {
    final nextDay = DateTime(cursor.year, cursor.month, cursor.day + 1);
    final segmentEnd = nextDay.isBefore(end) ? nextDay : end;
    if (cursor.weekday <= DateTime.friday) {
      totalMicros += segmentEnd.difference(cursor).inMicroseconds;
      if (totalMicros > limitMicros) return true;
    }
    cursor = nextDay;
  }
  return totalMicros > limitMicros;
}

bool _defaultIsForeground() {
  try {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  } catch (_) {
    return true;
  }
}

/// 汇率服务（可注入假传输/时钟/前台判断，测试不联网）。
class FxService {
  /// 创建服务；[frankfurter]/[ecb] 未传时用 [transport] 构造。
  FxService({
    FxTransport? transport,
    FrankfurterClient? frankfurter,
    EcbClient? ecb,
    DateTime Function()? now,
    bool Function()? isForeground,
  }) : _now = now ?? DateTime.now,
       _isForeground = isForeground ?? _defaultIsForeground,
       _frankfurter =
           frankfurter ??
           FrankfurterClient(
             transport: transport ?? const HttpFxTransport(),
             now: now,
           ),
       _ecb = ecb ?? EcbClient(transport: transport ?? const HttpFxTransport());

  final DateTime Function() _now;
  final bool Function() _isForeground;
  final FrankfurterClient _frankfurter;
  final EcbClient _ecb;

  /// 当前时钟（测试注入后 UI 的过期判断与同步使用同一时间源）。
  DateTime now() => _now();

  int _nowMs() => _now().millisecondsSinceEpoch;

  /// 读取汇率设置。
  Future<FxSettingsDto> loadSettings() => fxGetSettings();

  /// 接受隐私同意（版本 1）；错误以 `FX_ERR:<code>:` 抛出。
  Future<FxSettingsDto> acceptConsent() =>
      fxAcceptConsent(version: kFxConsentVersion);

  /// 写入设置：先按 Dart 侧规则校验自托管地址，再交 Rust 强制同意与落盘。
  Future<FxSettingsDto> updateSettings({
    required bool enabled,
    required String selfHostUrl,
    required List<String> sourceOrder,
  }) async {
    final normalizedUrl = validateFxSelfHostUrl(selfHostUrl);
    return fxSetSettings(
      input: FxSettingsInput(
        enabled: enabled,
        selfHostUrl: normalizedUrl,
        sourceOrder: normalizeFxSourceOrder(sourceOrder),
      ),
    );
  }

  /// 设置手动汇率（十进制原文交 Rust 解析）。
  Future<void> setManualRate({
    required int currencyId,
    required String rateDecimal,
  }) => fxSetManualRate(currencyId: currencyId, rateDecimal: rateDecimal);

  /// 清除手动汇率（Rust 从最新在线报价恢复缓存）。
  Future<void> clearManualRate(int currencyId) =>
      fxClearManualRate(currencyId: currencyId);

  /// 自动同步：关闭/非前台/未到 TTL 时零请求。
  Future<FxSyncOutcome> autoSync({
    required FxSettingsDto settings,
    required List<CurrencyDto> currencies,
  }) async {
    if (!await _masterEnabled()) return _masterDisabledOutcome;
    if (!settings.enabled) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedDisabled);
    }
    if (!_isForeground()) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedBackground);
    }
    if (!isFxSyncDue(settings: settings, nowMs: _nowMs())) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedNotDue);
    }
    return _sync(settings: settings, currencies: currencies);
  }

  /// 手动刷新：已开启时忽略 TTL；总开关或汇率子开关关闭时零请求。
  Future<FxSyncOutcome> syncNow({
    required FxSettingsDto settings,
    required List<CurrencyDto> currencies,
  }) async {
    if (!await _masterEnabled()) return _masterDisabledOutcome;
    if (!settings.enabled) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedDisabled);
    }
    return _sync(settings: settings, currencies: currencies);
  }

  static const FxSyncOutcome _masterDisabledOutcome = FxSyncOutcome(
    status: FxSyncStatus.masterDisabled,
    error: FxException('master_disabled'),
  );

  Future<bool> _masterEnabled() async {
    try {
      await NetworkGate.instance.guard();
      return true;
    } on NetworkDisabledException {
      return false;
    }
  }

  Future<FxSyncOutcome> _sync({
    required FxSettingsDto settings,
    required List<CurrencyDto> currencies,
  }) async {
    if (!await _masterEnabled()) return _masterDisabledOutcome;
    if (!settings.enabled) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedDisabled);
    }
    final codes = fxQuoteCodesForCurrencies(currencies);
    if (codes.isEmpty) {
      return const FxSyncOutcome(status: FxSyncStatus.skippedNoQuotes);
    }
    final order = normalizeFxSourceOrder(settings.sourceOrder);
    final nowMs = _nowMs();
    final errors = <String>[];
    for (final source in order) {
      if (!await _masterEnabled()) return _masterDisabledOutcome;
      try {
        final FxSourceQuotes fetched;
        if (source == 'frankfurter') {
          fetched = await _frankfurter.fetchQuotes(
            quoteCodes: codes,
            selfHostUrl: settings.selfHostUrl,
          );
        } else {
          fetched = await _ecb.fetchQuotes(selfHostUrl: settings.selfHostUrl);
        }
        // 请求在途翻转：响应到达后也不再采用、不落库、不写同步记录。
        if (!await _masterEnabled()) return _masterDisabledOutcome;
        if (fetched.quotes.isEmpty) {
          throw const FxException('rate_invalid', 'empty quote list');
        }
        final stored = await fxStoreQuotes(
          input: FxStoreQuotesInput(
            baseCode: fetched.baseCode,
            source: fetched.source,
            quotes: fetched.quotes,
            fetchedMs: nowMs,
          ),
        );
        if (!await _masterEnabled()) return _masterDisabledOutcome;
        if (stored.stored.toInt() == 0) {
          throw const FxException('rate_invalid', 'no quotes stored');
        }
        final rateDate = fetched.quotes
            .map((q) => q.rateDate)
            .where((d) => d.isNotEmpty)
            .fold<String>('', (a, b) => a.compareTo(b) >= 0 ? a : b);
        await fxRecordSyncResult(
          ok: true,
          source: source,
          error: '',
          atMs: nowMs,
          rateDate: rateDate,
        );
        return FxSyncOutcome(
          status: FxSyncStatus.success,
          source: source,
          rateDate: rateDate,
          stored: stored.stored.toInt(),
          skipped: stored.skipped.toInt(),
          currenciesUpdated: stored.currenciesUpdated.toInt(),
        );
      } on NetworkDisabledException {
        // 传输层 guard 发现总开关关闭：按总开关状态返回，不记失败、不写记录。
        return _masterDisabledOutcome;
      } catch (e) {
        errors.add(_diagnostic(e));
      }
    }
    if (!await _masterEnabled()) return _masterDisabledOutcome;
    final lastError = errors.isNotEmpty
        ? errors.last
        : '${kFxErrorPrefix}fx_network: no fx source available';
    try {
      await fxRecordSyncResult(
        ok: false,
        source: order.isNotEmpty ? order.last : '',
        error: lastError,
        atMs: nowMs,
        rateDate: '',
      );
    } catch (_) {
      // 同步失败记录本身失败不覆盖原始错误。
    }
    return FxSyncOutcome(status: FxSyncStatus.failed, error: lastError);
  }

  /// 同步外部币种目录：汇率子开关关闭时返回 null 且零请求；总开关关闭时抛
  /// `master_disabled`（与子开关关闭区分）；成功交 Rust 合并。
  Future<FxCatalogMergeDto?> syncCatalog({
    required FxSettingsDto settings,
  }) async {
    if (!settings.enabled) return null;
    await _requireMasterEnabled();
    final today = formatIsoDate(_now());
    try {
      final entries = await _frankfurter.fetchCatalog(
        selfHostUrl: settings.selfHostUrl,
        todayIso: today,
      );
      await _requireMasterEnabled();
      return await fxMergeCatalog(input: FxCatalogMergeInput(entries: entries));
    } on NetworkDisabledException {
      throw const FxException('master_disabled');
    }
  }

  Future<void> _requireMasterEnabled() async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      throw const FxException('master_disabled');
    }
  }

  String _diagnostic(Object e) {
    if (e is FxException) return e.toString();
    if (e is BridgeError) return e.message;
    return e.toString();
  }
}
