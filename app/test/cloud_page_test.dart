// 云盘页：未内置凭据时必须诚实提示，不展示不可用的「连接」按钮。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/cloud/alipan.dart';
import 'package:rstar_flutter/src/pages/cloud_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

CloudSnapshot _snap({required bool configured}) => CloudSnapshot(
  connected: false,
  configured: configured,
  files: const <AlipanFile>[],
  auto: false,
  keep: 5,
  localFiles: const <BackupFileDto>[],
  localLastMs: 0,
);

void main() {
  testWidgets('未内置应用凭据：提示未配置且没有连接按钮', (tester) async {
    await tester.pumpWidget(
      _app(CloudPage(loadSnapshot: () async => _snap(configured: false))),
    );
    await tester.pumpAndSettle();

    expect(find.text('未配置应用凭据'), findsOneWidget);
    expect(find.textContaining('请安装正式发布包'), findsOneWidget);
    expect(find.text('连接阿里云盘'), findsNothing);
  });

  testWidgets('凭据就绪：展示连接入口', (tester) async {
    await tester.pumpWidget(
      _app(CloudPage(loadSnapshot: () async => _snap(configured: true))),
    );
    await tester.pumpAndSettle();

    expect(find.text('连接阿里云盘'), findsOneWidget);
    expect(find.text('未配置应用凭据'), findsNothing);
  });
}
