// 账单图片的归属行与写回守卫。
//
// 组合账单的图片只挂在组根（首片）行；显示与写入都先归一到组根，
// 调用方无需自己重复解析 `combo_group_id`。
library;

import '../photo_store.dart';
import '../rust/api.dart';

/// 图片归属行：组合账单挂组根（首片），普通行就是自己。
int photoTargetOf(DetailDto d) =>
    d.comboGroupId > 0 ? d.comboGroupId.toInt() : d.id.toInt();

/// 写回前的 round-trip 守卫。
///
/// `parsePhotoPaths` 与 Rust 的 `s` 数组扫描口径一致；若历史数据解析条数与
/// Rust `photoCount` 不一致则只读，避免把丢条目的结果写回、永久丢图。
bool isPhotoRoundTripConsistent(DetailDto d) =>
    parsePhotoPaths(d.imgJson).length == d.photoCount.toInt();

/// 按 `ReorderableListView` 的索引语义移动一项（`newIndex` 为移动前插入位）。
///
/// 越界索引原样返回；返回新列表，不修改入参。重复路径按位置保留，
/// 查看器的 key 由调用方用 `index:path` 规避重复 key。
List<String> applyPhotoReorder(List<String> paths, int oldIndex, int newIndex) {
  if (oldIndex < 0 || oldIndex >= paths.length) {
    return List<String>.of(paths);
  }
  final out = List<String>.of(paths);
  var target = newIndex;
  if (oldIndex < target) target -= 1;
  target = target.clamp(0, out.length - 1);
  final item = out.removeAt(oldIndex);
  out.insert(target, item);
  return out;
}
