// UI-13 回归：首次建库时并发 ensureDb 不得重复打开。
//
// 缺陷（装机走查发现）：新装首次启动首页/外壳/报表同时调用 ensureDb，
// Rust 侧各自 open+migrate，后到者报 "table books already exists"。
// 修复：合并**进行中**的打开请求；完成后清空缓存，保证切换账本后仍能读到新账本。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/network_gate_test_support.dart';

AppInfo _info(int bookId) => AppInfo(
  bookId: bookId,
  bookName: '合成账本$bookId',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

void main() {
  late Future<String> Function() previousDirectory;
  Future<AppInfo> Function(String dir)? previousOpener;

  setUp(() {
    useNetworkGateForTest();
    resetInflightForTest();
    resetPhotoPathCacheForTest();
    previousDirectory = replaceDirectoryProviderForTest(
      () async => '/tmp/synthetic',
    );
  });

  tearDown(() {
    replaceDirectoryProviderForTest(previousDirectory);
    final opener = previousOpener;
    if (opener != null) replaceOpenerForTest(opener);
    resetInflightForTest();
  });

  test('并发调用只真正打开一次，且拿到同一结果', () async {
    var calls = 0;
    previousOpener = replaceOpenerForTest((dir) async {
      calls++;
      // 模拟首次建库耗时，确保两个请求真正重叠。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return _info(1);
    });

    final results = await Future.wait(<Future<AppInfo>>[
      ensureDb(),
      ensureDb(),
      ensureDb(),
    ]);

    expect(calls, 1, reason: '并发首开必须合并为一次，否则会撞建库竞态');
    expect(results.map((r) => r.bookId), <int>[1, 1, 1]);
  });

  test('完成后再调用会重新打开（不缓存旧账本，切换账本才能生效）', () async {
    var calls = 0;
    previousOpener = replaceOpenerForTest((dir) async {
      calls++;
      return _info(calls);
    });

    final first = await ensureDb();
    final second = await ensureDb();

    expect(calls, 2);
    expect(first.bookId, 1);
    expect(second.bookId, 2);
  });

  test('打开失败后清空进行中状态，重试能重新打开', () async {
    var calls = 0;
    previousOpener = replaceOpenerForTest((dir) async {
      calls++;
      if (calls == 1) throw StateError('database error');
      return _info(7);
    });

    await expectLater(ensureDb(), throwsA(isA<StateError>()));
    final retried = await ensureDb();

    expect(calls, 2);
    expect(retried.bookId, 7);
  });

  test('ensureDb 打开后刷新照片路径缓存', () async {
    final support = await Directory.systemTemp.createTemp('rstar-db-test-');
    final root = Directory('${support.path}/$photoRootName');
    await root.create(recursive: true);
    await File('${root.path}/CURRENT').writeAsString('gen-9');

    final prev = replaceDirectoryProviderForTest(() async => support.path);
    try {
      previousOpener = replaceOpenerForTest((dir) async => _info(1));
      await ensureDb();

      expect(
        photoAbsolutePathSync('book_1/a.jpg'),
        '${root.path}/gen-9/photos/book_1/a.jpg',
      );
    } finally {
      replaceDirectoryProviderForTest(prev);
      await support.delete(recursive: true);
      resetPhotoPathCacheForTest();
    }
  });

  test('临时目录无 CURRENT 时 ensureDb 不因缓存刷新失败', () async {
    previousOpener = replaceOpenerForTest((dir) async => _info(1));
    final info = await ensureDb();

    expect(info.bookId, 1);
    expect(photoAbsolutePathSync('book_1/a.jpg'), isNull);
  });
}
