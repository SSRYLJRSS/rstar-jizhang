# 修复包 03：自动记账不丢账、不重账、不挂错

> 执行卡：RP-21、RP-22。
> 与 RP-02/RP-11 共用底层能力，必须按依赖顺序执行。

---

## RP-21：自动判重与草稿确认幂等（N01/N02/B1，P0）

### 目标

重复的无障碍事件不会重复入账，但两笔真实同额交易绝不能仅凭金额被吞。悬浮窗和 Dart 同时确认、双击确认、失败重试都只能产生一笔明细。

### 当前危险路径

1. `dup_in_window` 只比较 book + `from_src=auto` + 时间 + 金额 ±200 分。
2. 没比较交易号、收支方向、账户、目标账户、页面指纹；返回 Duplicate 后 JNI 静默消费事件。
3. `confirm_draft_on` 依次 insert、recalc、delete draft，没有事务。
4. 两个连接可同时读到同一草稿，然后各自插入；没有唯一约束或确认状态。

### 先写失败测试

| 场景 | 期望 |
|---|---|
| 两个不同交易号、同账本、同金额、相隔 1 秒 | 两笔都保留 |
| 两个不同页面、无交易号、金额 100 与 150 分 | 不得按 ±200 分静默丢弃；进入确认策略 |
| 同一交易号重复事件 | 只保留一笔，返回原结果 |
| 同一进程相同页面连续 content_changed | precheck 跳过，不重复 |
| 进程重启后同一持久事件再次到来 | 凭持久 dedup key 去重 |
| 两个连接同时 confirm 同一 draft | 总明细数只增加 1 |
| confirm 连续调用两次 | 第二次幂等返回已确认，不重复 |
| 在余额 UPDATE 注入错误 | 明细不提交，草稿仍可再次确认 |
| 在草稿状态更新处注入错误 | 明细与草稿状态整体回滚 |

### 推荐修复分两层

#### A. 立即止血

取消“金额相近即静默丢弃”的最终判定。没有稳定交易身份时：

- 完全相同的持久事件键可以去重；
- 仅金额相似/相同的候选不得丢弃，按用户设置进入草稿；即时入账模式下也宁可提示可能重复并待确认，不得无提示丢账。

#### B. 持久事件身份

新增 ADR 与 `auto_events`（或等价）持久记录，建议字段：

```text
dedup_key UNIQUE / package / transaction_id(可空) / page_fingerprint /
occurred_ms / outcome(detail或draft) / outcome_id / created_ms
```

- 优先从支付页提取真实交易号；解析器输出可选 `transaction_id`。
- 有交易号：`package + transaction_id` 是强 dedup key。
- 无交易号：只能使用足够确定的完整事件键；模糊 same_page 不能升级成永久静默判重。
- 定期清理过期事件记录，但清理周期不得短于支付页可能重复出现的时间；清理策略写入 ADR。

### 草稿确认事务

1. 在同一事务内读取并“认领”草稿；可使用 `status=confirming/confirmed` 或等价持久状态。
2. 写明细、更新余额、标记草稿 confirmed、记录 event/outcome 后一次提交。
3. 第二个连接看到已 confirmed 时返回第一次的 detail id，不再插入。
4. 失败回滚到可确认状态；不能出现草稿没了但账也没入。
5. Dart 与 JNI 必须调用同一个 Rust 命令，不能各写一套。

### 允许修改

- `crates/rstar-bridge/src/auto.rs`、`auto_jni.rs`
- `crates/rstar-autoparse` 仅在提取稳定交易号时修改
- `crates/rstar-storage` 的 auto_events migration/ADR
- `app/android/.../AutoPanel.kt` 仅处理“已确认/待确认”提示，不写业务规则
- `app/lib/src/pages/auto_bookkeeping_page.dart` 仅复用同一确认命令

### 锁定文件

`auto.rs`、`auto_jni.rs`、自动草稿相关 schema。与 RP-11 串行复用事务命令。

### 禁止事项 / 停止条件

- 禁止只把 ±200 改成 ±0；两笔完全同额真实交易仍会被吞。
- 禁止只加账户/分类条件；同账户同额连续支付仍常见。
- 禁止用 Dart 按钮禁用代替数据库幂等。
- 没有可靠交易号的页面不得伪造交易号。
- 若解析规则无法确定交易号字段，保留“待确认”安全路径并记录样本，不得退回金额判重。

### 完成标准

测试矩阵全过；并发/双击只入一笔；真实同额两笔不丢；进程重启后重复事件不重复；所有错误可重试。

---

## RP-22：分类解析、自动配置与账单月统计（N03/B6，P0/P1）

### 目标

自动分类必须匹配 detail_type，歧义不能取第一条；自动配置写入保持一致；“本月”与当前账本账单月一致。

### 先写失败测试

1. 支出“基金”和收入“基金”同时存在，支出草稿只能选择支出分类。
2. 同类型不同组存在同名分类，自动规则无组信息：返回未分类/默认分类并记录歧义，不能随机取 id 较小者。
3. 分类已软删或属于其他账本：不得映射。
4. `set_auto_settings` 写 6 项配置时第 4 项失败：所有配置保持旧值。
5. accountId 不属于 bookId、账户已删除、账本已删除：拒绝保存配置。
6. app_package 非空但不在支持表：拒绝或明确归一化，不可保存永远无效的启用配置。
7. 账本 monthStart=15：自动“本月”聚合从 15 日开始，与首页完全一致。
8. 本地零点/月末边界：今日统计与首页今日完全一致。

### 实现要求

- 在 storage 提供共享分类解析：必选 book_id + detail_type + name，可选 group；0 条=未匹配，1 条=成功，>1 条=歧义。
- `store_draft`、`panel_json`、CSV 都使用该语义；CSV 有 group 时必须校验 group 与 category 一致。
- 自动配置六项在同一事务写入，并在写前验证目标账本/账户；Dart 不在六个独立请求中组装配置。
- `list_auto_details` 改为接收 RP-02 算好的今日/账单月显式窗口，移除内部 UTC 月窗口。
- 自动统计列表的 `limit=50` 只是最近记录展示，标题不得暗示全部；统计合计仍由 SQL 全量计算。

### 允许修改

- `crates/rstar-storage/src/repo/category.rs`
- `crates/rstar-bridge/src/auto.rs`
- `crates/rstar-bridge/src/api.rs` 中自动统计 DTO/接口
- `app/lib/src/pages/auto_bookkeeping_page.dart`
- RP-03 需要的 CSV 调用点（与 RP-03 串行）

### 禁止事项 / 停止条件

- 禁止在分类不匹配时随意 fallback 到另一个 detail_type。
- 禁止继续以“原 App 取第一条”为理由保留随机映射。
- 禁止只在 Dart 校验账户归属；JNI/其他调用也必须受 Rust 校验。
- 若自动分类歧义时需要用户选择，只保留草稿并给候选，不得自动任选。

### 完成标准

所有映射与配置测试通过；自动统计与首页使用完全相同的 start/end；错误配置不会部分落库。
