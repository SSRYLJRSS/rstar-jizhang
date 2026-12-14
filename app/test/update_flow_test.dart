// 自动检查编排：只有有新版本才产生待投递提示，已最新/失败保持静默。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';
import 'package:rstar_flutter/src/update/update_flow.dart';
import 'package:rstar_flutter/src/update/update_state.dart';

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
}
