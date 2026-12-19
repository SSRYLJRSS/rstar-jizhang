# ADR-0087：数据库损坏候选与恢复阻塞人工救援契约

- 状态：**提议（草案，待 owner 明确书面批准 M-GATE 后解锁 Batch 2/3 实现）**
- 日期：2026-12-19（基线 `origin/main` @ `18d3bca9790ad0553535ffa4ac34bf7e9ec45334`）
- 决策编号：A17（来源 Finding：`DB-01`、`BE-04`、`DB-06`）
- 关联：[ADR-0030](ADR-0030-validated-backup-restore.md)（可校验、可回滚的备份恢复）、[ADR-0042](ADR-0042-bundle-restore-generations.md)（`.rstar` 整组恢复与照片代）、[ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md)（迁移安全备份）、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则恢复与 `.rollback-incomplete`）、[ADR-0086](ADR-0086-schema-v13-refund-parent-id.md)（`rstar-v13-safety-*` 前缀）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（`RESCUE_ERR:` 错误码注册表）
- 承接说明：原 [ADR-0041](ADR-0041-import-preflight-candidate-publish.md)（`.lch` 导入预检/发布）被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代后，通用备份恢复与原子换库的安全保障由 `crates/rstar-storage/src/backup.rs`、`restore_bundle.rs` 与本 ADR 共同承接。
- 范围：`recover_pending_db_swap` 损坏候选禁删止血、`open_db` 稳定 `RESCUE_ERR:` 包装、4 个救援 Bridge API 与 DTO、真实候选文件/目录扫描优先级、不透明 `candidate_id` 防穿越、`confirm_token` 绑定、提交失败回滚与清理门禁。

## 背景

1. 基线 `backup.rs::recover_pending_db_swap` 在遇到 `db_ready == true && !usable(ledger.db)`（换库落位后候选库损坏）时，存在销毁唯一回滚库的严重数据丢失风险（`DB-01`）。
2. `open_db`（`crates/rstar-bridge/src/api.rs:895-965`）对规则恢复不完整与 `subscription::rescue_blocked()` 返回未统一前缀的 `"rollback_incomplete: ..."`，前端若依赖模糊子串容易误路由或吞错放行 `AppShell`。
3. 仓库中崩溃回滚库真实文件名为隐藏文件 **`.ledger.db.rollback-*`**（带前导点，见 `backup.rs:1078-1089`、`restore_bundle.rs:965`）；而 **`.restore-rollback-*`**（`restore_bundle.rs:34, 2210`）是 `rules_root` 规则目录的回滚前缀，绝非 SQLite 数据库候选。先前草稿若混淆两者会导致扫描不到真实回滚库或误扫规则目录。

## 决策

### 1. 止血红线与 `open_db` 稳定错误包装

1. **绝不销毁现场（WP-01 前置止血）**：`recover_pending_db_swap` 遇到 `db_ready == true && !usable(ledger.db)` 时：
   - **禁止删除** `.ledger.db.rollback-*`；
   - **禁止覆盖/删除** 损坏的 `ledger.db`；
   - **禁止清理** `.ledger.db.restore-journal`；
   - **禁止自动** `rename(rb, db_path)`（防止静默丢失已落库数据，交由用户确认）。
   直接返回 `RESCUE_ERR:corrupt_candidate:`。
2. **换库空窗恢复（`BE-04`）**：仅当 `!db_ready && usable(rollback)` 时原子换回、清 journal，并由 `open_db` 先收敛再 `peek_version` 分派版本。
3. **`open_db` 统一前缀包装（`api.rs:905, 928, 953`）**：
   - 损坏候选：`RESCUE_ERR:corrupt_candidate:`
   - 回滚不完整标记（`.rollback-incomplete`，`restore_bundle.rs:32`）：`RESCUE_ERR:rollback_incomplete:`
   - 规则救援阻塞（`subscription::rescue_blocked()`，`subscription.rs:1315`）：`RESCUE_ERR:rules_rescue_blocked:`
4. **启动路由硬阻断**：`main.dart:_checkMigrationGate` 捕获任一 `RESCUE_ERR:*` 必须阻断进入 `AppShell`，路由至根级人工救援页 `DbRescuePage`（WP-09）。

### 2. 真实候选文件与目录扫描优先级

`inspect_db_rescue` 按以下顺序收集候选，并排除活跃 journal 指向的进行中文件：

1. **优先读取 `.ledger.db.restore-journal`**（`backup.rs:676, 687, 743-745`）：解析 `rollback=` 与 `work=` 字段（相对 `db_dir` 解析）定位真实回滚与工作副本文件；
2. **回退扫描三处真实目录**（仅普通文件 SQLite 候选，跳过符号链接）：
   - `db_dir`：
     - 隐藏文件 **`.ledger.db.rollback-*`**（带前导点，`backup.rs:1078-1089`、`restore_bundle.rs:965`）；
     - `rstar-before-v12-*`（`V12_SAFETY_PREFIX`，`backup.rs:27`、`api.rs:755`）；
     - `rstar-v13-safety-*`（`V13_SAFETY_PREFIX`，ADR-0086）；
   - `db_dir/rstar-restore-safety/`：`rstar-before-restore-*`（`SAFETY_PREFIX`，`backup.rs:25`、`api.rs:11370, 13972`）；
   - 备份根目录：`rstar-before-restore-*`。
3. **显式负例排除**：**`.restore-rollback-*`**（`restore_bundle.rs:34, 2210`）属于 `rules_root` 规则目录前缀，**绝不当作数据库候选**；规则恢复阻塞由 `reason = "rules_rescue_blocked"` / `"rollback_incomplete"` 明确提示并导向规则救援指引。

### 3. Bridge API 与 DTO 契约

在 WP-07 新增 4 个函数（详见 ADR-0089 汇总）：

```rust
pub fn inspect_db_rescue(dir: String) -> Result<DbRescueInfoDto, BridgeError>;
pub fn verify_rescue_candidate(dir: String, candidate_id: String) -> Result<RescueVerifyDto, BridgeError>;
pub fn commit_db_rescue(dir: String, candidate_id: String, confirm_token: String) -> Result<AppInfo, BridgeError>;
pub fn discard_db_rescue_artifacts(dir: String, confirm_token: String) -> Result<(), BridgeError>;
```

关键约束：

1. **脱敏返回**：`DbRescueInfoDto` 含 `reason`（`corrupt_candidate` / `rollback_incomplete` / `rules_rescue_blocked`）与脱敏候选列表（来源类型、修改时间、字节大小、**绝不向 UI 返回绝对路径**）。
2. **不透明 `candidate_id` 防穿越**：由服务端内存会话注册表生成不透明 ID，解析时只查注册表白名单，拒绝路径分隔符、`..` 或符号链接，杜绝任意文件读取/覆盖。
3. **`confirm_token` 绑定字段**：`verify_rescue_candidate` 只读打开候选执行 `PRAGMA quick_check`、版本校验及账本/明细计数摘要，签发绑定 `(candidate_id, sha256, size, mtime, target_v13_shape)` 的一次性 `confirm_token`。
4. **提交原子性与失败自动回滚**：`commit_db_rescue` 在 `recovery_gate` 写门内复验 `confirm_token` → 将损坏 `ledger.db`（及 `-wal`/`-shm`）移至 `quarantine/corrupt-<ts>.db` → 复制候选到临时文件（若为 v11/v12 候选则先沙箱升至 v13）→ 换入 `ledger.db` 并校验可打开；**若复制、迁移或打开任一步失败，立即将 quarantine 文件移回 `ledger.db` 原位并返回错误，保证失败零破坏**。
5. **清理门禁**：`discard_db_rescue_artifacts` 仅在以下两种情形之一允许执行——① 用户成功恢复进入账本并显式确认清理；② 用户经独立二次确认显式放弃救援。否则永不自动删除，重启后仍可再次救援。

## 影响（迁移、兼容、测试）

- **数据安全**：消灭 `DB-01` 自动销毁回滚库的风险，同时保留 `BE-04` 换库空窗自动收敛。
- **不新增 schema**：仅操作文件系统 sidecar、安全副本与隔离目录。
- **隐私与日志**：候选列表、UI 与错误消息不得包含用户真实绝对路径、账单备注或金额明细（仅允许脱敏计数摘要）。
- **验收测试（全合成数据）**：
  - 损坏候选 + 完好隐藏文件 `.ledger.db.rollback-<pid>-<nanos>-<seq>` + `.ledger.db.restore-journal` 返回 `RESCUE_ERR:corrupt_candidate:` 且三者完好保留；
  - 负例 `rules_root/.restore-rollback-*` 绝不出现在 DB 候选列表中；
  - `.rollback-incomplete` 与 `rescue_blocked()` 返回稳定 `RESCUE_ERR:` 前缀并阻断 `AppShell`；
  - 伪造/穿越 `candidate_id`、篡改候选导致 token 失效、`commit_db_rescue` 中途 I/O 失败自动还原损坏原现场、`discard` 未确认拒绝清理。

## 备选与否决理由

- **发现损坏候选即自动换回 `rollback`**：可能在「用户已部分确认或外部环境异常」场景下静默回退数据，违反账务最小惊讶原则；改为阻断 + 人工确认救援。
- **把绝对路径直接传给前端做 `candidate_id`**：既泄露本机目录结构又引入路径穿越风险；改为服务端注册表不透明 ID。
- **将 `.restore-rollback-*` 一并扫入 DB 候选**：基线已证实其为规则目录前缀（`restore_bundle.rs:34, 2210`），会造成错误候选与破坏规则回滚目录。

## 风险与基线核对说明

- **基线核对已证实**：`backup.rs:25,27,676,687,743-745,1078-1089`、`restore_bundle.rs:32,34,965,2210`、`api.rs:755,895-965,11370,13972`、`subscription.rs:1315` 均已在基线 `18d3bca` 核实。
- **未定细化项**：`DbRescueInfoDto` 与 `RescueVerifyDto` 的具体辅助字段名（如显示标签、候选排序键）与 `quarantine/` 子目录命名由 WP-07 实现时按 FRB 约定定稿并在提交说明中列明，不得违背本 ADR 的脱敏与防穿越约束。
- **审批门（M-GATE）**：本 ADR 获 owner 明确书面批准后方可解锁 WP-07/WP-09 救援 API 与页面实现（WP-01 纯止血不改 FRB 签名）。
