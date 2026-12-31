# ADR-0109：待报销支出彻底挂账（Q2 方案 B）与「去记一笔」归属修复

- 状态：已接受（owner 拍板 Q2 = 方案 B：待报销也先不扣余额，确认报销时才扣款入账）
- 关联：[ADR-0039](ADR-0039-s0-field-and-legacy-contract.md)（D3 余额条款经本文修订）、[ADR-0026](ADR-0026-opening-balance-baseline.md)、[ADR-0028](ADR-0028-unified-detail-save.md)、[ADR-0061](ADR-0061-v9-balance-reconciliation.md)、[ADR-0034](ADR-0034-budget-total-and-chart-drilldown.md)、[ADR-0035](ADR-0035-pagination-and-member-shares.md)

## 背景

旧口径把待报销支出（`detail_type=0 AND bx_state=1`）像普通支出一样扣进付款账户余额，
但普通收支统计/报表/预算/信用卡年费又已排除 `bx_state != 0`。同时首页最近流水
（`list_recent_on`）与月明细/日历（`day_groups_range_on`）未过滤待报销行，导致：

1. 刚记一笔待报销支出，余额立即减少、账本/首页/日历出现，但报销页又显示尚未报销；
2. 报销页空态「去记一笔」走的是通用 `/create` 入口，新建的是普通支出，记完不在待报销页签；
3. 确认报销（`1→2`）反而只改状态不重算余额，余额与统一公式 `recalc_sql` 脱节。

owner 已拍板 Q2 = 方案 B：**待报销也先不扣余额，确认报销时才扣款入账**；同时修
「去记一笔」的入口归属。

## 决策

### 1. 待报销支出挂账：统一走 `recalc_sql()` 重算，不做增量加减

- `crates/rstar-storage/src/repo/account.rs` 的 `recalc_sql()` 与 `replay_balances()`
  只排除 `detail_type = 0 AND bx_state = 1` 且无有效退款子单的待报销支出；已报销
  （`bx_state = 2`）仍扣减付款账户余额；历史脏收入（`detail_type = 1` 带 `bx_state = 1`）
  不误排，照常入账。
- **带有效退款子单的待报销支出按已扣处理**：仅当待报销行不存在 `deleted = 0`
  的退款子单（`detail_type = 4 AND from_src = 5 AND 关联本行`）时才挂账不扣。
  这种组合只会来自 v1.91 存量或历史数据导入（新建/编辑退款、回收站恢复退款子单、
  置待报销三个入口均互斥拦截），若把父单排除、却保留退款子单独立入账 `+退款额`，
  余额会凭空多出退款额。按已扣处理后父单与退款子单相加得到旧口径净额
  （opening 1000、待报销 200 含退款 50 → 850），与 v1.91 余额一致；对账不改写
  业务字段，同一公式也覆盖导入路径。v12→v13 迁移中途退款行仍用 `cycle_id`
  关联父单，`recalc_balance` 按 `details` 实际列名选列，迁移期间同样生效。
- 账户余额 = `opening_balance_cents` + 明细净额；`not_include`/`is_reimburse`/`bx_state=2`
  的既有口径不变。绝不通过改写 `opening_balance_cents` 去迁就缓存余额。
- 普通统计/报表/预算/信用卡年费继续使用既有 `bx_state = 0` 谓词，不新增口径。
- 搜索页保持可见可筛（`bx=1/2`）；导出/导入原样往返；`SCHEMA_VERSION = 13` 不变，不写迁移。

### 2. 状态流转与余额/统计/预算

| 流转 | 余额（付款账户） | 普通统计/预算 | 账本可见（首页/月明细/日历） |
|---|---|---|---|
| 新建 `bx_state=1` | 0（不扣） | 0 | 不显示，仅待报销页签/搜索 |
| `0→1` 普通→待报销（仅无退款） | `+amount`（撤销扣款） | `-amount` | 离账本 |
| `1→2` 确认报销 | `-amount`（扣款入账） | 0 | 进账本，带「已报销」标 |
| `2→1` 退回待报销（仅无退款） | `+amount` | 0 | 离账本 |
| `2→0` 取消报销 | 0（均已扣款） | `+net` | 仍在账本（变普通支出） |
| `1→0` 待报销改普通 | `-amount` | `+amount` | 进账本 |

- `set_bx_state_on()`：拒绝已软删行；目标 `1` 时拒绝已有退款行的支出；更新状态后
  **同事务**调用 `recalc_accounts_checked` 重算涉及账户（含第二端）。
- `save_detail_refund_on()`：待报销支出（`bx_state=1`）禁止新建/编辑退款子单；
  与「已退款支出禁止设为待报销」双向互斥，防止父单不扣、退款子单却独立入账 `+amount`。
- `restore_recycle_detail_in_tx()`：回收站恢复退款子单前检查父单，父单为待报销支出时
  返回「待报销账单不能退款」，恢复事务整体拒绝（联动差额行不复活）。撤销退款后把
  父单置待报销、再从回收站恢复旧子单的路径因此被拦截；批量恢复走同一助手同口径。
- `day_groups_range_on()` 与 `list_recent_on()` 跳过 `detail_type=0 AND bx_state=1`：
  首页/月明细/日历单源过滤，避免空日分组与账户流水/余额错位；确认报销后自动出现。
- `list_page.dart` / `calendar_page.dart` 消费 `dayGroupsWindow` 自动生效；
  `home_page.dart` 对 `bxState == 2` 补「已报销」标；搜索页不变。

### 3. 余额重算与余额缓存一致性

- 报销状态变更、软删/恢复、编辑金额/账户仍统一走 `recalc_balance`（同一 SQL 公式），
  失败即整事务回滚。
- `replay_balances()` 与 `recalc_sql()` 保持硬对账一致：重放同样跳过无有效退款的
  待报销支出，带有效退款子单的待报销支出两边都按已扣计入。
- 日常读写不依赖缓存余额做算术，`balance_cents` 只是 `recalc_sql()` 的缓存列。

### 4. v1.91 存量数据：幂等对账，不改 schema / 不改期初

公开版 v1.91（tag `675f17a6`）已为 `SCHEMA_VERSION = 13`，但旧 `recalc_sql` 把待报销
扣进了 `balance_cents`（`opening_balance_cents` 仍是原始期初）。新增
`AccountRepo::reconcile_pending_reimburse_balances(conn)`：

- 只挑选当前存在 `deleted=0 AND detail_type=0 AND bx_state=1` 明细的账户（含软删账户）；
- 无待报销账户时 0 写入直接返回；
- 非空时单事务逐账户执行 `recalc_balance`，**绝不改 `opening_balance_cents`**；
- 幂等：反复调用结果恒定。

挂接点：`install_open_connection()`（升级首开）与 `backup.rs` 三处恢复重开点
（`.db` 恢复、`.rstar` 恢复、统一账本包恢复）。v1.91 升级首开/恢复 v1.91 备份后，
存量待报销即时从余额回弹为「未扣」；确认报销（`1→2`）时正好扣回，不会双扣。
其中带有效退款子单的存量待报销行按上条规则重算后仍是旧净额 850：首开/恢复保持
850、期初 1000 不变、二次打开幂等，确认报销（`1→2`）后仍为 850（父单已扣，不双扣）。

**不能**采用 ADR-0061 v9「改 `opening = balance - new_net`」保旧余额：期初 1000、待报销 200
若把 `opening` 改成 800，次日确认报销会再扣 200 变成 600（同一笔双扣）。

### 5. Dart 入口、记账页与文案

- `reimburse_page.dart`：`_goCreate()` 直推
  `CreatePage(initialKind: EntryKind.expense, initialBxState: 1)`（参考 `receivable_page.dart`），
  保留可选 `openCreate` 测试钩子；返回后刷新列表。
- `create_page.dart`：新增可选 `initialBxState`；新建支出时初始化 `_bxState`/`_bxTouched`
  并拍入基线快照（不误弹脏提示）；金额区下方渲染可点的待报销提示胶囊
  （`ValueKey('create.pendingReimburseBanner')`，点按切回非报销并置 `_bxTouched`）；
  「再记一笔」在待报销入口保持初始待报销态，普通入口仍归 0；编辑态从支出切非支出时
  置 `_bxTouched = true`，保存显式回写 `bxState: 0` 清掉库内旧值。
- `l10n.dart`：新增中英成对的待报销胶囊文案与退款/报销互斥错误文案；
  `format.dart` 的 `userError` 映射对应领域错误。

## 影响（迁移、兼容、测试）

- 无 DTO/FRB 公开签名变更，不需重生成 Dart 绑定；须重编双 ABI `librstar_bridge.so`
  并刷新 `scripts/native-artifacts.lock`。
- 有未报销单的 v1.91 老用户升级后，该账户余额会一次性增加待报销金额（随后确认报销时扣回），
  发版说明需注明。
- 回归覆盖（Rust storage + bridge）：全状态流转余额/统计/预算/日历/首页不变量、
  `replay_balances` 硬对账、软删/恢复、退款双向互斥、历史脏收入、v1.91 升级首开与备份恢复；
  Dart widget：去记一笔→待报销标识→保存后出现在待报销、再记一笔保持、编辑切收入清空、
  首页已报销标。

## 备选与否决理由

- **方案 A（待报销继续扣余额，只在展示上处理）**：用户刚记待报销余额就少，与「尚未报销」
  语义冲突，且 `1→2` 不重算余额的根因仍在；owner 已否决。
- **升 schema 版本 + 迁移改写 `balance_cents`**：改动公共边界与 22 个文件的版本门/预检令牌，
  且破坏 v1.91 回滚兼容；现有幂等对账已能覆盖首开/恢复，否决。
- **改写 `opening_balance_cents` 保旧余额**：确认报销时会双扣（见 §4 算例），否决。
- **只在 Dart 首页过滤待报销**：账户流水、日历与余额会互相错位，且空日期头无法消除；
  必须由 Rust 单源过滤，否决。
