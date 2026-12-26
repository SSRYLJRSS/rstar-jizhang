// 规则联网同意与自动更新设备本机状态测试（77-A）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';

void main() {
  late Directory dir;
  late String statePath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('rstar-rules-state-');
    statePath =
        '${dir.path}${Platform.pathSeparator}$kRulesUpdateStateFileName';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  RulesUpdateStateStore store() =>
      RulesUpdateStateStore(filePathProvider: () async => statePath);

  group('状态模型与同意转换', () {
    test('默认安全状态：未同意、代次 0、自动更新默认开、每订阅默认开', () {
      final s = RulesUpdateState.defaults();
      expect(s.schemaVersion, kRulesUpdateStateSchemaVersion);
      expect(s.consentVersion, 0);
      expect(s.consentDecision, 'none');
      expect(s.consentGeneration, 0);
      expect(s.autoUpdate, isTrue);
      expect(s.hasCurrentConsent, isFalse);
      expect(s.official.installed, isFalse);
      expect(s.official.firstImportPending, isFalse);
      expect(s.official.seedBootstrapDone, isFalse);
      expect(s.subscriptionFor('example.pack').autoUpdate, isTrue);
    });

    test('seedBootstrapDone：旧 JSON 缺失回落 false，序列化/拷贝/往返保留', () {
      final legacy = OfficialPackState.fromJson(<String, dynamic>{
        'installed': true,
        'firstImportPending': false,
        'importedVersion': 2,
        'lastSuccessMs': 5,
      });
      expect(legacy.seedBootstrapDone, isFalse);
      expect(legacy.installed, isTrue);
      expect(legacy.importedVersion, 2);

      final fresh = OfficialPackState(seedBootstrapDone: true);
      expect(fresh.copy().seedBootstrapDone, isTrue);
      final restored = OfficialPackState.fromJson(
        (jsonDecode(jsonEncode(fresh.toJson())) as Map<dynamic, dynamic>).map(
          (dynamic k, dynamic v) => MapEntry('$k', v),
        ),
      );
      expect(restored.seedBootstrapDone, isTrue);
      expect(fresh.toJson()['seedBootstrapDone'], isTrue);
    });

    test('同意/拒绝/撤回/重新同意的代次、版本与状态', () {
      var s = RulesUpdateState.defaults();
      s = s.withConsentAgreed(100, kRulesFeedConsentVersion);
      expect(s.consentDecision, 'agreed');
      expect(s.hasCurrentConsent, isTrue);
      expect(s.consentGeneration, 1);
      expect(s.consentVersion, kRulesFeedConsentVersion);
      expect(s.consentDecidedAtMs, 100);
      expect(s.official.firstImportPending, isTrue);
      expect(s.official.installed, isFalse);

      final declined = RulesUpdateState.defaults().withConsentDeclined(
        200,
        kRulesFeedConsentVersion,
      );
      expect(declined.consentDecision, 'declined');
      expect(declined.consentGeneration, 0);
      expect(declined.hasCurrentConsent, isFalse);
      expect(declined.consentVersion, kRulesFeedConsentVersion);

      var installed = s.copy();
      installed.official.installed = true;
      installed.official.importedVersion = 3;
      installed.official.firstImportPending = false;
      installed.official.appendHistory(
        const OfficialUpdateHistoryEntry(
          atMs: 110,
          result: 'imported',
          version: 3,
          sourceHost: 'cdn.jsdelivr.net',
        ),
      );
      final withdrawn = installed.withConsentWithdrawn(300);
      expect(withdrawn.consentDecision, 'withdrawn');
      expect(withdrawn.consentGeneration, 2);
      expect(withdrawn.consentWithdrawnAtMs, 300);
      expect(withdrawn.official.installed, isTrue);
      expect(withdrawn.official.importedVersion, 3);
      expect(withdrawn.official.updateHistory, hasLength(1));
      expect(withdrawn.autoUpdate, isTrue);

      final reagreed = withdrawn.withConsentAgreed(
        400,
        kRulesFeedConsentVersion,
      );
      expect(reagreed.consentDecision, 'agreed');
      expect(reagreed.consentGeneration, 3);
      expect(reagreed.consentWithdrawnAtMs, 0);
      expect(reagreed.official.installed, isTrue);
      expect(reagreed.official.firstImportPending, isFalse);
      expect(reagreed.official.updateHistory, hasLength(1));
    });

    test('历史最多保留 20 条（追加与反序列化均裁剪最旧）', () {
      final official = OfficialPackState();
      for (var i = 0; i < 25; i++) {
        official.appendHistory(
          OfficialUpdateHistoryEntry(
            atMs: i,
            result: 'up_to_date',
            version: i,
            sourceHost: 'cdn.jsdelivr.net',
            visitedHosts: const <String>['cdn.jsdelivr.net'],
          ),
        );
      }
      expect(official.updateHistory, hasLength(kMaxOfficialUpdateHistory));
      expect(official.updateHistory.first.atMs, 5);
      expect(official.updateHistory.last.atMs, 24);

      final json = Map<String, dynamic>.from(official.toJson());
      final history = List<dynamic>.of(json['updateHistory'] as List<dynamic>)
        ..add(<String, dynamic>{'atMs': 999, 'result': 'failed'})
        ..add(<String, dynamic>{'atMs': 1000, 'result': 'failed'});
      json['updateHistory'] = history;
      final restored = OfficialPackState.fromJson(json);
      expect(restored.updateHistory, hasLength(kMaxOfficialUpdateHistory));
      expect(restored.updateHistory.first.atMs, 7);
      expect(restored.updateHistory.last.atMs, 1000);
    });

    test('JSON 往返保留字段语义；非法同意值回退 none', () {
      final state = RulesUpdateState(
        consentVersion: 1,
        consentDecision: 'agreed',
        consentDecidedAtMs: 10,
        consentGeneration: 4,
        autoUpdate: false,
        lastAttemptMs: 20,
        lastSuccessMs: 30,
        failureCount: 2,
        nextRetryMs: 40,
        lastErrorCode: 'official_mirror_inconsistent',
        official: OfficialPackState(
          installed: true,
          importedVersion: 7,
          lastSuccessMs: 30,
          updateHistory: <OfficialUpdateHistoryEntry>[
            OfficialUpdateHistoryEntry(
              atMs: 30,
              result: 'up_to_date',
              version: 7,
              sourceHost: 'cdn.jsdmirror.com',
              visitedHosts: const <String>[
                'cdn.jsdelivr.net',
                'cdn.jsdmirror.com',
              ],
            ),
          ],
        ),
        subscriptions: <String, SubscriptionUpdateState>{
          'rstar.official': const SubscriptionUpdateState(
            autoUpdate: false,
            lastAttemptMs: 20,
            lastSuccessMs: 30,
            failureCount: 2,
            nextRetryMs: 40,
            lastErrorCode: 'network_error',
          ),
        },
      );
      final decoded = RulesUpdateState.fromJson(
        (jsonDecode(jsonEncode(state.toJson())) as Map<dynamic, dynamic>).map(
          (dynamic k, dynamic v) => MapEntry('$k', v),
        ),
      );
      expect(decoded.consentDecision, 'agreed');
      expect(decoded.consentGeneration, 4);
      expect(decoded.autoUpdate, isFalse);
      expect(decoded.lastErrorCode, 'official_mirror_inconsistent');
      expect(decoded.official.installed, isTrue);
      expect(decoded.official.seedBootstrapDone, isFalse);
      expect(decoded.official.importedVersion, 7);
      expect(
        decoded.official.updateHistory.single.sourceHost,
        'cdn.jsdmirror.com',
      );
      expect(decoded.official.updateHistory.single.visitedHosts, <String>[
        'cdn.jsdelivr.net',
        'cdn.jsdmirror.com',
      ]);
      expect(decoded.official.updateHistory.single.version, 7);
      final sub = decoded.subscriptionFor('rstar.official');
      expect(sub.autoUpdate, isFalse);
      expect(sub.failureCount, 2);
      expect(sub.lastErrorCode, 'network_error');

      final bad = RulesUpdateState.fromJson(<String, dynamic>{
        'schemaVersion': 1,
        'consentDecision': 'bogus',
        'consentGeneration': -5,
      });
      expect(bad.consentDecision, 'none');
      expect(bad.consentGeneration, 0);
      expect(bad.autoUpdate, isTrue);
    });
  });

  group('状态文件读写与损坏回落', () {
    test('缺失返回默认；原子写后可读回', () async {
      final s = store();
      final missing = await s.load();
      expect(missing.corrupt, isFalse);
      expect(missing.state.consentDecision, 'none');

      final state = RulesUpdateState.defaults().withConsentAgreed(
        123,
        kRulesFeedConsentVersion,
      )..autoUpdate = false;
      await s.save(state);
      expect(File(statePath).existsSync(), isTrue);
      expect(File('$statePath.tmp').existsSync(), isFalse);
      expect(File('$statePath.bak').existsSync(), isFalse);
      final loaded = await store().load();
      expect(loaded.corrupt, isFalse);
      expect(loaded.state.consentDecision, 'agreed');
      expect(loaded.state.autoUpdate, isFalse);
      expect(loaded.state.consentGeneration, 1);
    });

    test('损坏 JSON 尽力改名 .corrupt 并回落安全默认（未同意）', () async {
      File(statePath).writeAsStringSync('{bad json', flush: true);
      final result = await store().load();
      expect(result.corrupt, isTrue);
      expect(result.state.consentDecision, 'none');
      expect(result.state.consentGeneration, 0);
      expect(result.state.autoUpdate, isTrue);
      expect(File('$statePath.corrupt').existsSync(), isTrue);
      expect(File(statePath).existsSync(), isFalse);

      // 未知 schemaVersion 同样按损坏处理。
      File(statePath).writeAsStringSync(
        jsonEncode(<String, dynamic>{'schemaVersion': 999}),
        flush: true,
      );
      final unknown = await store().load();
      expect(unknown.corrupt, isTrue);
      expect(unknown.state.consentDecision, 'none');
    });

    test('schemaVersion/consentGeneration 缺失或非整数均按损坏回落', () async {
      final cases = <String, Map<String, dynamic>>{
        'missing schema': <String, dynamic>{
          'subscriptions': <String, dynamic>{
            'example.pack': <String, dynamic>{'autoUpdate': false},
          },
        },
        'schema zero': <String, dynamic>{
          'schemaVersion': 0,
          'consentGeneration': 0,
        },
        'missing generation': <String, dynamic>{'schemaVersion': 1},
        'string generation': <String, dynamic>{
          'schemaVersion': 1,
          'consentGeneration': '0',
        },
        'non-integer schema': <String, dynamic>{
          'schemaVersion': 1.0,
          'consentGeneration': 0,
        },
        'negative generation': <String, dynamic>{
          'schemaVersion': 1,
          'consentGeneration': -1,
        },
      };
      for (final entry in cases.entries) {
        File(statePath).writeAsStringSync(jsonEncode(entry.value), flush: true);
        final loaded = await store().load();
        expect(loaded.corrupt, isTrue, reason: entry.key);
        expect(loaded.state.schemaVersion, kRulesUpdateStateSchemaVersion);
        expect(loaded.state.consentDecision, 'none', reason: entry.key);
        expect(loaded.state.consentGeneration, 0, reason: entry.key);
        expect(loaded.state.autoUpdate, isTrue, reason: entry.key);
        expect(File('$statePath.corrupt').existsSync(), isTrue);
        expect(File(statePath).existsSync(), isFalse);
      }
    });

    test('save 失败抛出且不发布新状态（父路径不可建）', () async {
      final blocker = File('${dir.path}${Platform.pathSeparator}blocker');
      blocker.writeAsStringSync('x');
      final failing = RulesUpdateStateStore(
        filePathProvider: () async =>
            '${blocker.path}${Platform.pathSeparator}state.json',
      );
      await expectLater(
        failing.save(RulesUpdateState.defaults()),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('日常语言文案映射（主文案不暴露稳定码）', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();

    test('历史行结果映射', () {
      expect(
        rulesHistoryDailyText(
          const OfficialUpdateHistoryEntry(
            atMs: 1,
            result: 'imported',
            version: 2,
          ),
          2,
          zh,
        ),
        '已导入版本 2',
      );
      expect(
        rulesHistoryDailyText(
          const OfficialUpdateHistoryEntry(
            atMs: 1,
            result: 'updated',
            version: 8,
          ),
          8,
          zh,
        ),
        '已更新到版本 8',
      );
      expect(
        rulesHistoryDailyText(
          const OfficialUpdateHistoryEntry(
            atMs: 1,
            result: 'restored',
            version: 5,
          ),
          8,
          zh,
        ),
        '已恢复版本 5',
      );
      expect(
        rulesHistoryDailyText(
          const OfficialUpdateHistoryEntry(
            atMs: 1,
            result: 'up_to_date',
            version: 8,
          ),
          8,
          zh,
        ),
        zh.autoSubCheckUpdateUpToDate,
      );
      expect(
        rulesHistoryDailyText(
          const OfficialUpdateHistoryEntry(
            atMs: 1,
            result: 'up_to_date',
            version: 7,
          ),
          8,
          zh,
        ),
        zh.rulesOfficialMirrorStaleNotice,
      );
      final failed = rulesHistoryDailyText(
        const OfficialUpdateHistoryEntry(
          atMs: 1,
          result: 'failed',
          errorCode: 'official_mirror_inconsistent',
        ),
        8,
        zh,
      );
      expect(failed, contains('官方规则来源不一致'));
      expect(failed, isNot(contains('official_mirror_inconsistent')));
    });

    test('规则错误码映射为本地化短句', () {
      final cases = <String, String>{
        'official_mirror_inconsistent': zh.rulesErrorMirrorInconsistent,
        'official_mirrors_unreachable': zh.rulesErrorNetwork,
        'network_error': zh.rulesErrorNetwork,
        'timeout': zh.rulesErrorNetwork,
        'official_id_source_conflict': zh.rulesErrorIdSourceConflict,
        'min_engine_required': zh.rulesErrorUnsupportedPack,
        'min_engine_too_new': zh.rulesErrorUnsupportedPack,
        'unsupported_schema': zh.rulesErrorUnsupportedPack,
        'invalid_json': zh.rulesErrorInvalidPack,
        'storage_error': zh.rulesErrorStorage,
        'unknown_xyz': zh.rulesErrorGeneric,
      };
      for (final entry in cases.entries) {
        final text = rulesFeedErrorText(entry.key, zh);
        expect(text, entry.value, reason: entry.key);
        expect(text, isNot(contains(entry.key)), reason: entry.key);
      }
      expect(
        rulesFeedErrorText('network_disabled', zh),
        zh.autoSubErrorNetworkDisabled,
      );
      expect(rulesFeedErrorText('network_error', en), en.rulesErrorNetwork);
      expect(
        rulesFeedErrorText('official_mirror_inconsistent', en),
        en.rulesErrorMirrorInconsistent,
      );
      expect(
        rulesFeedErrorText('min_engine_required', en),
        en.rulesErrorUnsupportedPack,
      );
    });
  });
}
