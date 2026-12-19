# ADR-0036：release 隐藏未完成入口与版本信息单一来源

- 状态：接受（2026-11-30）；2026-12-19 局部修订草案（B04，待 owner 书面批准 M-GATE）
- 相关：RP-34 / B7 / B04

## 背景

1. 设置页 6/8 入口、抽屉「应收应付」「帮助」、首页封面/提示、记一笔「模板」、
   预算「转账」、分类/账户选择器顶栏按钮都只弹「将在后续版本接入」或
   完全无响应。用户看到的入口没有实际结果。
2. 设置页「关于」卡片副标题硬编码「版本 4.0.8」，与 pubspec/安装包真实版本
   不一致；再新增一份 Dart 版本常量会产生第三个来源。

## 决策

1. 新增 `feature_flags.dart`：`kShowUnfinishedEntries` 默认取
   `!kReleaseMode`，可用 `--dart-define=RSTAR_SHOW_UNFINISHED_ENTRIES` 覆盖。
   release 隐藏未完成入口；debug 保留便于继续开发。
2. release 同时不注册 `/receivable`、`/help`、`/home-settings` 占位路由，
   避免深链或历史路由重新暴露占位页；设计画廊仍仅 `kDebugMode` 注册。
   - **2026-12-19 修订草案（B04 / UI-19 / UX-10b，待 M-GATE 批准）**：`/receivable`（应收应付管理）已具备真实功能页，**仅放开抽屉 `/receivable` 入口**，不再受 `showUnfinished` 门控限制；其余未完成入口（如 `/help` 等占位入口）仍严格按本 ADR 门控隐藏。
3. 删除选择器内三个 `onPressed: () {}` 空按钮；未实现就不展示。
4. 设置页「关于」改为真实 `AboutPage`：应用名、版本名、构建号、包名、
   本地数据/隐私说明。
5. 版本唯一来源为原生 PackageManager：Kotlin channel 新增 `appVersion`
   返回 `versionName/versionCode/packageName`；Dart 只渲染，读取失败显示
   「版本信息不可用」，不硬编码第二份版本号。
6. 设置项文案不再写死版本号；关于卡片副标题改为「应用信息与隐私说明」。

## 后果

- release 用户看到的每个入口都能到达真实页面或执行真实动作。
- 未完成功能恢复时，只需实现页面并把入口从门控中移出。
- 版本显示与安装包一致（CI 覆盖 versionCode/versionName 时同样正确）。

## 备选与否决理由

- 「保留入口但改 toast 文案」：仍是假入口，否决。
- Dart 读取 `pubspec.yaml` 或编译期常量：安装包版本可能被 CI 覆盖，
  且需要额外打包资源，否决。
