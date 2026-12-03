# ADR-0032：周期账单由宿主展开本地日历序列

- 状态：接受（2026-11-30）
- 相关：RP-05 / B4 / B5

## 背景

旧引擎在 Rust 里用 `civil_from_days + days_in_month` 推进月/季/年，只对「固定
UTC offset」成立：Android 设备的本地时区与 DST 由系统决定，UTC 切日会与本地
日历相差一天，固定 90/365 天也不是真实的季/年。同时，补跑上限、结束条件与
事务边界分散在多个循环里，容易出现「插入了明细但 next_at 没推进」的半状态。

## 决策

1. **跨层边界**：Flutter 用设备本地 `DateTime`（RP-02 的 `CalendarWindows`）
   把每个到期周期展开成明确的 occurrence 毫秒序列；Rust 不猜时区。
   - 月/季/年：保留本地时分秒，日 clamp 到目标月最后一天；
   - 天/周/自定义 N 天：按本地日历加天，DST 日不整体漂移；
   - 自定义 `period=5` 使用 `num.max(1)`；其它周期的 `num` 语义不变。
2. **Rust 校验后再写**：新增 `run_cycles_with_schedule`，逐条校验：
   - 首个 occurrence 必须等于持久化 `next_create_ms`；
   - 严格递增、不早于 `start_ms`、不晚于 `now_ms`；
   - 结束模式：`END_COUNT` 不超过期数上限、`END_DATE` 不超过结束时间；
   - 单周期单次最多 120 期；同一周期不得在计划中重复；
   - `next_after_ms` 必须晚于最后一条 occurrence；
   - 非人民币账本跳过（RP-04 只读止血）。
3. **单事务**：全部计划先校验，再在一个事务内插入明细、推进 `next_at`/`add_count`、
   严格重算账户余额；任一步失败整体回滚，不留半状态。
4. **追赶从旧 `next_at` 起算**，不从 `now` 重排；超过 120 期的部分保留在
   `next_at` 中，下次进页继续追赶（Dart 端同样以 120 为上限）。
5. **旧入口保留**：`run_due_cycles` 仍供旧 egui/测试使用（固定 offset 语义），
   Flutter 新路径不再调用它。

## 后果

- 月/季/年/DST 的周期时间与设备本地日历一致；伪造或过期序列在写库前被拒绝。
- 周期生成与余额更新同事务，失败可安全重试且不会重复生成。
- 宿主（Flutter）必须保证 `nextAfterMs` 与 occurrence 使用同一套日历规则；
  其他宿主接入时需实现同样的展开逻辑。
