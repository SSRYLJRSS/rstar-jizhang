# 10 · 迁移执行进度

> 当前只是指导书交付，所有实施卡初始为“未开始”。执行 AI 必须根据真实磁盘状态更新，不能预填通过。

## 基线

- 指导书核验 commit：`1e3d6646c8c9e301e4a00598daeb3282cc826801`（**本仓库历史中不存在该对象**）
- 执行者实际 commit：`04314891b7e0851bae9f1f9210d1605144cd47ac`（`chore: refresh dual-ABI rust bridge libraries`）
- 差距重核结论：HEAD 已包含 RP-04/05/13/31/32/33/34 提交，与 `09-current-gap-register.md` 的“RP 已落地”一致；未发现与该表冲突的新事实。
- 工作区已有改动：`AGENTS.md`、`docs/ui-spec/README.md`、`docs/ui-spec/02-design-language.md`（指导书侧文本修订，非产品代码）；未跟踪 `docs/adr/ADR-0037-*.md`、`docs/maintenance/repair-plan-2026-11-30/`、`docs/ui-migration-v5/`。
- 产品代码 `app/` 在开工前**无未提交改动**。
- 执行者：ZCode 执行会话
- 最近更新：2026-12-01

## 卡片状态

状态只允许：`未开始 / 进行中 / 阻塞 / 待验收 / 已完成`。

| 卡片 | 状态 | 负责人/执行会话 | 测试结果 | 证据路径 | 备注/阻塞 |
|---|---|---|---|---|---|
| UI-00 基线 | 已完成 | ZCode 主会话 | analyze 0 issue；test 62 passed | `build-cache/ui-migration-v5/UI-00/` | 基线 commit 不同，已重核 |
| UI-01 令牌与组件 | 已完成 | ZCode 主会话 | analyze 0 issue；test 72 passed | `build-cache/ui-migration-v5/UI-01/` | 组件测试 `test/design_components_test.dart` |
| UI-02 弹层与双列 | 已完成 | 子执行体 A | analyze 0；dual_pane_picker_test 13 passed | `build-cache/ui-migration-v5/UI-02/` | 新增 DualPanePicker + PickerSheet.scrollable |
| UI-03 外壳与首页 | 已完成 | 子执行体 E | analyze 0；home/app_shell 15 passed | `build-cache/ui-migration-v5/UI-03/` | 账名下拉 + 抽屉去摘要 |
| UI-04 记一笔 | 已完成 | 子执行体 B | analyze 0；create_page 11 passed | `build-cache/ui-migration-v5/UI-04/` | DualPanePicker 接线；memberShares 补丁语义 |
| UI-05 明细搜索 | 已完成 | 子执行体 C | analyze 0；list/search 17 passed | `build-cache/ui-migration-v5/UI-05/` | 扩展路由参数与空值桶过滤 |
| UI-06 账户资产 | 已完成 | 子执行体 D | analyze 0；accounts_page_test 8 passed | `build-cache/ui-migration-v5/UI-06/` | 资产报表内容在报表 Tab，移交 UI-08 |
| UI-07 设置偏好 | 已完成 | ZCode 主会话 | analyze 0；12 passed | `build-cache/ui-migration-v5/UI-07/` | 新增 /report-custom |
| UI-08 报表 | 已完成 | 子执行体 G | analyze 0；report/charts 29 passed | `build-cache/ui-migration-v5/UI-08/` | 月/年、六维、趋势、偏好、钻取 |
| UI-09 预算/周期/报销 | 已完成 | 子执行体 F | analyze 0；本卡+共享 24 passed | `build-cache/ui-migration-v5/UI-09/` | 删除预算转移假 toast |
| UI-10 次级页与占位门控 | 已完成 | 子执行体 H | analyze 0；secondary_pages 15 passed | `build-cache/ui-migration-v5/UI-10/` | 占位页门控收紧 |
| UI-11 自动设置 | 已完成 | 子执行体 I | analyze 0；7 passed | `build-cache/ui-migration-v5/UI-11/` | 总开关与服务状态独立 |
| UI-12 原生悬浮窗 | 待验收 | 子执行体 J + 主会话复核 | debug APK 构建通过；Kotlin 编译无误 | `build-cache/ui-migration-v5/UI-12/` | **真机专项全部未验证**（无真机） |
| UI-13 最终验收 | 待验收 | ZCode 主会话 | analyze 0；全量 test 220 passed | `build-cache/ui-migration-v5/UI-13-*.txt` | release 签名参数缺失；见最终报告 |

## 当前执行卡记录

```text
卡片：
开始时间：
基线 commit：
读取的文件：
发现的现状：
计划最小改动：
```

完成后把本段移到下方“历史记录”，并恢复空白模板供下一卡使用。

## 测试台账

| 时间 | 卡片 | 命令 | 退出码 | 通过/失败摘要 | 原始输出路径 |
|---|---|---|---|---|---|
| 待填写 |  |  |  |  |  |

## 页面覆盖台账

| 页面/入口 | 当前路由 | 对应卡片 | 视觉验收 | 数据/导航验收 | 备注 |
|---|---|---|---|---|---|
| 首页 | 根 Tab | UI-03 | 未验证 | 未验证 |  |
| 账户 | 根 Tab | UI-06 | 未验证 | 未验证 |  |
| 报表 | 根 Tab | UI-08 | 未验证 | 未验证 |  |
| 记一笔 | /create | UI-04 | 未验证 | 未验证 |  |
| 明细 | /list | UI-05 | 未验证 | 未验证 |  |
| 搜索/筛选 | 现有路由 | UI-05 | 未验证 | 未验证 |  |
| 账本 | /books | UI-03 | 未验证 | 未验证 |  |
| 设置 | /settings | UI-07 | 未验证 | 未验证 |  |
| 自定义报表 | /report-custom | UI-07 | 未验证 | 未验证 | 待新增 |
| 预算 | /budgets | UI-09 | 未验证 | 未验证 |  |
| 周期/分期 | /cycles | UI-09 | 未验证 | 未验证 |  |
| 报销 | /reimburse | UI-09 | 未验证 | 未验证 |  |
| 应收应付（未实装） | /receivable 占位 | UI-10 | 未验证 | 未验证 | 仅占位；release 无入口 |
| 回收站 | /recycle | UI-10 | 未验证 | 未验证 |  |
| 备份 | /backup | UI-10 | 未验证 | 未验证 |  |
| 导入导出 | /import-export | UI-10 | 未验证 | 未验证 |  |
| 云盘 | /cloud | UI-10 | 未验证 | 未验证 |  |
| 自动记账设置 | /auto-bookkeeping | UI-11 | 未验证 | 未验证 |  |
| Android 悬浮窗 | 无障碍服务 | UI-12 | 未验证 | 未验证 | 真机专项 |
| 关于 | 设置 → AboutPage | UI-10 | 未验证 | 未验证 | 真实版本/许可 |
| 帮助（未实装） | /help 占位 | UI-10 | 未验证 | 未验证 | 仅占位；release 无入口 |
| 首页显示（未实装） | /home-settings 占位 | UI-10 | 未验证 | 未验证 | 不新增配置键；release 无入口 |
| 设置内其他未实装项 | PageKey.settings 占位 | UI-07/10 | 未验证 | 未验证 | 保留 showUnfinished 门控 |

## 停止条件记录

| 时间 | 卡片 | 触发条件 | 证据 | 用户决定 | 结果 |
|---|---|---|---|---|---|
| 暂无 |  |  |  |  |  |

## 历史记录

每张卡完成后追加，不覆盖旧记录：

```text
### UI-xx · 日期
- 状态：
- 改动文件：
- 测试：
- 截图：
- 未验证：
- 回滚点：
- 审查意见：
```

### UI-00 · 2026-12-01
- 状态：已完成
- 改动文件：无产品代码（仅证据与本文档）
- 测试：`flutter analyze` 0 issue；`flutter test` 62 passed
- 截图：无（当时无运行设备）
- 未验证：真机/桌面截图
- 回滚点：无

### UI-01 · 2026-12-01
- 状态：已完成
- 改动文件：design/tokens.dart、design/theme.dart、design/components/app_card.dart、design/components/category_avatar.dart、test/design_components_test.dart
- 测试：analyze 0 issue；全量 72 passed（新增 10）
- 未验证：真机截图
- 回滚点：上述 5 个文件

### UI-02 · 2026-12-01
- 状态：已完成
- 改动文件：design/components/picker_sheet.dart（新增 scrollable，默认 true 兼容旧调用）、新增 design/components/dual_pane_picker.dart、l10n（3 条通用选择器文案）、test/dual_pane_picker_test.dart
- 测试：analyze 0 issue；dual_pane_picker_test 13 passed
- 未验证：浅/深与 320/393 截图、真机 IME
- 回滚点：上述 4 个文件

### UI-06 · 2026-12-01
- 状态：已完成
- 改动文件：pages/accounts_page.dart、test/accounts_page_test.dart
- 测试：analyze 0 issue；accounts_page_test 8 passed（含 12dp 间距几何断言）
- 未验证：真机截图、1.3/1.5 倍字体实机
- 备注：资产报表内容位于报表 Tab（ChartsPage），本卡白名单不含，已移交 UI-08
- 回滚点：上述 2 个文件

### UI-07 · 2026-12-01
- 状态：已完成
- 改动文件：新增 pages/charts/report_preferences.dart、新增 pages/report_custom_page.dart、pages/settings_page.dart、main.dart、l10n（30 条中英）、test/report_preferences_test.dart、test/report_custom_page_test.dart
- 测试：analyze 0 issue；两个测试文件 12 passed
- 未验证：重启进程后偏好恢复（bridge getConfig/setConfig 走既有实现）、截图
- 回滚点：上述 7 个文件

### UI-08 · 2026-12-01
- 状态：已完成
- 改动文件：pages/charts_page.dart、calendar.dart（新增 civilYearMonths）、shell/app_shell.dart（仅报表顶栏）、新增 pages/charts/{report_models,report_data,report_charts,report_period_bar}.dart、test/{report_aggregation,charts_page}_test.dart
- 测试：analyze 0；本卡 29 passed；相关回归 26 passed
- 未验证：真机截图、真实账本端到端
- 回滚点：上述文件

### UI-09 · 2026-12-01
- 状态：已完成
- 改动文件：budgets_page.dart、cycles_page.dart、reimburse_page.dart、l10n、3 个新测试
- 测试：analyze 0；本卡+共享 24 passed
- 未验证：真机截图、预算详情页交互
- 回滚点：上述文件

### UI-10 · 2026-12-01
- 状态：已完成
- 改动文件：recycle/backup/import_export/cloud/about/categories/placeholder 页面、l10n、test/secondary_pages_test.dart
- 测试：analyze 0；15 passed（含 release 门控与 320dp）
- 未验证：云盘真实授权与上传、真实备份恢复流程
- 回滚点：上述文件

### UI-11 · 2026-12-01
- 状态：已完成
- 改动文件：auto_bookkeeping_page.dart、新增 pages/auto/{auto_bookkeeping_gateway,auto_bookkeeping_view}.dart、l10n、test
- 测试：analyze 0；7 passed
- 未验证：系统无障碍授权跳转与预览真机行为
- 回滚点：上述文件

### UI-12 · 2026-12-01
- 状态：待验收（真机专项未验证）
- 改动文件：AutoPanel.kt（+534/−327）、新增 AutoPanelTheme.kt、AutoPanelCategoryPicker.kt
- 测试：`flutter build apk --debug` 成功（Gradle assembleDebug 15.1s）
- 主会话复核：标题 ✕ 恢复基线语义（discard），遮罩/返回键仅关窗保留草稿；✕ 触控 48dp
- 未验证：真机全部专项（授权/IME/返回/字体/深色/100+ 分类/三语义/点击穿透/服务重启）
- 回滚点：AutoPanel.kt + 两个新增 Kotlin 文件

### UI-13 · 2026-12-01
- 状态：待验收（release 签名缺失、真机未验证）
- 结果：analyze 0；全量 test 220 passed；debug APK 模拟器全新安装启动成功
- 装机发现并修复：账户 Hero 渐变→平坦白卡；新装首启 `table books already exists`（ensureDb 并发合并 + 3 项回归测试）；记一笔拍照假入口纳入 release 门控
- 未验证：release APK（缺 rstar.release.* 签名参数）、真机专项、320dp 与 1.3/1.5 倍字体截图
- 报告：`build-cache/ui-migration-v5/UI-13/final-report.md`
