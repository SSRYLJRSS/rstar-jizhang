// 悬浮面板应用壳：displayHeightDp 透传与 300ms 上滑入场动画（尊重关闭动画/TickerMode）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_app.dart';
import 'package:rstar_flutter/src/record/panel/record_panel_page.dart';

import 'panel_harness.dart';

double _entranceDy(WidgetTester tester) {
  var maxAbs = 0.0;
  for (final slide in tester.widgetList<SlideTransition>(
    find.byType(SlideTransition),
  )) {
    final dy = slide.position.value.dy;
    if (dy.abs() > maxAbs) maxAbs = dy.abs();
  }
  return maxAbs;
}

void main() {
  test('RecordPanelApp 默认入场动画为 300ms', () {
    expect(
      const RecordPanelApp().entranceAnimationDuration,
      const Duration(milliseconds: 300),
    );
  });

  testWidgets('displayHeightDp 由 open 透传页面并由 appearanceChanged 更新', (
    tester,
  ) async {
    final gateway = await openDefaultPanel(tester, displayHeightDp: 844.0);
    expect(
      tester
          .widget<RecordPanelPage>(find.byType(RecordPanelPage))
          .displayHeightDp,
      844.0,
    );
    await gateway.emit('appearanceChanged', <Object?, Object?>{
      'sessionId': 1,
      'appearance': panelAppearance(),
      'displayHeightDp': 915.5,
    });
    await tester.pump();
    expect(
      tester
          .widget<RecordPanelPage>(find.byType(RecordPanelPage))
          .displayHeightDp,
      915.5,
    );
    // 非法值忽略，保留上次有效值。
    for (final bad in <Object?>[-1, 0, double.nan, 'bad', null]) {
      await gateway.emit('appearanceChanged', <Object?, Object?>{
        'sessionId': 1,
        'appearance': panelAppearance(),
        'displayHeightDp': bad,
      });
      await tester.pump();
      expect(
        tester
            .widget<RecordPanelPage>(find.byType(RecordPanelPage))
            .displayHeightDp,
        915.5,
        reason: '$bad',
      );
    }
    // 缺省字段回落 null（页面侧再回落 MediaQuery）。
    await openDefaultPanel(tester);
    expect(
      tester
          .widget<RecordPanelPage>(find.byType(RecordPanelPage))
          .displayHeightDp,
      isNull,
    );
  });

  testWidgets('入场动画 300ms 上滑：中途偏移递减、结束归零', (tester) async {
    await openDefaultPanel(
      tester,
      entranceAnimationDuration: const Duration(milliseconds: 300),
    );
    final start = _entranceDy(tester);
    expect(start, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 150));
    final mid = _entranceDy(tester);
    expect(mid, lessThan(start));
    expect(mid, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 150));
    expect(_entranceDy(tester), closeTo(0, 0.001));
  });

  testWidgets('系统关闭动画时入场直接落位', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await openDefaultPanel(
      tester,
      entranceAnimationDuration: const Duration(milliseconds: 300),
    );
    expect(_entranceDy(tester), closeTo(0, 0.001));
  });

  testWidgets('TickerMode 关闭时入场直接落位', (tester) async {
    final gateway = FakeRecordPanelGateway();
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = FakeViewPadding.zero;
    tester.view.viewPadding = FakeViewPadding.zero;
    tester.view.viewInsets = FakeViewPadding.zero;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TickerMode(
        enabled: false,
        child: RecordPanelApp(
          key: UniqueKey(),
          gateway: gateway,
          engineEpoch: 77,
          waitForFirstRaster: () async {},
          entranceAnimationDuration: const Duration(milliseconds: 300),
        ),
      ),
    );
    await tester.pump();
    await emitOpen(tester, gateway);
    expect(_entranceDy(tester), closeTo(0, 0.001));
  });
}
