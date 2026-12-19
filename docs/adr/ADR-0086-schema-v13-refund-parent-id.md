# ADR-0086：schema v13 物理拆列 `details.refund_parent_id`（消除与 `cycle_id` 的语义复用）

- 状态：**已批准 / 生效（owner 2026-12-19 书面批准，M-GATE 通过；待 Batch 1 / WP-05 实现）**
- 日期：2026-12-19（基线 `origin/main` @ `18d3bca9790ad0553535ffa4ac34bf7e9ec45334`）
- 决策编号：A01（来源 Finding：`DB-03`、`CT-04`）
- 关联：[ADR-0032](ADR-0032-cycle-host-calendar.md)（周期账单宿主展开）、[ADR-0045](ADR-0045-f1-f2-extension-fields.md)（v5 扩展字段，曾沿用 `cycle_id + from_src=5` 关联退款）、[ADR-0047](ADR-0047-v6-additive-fields.md)（v6 D6 退款差额）、[ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md)（v12 清理式迁移与跨 crate 迁移事务契约）、[ADR-0087](ADR-0087-db-rescue-contract.md)（损坏候选与恢复阻塞救援）、[ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)（WP-05 与 WP-06 同分支联合合并）
- 范围：schema v12 → v13 迁移、`details.refund_parent_id` 列与索引、孤儿行处理、`MigrationExpectation` 扩展、全仓版本门更新、`open_db` 写门防自锁与二次复验、全仓退款读写切换。不改 CSV/XLSX 导入导出格式（见 ADR-0088），不改 bridge 通用错误码注册表（见 ADR-0089）。

## 背景

1. 历史实现（ADR-0045 D1、ADR-0047 D6）让退款子单与退款差额行复用 `details.cycle_id` 存放父明细 ID，仅靠 `from_src = 5` 区分周期账单与退款。当周期账单 ID 与某笔父明细 ID 数值相同时，清理/查询周期会误伤退款子单与差额行（`DB-03`、`CT-04`）。
2. 短期 A 类止血（WP-02）通过在 `CycleRepo::purge`、`DetailRepo::list_by_cycle`、`delete_cycle_v2_on` 补 `from_src = 3` 过滤阻断误伤，但双语义字段长期仍存在新调用点漏过滤的风险。
3. **源码常量勘误（显式声明）**：以 `crates/rstar-core/src/lib.rs` 为唯一权威：`rstar_core::source::CYCLE = 3`（周期生成行，第 41 行）；`rstar_core::source::REFUND = 5`（退款子单 `detail_type = 4` 与退款差额行 `detail_type <> 4` 共用 `from_src = 5`，第 45 行）。先前决策摘要中出现的任何括号笔误均以本源码常量为准。
4. 仓库现有 v7 自引用字段（`split_parent_id`、`merged_into_id`）均不加自引用 FK，因为存量或异常数据可能含悬空父引用；若给 `refund_parent_id` 加自引用 FK，`backup.rs::validate_open_connection` 的 `PRAGMA foreign_key_check` 会直接阻断用户打开数据库。

## 决策

### 1. v13 DDL 与无自引用 FK 约束

新建 `crates/rstar-storage/src/migrate_v13.rs`，将 `SCHEMA_VERSION` 升至 `13`。`migrate_v13_in_tx(conn)` 为幂等事务内核心（不自开 BEGIN/COMMIT、不碰 `PRAGMA foreign_keys`）：

1. **新增列（无自引用 FK）**：幂等检查 `pragma_table_info('details')` 是否已含 `refund_parent_id`；若缺失则执行：

   ```sql
   ALTER TABLE details ADD COLUMN refund_parent_id INTEGER;
   ```

   不添加 `REFERENCES details(id)` 自引用外键，遵守 `split_parent_id`/`merged_into_id` 既有约定，兼容历史孤儿行。
2. **孤儿行与异常行处理（零删除原则）**：迁移前预检并以脱敏统计记日志（不输出备注/金额/路径）：
   - (a) `from_src = 5 AND cycle_id IS NULL`（缺父引用的异常退款行）；
   - (b) `from_src = 5 AND cycle_id IS NOT NULL AND cycle_id NOT IN (SELECT id FROM details)`（指向不存在父行的孤儿引用）。
   **绝不删除任何历史行**，仅按实迁移并保留计数供预览摘要与诊断核查。
3. **数据迁移（幂等）**：将所有 `from_src = 5`（含退款子单 `detail_type = 4` 与退款差额行 `detail_type <> 4`）的父明细 ID 迁至 `refund_parent_id` 并清空 `cycle_id`：

   ```sql
   UPDATE details
      SET refund_parent_id = cycle_id,
          cycle_id = NULL
    WHERE from_src = 5
      AND cycle_id IS NOT NULL
      AND refund_parent_id IS NULL;
   ```

4. **索引替换与版本推进**：

   ```sql
   DROP INDEX IF EXISTS idx_details_refund_children;
   CREATE INDEX IF NOT EXISTS idx_details_refund_parent
       ON details(refund_parent_id)
    WHERE refund_parent_id IS NOT NULL;

   PRAGMA user_version = 13;
   ```

5. **全仓退款读写切换**：实施时将 `repo/detail.rs`、`api.rs`（退款保存/删除/查询/统计/回收站等）与迁移/恢复辅助全部切换至 `refund_parent_id`，并复核全仓 `cycle_id` 引用无退款路径残留。

### 2. `MigrationExpectation` v12 → v13 扩展与分派规则

扩展 `crates/rstar-storage/src/migrate_v12.rs`（第 20–45 行）与 `crates/rstar-storage/src/migrate.rs` 的 `MigrationExpectation`，兼容 v1..v11 经 v12 升 v13 与 v12 纯结构升 v13 两类路径：

1. **字段语义**：
   - `original_schema_version`：允许 `0..=12`（v12 备份/库即 `12`）；
   - `migrated_shape_version`：允许 `11 | 12`（`11` = v1..v11 经 v11 形状做清理预览→v12→v13；`12` = v12 形状零数据删除结构升级预览→v13）；
   - 目标 `SCHEMA_VERSION = 13`。
2. **v12 备份预览摘要与 `confirm_token`**：新增 `migrate_v12_to_v13_with_expected`；对 `original_schema_version == 12` 的恢复候选，`inspect_legacy_snapshot`（`backup.rs:279`）识别 `version < 13`，产出零删除预览（`deleted_ids` 为空，附带将迁移的 `refund_rows_count` 与 `orphan_count`）并签发绑定摘要与目标版本的 `confirm_token`。
3. **显式版本分派**：
   - `migrate()` 与 `migrate_candidate_with_expected()`：`from <= 11` 走 `migrate_schema_in_tx(from, 11)` → `migrate_v12_in_tx` → `migrate_v13_in_tx`；`from == 12` 直接走 `migrate_v12_to_v13_with_expected`（`migrate_v13_in_tx`）；`from > 13` 返回 `MIGRATION_ERR:future_version:`；
   - `migrate_with_expected()`：按 `expected.migrated_shape_version` 分派（`11` 走 v12 + v13；`12` 走 v13）；
   - `migrate_up_to()`（`migrate.rs:519-535`）：支持范围从 `0..=11` 扩为 `0..=12`（支撑 v11 与 v12 两类沙箱预览）；
   - `migrate_v12_in_tx`（`migrate_v12.rs:182-205`）：**保持入口断言 `version == 11` 不变**（仅负责 v11 → v12 核心，v12 → v13 由 `migrate_v13_in_tx` 承接）。

### 3. 全仓版本门更新清单（基线实测核对）

升级 `SCHEMA_VERSION = 13` 时必须同步更新以下全部版本门，确保 `1..=12` 识别为待升级、`== 13` 正常打开、`> 13` 返回 `MIGRATION_ERR:future_version:`：

| 文件（基线行号） | 现行判定 | v13 目标判定 |
|---|---|---|
| `crates/rstar-storage/src/lib.rs:186-196` | `12` 开、`1..=11` pending、`>12` future | `13` 开、`1..=12` pending、`>13` future |
| `crates/rstar-storage/src/migrate.rs:15,406-411,423,464,488,521` | `SCHEMA_VERSION=12`、仅到 11/12 | `SCHEMA_VERSION=13`，按 §2.3 分派，`migrate_up_to` 扩至 `0..=12` |
| `crates/rstar-storage/src/migrate_v12.rs:24,43,182-186,197-202,402` | `migrated_shape_version==11` | `original_schema_version<=12`、`migrated_shape_version∈{11,12}`（保留 `migrate_v12_in_tx` 仅收 `version==11`） |
| `crates/rstar-storage/src/backup.rs:326,348,566,722,930,1177` | `<12` / `>12` / `1..=11` / `!=12` | `<13` / `>13` / `1..=12` / `!=13`（`verify_candidate_copy` 验收 `==13`） |
| `crates/rstar-storage/src/restore_bundle.rs:321,336,359,633,735,764` | `<12` / `==12` / `!=12` | `<13` / `==13` / `!=13`（目标/源版本门对齐 `SCHEMA_VERSION=13`） |
| `crates/rstar-bridge/src/api.rs:808,831,1010,1046-1052,10602,10744,10838,13811` | `1..=11` / `12` / `>12` | `1..=12` / `13` / `>13` |
| `crates/rstar-bridge/src/auto.rs:1425,2243` | `(1..=11).contains(&version)` | `(1..=12).contains(&version)` |

同步更新既有测试断言（`s59_v12.rs`、`backup.rs`、`migrate.rs`、`api.rs` 测试、`wp01_repos.rs`、`s2_balance_contract.rs`）。

### 4. `open_db` 释放读门 → 进写门锁序与门内二次复验

为杜绝 `recovery_gate` 读写门自锁及并发升级竞态，v12 静默升级与零变化升级统一遵循严格锁序：

1. **最小读门探测**：入口仅持最小作用域 `recovery_gate::try_read()` 调用 `peek_version(&path)`，随即**显式 drop 读门**（绝不在持有读门时调用 `recovery_gate::enter`）；
2. **获取写门**：命中待升版本（如 `v12` 静默升级）时调用 `recovery_gate::enter("schema_v13")`；
3. **写门内二次复验**：拿到写门后必须重新执行：
   - `peek_version(&path)`（若并发线程已完成升级至 v13，跳过迁移直接打开）；
   - 检查是否存在 pending db-swap journal 或 `.rollback-incomplete` sidecar（若存在，中止迁移转入恢复/救援分支，见 ADR-0087）；
4. **安全副本与单事务升级**：确认仍为待迁版本后，事务外以 `VACUUM INTO` 生成 `rstar-v13-safety-<ts>.db`（常量 `V13_SAFETY_PREFIX`；同时加入 `backup.rs::list_snapshots` 排除列表），在单事务内执行 `migrate_v13_in_tx` 并校验 `integrity_check` / `foreign_key_check` 后提交；
5. **失败回滚与释放写门**：任一步失败则事务回滚、清理本次未提交临时文件、保留原库不动并返回错误，随后释放写门。

### 5. 全版本升级 / 备份恢复矩阵

| 源库 / 备份版本 | 打开路径 (`open_db`) | 备份恢复路径（`.db` / `.rstar` / 云恢复） | 预期终态 |
|---|---|---|---|
| `v0`（新装/空库） | 先崩溃收敛再 `open_new` → 一步建 v13 | — | v13 |
| `v1–v10` | `pending_app_info` 仅读 v1 稳定列（BE-01 修复）→ 预览与原 `confirm_token` → `v1..v10 → v12 → v13` | 沙箱副本 `inspect_legacy_snapshot` → 确认 → `migrate_candidate_with_expected` 直达 v13 并换库 | v13（留安全副本） |
| `v11` | 零待删项释放读门→写门静默 `v11 → v12 → v13`；有待删项走预览确认 | 沙箱预览验 token → `v11 → v12 → v13` | v13（留安全副本） |
| `v12` | 释放读门 → `enter("schema_v13")` 留 `rstar-v13-safety-*` → 单事务静默升 v13 | `inspect_legacy_snapshot` 识别 `<13` → 零删除预览 + `confirm_token` → 沙箱迁 v13 → `verify_candidate_copy(==13)` → 换库 | v13 |
| `v13` | 直接打开 | 直接校验换库 | v13 |
| `> v13` | 返回 `MIGRATION_ERR:future_version:` | 返回 `MIGRATION_ERR:future_version:` | 零写入、原库不动 |

## 影响（迁移、兼容、测试）

- **不可逆边界**：旧版（≤v12）App 无法打开 v13 库或 v13 备份；回滚依赖 `rstar-v13-safety-*` / `rstar-before-v12-*` 安全副本或用户备份（普通备份列表排除安全副本前缀，但救援流程 ADR-0087 会扫描）。
- **联合实施纪律**：因旧 `xxjz_import/commit.rs` 仍写入 `cycle_id` 作为退款引用，WP-05（v13）与 WP-06（删除旧导入器 + 标准导入，ADR-0088）必须在**同一集成特性分支**内按两提交或单提交联合实施；Commit 1（WP-05）仅为中间提交，不得单独 push、验收或合入 `main`。
- **与 ADR-0081 的关系**：`ADR-0081` 的 v12 迁移核心与 `migrate_v12_in_tx` 断言保持有效；仅 `SCHEMA_VERSION` 与外层版本门/分派按本 ADR 升至 v13。
- **验收测试（全合成数据）**：覆盖 v10/v11/v12（含周期 `#1` + 明细 `#1` 退款子单与差额行 + 孤儿 `cycle_id=99999` + `cycle_id=NULL` 脏退款行）升 v13、二次打开幂等、`PRAGMA foreign_key_check` 0 错、v11/v12 `.rstar`/`.db`/云配对恢复、`open_db` drop→enter 并发注入竞态测试。

## 备选与否决理由

- **继续复用 `cycle_id` 仅靠 `from_src = 3/5` 过滤**：仍把两个正交语义耦合在同一列，未来新增查询或批量清理容易再次误伤；仅作 WP-02 短期止血，否决作为长期方案。
- **给 `refund_parent_id` 添加自引用 FK**：会因历史孤儿行导致 `PRAGMA foreign_key_check` 阻断打开数据库，且与 v7 `split_parent_id`/`merged_into_id` 约定冲突；否决。
- **迁移时自动删除孤儿退款行**：违反不擅自删除用户历史账务数据的原则；改为仅日志统计并原样保留。
- **WP-05 与 WP-06 分两分支先后合入 `main`**：会在过渡期让旧 `xxjz_import` 写入错误的 `cycle_id` 列且多做一次无意义的 `.so` 刷新；改为同分支联合合并。

## 风险与基线核对说明

- **基线核对已证实**：`rstar_core::source::{CYCLE=3, REFUND=5}`、`migrate_v12.rs:20-45,182-205`、`migrate.rs:15,406-426,454-535`、`lib.rs:186-196`、`backup.rs:279,326,348,566,722,930,1177`、`restore_bundle.rs:321,336,359,633,735,764`、`api.rs:808,831,1010,1046-1052,10602,10744,10838,13811`、`auto.rs:1425,2243` 均已在基线 `18d3bca` 核实。
- **待实现期确认项**：`api.rs` 中全部 `cycle_id` 与退款相关 SQL 需在 WP-05 实施时全量 grep 逐行切换；`backup.rs` 新增 `V13_SAFETY_PREFIX = "rstar-v13-safety-"` 常量后须与 ADR-0087 扫描清单一致。
- **审批门（M-GATE）**：已通过（owner 2026-12-19 明确批准），已解锁 Batch 1 / WP-05 实现。
