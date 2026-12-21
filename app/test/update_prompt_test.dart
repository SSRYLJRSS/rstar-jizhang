// 根级自动更新提示回归：只在允许时弹、三按钮动作正确、失败给可复制链接。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';
import 'package:rstar_flutter/src/update/update_prompt_host.dart';

const UpdateAvailable _available = UpdateAvailable(
  version: '1.2.0',
  tag: 'v1.2.0',
  sizeBytes: 1048576,
  notes: '- Fixed a crash',
);

Widget _host(
  ValueNotifier<UpdateAvailable?> source, {
  required bool Function(BuildContext) canShow,
  Future<void> Function(String version)? skipVersion,
  Future<PlatformActionResult> Function(String url)? openReleasePage,
  Duration retryInterval = const Duration(seconds: 2),
}) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: UpdatePromptHost(
    pendingPrompt: source,
    clearPending: () async => source.value = null,
    skipVersion: skipVersion,
    openReleasePage: openReleasePage,
    canShow: canShow,
    retryInterval: retryInterval,
    child: const Scaffold(body: Text('shell')),
  ),
);

void main() {
  testWidgets('有待展示的新版本时弹根级弹窗，三按钮与正文齐全', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);

    await tester.pumpWidget(_host(source, canShow: (_) => true));
    await tester.pumpAndSettle();

    expect(find.text('New version available'), findsOneWidget);
    expect(find.text('Version v1.2.0'), findsOneWidget);
    expect(find.text('Package size: 1.0 MB'), findsOneWidget);
    expect(find.text('Fixed a crash'), findsOneWidget);
    expect(find.text('Ignore this version'), findsOneWidget);
    expect(find.text('Remind me later'), findsOneWidget);
    expect(find.text('Open download page'), findsOneWidget);
    expect(
      find.text(
        'Updates are never installed automatically; '
        'you can keep using the app as is.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('点「忽略此版本」调用 skipper 并关闭弹窗', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);
    final skipped = <String>[];

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => true,
        skipVersion: (String version) async => skipped.add(version),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ignore this version'));
    await tester.pumpAndSettle();

    expect(skipped, <String>['1.2.0']);
    expect(find.text('New version available'), findsNothing);
    expect(source.value, isNull);
  });

  testWidgets('点「下次提醒」只关闭弹窗，不写忽略状态', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);
    final skipped = <String>[];

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => true,
        skipVersion: (String version) async => skipped.add(version),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remind me later'));
    await tester.pumpAndSettle();

    expect(skipped, isEmpty);
    expect(find.text('New version available'), findsNothing);
    expect(source.value, isNull);
  });

  testWidgets('点「打开下载页」交给 opener；失败时给可复制链接', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);
    final opened = <String>[];

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => true,
        openReleasePage: (String url) async {
          opened.add(url);
          return PlatformActionResult.failed;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open download page'));
    await tester.pumpAndSettle();

    expect(opened, <String>[kReleasePageUrl]);
    expect(find.text('Cannot open the browser'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (Widget widget) =>
            widget is SelectableText && widget.data == kReleasePageUrl,
      ),
      findsOneWidget,
    );
  });

  testWidgets('点「打开下载页」成功：不弹失败框也不弹提示', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);
    final opened = <String>[];

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => true,
        openReleasePage: (String url) async {
          opened.add(url);
          return PlatformActionResult.ok;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open download page'));
    await tester.pumpAndSettle();

    expect(opened, <String>[kReleasePageUrl]);
    expect(find.text('Cannot open the browser'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('总开关关闭：打开下载页给专属提示，不弹可复制链接的失败框', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => true,
        openReleasePage: (String url) async =>
            PlatformActionResult.networkDisabled,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open download page'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        "Network master switch is off, so the link wasn't opened. "
        'Turn it on in Settings → Network controls.',
      ),
      findsOneWidget,
    );
    expect(find.text('Cannot open the browser'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('没有待展示提示时不弹任何对话框', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(null);
    addTearDown(source.dispose);

    await tester.pumpWidget(_host(source, canShow: (_) => true));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('不允许时保持待投递，条件满足后补弹', (tester) async {
    final source = ValueNotifier<UpdateAvailable?>(_available);
    addTearDown(source.dispose);
    var allowed = false;

    await tester.pumpWidget(
      _host(
        source,
        canShow: (_) => allowed,
        retryInterval: const Duration(milliseconds: 10),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(source.value, isNotNull);

    allowed = true;
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('New version available'), findsOneWidget);
    expect(source.value, isNull);
  });
}
