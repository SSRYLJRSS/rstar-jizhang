// 共享弹层焦点返回钩子：内部 sheet 关闭后把焦点还给触发控件。
library;

import 'package:material_ui/material_ui.dart';

/// 等待 [future] 完成后，将焦点请求回 [returnFocus]（若仍挂载且可聚焦）。
///
/// 用 post-frame 回调避开路由退场/释放期间抢焦点；首页与面板的触发控件
/// 传入同一 [FocusNode] 即可在 widget 测试与 TalkBack 下验证焦点返回。
Future<T?> withRecordFocusReturn<T>(
  Future<T?> future,
  FocusNode? returnFocus,
) async {
  final result = await future;
  if (returnFocus != null) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (returnFocus.context == null) return;
      if (!returnFocus.canRequestFocus) return;
      returnFocus.requestFocus();
    });
  }
  return result;
}
