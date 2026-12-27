# ADR-0026：账户期初余额持久基线

- 状态：接受（2026-11-30）
- 相关：RP-01 / A1

## 背景

v1 的 `accounts.balance_cents` 承担两个互相冲突的职责：既在新建账户时保存初始余额，
又是 `AccountRepo::recalc_balance` 的输出缓存。重算 SQL 从 0 累加明细并覆盖该列，
导致初始余额在第一次重算后永久丢失（新建 1000 元账户记一笔 10 元支出后余额变成 -10 元）。

## 决策

1. 新增 `accounts.opening_balance_cents INTEGER NOT NULL DEFAULT 0` 作为**期初基线**，
   不参与明细重算覆盖。统一公式：

   ```text
   balance_cents = opening_balance_cents + Σ(明细净额)
   ```

   明细净额口径保持不变：支出 −、收入 +、系统 +、转账双向、借贷按二级分类名、
   `not_include` 不参与。
2. 新建账户：`opening_balance_cents = initial_balance_cents`，`balance_cents` 同值。
3. 编辑账户（名称/类型/额度/是否计净资产）不改期初。
4. 迁移 v1→v2 对每个账户反推 `opening = balance_cents - 明细净额`，保证升级瞬间
   余额与用户看到的一致；迁移可重入（`user_version` 门控）。
5. 旧 ObjectBox 导入器原本就不导入账户余额，导入账户期初为 0，导入后重算口径不变。

## 已知限制（发布说明必须告知）

- 已经被旧 Bug 吞掉的“原始初始余额”无法自动推断：`balance_cents` 在旧库里可能
  早已等于明细净额，反推得到 `opening = 0`。迁移只能保留升级时余额，**不伪造
  数据恢复**。用户若记得原始期初，需要在账户编辑中重新录入（后续工作包）。
- CSV 不是完整备份：本 ADR 不为 CSV 增加期初字段；空库 CSV 往返不承诺保留期初。

## 影响

- 新增、编辑、软删、恢复、彻底删除明细后余额满足同一可重复公式；重复重算幂等。
- schema 版本升到 2；旧库首次启动自动迁移，需在旧库副本上演练。
- 备份兼容性由 `backup.rs` 的 `version <= SCHEMA_VERSION` 校验覆盖。
