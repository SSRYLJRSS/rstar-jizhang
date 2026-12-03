# 08 · 官方资料与本地证据

> 本轮检索/读取日期：2026-11-30。官方文档是在线滚动文档，执行者应重新核对；不得因为官方页面展示了某个 Flutter 版本，就升级本项目 SDK。

## 1. Flutter 官方依据

| 资料 | 本包采用的结论 | 不用于证明 |
|---|---|---|
| [Widget testing](https://docs.flutter.dev/cookbook/testing/widget/introduction) | 使用项目已有 `flutter_test`、`WidgetTester`、`pumpWidget` 做组件和交互测试 | 不能代替真实设备、Rust 或系统服务测试 |
| [Accessibility testing](https://docs.flutter.dev/ui/accessibility/accessibility-testing) | 检查文本缩放、语义、对比、点击目标；新/改目标采用至少 48dp | 不能仅凭自动 checker 宣称全部可访问性通过 |
| [LayoutBuilder API](https://api.flutter.dev/flutter/widgets/LayoutBuilder-class.html) | 根据父约束布局，窄屏用实际 constraints，不按设备名猜 | 不要求重写所有页面 |
| [Performance best practices](https://docs.flutter.dev/perf/best-practices) | 降低 build 成本、局部 setState、长列表懒加载、避免不必要复杂效果 | 不要求无测量地重写 Rust 或拆成大量 widget |
| [matchesGoldenFile](https://api.flutter.dev/flutter/flutter_test/matchesGoldenFile.html) | golden 需要固定字体、OS/Flutter 环境；与人工截图互补 | 不把跨平台字体差异误判为业务回归 |
| [Integration testing](https://docs.flutter.dev/testing/integration-tests) | 真机集成测试与 widget 测试层次不同 | 本任务不因此自动新增 `integration_test` 依赖 |

补充说明：本次看到的官方页面版本号属于文档站点，不是本项目版本要求。项目继续以 `app/pubspec.yaml`、锁文件和当前环境为准。

## 2. Android 官方依据

| 资料 | 用途 | 边界 |
|---|---|---|
| [WindowManager.LayoutParams](https://developer.android.com/reference/android/view/WindowManager.LayoutParams#TYPE_ACCESSIBILITY_OVERLAY) | 核对现有无障碍 overlay 类型的官方定义 | 当前 AutoPanel 与系统授权是主证据；不据此新增权限或改变窗口类型 |
| [Android accessibility](https://developer.android.com/guide/topics/ui/accessibility/apps) | 触控、语义和可读性检查入口 | 不用通用建议覆盖现有产品保存行为 |
| [UI Automator](https://developer.android.com/training/testing/other-components/ui-automator) | 跨应用/系统 UI 自动化的候选工具 | 只有现有工程已有设施才用；新增测试依赖先审批 |

Android 页面可能按地区/语言动态渲染；若在线抓取只返回导航，不得编造具体条文。实施时以官方 IDE/SDK 源码和真机行为复核。

## 3. 图标与产品形态参考

- [Material Icons 文档](https://developers.google.cn/fonts/docs/material_icons?hl=zh-cn)：现有本地 Material 图标、单色着色与许可背景。
- [Iconify 图标目录](https://icones.js.org/)：仅作检索，不是换库要求。
- [Quicken Reports](https://www.quicken.com/features/get-insights-with-reports/)：构成、趋势和自定义报表的产品背景。
- [YNAB Reports](https://www.ynab.com/ynab-reports-and-data/)：收支与分类报表背景。

这些产品资料只支持形态选择，不能证明 R 星记账已有某个接口或某种金额口径。

## 4. 本地强证据

以下行内路径统一以 `rust-rewrite/` 根为基准；`../ui-reference/` 是仓库相邻的真实 Demo 目录，不在仓库内部。

| 证据 | 路径 | 能证明什么 |
|---|---|---|
| v5.2 Demo | `../ui-reference/rstar-demo.html` | 用户接受的视觉与浏览器交互 |
| v5.2 验收第 13 节 | `../ui-reference/demo-validation.md` | 账户间距、居中、月/年、账本菜单、悬浮窗分类在浏览器内的结果 |
| 最终截图 | `../ui-reference/validation/v5_1-*`、`../ui-reference/validation/v5_2-*` | 指定状态的外观 |
| 当前设计 token | `app/lib/src/design/tokens.dart` | 已存在八色板、主题和间距 |
| 当前主题 | `app/lib/src/design/theme.dart` | 已有浅/深主题、字体缩放和控件主题 |
| 当前组件 | `app/lib/src/design/components/` | 可复用卡片、Sheet、圆标、流水行 |
| 当前路由 | `app/lib/main.dart`、`app/lib/src/shell/app_shell.dart` | 真实页面和入口 |
| 当前 DTO | `app/lib/src/rust/api.dart` | 现有字段与函数签名，只读 |
| 原生面板 | `app/android/app/src/main/java/com/cxincx/rstar/AutoPanel.kt` | 已有 overlay、四列快捷分类、草稿和保存路径 |
| 已接受 ADR | `docs/adr/` | 数据与行为的正式决策 |

## 5. 验证边界

官方资料与本包只提供实施和验证方法，不证明以下事项已完成：

- Flutter analyze/test 的本轮真实通过。
- Rust/SQLite 持久化本轮通过。
- Android 权限、IME、返回键、服务销毁和点击穿透。
- 真实多账本、备份恢复、云同步和导入导出。
- 真实历史资产趋势。

这些必须由执行 AI 在真实项目中分别验证。
