# 08 功能差距表（原版 ↔ Rust 后端 ↔ 当前 Flutter）

> ⚠️ 已过时（2026-12-09）：本文基线与现状差距很大——bridge 现约 **188 个 pub fn**，
> `app/lib/src/pages/` 约 **31 个页面文件**；schema 已到 **v8**，`preferential_cents` /
> `fee_cents` / `address` 等列早已存在（v5/v6），路径也已统一为 `crates/rstar-*`。
> 本文仅作历史对照，勿据此判断当前缺口。

用于回答「到底缺了哪一块」。分三档：
**A = 后端有、UI 没有**（最容易补，只是页面工作）
**B = 后端没有、需要新写 Rust**（bridge + storage）
**C = 原版有、我们两端都没有**（功能级缺口）

当前基线：bridge **55 个 pub fn**；Flutter **12 个页面**
（home / create / list / accounts / categories / books / charts / recycle / budgets / cycles / reimburse / placeholder）；
原版约 **150 个功能页**（407 layout 去重后）。

---

## A. 后端已有、UI 未接（补页面即可）

| 能力 | 后端 | 当前 UI | 缺口 |
|---|---|---|---|
| 明细列表基本能力 | `day_groups` `list_recent` | ✅ 有页 | 行内缺 标签/报销/退款/图片/周期标记 |
| 明细编辑/删除 | `update_detail` `soft_delete_detail` | ✅ | 缺批量操作 |
| 账户 CRUD | `list_accounts_full` `insert/update/soft_delete` | ✅ | 缺账户类型分组、信用卡额度、排序、资产报表 |
| 分类树 CRUD/移动 | `list_category_tree` `insert/rename/move/soft_delete` | ✅ 基础 | 缺图标/颜色、常用标记、排序手势 |
| 账本 CRUD/切换 | `list_books` `switch_book` … | ✅ 基础 | 缺封面、月起算日、模板 |
| 币种/汇率 | `list_currencies` `set_currency_rate` | ✅ 基础 | 缺币种管理页（新增/删除/排序） |
| 预算 | `list/insert/update/soft_delete_budget` | ✅ 基础 | 缺结转、分类关联、今日额度、转移 |
| 周期账单 | `insert/update/set_enabled/run_due_cycles` | ✅ 基础 | 缺分期、到期提醒 |
| 报销 | `list_wait_reimburse` `set_bx_state` `next_bx_state` | ✅ 基础 | 缺确认报销、高级筛选、合计卡 |
| 回收站 | `list/restore/purge_recycle` | ✅ 基础 | 缺账本/账户回收页签、行内展示字段 |
| 图表 | `chart_summary`（分类/日/月/年） | ✅ fl_chart | 缺标签/角色/商家/账户维度、逐月序列 |
| 自动记账引擎 | `xxjz-autoparse` + `auto.rs`(bridge) + JNI | ❌ **完全无 UI** | 自动记账设置页、应用开关、草稿箱、已保存明细、短信 |

> 结论：**A 类占了「感觉功能缺失」的一半**——后端大多就绪，是页面没做。

## B. 后端缺、需要新写 Rust + bridge

| 能力 | 需要的 storage/bridge | 影响页 |
|---|---|---|
| 标签（组+标签+明细关联） | ✅ WP-22 已暴露（`list_tags/insert_tag/.../set_detail_tags`） | 记一笔、明细行、筛选 |
| 角色/成员（含 AA 分摊） | ✅ WP-22 已暴露（`list_members/.../set_detail_members`） | 记一笔、明细行、筛选 |
| 商家（组+商家） | ✅ WP-22 已暴露（`list_shops/insert_shop/...`） | 记一笔、明细行、筛选 |
| 全局搜索 | ✅ WP-22 已实现（`search_details` + `SearchFilter`，SQL 参数化） | 搜索页、高级筛选 |
| 备注历史 | ✅ WP-22 已实现（`recent_remarks`） | 备注弹层 |
| 配置项通用读写 | ✅ WP-22 已实现（`get_config/set_config` + 7 个预置键） | 主题/隐藏金额/月起算日/导航顺序/首页数据项 |
| 明细扩展字段 | ⚠️ 部分：字段已入 DTO，但 v1 schema 缺 `preferential_cents/fee_cents/address` 列（ADR-0018 / WP-22b） | 记一笔、明细行 |
| 模板（快捷记账） | `templates` 表存在，无 repo | 模板页、记一笔「♡」 |
| 草稿箱 | 无表（原版有）；可复用 details 加 `is_draft` | 自动记账页 |
| 分期 | cycles 有 `cycle_type`，无分期模型 | 周期页「分期」页签 |
| 应收应付 | 无表；原版用独立模型 | 抽屉入口 |
| 资产报表 | 无 | 账户页「资产报表」 |
| 备份打包 | csvio 有；缺 zip/DB 快照 + SAF | 备份页 |
| 导入（微信/支付宝/CSV） | `importer` 有 PC 侧；缺设备端 | 导入页 |

## C. 原版有、两端都没有（功能级）

1. **自动记账完整链路**：无障碍服务（已注册）+ 设置 UI + 应用开关 + 草稿箱 + 短信识别 + 常驻通知。
2. **快捷记账 / 桌面小组件 / URL Scheme / 桌面快捷方式**（P2）。
3. **应用锁**（指纹/手势）。
4. **通知与提醒**（记账提醒、信用卡还款、借贷还款）。
5. **多账本封面与模板体系**、首页自定义（数据一二三、封面文字、下拉动作）。
6. **明细日历视图**（detail_calendar_activity）。
7. **对账 / 合并 / 关联 / 迁移**（批量编辑高级功能）。
8. **图片/拍照/地理位置**。
9. **导出（CSV/Excel）设备端入口**。
10. **数据备份到云盘（WebDAV）**。

---

## 建议的补齐顺序（按用户价值/成本）

1. **P0-a 视觉与架构重做**：外壳（三 Tab + 抽屉 + FAB）、首页、记一笔、明细列表、账户、报表、
   设置首页 —— 先让「看起来/用起来像原版」，这是当前最刺眼的问题。
2. **P0-b 补 A 类缺口**：明细行标记、预算详情/转移、回收站分页签、币种管理、报销合计。
3. **P1-a 标签/角色/商家**（repo 已有，bridge + UI）。
4. **P1-b 搜索 + 高级筛选**（新 SQL）。
5. **P1-c 配置项 + 主题/显示设置**（configs repo）。
6. **P1-d 自动记账设置 UI**（引擎已有）。
7. **P1-e 备份/导入导出设备端**。
8. **P2**：小组件、URL Scheme、应用锁、通知提醒、日历视图、图片、分期、应收应付。

---

## D. 实施后新登记的缺口（WP-18/19/20 交付时核实）

### D1. bridge / storage 侧（拦住了交互，不是 UI 懒）
| 缺口 | 影响 | 归属 |
|---|---|---|
| 无 `batch_delete`（批量删只能逐笔 `soft_delete_detail` 循环） | 明细批量态一次删 N 笔 = N 次落库，非原子 | WP-22b |
| `search_details` 无总数/游标（只回前 N 条） | 「共 N 笔」实为返回条数；无分页滚动 | WP-22b |
| `DetailDto` 无图片路径（仅 `photo_count`） | 明细行图片只能显示「图标 + N 张」 | WP-24 |
| `AccountRowDto` 无额度/还款日 | 信用卡只能显示「已用/额度」，「还款日」缺失 | WP-22b |
| `chart_summary` 只聚合一级分类 | 报表只能做「大类」；小类/收入类别在 Dart 侧按 `day_groups` 聚合；标签/角色/商家/账户四维**隐藏**（宁可没有，不做假数据） | WP-22b |
| `tags.color` / `shops.address` / `details.preferential|fee|address` 无列 | 优惠/手续费/地址只收不落库（ADR-0018 已留档） | WP-22b |
| `templates` 表存在但无 repo | 记一笔「模板」只能空态 | WP-23 |

### D2. UI / 组件侧
- 设置页 8 入口中「记账设置/报表与统计/通知与提醒/应用锁/扩展功能/关于」仍是占位（WP-21a 只落主题与显示）。
- 账户 Tab 顶栏 `⋮ 更多`（排序 / 隐藏零余额）无法加入：动作属外壳顶栏，WP-20 被禁止改外壳。
- `CoverCard` 不支持「隐藏金额 / 右上动作 / 左右分栏合计」→ 净资产卡不得不在页面内自组；`DetailRow`
  副行只有一个槽位 → 明细行的账户名只能内联在「时间 · 账户」里，无法右对齐成独立列；
  `MemberPickerSheet` 标题固定「成员」（角色选择复用时文案不符）。均列入 WP-16 补件。
- 明细批量态只做了 全选/删除；迁移/编辑/合并/关联/对账/导出 属 P1，未做。

### D3. 原版证据缺口
- **明细列表 + 批量态没有有效原版采集**（`21-more-details` 是别的 App 的隐私弹窗，
  `25-more-details` 是预算详情）。采集脚本已加前台包名校验，待真机空闲时补采 `明细/批量/日历`。
