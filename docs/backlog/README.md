# 待办与未完成事项

> 只放**还没做**的事。已完成的不迁移到这里，历史见 `docs/history/CHANGELOG.md`。
> 开工前确认优先级与范围；跨 schema/依赖/包名的改动先写 ADR。

## 已有工作包

| 事项 | 文件 | 优先级 | 前置 |
|---|---|---|---|
| schema v2：标签颜色 / 商家地址 / 明细优惠·手续费·地址落库 | [WP-22b-schema-v2.md](WP-22b-schema-v2.md) | P1 | ADR-0018 + 备份演练 |

## 待立项（来自 2026-11-30 审计与已知限制）

| 事项 | 说明 | 优先级 |
|---|---|---|
| 发布签名 | release 目前用 debug key，需 keystore + 版本号策略 | P1 |
| 界面语言跟随系统 | `MaterialApp.locale` 写死 `zh`，英文表闲置 | P2 |
| 自动记账真机验收 | 真实支付链路 + API 33+ 通知权限 | P1（需用户配合） |
| P2 生态 | 桌面小组件、URL Scheme、应用锁、日历视图、账单图片、分期 | P2 |
| 旧 egui 线清理 | 删除 `crates/rstar-android`、`java/`、`assets-android/`、`xtask dist`，统一发布链路 | ✅ 已完成（ADR-0064） |
