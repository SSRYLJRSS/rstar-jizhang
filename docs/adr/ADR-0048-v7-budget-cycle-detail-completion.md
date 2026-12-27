# ADR-0048：v7 只加不删扩展（预算范围 / 拆分合并 / 导入批次 / 账户共享额度）

- 状态：已批准（用户批准完整移植计划，2026-12-03）
- 日期：2026-12-03
- 关联：ADR-0045（v5 优惠/组合）、ADR-0047（v6 关联/对账/照片）

## 背景

v6 已落地关联、对账、照片、预算转移字段等，但仍有用户可见能力缺承载：

- 周期预算项需要排序、五维范围与自定义周期；现有 `budget_items` 没有 `sort`，
  而 `list_items_by_book` 已按 `sort` 排序，属于运行期错误。
- 拆分/合并需要记录父子关系；导入批次需要可撤销的批次标识。
- 组合需要组名，并让地址/照片有稳定落点。
- 账户共享额度需要组标识；成员头像需要路径列。

本轮按用户批准的完整移植计划做**一次 v7 只加不删**迁移。旧数据不重写金额/关系，
新增列全部有默认值或可空。

## 决策

### D1 Schema（`SCHEMA_VERSION = 7`）

| 对象 | 变更 | 语义 |
|---|---|---|
| `budget_items.sort` | `INTEGER NOT NULL DEFAULT 0` | 预算项排序；修复 `ORDER BY sort` |
| `budget_items.scope_json` | 可空 TEXT | 五维范围 JSON（groups/categories/accounts/members/shops/tags） |
| `budget_items.period_num` | `INTEGER NOT NULL DEFAULT 0` | `period_type=4` 自定义 N 天 |
| `details.split_parent_id` | 可空 INTEGER + 部分索引 | 拆分父单 id；**不加自引用 FK**，避免导入顺序/purge 失败 |
| `details.merged_into_id` | 可空 INTEGER + 部分索引 | 被合并原单指向新单；用于回收站守卫 |
| `details.combo_name` | 可空 TEXT | 组合组名（各分片同值） |
| `details.import_batch_id` | 可空 INTEGER + 部分索引 | 导入批次；批次可撤销 |
| `accounts.shared_limit_group` | 可空 TEXT | 共享额度组；同组额度只计一次 |
| `accounts.billing_day_mode` | `INTEGER NOT NULL DEFAULT 0` | 0 账单日当天归本期 / 1 归下期；只影响计算/展示 |
| `members.avatar_path` | 可空 TEXT | 成员头像相对路径 |
| `import_batches` | 新表 | 导入批次审计/撤销（source/file/created/total/imported/skipped/status/deleted） |

`budget_items.detail_type` 继续表示目标类型：0 支出预算 / 1 收入目标 / 2 结余目标。
预算周期 `period_type` 固定为 0 月 / 1 年 / 2 周 / 3 日 / 4 自定义 N 天，和 cycles 的
0 日 / 1 周 / 2 月 / 3 季 / 4 年 / 5 自定义 N 天是**两套枚举**，不得混用。

### D2 预算范围与结转

- `scope_json` 维度内 OR、维度间 AND；空数组/缺失 = 不限；一级分类范围包含其子类。
- 支出统计沿用 `Detail::budget_spent_delta` 口径；收入和结余单独聚合。
- 结转只复用 `carry_over_cents` / `next_carry_over_ms`，不新增幂等列；Dart 计算窗口，
  bridge 以期望旧 `next_carry_over_ms` 做乐观并发，重复提交不叠加。
- 月度 `budgets` 与周期 `budget_items` 不叠加：首页有 `show_home` 周期项时显示周期项，
  否则显示月度总预算。

### D3 拆分/合并/组合

- 拆分/合并关系用普通 INTEGER（无 FK）；回收站恢复父单/被合并原单必须拒绝或先处理
  子单/新单，purge 前解绑，避免余额翻倍。
- 拆分只允许普通支出/收入：同账户/币种/类型，复制分类/商家/备注/标签/图片/地址；
  拒绝转账/借贷/组合/退款/pre/成员分摊。
- 合并要求同账户/币种/类型，拒绝退款/pre/成员分摊；备注拼接、标签并集、图片合并。
- 组合保存新增组名、地址、图片；组合编辑原位更新，保留已有退款/关联。

### D4 工作日与提醒

- `CycleTemplate` 追加可选 `workday`（0 无/1 普通/2 法定），解析使用 `unwrap_or(0)`，
  旧 v1 模板不回归。只对“每天”周期开放。
- 法定工作日必须能区分“缓存不可用”和“该年无假期”；离线无缓存时禁止保存/执行，
  不退化成周一至周五。
- 提醒调度沿用原生 `AlarmManager`；本轮扩展到每日、还款、借贷、余额、到期、年费、
  预算、自动备份，点击带路由/账本。不引入 WorkManager/推送 SDK。

## 兼容与测试

- 不重命名/删除既有表列、DTO 字段、bridge 函数；新增列全部追加。
- 迁移测试覆盖 v6→v7：行数/金额/余额/软删/关系不变、`foreign_key_check` 空、
  `integrity_check=ok`、新列默认值、`budget_items` 排序可读、v6 备份可恢复。
- 旧 `.lch` 解密路径继续不使用；F3-05 外部/商业项不在本 ADR 范围。
