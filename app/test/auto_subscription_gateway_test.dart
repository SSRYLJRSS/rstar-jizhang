// 订阅更新状态机与网关存储测试（ADR-0082 §5.3/§5.4）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_fetch.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

Map<String, dynamic> _pack({
  String id = 'example.pack',
  int version = 3,
  String? updateUrl,
  String? checkUpdateUrl,
}) => <String, dynamic>{
  'schema': 2,
  'id': id,
  'name': 'Example rules',
  'version': version,
  'minEngine': 2,
  'updateUrl': ?updateUrl,
  'checkUpdateUrl': ?checkUpdateUrl,
  'apps': <Map<String, dynamic>>[
    <String, dynamic>{
      'packageNames': <String>['com.example.app'],
      'scenes': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'example.pay', 'name': '示例支付'},
      ],
      'rules': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'r1',
          'mode': 'a11y',
          'scene': 'example.pay',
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
              'op': 'transform',
              'as': 'amtText',
              'source': 'literal',
              'value': '12.34',
              'ops': <Map<String, dynamic>>[
                <String, dynamic>{'op': 'trim'},
              ],
            },
            <String, dynamic>{
              'op': 'extract',
              'as': 'amt',
              'source': 'value:amtText',
              'kind': 'decimal',
              'required': true,
            },
          ],
          'emit': <String, dynamic>{'type': 'expense', 'amount': '{amt}'},
        },
      ],
    },
  ],
};

List<int> _packBytes(Map<String, dynamic> pack) =>
    utf8.encode(jsonEncode(pack));

Map<String, dynamic> _v2Pack({
  String id = 'example.pack',
  int version = 3,
  int? minEngine = 2,
}) => <String, dynamic>{
  'schema': 2,
  'id': id,
  'name': 'Example v2 rules',
  'version': version,
  'minEngine': ?minEngine,
  'apps': <Map<String, dynamic>>[
    <String, dynamic>{
      'packageNames': <String>['com.example.app'],
      'scenes': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'example.pay', 'name': '示例支付'},
      ],
      'rules': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'r1',
          'mode': 'a11y',
          'scene': 'example.pay',
          'when': <String, dynamic>{},
          'emit': <String, dynamic>{'type': 'expense', 'amount': '{amount}'},
        },
      ],
    },
  ],
};

List<int> _v2PackBytes(Map<String, dynamic> pack) =>
    utf8.encode(jsonEncode(pack));

SubscriptionEntry _entry({
  String? fileKey,
  String id = 'example.pack',
  int version = 2,
  String sourceKind = 'link',
  String? sourceUrl = 'https://example.com/rules.json',
  String? sourceFileName,
  String? updateBaseUrl,
  String? updateUrl,
  String? checkUpdateUrl,
}) => SubscriptionEntry(
  fileKey: fileKey ?? 'a' * 64,
  id: id,
  displayName: 'Example',
  packName: 'Example rules',
  version: version,
  enabled: true,
  valid: true,
  errorCode: null,
  sourceKind: sourceKind,
  sourceUrl: sourceUrl,
  sourceFileName: sourceFileName,
  updateBaseUrl: updateBaseUrl,
  importedAtMs: 1000,
  updatedAtMs: 1000,
  appCount: 1,
  ruleCount: 1,
  meta: SubscriptionPackMeta(
    updateUrl: updateUrl,
    checkUpdateUrl: checkUpdateUrl,
  ),
);

class _FakeFetcher implements SubscriptionFetcher {
  _FakeFetcher(this.responses, {this.events, this.onFetch});
  final Map<String, FetchedBytes> responses;
  final List<String>? events;
  final Future<void> Function(String url)? onFetch;
  final List<String> calls = <String>[];

  @override
  Future<FetchedBytes> fetch(String url) async {
    calls.add(url);
    events?.add('fetch:$url');
    await onFetch?.call(url);
    return responses[url] ?? const FetchedBytes(errorCode: 'network_error');
  }
}

String _wrapper({
  String updateBaseUrl = 'null',
  String displayName = 'My rules',
}) =>
    '{"storageVersion":1,"enabled":true,"importedAtMs":1,"updatedAtMs":1,'
    '"sourceKind":"file","sourceUrl":null,"sourceFileName":"rules.json",'
    '"updateBaseUrl":$updateBaseUrl,"displayName":"$displayName",'
    '"pack":${jsonEncode(_pack(version: 1))},"packSha256":"${'b' * 64}"}';

class _Harness {
  _Harness({
    required SubscriptionEntry entry,
    required String wrapperText,
    required Map<String, FetchedBytes> responses,
    Future<void> Function(String url)? onFetch,
    this.onConfirm,
    this.onWrite,
    this.onReplace,
    this.onReload,
  }) {
    fetcher = _FakeFetcher(responses, events: events, onFetch: onFetch);
    wrapper = utf8.encode(wrapperText);
  }

  final void Function()? onConfirm;
  final void Function()? onWrite;
  final void Function()? onReplace;
  final void Function()? onReload;
  final List<String> events = <String>[];
  late final _FakeFetcher fetcher;
  late List<int> wrapper;
  List<int>? replacedPack;
  int replaceCalls = 0;
  int reloadCalls = 0;
  Object? replaceError;
  final List<UpdateAnchorPrompt> prompts = <UpdateAnchorPrompt>[];
  bool confirmResult = true;

  late final AutoSubscriptionUpdater updater = AutoSubscriptionUpdater(
    readWrapperBytes: (String _) async => wrapper,
    writeWrapperBytes: (String _, List<int> bytes) async {
      events.add('write');
      wrapper = List<int>.of(bytes);
      onWrite?.call();
    },
    replacePack: (List<int> bytes) async {
      events.add('replace');
      replaceCalls++;
      if (replaceError != null) throw replaceError!;
      replacedPack = bytes;
      onReplace?.call();
    },
    reload: () async {
      events.add('reload');
      reloadCalls++;
      onReload?.call();
      return const SubscriptionMutationResult(
        warnings: <String>['file 1: warning'],
        snapshotVersion: 7,
      );
    },
    fetcher: fetcher,
  );

  Future<SubscriptionUpdateResult> run(SubscriptionEntry entry) =>
      updater.update(
        entry,
        confirmAnchor: (UpdateAnchorPrompt prompt) async {
          prompts.add(prompt);
          events.add(prompt.initial ? 'confirm:initial' : 'confirm:host');
          onConfirm?.call();
          return confirmResult;
        },
      );
}

void main() {
  setUp(useNetworkGateForTest);

  test('setWrapperUpdateBaseUrl 只替换顶层字段，pack 字节不变', () {
    final original = utf8.encode(_wrapper());
    final updated = setWrapperUpdateBaseUrl(
      original,
      'https://new.example.com/rules.json',
    );
    final text = utf8.decode(updated);
    expect(
      text,
      contains('"updateBaseUrl":"https://new.example.com/rules.json"'),
    );
    expect(text, contains('"pack":${jsonEncode(_pack(version: 1))}'));
    expect(text, contains('"displayName":"My rules"'));
    final cleared = setWrapperUpdateBaseUrl(updated, null);
    expect(utf8.decode(cleared), contains('"updateBaseUrl":null'));
    // 字段缺失时原样返回。
    final noField = utf8.encode('{"storageVersion":1}');
    expect(setWrapperUpdateBaseUrl(noField, 'https://x.example/'), noField);
  });

  test('链接订阅：检查更新已是最新时结束，不拉全量', () async {
    final entry = _entry(checkUpdateUrl: 'check.json');
    final harness = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/check.json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{"id":"example.pack","version":2}'),
        ),
      },
    );
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.upToDate);
    expect(harness.fetcher.calls, <String>['https://example.com/check.json']);
    expect(harness.replaceCalls, 0);
    expect(harness.reloadCalls, 0);
  });

  test('总开关关闭：订阅更新入口直接失败且零确认零写入零请求', () async {
    NetworkGate.instance.overrideForTest(enabled: false);
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper();
    final harness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{},
    );
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.failed);
    expect(result.errorCode, 'network_disabled');
    expect(harness.events, isEmpty);
    expect(harness.fetcher.calls, isEmpty);
    expect(harness.prompts, isEmpty);
    expect(harness.replaceCalls, 0);
    expect(harness.reloadCalls, 0);
    expect(utf8.decode(harness.wrapper), original);
  });

  test('更新执行中总开关关闭：链接来源、文件锚点不变/变化、检查已是最新四路径都失败且不写盘', () async {
    Future<void> closeGate(String _) async {
      NetworkGate.instance.overrideForTest(enabled: false);
    }

    final link = _entry();
    final linkOriginal = _wrapper();
    final linkHarness = _Harness(
      entry: link,
      wrapperText: linkOriginal,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      },
      onFetch: closeGate,
    );
    final linkResult = await linkHarness.run(link);
    expect(linkResult.outcome, UpdateOutcome.failed);
    expect(linkResult.errorCode, 'network_disabled');
    expect(linkHarness.prompts, isEmpty);
    expect(linkHarness.replaceCalls, 0);
    expect(linkHarness.reloadCalls, 0);
    expect(utf8.decode(linkHarness.wrapper), linkOriginal);

    NetworkGate.instance.overrideForTest(enabled: true);
    final unchanged = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final unchangedOriginal = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final unchangedHarness = _Harness(
      entry: unchanged,
      wrapperText: unchangedOriginal,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      },
      onFetch: closeGate,
    );
    final unchangedResult = await unchangedHarness.run(unchanged);
    expect(unchangedResult.errorCode, 'network_disabled');
    expect(unchangedHarness.prompts, isEmpty);
    expect(unchangedHarness.replaceCalls, 0);
    expect(utf8.decode(unchangedHarness.wrapper), unchangedOriginal);

    NetworkGate.instance.overrideForTest(enabled: true);
    final changed = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final changedOriginal = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final changedHarness = _Harness(
      entry: changed,
      wrapperText: changedOriginal,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(
            _pack(version: 3, updateUrl: 'https://new.example.com/rules.json'),
          ),
        ),
      },
      onFetch: closeGate,
    );
    final changedResult = await changedHarness.run(changed);
    expect(changedResult.errorCode, 'network_disabled');
    expect(changedHarness.prompts, isEmpty);
    expect(changedHarness.replaceCalls, 0);
    expect(utf8.decode(changedHarness.wrapper), changedOriginal);

    NetworkGate.instance.overrideForTest(enabled: true);
    final upToDate = _entry(checkUpdateUrl: 'check.json');
    final upToDateOriginal = _wrapper();
    final upToDateHarness = _Harness(
      entry: upToDate,
      wrapperText: upToDateOriginal,
      responses: <String, FetchedBytes>{
        'https://example.com/check.json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{"id":"example.pack","version":2}'),
        ),
      },
      onFetch: closeGate,
    );
    final upToDateResult = await upToDateHarness.run(upToDate);
    expect(upToDateResult.outcome, UpdateOutcome.failed);
    expect(upToDateResult.errorCode, 'network_disabled');
    expect(upToDateHarness.fetcher.calls, <String>[
      'https://example.com/check.json',
    ]);
    expect(upToDateHarness.prompts, isEmpty);
    expect(upToDateHarness.replaceCalls, 0);
    expect(utf8.decode(upToDateHarness.wrapper), upToDateOriginal);
  });

  test('确认与锚点写入期间翻关：回滚 pre-request wrapper，不请求不替换', () async {
    void closeGate() {
      NetworkGate.instance.overrideForTest(enabled: false);
    }

    final initial = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final initialOriginal = _wrapper();
    final confirmHarness = _Harness(
      entry: initial,
      wrapperText: initialOriginal,
      responses: <String, FetchedBytes>{},
      onConfirm: closeGate,
    );
    final confirmResult = await confirmHarness.run(initial);
    expect(confirmResult.outcome, UpdateOutcome.failed);
    expect(confirmResult.errorCode, 'network_disabled');
    expect(confirmHarness.prompts, hasLength(1));
    expect(confirmHarness.events, <String>['confirm:initial']);
    expect(confirmHarness.fetcher.calls, isEmpty);
    expect(utf8.decode(confirmHarness.wrapper), initialOriginal);

    NetworkGate.instance.overrideForTest(enabled: true);
    final writeHarness = _Harness(
      entry: initial,
      wrapperText: initialOriginal,
      responses: <String, FetchedBytes>{},
      onWrite: closeGate,
    );
    final writeResult = await writeHarness.run(initial);
    expect(writeResult.outcome, UpdateOutcome.failed);
    expect(writeResult.errorCode, 'network_disabled');
    expect(writeHarness.fetcher.calls, isEmpty);
    expect(writeHarness.replaceCalls, 0);
    expect(utf8.decode(writeHarness.wrapper), initialOriginal);

    NetworkGate.instance.overrideForTest(enabled: true);
    final changed = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final changedOriginal = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final secondWriteHarness = _Harness(
      entry: changed,
      wrapperText: changedOriginal,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(
            _pack(version: 3, updateUrl: 'https://new.example.com/rules.json'),
          ),
        ),
      },
      onWrite: closeGate,
    );
    final secondWriteResult = await secondWriteHarness.run(changed);
    expect(secondWriteResult.outcome, UpdateOutcome.failed);
    expect(secondWriteResult.errorCode, 'network_disabled');
    expect(secondWriteHarness.replaceCalls, 0);
    expect(utf8.decode(secondWriteHarness.wrapper), changedOriginal);
  });

  test('replacePack 或 reload 期间翻关：本地提交保持成功，不回滚 wrapper', () async {
    void closeGate() {
      NetworkGate.instance.overrideForTest(enabled: false);
    }

    final entry = _entry();
    final bytes = _packBytes(_pack(version: 3));
    final original = _wrapper();
    final replaceHarness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: bytes,
        ),
      },
      onReplace: closeGate,
    );
    final replaceResult = await replaceHarness.run(entry);
    expect(replaceResult.outcome, UpdateOutcome.updated);
    expect(replaceResult.errorCode, isNull);
    expect(replaceHarness.replaceCalls, 1);
    expect(replaceHarness.replacedPack, bytes);
    expect(replaceHarness.reloadCalls, 1);
    expect(utf8.decode(replaceHarness.wrapper), original);

    NetworkGate.instance.overrideForTest(enabled: true);
    final reloadHarness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: bytes,
        ),
      },
      onReload: closeGate,
    );
    final reloadResult = await reloadHarness.run(entry);
    expect(reloadResult.outcome, UpdateOutcome.updated);
    expect(reloadHarness.replaceCalls, 1);
    expect(reloadHarness.reloadCalls, 1);
    expect(utf8.decode(reloadHarness.wrapper), original);
  });

  test('抓取结果 network_disabled 原样透传：检查失败不回退全量，全量失败不落 network_error', () async {
    final checked = _entry(checkUpdateUrl: 'check.json');
    final checkedHarness = _Harness(
      entry: checked,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/check.json': const FetchedBytes(
          errorCode: 'network_disabled',
        ),
      },
    );
    final checkedResult = await checkedHarness.run(checked);
    expect(checkedResult.outcome, UpdateOutcome.failed);
    expect(checkedResult.errorCode, 'network_disabled');
    expect(checkedHarness.fetcher.calls, <String>[
      'https://example.com/check.json',
    ]);

    final full = _entry();
    final fullHarness = _Harness(
      entry: full,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': const FetchedBytes(
          errorCode: 'network_disabled',
        ),
      },
    );
    final fullResult = await fullHarness.run(full);
    expect(fullResult.outcome, UpdateOutcome.failed);
    expect(fullResult.errorCode, 'network_disabled');
    expect(fullHarness.replaceCalls, 0);
  });

  test('订阅错误码与中英文文案透传 network_disabled', () {
    expect(errorCodeOf(const NetworkDisabledException()), 'network_disabled');
    expect(
      errorCodeOf(AlipanException('联网总开关已关闭', code: 'network_disabled')),
      'network_disabled',
    );
    expect(
      errorCodeOf(const AutoSubException('network_disabled')),
      'network_disabled',
    );
    expect(errorCodeOf('network_disabled: 联网总开关已关闭'), 'network_disabled');
    expect(
      subscriptionErrorText('network_disabled', const RstarStringsZh()),
      '联网总开关已关闭，暂不能更新订阅。可在「设置 → 联网控制」开启。',
    );
    expect(
      subscriptionErrorText('network_disabled', const RstarStringsEn()),
      "Network master switch is off, so subscriptions can't be updated. Turn it on in Settings → Network controls.",
    );
  });

  test(
    'BridgeAutoSubscriptionGateway.fetchLinkPack 透传 network_disabled',
    () async {
      final gateway = BridgeAutoSubscriptionGateway(
        fetcher: _FakeFetcher(<String, FetchedBytes>{
          'https://example.com/rules.json': const FetchedBytes(
            errorCode: 'network_disabled',
          ),
        }),
      );
      await expectLater(
        gateway.fetchLinkPack('https://example.com/rules.json'),
        throwsA(
          isA<AutoSubException>().having(
            (AutoSubException e) => e.code,
            'code',
            'network_disabled',
          ),
        ),
      );
    },
  );

  test('BridgeAutoSubscriptionGateway.fetchLinkPack 返回后翻关：不再解析或提交', () async {
    final gateway = BridgeAutoSubscriptionGateway(
      fetcher: _FakeFetcher(
        <String, FetchedBytes>{
          'https://example.com/rules.json': FetchedBytes(
            status: 200,
            bytes: _packBytes(_pack(version: 3)),
          ),
        },
        onFetch: (_) async {
          NetworkGate.instance.overrideForTest(enabled: false);
        },
      ),
    );
    await expectLater(
      gateway.fetchLinkPack('https://example.com/rules.json'),
      throwsA(
        isA<AutoSubException>().having(
          (AutoSubException e) => e.code,
          'code',
          'network_disabled',
        ),
      ),
    );
  });

  test('链接订阅：检查失败/id 不符回退全量并成功更新，包内异 host updateUrl 仅信息告警', () async {
    final entry = _entry(checkUpdateUrl: 'check.json');
    final fullBytes = _packBytes(
      _pack(version: 3, updateUrl: 'https://other.example.com/rules.json'),
    );
    final harness = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/check.json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{"id":"someone.else","version":9}'),
        ),
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: fullBytes,
        ),
      },
    );
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.updated);
    expect(harness.fetcher.calls, <String>[
      'https://example.com/check.json',
      'https://example.com/rules.json',
    ]);
    expect(harness.replacedPack, fullBytes);
    expect(harness.reloadCalls, 1);
    expect(result.mutation?.snapshotVersion, 7);
    expect(result.mutation?.warnings, <String>['file 1: warning']);
    expect(result.infoWarnings, contains('updateUrl_host_ignored'));
    // 链接订阅不使用包内 updateUrl，wrapper 不动。
    expect(harness.events.where((e) => e == 'write'), isEmpty);
  });

  test('链接订阅：checkUpdateUrl 为绝对/协议相对/异 host 时不请求检查', () async {
    for (final check in <String>[
      'https://example.com/check.json',
      '//example.com/check.json',
      'https://evil.example/check.json',
    ]) {
      final entry = _entry(checkUpdateUrl: check);
      final harness = _Harness(
        entry: entry,
        wrapperText: _wrapper(),
        responses: <String, FetchedBytes>{
          'https://example.com/rules.json': FetchedBytes(
            status: 200,
            bytes: _packBytes(_pack(version: 3)),
          ),
        },
      );
      final result = await harness.run(entry);
      expect(result.outcome, UpdateOutcome.updated, reason: check);
      expect(harness.fetcher.calls, <String>['https://example.com/rules.json']);
    }
  });

  test('链接订阅：全量 id 不符/版本未前进报错且旧包不变', () async {
    final entry = _entry();
    final mismatch = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(id: 'other.pack', version: 3)),
        ),
      },
    );
    final r1 = await mismatch.run(entry);
    expect(r1.outcome, UpdateOutcome.failed);
    expect(r1.errorCode, 'id_mismatch');
    expect(mismatch.replaceCalls, 0);

    final sameVersion = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 2)),
        ),
      },
    );
    final r2 = await sameVersion.run(entry);
    expect(r2.outcome, UpdateOutcome.failed);
    expect(r2.errorCode, 'version_not_advanced');
    expect(sameVersion.replaceCalls, 0);

    final badJson = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{bad'),
        ),
      },
    );
    final r3 = await badJson.run(entry);
    expect(r3.outcome, UpdateOutcome.failed);
    expect(r3.errorCode, 'invalid_json');
  });

  test('文件订阅首次更新：确认后写锚点再请求，成功更新', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final harness = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      },
    );
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.updated);
    expect(harness.prompts, hasLength(1));
    expect(harness.prompts.first.initial, isTrue);
    expect(harness.prompts.first.newHost, 'example.com');
    expect(harness.events, <String>[
      'confirm:initial',
      'write',
      'fetch:https://example.com/rules.json',
      'replace',
      'reload',
    ]);
    final text = utf8.decode(harness.wrapper);
    expect(text, contains('"updateBaseUrl":"https://example.com/rules.json"'));
    expect(harness.replacedPack, isNotNull);
  });

  test('文件订阅首次更新：取消不发请求不写锚点；无 updateUrl 直接失败', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final cancelled = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{},
    )..confirmResult = false;
    final r = await cancelled.run(entry);
    expect(r.outcome, UpdateOutcome.cancelled);
    expect(cancelled.fetcher.calls, isEmpty);
    expect(cancelled.events, <String>['confirm:initial']);
    expect(utf8.decode(cancelled.wrapper), contains('"updateBaseUrl":null'));

    final noUrl = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
    );
    final none = _Harness(
      entry: noUrl,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{},
    );
    final r2 = await none.run(noUrl);
    expect(r2.outcome, UpdateOutcome.failed);
    expect(r2.errorCode, 'invalid_update_url');
    expect(none.prompts, isEmpty);
  });

  test('文件订阅首次更新：全量失败恢复旧锚点（原 null）', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper();
    final harness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': const FetchedBytes(
          errorCode: 'network_error',
        ),
      },
    );
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.failed);
    expect(result.errorCode, 'network_error');
    expect(harness.replaceCalls, 0);
    expect(utf8.decode(harness.wrapper), original);
    expect(harness.events, <String>[
      'confirm:initial',
      'write',
      'fetch:https://example.com/rules.json',
      'write',
    ]);
  });

  test('文件订阅首次更新：初始锚点提升后 replacePack 失败回滚到原无锚点 wrapper 且旧包不变', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper();
    final harness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      },
    )..replaceError = const AutoSubException('storage_error');

    final result = await harness.run(entry);

    expect(result.outcome, UpdateOutcome.failed);
    expect(result.errorCode, 'storage_error');
    expect(harness.prompts, hasLength(1));
    expect(harness.prompts.single.initial, isTrue);
    expect(harness.replaceCalls, 1);
    expect(harness.replacedPack, isNull, reason: 'replacePack 失败，旧包保持不变');
    expect(
      utf8.decode(harness.wrapper),
      original,
      reason: '初始提升的锚点必须随 replacePack 失败回滚',
    );
    expect(utf8.decode(harness.wrapper), contains('"updateBaseUrl":null'));
    expect(harness.reloadCalls, 0);
  });

  test('文件订阅已有锚点：更新包换 host 必须再确认；取消保留旧包旧锚点', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final bytes = _packBytes(
      _pack(version: 3, updateUrl: 'https://new.example.com/rules.json'),
    );
    final cancel = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: bytes,
        ),
      },
    )..confirmResult = false;
    final r = await cancel.run(entry);
    expect(r.outcome, UpdateOutcome.cancelled);
    expect(cancel.prompts.single.initial, isFalse);
    expect(cancel.prompts.single.oldHost, 'example.com');
    expect(cancel.prompts.single.newHost, 'new.example.com');
    expect(cancel.replaceCalls, 0);
    expect(utf8.decode(cancel.wrapper), original);

    final confirm = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: bytes,
        ),
      },
    );
    final r2 = await confirm.run(entry);
    expect(r2.outcome, UpdateOutcome.updated);
    expect(
      utf8.decode(confirm.wrapper),
      contains('"updateBaseUrl":"https://new.example.com/rules.json"'),
    );
    expect(confirm.replacedPack, bytes);
  });

  test('文件订阅已有锚点：同 host 路径变化同步锚点且无需确认；无 updateUrl 保留锚点', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final moved = _Harness(
      entry: entry,
      wrapperText: _wrapper(updateBaseUrl: '"https://example.com/rules.json"'),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(
            _pack(version: 3, updateUrl: 'https://example.com/v2/rules.json'),
          ),
        ),
      },
    );
    final r = await moved.run(entry);
    expect(r.outcome, UpdateOutcome.updated);
    expect(moved.prompts, isEmpty);
    expect(
      utf8.decode(moved.wrapper),
      contains('"updateBaseUrl":"https://example.com/v2/rules.json"'),
    );

    final noUrl = _Harness(
      entry: entry,
      wrapperText: _wrapper(updateBaseUrl: '"https://example.com/rules.json"'),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      },
    );
    final r2 = await noUrl.run(entry);
    expect(r2.outcome, UpdateOutcome.updated);
    expect(noUrl.events.where((e) => e == 'write'), isEmpty);
    expect(
      utf8.decode(noUrl.wrapper),
      contains('"updateBaseUrl":"https://example.com/rules.json"'),
    );
  });

  test('文件订阅新包 updateUrl 非法拒绝写入', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final harness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(
            _pack(version: 3, updateUrl: 'http://example.com/rules.json'),
          ),
        ),
      },
    );
    final r = await harness.run(entry);
    expect(r.outcome, UpdateOutcome.failed);
    expect(r.errorCode, 'invalid_update_url');
    expect(harness.prompts, isEmpty);
    expect(harness.replaceCalls, 0);
    expect(utf8.decode(harness.wrapper), original);
  });

  test('文件订阅 replacePack 失败回滚锚点改动', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
    );
    final original = _wrapper(
      updateBaseUrl: '"https://example.com/rules.json"',
    );
    final harness = _Harness(
      entry: entry,
      wrapperText: original,
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(
            _pack(version: 3, updateUrl: 'https://example.com/v2/rules.json'),
          ),
        ),
      },
    )..replaceError = const AutoSubException('storage_error');
    final r = await harness.run(entry);
    expect(r.outcome, UpdateOutcome.failed);
    expect(r.errorCode, 'storage_error');
    expect(utf8.decode(harness.wrapper), original);
  });

  test('文件订阅锚点下的相对 checkUpdateUrl：已是最新时结束', () async {
    final entry = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateBaseUrl: 'https://example.com/rules.json',
      checkUpdateUrl: 'check.json',
    );
    final harness = _Harness(
      entry: entry,
      wrapperText: _wrapper(updateBaseUrl: '"https://example.com/rules.json"'),
      responses: <String, FetchedBytes>{
        'https://example.com/check.json': FetchedBytes(
          status: 200,
          bytes: utf8.encode('{"id":"example.pack","version":2}'),
        ),
      },
    );
    final r = await harness.run(entry);
    expect(r.outcome, UpdateOutcome.upToDate);
    expect(harness.fetcher.calls, <String>['https://example.com/check.json']);
  });

  test('列表排序：有效项 importedAtMs+id，损坏项排后', () {
    SubscriptionEntry valid(String id, int ms) => SubscriptionEntry(
      fileKey: id,
      id: id,
      displayName: id,
      packName: id,
      version: 1,
      enabled: true,
      valid: true,
      errorCode: null,
      sourceKind: 'link',
      sourceUrl: 'https://example.com/a',
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: ms,
      updatedAtMs: ms,
      appCount: 1,
      ruleCount: 1,
    );
    SubscriptionEntry corrupt(String key) => SubscriptionEntry(
      fileKey: key,
      id: null,
      displayName: '',
      packName: '',
      version: 0,
      enabled: false,
      valid: false,
      errorCode: 'invalid_json',
      sourceKind: '',
      sourceUrl: null,
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: 0,
      updatedAtMs: 0,
      appCount: 0,
      ruleCount: 0,
    );
    final sorted = sortSubscriptionEntries(<SubscriptionEntry>[
      corrupt('ff'),
      valid('b', 100),
      valid('a', 200),
      valid('c', 100),
      corrupt('aa'),
    ]);
    expect(sorted.map((e) => e.id ?? e.fileKey).toList(), <String>[
      'b',
      'c',
      'a',
      'aa',
      'ff',
    ]);
  });

  test('更新地址可用性与非法提示', () {
    final link = _entry();
    expect(entryHasUpdateAddress(link), isTrue);
    expect(entryUpdateAddressInvalid(link), isFalse);

    final fileNoAnchor = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'a.json',
      updateUrl: 'https://example.com/rules.json',
    );
    expect(entryHasUpdateAddress(fileNoAnchor), isTrue);
    expect(entryUpdateAddressInvalid(fileNoAnchor), isFalse);

    final fileBad = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'a.json',
      updateUrl: 'http://example.com/rules.json',
    );
    expect(entryHasUpdateAddress(fileBad), isFalse);
    expect(entryUpdateAddressInvalid(fileBad), isTrue);

    final fileNoUrl = _entry(
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'a.json',
    );
    expect(entryHasUpdateAddress(fileNoUrl), isFalse);
    expect(entryUpdateAddressInvalid(fileNoUrl), isFalse);

    final corrupt = SubscriptionEntry(
      fileKey: 'k',
      id: null,
      displayName: '',
      packName: '',
      version: 0,
      enabled: false,
      valid: false,
      errorCode: 'invalid_json',
      sourceKind: '',
      sourceUrl: null,
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: 0,
      updatedAtMs: 0,
      appCount: 0,
      ruleCount: 0,
    );
    expect(entryHasUpdateAddress(corrupt), isFalse);
  });

  test('BridgeAutoSubscriptionGateway：列表元数据读取、导入/改名/启停/删除调用 M1 API 并 reload', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-sub-gw-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final subDir = Directory(
      '${dir.path}${Platform.pathSeparator}subscriptions',
    );
    await subDir.create(recursive: true);
    final keyA = 'a' * 64;
    final wrapperA = <String, dynamic>{
      'storageVersion': 1,
      'enabled': true,
      'importedAtMs': 100,
      'updatedAtMs': 100,
      'sourceKind': 'link',
      'sourceUrl': 'https://example.com/rules.json',
      'sourceFileName': null,
      'updateBaseUrl': null,
      'displayName': null,
      'pack': _pack(version: 1, updateUrl: 'https://example.com/rules.json'),
      'packSha256': 'c' * 64,
    };
    await File('${subDir.path}${Platform.pathSeparator}$keyA.json')
        .writeAsString(jsonEncode(wrapperA));

    RuleSubscriptionDto dto({
      required String? id,
      required String fileKey,
      required int importedAt,
      required bool valid,
      String? errorCode,
      String sourceKind = 'link',
    }) => RuleSubscriptionDto(
      id: id,
      fileKey: fileKey,
      displayName: id == null ? null : 'Shown',
      packName: id == null ? '' : 'Pack',
      version: id == null ? 0 : 1,
      enabled: valid,
      valid: valid,
      errorCode: errorCode,
      sourceKind: sourceKind,
      sourceUrl: id == null ? null : 'https://example.com/rules.json',
      sourceFileName: null,
      updateBaseUrl: null,
      importedAtMs: importedAt,
      updatedAtMs: importedAt,
      appCount: 1,
      ruleCount: 1,
    );

    final calls = <String>[];
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => dir.path,
      listDtos: () async => <RuleSubscriptionDto>[
        dto(id: 'later', fileKey: 'b' * 64, importedAt: 200, valid: true),
        dto(
          id: null,
          fileKey: 'f' * 64,
          importedAt: 0,
          valid: false,
          errorCode: 'invalid_json',
        ),
        dto(id: 'example.pack', fileKey: keyA, importedAt: 100, valid: true),
      ],
      importer:
          ({
            required List<int> packBytes,
            String? displayName,
            required String sourceKind,
            String? sourceUrl,
            String? sourceFileName,
            required bool forceUpdate,
          }) async {
            calls.add(
              'import:$sourceKind:${displayName ?? '-'}:${forceUpdate ? 1 : 0}',
            );
            return dto(
              id: 'example.pack',
              fileKey: keyA,
              importedAt: 1,
              valid: true,
            );
          },
      updater: ({required List<int> packBytes}) async {
        calls.add('update:${packBytes.length}');
        return dto(
          id: 'example.pack',
          fileKey: keyA,
          importedAt: 1,
          valid: true,
        );
      },
      renamer: ({required String id, required String displayName}) async {
        calls.add('rename:$id:$displayName');
        return dto(id: id, fileKey: keyA, importedAt: 1, valid: true);
      },
      enabler: ({required String id, required bool enabled}) async {
        calls.add('enable:$id:$enabled');
        return dto(id: id, fileKey: keyA, importedAt: 1, valid: true);
      },
      deleter: ({required String id}) async => calls.add('delete:$id'),
      corruptDeleter: ({required String fileKey}) async =>
          calls.add('deleteFile:$fileKey'),
      reloader: () async {
        calls.add('reload');
        return SubscriptionsReloadDto(
          snapshotVersion: BigInt.from(9),
          packCount: 1,
          watch: <String>[],
          notice: <String>[],
          ocr: <String>[],
          warnings: <String>['file 1: invalid_json'],
        );
      },
      fetcher: _FakeFetcher(<String, FetchedBytes>{
        'https://example.com/new.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 4)),
        ),
      }),
    );

    final list = await gateway.listSubscriptions();
    expect(list.map((e) => e.id ?? e.fileKey).toList(), <String>[
      'example.pack',
      'later',
      'f' * 64,
    ]);
    expect(list.first.meta.updateUrl, 'https://example.com/rules.json');
    expect(list.first.meta.author, isNull);

    final imported = await gateway.importPack(
      packBytes: _packBytes(_pack(version: 3)),
      displayName: 'My name',
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      forceUpdate: true,
    );
    expect(imported.snapshotVersion, 9);
    expect(imported.warnings, <String>['file 1: invalid_json']);

    await gateway.renameSubscription(
      id: 'example.pack',
      displayName: 'Renamed',
    );
    await gateway.setSubscriptionEnabled(id: 'example.pack', enabled: false);
    await gateway.deleteSubscription(id: 'example.pack');
    await gateway.deleteCorruptSubscription(fileKey: 'f' * 64);
    expect(calls, <String>[
      'import:file:My name:1',
      'reload',
      'rename:example.pack:Renamed',
      'reload',
      'enable:example.pack:false',
      'reload',
      'delete:example.pack',
      'reload',
      'deleteFile:${'f' * 64}',
      'reload',
    ]);

    final fetched = await gateway.fetchLinkPack('https://example.com/new.json');
    expect(fetched.version, 4);
    await expectLater(
      gateway.fetchLinkPack('http://example.com/new.json'),
      throwsA(
        isA<AutoSubException>().having((e) => e.code, 'code', 'invalid_url'),
      ),
    );
  });

  test('BridgeAutoSubscriptionGateway：错误码从异常字符串映射，失败不吞', () async {
    final gateway = BridgeAutoSubscriptionGateway(
      listDtos: () async => throw 'storage_error',
      importer: ({
        required List<int> packBytes,
        String? displayName,
        required String sourceKind,
        String? sourceUrl,
        String? sourceFileName,
        required bool forceUpdate,
      }) async => throw 'version_not_advanced',
      reloader: () async => SubscriptionsReloadDto(
        snapshotVersion: BigInt.from(1),
        packCount: 0,
        watch: <String>[],
        notice: <String>[],
        ocr: <String>[],
        warnings: <String>[],
      ),
    );
    await expectLater(
      gateway.listSubscriptions(),
      throwsA(
        isA<AutoSubException>().having((e) => e.code, 'code', 'storage_error'),
      ),
    );
    await expectLater(
      gateway.importPack(
        packBytes: const <int>[],
        sourceKind: 'link',
        sourceUrl: 'https://example.com/a',
        forceUpdate: false,
      ),
      throwsA(
        isA<AutoSubException>().having(
          (e) => e.code,
          'code',
          'version_not_advanced',
        ),
      ),
    );
  });

  test('BridgeAutoSubscriptionGateway：文件订阅更新通过真实 wrapper 文件写入锚点', () async {
    final dir = await Directory.systemTemp.createTemp('rstar-sub-upd-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final subDir = Directory(
      '${dir.path}${Platform.pathSeparator}subscriptions',
    );
    await subDir.create(recursive: true);
    const fileKey = 'd';
    final key = fileKey * 64;
    final wrapperText = _wrapper();
    await File('${subDir.path}${Platform.pathSeparator}$key.json')
        .writeAsString(wrapperText);
    String? replacedWrapperBeforeUpdate;
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => dir.path,
      updater: ({required List<int> packBytes}) async {
        // Rust update_pack 读取当前 wrapper 并保留 updateBaseUrl。
        final wrapperFile = File(
          '${subDir.path}${Platform.pathSeparator}$key.json',
        );
        replacedWrapperBeforeUpdate = await wrapperFile.readAsString();
        return RuleSubscriptionDto(
          id: 'example.pack',
          fileKey: key,
          displayName: 'My rules',
          packName: 'Example rules',
          version: 3,
          enabled: true,
          valid: true,
          errorCode: null,
          sourceKind: 'file',
          sourceUrl: null,
          sourceFileName: 'rules.json',
          updateBaseUrl: 'https://example.com/rules.json',
          importedAtMs: 1,
          updatedAtMs: 2,
          appCount: 1,
          ruleCount: 1,
        );
      },
      reloader: () async => SubscriptionsReloadDto(
        snapshotVersion: BigInt.from(3),
        packCount: 1,
        watch: <String>[],
        notice: <String>[],
        ocr: <String>[],
        warnings: <String>[],
      ),
      fetcher: _FakeFetcher(<String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _packBytes(_pack(version: 3)),
        ),
      }),
    );
    final entry = _entry(
      fileKey: key,
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      updateUrl: 'https://example.com/rules.json',
    );
    final result = await gateway.updateSubscription(
      entry,
      confirmAnchor: (UpdateAnchorPrompt prompt) async => true,
    );
    expect(result.outcome, UpdateOutcome.updated);
    expect(
      replacedWrapperBeforeUpdate,
      contains('"updateBaseUrl":"https://example.com/rules.json"'),
    );
  });

  test('A13: BridgeError 带 RULE_ERR: 前缀时正确提取稳定错误码', () async {
    expect(
      errorCodeOf(const BridgeError(message: 'RULE_ERR:version_not_advanced')),
      'version_not_advanced',
    );
    expect(
      errorCodeOf(
        const BridgeError(message: 'RULE_ERR:id_mismatch: pack id differs'),
      ),
      'id_mismatch',
    );
    final gateway = BridgeAutoSubscriptionGateway(
      rulesDirProvider: () async => '',
      listDtos: () async => throw const BridgeError(
        message: 'RULE_ERR:storage_error: unavailable',
      ),
    );
    expect(
      () => gateway.listSubscriptions(),
      throwsA(
        isA<AutoSubException>().having(
          (AutoSubException e) => e.code,
          'code',
          'storage_error',
        ),
      ),
    );
  });

  test(
    'B7: 真实 AutoSubscriptionUpdater 在途联网总开关关闭时零写入/不 replacePack/不 reload',
    () async {
      var networkBlock = null as String?;
      var replaceCalls = 0;
      var reloadCalls = 0;
      final wroteWrappers = <List<int>>[];
      final initialWrapper = utf8.encode(_wrapper(updateBaseUrl: 'null'));
      final entry = _entry(
        sourceKind: 'file',
        sourceUrl: null,
        sourceFileName: 'rules.json',
        updateUrl: 'https://example.com/rules.json',
      );
      final fetcher = _DelayedConsentFetcher(
        bytes: _packBytes(_pack(version: 2)),
        onFetch: () => networkBlock = 'network_disabled',
      );
      final updater = AutoSubscriptionUpdater(
        readWrapperBytes: (String _) async => List<int>.of(initialWrapper),
        writeWrapperBytes: (String _, List<int> bytes) async {
          wroteWrappers.add(List<int>.of(bytes));
        },
        replacePack: (List<int> _) async {
          replaceCalls++;
        },
        reload: () async {
          reloadCalls++;
          return const SubscriptionMutationResult(
            warnings: <String>[],
            snapshotVersion: 2,
          );
        },
        fetcher: fetcher,
        networkGuard: () async => networkBlock,
      );
      final result = await updater.update(
        entry,
        confirmAnchor: (UpdateAnchorPrompt _) async => true,
      );
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'network_disabled');
      expect(replaceCalls, 0);
      expect(reloadCalls, 0);
      // 锚点写入后若在途关闭联网总开关，必须回滚到初始 wrapper 字节。
      expect(wroteWrappers.last, initialWrapper);
    },
  );

  test(
    'v2 链接更新：Dart 封套 min_engine_required 时不写 wrapper、不 replacePack',
    () async {
      final entry = _entry();
      final harness = _Harness(
        entry: entry,
        wrapperText: _wrapper(),
        responses: <String, FetchedBytes>{
          'https://example.com/rules.json': FetchedBytes(
            status: 200,
            bytes: _v2PackBytes(_v2Pack(version: 3, minEngine: 1)),
          ),
        },
      );
      final before = List<int>.of(harness.wrapper);
      final result = await harness.run(entry);
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'min_engine_required');
      expect(harness.wrapper, before);
      expect(harness.replaceCalls, 0);
      expect(harness.events, isNot(contains('write')));
    },
  );

  test('v2 链接更新：Rust 拒绝（min_engine_required）时失败且 wrapper 不变', () async {
    final entry = _entry();
    final harness = _Harness(
      entry: entry,
      wrapperText: _wrapper(),
      responses: <String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _v2PackBytes(_v2Pack(version: 3, minEngine: 2)),
        ),
      },
    );
    harness.replaceError = const BridgeError(
      message: 'RULE_ERR:min_engine_required',
    );
    final before = List<int>.of(harness.wrapper);
    final result = await harness.run(entry);
    expect(result.outcome, UpdateOutcome.failed);
    expect(result.errorCode, 'min_engine_required');
    expect(harness.wrapper, before);
    expect(harness.replaceCalls, 1);
  });

  test('BridgeAutoSubscriptionGateway.fetchLinkPack：v2 minEngine<2 抛 min_engine_required', () async {
    final gateway = BridgeAutoSubscriptionGateway(
      fetcher: _FakeFetcher(<String, FetchedBytes>{
        'https://example.com/rules.json': FetchedBytes(
          status: 200,
          bytes: _v2PackBytes(_v2Pack(minEngine: 1)),
        ),
      }),
    );
    await expectLater(
      gateway.fetchLinkPack('https://example.com/rules.json'),
      throwsA(
        isA<AutoSubException>()
            .having(
              (AutoSubException e) => e.code,
              'code',
              'min_engine_required',
            )
            .having((AutoSubException e) => e.field, 'field', 'minEngine'),
      ),
    );
  });

  test(
    'BridgeAutoSubscriptionGateway：Rust 拒绝 v2 包（min_engine_required）不落盘、原订阅不变',
    () async {
      final dir = await Directory.systemTemp.createTemp('rstar-sub-v2-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final subDir = Directory(
        '${dir.path}${Platform.pathSeparator}subscriptions',
      );
      await subDir.create(recursive: true);
      final key = 'a' * 64;
      final wrapperFile = File(
        '${subDir.path}${Platform.pathSeparator}$key.json',
      );
      final originalWrapper = utf8.encode(_wrapper());
      await wrapperFile.writeAsBytes(originalWrapper);

      var reloadCalls = 0;
      final gateway = BridgeAutoSubscriptionGateway(
        rulesDirProvider: () async => dir.path,
        listDtos: () async => <RuleSubscriptionDto>[
          RuleSubscriptionDto(
            id: 'example.pack',
            fileKey: key,
            displayName: 'Example',
            packName: 'Example rules',
            version: 2,
            enabled: true,
            valid: true,
            errorCode: null,
            sourceKind: 'link',
            sourceUrl: 'https://example.com/rules.json',
            sourceFileName: null,
            updateBaseUrl: null,
            importedAtMs: 1000,
            updatedAtMs: 1000,
            appCount: 1,
            ruleCount: 1,
          ),
        ],
        importer:
            ({
              required List<int> packBytes,
              String? displayName,
              required String sourceKind,
              String? sourceUrl,
              String? sourceFileName,
              required bool forceUpdate,
            }) async => throw const BridgeError(
              message: 'RULE_ERR:min_engine_required',
            ),
        updater: ({required List<int> packBytes}) async =>
            throw const BridgeError(message: 'RULE_ERR:min_engine_required'),
        reloader: () async {
          reloadCalls++;
          return SubscriptionsReloadDto(
            snapshotVersion: BigInt.from(1),
            packCount: 1,
            watch: <String>[],
            notice: <String>[],
            ocr: <String>[],
            warnings: <String>[],
          );
        },
        fetcher: _FakeFetcher(<String, FetchedBytes>{
          'https://example.com/rules.json': FetchedBytes(
            status: 200,
            bytes: _v2PackBytes(_v2Pack(version: 3, minEngine: 2)),
          ),
        }),
      );

      await expectLater(
        gateway.importPack(
          packBytes: _v2PackBytes(_v2Pack(version: 3, minEngine: 2)),
          sourceKind: 'link',
          sourceUrl: 'https://example.com/rules.json',
          forceUpdate: true,
        ),
        throwsA(
          isA<AutoSubException>().having(
            (AutoSubException e) => e.code,
            'code',
            'min_engine_required',
          ),
        ),
      );
      expect(await wrapperFile.readAsBytes(), originalWrapper);

      final result = await gateway.updateSubscription(
        _entry(fileKey: key, version: 2),
        confirmAnchor: (UpdateAnchorPrompt _) async => true,
      );
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'min_engine_required');
      expect(await wrapperFile.readAsBytes(), originalWrapper);
      expect(reloadCalls, 0);
    },
  );

  test(
    'BridgeAutoSubscriptionGateway：链接更新包 min_engine_required 失败且 wrapper 文件不变',
    () async {
      final dir = await Directory.systemTemp.createTemp('rstar-sub-v2-link-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final subDir = Directory(
        '${dir.path}${Platform.pathSeparator}subscriptions',
      );
      await subDir.create(recursive: true);
      final key = 'b' * 64;
      final wrapperFile = File(
        '${subDir.path}${Platform.pathSeparator}$key.json',
      );
      final originalWrapper = utf8.encode(_wrapper());
      await wrapperFile.writeAsBytes(originalWrapper);

      var updateCalls = 0;
      var reloadCalls = 0;
      final gateway = BridgeAutoSubscriptionGateway(
        rulesDirProvider: () async => dir.path,
        listDtos: () async => const <RuleSubscriptionDto>[],
        updater: ({required List<int> packBytes}) async {
          updateCalls++;
          throw StateError('replacePack must not run after Dart rejection');
        },
        reloader: () async {
          reloadCalls++;
          return SubscriptionsReloadDto(
            snapshotVersion: BigInt.from(1),
            packCount: 1,
            watch: <String>[],
            notice: <String>[],
            ocr: <String>[],
            warnings: <String>[],
          );
        },
        fetcher: _FakeFetcher(<String, FetchedBytes>{
          'https://example.com/rules.json': FetchedBytes(
            status: 200,
            bytes: _v2PackBytes(_v2Pack(version: 3, minEngine: 1)),
          ),
        }),
      );

      final result = await gateway.updateSubscription(
        _entry(fileKey: key, version: 2),
        confirmAnchor: (UpdateAnchorPrompt _) async => true,
      );
      expect(result.outcome, UpdateOutcome.failed);
      expect(result.errorCode, 'min_engine_required');
      expect(updateCalls, 0);
      expect(reloadCalls, 0);
      expect(await wrapperFile.readAsBytes(), originalWrapper);
    },
  );

  test('min_engine_required：中英文用户可见文案与 RULE_ERR 前缀映射', () {
    const zh = RstarStringsZh();
    const en = RstarStringsEn();
    expect(
      subscriptionErrorText('min_engine_required', zh),
      '此规则包需要更新版本的引擎，请升级应用后再导入',
    );
    expect(
      subscriptionErrorText('min_engine_required', en),
      'This rule pack requires a newer engine; please update the app and import it again',
    );
    expect(
      ruleErrorText(
        const BridgeError(message: 'RULE_ERR:min_engine_required'),
        zh,
      ),
      '此规则包需要更新版本的引擎，请升级应用后再导入',
    );
    expect(
      errorCodeOf(const BridgeError(message: 'RULE_ERR:min_engine_required')),
      'min_engine_required',
    );
  });
}

class _DelayedConsentFetcher implements SubscriptionFetcher {
  _DelayedConsentFetcher({required this.bytes, required this.onFetch});

  final List<int> bytes;
  final void Function() onFetch;

  @override
  Future<FetchedBytes> fetch(String url) async {
    await Future<void>.delayed(Duration.zero);
    onFetch();
    return FetchedBytes(status: 200, bytes: bytes);
  }
}
