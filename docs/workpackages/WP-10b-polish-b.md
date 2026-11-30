# WP-10b 完整度批次·第二波（预算 / 周期账单）

> WP-10 三波中的第二波。第一波（i18n 迁移/回收站/CSV/主题）已验收。

## 目标
1. **预算**：`budget_groups`/`budgets` 表 UI + 月度对比。
   - 页面：Screen::Budgets，入口放首页 manage_entries；列表 = 预算组（按分类组/账户，以 BudgetGroupEntity 语义为准，schema 见 docs/research/objectbox-schema.json + WP-02 偏差清单）+ 各预算当期已花/剩余（本月明细聚合，口径同 charts.rs aggregate：not_include 剔除、借贷/系统不进）。
   - 新建/编辑：名称、绑定分类组或分类、金额（分）；软删走回收站（WP-10a 四类 Tab 现有机制，需给 recycle.rs 加 Budgets 第五 Tab——storage 需补 budget 的 list_deleted/restore/purge）。
   - 超支行为：仅红色提示文案（不做通知/拦截）。
   - 注意：WP-02 报告偏差——CycleEntity/BudgetEntity 每期金额在混淆 JSON 内未解析（amount_cents=0、data_json 原文保留）；本包预算以**用户手动新建**的数据为准，不依赖导入的历史 BudgetEntity 值。
2. **周期账单**：`cycles` 表 UI + 到期生成引擎（纯 Rust 可测）。
   - 到期判定纯函数：`due(now, cycle) -> bool`（周期=日/周/月/年，按 schema 与 data_json 字段语义对齐原 App CycleEntity；导入历史行 data_json 原文保留的行跳过并在 UI 标注「导入历史，需重建」）。
   - 生成：App 启动（android_entry / XxjzApp::new 后）与进入首页时跑一次 `run_due_cycles(&conn, now)`：到期→按模板 Draft→DetailRepo.insert(from=CYCLE=3)→推进 next_time；同一 next_time 幂等（不重复生成）。
   - UI：Screen::Cycles 列表（名称/周期/下次执行/启用开关）+ 新建/编辑/软删；首页 manage_entries 入口。
   - AlarmManager/WorkManager 不做（P2），仅启动时补跑（注释说明与原 App 差异）。

## 允许修改/新建的文件
| 文件 | 动作 |
|---|---|
| `crates/xxjz-storage/src/repo/budget.rs` / `cycle.rs` | **新建**（list/insert/update/soft_delete/restore/purge/list_deleted + cycles 推进查询） |
| `crates/xxjz-storage/src/lib.rs` / `repo/mod.rs` | 注册模块 |
| `crates/xxjz-android/src/ui/budgets.rs` / `cycles.rs` | **新建** |
| `crates/xxjz-android/src/ui/recycle.rs` | 加 Budgets/Cycles 两 Tab（storage 侧同步补齐） |
| `crates/xxjz-android/src/ui/nav.rs` / `mod.rs` | 挂页 + on_enter + 首页入口 |
| `crates/xxjz-core/src/i18n.rs` | 追加双语键 |
| `docs/workpackages/WP-10-polish.md` | 勾选完成项 |

## 验收（全部必须绿）
```
cargo fmt --all
cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings
cargo test --workspace --features xxjz-android/host-preview
cargo run -p xtask -- dist        # 安卓目标编译门（AGENTS.md §2，勿漏）
```

## 红线（AGENTS.md）
金额 i64 分 / 时间 i64 毫秒；非测试代码禁 unwrap/expect；文案全走 i18n 双语；
UI 数据 on_enter 经 repo 加载；horizontal 禁嵌 right_to_left；周期生成幂等不变量必须有单测。
