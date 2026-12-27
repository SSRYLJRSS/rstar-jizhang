// 长按拖动排序监听（300ms）：分类管理、账户列表共用。
//
// Flutter 自带的 `ReorderableDelayedDragStartListener` 固定用 500ms
// （`kLongPressTimeout`），本项目的「长按排序」口径是约 300ms，因此这里用
// 同名默认值覆盖它的识别器延时。短按 / 滑动仍归列表滚动与点击，不被拖动抢占。
library;

import 'package:flutter/gestures.dart'
    show DelayedMultiDragGestureRecognizer, MultiDragGestureRecognizer;
import 'package:material_ui/material_ui.dart';

/// 长按约 300ms 后开始拖动，供 [ReorderableListView] 整行排序使用。
class DelayedReorderableDragStartListener
    extends ReorderableDelayedDragStartListener {
  /// 创建长按拖动监听。
  const DelayedReorderableDragStartListener({
    super.key,
    required super.child,
    required super.index,
    super.enabled,
    this.delay = const Duration(milliseconds: 300),
  });

  /// 按住多久后开始拖动（默认 300ms）。
  final Duration delay;

  @override
  MultiDragGestureRecognizer createRecognizer() =>
      DelayedMultiDragGestureRecognizer(delay: delay, debugOwner: this);
}
