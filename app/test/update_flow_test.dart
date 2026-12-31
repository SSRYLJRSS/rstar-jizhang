// 自动检查编排：只有有新版本才产生待投递提示，已最新/失败保持静默。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/platform/channel.dart'
    show PlatformActionResult;
import 'package:rstar_flutter/src/update/update_checker.dart';
import 'package:rstar_flutter/src/update/update_flow.dart';
import 'package:rstar_flutter/src/update/update_state.dart';

import 'support/network_gate_test_support.dart';

class _ThrowingChecker extends UpdateChecker {
  @override
  Future<UpdateResult?> check({bool manual = false}) async =>
      throw const NetworkDisabledException();
}

const String _tag = 'v1.2.0';
const String _tagPath = '/SSRYLJRSS/rstar-jizhang/releases/tag/$_tag';

bool _isProbe(Uri uri) =>
    uri.host == 'github.com' && uri.path.startsWith('/SSRYLJRSS');

UpdateHttpResponse _apiOk() => UpdateHttpResponse(
  statusCode: 200,
  headers: const <String, String>{
    'content-type': 'application/json; charset=utf-8',
  },
  body: jsonEncode(<String, Object?>{
    'tag_name': _tag,
    'body': 'Fixes',
    'assets': <Object?>[
      <String, Object?>{'name': 'rstar-$_tag.apk', 'size': 12345},
    ],
  }),
);

class _FakeTransport implements UpdateTransport {
  _FakeTransport(this.onGet);

  final Future<UpdateHttpResponse> Function(Uri uri) onGet;

  int calls = 0;

  @override
  Future<UpdateHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
    bool followRedirects = true,
  }) {
    calls++;
    return onGet(uri);
  }
}

_FakeTransport _happy() => _FakeTransport(
  (Uri uri) async => _isProbe(uri)
      ? const UpdateHttpResponse(
          statusCode: 302,
          headers: <String, String>{'location': 'https://github.com$_tagPath'},
        )
      : _apiOk(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late UpdateStateStore store;

  setUp(() async {
    useNetworkGateForTest();
    tempDir = await Directory.systemTemp.createTemp('rstar-update-flow-');
    store = UpdateStateStore(directoryProvider: () async => tempDir);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言
    }
  });

  UpdateFlow flowFor(
    UpdateTransport transport, {
    String? localVersion = '1.1.0',
  }) {
    final flow = UpdateFlow(
      checker: UpdateChecker(
        transport: transport,
        stateStore: store,
        localVersionName: () async => localVersion,
        now: () => DateTime(2026, 12, 14, 10),
      ),
      now: () => DateTime(2026, 12, 14, 10),
    );
    addTearDown(flow.resetForTest);
    flow.start();
    return flow;
  }

  test('自动检查有新版本 → 产生待投递提示', () async {
    final flow = flowFor(_happy());
    await flow.maybeAutoCheck();
    expect(flow.pendingPrompt.value?.version, '1.2.0');
  });

  test('自动检查已最新 → 不产生提示', () async {
    final flow = flowFor(_happy(), localVersion: '1.3.0');
    await flow.maybeAutoCheck();
    expect(flow.pendingPrompt.value, isNull);
  });

  test('自动检查失败 → 不产生提示也不弹错', () async {
    final flow = flowFor(
      _FakeTransport((Uri uri) async => throw const SocketException('offline')),
    );
    await flow.maybeAutoCheck();
    expect(flow.pendingPrompt.value, isNull);
  });

  test('关闭自动检查 → 不联网、不产生提示', () async {
    await store.save(const UpdateState(autoCheck: false));
    final transport = _happy();
    final flow = flowFor(transport);
    await flow.maybeAutoCheck();
    expect(transport.calls, 0);
    expect(flow.pendingPrompt.value, isNull);
  });

  test('总开关关闭：maybeAutoCheck 静默返回，不动 pendingPrompt/result、不联网', () async {
    final transport = _happy();
    final flow = flowFor(transport);
    NetworkGate.instance.overrideForTest(enabled: false);
    const pending = UpdateAvailable(version: '1.2.0', tag: 'v1.2.0');
    const existing = UpToDate();
    flow.pendingPrompt.value = pending;
    flow.result.value = existing;

    await expectLater(flow.maybeAutoCheck(), completes);
    expect(transport.calls, 0);
    expect(flow.pendingPrompt.value, same(pending));
    expect(flow.result.value, same(existing));
  });

  test(
    '总开关关闭：UpdateFlow.check 返回 networkDisabled，不清 pendingPrompt/result/磁盘',
    () async {
      await store.save(
        const UpdateState(
          pendingPromptVersion: '1.2.0',
          lastCheckMs: 111,
          lastAttemptMs: 0,
        ),
      );
      final transport = _happy();
      final flow = flowFor(transport);
      NetworkGate.instance.overrideForTest(enabled: false);
      const pending = UpdateAvailable(version: '1.2.0', tag: 'v1.2.0');
      const existing = UpToDate();
      flow.pendingPrompt.value = pending;
      flow.result.value = existing;

      final outcome = await flow.check(manual: true);
      expect(
        (outcome! as UpdateUnknown).reason,
        UpdateUnknownReason.networkDisabled,
      );
      expect(transport.calls, 0);
      expect(flow.pendingPrompt.value, same(pending));
      expect(flow.result.value, same(existing));
      final state = await store.load();
      expect(state.pendingPromptVersion, '1.2.0');
      expect(state.lastCheckMs, 111);
      expect(state.lastAttemptMs, 0);
    },
  );

  test('执行中翻转：不把 networkDisabled 写入 result，pendingPrompt 快照恢复', () async {
    final transport = _FakeTransport((Uri uri) async {
      NetworkGate.instance.overrideForTest(enabled: false);
      return _isProbe(uri)
          ? const UpdateHttpResponse(
              statusCode: 302,
              headers: <String, String>{
                'location': 'https://github.com$_tagPath',
              },
            )
          : _apiOk();
    });
    final flow = flowFor(transport);
    const pending = UpdateAvailable(version: '1.2.0', tag: 'v1.2.0');
    const existing = UpToDate();
    flow.pendingPrompt.value = pending;
    flow.result.value = existing;

    await flow.maybeAutoCheck();
    expect(
      flow.result.value,
      same(existing),
      reason: 'networkDisabled 不能覆盖旧 result',
    );
    expect(flow.pendingPrompt.value, same(pending));
  });

  test('UpdateFlow.check 捕获 UpdateChecker.check 顶部 guard 异常', () async {
    final flow = UpdateFlow(
      checker: _ThrowingChecker(),
      now: () => DateTime(2026, 12, 14, 10),
    );
    addTearDown(flow.resetForTest);
    const pending = UpdateAvailable(version: '1.2.0', tag: 'v1.2.0');
    const existing = UpToDate();
    flow.pendingPrompt.value = pending;
    flow.result.value = existing;

    final outcome = await flow.check(manual: true);
    expect(
      (outcome! as UpdateUnknown).reason,
      UpdateUnknownReason.networkDisabled,
    );
    expect(flow.result.value, same(existing));
    expect(flow.pendingPrompt.value, same(pending));
  });

  test('启动 config=0：不展示旧 pendingPromptVersion、不清磁盘值、自动检查静默', () async {
    await store.save(
      const UpdateState(
        pendingPromptVersion: '1.2.0',
        lastCheckMs: 0,
        lastAttemptMs: 0,
      ),
    );
    final transport = _happy();
    final flow = flowFor(transport);
    NetworkGate.instance.overrideForTest(enabled: false);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(flow.pendingPrompt.value, isNull);
    expect((await store.load()).pendingPromptVersion, '1.2.0');
    await flow.maybeAutoCheck();
    expect(transport.calls, 0);
    expect(flow.pendingPrompt.value, isNull);
    expect((await store.load()).pendingPromptVersion, '1.2.0');
  });

  test('启动 auto_check=false：读本地状态停自动检查，不展示旧 pendingPrompt', () async {
    await store.save(
      const UpdateState(autoCheck: false, pendingPromptVersion: '1.2.0'),
    );
    final transport = _happy();
    final flow = flowFor(transport);
    // 全量并发跑时临时目录落盘可能慢于固定 10ms 窗口；轮询等待本地状态读入。
    for (var i = 0; i < 200 && flow.autoCheck.value; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(flow.autoCheck.value, isFalse);
    expect(flow.pendingPrompt.value, isNull);
    expect((await store.load()).pendingPromptVersion, '1.2.0');
  });

  test('openReleasePage 兼容 bool 包装保留；openReleasePageResult 返回详细结果', () async {
    const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (MethodCall call) async => call.method == 'openUrl',
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    expect(await UpdateFlow.instance.openReleasePage(), isTrue);
    expect(
      await UpdateFlow.instance.openReleasePageResult(),
      PlatformActionResult.ok,
    );
    NetworkGate.instance.overrideForTest(enabled: false);
    expect(await UpdateFlow.instance.openReleasePage(), isFalse);
    expect(
      await UpdateFlow.instance.openReleasePageResult(),
      PlatformActionResult.networkDisabled,
    );
  });
}
