// 选图来源弹层：拍照 / 相册（共享 record/pickers 层）。
//
// 记一笔页、面板与图片查看器共用同一套入口文案与图标；返回 true 表示相机、
// false 表示相册、null 表示取消。
library;

import 'package:material_ui/material_ui.dart';

import '../../l10n.dart';
import '../widgets/record_focus.dart';

/// 弹出选图来源；调用方据返回值决定拍照或相册取图。
Future<bool?> showPhotoSourceSheet(
  BuildContext context, {
  FocusNode? returnFocus,
}) {
  final s = stringsOf(context);
  final future = showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            key: photoSourceCameraKey,
            leading: const Icon(Icons.photo_camera_outlined),
            title: Text(s.photoSourceCamera),
            onTap: () => Navigator.of(sheetContext).pop(true),
          ),
          ListTile(
            key: photoSourceGalleryKey,
            leading: const Icon(Icons.photo_library_outlined),
            title: Text(s.photoSourceGallery),
            onTap: () => Navigator.of(sheetContext).pop(false),
          ),
        ],
      ),
    ),
  );
  return withRecordFocusReturn(future, returnFocus);
}

/// 弹层测试用键：拍照。
Key photoSourceCameraKey = const ValueKey<String>('photo-source-camera');

/// 弹层测试用键：相册。
Key photoSourceGalleryKey = const ValueKey<String>('photo-source-gallery');
