# ADR-0045：F1/F2 扩展字段、组合账户与账户表单契约

- 状态：**已批准执行（2026-12-02 任务书授权）**，分步实施；本 ADR 只定契约，
  未完成的子项按文末“实施状态”标注。2026-12-19 局部修订草案（A01 退款拆列、A09/B05 单笔↔组合禁转、B09 转账优惠归零，待 owner 书面批准 M-GATE）。
- 相关：F1-01 / F1-02（差额）/ F1-03 / F2-01；ADR-0039（D1/D4/D5）、
  ADR-0033（选项补丁）、ADR-0038（自动记账）、[ADR-0086](ADR-0086-schema-v13-refund-parent-id.md)、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)。
- 证据：只读反编译源码（`build-cache/unpacked-jadx/sources`，不作为可执行输入）：
  - `c3/m.java::k`：组合账户由 `multiAccounts` 克隆多行，`DetailLinkEntity` 分组，
    首行保留优惠、后续行 `preferentialAmount=0`；
  - `c3/q.java::h`：普通收支/预算按 `amount - refundAmount`，**未减优惠**；
  - `c3/m.java::j`：退款子单 `detailType=4/from=5/cycleId=父单`，金额带符号；
  - `DetailRefundModel.f2012h`：退款差额会另生一张相反类型明细（本 ADR 暂不实施）。

## 1. 背景与问题

现有 schema 缺少优惠/手续费/组合分组的承载列，`DetailDto.preferential_cents/
fee_cents/address` 只能恒 0，搜索「有优惠」条件为空操作；账户表单只暴露
名称/类型/额度/净资产，信用卡账单日/还款日/隐藏方式/排序虽有列但不可编辑。
F2-01 需要在不破坏既有数据与调用的前提下开放这些能力。

## 2. 决策

### D1 · schema v5（只加可空列/默认值，不重写历史）

```sql
ALTER TABLE details ADD COLUMN preferential_cents INTEGER NOT NULL DEFAULT 0;
ALTER TABLE details ADD COLUMN fee_cents INTEGER NOT NULL DEFAULT 0;
ALTER TABLE details ADD COLUMN fee_included INTEGER NOT NULL DEFAULT 0;
ALTER TABLE details ADD COLUMN combo_group_id INTEGER; -- NULL = 非组合
CREATE INDEX idx_details_combo_group ON details(combo_group_id)
    WHERE combo_group_id IS NOT NULL;
CREATE INDEX idx_details_refund_children ON details(cycle_id)
    WHERE from_src = 5;
```

- `fee_included` 对应原版 `outIncludeHandlingFee`：1 = 金额已含手续费。
- `combo_group_id` 由服务端分配为组合首行的明细 id；不建外键（行可独立软删）。
- 退款继续复用既有 `cycle_id + from_src=5`（见 ADR-0039/F1 报告），不新增父子列。
  *(2026-12-19 修订草案 · A01：已拟由 [ADR-0086](ADR-0086-schema-v13-refund-parent-id.md) 在 schema v13 物理拆列为 `details.refund_parent_id`，无自引用 FK，待 M-GATE 批准。)*

### D2 · 金额语义

| 字段 | 余额 | 普通收支 | 预算 | 本期行为 |
|---|---|---|---|---|
| `preferential_cents` | 不影响 | 不扣减 | 不扣减 | 持久化、展示、`has_preferential` 筛选真实生效 |
| `fee_cents` | **本期不影响** | 不影响 | 不影响 | 持久化、展示；不自动生成手续费子单 |
| `fee_included` | — | — | — | 仅记录来源语义，供后续「手续费单独入账」使用 |
| `combo_group_id` | 各子行按自身金额入账 | 各子行相加 | 各子行相加 | 组内不插入可统计总单 |

**理由**：原版统计只按 `amount - refundAmount`，优惠不参与金额口径；
手续费在原版通过自动解析/表单另行入账，缺少可复用的稳定写入证据。
本期先保证「录入不丢、展示正确、筛选不是空操作」，不引入未经证实的
余额口径；手续费自动入账作为后续子卡，需新的合成反例与确认。

### D3 · 组合账户

- 一次「组合支付/收款/转出/还款」= 同一事务写入 N 条普通明细（各自账户与金额），
  共享 `combo_group_id`；不写汇总行。
- 组编辑/软删按 `combo_group_id` 整组执行；组内金额合计变化必须仍等于用户确认的
  总额，否则整组拒绝。
- 优惠只记在首行（对齐原版）；转账/借贷的对手账户语义按各行自身类型处理。
- 组合与成员分摊是正交概念：分摊仍按行金额落 `detail_members`。
- **2026-12-19 修订草案（B09 / A09 / B05，待 M-GATE 批准）**：
  - **B09（转账优惠）**：UI 隐藏转账档优惠行（**保留手续费行**），切档清残留 `_preferentialCents`；后端 `save_detail_full_on` 与 `save_detail_combo_on` 对 `detail_type == TRANSFER` 的新保存/编辑统一强制 `preferential_cents = 0`（历史存量记录不动、不迁移删改）。
  - **A09 / B05（单笔↔组合双向禁转）**：编辑态已有单笔（`combo_group_id == 0`）禁止转为组合；编辑态已有组合禁止拆回单账户（新建态组合仍允许「改回单账户」）。前端隐藏/禁用，后端 `save_detail_full_on` / `save_detail_combo_on` 显式拒绝（见 [ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)）。

### D4 · 账户表单契约（F2-01）

- `AccountRowDto` **追加**字段：`billing_date`、`repay_date`、`repay_day_type`、
  `hide_type`、`sort`、`card_num`、`currency_id`（0/空 = 未设置）。
- 新增命令 `insert_account_full(AccountSaveInput)` / `update_account_full(AccountSaveInput)`，
  字段覆盖上述列 + 余额/额度/计入净资产；**保留**旧 `insert_account/update_account`
  签名，旧调用行为不变（只改表单面列，不动历史 DTO 消费者）。
- 还款日计算放在 Rust 纯函数（固定日/延后 N 天、短月夹取），Dart 只显示；
  今日推荐同样由 Rust 给出候选与排除原因，UI 不重算。
- 隐藏零余额/排序只影响展示，不改 `navOrder` 与净资产。

### D5 · 退款差额（暂缓）

原版差额明细（相反类型、`from=5`、备注“退款差额”）本期不实施；现有退款
子单已覆盖单笔/多笔部分退款。差额单需要独立的合成账例与 UI，另立子卡。

## 3. 兼容与回退

- 迁移只 `ADD COLUMN`（默认值/可空），历史行不重写；旧版本代码读新库时
  多出的列被忽略。
- 组合组/优惠/手续费写入失败必须整事务回滚；`combo_group_id` 悬空视为非组合
  （展示层降级为普通行），不删除数据。
- 上线前用副本演练：v4→v5 前后 `details` 行数、金额汇总、余额摘要一致。

## 4. 实施状态（2026-12-02）

| 子项 | 状态 |
|---|---|
| v5 迁移 + 优惠/手续费/combo 列 | **已实施**（2026-12-02，`SCHEMA_VERSION=5`） |
| 优惠/手续费持久化 + `has_preferential` 筛选 | **已实施**（含编辑回显；手续费不自动入账，见 D2） |
| 组合账户命令与 UI | **已实施（创建/整组编辑/整组软删；四种动作）** |
| 账户 DTO 扩展 + 账单/还款日表单 | **已实施**（`save_account_full` 统一新建/编辑，见下） |
| 退款差额 | 暂缓（D5） |

**组合实施（D3，2026-12-02）**：新增 bridge `save_detail_combo`（一次事务写
2..N 条普通明细，组 id = 首行 id）、`list_combo_parts`（组根/任一行均解析到组）、
`soft_delete_combo`（整组删除，有退款子单拒绝）。整组编辑采用「软删旧组 + 同事务
重插」，因此组 id 会变化；未实现原版 `DetailLinkEntity.name`（组合支付/收款/转出/还款
文案），列表以「组合」标记与各分片账户名表达。Rust 拒绝组合 + 成员分摊；优惠/手续费
只记首片。`soft_delete_details` 选中任一分片时自动展开为整组，避免半组残留。

**实施偏差（D4）**：未拆 `insert_account_full` / `update_account_full` 两个命令，
改用单个 `save_account_full(AccountSaveInput)`（`id > 0` 为编辑、否则新建）。
理由：UI 只有一个表单入口，拆两个命令会让「新建/编辑」分支在 Dart 与 Rust 两侧
重复；单命令仍完整表达 D4 字段集，且旧 `insert_account/update_account` 签名与
行为原样保留。表单已接入账单日、还款日方式、还款日、隐藏零余额四项；
`card_num/currency_id` 只在 DTO 暴露，表单暂不编辑（卡号导入来源，币种随账本）。

## 5. 参考

- `docs/core-port-v2/03-feature-parity.md`（F1-01/02/03、F2-01）
- `docs/adr/ADR-0039-s0-field-and-legacy-contract.md`（退款/统计口径）
- `build-cache/core-port-v2/F1/REPORT.md`（本批已交付与未完成）
