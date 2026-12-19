// 导入导出页 widget 测试：单一「导入标准账单（CSV / XLSX）」入口，零旧导入入口。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/import_export_page.dart';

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
}
