import 'dart:io';

import 'package:flutter/services.dart';

var _robotoLoaded = false;

bool get isRobotoLoaded => _robotoLoaded;

Future<void> loadCachedRoboto() async {
  if (_robotoLoaded) return;
  final fontDir = _materialFontsDirectory();
  final files =
      const <String>[
            'roboto-regular.ttf',
            'roboto-medium.ttf',
            'roboto-bold.ttf',
          ]
          .map(
            (String name) =>
                File('${fontDir.path}${Platform.pathSeparator}$name'),
          )
          .toList();
  if (!files.every((File file) => file.existsSync())) return;

  final loader = FontLoader('Roboto');
  for (final file in files) {
    final bytes = file.readAsBytesSync();
    loader.addFont(Future<ByteData>.value(ByteData.view(bytes.buffer)));
  }
  await loader.load();
  _robotoLoaded = true;
}

Directory _materialFontsDirectory() {
  // 测试可用环境变量指向替代目录，在不改 SDK 缓存的情况下复现字体缺失。
  final override = Platform.environment['RSTAR_TEST_MATERIAL_FONTS_DIR'];
  if (override != null && override.isNotEmpty) return Directory(override);
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent.path;
  final sep = Platform.pathSeparator;
  return Directory('$artifacts${sep}material_fonts');
}
