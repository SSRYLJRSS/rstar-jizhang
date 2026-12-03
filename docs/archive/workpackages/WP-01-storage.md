# WP-01 存储层：SQLite schema + Repository

## 目标
按 `docs/research/app-data-model.md` §7 的 schema 草案，实现 rusqlite 存储层与领域仓库，单测全绿。

## 允许范围
- 修改：`crates/xxjz-storage/**`、`crates/xxjz-core/**`（仅新增，不删已有接口）
- 新增依赖：`rusqlite = { version = "0.37", features = ["bundled"] }`（写进 xxjz-storage/Cargo.toml；在 `docs/adr/ADR-0009-rusqlite.md` 记录一行理由）

## 要做的事
1. `schema.rs`：`SCHEMA_SQL`（全部 CREATE TABLE + 索引，WAL 模式 + foreign_keys=ON 的 pragma 在 open 时设置）。表清单见调研报告 §7（books/currencies/type_groups/categories/accounts/details/detail_tags/detail_members/tags/tag_groups/shops/shop_groups/members/cycles/templates/budget_*/auto_maps/configs）。金额列后缀 `_cents`（INTEGER），时间列 `_ms`（INTEGER）。
2. `migrate.rs`：`current_version()` + 单版本迁移框架（user_version pragma），v1 = 初始 schema。
3. `repo/`：每个聚合一个 repository（BookRepo/CurrencyRepo/CategoryRepo/AccountRepo/DetailRepo/TagRepo/ShopRepo/MemberRepo/CycleRepo/BudgetRepo/AutoMapRepo/ConfigRepo），基于 `rusqlite::Connection`；方法覆盖：插入/更新/软删/按 id 取/按月区间取明细/月度收支聚合 SQL/账户余额重算 SQL（转账双向、借贷、isNotInclude 过滤）。
4. **余额与月度统计用 SQL 聚合实时计算**（调研报告 §4），不缓存。
5. `seed.rs`：默认数据（人民币 id=0、默认账本、默认一级/二级分类）。默认分类清单按原 App `c3/h.java` 建账逻辑移植（读 `reference/jadx/c3/h.java` 中建账函数，只读参考）。
6. 单测：内存库（`Connection::open_in_memory`）覆盖每个 repo 的增删改查 + 余额计算（含转账/借贷/isNotInclude）+ 月度聚合 + monthStart 归属（月末前/后）。

## 验收
`cargo fmt --all && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace` 全绿；
`AGENTS.md` §3 编码规范零违规（金额 i64 分、时间 i64 毫秒、无 unwrap）。

## 报告
按 flash-coder.md 的回报格式。
