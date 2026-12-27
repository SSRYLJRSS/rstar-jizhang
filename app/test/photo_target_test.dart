import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/photo/photo_target.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_data_source.dart';
import 'package:rstar_flutter/src/rust/api.dart';

DetailDto _detail({
  int id = 1,
  int comboGroupId = 0,
  int photoCount = 0,
  String imgJson = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  id: id,
  detailType: 0,
  timeMs: 0,
  amountCents: 100,
  sign: '-',
  categoryName: '',
  accountName: '',
  remark: '',
  groupId: 0,
  categoryId: 0,
  accountId: 0,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: comboGroupId,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: photoCount,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: imgJson,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

void main() {
  test('photoTargetOf：普通行取自己，组合行取组根', () {
    expect(photoTargetOf(_detail(id: 11)), 11);
    expect(photoTargetOf(_detail(id: 12, comboGroupId: 11)), 11);
  });

  test('round-trip 守卫：条数一致才允许写回', () {
    expect(isPhotoRoundTripConsistent(_detail()), isTrue, reason: '无图 0 == 0');
    expect(
      isPhotoRoundTripConsistent(
        _detail(
          photoCount: 2,
          imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
        ),
      ),
      isTrue,
    );
    // 文件名含 `]`：扫描口径与 Rust 一致，条数不再被截断。
    expect(
      isPhotoRoundTripConsistent(
        _detail(
          photoCount: 2,
          imgJson: '{"s":["book_1/a]b.jpg","book_1/b.jpg"]}',
        ),
      ),
      isTrue,
    );
    // 条数确实不一致（历史坏数据/重复计数）时仍拒绝写回。
    expect(
      isPhotoRoundTripConsistent(
        _detail(
          photoCount: 3,
          imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
        ),
      ),
      isFalse,
    );
  });

  test('applyPhotoReorder：按 ReorderableListView 索引移动且不改入参', () {
    final paths = <String>['a', 'b', 'c'];
    expect(applyPhotoReorder(paths, 0, 2), <String>['b', 'a', 'c']);
    expect(applyPhotoReorder(paths, 2, 0), <String>['c', 'a', 'b']);
    expect(paths, <String>['a', 'b', 'c'], reason: '入参保持不变');
    expect(applyPhotoReorder(paths, 5, 1), <String>['a', 'b', 'c']);
  });

  test('applyPhotoReorder：重复路径按位置保留', () {
    final paths = <String>['a', 'a', 'b'];
    expect(applyPhotoReorder(paths, 2, 0), <String>['b', 'a', 'a']);
  });

  test('桥接数据源只把 (detailId, photosJson) 交给生成函数', () async {
    var loadCalls = 0;
    int? savedId;
    String? savedJson;
    final source = BridgePhotoViewerDataSource(
      load: (id) async {
        loadCalls++;
        return _detail(id: id);
      },
      save: ({required int detailId, required String photosJson}) async {
        savedId = detailId;
        savedJson = photosJson;
        return 1;
      },
    );

    final detail = await source.loadDetail(7);
    expect(detail.id, 7);

    final affected = await source.savePhotos(
      detailId: 7,
      photosJson: '{"s":["book_1/a.jpg"]}',
    );
    expect(affected, 1);
    expect(loadCalls, 1);
    expect(savedId, 7);
    expect(savedJson, '{"s":["book_1/a.jpg"]}');
  });

  test('桥接实现可赋给抽象接口（参数面只有两字段）', () {
    final PhotoViewerDataSource source = BridgePhotoViewerDataSource();
    expect(source, isA<BridgePhotoViewerDataSource>());
  });
}
