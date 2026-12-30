import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/main.dart' as main_app;
import 'package:rstar_flutter/src/record/panel/record_panel_app.dart'
    as panel_app;

void main() {
  testWidgets('主引擎与悬浮窗引擎分别限制 ImageCache 容量', (tester) async {
    final cache = PaintingBinding.instance.imageCache;
    final oldMaximumSizeBytes = cache.maximumSizeBytes;
    final oldMaximumSize = cache.maximumSize;
    addTearDown(() {
      cache.maximumSizeBytes = oldMaximumSizeBytes;
      cache.maximumSize = oldMaximumSize;
    });

    main_app.configureMainImageCache();
    expect(cache.maximumSizeBytes, 32 << 20);
    expect(cache.maximumSize, 200);

    panel_app.configurePanelImageCache();
    expect(cache.maximumSizeBytes, 8 << 20);
    expect(cache.maximumSize, 40);
  });
}
