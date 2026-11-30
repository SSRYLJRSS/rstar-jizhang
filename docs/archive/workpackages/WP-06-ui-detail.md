# WP-06 明细列表（月视图）UI

> 2026-11-28 精化版（WP-05 落地后基于现状重写；搜索/筛选按 feature matrix 移至 WP-10）。

## 目标
把 `crates/xxjz-android/src/ui/list.rs`（临时列表，WP-05 验收用）替换成对齐原 App
`DetailListActivity` 的**月视图明细列表**：按月浏览、按日分组、日合计、行级编辑/软删。

## 输入资料
- `docs/research/app-features.md` §4（DetailListActivity：按月分组、日合计/月合计）、§15 P0 行「明细列表（月视图、日/月合计、编辑/删除/软删）」
- 既有设施（**不要重复造**）：
  - `xxjz_storage::repo::detail::DetailRepo::list_by_range(book_id, start_ms, end_ms)` — 时间倒序
  - `DetailRepo::month_summary(book_id, start, end)` — 月收/支/转合计
  - `DetailRepo::soft_delete(id)` / `get(id)` / `update(&Detail)`
  - `xxjz_storage::timeutil::{billing_month_start_ms, next_billing_month_start_ms, DAY_MS}`
  - `crate::timefmt::{now_utc_ms, LocalFields}`（本地日窗口换算，见 ui/mod.rs reload_home 的今日窗口写法）
  - `xxjz_core::i18n` 文案表、`crate::amount::format_cents`（分 → 元文本）
  - `crate::ui::create::CreatePage`（编辑复用：见下「编辑流」）

## 要创建/修改的文件（严格限定，越界视为违规）
| 文件 | 动作 |
|---|---|
| `crates/xxjz-android/src/ui/list.rs` | **重写**（ListData/ListRow 扩展 + 月视图渲染） |
| `crates/xxjz-android/src/ui/mod.rs` | 仅改 `reload_list` 与 Create/Action 接线必要处 |
| `crates/xxjz-android/src/ui/create.rs` | 仅加 `prefill(detail, ...)` 与保存时按 id 更新（编辑流） |
| `crates/xxjz-core/src/i18n.rs` | 仅**追加**新文案键（中英成对，勿动既有键） |

**禁碰**：`xxjz-storage/**`、`xxjz-autoparse/**`、`xtask/**`（另有代理在场）。

## 功能清单（P0，勿扩）
1. **月导航栏**：`‹ 2026-11 ›`（标题用本地年月）。当前浏览月 `view_month` 存于 ListData；
   进入页面默认含 today 的账单月（`billing_month_start_ms(now, month_start)`）。
   ‹ › 切换 = view_month_start ± 1 个账单月（注意账本月起算日 month_start 可能非 1）。
2. **月合计卡**：Month Income / Expense / Transfer（`month_summary`，区间 = 账单月）。
3. **按日分组列表**：`list_by_range(账单月区间)` 后在 Rust 内按本地日分组（LocalFields），
   组头 = `MM-DD 周几 + 日合计（支 x / 收 y）`；组内行 = 时间 `hh:mm` / 类型名 / 分类名 / 账户名 / 金额（format_cents 带符号）/ 备注。
   行点击 → 编辑流（下）。转账行目标账户用 `→账户名` 拼在账户列。
4. **编辑流**：
   - 点行 → `CreatePage::prefill(...)`：按 `DetailRepo::get(detail.id)` 回填 kind/金额/分类/账户/时间(本地字段)/备注，
     并把 `editing_id: Option<i64>` 存入 CreatePage；Save 时若有 editing_id 走 `DetailRepo::update` + 余额重算
     （重算方式抄 mod.rs `save_draft` 里的 recalc_balance：**旧值账户也要重算**——先读旧 detail 再改）。
   - 行内「删除」按钮 → `soft_delete(id)` + 余额重算（同样先读旧值）→ 刷新列表。
   - 删除需二次确认（egui 原生弹层或简易两击确认均可，简单优先）。
5. **空态**：沿用 `s.no_details`。

## 不做（后续 WP）
日历视图、搜索/筛选、分页（月内全量可接受，单月数百条无压力）、多选批量、回收站 UI。

## 验收命令（全部必须绿）
```
cargo fmt --all
cargo clippy -p xxjz-core -p xxjz-android --all-targets -- -D warnings
cargo test -p xxjz-core -p xxjz-android
```

## 红线（AGENTS.md）
- 金额一律 i64 分、时间 i64 毫秒；渲染层才允许格式化（浮点仅限显示换算，禁入存储/逻辑）。
- 非测试代码禁 unwrap/expect（含索引越界风险处），错误一律 log 或 UI 提示兜底。
- 所有新用户可见文案走 i18n.rs 双语表，禁硬编码中文散落 UI。
