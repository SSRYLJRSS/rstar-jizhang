// 跨账本复制分类的纯逻辑测试：按名称去重、只补缺失项、返回新建计数。
//
// 不打开数据库、不调用 bridge；IO 全部用内存桩替换。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/create/category_copy.dart';
import 'package:rstar_flutter/src/rust/api.dart';

CategoryDto _cat(int id, int groupId, String name) =>
    CategoryDto(id: id, groupId: groupId, name: name);

void main() {
  test('复制时跳过同名组与同名分类，只补缺失项', () async {
    // 来源账本：餐饮（午餐/晚餐）、交通（地铁）
    final source = <int, List<CategoryGroupTreeDto>>{
      0: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 10,
          name: '餐饮',
          detailType: 0,
          categories: <CategoryDto>[_cat(100, 10, '午餐'), _cat(101, 10, '晚餐')],
        ),
        CategoryGroupTreeDto(
          id: 11,
          name: '交通',
          detailType: 0,
          categories: <CategoryDto>[_cat(200, 11, '地铁')],
        ),
      ],
    };
    // 目标账本已有「餐饮/午餐」。
    final target = <int, List<CategoryGroupTreeDto>>{
      0: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 90,
          name: '餐饮',
          detailType: 0,
          categories: <CategoryDto>[_cat(900, 90, '午餐')],
        ),
      ],
    };
    final addedGroups = <(int, int, String)>[];
    final addedCategories = <(int, String)>[];

    final result = await copyCategories(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[0],
      loadTree: (bookId, type) async =>
          (bookId == 2 ? source[type] : target[type]) ??
          const <CategoryGroupTreeDto>[],
      addGroup: (bookId, type, name) async {
        addedGroups.add((bookId, type, name));
        return 91;
      },
      addCategory: (bookId, groupId, name) async {
        addedCategories.add((groupId, name));
        return 901;
      },
    );

    expect(result.groups, 1, reason: '只新建缺失的「交通」组');
    expect(result.categories, 2, reason: '晚餐 + 地铁，午餐已存在');
    expect(addedGroups, <(int, int, String)>[(1, 0, '交通')]);
    expect(addedCategories, <(int, String)>[(90, '晚餐'), (91, '地铁')]);
  });

  test('重复执行幂等：第二次不再新建', () async {
    final source = <int, List<CategoryGroupTreeDto>>{
      1: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 20,
          name: '收入',
          detailType: 1,
          categories: <CategoryDto>[_cat(300, 20, '工资')],
        ),
      ],
    };
    var target = <CategoryGroupTreeDto>[];
    var nextGroup = 90;
    var nextCategory = 900;

    Future<void> run() async {
      await copyCategories(
        fromBookId: 2,
        toBookId: 1,
        detailTypes: const <int>[1],
        loadTree: (bookId, type) async => bookId == 2
            ? (source[type] ?? const <CategoryGroupTreeDto>[])
            : target,
        addGroup: (bookId, type, name) async {
          target = <CategoryGroupTreeDto>[
            CategoryGroupTreeDto(
              id: nextGroup,
              name: name,
              detailType: type,
              categories: const <CategoryDto>[],
            ),
          ];
          return nextGroup++;
        },
        addCategory: (bookId, groupId, name) async {
          target = <CategoryGroupTreeDto>[
            CategoryGroupTreeDto(
              id: groupId,
              name: target.single.name,
              detailType: 1,
              categories: <CategoryDto>[_cat(nextCategory++, groupId, name)],
            ),
          ];
          return nextCategory;
        },
      );
    }

    await run();
    expect(target, hasLength(1));
    final second = await copyCategories(
      fromBookId: 2,
      toBookId: 1,
      detailTypes: const <int>[1],
      loadTree: (bookId, type) async => bookId == 2
          ? (source[type] ?? const <CategoryGroupTreeDto>[])
          : target,
      addGroup: (bookId, type, name) async => fail('不应再建组'),
      addCategory: (bookId, groupId, name) async => fail('不应再建分类'),
    );
    expect(second.groups, 0);
    expect(second.categories, 0);
  });
}
