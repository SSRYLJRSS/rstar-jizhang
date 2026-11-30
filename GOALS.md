# GOALS — R星记账（Rstar）

> 一句话：把「小星记账」(com.cxincx.xxjz v4.0.8) 重写为**完全本地、功能独立**的安卓记账 App。
> 形态：Flutter（Material 3）前端 + Rust 后端（SQLite）+ 无障碍自动记账。
> 当前处于**维护期**：功能开发已完成，工作重点是修缺陷与补小功能。

## 1. 产品目标

1. **数据可迁移**：能从原 App 的 ObjectBox 库全量导入；支持 CSV 导入导出与备份恢复。
2. **核心闭环**：记账（支出/收入/转账/借贷/报销/币种）→ 明细（日/月/年 + 搜索筛选）→ 统计 → 账户余额 → 分类/账本管理。
3. **自动记账**：AccessibilityService 读支付页面文本，规则引擎生成账单/草稿，支持悬浮窗确认。
4. **完全本地**：无账号、无云同步（可选阿里云盘备份）、无统计上报、无广告；断网全功能可用。
5. **不碰原 App**：重写版与原 App 数据互不影响，不修改原 APK。

**明确不做**：会员/激活、支付、社交登录、广告 SDK、友盟/Bugly。

## 2. 当前状态（2026-11-30）

| 阶段 | 内容 | 状态 |
|---|---|---|
| M0–M2 | 工作空间/工具链、存储层、ObjectBox 导入器（1791 条真实明细对账一致） | ✅ |
| M3–M6 | 记一笔/明细/账户/分类/账本/图表/预算/周期/回收站/借贷/报销/币种 | ✅ |
| M7 | Flutter + FRB 全量重写（11 页） | ✅ |
| M8 | 按 `docs/ui-spec/` 重做外壳/首页/记一笔/列表/账户报表/设置（WP-16~21） | ✅ |
| WP-23 | 自动记账 UI + 悬浮窗、本地备份/恢复、CSV、阿里云盘备份 | ✅（云盘已真机打通） |

- 质量基线：`cargo test --workspace` **278 passed**；`flutter analyze` **0 issue**；双 ABI `p_align=0x4000`。
- 详细开发史：`docs/history/CHANGELOG.md`。

## 3. 架构与技术决策

- 架构、目录职责、依赖方向：见 `AGENTS.md §5`（单一出处，避免两处漂移）。
- ADR 索引（为什么这么选）：`docs/adr/README.md`。
- 硬约束（金额 `i64` 分 / 时间 `i64` 毫秒 UTC / 本地优先）：见 `AGENTS.md §4`。

## 4. 已知限制（用户可见，修复前先确认）

1. **发布签名为 debug key**：`app/android/app/build.gradle.kts` release 使用 debug 签名，不能正式分发。
2. **界面语言固定中文**：`MaterialApp.locale` 写死 `Locale('zh')`，英文 l10n 表已存在但不会被系统语言触发。
3. **schema v2 未实施**（WP-22b）：`tags.color`、`shops.address`、`details.preferential/fee/address` 只接收不落库；记一笔里优惠/手续费/还款日/退款目前是本地占位。
4. **自动记账真机待验收**：合成页面文本测试全绿，真实支付链路需真机手测；API 33+ 未声明 `POST_NOTIFICATIONS`，通知静默。
5. **CJK 组合输入**：真机中文输入法候选框行为未自动验证（ADR-0013 遗留）。
6. **P2 未做**：桌面小组件、应用图标库、URL Scheme、应用锁、日历视图、账单图片、分期。
7. **阿里云盘为内建凭据的 Web 客户端流程**，依赖服务端协议；换 client 需改 `local.properties`。

## 5. 待办与路线图

**P1（建议优先）**
- 修 `docs/history` 之外的现存缺陷（见最近一次审计报告 `docs/maintenance/audit-2026-11-30.md`）。
- WP-22b schema v2 迁移（优惠/手续费/地址/标签颜色落库），需先 ADR 演练。
- 发布签名方案（keystore + 版本号策略）。

**P2**
- 桌面小组件、通知提醒、URL Scheme、应用锁、日历视图、账单图片、分期。
- 英文界面真正跟随系统语言。

**P3（清理，需用户确认）**
- 移除旧 egui 线（`crates/rstar-android`、`java/`、`assets-android/`、`xtask dist`），统一到 Flutter 发布链路。

## 6. 维护约定

- 进度不再写进本文；用 `git log` 与 `docs/history/CHANGELOG.md`。
- 改目标/范围需用户确认，并在此文件更新；ADR 变更走 `docs/adr/`。
