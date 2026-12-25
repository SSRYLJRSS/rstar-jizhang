// 订阅页签的数据、存储、网络与更新边界（ADR-0082 §5）。
//
// 真实实现：wrapper 读写/原子替换走 `filesDir/rules/subscriptions`，包校验与
// 持久化经 M1 bridge API（import/update/rename/enable/delete），每次变更后调
// `reload_subscriptions()` 刷新快照并带回 version/warnings；更新流程按来源固定
// 基准（链接 sourceUrl / 文件锚点 updateBaseUrl），失败保留旧包与旧锚点。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import '../../rust/api.dart' as rust_api;
import 'auto_rules_fetch.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';
import 'rules_update_state.dart';

/// 订阅页签网关接口。
abstract class AutoSubscriptionGateway {
  /// 列出订阅（有效 + 损坏），按 `importedAtMs` + id 排序。
  Future<List<SubscriptionEntry>> listSubscriptions();

  /// 选文件（SAF，原生复制到 cache；用完由调用方清理）。
  Future<PickedFile> pickFile();

  /// 链接导入：抓取并严格校验，返回包摘要。
  Future<ParsedPack> fetchLinkPack(String url);

  /// 导入订阅包（`forceUpdate` 同 id 更新；version 严格前进由 Rust 校验）。
  Future<SubscriptionMutationResult> importPack({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  });

  /// 重命名（只写 displayName）。
  Future<SubscriptionMutationResult> renameSubscription({
    required String id,
    required String displayName,
  });

  /// 启用/停用。
  Future<SubscriptionMutationResult> setSubscriptionEnabled({
    required String id,
    required bool enabled,
  });

  /// 删除有效订阅（不清覆盖文件）。
  Future<SubscriptionMutationResult> deleteSubscription({required String id});

  /// 删除损坏订阅文件（按 fileKey）。
  Future<SubscriptionMutationResult> deleteCorruptSubscription({
    required String fileKey,
  });

  /// 检查/执行更新（确认回调由 UI 弹窗实现）。
  Future<SubscriptionUpdateResult> updateSubscription(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  });
}

/// 官方规则链调度所需的底层订阅写入边界（77-A）。
///
/// 与 [AutoSubscriptionGateway] 分开，避免破坏既有测试替身；真实网关同时实现两者。
abstract class OfficialRulesGateway implements AutoSubscriptionGateway {
  /// 仅首次导入官方订阅（不自动 reload；由调度器在代次复检后调用）。
  Future<void> importOfficialPack({
    required List<int> packBytes,
    required String displayName,
    required String sourceUrl,
  });

  /// 严格前进替换官方订阅包（版本/元数据由 Rust 校验并保留）。
  Future<void> replaceOfficialPack(List<int> packBytes);

  /// 回滚首次导入：删除指定订阅。
  Future<void> deleteOfficialSubscription(String id);

  /// 重载订阅快照并返回 warnings/version。
  Future<SubscriptionMutationResult> reloadOfficialState();

  /// 读取 wrapper 原始字节（用于在途撤回/失败回滚）。
  Future<List<int>?> readSubscriptionWrapperBytes(String fileKey);

  /// 原子写回 wrapper 原始字节（仅回滚用）。
  Future<void> writeSubscriptionWrapperBytes(String fileKey, List<int> bytes);
}

/// 规则联网同意/代次守卫：返回 null 表示允许继续，否则返回稳定阻断码
/// （`network_disabled` / `withdrawn` / `not_agreed`）。
typedef ConsentGuard = Future<String?> Function();

/// 支持同意代次复检的订阅联网网关（77-A B7）。
///
/// 与 [AutoSubscriptionGateway] 分离，避免破坏既有测试替身；真实网关同时实现。
abstract class ConsentAwareUpdateGateway {
  /// 带同意/代次守卫的链接拉取（请求前与返回后复检）。
  Future<ParsedPack> fetchLinkPackWithConsent(
    String url, {
    required ConsentGuard consentGuard,
  });

  /// 带同意/代次守卫的订阅检查/更新（每个 await、写锚点、replacePack、reload 前复检）。
  Future<SubscriptionUpdateResult> updateSubscriptionWithConsent(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
    required ConsentGuard consentGuard,
  });
}

/// 官方订阅来源迁移与历史归档恢复边界（77-B）。
///
/// 与 [OfficialRulesGateway] 分开，既有测试替身无需实现；真实网关同时实现两者。
abstract class OfficialArchiveGateway {
  /// 官方订阅来源迁移（仅官方 id 且旧/新 URL 都在白名单内）。
  Future<SubscriptionMutationResult> migrateOfficialSubscriptionSource({
    required String packId,
    required String newSourceUrl,
  });

  /// 列出官方订阅可恢复的历史版本归档（版本降序）。
  Future<List<RuleSubscriptionArchiveDto>> listOfficialSubscriptionArchives({
    required String packId,
  });

  /// 恢复官方订阅归档旧版：保留元数据/覆盖/版本偏好，默认暂挂官方自动更新并记历史。
  Future<SubscriptionMutationResult> restoreOfficialSubscriptionArchive({
    required String packId,
    required int version,
  });
}

/// 在 wrapper JSON 顶层替换 `updateBaseUrl` 值（其余字节原样保留，避免重编码
/// `pack` 破坏 `packSha256`）；字段缺失时返回原字节。
List<int> setWrapperUpdateBaseUrl(List<int> wrapperBytes, String? newUrl) {
  final text = utf8.decode(wrapperBytes, allowMalformed: false);
  final span = _findTopLevelValueSpan(text, 'updateBaseUrl');
  if (span == null) return wrapperBytes;
  final replacement = jsonEncode(newUrl);
  final next = text.replaceRange(span.start, span.end, replacement);
  return utf8.encode(next);
}

({int start, int end})? _findTopLevelValueSpan(String text, String key) {
  var i = 0;
  final len = text.length;
  void skipWs() {
    while (i < len) {
      final c = text.codeUnitAt(i);
      if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) {
        i++;
      } else {
        break;
      }
    }
  }

  skipWs();
  if (i >= len || text.codeUnitAt(i) != 0x7b) return null;
  i++;
  while (i < len) {
    skipWs();
    if (i >= len) return null;
    final c = text.codeUnitAt(i);
    if (c == 0x7d) return null;
    if (c == 0x2c) {
      i++;
      continue;
    }
    if (c != 0x22) return null;
    // 读 key 字符串（含转义）。
    final keyStart = i;
    i++;
    while (i < len) {
      final ch = text.codeUnitAt(i);
      if (ch == 0x5c) {
        i += 2;
        continue;
      }
      if (ch == 0x22) {
        i++;
        break;
      }
      i++;
    }
    String decodedKey;
    try {
      decodedKey = jsonDecode(text.substring(keyStart, i)) as String;
    } catch (_) {
      return null;
    }
    skipWs();
    if (i >= len || text.codeUnitAt(i) != 0x3a) return null;
    i++;
    skipWs();
    final valueStart = i;
    var depth = 0;
    var inString = false;
    while (i < len) {
      final ch = text.codeUnitAt(i);
      if (inString) {
        if (ch == 0x5c) {
          i += 2;
          continue;
        }
        if (ch == 0x22) inString = false;
        i++;
        continue;
      }
      if (ch == 0x22) {
        inString = true;
        i++;
        continue;
      }
      if (ch == 0x7b || ch == 0x5b) {
        depth++;
        i++;
        continue;
      }
      if (ch == 0x7d || ch == 0x5d) {
        if (depth == 0) break;
        depth--;
        i++;
        continue;
      }
      if (ch == 0x2c && depth == 0) break;
      i++;
    }
    var valueEnd = i;
    while (valueEnd > valueStart) {
      final ch = text.codeUnitAt(valueEnd - 1);
      if (ch == 0x20 || ch == 0x09 || ch == 0x0a || ch == 0x0d) {
        valueEnd--;
      } else {
        break;
      }
    }
    if (decodedKey == key) return (start: valueStart, end: valueEnd);
    if (i < len && text.codeUnitAt(i) == 0x2c) {
      i++;
      continue;
    }
    return null;
  }
  return null;
}

/// 更新状态机（与 UI 解耦，便于用内存 wrapper 与假抓取器测试）。
class AutoSubscriptionUpdater {
  /// 创建更新器。
  const AutoSubscriptionUpdater({
    required this.readWrapperBytes,
    required this.writeWrapperBytes,
    required this.replacePack,
    required this.reload,
    required this.fetcher,
    this.consentGuard,
  });

  /// 读取 wrapper 原始字节。
  final Future<List<int>?> Function(String fileKey) readWrapperBytes;

  /// 原子写回 wrapper 原始字节。
  final Future<void> Function(String fileKey, List<int> bytes)
  writeWrapperBytes;

  /// 调 Rust 全量更新（校验 version 前进并保留元数据）。
  final Future<void> Function(List<int> packBytes) replacePack;

  /// 调 `reload_subscriptions()` 刷新并返回 warnings/version。
  final Future<SubscriptionMutationResult> Function() reload;

  /// 订阅抓取器。
  final SubscriptionFetcher fetcher;

  /// 可选的同意状态与代次复检守卫；生效时每个 await/写入/reload 前复检。
  final ConsentGuard? consentGuard;

  /// 执行检查/全量更新；replacePack 之前失败保留旧包与旧锚点。
  ///
  /// 仅当未注入 [consentGuard] 且 replacePack 已成功后，本地 reload 不再因
  /// 总开关翻转回滚；注入 [consentGuard] 时在 reload 前仍复检同意与代次。
  Future<SubscriptionUpdateResult> update(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  }) async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return const SubscriptionUpdateResult.failed('network_disabled');
    }
    if (consentGuard != null) {
      final initialBlock = await consentGuard!();
      if (initialBlock != null) {
        return SubscriptionUpdateResult.failed(initialBlock);
      }
    }
    if (!entry.valid || entry.id == null) {
      return const SubscriptionUpdateResult.failed('not_found');
    }
    final id = entry.id!;
    final meta = entry.meta;
    List<int>? wrapperBytes;
    try {
      wrapperBytes = await readWrapperBytes(entry.fileKey);
    } catch (_) {
      return const SubscriptionUpdateResult.failed('storage_error');
    }
    List<int>? preRequestWrapper;
    final List<int>? initialWrapperSnapshot = wrapperBytes == null
        ? null
        : List<int>.of(wrapperBytes);
    var currentAnchor = entry.updateBaseUrl;

    Future<void> restorePreRequest({bool includeInitial = false}) async {
      final previous =
          preRequestWrapper ?? (includeInitial ? initialWrapperSnapshot : null);
      if (previous == null) return;
      try {
        await writeWrapperBytes(entry.fileKey, previous);
      } catch (_) {
        // 回滚失败保留原错误；下次读 wrapper 仍以磁盘为准。
      }
    }

    Future<SubscriptionUpdateResult?> requireNetwork({
      bool includeInitial = false,
    }) async {
      try {
        await NetworkGate.instance.guard();
      } on NetworkDisabledException {
        await restorePreRequest(includeInitial: includeInitial);
        return const SubscriptionUpdateResult.failed('network_disabled');
      }
      if (consentGuard != null) {
        final block = await consentGuard!();
        if (block != null) {
          await restorePreRequest(includeInitial: includeInitial);
          return SubscriptionUpdateResult.failed(block);
        }
      }
      return null;
    }

    Uri base;
    if (entry.sourceKind == 'link') {
      final raw = entry.sourceUrl;
      if (raw == null || !isValidHttpsUrl(raw)) {
        return const SubscriptionUpdateResult.failed('invalid_update_url');
      }
      base = Uri.parse(raw.trim());
    } else if (entry.sourceKind == 'file') {
      if (currentAnchor != null && isValidHttpsUrl(currentAnchor)) {
        base = Uri.parse(currentAnchor.trim());
      } else if (currentAnchor == null) {
        final packUrl = meta.updateUrl;
        if (packUrl == null || !isValidHttpsUrl(packUrl)) {
          return const SubscriptionUpdateResult.failed('invalid_update_url');
        }
        final targetHost = hostOfUrl(packUrl) ?? '';
        final blockedBeforeConfirm = await requireNetwork();
        if (blockedBeforeConfirm != null) return blockedBeforeConfirm;
        final ok = await confirmAnchor(
          UpdateAnchorPrompt(initial: true, oldHost: '', newHost: targetHost),
        );
        if (!ok) return const SubscriptionUpdateResult.cancelled();
        final blockedAfterConfirm = await requireNetwork();
        if (blockedAfterConfirm != null) return blockedAfterConfirm;
        if (wrapperBytes == null) {
          return const SubscriptionUpdateResult.failed('storage_error');
        }
        final trimmedUrl = packUrl.trim();
        final updated = setWrapperUpdateBaseUrl(wrapperBytes, trimmedUrl);
        try {
          await writeWrapperBytes(entry.fileKey, updated);
        } catch (_) {
          return const SubscriptionUpdateResult.failed('storage_error');
        }
        preRequestWrapper = wrapperBytes;
        wrapperBytes = updated;
        currentAnchor = trimmedUrl;
        base = Uri.parse(trimmedUrl);
      } else {
        return const SubscriptionUpdateResult.failed('invalid_update_url');
      }
    } else {
      return const SubscriptionUpdateResult.failed('invalid_update_url');
    }

    final blockedBeforeCheck = await requireNetwork();
    if (blockedBeforeCheck != null) return blockedBeforeCheck;

    // 1) 检查更新（地址无效/失败/格式不符/id 不一致 → 跳过检查回退全量）。
    final checkUri = resolveSameHostCheckUrl(meta.checkUpdateUrl, base);
    if (checkUri != null) {
      FetchedBytes? check;
      try {
        check = await fetcher.fetch(checkUri.toString());
      } on NetworkDisabledException {
        await restorePreRequest();
        return const SubscriptionUpdateResult.failed('network_disabled');
      } catch (_) {
        check = null;
      }
      final blockedAfterCheck = await requireNetwork();
      if (blockedAfterCheck != null) return blockedAfterCheck;
      if (check != null && check.isOk) {
        final parsedCheck = parseCheckUpdatePayload(check.bytes);
        if (parsedCheck != null &&
            parsedCheck.id == id &&
            parsedCheck.version != null &&
            parsedCheck.version! <= entry.version) {
          return const SubscriptionUpdateResult.upToDate();
        }
      } else if (check != null && fetchErrorCode(check) == 'network_disabled') {
        await restorePreRequest();
        return const SubscriptionUpdateResult.failed('network_disabled');
      }
    }

    final blockedBeforeFull = await requireNetwork();
    if (blockedBeforeFull != null) return blockedBeforeFull;

    // 2) 全量拉取。
    FetchedBytes full;
    try {
      full = await fetcher.fetch(base.toString());
    } on NetworkDisabledException {
      await restorePreRequest();
      return const SubscriptionUpdateResult.failed('network_disabled');
    } catch (_) {
      final blockedAfterFetch = await requireNetwork();
      if (blockedAfterFetch != null) return blockedAfterFetch;
      await restorePreRequest();
      return const SubscriptionUpdateResult.failed('network_error');
    }
    final blockedAfterFull = await requireNetwork();
    if (blockedAfterFull != null) return blockedAfterFull;
    final fetchErr = fetchErrorCode(full);
    if (fetchErr != null) {
      await restorePreRequest();
      return SubscriptionUpdateResult.failed(fetchErr);
    }
    ParsedPack parsed;
    try {
      parsed = parseSubscriptionPack(full.bytes);
    } on AutoSubException catch (e) {
      await restorePreRequest();
      return SubscriptionUpdateResult.failed(e.code);
    }
    if (parsed.id != id) {
      await restorePreRequest();
      return const SubscriptionUpdateResult.failed('id_mismatch');
    }
    if (parsed.version <= entry.version) {
      await restorePreRequest();
      return const SubscriptionUpdateResult.failed('version_not_advanced');
    }

    // 3) 文件订阅：新包 updateUrl 合法性/host 变化确认。
    // 链接订阅的包内 updateUrl 仅信息字段：异 host 忽略并记信息级警告。
    final infoWarnings = <String>[];
    if (entry.sourceKind == 'link' && parsed.updateUrl != null) {
      final packHost = hostOfUrl(parsed.updateUrl);
      if (packHost != null &&
          packHost.toLowerCase() != base.host.toLowerCase()) {
        infoWarnings.add('updateUrl_host_ignored');
      }
    }
    String? nextAnchor;
    if (entry.sourceKind == 'file') {
      final newUrl = parsed.updateUrl;
      if (newUrl != null) {
        if (!isValidHttpsUrl(newUrl)) {
          await restorePreRequest();
          return const SubscriptionUpdateResult.failed('invalid_update_url');
        }
        final trimmedNew = newUrl.trim();
        final anchorNow = currentAnchor!;
        final oldHost = normalizeHostPort(Uri.parse(anchorNow));
        final newHost = normalizeHostPort(Uri.parse(trimmedNew));
        if (newHost != oldHost) {
          final blockedBeforeAnchorConfirm = await requireNetwork();
          if (blockedBeforeAnchorConfirm != null) {
            return blockedBeforeAnchorConfirm;
          }
          final ok = await confirmAnchor(
            UpdateAnchorPrompt(
              initial: false,
              oldHost: hostOfUrl(anchorNow) ?? '',
              newHost: hostOfUrl(trimmedNew) ?? '',
            ),
          );
          if (!ok) {
            await restorePreRequest();
            return const SubscriptionUpdateResult.cancelled();
          }
          final blockedAfterAnchorConfirm = await requireNetwork();
          if (blockedAfterAnchorConfirm != null) {
            return blockedAfterAnchorConfirm;
          }
        }
        nextAnchor = trimmedNew;
      }
    }

    // 4) 写盘：锚点变化与 pack 更新作为一个事务，失败恢复原 wrapper。
    List<int>? rollbackWrapper;
    if (entry.sourceKind == 'file' &&
        nextAnchor != null &&
        nextAnchor != currentAnchor) {
      if (wrapperBytes == null) {
        await restorePreRequest();
        return const SubscriptionUpdateResult.failed('storage_error');
      }
      final blockedBeforeAnchorWrite = await requireNetwork();
      if (blockedBeforeAnchorWrite != null) return blockedBeforeAnchorWrite;
      final before = wrapperBytes;
      preRequestWrapper ??= before;
      final after = setWrapperUpdateBaseUrl(before, nextAnchor);
      try {
        await writeWrapperBytes(entry.fileKey, after);
      } catch (_) {
        await restorePreRequest();
        return const SubscriptionUpdateResult.failed('storage_error');
      }
      wrapperBytes = after;
      rollbackWrapper = preRequestWrapper;
    }
    final blockedBeforeReplace = await requireNetwork();
    if (blockedBeforeReplace != null) return blockedBeforeReplace;
    try {
      await replacePack(full.bytes);
    } catch (e) {
      // replacePack 失败时旧包未变；初始锚点提升或第二处锚点写入都可能已改
      // wrapper，两者共用 pre-request 快照作为回滚基线。
      final rollback = rollbackWrapper ?? preRequestWrapper;
      if (rollback != null) {
        try {
          await writeWrapperBytes(entry.fileKey, rollback);
        } catch (_) {
          // 保留原失败错误。
        }
      }
      return SubscriptionUpdateResult.failed(errorCodeOf(e));
    }
    if (consentGuard != null) {
      final blockedBeforeReload = await requireNetwork(includeInitial: true);
      if (blockedBeforeReload != null) return blockedBeforeReload;
    }
    try {
      final mutation = await reload();
      return SubscriptionUpdateResult.updated(
        mutation,
        infoWarnings: infoWarnings,
      );
    } catch (e) {
      return SubscriptionUpdateResult.failed(errorCodeOf(e));
    }
  }
}

/// 真实订阅网关（bridge + filesDir + HttpClient）。
class BridgeAutoSubscriptionGateway
    implements
        OfficialRulesGateway,
        OfficialArchiveGateway,
        ConsentAwareUpdateGateway {
  /// 创建网关；依赖可注入（测试用临时目录与假 bridge/抓取器）。
  BridgeAutoSubscriptionGateway({
    Future<String> Function()? rulesDirProvider,
    Future<List<RuleSubscriptionDto>> Function()? listDtos,
    Future<RuleSubscriptionDto> Function({
      required List<int> packBytes,
      String? displayName,
      required String sourceKind,
      String? sourceUrl,
      String? sourceFileName,
      required bool forceUpdate,
    })?
    importer,
    Future<RuleSubscriptionDto> Function({required List<int> packBytes})?
    updater,
    Future<RuleSubscriptionDto> Function({
      required String id,
      required String displayName,
    })?
    renamer,
    Future<RuleSubscriptionDto> Function({
      required String id,
      required bool enabled,
    })?
    enabler,
    Future<void> Function({required String id})? deleter,
    Future<void> Function({required String fileKey})? corruptDeleter,
    Future<SubscriptionsReloadDto> Function()? reloader,
    SubscriptionFetcher? fetcher,
    Future<RuleSubscriptionDto> Function({
      required String packId,
      required String newSourceUrl,
    })?
    officialMigrator,
    Future<List<RuleSubscriptionArchiveDto>> Function({required String packId})?
    archivesLister,
    Future<RuleSubscriptionDto> Function({
      required String packId,
      required int version,
    })?
    archiveRestorer,
    RulesUpdateStateStore? updateStateStoreOverride,
  }) : _rulesDirProvider = rulesDirProvider ?? _defaultRulesDir,
       _listDtos = listDtos ?? ruleSubscriptions,
       _importer = importer ?? importRuleSubscription,
       _updater = updater ?? updateRuleSubscription,
       _renamer = renamer ?? renameRuleSubscription,
       _enabler = enabler ?? setRuleSubscriptionEnabled,
       _deleter = deleter ?? deleteRuleSubscription,
       _corruptDeleter = corruptDeleter ?? deleteRuleSubscriptionFile,
       _reloader = reloader ?? reloadSubscriptions,
       _fetcher = fetcher ?? HttpSubscriptionFetcher(),
       _officialMigrator =
           officialMigrator ?? rust_api.migrateOfficialSubscriptionSource,
       _archivesLister =
           archivesLister ?? rust_api.listOfficialSubscriptionArchives,
       _archiveRestorer =
           archiveRestorer ?? rust_api.restoreOfficialSubscriptionArchive,
       _updateStateStore = updateStateStoreOverride;

  final Future<String> Function() _rulesDirProvider;
  final Future<List<RuleSubscriptionDto>> Function() _listDtos;
  final Future<RuleSubscriptionDto> Function({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  })
  _importer;
  final Future<RuleSubscriptionDto> Function({required List<int> packBytes})
  _updater;
  final Future<RuleSubscriptionDto> Function({
    required String id,
    required String displayName,
  })
  _renamer;
  final Future<RuleSubscriptionDto> Function({
    required String id,
    required bool enabled,
  })
  _enabler;
  final Future<void> Function({required String id}) _deleter;
  final Future<void> Function({required String fileKey}) _corruptDeleter;
  final Future<SubscriptionsReloadDto> Function() _reloader;
  final SubscriptionFetcher _fetcher;
  final Future<RuleSubscriptionDto> Function({
    required String packId,
    required String newSourceUrl,
  })
  _officialMigrator;
  final Future<List<RuleSubscriptionArchiveDto>> Function({
    required String packId,
  })
  _archivesLister;
  final Future<RuleSubscriptionDto> Function({
    required String packId,
    required int version,
  })
  _archiveRestorer;
  final RulesUpdateStateStore? _updateStateStore;

  static Future<String> _defaultRulesDir() async {
    final dir = await getApplicationSupportDirectory();
    return '${dir.path}${Platform.pathSeparator}rules';
  }

  String _wrapperPath(String rulesDir, String fileKey) =>
      '$rulesDir${Platform.pathSeparator}subscriptions${Platform.pathSeparator}$fileKey.json';

  @override
  Future<List<SubscriptionEntry>> listSubscriptions() async {
    List<RuleSubscriptionDto> dtos;
    try {
      dtos = await _listDtos();
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
    String rulesDir;
    try {
      rulesDir = await _rulesDirProvider();
    } catch (_) {
      rulesDir = '';
    }
    final entries = <SubscriptionEntry>[];
    for (final dto in dtos) {
      var meta = SubscriptionPackMeta.empty;
      if (dto.valid && rulesDir.isNotEmpty) {
        try {
          final file = File(_wrapperPath(rulesDir, dto.fileKey));
          if (await file.exists()) {
            meta = packMetaFromWrapperBytes(await file.readAsBytes());
          }
        } catch (_) {
          meta = SubscriptionPackMeta.empty;
        }
      }
      entries.add(SubscriptionEntry.fromDto(dto, meta));
    }
    return sortSubscriptionEntries(entries);
  }

  @override
  Future<PickedFile> pickFile() => PlatformChannel.pickFile();

  @override
  Future<ParsedPack> fetchLinkPack(String url) =>
      _fetchLinkPackInternal(url, consentGuard: null);

  @override
  Future<ParsedPack> fetchLinkPackWithConsent(
    String url, {
    required ConsentGuard consentGuard,
  }) => _fetchLinkPackInternal(url, consentGuard: consentGuard);

  Future<ParsedPack> _fetchLinkPackInternal(
    String url, {
    required ConsentGuard? consentGuard,
  }) async {
    await _guardSubscriptionNetwork();
    if (consentGuard != null) {
      final block = await consentGuard();
      if (block != null) throw AutoSubException(block);
    }
    final trimmed = url.trim();
    if (!isValidHttpsUrl(trimmed)) {
      throw const AutoSubException('invalid_url');
    }
    final fetched = await _fetcher.fetch(trimmed);
    await _guardSubscriptionNetwork();
    if (consentGuard != null) {
      final block = await consentGuard();
      if (block != null) throw AutoSubException(block);
    }
    final error = fetchErrorCode(fetched);
    if (error != null) throw AutoSubException(error);
    return parseSubscriptionPack(fetched.bytes);
  }

  Future<SubscriptionMutationResult> _reload() async {
    try {
      final reloaded = await _reloader();
      return SubscriptionMutationResult(
        warnings: reloaded.warnings,
        snapshotVersion: reloaded.snapshotVersion.toInt(),
      );
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
  }

  Future<SubscriptionMutationResult> _runMutation(
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
    return _reload();
  }

  @override
  Future<SubscriptionMutationResult> importPack({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  }) => _runMutation(
    () => _importer(
      packBytes: packBytes,
      displayName: displayName,
      sourceKind: sourceKind,
      sourceUrl: sourceUrl,
      sourceFileName: sourceFileName,
      forceUpdate: forceUpdate,
    ),
  );

  @override
  Future<SubscriptionMutationResult> renameSubscription({
    required String id,
    required String displayName,
  }) => _runMutation(() => _renamer(id: id, displayName: displayName));

  @override
  Future<SubscriptionMutationResult> setSubscriptionEnabled({
    required String id,
    required bool enabled,
  }) => _runMutation(() => _enabler(id: id, enabled: enabled));

  @override
  Future<SubscriptionMutationResult> deleteSubscription({required String id}) =>
      _runMutation(() => _deleter(id: id));

  @override
  Future<SubscriptionMutationResult> deleteCorruptSubscription({
    required String fileKey,
  }) => _runMutation(() => _corruptDeleter(fileKey: fileKey));

  @override
  Future<void> importOfficialPack({
    required List<int> packBytes,
    required String displayName,
    required String sourceUrl,
  }) async {
    try {
      await _importer(
        packBytes: packBytes,
        displayName: displayName,
        sourceKind: 'link',
        sourceUrl: sourceUrl,
        sourceFileName: null,
        forceUpdate: false,
      );
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
  }

  @override
  Future<void> replaceOfficialPack(List<int> packBytes) async {
    try {
      await _updater(packBytes: packBytes);
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
  }

  @override
  Future<void> deleteOfficialSubscription(String id) async {
    try {
      await _deleter(id: id);
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
  }

  @override
  Future<SubscriptionMutationResult> reloadOfficialState() => _reload();

  Future<String> _rulesDirOrThrow() async {
    try {
      return await _rulesDirProvider();
    } catch (_) {
      throw const AutoSubException('storage_error');
    }
  }

  @override
  Future<List<int>?> readSubscriptionWrapperBytes(String fileKey) async {
    final rulesDir = await _rulesDirOrThrow();
    final file = File(_wrapperPath(rulesDir, fileKey));
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  @override
  Future<void> writeSubscriptionWrapperBytes(
    String fileKey,
    List<int> bytes,
  ) async {
    final rulesDir = await _rulesDirOrThrow();
    final file = File(_wrapperPath(rulesDir, fileKey));
    await _replaceFileAtomic(file, bytes);
  }

  @override
  Future<SubscriptionMutationResult> migrateOfficialSubscriptionSource({
    required String packId,
    required String newSourceUrl,
  }) async {
    try {
      await _officialMigrator(packId: packId, newSourceUrl: newSourceUrl);
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
    return _reload();
  }

  @override
  Future<List<RuleSubscriptionArchiveDto>> listOfficialSubscriptionArchives({
    required String packId,
  }) async {
    try {
      return await _archivesLister(packId: packId);
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
  }

  @override
  Future<SubscriptionMutationResult> restoreOfficialSubscriptionArchive({
    required String packId,
    required int version,
  }) async {
    // 跨文件一致性（NB-2）：恢复前尽力快照 wrapper，状态文件写入失败时回滚 wrapper。
    String? rulesDir;
    File? wrapperFile;
    List<int>? preWrapper;
    int? preVersion;
    try {
      rulesDir = await _rulesDirOrThrow();
      final dtos = await _listDtos();
      for (final dto in dtos) {
        if (dto.id == packId) {
          preVersion = dto.version;
          wrapperFile = File(_wrapperPath(rulesDir, dto.fileKey));
          if (await wrapperFile.exists()) {
            preWrapper = await wrapperFile.readAsBytes();
          }
          break;
        }
      }
    } catch (_) {
      preWrapper = null;
    }
    RuleSubscriptionDto restored;
    try {
      restored = await _archiveRestorer(packId: packId, version: version);
    } catch (e) {
      final code = errorCodeOf(e);
      throw AutoSubException(code.isEmpty ? 'storage_error' : code);
    }
    // 同版本恢复属于无操作：不得把 autoUpdate 置 false 或追加虚假 restored 历史。
    if (preVersion != null && restored.version == preVersion) {
      return _reload();
    }
    // 恢复是显式用户动作：默认暂挂官方订阅自动更新并记录 restored 历史，
    // 下次到期不会自动把旧版换回远端最新版；用户可在官方卡重新开启。
    try {
      final effectiveRulesDir = rulesDir ?? await _rulesDirOrThrow();
      final store = await _stateStoreFor(effectiveRulesDir);
      final loaded = await store.load();
      final currentVersion =
          preVersion ?? loaded.state.official.importedVersion;
      if (!(currentVersion > 0 && restored.version == currentVersion)) {
        final next = loaded.state.copy();
        next.official.installed = true;
        next.official.firstImportPending = false;
        next.official.importedVersion = restored.version;
        next.subscriptions[packId] = next
            .subscriptionFor(packId)
            .copyWith(autoUpdate: false);
        next.official.appendHistory(
          OfficialUpdateHistoryEntry(
            atMs: DateTime.now().millisecondsSinceEpoch,
            result: 'restored',
            version: restored.version,
          ),
        );
        await store.save(next);
      }
    } catch (_) {
      if (wrapperFile != null && preWrapper != null) {
        try {
          await _replaceFileAtomic(wrapperFile, preWrapper);
          await _reloader();
        } catch (_) {
          // 尽力回滚；保留原 storage_error。
        }
      }
      throw const AutoSubException('storage_error');
    }
    return _reload();
  }

  Future<RulesUpdateStateStore> _stateStoreFor(String rulesDir) async {
    final injected = _updateStateStore;
    if (injected != null) return injected;
    final parent = Directory(rulesDir).parent.path;
    return RulesUpdateStateStore(
      filePathProvider: () async =>
          '$parent${Platform.pathSeparator}$kRulesUpdateStateFileName',
    );
  }

  @override
  Future<SubscriptionUpdateResult> updateSubscription(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  }) => _updateSubscriptionInternal(
    entry,
    confirmAnchor: confirmAnchor,
    consentGuard: null,
  );

  @override
  Future<SubscriptionUpdateResult> updateSubscriptionWithConsent(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
    required ConsentGuard consentGuard,
  }) => _updateSubscriptionInternal(
    entry,
    confirmAnchor: confirmAnchor,
    consentGuard: consentGuard,
  );

  Future<SubscriptionUpdateResult> _updateSubscriptionInternal(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
    required ConsentGuard? consentGuard,
  }) async {
    String rulesDir;
    try {
      rulesDir = await _rulesDirProvider();
    } catch (_) {
      return const SubscriptionUpdateResult.failed('storage_error');
    }
    final updater = AutoSubscriptionUpdater(
      readWrapperBytes: (String fileKey) async {
        final file = File(_wrapperPath(rulesDir, fileKey));
        if (!await file.exists()) return null;
        return file.readAsBytes();
      },
      writeWrapperBytes: (String fileKey, List<int> bytes) async {
        final file = File(_wrapperPath(rulesDir, fileKey));
        await _replaceFileAtomic(file, bytes);
      },
      replacePack: (List<int> packBytes) async {
        await _updater(packBytes: packBytes);
      },
      reload: _reload,
      fetcher: _fetcher,
      consentGuard: consentGuard,
    );
    return updater.update(entry, confirmAnchor: confirmAnchor);
  }
}

Future<void> _guardSubscriptionNetwork() async {
  try {
    await NetworkGate.instance.guard();
  } on NetworkDisabledException {
    throw const AutoSubException('network_disabled');
  }
}

int _replaceAtomicSeq = 0;

Future<void> _replaceFileAtomic(File target, List<int> bytes) async {
  final parent = target.parent;
  await parent.create(recursive: true);
  final suffix =
      '${DateTime.now().microsecondsSinceEpoch}.${_replaceAtomicSeq++}';
  final tmp = File('${target.path}.$suffix.tmp');
  await tmp.writeAsBytes(bytes, flush: true);
  final hadOld = await target.exists();
  if (!hadOld) {
    await tmp.rename(target.path);
    return;
  }
  final bak = File('${target.path}.$suffix.bak');
  try {
    if (await bak.exists()) await bak.delete();
  } catch (_) {}
  await target.rename(bak.path);
  try {
    await tmp.rename(target.path);
  } on FileSystemException {
    try {
      await bak.rename(target.path);
    } on FileSystemException {
      // 旧文件仍在 bak，避免丢数据。
    }
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  }
  try {
    if (await bak.exists()) await bak.delete();
  } catch (_) {}
}
