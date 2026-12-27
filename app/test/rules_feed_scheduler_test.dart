// 官方规则多镜像链与自动更新调度测试（77-A，纯 Dart 假实现，合成数据）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_feed_scheduler.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

import 'support/network_gate_test_support.dart';

List<int> officialV2PackBytes(int version, {String name = 'Official Rules'}) =>
    utf8.encode(
      jsonEncode(<String, dynamic>{
        'schema': 2,
        'id': kOfficialPackId,
        'name': name,
        'version': version,
        'minEngine': 2,
        'apps': <Map<String, dynamic>>[
          <String, dynamic>{
            'packageNames': <String>['com.eg.android.AlipayGphone'],
            'scenes': <Map<String, dynamic>>[
              <String, dynamic>{'id': 'alipay.pay_success', 'name': '支付成功'},
            ],
            'rules': <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'alipay.a11y.pay_success',
                'name': '支付成功',
                'mode': 'a11y',
                'scene': 'alipay.pay_success',
                'when': <String, dynamic>{
                  'all': <Map<String, dynamic>>[
                    <String, dynamic>{
                      'source': 'a11y.texts',
                      'op': 'contains',
                      'text': '支付成功',
                    },
                  ],
                },
                'steps': <Map<String, dynamic>>[
                  <String, dynamic>{
                    'op': 'extract',
                    'as': 'amount',
                    'source': 'a11y.texts',
                    'kind': 'builtinMoney',
                    'required': true,
                  },
                ],
                'emit': <String, dynamic>{
                  'type': 'expense',
                  'amount': '{amount}',
                  'pageKind': 'PaySuccess',
                  'sourcePolicy': 'default',
                },
              },
            ],
          },
        ],
      }),
    );

List<int> officialPackBytes(int version, {String name = 'Official Rules'}) =>
    officialV2PackBytes(version, name: name);

List<int> wrapperBytesFor(
  List<int> packBytes, {
  String sourceUrl = officialUrl,
  bool enabled = true,
  String sourceKind = 'link',
}) {
  final parsed = parseSubscriptionPack(packBytes);
  return utf8.encode(
    jsonEncode(<String, dynamic>{
      'storageVersion': 1,
      'enabled': enabled,
      'sourceKind': sourceKind,
      'sourceUrl': sourceUrl,
      'pack': parsed.raw,
      'packSha256': packSha256Of(parsed.raw),
    }),
  );
}

SubscriptionEntry entryOf({
  String? fileKey,
  String? id = kOfficialPackId,
  int version = 1,
  bool enabled = true,
  bool valid = true,
  String? sourceUrl = officialUrl,
  String sourceKind = 'link',
}) {
  final parsed = parseSubscriptionPack(officialPackBytes(version));
  return SubscriptionEntry(
    fileKey: fileKey ?? officialFileKey,
    id: id,
    displayName: id == kOfficialPackId ? kOfficialPackDisplayName : '第三方规则',
    packName: parsed.name,
    version: version,
    enabled: enabled,
    valid: valid,
    errorCode: null,
    sourceKind: sourceKind,
    sourceUrl: sourceUrl,
    sourceFileName: null,
    updateBaseUrl: null,
    importedAtMs: 1,
    updatedAtMs: 1,
    appCount: 1,
    ruleCount: 1,
  );
}

class FakeFetcher implements SubscriptionFetcher {
  final Map<String, FetchedBytes> responses = <String, FetchedBytes>{};
  final List<String> urls = <String>[];
  Future<FetchedBytes> Function(String url)? onFetch;

  @override
  Future<FetchedBytes> fetch(String url) async {
    urls.add(url);
    final hook = onFetch;
    if (hook != null) return hook(url);
    return responses[url] ?? const FetchedBytes(errorCode: 'network_error');
  }
}

class FakeOfficialGateway implements OfficialRulesGateway {
  final List<SubscriptionEntry> entries = <SubscriptionEntry>[];
  final Map<String, List<int>> wrappers = <String, List<int>>{};
  final List<List<int>> importBytes = <List<int>>[];
  final List<String> importDisplayNames = <String>[];
  final List<String> importSourceUrls = <String>[];
  final List<List<int>> replaceBytes = <List<int>>[];
  final List<String> deletedIds = <String>[];
  final List<String> writtenWrapperKeys = <String>[];
  final List<SubscriptionEntry> updatedEntries = <SubscriptionEntry>[];
  int listCalls = 0;
  int reloadCalls = 0;
  Object? listError;
  SubscriptionUpdateResult updateResult =
      const SubscriptionUpdateResult.upToDate();

  Future<void> Function(List<int> bytes)? onImport;
  Future<void> Function(List<int> bytes)? onReplace;
  Future<void> Function()? onReloadHook;
  Object? reloadErrorOnce;
  Future<SubscriptionUpdateResult> Function(
    SubscriptionEntry entry,
    AnchorConfirm confirmAnchor,
  )?
  onUpdate;

  @override
  Future<List<SubscriptionEntry>> listSubscriptions() async {
    listCalls++;
    if (listError != null) throw listError!;
    return List<SubscriptionEntry>.of(entries);
  }

  @override
  Future<PickedFile> pickFile() async => const PickedFile();

  @override
  Future<ParsedPack> fetchLinkPack(String url) async =>
      throw const AutoSubException('network_error');

  @override
  Future<SubscriptionMutationResult> importPack({
    required List<int> packBytes,
    String? displayName,
    required String sourceKind,
    String? sourceUrl,
    String? sourceFileName,
    required bool forceUpdate,
  }) async => const SubscriptionMutationResult();

  @override
  Future<SubscriptionMutationResult> renameSubscription({
    required String id,
    required String displayName,
  }) async => const SubscriptionMutationResult();

  @override
  Future<SubscriptionMutationResult> setSubscriptionEnabled({
    required String id,
    required bool enabled,
  }) async => const SubscriptionMutationResult();

  @override
  Future<SubscriptionMutationResult> deleteSubscription({
    required String id,
  }) async => const SubscriptionMutationResult();

  @override
  Future<SubscriptionMutationResult> deleteCorruptSubscription({
    required String fileKey,
  }) async => const SubscriptionMutationResult();

  @override
  Future<SubscriptionUpdateResult> updateSubscription(
    SubscriptionEntry entry, {
    required AnchorConfirm confirmAnchor,
  }) async {
    updatedEntries.add(entry);
    final hook = onUpdate;
    if (hook != null) return hook(entry, confirmAnchor);
    return updateResult;
  }

  @override
  Future<void> importOfficialPack({
    required List<int> packBytes,
    required String displayName,
    required String sourceUrl,
  }) async {
    importBytes.add(packBytes);
    importDisplayNames.add(displayName);
    importSourceUrls.add(sourceUrl);
    final hook = onImport;
    if (hook != null) await hook(packBytes);
    final parsed = parseSubscriptionPack(packBytes);
    final fileKey = officialFileKey;
    entries.removeWhere((SubscriptionEntry e) => e.id == kOfficialPackId);
    entries.add(entryOf(version: parsed.version));
    wrappers[fileKey] = wrapperBytesFor(packBytes, sourceUrl: sourceUrl);
  }

  @override
  Future<void> replaceOfficialPack(List<int> packBytes) async {
    replaceBytes.add(packBytes);
    final hook = onReplace;
    if (hook != null) await hook(packBytes);
    final parsed = parseSubscriptionPack(packBytes);
    final idx = entries.indexWhere(
      (SubscriptionEntry e) => e.id == kOfficialPackId,
    );
    if (idx >= 0) {
      final old = entries[idx];
      entries[idx] = SubscriptionEntry(
        fileKey: old.fileKey,
        id: old.id,
        displayName: old.displayName,
        packName: parsed.name,
        version: parsed.version,
        enabled: old.enabled,
        valid: old.valid,
        errorCode: old.errorCode,
        sourceKind: old.sourceKind,
        sourceUrl: old.sourceUrl,
        sourceFileName: old.sourceFileName,
        updateBaseUrl: old.updateBaseUrl,
        importedAtMs: old.importedAtMs,
        updatedAtMs: old.importedAtMs + 1,
        appCount: parsed.appCount,
        ruleCount: parsed.ruleCount,
      );
      wrappers[old.fileKey] = wrapperBytesFor(
        packBytes,
        sourceUrl: old.sourceUrl ?? officialUrl,
        enabled: old.enabled,
      );
    }
  }

  @override
  Future<void> deleteOfficialSubscription(String id) async {
    deletedIds.add(id);
    final idx = entries.indexWhere((SubscriptionEntry e) => e.id == id);
    if (idx >= 0) {
      final fileKey = entries[idx].fileKey;
      entries.removeAt(idx);
      wrappers.remove(fileKey);
    }
  }

  @override
  Future<SubscriptionMutationResult> reloadOfficialState() async {
    reloadCalls++;
    final err = reloadErrorOnce;
    if (err != null) {
      reloadErrorOnce = null;
      throw err;
    }
    final hook = onReloadHook;
    if (hook != null) await hook();
    return const SubscriptionMutationResult(
      snapshotVersion: 1,
      warnings: <String>[],
    );
  }

  @override
  Future<List<int>?> readSubscriptionWrapperBytes(String fileKey) async {
    final bytes = wrappers[fileKey];
    return bytes == null ? null : List<int>.of(bytes);
  }

  @override
  Future<void> writeSubscriptionWrapperBytes(
    String fileKey,
    List<int> bytes,
  ) async {
    writtenWrapperKeys.add(fileKey);
    wrappers[fileKey] = List<int>.of(bytes);
  }
}

class Harness {
  Harness({
    RulesUpdateStateStore? storeOverride,
    OfficialSeedBootstrap? seedBootstrap,
  }) {
    dir = Directory.systemTemp.createTempSync('rstar-scheduler-test-');
    path = '${dir.path}${Platform.pathSeparator}$kRulesUpdateStateFileName';
    store =
        storeOverride ??
        RulesUpdateStateStore(filePathProvider: () async => path);
    scheduler = RulesFeedScheduler(
      gateway: gateway,
      store: store,
      fetcher: fetcher,
      nowMsProvider: () async => now,
      delay: (Duration d) async => delays.add(d),
      seedBootstrap:
          seedBootstrap ??
          OfficialSeedBootstrap(loader: (String _) async => null),
    );
  }

  late final Directory dir;
  late final String path;
  late final RulesUpdateStateStore store;
  final FakeOfficialGateway gateway = FakeOfficialGateway();
  final FakeFetcher fetcher = FakeFetcher();
  final List<Duration> delays = <Duration>[];
  late final RulesFeedScheduler scheduler;
  int now = 1700000000000;

  void dispose() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }

  void allMirrors(List<int> bytes) {
    for (final url in kOfficialFeedUrls) {
      fetcher.responses[url] = FetchedBytes(status: 200, bytes: bytes);
    }
  }

  void mirror(int index, FetchedBytes result) {
    fetcher.responses[kOfficialFeedUrls[index]] = result;
  }

  Future<void> saveState(RulesUpdateState state) => store.save(state);

  Future<RulesUpdateState> loadState() async => (await store.load()).state;

  Future<RulesUpdateState> seedAgreed({
    bool officialInstalled = false,
    int officialVersion = 0,
    bool seedBootstrapDone = true,
    bool officialAutoUpdate = true,
    bool autoUpdate = true,
    int failureCount = 0,
    int nextRetryMs = 0,
    String lastErrorCode = '',
    int lastAttemptMs = 0,
    int lastSuccessMs = 0,
  }) async {
    final s = RulesUpdateState.defaults().withConsentAgreed(
      1000,
      kRulesFeedConsentVersion,
    );
    s.autoUpdate = autoUpdate;
    s.official.installed = officialInstalled;
    s.official.importedVersion = officialVersion;
    s.official.firstImportPending = !officialInstalled;
    s.official.seedBootstrapDone = seedBootstrapDone;
    s.failureCount = failureCount;
    s.nextRetryMs = nextRetryMs;
    s.lastErrorCode = lastErrorCode;
    s.lastAttemptMs = lastAttemptMs;
    s.lastSuccessMs = lastSuccessMs;
    s.subscriptions[kOfficialPackId] = SubscriptionUpdateState(
      autoUpdate: officialAutoUpdate,
      lastAttemptMs: lastAttemptMs,
      lastSuccessMs: lastSuccessMs,
      failureCount: failureCount,
      nextRetryMs: nextRetryMs,
      lastErrorCode: lastErrorCode,
    );
    await saveState(s);
    return s;
  }
}

class _GatedLoadStore extends RulesUpdateStateStore {
  _GatedLoadStore(this.initial);

  final RulesUpdateState initial;
  final Completer<void> gate = Completer<void>();
  int loadCalls = 0;

  @override
  Future<String> stateFilePath() async => 'memory://gated-load.json';

  @override
  Future<RulesUpdateLoadResult> load() async {
    loadCalls++;
    await gate.future;
    return RulesUpdateLoadResult(state: initial.copy());
  }

  @override
  Future<void> save(RulesUpdateState next) async {}
}

Future<void> seedOfficial(
  Harness h, {
  int version = 1,
  bool enabled = true,
  String sourceUrl = officialUrl,
  String sourceKind = 'link',
}) async {
  final bytes = officialPackBytes(version);
  h.gateway.entries.add(
    entryOf(
      version: version,
      enabled: enabled,
      sourceUrl: sourceUrl,
      sourceKind: sourceKind,
    ),
  );
  h.gateway.wrappers[officialFileKey] = wrapperBytesFor(
    bytes,
    sourceUrl: sourceUrl,
    enabled: enabled,
    sourceKind: sourceKind,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(useNetworkGateForTest);

  group('调度纯函数', () {
    test('错峰 fnv1a32/24h/退避 1h→4h→12h→24h/不可重试', () {
      expect(fnv1a32('rstar.official'), fnv1a32('rstar.official'));
      expect(
        rulesFeedStaggerMs('rstar.official'),
        lessThan(kRulesFeedStaggerSpanMs),
      );
      expect(rulesFeedStaggerMs('rstar.official'), greaterThanOrEqualTo(0));
      expect(rulesFeedBackoffMs(0), 0);
      expect(rulesFeedBackoffMs(1), 60 * 60 * 1000);
      expect(rulesFeedBackoffMs(2), 4 * 60 * 60 * 1000);
      expect(rulesFeedBackoffMs(3), 12 * 60 * 60 * 1000);
      expect(rulesFeedBackoffMs(4), 24 * 60 * 60 * 1000);
      expect(rulesFeedBackoffMs(5), 24 * 60 * 60 * 1000);
      expect(
        rulesFeedNormalNextMs(1000, 'rstar.official'),
        1000 + kRulesFeedPeriodMs + rulesFeedStaggerMs('rstar.official'),
      );
      expect(rulesFeedErrorRetryable('min_engine_too_new'), isFalse);
      expect(rulesFeedErrorRetryable('unsupported_schema'), isFalse);
      expect(rulesFeedErrorRetryable('network_error'), isTrue);
      expect(rulesFeedErrorRetryable('official_mirror_inconsistent'), isTrue);
    });

    test('nextDueMs/isDue：首次待导入优先、24h+错峰、退避取晚、不可重试、时钟回拨', () {
      final now = 5000000000;
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: 0,
          lastSuccessMs: 0,
          failureCount: 0,
          nextRetryMs: 0,
          firstImportPending: true,
        ),
        0,
      );
      expect(
        rulesFeedIsDue(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: 0,
          lastSuccessMs: 0,
          failureCount: 0,
          nextRetryMs: 0,
          firstImportPending: true,
        ),
        isTrue,
      );
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: now - 10,
          lastSuccessMs: 0,
          failureCount: 1,
          nextRetryMs: now + 1000,
          firstImportPending: true,
        ),
        now + 1000,
      );
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: now - 10,
          lastSuccessMs: 0,
          failureCount: 1,
          nextRetryMs: 0,
          firstImportPending: true,
        ),
        kRulesFeedNeverDueMs,
      );
      final normal = rulesFeedNormalNextMs(now - 1000000, 'rstar.official');
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: now - 1000000,
          lastSuccessMs: now - 1000000,
          failureCount: 0,
          nextRetryMs: 0,
        ),
        normal,
      );
      expect(
        rulesFeedIsDue(
          packId: 'rstar.official',
          nowMs: normal - 1,
          lastAttemptMs: now - 1000000,
          lastSuccessMs: now - 1000000,
          failureCount: 0,
          nextRetryMs: 0,
        ),
        isFalse,
      );
      expect(
        rulesFeedIsDue(
          packId: 'rstar.official',
          nowMs: normal,
          lastAttemptMs: now - 1000000,
          lastSuccessMs: now - 1000000,
          failureCount: 0,
          nextRetryMs: 0,
        ),
        isTrue,
      );
      // 退避晚于正常周期时取较晚者。
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: now,
          lastAttemptMs: now - 1000000,
          lastSuccessMs: now - 1000000,
          failureCount: 2,
          nextRetryMs: now + 999999999,
        ),
        now + 999999999,
      );
      // 时钟回拨：按 now 重新起算，不卡在未来。
      final rollback = rulesFeedNextDueMs(
        packId: 'rstar.official',
        nowMs: 1000,
        lastAttemptMs: 999999,
        lastSuccessMs: 999999,
        failureCount: 2,
        nextRetryMs: 999999 + 4 * 60 * 60 * 1000,
      );
      expect(
        rollback,
        lessThanOrEqualTo(
          1000 + rulesFeedStaggerMs('rstar.official') + kRulesFeedPeriodMs,
        ),
      );
      expect(
        rulesFeedNextDueMs(
          packId: 'rstar.official',
          nowMs: 1000,
          lastAttemptMs: 999999,
          lastSuccessMs: 0,
          failureCount: 2,
          nextRetryMs: 999999 + 4 * 60 * 60 * 1000,
          firstImportPending: true,
        ),
        1000 + rulesFeedBackoffMs(2),
      );
    });
  });

  group('官方多镜像链', () {
    test(
      '四条全成功取最高合法版本，sourceHost/visitedHosts 分字段，sourceUrl 写 canonical',
      () async {
        final parsed = parseSubscriptionPack(officialV2PackBytes(3));
        expect(parsed.raw['schema'], 2);
        expect(parsed.minEngine, 2);
        final h = Harness();
        addTearDown(h.dispose);
        await h.seedAgreed();
        h.mirror(0, FetchedBytes(status: 200, bytes: officialPackBytes(1)));
        h.mirror(1, FetchedBytes(status: 200, bytes: officialPackBytes(2)));
        h.mirror(2, FetchedBytes(status: 200, bytes: officialPackBytes(3)));
        h.mirror(3, FetchedBytes(status: 200, bytes: officialPackBytes(2)));
        final result = await h.scheduler.checkOfficial(manual: true);
        expect(result.outcome, 'imported');
        expect(result.version, 3);
        expect(result.sourceHost, 'raw.githubusercontent.com');
        expect(result.visitedHosts, <String>[
          'cdn.jsdelivr.net',
          'cdn.jsdmirror.com',
          'raw.githubusercontent.com',
          'gh-proxy.com',
        ]);
        expect(h.fetcher.urls, kOfficialFeedUrls);
        expect(h.gateway.importBytes, hasLength(1));
        expect(h.gateway.importBytes.single, officialPackBytes(3));
        expect(h.gateway.importDisplayNames.single, kOfficialPackDisplayName);
        expect(h.gateway.importSourceUrls.single, officialUrl);
        final state = await h.loadState();
        expect(state.official.installed, isTrue);
        expect(state.official.firstImportPending, isFalse);
        expect(state.official.importedVersion, 3);
        expect(state.official.lastSuccessMs, h.now);
        expect(state.failureCount, 0);
        expect(state.lastErrorCode, '');
        expect(
          state.nextRetryMs,
          rulesFeedNormalNextMs(h.now, kOfficialPackId),
        );
        final latest = state.official.updateHistory.last;
        expect(latest.result, 'imported');
        expect(latest.version, 3);
        expect(latest.errorCode, '');
        expect(latest.sourceHost, 'raw.githubusercontent.com');
        expect(latest.visitedHosts, result.visitedHosts);
        expect(state.subscriptionFor(kOfficialPackId).autoUpdate, isTrue);
        expect(state.subscriptionFor(kOfficialPackId).lastSuccessMs, h.now);
      },
    );

    test('主镜像超时/4xx/5xx/非法 JSON/超 1 MiB/校验失败均回退下一镜像', () async {
      final failures = <String, FetchedBytes>{
        'timeout': const FetchedBytes(errorCode: 'timeout'),
        '4xx': const FetchedBytes(status: 404),
        '5xx': const FetchedBytes(status: 503),
        'invalid_json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{not json'),
        ),
        'oversize': FetchedBytes(
          status: 200,
          bytes: List<int>.filled(kMaxPackBytes + 1, 0x20),
        ),
        'validation': FetchedBytes(
          status: 200,
          bytes: utf8.encode(jsonEncode(<String, dynamic>{'schema': 2})),
        ),
      };
      for (final entry in failures.entries) {
        final h = Harness();
        addTearDown(h.dispose);
        await h.seedAgreed();
        h.mirror(0, entry.value);
        h.mirror(1, FetchedBytes(status: 200, bytes: officialPackBytes(4)));
        final result = await h.scheduler.checkOfficial(manual: true);
        expect(result.outcome, 'imported', reason: entry.key);
        expect(result.sourceHost, 'cdn.jsdmirror.com', reason: entry.key);
        expect(result.visitedHosts.take(2), <String>[
          'cdn.jsdelivr.net',
          'cdn.jsdmirror.com',
        ], reason: entry.key);
        final state = await h.loadState();
        expect(state.official.importedVersion, 4, reason: entry.key);
      }
    });

    test('全部失败保留 last-good（不替换/零历史外写），记录失败与退避', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialVersion: 5);
      await seedOfficial(h, version: 5, enabled: false);
      final originalWrapper = List<int>.of(
        h.gateway.wrappers[officialFileKey]!,
      );
      for (final url in kOfficialFeedUrls) {
        h.fetcher.responses[url] = const FetchedBytes(errorCode: 'timeout');
      }
      h.now = 1700000005000;
      final result = await h.scheduler.checkOfficial(manual: true);
      expect(result.outcome, 'failed');
      expect(result.errorCode, 'official_mirrors_unreachable');
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.deletedIds, isEmpty);
      expect(h.gateway.wrappers[officialFileKey], originalWrapper);
      expect(h.gateway.entries.single.enabled, isFalse);
      expect(h.gateway.entries.single.version, 5);
      final state = await h.loadState();
      expect(state.official.installed, isTrue);
      expect(state.official.importedVersion, 5);
      expect(state.failureCount, 1);
      expect(state.lastErrorCode, 'official_mirrors_unreachable');
      expect(state.lastAttemptMs, h.now);
      expect(state.nextRetryMs, h.now + rulesFeedBackoffMs(1));
      final latest = state.official.updateHistory.last;
      expect(latest.result, 'failed');
      expect(latest.errorCode, 'official_mirrors_unreachable');
      expect(latest.sourceHost, '');
      expect(latest.visitedHosts, hasLength(4));
    });

    test('同版本不同 packSha256 判 official_mirror_inconsistent 不写盘', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed();
      h.mirror(0, FetchedBytes(status: 200, bytes: officialPackBytes(3)));
      h.mirror(
        1,
        FetchedBytes(status: 200, bytes: officialPackBytes(3, name: 'Other')),
      );
      final result = await h.scheduler.checkOfficial(manual: true);
      expect(result.outcome, 'failed');
      expect(result.errorCode, 'official_mirror_inconsistent');
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.gateway.entries, isEmpty);
      final state = await h.loadState();
      expect(state.official.installed, isFalse);
      expect(state.official.firstImportPending, isTrue);
      expect(state.failureCount, 1);
      expect(state.lastErrorCode, 'official_mirror_inconsistent');
      expect(
        state.official.updateHistory.last.errorCode,
        'official_mirror_inconsistent',
      );
      expect(state.official.updateHistory.last.sourceHost, '');
    });

    test('同版本同 hash 多镜像取白名单最先命中；同版本不同本地包判失败', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialVersion: 3);
      await seedOfficial(h, version: 3);
      h.mirror(0, FetchedBytes(status: 200, bytes: officialPackBytes(3)));
      h.mirror(1, FetchedBytes(status: 200, bytes: officialPackBytes(3)));
      final same = await h.scheduler.checkOfficial(manual: true);
      expect(same.outcome, 'up_to_date');
      expect(same.sourceHost, 'cdn.jsdelivr.net');
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.gateway.importBytes, isEmpty);
      final state = await h.loadState();
      expect(state.failureCount, 0);
      expect(state.lastErrorCode, '');
      expect(state.official.updateHistory.last.result, 'up_to_date');
      expect(state.official.updateHistory.last.version, 3);

      // 本地同版本但 packSha256 不同：不得覆盖，判镜像不一致。
      h.gateway.wrappers[officialFileKey] = wrapperBytesFor(
        officialPackBytes(3, name: 'Tampered'),
      );
      final mismatch = await h.scheduler.checkOfficial(manual: true);
      expect(mismatch.outcome, 'failed');
      expect(mismatch.errorCode, 'official_mirror_inconsistent');
      expect(h.gateway.replaceBytes, isEmpty);
    });

    test('所有合法候选低于本地版本：成功 up_to_date、清退避、非错误提示、不降级', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(
        officialInstalled: true,
        officialVersion: 5,
        failureCount: 3,
        nextRetryMs: 1700000000000 + 12 * 60 * 60 * 1000,
        lastErrorCode: 'network_error',
        lastSuccessMs: 1600000000000,
      );
      await seedOfficial(h, version: 5);
      final originalWrapper = List<int>.of(
        h.gateway.wrappers[officialFileKey]!,
      );
      // 镜像只给旧版 4（两镜像同 hash）。
      h.mirror(0, FetchedBytes(status: 200, bytes: officialPackBytes(4)));
      h.mirror(1, FetchedBytes(status: 200, bytes: officialPackBytes(4)));
      final result = await h.scheduler.checkOfficial();
      expect(result.outcome, 'up_to_date');
      expect(result.version, 4);
      expect(result.sourceHost, 'cdn.jsdelivr.net');
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.wrappers[officialFileKey], originalWrapper);
      expect(h.gateway.entries.single.version, 5);
      final state = await h.loadState();
      expect(state.official.importedVersion, 5);
      expect(state.failureCount, 0);
      expect(state.nextRetryMs, rulesFeedNormalNextMs(h.now, kOfficialPackId));
      expect(state.lastErrorCode, '');
      expect(state.official.lastSuccessMs, h.now);
      final latest = state.official.updateHistory.last;
      expect(latest.result, 'up_to_date');
      expect(latest.version, 4);
      expect(latest.errorCode, '');
      expect(latest.sourceHost, 'cdn.jsdelivr.net');
      expect(state.lastErrorCode, isNot('official_mirror_stale'));
      const zh = RstarStringsZh();
      expect(
        rulesHistoryDailyText(latest, 5, zh),
        zh.rulesOfficialMirrorStaleNotice,
      );
    });

    test('候选高版本严格前进更新，保留 enabled；sourceHost 取实际命中镜像', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialVersion: 5);
      await seedOfficial(h, version: 5, enabled: false);
      h.now = 1700000100000;
      h.mirror(0, const FetchedBytes(errorCode: 'timeout'));
      h.mirror(1, FetchedBytes(status: 200, bytes: officialPackBytes(6)));
      final result = await h.scheduler.checkOfficial(manual: true);
      expect(result.outcome, 'updated');
      expect(result.version, 6);
      expect(result.sourceHost, 'cdn.jsdmirror.com');
      expect(h.gateway.replaceBytes, hasLength(1));
      expect(h.gateway.replaceBytes.single, officialPackBytes(6));
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.entries.single.version, 6);
      expect(h.gateway.entries.single.enabled, isFalse);
      final state = await h.loadState();
      expect(state.official.importedVersion, 6);
      expect(state.official.updateHistory.last.result, 'updated');
      expect(state.official.updateHistory.last.version, 6);
      expect(state.official.updateHistory.last.sourceHost, 'cdn.jsdmirror.com');
    });

    test('已有同官方 id + 任一百名单镜像源：幂等跳过 import，保留 enabled 并自愈状态', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: false, officialVersion: 0);
      await seedOfficial(
        h,
        version: 3,
        enabled: false,
        sourceUrl: kOfficialFeedUrls[1],
      );
      h.allMirrors(officialPackBytes(3));
      final result = await h.scheduler.checkOfficial();
      expect(result.outcome, 'up_to_date');
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.replaceBytes, isEmpty);
      expect(h.gateway.entries.single.enabled, isFalse);
      expect(h.gateway.entries.single.version, 3);
      final state = await h.loadState();
      expect(state.official.installed, isTrue);
      expect(state.official.firstImportPending, isFalse);
      expect(state.official.importedVersion, 3);
      expect(state.official.updateHistory.last.result, 'up_to_date');
    });

    test('同 id 非官方来源或 file 来源返回 official_id_source_conflict 不覆盖', () async {
      for (final sourceKind in <String>['link', 'file']) {
        final h = Harness();
        addTearDown(h.dispose);
        await h.seedAgreed();
        await seedOfficial(
          h,
          version: 1,
          sourceUrl: sourceKind == 'link'
              ? 'https://example.com/rules.json'
              : officialUrl,
          sourceKind: sourceKind,
        );
        final before = List<int>.of(h.gateway.wrappers[officialFileKey]!);
        h.allMirrors(officialPackBytes(2));
        final result = await h.scheduler.checkOfficial(manual: true);
        expect(result.outcome, 'failed', reason: sourceKind);
        expect(
          result.errorCode,
          'official_id_source_conflict',
          reason: sourceKind,
        );
        expect(h.gateway.importBytes, isEmpty);
        expect(h.gateway.replaceBytes, isEmpty);
        expect(h.gateway.deletedIds, isEmpty);
        expect(h.gateway.wrappers[officialFileKey], before);
        expect(h.gateway.entries.single.version, 1);
        final state = await h.loadState();
        expect(
          state.official.updateHistory.last.errorCode,
          'official_id_source_conflict',
        );
        expect(state.official.installed, isFalse);
      }
    });
  });

  group('同意、拒绝、撤回与联网总开关', () {
    test('同意前零网络：检查返回 not_agreed，拒绝记录版本且不发起请求', () async {
      final h = Harness();
      addTearDown(h.dispose);
      final before = await h.scheduler.checkOfficial();
      expect(before.outcome, 'not_agreed');
      expect(h.fetcher.urls, isEmpty);
      // 种子引导先做本地 list（不联网、不改状态），再进入同意 preflight。
      expect(h.gateway.listCalls, 1);
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);

      await h.scheduler.ensureLoaded();
      final declined = await h.scheduler.declineConsent();
      expect(declined.consentDecision, 'declined');
      expect(declined.consentVersion, kRulesFeedConsentVersion);
      expect(declined.consentGeneration, 0);
      final after = await h.scheduler.checkOfficial();
      expect(after.outcome, 'not_agreed');
      expect(h.fetcher.urls, isEmpty);
      final state = await h.loadState();
      expect(state.lastErrorCode, '');
      expect(state.lastAttemptMs, 0);
      expect(state.failureCount, 0);
    });

    test('acceptConsent 先落盘同意再拉取导入；首次离线失败后按退避自动重试且不重复写同意', () async {
      final h = Harness();
      addTearDown(h.dispose);
      h.now = 1700000000000;
      for (final url in kOfficialFeedUrls) {
        h.fetcher.responses[url] = const FetchedBytes(errorCode: 'timeout');
      }
      await h.scheduler.ensureLoaded();
      final agreed = await h.scheduler.acceptConsent(triggerImport: true);
      expect(agreed.consentDecision, 'agreed');
      expect(agreed.consentGeneration, 1);
      expect(agreed.official.firstImportPending, isTrue);
      expect(agreed.official.installed, isFalse);
      final afterFail = await h.loadState();
      expect(afterFail.official.firstImportPending, isTrue);
      expect(afterFail.failureCount, 1);
      expect(afterFail.nextRetryMs, h.now + rulesFeedBackoffMs(1));
      expect(afterFail.lastErrorCode, 'official_mirrors_unreachable');
      expect(afterFail.official.updateHistory.last.result, 'failed');
      expect(h.gateway.importBytes, isEmpty);
      expect(h.fetcher.urls, hasLength(4));

      // 未到期启动不请求、不写状态。
      h.now += 30 * 60 * 1000;
      expect(await h.scheduler.onLaunch(), 0);
      expect(h.fetcher.urls, hasLength(4));
      final unchanged = await h.loadState();
      expect(unchanged.lastAttemptMs, afterFail.lastAttemptMs);
      expect(unchanged.failureCount, 1);

      // 到期后启动自动导入成功，不重复写同意（代次不变）。
      h.now += 60 * 60 * 1000;
      h.allMirrors(officialPackBytes(2));
      expect(await h.scheduler.onLaunch(), 1);
      final healed = await h.loadState();
      expect(healed.consentGeneration, 1);
      expect(healed.consentDecision, 'agreed');
      expect(healed.official.installed, isTrue);
      expect(healed.official.firstImportPending, isFalse);
      expect(healed.official.importedVersion, 2);
      expect(healed.failureCount, 0);
      expect(healed.lastErrorCode, '');
      expect(
        healed.official.updateHistory.map((e) => e.result).toList(),
        <String>['failed', 'imported'],
      );
    });

    test('撤回同意：descending 代次递增、零请求、保留 last-good；重新同意后才联网', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialVersion: 3);
      await seedOfficial(h, version: 3, enabled: false);
      final originalWrapper = List<int>.of(
        h.gateway.wrappers[officialFileKey]!,
      );
      await h.scheduler.ensureLoaded();
      final withdrawn = await h.scheduler.withdrawConsent();
      expect(withdrawn.consentDecision, 'withdrawn');
      expect(withdrawn.consentGeneration, 2);
      expect(withdrawn.consentWithdrawnAtMs, h.now);
      expect(withdrawn.official.installed, isTrue);
      expect(withdrawn.official.importedVersion, 3);
      expect(withdrawn.subscriptions.containsKey(kOfficialPackId), isTrue);

      final before = h.fetcher.urls.length;
      expect(
        (await h.scheduler.checkOfficial(manual: true)).outcome,
        'withdrawn',
      );
      expect(await h.scheduler.runDue(isResume: true), 0);
      expect(h.fetcher.urls.length, before);
      expect(h.gateway.entries.single.version, 3);
      expect(h.gateway.entries.single.enabled, isFalse);
      expect(h.gateway.wrappers[officialFileKey], originalWrapper);
      final still = await h.loadState();
      expect(still.official.installed, isTrue);
      expect(still.lastAttemptMs, 0);

      // 重新同意（同版本）恢复资格并按当前候选走检查。
      h.allMirrors(officialPackBytes(3));
      final reagreed = await h.scheduler.acceptConsent(triggerImport: true);
      expect(reagreed.consentDecision, 'agreed');
      expect(reagreed.consentGeneration, 3);
      expect(reagreed.consentWithdrawnAtMs, 0);
      expect(h.fetcher.urls.length, before + 4);
      expect(h.gateway.entries.single.enabled, isFalse);
      expect(h.gateway.replaceBytes, isEmpty);
    });

    test('联网总开关关闭：零请求/零失败推进/不写状态；手动检查返回 network_disabled', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed();
      final before = await h.loadState();
      NetworkGate.instance.overrideForTest(enabled: false);
      final result = await h.scheduler.checkOfficial(manual: true);
      expect(result.outcome, 'network_disabled');
      expect(h.fetcher.urls, isEmpty);
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);
      final after = await h.loadState();
      expect(after.lastAttemptMs, before.lastAttemptMs);
      expect(after.failureCount, 0);
      expect(after.nextRetryMs, 0);
      expect(after.official.updateHistory, isEmpty);

      // 总开关重开本身不立刻补跑；手动检查可正常进行。
      NetworkGate.instance.overrideForTest(enabled: true);
      expect(h.fetcher.urls, isEmpty);
      h.allMirrors(officialPackBytes(1));
      expect(
        (await h.scheduler.checkOfficial(manual: true)).outcome,
        'imported',
      );
    });

    test('执行中撤回：首次导入丢弃响应并回滚，零状态/历史/退避写入', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed();
      final entered = Completer<void>();
      final release = Completer<FetchedBytes>();
      h.fetcher.onFetch = (String url) async {
        if (!entered.isCompleted) entered.complete();
        return release.future;
      };
      final future = h.scheduler.checkOfficial(manual: true);
      await entered.future;
      await h.scheduler.withdrawConsent();
      release.complete(FetchedBytes(status: 200, bytes: officialPackBytes(3)));
      final result = await future;
      expect(result.outcome, 'withdrawn');
      expect(h.gateway.importBytes, isEmpty);
      expect(h.gateway.listCalls, 0);
      final state = await h.loadState();
      expect(state.consentDecision, 'withdrawn');
      expect(state.consentGeneration, 2);
      expect(state.official.installed, isFalse);
      expect(state.official.updateHistory, isEmpty);
      expect(state.lastAttemptMs, 0);
      expect(state.failureCount, 0);
    });

    test('执行中撤回/总开关翻转：import 在途回滚删除；replace 在途恢复 wrapper', () async {
      // import 在途撤回
      final h1 = Harness();
      addTearDown(h1.dispose);
      await h1.seedAgreed();
      final importEntered = Completer<void>();
      final importRelease = Completer<void>();
      h1.gateway.onImport = (List<int> bytes) async {
        importEntered.complete();
        await importRelease.future;
      };
      h1.allMirrors(officialPackBytes(3));
      final importFuture = h1.scheduler.checkOfficial(manual: true);
      await importEntered.future;
      await h1.scheduler.withdrawConsent();
      importRelease.complete();
      final importResult = await importFuture;
      expect(importResult.outcome, 'withdrawn');
      expect(h1.gateway.deletedIds, <String>[kOfficialPackId]);
      expect(h1.gateway.entries, isEmpty);
      expect(h1.gateway.wrappers, isEmpty);
      final st1 = await h1.loadState();
      expect(st1.official.installed, isFalse);
      expect(st1.official.updateHistory, isEmpty);
      expect(st1.lastAttemptMs, 0);
      expect(st1.official.firstImportPending, isTrue);

      // replace 在途撤回（总开关翻转同样走回滚）
      final h2 = Harness();
      addTearDown(h2.dispose);
      await h2.seedAgreed(officialInstalled: true, officialVersion: 5);
      await seedOfficial(h2, version: 5);
      final original = List<int>.of(h2.gateway.wrappers[officialFileKey]!);
      final replaceEntered = Completer<void>();
      final replaceRelease = Completer<void>();
      h2.gateway.onReplace = (List<int> bytes) async {
        replaceEntered.complete();
        await replaceRelease.future;
      };
      h2.mirror(0, FetchedBytes(status: 200, bytes: officialPackBytes(6)));
      final replaceFuture = h2.scheduler.checkOfficial(manual: true);
      await replaceEntered.future;
      NetworkGate.instance.overrideForTest(enabled: false);
      replaceRelease.complete();
      final replaceResult = await replaceFuture;
      expect(replaceResult.outcome, 'network_disabled');
      expect(h2.gateway.writtenWrapperKeys, <String>[officialFileKey]);
      expect(h2.gateway.wrappers[officialFileKey], original);
      expect(h2.gateway.deletedIds, isEmpty);
      expect(h2.gateway.reloadCalls, greaterThanOrEqualTo(1));
      final st2 = await h2.loadState();
      expect(st2.official.importedVersion, 5);
      expect(st2.official.updateHistory, isEmpty);
      expect(st2.lastAttemptMs, 0);
      expect(st2.failureCount, 0);
    });

    test('第三方自动更新在途撤回：恢复请求前 wrapper 且不写订阅状态/历史', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      final third = entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 2,
      );
      h.gateway.entries.add(third);
      final originalWrapper = wrapperBytesFor(
        officialPackBytes(2),
        sourceUrl: 'https://example.com/rules.json',
      );
      h.gateway.wrappers['third-key'] = List<int>.of(originalWrapper);
      final entered = Completer<void>();
      final release = Completer<SubscriptionUpdateResult>();
      h.gateway.onUpdate =
          (SubscriptionEntry entry, AnchorConfirm confirm) async {
            entered.complete();
            return release.future;
          };
      final dueFuture = h.scheduler.runDue();
      await entered.future;
      await h.scheduler.withdrawConsent();
      release.complete(
        const SubscriptionUpdateResult.updated(
          SubscriptionMutationResult(snapshotVersion: 1),
        ),
      );
      expect(await dueFuture, 1);
      expect(h.gateway.writtenWrapperKeys, <String>['third-key']);
      expect(h.gateway.wrappers['third-key'], originalWrapper);
      final state = await h.loadState();
      final sub = state.subscriptionFor('example.pack');
      expect(sub.lastAttemptMs, 0);
      expect(sub.lastSuccessMs, 0);
      expect(sub.failureCount, 0);
      expect(sub.lastErrorCode, '');
      expect(state.official.updateHistory, isEmpty);
    });
  });

  group('调度到期、退避、单次上限与开关', () {
    test('失败退避 1h→4h→12h→24h 封顶；不可重试不自动重试但手动可试', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed();
      for (final url in kOfficialFeedUrls) {
        h.fetcher.responses[url] = const FetchedBytes(errorCode: 'timeout');
      }
      await h.scheduler.onLaunch();
      var state = await h.loadState();
      expect(state.failureCount, 1);
      expect(state.nextRetryMs, h.now + rulesFeedBackoffMs(1));

      final expectedBackoffs = <int>[
        rulesFeedBackoffMs(2),
        rulesFeedBackoffMs(3),
        rulesFeedBackoffMs(4),
        rulesFeedBackoffMs(4),
      ];
      for (final backoff in expectedBackoffs) {
        final due = state.nextRetryMs;
        h.now = due - 1;
        final beforeUrls = h.fetcher.urls.length;
        expect(await h.scheduler.onResume(), 0);
        expect(h.fetcher.urls.length, beforeUrls);
        h.now = due;
        final processed = await h.scheduler.onResume();
        expect(processed, 1);
        state = await h.loadState();
        expect(state.nextRetryMs, h.now + backoff);
      }
      expect(state.failureCount, 5);

      // 不可重试错误：min_engine_too_new -> nextRetry=0，不自动重试。
      final h2 = Harness();
      addTearDown(h2.dispose);
      await h2.seedAgreed();
      final tooNew = utf8.encode(
        jsonEncode(<String, dynamic>{
          ...jsonDecode(utf8.decode(officialPackBytes(1)))
              as Map<String, dynamic>,
          'minEngine': 3,
        }),
      );
      h2.allMirrors(tooNew);
      await h2.scheduler.onLaunch();
      var s2 = await h2.loadState();
      expect(s2.lastErrorCode, 'min_engine_too_new');
      expect(s2.nextRetryMs, 0);
      expect(s2.failureCount, 1);
      expect(rulesFeedErrorRetryable('min_engine_too_new'), isFalse);
      final callsAfterFirst = h2.fetcher.urls.length;
      h2.now += 48 * 60 * 60 * 1000;
      expect(await h2.scheduler.onLaunch(), 0);
      expect(h2.fetcher.urls.length, callsAfterFirst);
      // 手动检查仍会尝试并再次记录失败。
      await h2.scheduler.checkOfficial(manual: true);
      expect(h2.fetcher.urls.length, callsAfterFirst + 4);
      s2 = await h2.loadState();
      expect(s2.failureCount, 2);
      expect(s2.nextRetryMs, 0);
    });

    test('手动检查绕过退避并立即执行；成功清零失败计数', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(
        officialInstalled: false,
        failureCount: 2,
        nextRetryMs: 1700000000000 + 4 * 60 * 60 * 1000,
        lastErrorCode: 'network_error',
      );
      h.allMirrors(officialPackBytes(2));
      final result = await h.scheduler.checkOfficial(manual: true);
      expect(result.outcome, 'imported');
      final state = await h.loadState();
      expect(state.failureCount, 0);
      expect(state.nextRetryMs, rulesFeedNormalNextMs(h.now, kOfficialPackId));
      expect(state.lastErrorCode, '');
    });

    test('单次恢复最多 3 个到期项、间隔 ≥3s；剩余下次继续；全局/单项开关生效', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      for (var i = 0; i < 4; i++) {
        final id = 'example.pack$i';
        h.gateway.entries.add(
          entryOf(
            fileKey: 'fk-$i',
            id: id,
            sourceUrl: 'https://example.com/$i.json',
            version: 1,
          ),
        );
      }
      final first = await h.scheduler.onLaunch();
      expect(first, 3);
      expect(h.gateway.updatedEntries, hasLength(3));
      expect(h.delays, <Duration>[kRulesFeedMinGap, kRulesFeedMinGap]);
      final state = await h.loadState();
      expect(state.subscriptionFor('example.pack0').lastSuccessMs, h.now);
      expect(state.subscriptionFor('example.pack1').lastSuccessMs, h.now);
      expect(state.subscriptionFor('example.pack2').lastSuccessMs, h.now);
      expect(state.subscriptionFor('example.pack3').lastSuccessMs, 0);

      // 剩余 1 个到期项：下次恢复继续。
      final second = await h.scheduler.onResume();
      expect(second, 1);
      expect(h.gateway.updatedEntries, hasLength(4));

      // 新一轮：关闭全局自动更新后到期的项不跑，手动官方检查仍可联网。
      h.now += 48 * 60 * 60 * 1000;
      await h.scheduler.setAutoUpdate(false);
      expect(await h.scheduler.onResume(), 0);
      h.allMirrors(officialPackBytes(2));
      final manual = await h.scheduler.checkOfficial(manual: true);
      expect(manual.outcome, 'imported');
      await h.scheduler.setAutoUpdate(true);

      // 单项关闭：该订阅不被自动更新。
      await h.scheduler.setSubscriptionAutoUpdate('example.pack0', false);
      h.gateway.updatedEntries.clear();
      // 其余三项到期（官方 firstImportPending false，installed true，但 lastSuccess 是刚刚手动检查）；
      // 推进时间让其余三项到期，再跑。
      h.now += 48 * 60 * 60 * 1000;
      final processed = await h.scheduler.onResume();
      expect(processed, 3);
      expect(
        h.gateway.updatedEntries.map((SubscriptionEntry e) => e.id),
        isNot(contains('example.pack0')),
      );
    });

    test('第三方自动更新失败按自身退避、成功清零；自发更新结果与状态', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      h.gateway.entries.add(
        entryOf(
          fileKey: 'third-key',
          id: 'example.pack',
          sourceUrl: 'https://example.com/rules.json',
          version: 1,
        ),
      );
      h.gateway.updateResult = const SubscriptionUpdateResult.failed(
        'network_error',
      );
      expect(await h.scheduler.onLaunch(), 1);
      var state = await h.loadState();
      var sub = state.subscriptionFor('example.pack');
      expect(sub.failureCount, 1);
      expect(sub.lastErrorCode, 'network_error');
      expect(sub.nextRetryMs, h.now + rulesFeedBackoffMs(1));
      expect(sub.lastAttemptMs, h.now);

      h.now = sub.nextRetryMs;
      h.gateway.updateResult = const SubscriptionUpdateResult.upToDate();
      expect(await h.scheduler.onResume(), 1);
      state = await h.loadState();
      sub = state.subscriptionFor('example.pack');
      expect(sub.failureCount, 0);
      expect(sub.lastErrorCode, '');
      expect(sub.lastSuccessMs, h.now);
      expect(sub.nextRetryMs, rulesFeedNormalNextMs(h.now, 'example.pack'));
    });

    test('B5: 总开关关闭时 acceptConsent/declineConsent 零写入零请求', () async {
      final h = Harness();
      addTearDown(h.dispose);
      NetworkGate.instance.overrideForTest(enabled: false);
      final beforeAgreed = await h.scheduler.acceptConsent(triggerImport: true);
      expect(beforeAgreed.consentDecision, 'none');
      expect(beforeAgreed.consentGeneration, 0);
      expect(h.fetcher.urls, isEmpty);
      final afterDecline = await h.scheduler.declineConsent();
      expect(afterDecline.consentDecision, 'none');
      expect(afterDecline.consentGeneration, 0);
      expect(await File(h.path).exists(), isFalse);
    });

    test('B6: 并发 store.save 串行无临时文件残留', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await Future.wait(<Future<void>>[
        for (var i = 0; i < 10; i++)
          h.store.save(
            RulesUpdateState.defaults()
              ..consentDecision = i == 9 ? 'withdrawn' : 'agreed'
              ..consentGeneration = i + 1,
          ),
      ]);
      final persisted = (await h.store.load()).state;
      expect(persisted.consentDecision, 'withdrawn');
      expect(persisted.consentGeneration, 10);
      final leftovers = h.dir
          .listSync()
          .where((e) => e.path.endsWith('.tmp') || e.path.endsWith('.bak'))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('B8: 官方订阅禁用/损坏/列出失败时 runDue 零请求 fail-closed', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialInstalled: true, officialAutoUpdate: true);
      h.gateway.entries.add(
        entryOf(
          fileKey: officialFileKey,
          id: kOfficialPackId,
          sourceUrl: officialUrl,
          version: 1,
          enabled: false,
        ),
      );
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);

      // 官方 wrapper 损坏同样不自动请求。
      h.gateway.entries
        ..clear()
        ..add(
          SubscriptionEntry(
            fileKey: officialFileKey,
            valid: false,
            errorCode: 'invalid_json',
            id: kOfficialPackId,
            displayName: '',
            packName: '',
            version: 0,
            enabled: true,
            sourceKind: 'link',
            sourceUrl: officialUrl,
            sourceFileName: null,
            updateBaseUrl: null,
            importedAtMs: 0,
            updatedAtMs: 0,
            appCount: 0,
            ruleCount: 0,
          ),
        );
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);

      // listSubscriptions 抛错 → fail-closed，官方与第三方都不跑。
      h.gateway.listError = const AutoSubException('storage_error');
      h.gateway.entries
        ..clear()
        ..add(
          entryOf(
            fileKey: officialFileKey,
            id: kOfficialPackId,
            sourceUrl: officialUrl,
            version: 1,
            enabled: true,
          ),
        );
      expect(await h.scheduler.runDue(), 0);
      expect(h.fetcher.urls, isEmpty);
    });
  });

  group('checkThirdParty 第三方手动更新', () {
    test('串行回写 lastSuccessMs 并清零失败/退避；并发返回 busy 不重复请求', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      final third = entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      );
      h.gateway.entries.add(third);
      final initial = (await h.loadState()).copy();
      initial.subscriptions['example.pack'] = const SubscriptionUpdateState(
        autoUpdate: true,
        lastAttemptMs: 100,
        lastSuccessMs: 111,
        failureCount: 2,
        nextRetryMs: 222,
        lastErrorCode: 'network_error',
      );
      await h.saveState(initial);
      final entered = Completer<void>();
      final release = Completer<SubscriptionUpdateResult>();
      h.gateway.onUpdate =
          (SubscriptionEntry entry, AnchorConfirm confirm) async {
            entered.complete();
            return release.future;
          };
      final first = h.scheduler.checkThirdParty(
        third,
        confirmAnchor: (_) async => true,
      );
      await entered.future;
      final second = await h.scheduler.checkThirdParty(
        third,
        confirmAnchor: (_) async => true,
      );
      expect(second.outcome, UpdateOutcome.failed);
      expect(second.errorCode, 'busy');
      expect(h.gateway.updatedEntries, hasLength(1));
      release.complete(const SubscriptionUpdateResult.upToDate());
      final result = await first;
      expect(result.outcome, UpdateOutcome.upToDate);
      final state = await h.loadState();
      final sub = state.subscriptionFor('example.pack');
      expect(sub.lastSuccessMs, h.now);
      expect(sub.lastAttemptMs, h.now);
      expect(sub.failureCount, 0);
      expect(sub.nextRetryMs, rulesFeedNormalNextMs(h.now, 'example.pack'));
      expect(sub.lastErrorCode, '');
      expect(state.official.lastSuccessMs, 0);
      expect(h.gateway.updatedEntries, hasLength(1));
      expect(h.fetcher.urls, isEmpty);
    });

    test('失败保留 lastSuccessMs 并写入退避和错误码', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      final third = entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 1,
      );
      h.gateway.entries.add(third);
      final initial = (await h.loadState()).copy();
      initial.subscriptions['example.pack'] = const SubscriptionUpdateState(
        autoUpdate: true,
        lastSuccessMs: 222,
      );
      await h.saveState(initial);
      h.gateway.updateResult = const SubscriptionUpdateResult.failed(
        'network_error',
      );
      final result = await h.scheduler.checkThirdParty(
        third,
        confirmAnchor: (_) async => true,
      );
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'network_error');
      final state = await h.loadState();
      final sub = state.subscriptionFor('example.pack');
      expect(sub.lastSuccessMs, 222);
      expect(sub.lastAttemptMs, h.now);
      expect(sub.failureCount, 1);
      expect(sub.lastErrorCode, 'network_error');
      expect(sub.nextRetryMs, h.now + rulesFeedBackoffMs(1));
    });

    test('未同意/已拒绝/已撤回/离线预检：零请求零状态写入', () async {
      Future<void> expectBlocked(
        RulesUpdateState initial, {
        required String outcome,
        bool online = true,
      }) async {
        final h = Harness();
        addTearDown(h.dispose);
        await h.saveState(initial);
        final third = entryOf(
          fileKey: 'third-key',
          id: 'example.pack',
          sourceUrl: 'https://example.com/rules.json',
          version: 1,
        );
        h.gateway.entries.add(third);
        if (!online) NetworkGate.instance.overrideForTest(enabled: false);
        final result = await h.scheduler.checkThirdParty(
          third,
          confirmAnchor: (_) async => true,
        );
        expect(result.outcome, UpdateOutcome.failed);
        expect(result.errorCode, outcome);
        expect(h.gateway.updatedEntries, isEmpty);
        expect(h.fetcher.urls, isEmpty);
        final state = await h.loadState();
        expect(state.subscriptionFor('example.pack').lastAttemptMs, 0);
        expect(state.subscriptionFor('example.pack').lastSuccessMs, 0);
        expect(state.official.updateHistory, isEmpty);
      }

      await expectBlocked(
        RulesUpdateState.defaults()..official.seedBootstrapDone = true,
        outcome: 'not_agreed',
      );
      final declined = RulesUpdateState.defaults()
        ..official.seedBootstrapDone = true
        ..consentVersion = kRulesFeedConsentVersion
        ..consentDecision = 'declined'
        ..consentDecidedAtMs = 1000;
      await expectBlocked(declined, outcome: 'not_agreed');
      final withdrawn = RulesUpdateState.defaults()
        ..official.seedBootstrapDone = true;
      await expectBlocked(
        withdrawn.withConsentWithdrawn(1000),
        outcome: 'withdrawn',
      );
      final agreed = RulesUpdateState.defaults()
        ..official.seedBootstrapDone = true;
      await expectBlocked(
        agreed.withConsentAgreed(1000, kRulesFeedConsentVersion),
        outcome: 'network_disabled',
        online: false,
      );
    });

    test('在途撤回恢复 wrapper 且不写订阅状态/历史', () async {
      final h = Harness();
      addTearDown(h.dispose);
      await h.seedAgreed(officialAutoUpdate: false);
      final third = entryOf(
        fileKey: 'third-key',
        id: 'example.pack',
        sourceUrl: 'https://example.com/rules.json',
        version: 2,
      );
      h.gateway.entries.add(third);
      final originalWrapper = wrapperBytesFor(
        officialPackBytes(2),
        sourceUrl: 'https://example.com/rules.json',
      );
      h.gateway.wrappers['third-key'] = List<int>.of(originalWrapper);
      final entered = Completer<void>();
      final release = Completer<SubscriptionUpdateResult>();
      h.gateway.onUpdate =
          (SubscriptionEntry entry, AnchorConfirm confirm) async {
            entered.complete();
            return release.future;
          };
      final future = h.scheduler.checkThirdParty(
        third,
        confirmAnchor: (_) async => true,
      );
      await entered.future;
      await h.scheduler.withdrawConsent();
      release.complete(
        const SubscriptionUpdateResult.updated(
          SubscriptionMutationResult(snapshotVersion: 1),
        ),
      );
      final result = await future;
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'withdrawn');
      expect(h.gateway.wrappers['third-key'], originalWrapper);
      final state = await h.loadState();
      final sub = state.subscriptionFor('example.pack');
      expect(sub.lastAttemptMs, 0);
      expect(sub.lastSuccessMs, 0);
      expect(sub.failureCount, 0);
      expect(sub.lastErrorCode, '');
      expect(state.official.updateHistory, isEmpty);
    });
  });

  group('ensureLoaded 单飞', () {
    test('并发 ensureLoaded 共享一次 store.load，结果一致且之后走缓存', () async {
      final store = _GatedLoadStore(
        RulesUpdateState.defaults().withConsentAgreed(
          1000,
          kRulesFeedConsentVersion,
        ),
      );
      final h = Harness(storeOverride: store);
      addTearDown(h.dispose);
      final first = h.scheduler.ensureLoaded();
      final second = h.scheduler.ensureLoaded();
      await Future<void>.delayed(Duration.zero);
      expect(store.loadCalls, 1);
      store.gate.complete();
      final results = await Future.wait(<Future<RulesUpdateState>>[
        first,
        second,
      ]);
      expect(identical(results[0], results[1]), isTrue);
      expect(results[0].consentDecision, 'agreed');
      final cached = await h.scheduler.ensureLoaded();
      expect(identical(cached, results[0]), isTrue);
      expect(store.loadCalls, 1);
    });
  });
}
