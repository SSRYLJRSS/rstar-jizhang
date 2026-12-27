# ADR-0065：JNI 自动记账结果码

- 状态：接受（2026-12-10）
- 相关：ADR-0029、ADR-0038、ADR-0059、`crates/rstar-bridge/src/auto_jni.rs`

## 背景

无障碍与通知两条通道最终都把事件交给 `nativeOnEvent` / `nativeOnNotification`，
两个 JNI 方法只返回 `jboolean`，`StoreResult` 在 `auto_jni.rs` 被折叠成 0/1。
真机排查时，日志只能看到「消费 / 未消费」，无法区分：

- 页面没识别出账单（自身 UI、忽略页、解析无草稿）；
- 判重（同事件键、订单号或跨通道）；
- 总开关或该应用被禁用；
- 已入账；
- 已建草稿；
- 识别为转账但目标账户缺失，故意不记。

结果是每次线上「为什么没记账 / 为什么记了两次」都只能靠猜。事件通道本身已经
有完整的去重与身份规则（[ADR-0029](ADR-0029-auto-event-identity.md)），缺的是
把最终处置结果显式回传给 Java。

## 决策

### 1. 返回类型

两个 JNI 方法由 `jboolean` 改为 `jint`，值域固定为：

| 值 | 名称 | 含义 |
|---|---|---|
| 0 | `NOT_RECOGNIZED` | 未识别：自身 UI、忽略页、解析无草稿、取目录失败；入库异常也归入此码（见下） |
| 1 | `STORED` | 已入账 |
| 2 | `DRAFTED` | 已建待确认草稿 |
| 3 | `DUPLICATE` | 判重（含同通道与跨通道） |
| 4 | `DISABLED` | 自动记账总开关关闭或该应用被禁用 |
| 5 | `SKIPPED_TRANSFER` | 识别为转账但目标账户缺失，故意不记 |

- `Duplicate` 与 `CrossChannelDuplicate` 都返回 3：对调用方而言都是「同一笔已处理过」，
  差异只影响日志。
- `SkippedTransfer` 在 `StoreResult` 里是独立变体且有单独通知分支，因此保留独立码 5，
  不与 0 合并。
- 入库 `Err` 没有专属码：结果码只描述业务处置，不描述存储故障；异常本来就会写
  `log::error!`。归入 0 也保持了旧实现的「失败可重试」行为。

### 2. 穷尽映射

Rust 侧新增 `crate::auto_result`，集中常量与 `result_code(&StoreResult) -> i32`。
映射 `match` 必须穷尽所有 `StoreResult` 变体，禁止 `_ =>` 兜底：将来新增变体时
宁可编译失败，也不能静默归零。Java 侧常量集中在 `AutoResult`，逐值与上表一致。

### 3. 重试语义

支付宝首事件缓冲后的重试只在结果码为 `NOT_RECOGNIZED` 时进行。`STORED`、
`DRAFTED`、`DUPLICATE`、`DISABLED`、`SKIPPED_TRANSFER` 一律不重试：

- 重复事件不能靠再调一次 JNI 变成新事件；
- 禁用状态下重试只会重复走一遍开关判断；
- 旧实现里 `Disabled` 返回 false，会被支付宝 flush 当成「没消费」再试，属于无效重试。

通知监听没有重试循环，结果码只用于诊断日志。

### 4. 诊断

Java 日志把原来的 `consumed=0/1` 改为 `result=<code>`。结果码只是枚举，不包含金额、
商户、页面文本或通知正文，可以进 `rstar_diag.log`。

## 影响（迁移、兼容、测试）

- JNI 符号名不变（方法没有重载，符号不带签名后缀），只改返回类型。
- Java 的 `native` 声明必须同步改为 `int`；`.so` 与 Java 代码必须在同一个 APK 内发布，
  不能新旧混装。
- `rstar-bridge` 重编，双 ABI `.so` 刷新并更新 `scripts/native-artifacts.lock`。
- 不涉及 FRB DTO，不重新生成 Dart 绑定。
- Rust 单测覆盖每个 `StoreResult` 变体到结果码的映射，并断言 0..5 的字面值稳定；
  Java 常量与本文表格逐值对齐。
- 不改解析规则、判重逻辑与库 schema。

## 备选与否决理由

- **新增 `nativeLastResult()` 查询**：否决。结果挂在进程级状态上，跨线程/跨事件会串味，
  一次查询拿到的可能不是本次调用的结果，比现在更难排查。
- **继续返回 boolean，只加日志**：否决。日志只能看到「消费 / 未消费」，正是本 ADR
  要解决的诊断盲区。
- **新增独立错误码表示入库异常**：否决。值域固定为业务处置结果；存储故障已有错误日志，
  再增加码会让 Java 侧多一个没有处置动作的分支。
