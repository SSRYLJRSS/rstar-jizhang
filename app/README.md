# Rstar Flutter 前端

R星记账（Rstar）的 Flutter UI 层。数据与业务逻辑全部在 Rust 侧
（`../crates/rstar-bridge`），Dart 只做界面与平台通道。

## 目录

```
lib/main.dart            路由与主题入口
lib/src/pages/           业务页面（外壳见 shell/）
lib/src/design/          设计令牌与组件（页面禁止硬编码颜色/圆角/字号）
lib/src/rust/            flutter_rust_bridge 生成代码，勿手改
lib/src/l10n.dart        中英文案表
lib/src/platform/        无障碍/SAF/浏览器等平台通道
android/                 原生壳（无障碍服务、悬浮窗、阿里云盘授权 Activity）
```

## 开发命令

```bash
export PUB_HOSTED_URL=https://pub.flutter-io.cn \
       FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn \
       PATH="/f/tools/flutter/bin:$PATH"

flutter analyze          # 必须 0 issue
flutter test
flutter build apk --release
```

改动 `crates/rstar-bridge/**` 后必须重生成绑定并刷新 jniLibs，步骤见
`../docs/maintenance/pitfalls.md §3`。完整约定见 `../AGENTS.md`。
