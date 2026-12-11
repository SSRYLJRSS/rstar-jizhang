// 图片查看器的数据源：只暴露“读一笔明细 / 写回图片”两个动作。
//
// 写回走 bridge 的窄接口 `set_detail_photos`（只改 `details.img_json`），
// 不构造 `DetailSaveInput`，因此不会夹带金额/账户/对方账户等账务字段。
library;

import '../rust/api.dart';

/// 查看器依赖的数据源（测试用假实现替换）。
abstract class PhotoViewerDataSource {
  /// 读取一笔明细（组合账单由调用方按 `photoTargetOf` 取组根）。
  Future<DetailDto> loadDetail(int id);

  /// 写回图片 JSON；返回受影响行数（0 = 已删除/不可写）。
  Future<int> savePhotos({required int detailId, required String photosJson});
}

/// 桥接实现：直接调用生成函数，不做任何 DTO 映射。
class BridgePhotoViewerDataSource implements PhotoViewerDataSource {
  /// [load] / [save] 默认指向生成函数，测试可注入假函数验证参数面。
  BridgePhotoViewerDataSource({LoadDetail? load, SavePhotos? save})
    : _load = load ?? _bridgeLoadDetail,
      _save = save ?? _bridgeSavePhotos;

  final LoadDetail _load;
  final SavePhotos _save;

  @override
  Future<DetailDto> loadDetail(int id) => _load(id);

  @override
  Future<int> savePhotos({
    required int detailId,
    required String photosJson,
  }) => _save(detailId: detailId, photosJson: photosJson);
}

/// 读取明细的函数形态。
typedef LoadDetail = Future<DetailDto> Function(int id);

/// 写回图片的函数形态（只有 `detailId` 与 `photosJson`）。
typedef SavePhotos =
    Future<int> Function({required int detailId, required String photosJson});

Future<DetailDto> _bridgeLoadDetail(int id) => getDetail(id: id);

Future<int> _bridgeSavePhotos({
  required int detailId,
  required String photosJson,
}) async =>
    (await setDetailPhotos(detailId: detailId, photosJson: photosJson)).toInt();
