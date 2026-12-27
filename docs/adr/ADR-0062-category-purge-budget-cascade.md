# ADR-0062：分类彻底删除级联删除绑定预算

- 状态：已批准（2026-12-09 用户确认修复存量数据类问题；方案经多代理互审）
- 相关：ADR-0034（预算总额口径）、ADR-0048（v7 预算字段）、ADR-0061（v9 迁移）
- 实施：`crates/rstar-storage/src/repo/category.rs`

## 背景

`budgets.class_group_id → type_groups(id)`、`class_category_id → categories(id)`
均为可空硬外键，无 `ON DELETE` 子句；生产连接 `PRAGMA foreign_keys=ON`。
`purge_group` / `purge_category` 目前只解绑 `details`，只要任一月份的预算绑定
该分类，`DELETE FROM categories/type_groups` 就会 FK 失败并整事务回滚。

曾考虑「purge 时把预算两列置 NULL」（与明细解绑一致），但该方案会造出
**孤立预算**：`budget_spent_cents` 以 `d.group_id == class_group_id` /
`d.category_id == class_category_id` 匹配，`NULL == NULL` 会把所有未分类明细
算进来；行名为空、表单再保存会被「请选择分类」拦截，且回收站中的预算恢复后
也失去绑定。因此不采用。

## 决策

1. `purge_group`（同一事务内，删分类/组之前）：
   `DELETE FROM budgets WHERE class_group_id = ?1
    OR class_category_id IN (SELECT id FROM categories WHERE group_id = ?1)`。
2. `purge_category`（同一事务内）：
   `DELETE FROM budgets WHERE class_category_id = ?1`。
3. 只影响「彻底删除」；`soft_delete_group/category` 与 `restore_*` 保持不动，
   软删期间预算完整保留、可恢复。
4. 删除范围是**该分类在所有月份的预算**，包含回收站中的 `deleted=1` 预算；
   这是不可恢复的数据取舍。明细（历史账目）仍按现有逻辑解绑保留。
5. 与账本 purge 的既有语义一致：预算属于配置，随其宿主分类永久删除。

## 影响与已知限制

- 分类彻底删除后，预算页不再出现指向不存在分类的行；不会产生错误合计。
- 建议（非本 ADR 强制）回收站删除确认框展示「该分类下有 N 条预算将一并删除」。
- **未纳入本次**：
  - `budget_items.scope_json` 内的分类 id 无外键、当前不清理。不能裸删 id：
    空维度语义是「不限」，删掉最后一个 id 会让预算范围从「指定分类」变成
    「全部分类」；需单独设计「匹配不到任何东西」的语义后再处理。
  - `auto_maps`（`map_kind='category'`）指向被删分类的悬空映射，无 FK，
    自动记账可能映射到不存在分类；另立卡处理。
  - 分类删除后未触发账户重算：历史借贷行若依赖分类名回退，余额缓存可能
    在下一次 recalc 才跳变（既有行为，非本次引入）；另立卡处理。

## 测试

必须在显式 `PRAGMA foreign_keys=ON` 的连接上覆盖：
- 一级分类 purge：kind=1（绑组）+ kind=2（绑子分类）预算被删，
  kind=0 预算与兄弟分类预算保留，所有月份同分类预算被删；
- 二级分类 purge：kind=2 预算被删，kind=0/组预算保留；
- 预算级联在 FK-on 下验证（含 `foreign_key_check` 为空）；明细解绑由既有
  purge 用例单独验证。

## 备选与否决

- 置 NULL：否决（见背景，孤立预算统计错误且不可维护）。
- 禁止 purge、要求先删预算：保留为保守过渡选项，但预算页无按分类批量删除，
  历史月份会让分类永远删不掉；不作为最终行为。
- 数据库 `ON DELETE SET NULL/CASCADE`：需重建表；SET NULL 仍有孤立预算问题，
  CASCADE 失去应用层计数/确认能力。
