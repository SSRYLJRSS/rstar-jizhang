// 选图来源弹层：拍照 / 相册。
//
// 记一笔页与图片查看器共用同一套入口文案与图标；返回 true 表示相机、
// false 表示相册、null 表示取消。
library;

import 'package:material_ui/material_ui.dart';

import '../l10n.dart';

/// 弹出选图来源；调用方据返回值决定 `pickAndStorePhoto(camera:)`。
Future<bool?> showPhotoSourceSheet(BuildContext context) {
  final s = stringsOf(context);
  return showModalBottomSheet<bool>(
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
}

/// 弹层测试用键：拍照。
Key photoSourceCameraKey = const ValueKey<String>('photo-source-camera');

/// 弹层测试用键：相册。
Key photoSourceGalleryKey = const ValueKey<String>('photo-source-gallery');
