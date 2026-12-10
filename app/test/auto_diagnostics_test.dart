// 自动记账诊断页（B1a）测试。
//
// 通过 [AutoDiagnosticsGateway] 注入合成数据，不加载原生库、不联网：
// - 系统状态（无障碍三态、通知、保活）逐项渲染，失败项给出去设置入口；
// - 结果码 0..5 与未知值的文案映射；
// - 没有事件的应用显示「—」；
// - 导出成功/失败/无日志三种文案。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/auto/auto_diagnostics_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_diagnostics_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';

AutoDiagnosticsData _data({
  bool accessibilityEnabled = true,
  bool accessibilityRunning = true,
  bool? accessibilityTool = true,
  bool notificationEnabled = true,
  bool notificationConnected = true,
  bool keepaliveAttempted = true,
  bool keepaliveStarted = true,
  int reconnects = 0,
  List<AutoAppDiagnostics> apps = const <AutoAppDiagnostics>[],
  List<AutoBillRow> bills = const <AutoBillRow>[],
}) => AutoDiagnosticsData(
  accessibilityEnabled: accessibilityEnabled,
  accessibilityRunning: accessibilityRunning,
  accessibilityTool: accessibilityTool,
  notificationEnabled: notificationEnabled,
  notificationConnected: notificationConnected,
  keepaliveAttempted: keepaliveAttempted,
  keepaliveStarted: keepaliveStarted,
  reconnectCount: reconnects,
  apps: apps,
  bills: bills,
);

class _FakeGateway implements AutoDiagnosticsGateway {
  _FakeGateway(this.data);

  AutoDiagnosticsData data;
  DiagExportResult exportResult = const DiagExportResult(
    path: '/cache/rstar_diag_export.log',
    errorCode: 'ok',
  );
  bool saveOk = true;
  int exportCalls = 0;
  int saveCalls = 0;
  int openAccessibilityCalls = 0;
  int openNotificationCalls = 0;

  @override
  Future<AutoDiagnosticsData> load() async => data;

  @override
  Future<bool> openAccessibilitySettings() async {
    openAccessibilityCalls++;
    return true;
  }

  @override
  Future<bool> openNotificationListenerSettings() async {
    openNotificationCalls++;
    return true;
  }

  @override
  Future<DiagExportResult> exportLog() async {
    exportCalls++;
    return exportResult;
  }

  @override
  Future<bool> saveFileAs(String path, String name) async {
    saveCalls++;
    return saveOk;
  }
}

Widget _app(_FakeGateway gateway) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: AutoDiagnosticsPage(gateway: gateway),
);

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  test('结果码 0..5 与未知值的文案映射', () {
    const s = RstarStringsZh();
    expect(autoResultLabel(s, 0), '未识别');
    expect(autoResultLabel(s, 1), '已入账');
    expect(autoResultLabel(s, 2), '已建草稿');
    expect(autoResultLabel(s, 3), '判重');
    expect(autoResultLabel(s, 4), '禁用');
    expect(autoResultLabel(s, 5), '转账跳过');
    expect(autoResultLabel(s, 9), contains('9'));
    expect(autoResultLabel(s, 9), contains('未知'));
    // 列表行带上原码，便于和 rstar_diag.log 对账；未知值不重复拼码。
    expect(autoResultText(s, 1), '已入账 · 1');
    expect(autoResultText(s, 9), '未知结果码（9）');
  });

  testWidgets('系统状态逐项渲染：未知工具位、保活成功、失败项可去设置', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        accessibilityTool: null,
        notificationEnabled: false,
        notificationConnected: false,
        keepaliveStarted: true,
        reconnects: 2,
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('无障碍：已启用'), findsOneWidget);
    expect(find.text('无障碍：运行中'), findsOneWidget);
    expect(find.text('无障碍：系统工具位'), findsOneWidget);
    expect(find.text('通知使用权'), findsOneWidget);
    expect(find.text('监听连接'), findsOneWidget);
    expect(find.text('前台保活'), findsOneWidget);
    expect(find.text('重连次数'), findsOneWidget);

    // 无障碍两个「是」；工具位未知；通知两项「否」；保活成功；重连 2。
    expect(find.text('是'), findsNWidgets(2));
    expect(find.text('否'), findsNWidgets(2));
    expect(find.text('未知'), findsOneWidget);
    expect(find.text('成功'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);

    // 仅通知未授权需要跳设置。
    expect(find.text('去设置'), findsOneWidget);
    await tester.tap(find.text('去设置'));
    await tester.pumpAndSettle();
    expect(gateway.openNotificationCalls, 1);
  });

  testWidgets('无障碍未启用/未运行：给出去设置入口；保活未尝试', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        accessibilityEnabled: false,
        accessibilityRunning: false,
        accessibilityTool: false,
        notificationEnabled: true,
        notificationConnected: true,
        keepaliveAttempted: false,
        keepaliveStarted: false,
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('未尝试'), findsOneWidget);
    expect(find.text('去设置'), findsOneWidget);
    await tester.tap(find.text('去设置'));
    await tester.pumpAndSettle();
    expect(gateway.openAccessibilityCalls, 1);
  });

  testWidgets('没有事件的应用显示「—」，有事件显示计数/时间/结果', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        apps: const <AutoAppDiagnostics>[
          AutoAppDiagnostics(key: 'alipay', eventCount: 0),
          AutoAppDiagnostics(
            key: 'wechat',
            eventCount: 3,
            lastEventMs: 1700000000000,
            lastResult: 1,
          ),
          AutoAppDiagnostics(
            key: 'douyin',
            eventCount: 1,
            lastEventMs: 1700000100000,
            lastResult: 3,
          ),
          AutoAppDiagnostics(
            key: 'mybank',
            eventCount: 1,
            lastEventMs: 1700000200000,
            lastResult: 9,
          ),
        ],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('—'), findsOneWidget);
    expect(find.textContaining('事件 3'), findsOneWidget);
    expect(find.textContaining('已入账 · 1'), findsOneWidget);
    expect(find.textContaining('判重 · 3'), findsOneWidget);
    expect(find.textContaining('未知结果码（9）'), findsOneWidget);
  });

  testWidgets('最近自动账单：展示时间/金额/账户/分类/来源，不展示备注', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(
      _data(
        bills: const <AutoBillRow>[
          AutoBillRow(
            timeMs: 1700000000000,
            amountCents: 1234,
            sign: '-',
            accountName: '现金',
            categoryName: '餐饮',
            isDraft: false,
          ),
          AutoBillRow(
            timeMs: 1700000100000,
            amountCents: 5678,
            sign: '+',
            accountName: '工资卡',
            categoryName: '工资',
            isDraft: true,
          ),
        ],
      ),
    );
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('餐饮'), findsOneWidget);
    expect(find.text('工资'), findsOneWidget);
    expect(find.textContaining('-12.34'), findsOneWidget);
    expect(find.textContaining('+56.78'), findsOneWidget);
    expect(find.textContaining('自动'), findsWidgets);
    expect(find.textContaining('草稿'), findsWidgets);
    expect(find.textContaining('现金'), findsOneWidget);
  });

  testWidgets('导出成功：复制到 cache 后另存，提示已导出', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data());
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导出诊断日志'));
    await tester.pumpAndSettle();

    expect(gateway.exportCalls, 1);
    expect(gateway.saveCalls, 1);
    expect(find.text('诊断日志已导出'), findsOneWidget);
  });

  testWidgets('导出失败：复制报错时提示失败且不进入另存', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data())
      ..exportResult = const DiagExportResult(errorCode: 'copy_failed');
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导出诊断日志'));
    await tester.pumpAndSettle();

    expect(gateway.exportCalls, 1);
    expect(gateway.saveCalls, 0);
    expect(find.text('导出失败，请重试'), findsOneWidget);
  });

  testWidgets('导出无日志：提示暂无日志，不进入另存', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data())
      ..exportResult = const DiagExportResult(errorCode: 'no_log');
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导出诊断日志'));
    await tester.pumpAndSettle();

    expect(gateway.exportCalls, 1);
    expect(gateway.saveCalls, 0);
    expect(find.text('暂无日志'), findsOneWidget);
  });

  testWidgets('隐私说明：导出按钮旁写明日志不含页面文本', (tester) async {
    _useTallSurface(tester);
    final gateway = _FakeGateway(_data());
    await tester.pumpWidget(_app(gateway));
    await tester.pumpAndSettle();

    expect(find.text('日志只含包名、计数、结果码与关键词命中，不含页面文本'), findsOneWidget);
  });
}
