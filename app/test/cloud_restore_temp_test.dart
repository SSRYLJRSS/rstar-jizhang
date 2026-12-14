// 云端恢复临时根（P0）单测：启动只清超过 1 小时的残留，不碰新副本与子目录。
//
// 不触碰真实 app support 目录；用临时目录注入扫描根。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/cloud/cloud_restore_temp.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rstar-restore-temp-test-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('cleanStale 只删超过阈值的文件，保留新副本与子目录', () async {
    final stale = File('${root.path}/cloud-1-old.db')
      ..writeAsBytesSync(<int>[1, 2, 3]);
    final fresh = File('${root.path}/cloud-2-new.rstar')
      ..writeAsBytesSync(<int>[1, 2, 3]);
    final nested = Directory('${root.path}/nested')..createSync();
    final nestedFile = File('${nested.path}/cloud-3-old.db')
      ..writeAsBytesSync(<int>[1]);

    stale.setLastModifiedSync(
      DateTime.now().subtract(const Duration(hours: 2)),
    );
    nestedFile.setLastModifiedSync(
      DateTime.now().subtract(const Duration(hours: 2)),
    );

    await CloudRestoreTemp.cleanStale(
      root: root,
      maxAge: const Duration(hours: 1),
    );

    expect(stale.existsSync(), isFalse);
    expect(fresh.existsSync(), isTrue);
    // 只清理文件；子目录本身（及其内部文件）交给下一次独立扫描。
    expect(nested.existsSync(), isTrue);
    expect(nestedFile.existsSync(), isTrue);
  });

  test('目录不存在时 cleanStale 静默返回', () async {
    final missing = Directory('${root.path}/missing');
    await CloudRestoreTemp.cleanStale(root: missing);
    expect(missing.existsSync(), isFalse);
  });
}
