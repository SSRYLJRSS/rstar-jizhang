# ADR-0018：schema v2 —— 补齐标签颜色 / 商家地址 / 明细优惠·手续费·地址

- 状态：已实施（字段在 v5/v6 落地，见 ADR-0045/0047；本 ADR 保留为设计记录）
- 背景：WP-22 把标签、商家、优惠等能力暴露到 bridge 后，发现 v1 schema 缺列：
  `tags` 无 `color`、`shops` 无 `address`、`details` 无 `preferential_cents` / `fee_cents` / `address`。
  当时这些入参「只接收不落库」，UI 无法持久化，`has_preferential` 筛选也不生效。
  （现状：上述列已在 schema v5/v6 补齐并真实读写，`has_preferential` 已生效。）

## 决策

1. **schema 版本从 1 升到 2**，用现有迁移机制（`crates/rstar-storage/src/migrate.rs`）新增 `v2` 步骤：
   ```sql
   ALTER TABLE tags    ADD COLUMN color   TEXT NOT NULL DEFAULT '';
   ALTER TABLE shops   ADD COLUMN address TEXT NOT NULL DEFAULT '';
   ALTER TABLE details ADD COLUMN preferential_cents INTEGER NOT NULL DEFAULT 0;
   ALTER TABLE details ADD COLUMN fee_cents          INTEGER NOT NULL DEFAULT 0;
   ALTER TABLE details ADD COLUMN address            TEXT NOT NULL DEFAULT '';
   ```
2. 迁移必须**幂等可重入**：先查 `PRAGMA table_info` 判断列是否存在，再 ALTER；
   失败整体回滚（沿用现有事务写法）。
3. 升级后：
   - `insert_tag/update_tag` 的 `color` 真正落库；
   - `insert_shop/update_shop` 的 `address` 落库；
   - `create_*` / `update_detail` 接收 `preferential_cents` / `fee_cents` / `address` 并落库
     （金额参与「实付 = 金额 − 优惠 + 手续费」的口径，需与旧 egui 版 `save_draft` 对齐后再落）。
   - 搜索的 `has_preferential` 条件生效（`preferential_cents > 0`）。
4. 导入器（ObjectBox → SQLite）在 v2 之后写入新列；对旧库（v1）走迁移。

## 影响

- 需要重跑 WP-01 的 repo 测试 + WP-02 导入对账（`ledger.db` 副本）。
- Flutter 侧无需改动即可受益（bridge 签名早已有这些字段）。
- 风险：`details` 是最大表（约 1791 行真实数据），ALTER 很快；但迁移必须在副本上先演练。

## 备选

- 把 `color`/`address` 放到 `configs` 键值里（`tag_color:<id>`）：避免 schema 变更，但查询与导出都要拼装，
  且与旧 App 数据不兼容。**否决**。
