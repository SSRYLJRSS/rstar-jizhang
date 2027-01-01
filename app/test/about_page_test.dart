// 关于页回归：版本行等短值严格贴右；窄屏 / 大字号不溢出。
//
// 使用合成 AppVersion 与内存通知源，不调用原生平台通道或真实网络。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';

const AppVersion _version = AppVersion(
  versionName: '1.0.0',
  versionCode: 1,
  packageName: 'com.cxincx.rstar_flutter',
);

Widget _host(Widget child, {double textScale = 1.0}) {
  final body = textScale == 1.0
      ? child
      : Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child,
          ),
        );
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    home: body,
  );
}

Future<void> _pumpAbout(
  WidgetTester tester, {
  required AppVersion version,
  required Size size,
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final result = ValueNotifier<UpdateResult?>(null);
  final autoCheck = ValueNotifier<bool>(false);
  addTearDown(result.dispose);
  addTearDown(autoCheck.dispose);
  await tester.pumpWidget(
    _host(
      AboutPage(
        key: UniqueKey(),
        loadVersion: () async => version,
        updateResult: result,
        autoCheck: autoCheck,
        onAutoCheckChanged: (_) async {},
      ),
      textScale: textScale,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    NetworkGate.instance.overrideForTest(enabled: true);
  });

  tearDown(() {
    NetworkGate.instance.resetForTest();
  });

  testWidgets('版本名短值严格贴右：右缘与行右缘对齐', (tester) async {
    await _pumpAbout(tester, version: _version, size: const Size(393, 1400));
    expect(tester.takeException(), isNull);
    final value = find.text('1.0.0');
    expect(value, findsOneWidget);
    final row = find.ancestor(of: value, matching: find.byType(Row)).last;
    expect(
      tester.getRect(value).right,
      closeTo(tester.getRect(row).right, 0.5),
    );
  });

  testWidgets('320dp + 2.0x：信息行不溢出且值仍贴右', (tester) async {
    const longVersion = AppVersion(
      versionName: '1.0.0',
      versionCode: 123456,
      packageName: 'com.cxincx.rstar_flutter.synthetic.very.long.package.name',
    );
    await _pumpAbout(
      tester,
      version: longVersion,
      size: const Size(320, 2000),
      textScale: 2.0,
    );
    expect(tester.takeException(), isNull);
    final value = find.text('1.0.0');
    expect(value, findsOneWidget);
    final row = find.ancestor(of: value, matching: find.byType(Row)).last;
    expect(
      tester.getRect(value).right,
      closeTo(tester.getRect(row).right, 0.5),
    );
  });
}
