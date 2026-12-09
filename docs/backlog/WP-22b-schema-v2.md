# WP-22b schema v2 迁移（标签颜色 / 商家地址 / 明细优惠·手续费·地址）

> ⚠️ 已过时（2026-12-09）：本文描述的是改名/迁移前的 `xxjz-*` 路径与 schema v1→v2 计划。
> 现状：schema 版本为 **9**（`crates/rstar-storage/src/migrate.rs`），上述列已在 v5/v6 落地，
> 目录统一为 `crates/rstar-*`。本文仅作历史背景，勿据此实施。

## 前置

ADR-0018 已定方案；WP-22 已把字段接到 bridge（当前未落库）。

## 交付

1. `crates/xxjz-storage/src/migrate.rs`：新增 v2 步骤，`ALTER TABLE ... ADD COLUMN`，
   每列先 `PRAGMA table_info(<table>)` 判存在再改，事务内执行；`schema_version` 写 2。
2. `crates/xxjz-storage/src/schema.rs`：v1 建表语句同步补新列（新建库直接 v2 形态）。
3. 仓储写入：
   - `tag.rs`：insert/update 落 `color`；`list_by_book` 映射出来。
   - `shop.rs`：insert/update 落 `address`；映射出来。
   - `detail.rs`：`insert`/`update` 落 `preferential_cents`/`fee_cents`/`address`；`map` 出来。
4. `search.rs`：`has_preferential` 条件改为 `d.preferential_cents > 0` 生效。
5. bridge：`create_expense/income/transfer/loan` 与 `update_detail` 增加对应入参（或复用现有 DTO），
   并更新 `DetailDto.shop_name` 等映射。
6. 测试：
   - v1 库 → 迁移 v2 → 列存在、旧数据不丢（用合成 v1 库脚本）。
   - 标签颜色往返；商家地址往返；明细优惠/手续费往返；`has_preferential` 命中 1 条。
   - 幂等：连续迁移两次不报错。

## 流程

`cargo fmt` → clippy(-D warnings) → `cargo test --workspace --features xxjz-android/host-preview` →
`flutter_rust_bridge_codegen generate` → `cargo ndk -t arm64-v8a -t x86_64 build -p xxjz-bridge --release` +
覆盖 jniLibs → 校验 hash 双边一致 + `0x4000` → `cd app && flutter analyze`。

## 红线

- 迁移**只在副本**上演练真实库（`../apk/appdata/data.mdb` 原文件绝不写）。
- 不得改动已发布版本的 v1 语义；迁移必须向后兼容（旧 App 数据仍可读）。
- `details` 表大，禁止重建表；只用 ADD COLUMN。

## 验收

- 迁移前后 `SELECT COUNT(*) FROM details` 一致、金额合计一致。
- 装机后：标签选颜色 → 杀掉进程重开仍保留；商家地址同理。
