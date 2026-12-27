// 随包官方 v2 种子（ADR-0102 / V2-6S）。
//
// 种子是 `rules-feed/v2/official.json` 与 `official.sha256` 的逐字节副本，随 APK
// 以 Flutter asset 打包；安装完全在本地完成，不检查 NetworkGate、不要求同意。
// 本文件只做资产加载、严格 SHA/封套/交付常量校验与官方 wrapper 文件键推导，
// 不触碰订阅存储；落盘与回滚由 RulesFeedScheduler 负责。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

import '../../cloud/alipan.dart' show AlipanClient;
import 'auto_feed_defaults.dart';
import 'auto_subscription_parser.dart';

/// 种子 JSON 资产路径（与 `app/pubspec.yaml` 声明一致）。
const String kOfficialSeedJsonAsset = 'assets/official-v2/official.json';

/// 种子 SHA-256 清单资产路径（与 `app/pubspec.yaml` 声明一致）。
const String kOfficialSeedSha256Asset = 'assets/official-v2/official.sha256';

/// 种子包期望 schema。
const int kOfficialSeedSchema = 2;

/// 种子包期望 minEngine。
const int kOfficialSeedMinEngine = 2;

/// 种子包期望版本（升级 feed 时同步门禁与测试常量）。
const int kOfficialSeedVersion = 3;

/// 种子包期望 App 数。
const int kOfficialSeedApps = 10;

/// 种子包期望场景数。
const int kOfficialSeedScenes = 29;

/// 种子包期望规则数。
const int kOfficialSeedRules = 38;

/// 种子包期望 checkUpdateUrl。
const String kOfficialSeedCheckUpdateUrl = 'official.check.json';

/// 种子资产大小硬上限（1 MiB）。
const int kOfficialSeedMaxBytes = 1024 * 1024;

/// 种子 JSON 资产期望字节数（与 `rules-feed/v2/official.json` 对齐）。
const int kOfficialSeedJsonByteLength = 304862;

/// 种子 `.sha256` 资产期望字节数（LF 文件：64 hex + 两空格 + 文件名 + 换行）。
const int kOfficialSeedSha256ByteLength = 80;

/// `.sha256` 清单中的文件名。
const String kOfficialSeedShaFileName = 'official.json';

/// 官方订阅 wrapper 文件键：`sha256('rstar.official')`。
final String officialFileKey = _sha256Hex(utf8.encode(kOfficialPackId));

/// 种子引导结果类别。
enum OfficialSeedBootstrapOutcome {
  /// 本次成功安装种子。
  installed,

  /// 已存在合法官方订阅：仅 adopt 并补 marker。
  alreadyOfficial,

  /// 合法官方订阅但来源非法（P1 冲突）：不覆盖、不置 marker。
  conflict,

  /// 一次性标记已置：未做任何 list/写/网络。
  alreadyDone,

  /// 种子资产缺失/损坏/SHA/封套/交付常量校验失败。
  corrupt,

  /// 列表/读取/导入/重载/保存/回滚链路失败。
  storageError,

  /// 其它操作占用调度器，未写入任何状态（可重试）。
  busy,
}

/// 种子引导结果。
class OfficialSeedBootstrapResult {
  /// 创建结果。
  const OfficialSeedBootstrapResult(
    this.outcome, {
    this.errorCode = '',
    this.version,
  });

  /// 结果类别。
  final OfficialSeedBootstrapOutcome outcome;

  /// 稳定错误码（成功为空串）。
  final String errorCode;

  /// 安装/采纳的版本（未知为 null）。
  final int? version;

  /// 是否属于无害成功（已装/已 adopt/已一次性完成）。
  bool get isSuccess =>
      outcome == OfficialSeedBootstrapOutcome.installed ||
      outcome == OfficialSeedBootstrapOutcome.alreadyOfficial ||
      outcome == OfficialSeedBootstrapOutcome.alreadyDone;
}

/// 种子资产加载器：返回原始字节；资产缺失返回 null。
typedef OfficialSeedAssetLoader = Future<List<int>?> Function(String assetPath);

/// 默认加载器：经 `rootBundle` 读取随包资产；缺失/读取失败返回 null。
Future<List<int>?> defaultOfficialSeedAssetLoader(String assetPath) async {
  try {
    final data = await rootBundle.load(assetPath);
    return Uint8List.fromList(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  } catch (_) {
    return null;
  }
}

/// 校验通过的种子包。
class OfficialSeedPack {
  /// 创建种子包。
  const OfficialSeedPack({required this.bytes, required this.parsed});

  /// 原始 JSON 字节（逐字节写入 wrapper）。
  final List<int> bytes;

  /// 封套校验后的摘要。
  final ParsedPack parsed;
}

/// 种子资产加载与校验结果。
class OfficialSeedLoadResult {
  /// 成功结果。
  const OfficialSeedLoadResult.ok(OfficialSeedPack this.pack)
    : ok = true,
      errorCode = '';

  /// 失败结果。
  const OfficialSeedLoadResult.failed(this.errorCode) : ok = false, pack = null;

  /// 是否通过全部校验。
  final bool ok;

  /// 失败稳定错误码。
  final String errorCode;

  /// 通过校验的种子包（失败为 null）。
  final OfficialSeedPack? pack;
}

/// 种子资产加载、SHA/封套/交付常量校验。
class OfficialSeedBootstrap {
  /// 创建引导校验器（loader 与期望版本可注入，默认读随包资产与交付版本）。
  OfficialSeedBootstrap({
    OfficialSeedAssetLoader? loader,
    this.expectedVersion = kOfficialSeedVersion,
  }) : _loader = loader ?? defaultOfficialSeedAssetLoader;

  final OfficialSeedAssetLoader _loader;

  /// 期望种子版本（默认 [kOfficialSeedVersion]）。
  final int expectedVersion;

  /// 加载两份资产并校验 SHA、封套与交付常量；绝不 import。
  Future<OfficialSeedLoadResult> loadAndValidate() async {
    final jsonBytes = await _loader(kOfficialSeedJsonAsset);
    if (jsonBytes == null) {
      return const OfficialSeedLoadResult.failed('seed_asset_missing');
    }
    if (jsonBytes.isEmpty || jsonBytes.length > kOfficialSeedMaxBytes) {
      return const OfficialSeedLoadResult.failed('seed_too_large');
    }
    final shaBytes = await _loader(kOfficialSeedSha256Asset);
    if (shaBytes == null) {
      return const OfficialSeedLoadResult.failed('seed_sha_missing');
    }
    final expectedSha = parseOfficialSeedSha256(shaBytes);
    if (expectedSha == null) {
      return const OfficialSeedLoadResult.failed('seed_sha_invalid');
    }
    if (_sha256Hex(jsonBytes) != expectedSha) {
      return const OfficialSeedLoadResult.failed('seed_sha_mismatch');
    }
    ParsedPack parsed;
    try {
      parsed = parseSubscriptionPack(jsonBytes);
    } catch (_) {
      return const OfficialSeedLoadResult.failed('seed_envelope_invalid');
    }
    final error = validateOfficialSeedEnvelope(
      parsed,
      expectedVersion: expectedVersion,
    );
    if (error.isNotEmpty) {
      return OfficialSeedLoadResult.failed(error);
    }
    return OfficialSeedLoadResult.ok(
      OfficialSeedPack(
        bytes: List<int>.unmodifiable(jsonBytes),
        parsed: parsed,
      ),
    );
  }
}

/// 严格解析 `.sha256`：`<64 hex>  official.json` + LF/CRLF 行尾。
///
/// 任何多余行/字段/文件名不符/非 hex 返回 null。
String? parseOfficialSeedSha256(List<int> bytes) {
  if (bytes.length < 64 + 2 + kOfficialSeedShaFileName.length) return null;
  if (bytes.length > 128) return null;
  String text;
  try {
    text = ascii.decode(bytes, allowInvalid: false);
  } catch (_) {
    return null;
  }
  if (text.endsWith('\r\n')) {
    text = text.substring(0, text.length - 2);
  } else if (text.endsWith('\n')) {
    text = text.substring(0, text.length - 1);
  }
  if (text.contains('\n') || text.contains('\r')) return null;
  final suffix = '  $kOfficialSeedShaFileName';
  if (!text.endsWith(suffix)) return null;
  final hex = text.substring(0, text.length - suffix.length);
  if (hex.length != 64) return null;
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hex)) return null;
  return hex.toLowerCase();
}

/// 校验交付种子包的封套/身份/版本/计数；通过返回空串，否则返回稳定错误码。
String validateOfficialSeedEnvelope(
  ParsedPack parsed, {
  int expectedVersion = kOfficialSeedVersion,
}) {
  if (parsed.id != kOfficialPackId) return 'seed_id_mismatch';
  if (parsed.version <= 0) return 'seed_version_invalid';
  if (parsed.minEngine != kOfficialSeedMinEngine) {
    return 'seed_min_engine_mismatch';
  }
  if (parsed.raw['schema'] != kOfficialSeedSchema) {
    return 'seed_schema_mismatch';
  }
  if (parsed.checkUpdateUrl != kOfficialSeedCheckUpdateUrl) {
    return 'seed_check_url_mismatch';
  }
  if (parsed.appCount != kOfficialSeedApps) return 'seed_app_count_mismatch';
  final apps = parsed.raw['apps'];
  var scenes = 0;
  var rules = 0;
  if (apps is List) {
    for (final app in apps) {
      if (app is Map) {
        final appScenes = app['scenes'];
        final appRules = app['rules'];
        if (appScenes is List) scenes += appScenes.length;
        if (appRules is List) rules += appRules.length;
      }
    }
  }
  if (scenes != kOfficialSeedScenes || rules != kOfficialSeedRules) {
    return 'seed_count_mismatch';
  }
  if (parsed.version != expectedVersion) return 'seed_version_mismatch';
  return '';
}

String _sha256Hex(List<int> bytes) =>
    AlipanClient.sha256Bytes(bytes)
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
