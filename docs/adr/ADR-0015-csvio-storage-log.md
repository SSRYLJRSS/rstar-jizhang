# ADR-0015 — xxjz-storage 引入 log 依赖

- 日期：2026-11-28
- 背景：WP-10a 在 storage 层新增 CSV 导出/导入（`csvio.rs`）。导入成功后对涉及账户
  做余额重算，重算失败需要记日志（与 UI 侧「失败仅记日志、不影响导入结果」语义一致）；
  此前 storage 层无日志需求，未依赖 `log`。
- 决策：`xxjz-storage` 增加 `log = "0.4"`。
- 理由：`log` 为 Rust 日志门面事实标准，workspace 内 `xxjz-android` 已使用同一版本，
  无新日志生态引入（遵守 AGENTS.md『架构边界』「禁止 tracing 之外的日志库」——log 门面本身
  在 WP-05 起已是项目依赖）；无 logger 挂载时宏为 no-op，安卓/宿主行为不变。
- 影响：仅 xxjz-storage 的依赖表 +1 条；不引入异步/网络/传输层。
