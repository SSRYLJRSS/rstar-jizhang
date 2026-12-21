// 跨账本复制分类的纯逻辑测试：按名称去重、只补缺失项、返回新建计数与跳过计数。
//
// 不打开数据库、不调用 bridge；IO 全部用内存桩替换。内存桩按 Rust
// `insert_group_on` / `insert_category_on` 的查重口径实现（整账本同类型全部组、
// `trim()` 后比较，命中即抛同名错误），用来证明脏来源不会触发真实 bridge 的拒绝。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/create/category_copy.dart';
import 'package:rstar_flutter/src/rust/api.dart';

class _FakeCategory {
  _FakeCategory(this.id, this.name);

  final int id;
  final String name;
}

class _FakeGroup {
  _FakeGroup(this.id, this.name);

  final int id;
  final String name;
  final List<_FakeCategory> categories = <_FakeCategory>[];
}

/// 内存账本桩：支持按 `(book_id, detail_type)` 建树/查重，语义对齐 Rust 仓储。
class _FakeLedger {
  final Map<int, Map<int, List<_FakeGroup>>> _books =
      <int, Map<int, List<_FakeGroup>>>{};

  /// 成功写入的调用记录：`(bookId, type, name)` / `(groupId, name)`。
  final List<(int, int, String)> addedGroups = <(int, int, String)>[];
  final List<(int, String)> addedCategories = <(int, String)>[];

  int _nextGroupId = 500;
  int _nextCategoryId = 5000;

  List<_FakeGroup> _groups(int bookId, int type) => _books
      .putIfAbsent(bookId, () => <int, List<_FakeGroup>>{})
      .putIfAbsent(type, () => <_FakeGroup>[]);

  /// 直接写库造数据（模拟导入绕过 bridge 查重，可含同名/空白名）。
  void seedGroup(int bookId, int type, String name, List<String> categories) {
    final group = _FakeGroup(_nextGroupId++, name);
    for (final c in categories) {
      group.categories.add(_FakeCategory(_nextCategoryId++, c));
    }
    _groups(bookId, type).add(group);
  }

  List<CategoryGroupTreeDto> loadTree(int bookId, int type) {
    final groups = _books[bookId]?[type] ?? const <_FakeGroup>[];
    return <CategoryGroupTreeDto>[
      for (final g in groups)
        CategoryGroupTreeDto(
          id: g.id,
          name: g.name,
          detailType: type,
          categories: <CategoryDto>[
            for (final c in g.categories)
              CategoryDto(id: c.id, groupId: g.id, name: c.name),
          ],
        ),
    ];
  }

  bool _categoryNameExists(int bookId, int detailType, String name) {
    final key = name.trim();
    for (final g in _books[bookId]?[detailType] ?? const <_FakeGroup>[]) {
      for (final c in g.categories) {
        if (c.name.trim() == key) return true;
      }
    }
    return false;
  }

  Future<int> addGroup(int bookId, int detailType, String name) async {
    final key = name.trim();
    if (key.isEmpty) {
      throw const BridgeError(message: '非法数据: 分类名不能为空');
    }
    for (final g in _groups(bookId, detailType)) {
      if (g.name.trim() == key) {
        throw const BridgeError(message: '非法数据: 已有同名分类');
      }
    }
    final group = _FakeGroup(_nextGroupId++, key);
    _groups(bookId, detailType).add(group);
    addedGroups.add((bookId, detailType, key));
    return group.id;
  }

  Future<int> addCategory(int bookId, int groupId, String name) async {
    final key = name.trim();
    if (key.isEmpty) {
      throw const BridgeError(message: '非法数据: 分类名不能为空');
    }
    int? parentBook;
    int? parentType;
    _FakeGroup? parent;
    for (final bookEntry in _books.entries) {
      for (final typeEntry in bookEntry.value.entries) {
        for (final g in typeEntry.value) {
          if (g.id == groupId) {
            parentBook = bookEntry.key;
            parentType = typeEntry.key;
            parent = g;
          }
        }
      }
    }
    if (parent == null || parentBook == null || parentType == null) {
      throw StateError('目标组不存在: $groupId');
    }
    if (_categoryNameExists(parentBook, parentType, key)) {
      throw const BridgeError(message: '非法数据: 已有同名分类');
    }
    final category = _FakeCategory(_nextCategoryId++, key);
    parent.categories.add(category);
    addedCategories.add((groupId, key));
    return category.id;
  }

  Future<CategoryCopyResult> copy({
    required int fromBookId,
    required int toBookId,
    required List<int> detailTypes,
  }) => copyCategories(
    fromBookId: fromBookId,
    toBookId: toBookId,
    detailTypes: detailTypes,
    loadTree: (bookId, type) async => loadTree(bookId, type),
    addGroup: addGroup,
    addCategory: addCategory,
  );
}

void main() {
  test('复制时跳过同名组与同名分类，只补缺失项', () async {
    final ledger = _FakeLedger();
    // 目标账本已有「餐饮/午餐」。
    ledger.seedGroup(1, 0, '餐饮', <String>['午餐']);
    final existingGroupId = ledger.loadTree(1, 0).single.id;
    // 来源账本：餐饮（午餐/晚餐）、交通（地铁）。
    ledger.seedGroup(2, 0, '餐饮', <String>['午餐', '晚餐']);
    ledger.seedGroup(2, 0, '交通', <String>['地铁']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 1, reason: '只新建缺失的「交通」组');
    expect(result.categories, 2, reason: '晚餐 + 地铁，午餐已存在');
    expect(result.skipped, 1, reason: '目标已存在的午餐计入跳过');
    expect(ledger.addedGroups, <(int, int, String)>[(1, 0, '交通')]);
    expect(ledger.addedCategories, <(int, String)>[
      (existingGroupId, '晚餐'),
      (ledger.loadTree(1, 0).last.id, '地铁'),
    ]);
  });

  test('重复执行幂等：第二次不再新建也不抛同名错', () async {
    final ledger = _FakeLedger();
    ledger.seedGroup(2, 1, '收入', <String>['工资']);

    final first = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[1],
    );
    expect(first.groups, 1);
    expect(first.categories, 1);
    expect(first.skipped, 0);

    ledger.addedGroups.clear();
    ledger.addedCategories.clear();
    final second = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[1],
    );
    expect(second.groups, 0);
    expect(second.categories, 0);
    expect(second.skipped, 1, reason: '已存在的工资跳过并计数');
    expect(ledger.addedGroups, isEmpty, reason: '不应再建组');
    expect(ledger.addedCategories, isEmpty, reason: '不应再建分类');
  });

  test('目标异组同名（trim 后）跳过且不抛错', () async {
    final ledger = _FakeLedger();
    // 目标 type=1 的 A 组已有「工资」。
    ledger.seedGroup(1, 1, 'A', <String>['工资']);
    // 来源 type=1 的 B 组也有「 工资 」与另一个不冲突项。
    ledger.seedGroup(2, 1, 'B', <String>[' 工资 ', '奖金']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[1],
    );

    expect(result.groups, 1, reason: 'B 组本身缺失，仍会新建');
    expect(result.categories, 1, reason: '仅写入奖金');
    expect(result.skipped, 1, reason: '异组同名工资跳过');
    final targetTree = ledger.loadTree(1, 1);
    final allNames = <String>[
      for (final g in targetTree)
        for (final c in g.categories) c.name.trim(),
    ];
    expect(allNames.where((n) => n == '工资'), hasLength(1));
  });

  test('来源同类型跨组同名 first-wins，空白名跳过不送 Rust', () async {
    final ledger = _FakeLedger();
    // 来源脏数据：两组都含「基金」（其中一份带尾空格），另有空白分类名。
    ledger.seedGroup(2, 0, '基金组', <String>['基金']);
    ledger.seedGroup(2, 0, '另一组', <String>[' 基金 ', '   ', '股票']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 2);
    expect(result.categories, 2, reason: '基金首次出现 + 股票');
    expect(result.skipped, 2, reason: '跨组同名基金 + 空白分类名');
    expect(ledger.addedCategories.map((e) => e.$2), <String>['基金', '股票']);
    final targetTree = ledger.loadTree(1, 0);
    final allNames = <String>[
      for (final g in targetTree)
        for (final c in g.categories) c.name.trim(),
    ];
    expect(allNames, <String>['基金', '股票']);
  });

  test('组名 trim 后匹配已有组，不重复建组', () async {
    final ledger = _FakeLedger();
    ledger.seedGroup(1, 0, ' 餐饮 ', <String>['午餐']);
    final existingGroupId = ledger.loadTree(1, 0).single.id;
    ledger.seedGroup(2, 0, '餐饮', <String>['午餐 ', ' 晚餐 ']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 0);
    expect(result.categories, 1);
    expect(result.skipped, 1);
    expect(ledger.addedGroups, isEmpty);
    expect(ledger.addedCategories, <(int, String)>[(existingGroupId, '晚餐')]);
  });

  test('来源空白组名整组跳过并计数，不触发 Rust 空名错误', () async {
    final ledger = _FakeLedger();
    ledger.seedGroup(2, 0, '', <String>['幽灵', '幽灵二']);
    ledger.seedGroup(2, 0, '   ', <String>['隐藏']);
    ledger.seedGroup(2, 0, '餐饮', <String>['午餐']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 1);
    expect(result.categories, 1);
    expect(result.skipped, 3);
    expect(ledger.addedGroups, <(int, int, String)>[(1, 0, '餐饮')]);
    expect(ledger.addedCategories.map((e) => e.$2), <String>['午餐']);
  });

  test('四档 detailTypes 全覆盖：四档分类都复制', () async {
    final ledger = _FakeLedger();
    ledger.seedGroup(2, 0, '支出组', <String>['支出项']);
    ledger.seedGroup(2, 1, '收入组', <String>['收入项']);
    ledger.seedGroup(2, 2, '转账组', <String>['转账项']);
    ledger.seedGroup(2, 3, '借贷组', <String>['借贷项']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0, 1, 2, 3],
    );

    expect(result.groups, 4);
    expect(result.categories, 4);
    expect(result.skipped, 0);
    for (final type in <int>[0, 1, 2, 3]) {
      final tree = ledger.loadTree(1, type);
      expect(tree, hasLength(1), reason: 'type=$type 应有组');
      expect(tree.single.categories, hasLength(1), reason: 'type=$type 应有分类');
    }
  });

  test('目标已有历史重复只跳过不新增也不自动清理', () async {
    final ledger = _FakeLedger();
    // 目标历史脏数据：两个同名分类分别落在两个旧组。
    ledger.seedGroup(1, 0, '旧组A', <String>['重复项']);
    ledger.seedGroup(1, 0, '旧组B', <String>['重复项']);
    // 来源含同名重复项与缺失的新项。
    ledger.seedGroup(2, 0, '来源组', <String>['重复项', '新项']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 1, reason: '只新建缺失的来源组');
    expect(result.categories, 1, reason: '只补充新项');
    expect(result.skipped, 1, reason: '目标已有重复项跳过，不再新增第三份');
    expect(ledger.addedCategories.map((e) => e.$2), <String>['新项']);
    final targetNames = <String>[
      for (final g in ledger.loadTree(1, 0))
        for (final c in g.categories) c.name.trim(),
    ];
    expect(
      targetNames.where((n) => n == '重复项').length,
      2,
      reason: '目标历史重复原样保留，不自动清理也不新增',
    );
    expect(targetNames.where((n) => n == '新项').length, 1);
  });

  test('全角空格/NBSP/ASCII 空白名称跳过，空白组本身不计 skipped', () async {
    final ledger = _FakeLedger();
    // 全角空格组名带 1 个子分类：只计子分类 1，组本身不计 1。
    ledger.seedGroup(2, 0, '\u3000', <String>['全角幽灵']);
    // NBSP 组名且无子分类：整组跳过但 skipped 不增加。
    ledger.seedGroup(2, 0, '\u00A0', <String>[]);
    // 正常组下的空白/全角/NBSP 分类名跳过。
    ledger.seedGroup(2, 0, '餐饮', <String>['\u3000', '\u00A0', '  ', '午餐']);

    final result = await ledger.copy(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
    );

    expect(result.groups, 1, reason: '只新建餐饮组');
    expect(result.categories, 1, reason: '只写入午餐');
    expect(result.skipped, 4, reason: '空白组内 1 子项 + 餐饮组下 3 空白名');
    expect(ledger.addedGroups, <(int, int, String)>[(1, 0, '餐饮')]);
    expect(ledger.addedCategories.map((e) => e.$2), <String>['午餐']);
    final target = ledger.loadTree(1, 0);
    expect(target, hasLength(1));
    expect(target.single.categories.map((c) => c.name), <String>['午餐']);
  });
}
