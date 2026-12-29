// V2-6S 随包官方 v2 种子：资产/SHA/封套校验、安装/adopt/冲突/回滚/并发与请求次数。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart' show AlipanClient;
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_feed_scheduler.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'rules_feed_scheduler_test.dart' as sched;
import 'support/network_gate_test_support.dart';

const int _now = 1700000000000;

String _sha256Hex(List<int> bytes) =>
    AlipanClient.sha256Bytes(bytes)
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

List<int> _shaFileFor(List<int> jsonBytes) =>
    utf8.encode('${_sha256Hex(jsonBytes)}  official.json\n');

/// 合成官方种子：默认满足交付常量 10 App / 29 场景 / 38 规则（非真实业务数据）。
List<int> syntheticSeedPackBytes({
  int version = kOfficialSeedVersion,
  String id = kOfficialPackId,
  int schema = kOfficialSeedSchema,
  int minEngine = kOfficialSeedMinEngine,
  int appCount = kOfficialSeedApps,
  int sceneCount = kOfficialSeedScenes,
  int ruleCount = kOfficialSeedRules,
  String checkUpdateUrl = kOfficialSeedCheckUpdateUrl,
}) {
  final apps = <Map<String, dynamic>>[];
  for (var i = 0; i < appCount; i++) {
    final sc = sceneCount ~/ appCount + (i < sceneCount % appCount ? 1 : 0);
    final ru = ruleCount ~/ appCount + (i < ruleCount % appCount ? 1 : 0);
    final appScenes = <Map<String, dynamic>>[];
    for (var s = 0; s < sc; s++) {
      appScenes.add(<String, dynamic>{
        'id': 'app$i.scene$s',
        'name': 'Scene $i-$s',
      });
    }
    final appRules = <Map<String, dynamic>>[];
    for (var r = 0; r < ru; r++) {
      appRules.add(<String, dynamic>{
        'id': 'app$i.rule$r',
        'name': 'Rule $i-$r',
        'mode': 'a11y',
        'scene': 'app$i.scene0',
        'when': <String, dynamic>{},
        'emit': <String, dynamic>{'type': 'expense', 'amount': '{amount}'},
      });
    }
    apps.add(<String, dynamic>{
      'packageNames': <String>['com.example.app$i'],
      'scenes': appScenes,
      'rules': appRules,
    });
  }
  return utf8.encode(
    jsonEncode(<String, dynamic>{
      'schema': schema,
      'id': id,
      'name': 'Official Rules',
      'version': version,
      'minEngine': minEngine,
      'apps': apps,
      'checkUpdateUrl': checkUpdateUrl,
    }),
  );
}

OfficialSeedAssetLoader _assetsLoader({
  List<int>? jsonBytes,
  List<int>? shaBytes,
}) {
  final assets = <String, List<int>?>{
    kOfficialSeedJsonAsset: jsonBytes,
    kOfficialSeedSha256Asset: shaBytes,
  };
  return (String path) async => assets[path];
}

OfficialSeedBootstrap _seedFor(List<int> jsonBytes, {List<int>? shaBytes}) =>
    OfficialSeedBootstrap(
      loader: _assetsLoader(
        jsonBytes: jsonBytes,
        shaBytes: shaBytes ?? _shaFileFor(jsonBytes),
      ),
    );

OfficialSeedBootstrap _validSeed({int version = kOfficialSeedVersion}) {
  final bytes = syntheticSeedPackBytes(version: version);
  return _seedFor(bytes);
}

/// 供其它测试复用的合法合成种子引导器。
OfficialSeedBootstrap syntheticSeedBootstrap() => _validSeed();

/// 供其它测试复用的加载即抛错引导器。
OfficialSeedBootstrap throwingSeedBootstrap() => OfficialSeedBootstrap(
  loader: (String _) async => throw StateError('seed_boom'),
);

OfficialSeedAssetLoader _unavailableLoader() =>
    (String _) async => null;

class _MemStore extends RulesUpdateStateStore {
  _MemStore([RulesUpdateState? initial])
    : disk = (initial ?? RulesUpdateState.defaults()).copy();

  RulesUpdateState disk;

  @override
  Future<String> stateFilePath() async => 'memory://seed-test.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: disk.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    disk = next.copy();
  }
}

class _ThrowingSaveStore extends RulesUpdateStateStore {
  _ThrowingSaveStore(this.initial);

  final RulesUpdateState initial;

  @override
  Future<String> stateFilePath() async => 'memory://seed-save-fail.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: initial.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    throw const AutoSubException('save_failed');
  }
}

class GatedArchiveGateway extends sched.FakeOfficialGateway
    implements OfficialArchiveGateway {
  final Completer<void> entered = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<List<RuleSubscriptionArchiveDto>> listOfficialSubscriptionArchives({
    required String packId,
  }) async => const <RuleSubscriptionArchiveDto>[];

  @override
  Future<SubscriptionMutationResult> restoreOfficialSubscriptionArchive({
    required String packId,
    required int version,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return const SubscriptionMutationResult(snapshotVersion: 1);
  }
}

sched.Harness _seedHarness({
  OfficialSeedBootstrap? seedBootstrap,
  RulesUpdateStateStore? store,
}) => sched.Harness(
  storeOverride: store,
  seedBootstrap: seedBootstrap ?? _validSeed(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(useNetworkGateForTest);

  group('种子资产与校验', () {
    test('真实资产：304862 B / sha 80 B，封套与交付常量通过', () async {
      final result = await OfficialSeedBootstrap().loadAndValidate();
      expect(result.ok, isTrue, reason: result.errorCode);
      final pack = result.pack!;
      expect(pack.bytes.length, 304862);
      expect(kOfficialSeedJsonByteLength, 304862);
      expect(pack.parsed.id, kOfficialPackId);
      expect(pack.parsed.version, kOfficialSeedVersion);
      expect(pack.parsed.appCount, kOfficialSeedApps);
      expect(pack.parsed.ruleCount, kOfficialSeedRules);
      var scenes = 0;
      for (final app in pack.parsed.raw['apps'] as List<dynamic>) {
        scenes += ((app as Map<String, dynamic>)['scenes'] as List).length;
      }
      expect(scenes, kOfficialSeedScenes);
      final shaBytes = await defaultOfficialSeedAssetLoader(
        kOfficialSeedSha256Asset,
      );
      expect(shaBytes, isNotNull);
      expect(shaBytes!.length, kOfficialSeedSha256ByteLength);
      expect(shaBytes.length, 80);
      expect(parseOfficialSeedSha256(shaBytes), _sha256Hex(pack.bytes));
    });

    test('严格 .sha256 解析：LF/CRLF、大小写归一；多余行/文件名/非 hex 拒绝', () {
      final hex = 'a' * 64;
      expect(
        parseOfficialSeedSha256(utf8.encode('$hex  official.json\n')),
        hex,
      );
      expect(
        parseOfficialSeedSha256(utf8.encode('$hex  official.json\r\n')),
        hex,
      );
      expect(
        parseOfficialSeedSha256(utf8.encode('${'A' * 64}  official.json\n')),
        hex,
      );
      final bad = <String>[
        '$hex  official.json\nextra\n',
        '${'a' * 63}  official.json\n',
        '${'g' * 64}  official.json\n',
        '$hex  other.json\n',
        '$hex official.json\n',
      ];
      for (final text in bad) {
        expect(
          parseOfficialSeedSha256(utf8.encode(text)),
          isNull,
          reason: text,
        );
      }
      // 缺尾换行本身被接受；上面最后一条只因单空格分隔而失败（不是缺换行）。
      expect(parseOfficialSeedSha256(utf8.encode('$hex  official.json')), hex);
    });

    test('资产缺失/超大/SHA 不匹配/格式错/封套错均为 corrupt', () async {
      final json = syntheticSeedPackBytes();
      final cases = <String, OfficialSeedBootstrap>{
        'missing json': OfficialSeedBootstrap(loader: _unavailableLoader()),
        'missing sha': OfficialSeedBootstrap(
          loader: _assetsLoader(jsonBytes: json),
        ),
        'too large': _seedFor(
          List<int>.filled(kOfficialSeedMaxBytes + 1, 0x20),
        ),
        'sha mismatch': _seedFor(
          json,
          shaBytes: utf8.encode('${'0' * 64}  official.json\n'),
        ),
        'sha format': _seedFor(json, shaBytes: utf8.encode('bad\n')),
        'envelope': _seedFor(utf8.encode('{not json')),
      };
      for (final entry in cases.entries) {
        final result = await entry.value.loadAndValidate();
        expect(result.ok, isFalse, reason: entry.key);
        expect(result.errorCode, isNotEmpty, reason: entry.key);
      }
    });

    test(
      '交付常量不符在 import 前拒绝：id/version/apps/scenes/rules/checkUpdateUrl',
      () async {
        final cases = <String, List<int>>{
          'id': syntheticSeedPackBytes(id: 'other.pack'),
          'version0': syntheticSeedPackBytes(version: 0),
          'versionNext': syntheticSeedPackBytes(
            version: kOfficialSeedVersion + 1,
          ),
          'apps': syntheticSeedPackBytes(appCount: 9),
          'scenes': syntheticSeedPackBytes(sceneCount: 28),
          'rules': syntheticSeedPackBytes(ruleCount: 37),
          'checkUrl': syntheticSeedPackBytes(checkUpdateUrl: 'x.json'),
        };
        for (final entry in cases.entries) {
          final result = await _seedFor(entry.value).loadAndValidate();
          expect(result.ok, isFalse, reason: entry.key);
          expect(result.errorCode, startsWith('seed_'), reason: entry.key);
        }
      },
    );

    test('封套校验对 schema/minEngine 直接断言', () {
      final base = parseSubscriptionPack(syntheticSeedPackBytes());
      ParsedPack withSchema(int schema) => ParsedPack(
        id: base.id,
        name: base.name,
        version: base.version,
        minEngine: base.minEngine,
        appCount: base.appCount,
        ruleCount: base.ruleCount,
        checkUpdateUrl: base.checkUpdateUrl,
        raw: <String, dynamic>{...base.raw, 'schema': schema},
      );
      expect(
        validateOfficialSeedEnvelope(withSchema(1)),
        'seed_schema_mismatch',
      );
      expect(
        validateOfficialSeedEnvelope(
          ParsedPack(
            id: base.id,
            name: base.name,
            version: base.version,
            minEngine: 1,
            appCount: base.appCount,
            ruleCount: base.ruleCount,
            checkUpdateUrl: base.checkUpdateUrl,
            raw: base.raw,
          ),
        ),
        'seed_min_engine_mismatch',
      );
    });
  });

  group('种子安装 / 幂等 / 身份', () {
    test('无同意/总开关关闭仍本地安装 v4：状态同步且保留全局与开关', () async {
      NetworkGate.instance.overrideForTest(enabled: false);
      final h = _seedHarness();
      addTearDown(h.dispose);
      final initial = RulesUpdateState.defaults();
      initial.lastAttemptMs = 7;
      initial.lastSuccessMs = 8;
      initial.failureCount = 2;
      initial.nextRetryMs = 9;
      initial.lastErrorCode = 'network_error';
      initial.subscriptions[kOfficialPackId] = const SubscriptionUpdateState(
        autoUpdate: false,
        lastAttemptMs: 11,
        lastSuccessMs: 12,
        failureCount: 3,
        nextRetryMs: 13,
        lastErrorCode: 'keep_me',
      );
      await h.saveState(initial);

      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.installed);
      expect(result.version, kOfficialSeedVersion);
      expect(h.gateway.importBytes, hasLength(1));
      expect(h.gateway.importBytes.single, syntheticSeedPackBytes());
      expect(h.gateway.importDisplayNames.single, kOfficialPackDisplayName);
      expect(h.gateway.importSourceUrls.single, officialUrl);
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.fetcher.urls, isEmpty);

      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isTrue);
      expect(state.official.installed, isTrue);
      expect(state.official.firstImportPending, isFalse);
      expect(state.official.importedVersion, kOfficialSeedVersion);
      expect(state.official.lastSuccessMs, _now);
      expect(state.official.updateHistory, hasLength(1));
      expect(state.official.updateHistory.single.result, 'imported');
      expect(state.official.updateHistory.single.version, kOfficialSeedVersion);
      expect(state.official.updateHistory.single.sourceHost, '');
      expect(state.consentDecision, 'none');
      expect(state.lastAttemptMs, 7);
      expect(state.lastSuccessMs, 8);
      expect(state.failureCount, 2);
      expect(state.nextRetryMs, 9);
      expect(state.lastErrorCode, 'network_error');
      final sub = state.subscriptionFor(kOfficialPackId);
      expect(sub.autoUpdate, isFalse);
      expect(sub.lastAttemptMs, 11);
      expect(sub.failureCount, 3);
      expect(sub.lastErrorCode, 'keep_me');
    });

    test('marker 已置：alreadyDone，零 list/写/网络', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialVersion: 3);
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.alreadyDone);
      expect(h.gateway.listCalls, 0);
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.fetcher.urls, isEmpty);
      expect((await h.loadState()).official.seedBootstrapDone, isTrue);
    });

    test('已有合法官方（低/同/高、启用或停用）只 adopt 不覆盖、不重启用', () async {
      for (final version in <int>[2, 3, 5]) {
        for (final enabled in <bool>[true, false]) {
          final h = _seedHarness();
          addTearDown(h.dispose);
          await h.saveState(RulesUpdateState.defaults());
          await sched.seedOfficial(h, version: version, enabled: enabled);
          final wrapperBefore = List<int>.of(
            h.gateway.wrappers[officialFileKey]!,
          );
          final result = await h.scheduler.ensureOfficialSeedInstalled();
          expect(
            result.outcome,
            OfficialSeedBootstrapOutcome.alreadyOfficial,
            reason: 'v$version enabled=$enabled',
          );
          expect(result.version, version);
          expect(h.gateway.importBytes, isEmpty);
          expect(h.gateway.replaceBytes, isEmpty);
          expect(h.gateway.reloadCalls, 0);
          expect(h.fetcher.urls, isEmpty);
          expect(h.gateway.entries.single.version, version);
          expect(h.gateway.entries.single.enabled, enabled);
          expect(h.gateway.wrappers[officialFileKey], wrapperBefore);
          final state = await h.loadState();
          expect(state.official.seedBootstrapDone, isTrue);
          expect(state.official.installed, isTrue);
          expect(state.official.firstImportPending, isFalse);
          expect(state.official.importedVersion, version);
          expect(state.official.updateHistory, isEmpty);
          expect(state.official.lastSuccessMs, 0);
          expect(state.subscriptionFor(kOfficialPackId).autoUpdate, isTrue);
        }
      }
    });

    test('P1 冲突：合法 id 但非官方来源不覆盖/不删/不写 marker；清理后下次安装', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      h.gateway.entries.add(
        sched.entryOf(version: 2, sourceUrl: 'https://example.com/old.json'),
      );
      h.gateway.wrappers[officialFileKey] = sched.wrapperBytesFor(
        sched.officialPackBytes(2),
        sourceUrl: 'https://example.com/old.json',
      );
      final wrapperBefore = List<int>.of(h.gateway.wrappers[officialFileKey]!);
      final conflict = await h.scheduler.ensureOfficialSeedInstalled();
      expect(conflict.outcome, OfficialSeedBootstrapOutcome.conflict);
      expect(conflict.errorCode, 'official_id_source_conflict');
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.deletedIds, isEmpty);
      expect(h.gateway.wrappers[officialFileKey], wrapperBefore);
      expect(h.gateway.entries.single.version, 2);
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isFalse);
      expect(state.official.installed, isFalse);
      expect(state.official.updateHistory, isEmpty);

      // 用户删除占用者后，下次入口重试安装种子。
      h.gateway.entries.clear();
      h.gateway.wrappers.clear();
      final retry = await h.scheduler.ensureOfficialSeedInstalled();
      expect(retry.outcome, OfficialSeedBootstrapOutcome.installed);
      expect(h.gateway.importBytes, hasLength(1));
      expect((await h.loadState()).official.seedBootstrapDone, isTrue);
    });

    test('file 来源占用官方 id 同样冲突', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      h.gateway.entries.add(
        sched.entryOf(version: 1, sourceKind: 'file', sourceUrl: null),
      );
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.conflict);
      expect((await h.loadState()).official.seedBootstrapDone, isFalse);
      expect(h.gateway.deletedIds, isEmpty);
    });

    test('种子损坏：零 wrapper 写入、无 marker/installed/成功历史', () async {
      for (final seed in <OfficialSeedBootstrap>[
        OfficialSeedBootstrap(loader: _unavailableLoader()),
        _seedFor(syntheticSeedPackBytes(version: kOfficialSeedVersion + 1)),
      ]) {
        final h = _seedHarness(seedBootstrap: seed);
        addTearDown(h.dispose);
        await h.saveState(RulesUpdateState.defaults());
        final result = await h.scheduler.ensureOfficialSeedInstalled();
        expect(result.outcome, OfficialSeedBootstrapOutcome.corrupt);
        expect(h.gateway.importBytes, isEmpty);
        expect(h.gateway.deletedIds, isEmpty);
        expect(h.gateway.wrappers[officialFileKey], isNull);
        final state = await h.loadState();
        expect(state.official.seedBootstrapDone, isFalse);
        expect(state.official.installed, isFalse);
        expect(state.official.updateHistory, isEmpty);
      }
    });

    test('用户删除/停用/撤回后 marker 保持 true，下次启动不复活', () async {
      // 删除
      final h1 = _seedHarness();
      addTearDown(h1.dispose);
      await h1.saveState(RulesUpdateState.defaults());
      expect(
        (await h1.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.installed,
      );
      h1.gateway.entries.clear();
      h1.gateway.wrappers.clear();
      final again = await h1.scheduler.ensureOfficialSeedInstalled();
      expect(again.outcome, OfficialSeedBootstrapOutcome.alreadyDone);
      expect(h1.gateway.importBytes, hasLength(1));
      expect(h1.gateway.wrappers[officialFileKey], isNull);

      // 停用
      final h2 = _seedHarness();
      addTearDown(h2.dispose);
      await h2.saveState(RulesUpdateState.defaults());
      expect(
        (await h2.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.installed,
      );
      final old = h2.gateway.entries.single;
      h2.gateway.entries[0] = SubscriptionEntry(
        fileKey: old.fileKey,
        id: old.id,
        displayName: old.displayName,
        packName: old.packName,
        version: old.version,
        enabled: false,
        valid: old.valid,
        errorCode: old.errorCode,
        sourceKind: old.sourceKind,
        sourceUrl: old.sourceUrl,
        sourceFileName: old.sourceFileName,
        updateBaseUrl: old.updateBaseUrl,
        importedAtMs: old.importedAtMs,
        updatedAtMs: old.updatedAtMs,
        appCount: old.appCount,
        ruleCount: old.ruleCount,
      );
      expect(
        (await h2.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.alreadyDone,
      );
      expect(h2.gateway.entries.single.enabled, isFalse);
      expect(h2.gateway.importBytes, hasLength(1));

      // 撤回同意
      final h3 = _seedHarness();
      addTearDown(h3.dispose);
      final agreed = RulesUpdateState.defaults().withConsentAgreed(
        1000,
        kRulesFeedConsentVersion,
      );
      await h3.saveState(agreed);
      expect(
        (await h3.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.installed,
      );
      await h3.scheduler.withdrawConsent();
      expect(
        (await h3.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.alreadyDone,
      );
      expect(h3.gateway.importBytes, hasLength(1));
      final st3 = await h3.loadState();
      expect(st3.consentDecision, 'withdrawn');
      expect(st3.official.seedBootstrapDone, isTrue);
      expect(st3.official.importedVersion, kOfficialSeedVersion);
    });

    test('77-A 旧态无 marker 且 installed=true 但 wrapper 缺失：首启装种子一次', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      final legacy = RulesUpdateState.defaults();
      legacy.official.installed = true;
      legacy.official.importedVersion = 2;
      legacy.official.firstImportPending = false;
      expect(legacy.official.seedBootstrapDone, isFalse);
      await h.saveState(legacy);
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.installed);
      expect(h.gateway.importBytes, hasLength(1));
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isTrue);
      expect(state.official.importedVersion, kOfficialSeedVersion);

      // 安装后的删除不再复活。
      h.gateway.entries.clear();
      h.gateway.wrappers.clear();
      expect(
        (await h.scheduler.ensureOfficialSeedInstalled()).outcome,
        OfficialSeedBootstrapOutcome.alreadyDone,
      );
      expect(h.gateway.importBytes, hasLength(1));
    });
  });

  group('单飞 / 回滚 / 并发状态合并', () {
    test('单飞：并发两次共享同一次 list/import', () async {
      final gate = Completer<void>();
      var loaded = false;
      final json = syntheticSeedPackBytes();
      final sha = _shaFileFor(json);
      Future<List<int>?> loader(String path) async {
        if (path == kOfficialSeedJsonAsset && !loaded) {
          await gate.future;
          loaded = true;
        }
        return path == kOfficialSeedJsonAsset ? json : sha;
      }

      final h = _seedHarness(
        seedBootstrap: OfficialSeedBootstrap(loader: loader),
      );
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      final f1 = h.scheduler.ensureOfficialSeedInstalled();
      final f2 = h.scheduler.ensureOfficialSeedInstalled();
      gate.complete();
      final results = await Future.wait([f1, f2]);
      expect(
        results.every(
          (r) => r.outcome == OfficialSeedBootstrapOutcome.installed,
        ),
        isTrue,
      );
      // 一次安装：导入前一次 list、导入并 reload 后再校验一次 list。
      expect(h.gateway.listCalls, 2);
      expect(h.gateway.importBytes, hasLength(1));
    });

    test('导入失败（快照为空）→ 删除回滚 + storageError，无半写', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      h.gateway.onImport = (List<int> _) async =>
          throw const AutoSubException('invalid_rule_feature');
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.storageError);
      expect(result.errorCode, 'invalid_rule_feature');
      expect(h.gateway.deletedIds, <String>[kOfficialPackId]);
      expect(h.gateway.entries, isEmpty);
      expect(h.gateway.wrappers[officialFileKey], isNull);
      expect(h.gateway.reloadCalls, greaterThanOrEqualTo(1));
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isFalse);
      expect(state.official.installed, isFalse);
      expect(state.official.updateHistory, isEmpty);
    });

    test('导入失败（快照非空）→ 恢复逐字节旧快照，无新增合法官方', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      final snapshot = utf8.encode('{"broken":true}');
      h.gateway.wrappers[officialFileKey] = List<int>.of(snapshot);
      h.gateway.entries.add(
        SubscriptionEntry(
          fileKey: officialFileKey,
          id: null,
          displayName: '',
          packName: '',
          version: 0,
          enabled: true,
          valid: false,
          errorCode: 'invalid_json',
          sourceKind: 'link',
          sourceUrl: null,
          sourceFileName: null,
          updateBaseUrl: null,
          importedAtMs: 0,
          updatedAtMs: 0,
          appCount: 0,
          ruleCount: 0,
        ),
      );
      h.gateway.onImport = (List<int> _) async =>
          throw const AutoSubException('invalid_rule_feature');
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.storageError);
      expect(h.gateway.wrappers[officialFileKey], snapshot);
      expect(h.gateway.deletedIds, isEmpty);
      expect(
        h.gateway.entries.where((e) => e.valid && e.id == kOfficialPackId),
        isEmpty,
      );
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isFalse);
      expect(state.official.installed, isFalse);
      expect(state.official.updateHistory, isEmpty);
    });

    test('reload 失败 → 删除回滚；list 校验不符 → 回滚', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      h.gateway.reloadErrorOnce = const AutoSubException('storage_error');
      final first = await h.scheduler.ensureOfficialSeedInstalled();
      expect(first.outcome, OfficialSeedBootstrapOutcome.storageError);
      expect(h.gateway.deletedIds, <String>[kOfficialPackId]);
      expect(h.gateway.wrappers[officialFileKey], isNull);
      expect(h.gateway.entries, isEmpty);
      expect((await h.loadState()).official.seedBootstrapDone, isFalse);

      // 校验失败：import 后重列看不到官方 fileKey/版本。
      final h2 = _seedHarness();
      addTearDown(h2.dispose);
      await h2.saveState(RulesUpdateState.defaults());
      var hookFired = false;
      h2.gateway.onReloadHook = () async {
        if (hookFired) return;
        hookFired = true;
        h2.gateway.entries.clear();
        h2.gateway.wrappers.remove(officialFileKey);
      };
      final second = await h2.scheduler.ensureOfficialSeedInstalled();
      expect(second.outcome, OfficialSeedBootstrapOutcome.storageError);
      expect(second.errorCode, 'seed_verify_failed');
      expect(h2.gateway.deletedIds, contains(kOfficialPackId));
      expect((await h2.loadState()).official.seedBootstrapDone, isFalse);
    });

    test('store.save 抛错：内存/磁盘保持旧值且回滚 wrapper', () async {
      final store = _ThrowingSaveStore(RulesUpdateState.defaults());
      final h = _seedHarness(store: store);
      addTearDown(h.dispose);
      final result = await h.scheduler.ensureOfficialSeedInstalled();
      expect(result.outcome, OfficialSeedBootstrapOutcome.storageError);
      expect(result.errorCode, 'save_failed');
      final mem = h.scheduler.state!;
      expect(mem.official.seedBootstrapDone, isFalse);
      expect(mem.official.installed, isFalse);
      expect(mem.official.updateHistory, isEmpty);
      expect(store.initial.official.seedBootstrapDone, isFalse);
      expect(h.gateway.entries, isEmpty);
      expect(h.gateway.wrappers[officialFileKey], isNull);
      expect(h.gateway.deletedIds, <String>[kOfficialPackId]);
    });

    test(
      '导入中 withdraw/setAutoUpdate/setSubscriptionAutoUpdate 保留最新状态',
      () async {
        final h = _seedHarness();
        addTearDown(h.dispose);
        final initial = RulesUpdateState.defaults();
        await h.saveState(initial);
        final entered = Completer<void>();
        final release = Completer<void>();
        h.gateway.onImport = (List<int> _) async {
          entered.complete();
          await release.future;
        };
        final future = h.scheduler.ensureOfficialSeedInstalled();
        await entered.future;
        await h.scheduler.withdrawConsent();
        await h.scheduler.setAutoUpdate(false);
        await h.scheduler.setSubscriptionAutoUpdate(kOfficialPackId, false);
        release.complete();
        final result = await future;
        expect(result.outcome, OfficialSeedBootstrapOutcome.installed);
        final state = await h.loadState();
        expect(state.consentDecision, 'withdrawn');
        expect(state.consentGeneration, 1);
        expect(state.autoUpdate, isFalse);
        expect(state.subscriptionFor(kOfficialPackId).autoUpdate, isFalse);
        expect(state.official.seedBootstrapDone, isTrue);
        expect(state.official.installed, isTrue);
        expect(state.official.importedVersion, kOfficialSeedVersion);
      },
    );

    test('导入中 acceptConsent 保留同意不丢', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      final entered = Completer<void>();
      final release = Completer<void>();
      h.gateway.onImport = (List<int> _) async {
        entered.complete();
        await release.future;
      };
      final future = h.scheduler.ensureOfficialSeedInstalled();
      await entered.future;
      await h.scheduler.acceptConsent(triggerImport: false);
      release.complete();
      await future;
      final state = await h.loadState();
      expect(state.consentDecision, 'agreed');
      expect(state.consentGeneration, 1);
      expect(state.official.seedBootstrapDone, isTrue);
      expect(state.official.installed, isTrue);
      expect(state.official.firstImportPending, isFalse);
    });
  });

  group('busy fail-closed 与种子后网络路径', () {
    test('其它操作占用时：种子返回 busy、runDue 0、checkOfficial busy，不写状态', () async {
      final gateway = GatedArchiveGateway();
      final store = _MemStore(
        RulesUpdateState.defaults().withConsentAgreed(
          1000,
          kRulesFeedConsentVersion,
        ),
      );
      final fetcher = sched.FakeFetcher();
      final scheduler = RulesFeedScheduler(
        gateway: gateway,
        store: store,
        fetcher: fetcher,
        nowMsProvider: () async => _now,
        seedBootstrap: _validSeed(),
      );
      final restore = scheduler.restoreOfficialArchive(
        archiveGateway: gateway,
        version: 2,
      );
      await gateway.entered.future;
      expect(scheduler.isBusy, isTrue);
      final seedResult = await scheduler.ensureOfficialSeedInstalled();
      expect(seedResult.outcome, OfficialSeedBootstrapOutcome.busy);
      expect(await scheduler.runDue(), 0);
      expect((await scheduler.checkOfficial()).outcome, 'busy');
      expect(fetcher.urls, isEmpty);
      expect(gateway.importBytes, isEmpty);
      expect(store.disk.official.seedBootstrapDone, isFalse);
      gateway.release.complete();
      await restore;
    });

    test('种子 corrupt 不误报 busy：checkOfficial 继续既有网络导入远端', () async {
      final h = sched.Harness(
        seedBootstrap: OfficialSeedBootstrap(loader: _unavailableLoader()),
      );
      addTearDown(h.dispose);
      await h.seedAgreed(seedBootstrapDone: false);
      h.allMirrors(sched.officialPackBytes(4));
      final result = await h.scheduler.checkOfficial();
      expect(result.outcome, 'imported');
      expect(result.version, 4);
      expect(h.gateway.importBytes, hasLength(1));
      expect(h.fetcher.urls, kOfficialFeedUrls);
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isTrue);
      expect(state.official.installed, isTrue);
      expect(state.official.importedVersion, 4);
    });

    test('种子 storageError 不误报 busy：checkOfficial 继续既有 preflight', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(
        RulesUpdateState.defaults().withConsentDeclined(
          1000,
          kRulesFeedConsentVersion,
        ),
      );
      h.gateway.listError = const AutoSubException('storage_error');
      final result = await h.scheduler.checkOfficial();
      expect(result.outcome, 'not_agreed');
      expect(result.outcome, isNot('busy'));
      expect(h.fetcher.urls, isEmpty);
      expect((await h.loadState()).official.seedBootstrapDone, isFalse);
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);
    });

    test('种子成功后 checkOfficial 同次流程：远端更高版本更新、归档由既有 replace 负责', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.seedAgreed(seedBootstrapDone: false);
      final nextVersion = kOfficialSeedVersion + 1;
      h.allMirrors(sched.officialPackBytes(nextVersion));
      final result = await h.scheduler.checkOfficial();
      expect(result.outcome, 'updated');
      expect(result.version, nextVersion);
      expect(h.gateway.importBytes, hasLength(1)); // 种子 v4
      expect(h.gateway.replaceBytes, hasLength(1)); // 远端 v5
      final state = await h.loadState();
      expect(state.official.seedBootstrapDone, isTrue);
      expect(state.official.importedVersion, nextVersion);
      expect(
        state.official.updateHistory.map((e) => e.result).toList(),
        <String>['imported', 'updated'],
      );
    });

    test('runDue：离线+已同意+到期 → 种子 v4 + 4 镜像失败退避；随后未到期 0 请求', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.seedAgreed(seedBootstrapDone: false);
      final processed = await h.scheduler.runDue();
      expect(processed, 1);
      expect(h.fetcher.urls, kOfficialFeedUrls);
      final state = await h.loadState();
      expect(state.official.installed, isTrue);
      expect(state.official.importedVersion, kOfficialSeedVersion);
      expect(state.failureCount, 1);
      expect(state.lastErrorCode, 'official_mirrors_unreachable');
      expect(state.nextRetryMs, _now + rulesFeedBackoffMs(1));
      expect(state.official.updateHistory.last.result, 'failed');

      final before = h.fetcher.urls.length;
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls.length, before);
    });

    test('runDue：离线/未同意、拒绝、撤回、总开关关、autoUpdate 关、退避/近期成功 → 0 请求', () async {
      // 未同意 + 离线
      final h1 = _seedHarness();
      addTearDown(h1.dispose);
      await h1.saveState(RulesUpdateState.defaults());
      expect(await h1.scheduler.runDue(), 0);
      expect(h1.fetcher.urls, isEmpty);
      expect((await h1.loadState()).official.installed, isTrue); // 种子仍安装

      // 拒绝
      final h2 = _seedHarness();
      addTearDown(h2.dispose);
      await h2.saveState(
        RulesUpdateState.defaults().withConsentDeclined(
          1000,
          kRulesFeedConsentVersion,
        ),
      );
      expect(await h2.scheduler.runDue(), 0);
      expect(h2.fetcher.urls, isEmpty);

      // 撤回
      final h3 = _seedHarness();
      addTearDown(h3.dispose);
      await h3.saveState(
        RulesUpdateState.defaults()
            .withConsentAgreed(1000, kRulesFeedConsentVersion)
            .withConsentWithdrawn(2000),
      );
      expect(await h3.scheduler.runDue(), 0);
      expect(h3.fetcher.urls, isEmpty);

      // 总开关关闭
      final h4 = _seedHarness();
      addTearDown(h4.dispose);
      await h4.seedAgreed(seedBootstrapDone: true, officialInstalled: true);
      await sched.seedOfficial(h4, version: 3);
      NetworkGate.instance.overrideForTest(enabled: false);
      expect(await h4.scheduler.runDue(), 0);
      expect(h4.fetcher.urls, isEmpty);

      // autoUpdate 关
      NetworkGate.instance.overrideForTest(enabled: true);
      final h5 = _seedHarness();
      addTearDown(h5.dispose);
      await h5.seedAgreed(
        seedBootstrapDone: true,
        officialInstalled: true,
        officialVersion: 3,
        autoUpdate: false,
      );
      await sched.seedOfficial(h5, version: 3);
      expect(await h5.scheduler.runDue(), 0);
      expect(h5.fetcher.urls, isEmpty);

      // 近期成功（<24h）
      final h6 = _seedHarness();
      addTearDown(h6.dispose);
      await h6.seedAgreed(
        seedBootstrapDone: true,
        officialInstalled: true,
        officialVersion: 3,
        lastAttemptMs: _now - 1000,
        lastSuccessMs: _now - 1000,
      );
      await sched.seedOfficial(h6, version: 3);
      expect(await h6.scheduler.runDue(), 0);
      expect(h6.fetcher.urls, isEmpty);

      // 退避未到点
      final h7 = _seedHarness();
      addTearDown(h7.dispose);
      await h7.seedAgreed(
        seedBootstrapDone: true,
        officialInstalled: true,
        officialVersion: 3,
        failureCount: 1,
        nextRetryMs: _now + 60 * 60 * 1000,
        lastErrorCode: 'network_error',
      );
      await sched.seedOfficial(h7, version: 3);
      expect(await h7.scheduler.runDue(), 0);
      expect(h7.fetcher.urls, isEmpty);
    });

    test('种子成功后 runDue：在线且 due → 4 镜像检查，v5 前进 / 同版 up_to_date', () async {
      final h1 = _seedHarness();
      addTearDown(h1.dispose);
      await h1.seedAgreed(seedBootstrapDone: false);
      final nextVersion = kOfficialSeedVersion + 1;
      h1.allMirrors(sched.officialPackBytes(nextVersion));
      expect(await h1.scheduler.runDue(), 1);
      expect(h1.fetcher.urls, kOfficialFeedUrls);
      expect(h1.gateway.importBytes, hasLength(1)); // 种子 v4
      expect(h1.gateway.replaceBytes, hasLength(1)); // v5
      final st1 = await h1.loadState();
      expect(st1.official.importedVersion, nextVersion);
      expect(st1.official.updateHistory.last.result, 'updated');
      expect(st1.failureCount, 0);

      final h2 = _seedHarness();
      addTearDown(h2.dispose);
      await h2.seedAgreed(seedBootstrapDone: false);
      h2.allMirrors(syntheticSeedPackBytes());
      expect(await h2.scheduler.runDue(), 1);
      expect(h2.fetcher.urls, kOfficialFeedUrls);
      expect(h2.gateway.replaceBytes, isEmpty);
      final st2 = await h2.loadState();
      expect(st2.official.importedVersion, kOfficialSeedVersion);
      expect(st2.official.updateHistory.last.result, 'up_to_date');
    });

    test('acceptConsent(triggerImport:true)：离线尝试 4 镜像失败但本地种子已装', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      await h.saveState(RulesUpdateState.defaults());
      final state = await h.scheduler.acceptConsent(triggerImport: true);
      expect(state.consentDecision, 'agreed');
      expect(h.fetcher.urls, kOfficialFeedUrls);
      expect(h.gateway.importBytes, hasLength(1)); // 种子
      final after = await h.loadState();
      expect(after.official.installed, isTrue);
      expect(after.official.importedVersion, kOfficialSeedVersion);
      expect(after.failureCount, 1);
      expect(after.lastErrorCode, 'official_mirrors_unreachable');
      expect(after.official.updateHistory.last.result, 'failed');
    });

    test('acceptConsent 忽略 autoUpdate/退避：在线立即拉取并前进', () async {
      final h = _seedHarness();
      addTearDown(h.dispose);
      final initial = RulesUpdateState.defaults();
      initial.official.seedBootstrapDone = true;
      initial.official.installed = true;
      initial.official.importedVersion = 3;
      initial.autoUpdate = false;
      initial.failureCount = 3;
      initial.nextRetryMs = _now + 24 * 60 * 60 * 1000;
      await h.saveState(initial);
      await sched.seedOfficial(h, version: 3);
      h.allMirrors(sched.officialPackBytes(4));
      final result = await h.scheduler.acceptConsent(triggerImport: true);
      expect(result.consentDecision, 'agreed');
      expect(h.fetcher.urls, kOfficialFeedUrls);
      expect(h.gateway.replaceBytes, hasLength(1));
      final state = await h.loadState();
      expect(state.official.importedVersion, 4);
      expect(state.official.updateHistory.last.result, 'updated');
      expect(state.failureCount, 0);
      expect(state.lastErrorCode, '');
    });
  });
}
