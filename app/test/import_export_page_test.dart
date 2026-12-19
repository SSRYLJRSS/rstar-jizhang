// 导入导出页 widget 测试：单一「导入标准账单（CSV / XLSX）」入口、导出 18 列单表文案与 cacheCopy 删除契约。

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';

const _platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');

void main() {
  testWidgets('导入页仅保留单一标准账单入口与 18 列说明', (tester) async {
    const s = RstarStringsEn();
    const zh = RstarStringsZh();
    await tester.pumpWidget(
      MaterialApp(theme: buildLightTheme(), home: const ImportExportPage()),
    );
    await tester.pump();

    expect(find.text(s.importStandardTitle), findsOneWidget);
    expect(find.text(s.importStandardColumnsTitle), findsOneWidget);
    expect(find.text(s.importStandardNotRoundTrippedBody), findsOneWidget);
    expect(find.text('Import Alipay bill'), findsNothing);
    expect(find.text('Field mapping'), findsNothing);
    expect(find.text('Import from Xiaoxing'), findsNothing);
    expect(find.text('导入支付宝账单'), findsNothing);
    expect(find.text('自定义列映射导入'), findsNothing);
    expect(find.text('从小星导入'), findsNothing);
    expect(zh.importStandardTitle, '导入标准账单（CSV / XLSX）');
    expect(zh.importStandardColumnsTitle, '标准表列（18 列）');
  });

  testWidgets('导出标签展示标准 18 列 XLSX 文案，不含旧六表描述', (tester) async {
    const s = RstarStringsEn();
    await tester.pumpWidget(
      MaterialApp(theme: buildLightTheme(), home: const ImportExportPage()),
    );
    await tester.pump();

    await tester.tap(find.text(s.ioTabExport));
    await tester.pumpAndSettle();

    expect(find.text(s.exportXlsxTitle), findsOneWidget);
    expect(find.text(s.exportXlsxHint), findsOneWidget);
    expect(find.textContaining('six sheets'), findsNothing);
  });

  testWidgets('pickFile cacheCopy=false 不删除用户原文件，cacheCopy=true 删除缓存副本', (
    tester,
  ) async {
    const s = RstarStringsEn();
    final dir = Directory.systemTemp.createTempSync('rstar-ie-cache-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(
      () => messenger.setMockMethodCallHandler(_platformChannel, null),
    );

    for (final isCacheCopy in <bool>[false, true]) {
      final f = File(
        '${dir.path}/${isCacheCopy ? 'cached.csv' : 'user-original.csv'}',
      );
      f.writeAsStringSync('header\r\n');
      messenger.setMockMethodCallHandler(_platformChannel, (call) async {
        if (call.method == 'pickFile') {
          return <String, Object?>{
            'path': f.path,
            'name': f.uri.pathSegments.last,
            'cached': isCacheCopy,
          };
        }
        return null;
      });

      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(isCacheCopy),
          theme: buildLightTheme(),
          home: const ImportExportPage(),
        ),
      );
      await tester.pump();
      await tester.tap(find.text(s.importStandardTitle));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        f.existsSync(),
        isCacheCopy ? isFalse : isTrue,
        reason: isCacheCopy ? '缓存副本用完应删除' : '真实路径原文件绝不能删除',
      );
    }
  });
}
