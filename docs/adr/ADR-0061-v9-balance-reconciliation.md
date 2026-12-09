# ADR-0061：schema v9 —— 余额口径统一与 `paid NULL` 语义修正

- 状态：已批准（2026-12-09 用户确认修复存量数据类问题；方案经多代理互审）
- 相关：ADR-0026（期初基线）、ADR-0033（paid 语义）、ADR-0039（D2/D3 权威口径）、
  `docs/core-port-v2/04-schema-contract.md` S2
- 实施：`crates/rstar-storage/src/migrate.rs`（v9）、`repo/account.rs`、`repo/detail.rs`

## 背景

v2 回填（`migrate.rs`）用 `deleted=0 AND not_include=0` 反推期初；运行时
`recalc_sql`（`repo/account.rs`）用 `deleted=0 AND NOT(is_pre=1 AND paid=0)`，
**包含** `not_include`。两者口径不一致，v1→v2 升级库在下一次重算时余额会跳变。

另外 `NOT(is_pre=1 AND paid=0)` 在 SQLite 三值逻辑下会排除 `paid IS NULL` 的
预记行，与 ADR-0033/ADR-0046「`paid=NULL` 按已付解释」相反；导入器不写 `paid`，
旧库导入的历史预记因此被余额与月报漏算。

权威口径是 ADR-0039 D2/D3 + S2：`balance = opening + Σ(当前口径净额)`，
净额只排软删与**显式未结算**（`paid=0`）预记，`not_include` 仍入账。
ADR-0039 同时明确「旧 v1→v2 公式不改」。

## 决策

1. **不改 v2 迁移 SQL**（遵守 ADR-0039）。
2. 新增 **v9** 迁移：对**所有账户（含软删）**执行
   `opening_balance_cents = balance_cents − Σ(当前口径净额)`。
   净额表达式逐字复制 `recalc_sql`（含同账户转账取 0、支出/收入只认
   `account_id`、借贷 `loan_role` 优先与 `target_amount_cents`、系统行只认
   `account_id`），谓词只排软删与 `paid=0`，**不带** `not_include`。
   迁移后满足 `opening + net = balance`，下一次 recalc 为恒等操作。
3. **修正三值逻辑**：`repo/account.rs` 的 recalc 与 `repo/detail.rs` 的
   `month_summary` 统一为 `NOT(is_pre=1 AND COALESCE(paid,1)=0)`。
   `list_pending_pre` 保持 `paid=0`（它只列显式未付，语义正确）。
4. `SCHEMA_VERSION` 8→9。旧 APK 将拒绝读取新库；回滚必须使用迁移前快照。

## 取舍与已知限制

- **余额不变，期初可能被重写**：v9 把当前余额固化进期初，因此
  （a）已发生的余额跳变**不会**被自动回滚；
  （b）`paid=NULL` 的历史预记被计入净额后，其金额会被期初等额抵消，
  老账户的余额数值不会因此增加；新写入的预记才直接体现在余额变化上。
- **月报/首页会变化**：修 3VL 后，`paid=NULL` 的历史预记计入月报与首页，
  与日分组行（本就按 NULL=已付）一致；历史报表数字可能一次性升高。
- 无法在存量 v8 库中区分「v2 回填的 legacy 账户」与「v3 后新建的自洽账户」，
  因此不能按账户恢复升级瞬间余额；如用户需要恢复，走「对账」输入实际余额。
- 账户期初当前不对 UI 暴露（Dart DTO 无该字段），备份/恢复会携带该列。

## 影响（测试与迁移）

- 更新字面断言：`SCHEMA_VERSION`、迁移链尾、未来版本拒绝（`user_version` 用
  `SCHEMA_VERSION+1`）、含 `not_include` 用例的期初期望。
- 新增回归：
  1. v1 库含存活 `not_include` 与 `paid=NULL` 预记 → 升到 v9 后余额不变、
     recalc 幂等、`foreign_key_check` 为空；
  2. v8 库人为制造「已跳变余额」→ v9 后余额保持、recalc 幂等；
  3. 新写入 `paid=NULL` 预记计入余额与月报，`paid=0` 排除。
- 迁移在 `open()` 时自动执行；生产切换前需在旧库副本演练并输出逐账户
  期初/余额前后摘要（ADR-0039:108）。

## 备选与否决

- 改 `recalc` 去对齐 v2：否决。违反 ADR-0039 D3/S2，破坏对账差额
  （`from_src=7`、`not_include=true`）与既有测试。
- 按「升级瞬间余额」自动恢复：否决。无法识别 legacy 账户，会改坏新账户口径。
- v9 回填 `paid=0`：否决。与 ADR-0033/0046「NULL=已付」契约冲突。
