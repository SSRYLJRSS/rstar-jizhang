# WP-07 账户 / 分类 / 账本 / 币种管理 UI

> 2026-11-28 精化版（WP-05 落地后基于现状重写；全局状态沿用 `XxjzApp` 字段，不另立 AppState）。

## 目标
补齐 M3 剩余 P0 管理页（feature matrix §15 三行 P0）+ P1 币种列表：
**账户管理**（8 类、余额、编辑）、**分类管理**（两级+排序）、**账本管理**（切换/monthStart/币种）、**币种列表**（rate 手填）。
入口：首页新增入口按钮（egui 导航栈 `nav::Screen` 扩展）。

## 输入资料
- `docs/research/app-features.md` §5（账户模块）、§15 P0 行（账户管理/分类管理/账本管理）+ P1「币种与汇率」
- `docs/research/app-data-model.md`（account kind 0..7 语义、账户余额缓存列）
- 既有 repo（**全部够用，禁改 storage**）：
  - `AccountRepo`: `list_by_book / get / insert / update / soft_delete / recalc_balance`
  - `CategoryRepo`: `list_groups / list_categories_by_group / list_categories_by_book / insert_group / insert_category / update_group / update_category / soft_delete_group / soft_delete_category / get_group / get_category`
  - `BookRepo`: `list_all / get / insert / update / soft_delete`
  - 结构体字段见 `crates/xxjz-storage/src/repo/{account,book,category}.rs` 头部注释（币种表 repo 若无则币种页仅展示 books.currency_id，勿改 storage——缺 repo 时在报告里说明并留 TODO）。
- UI 设施：`ui/nav.rs`（Screen 枚举扩展）、`ui/env.rs`、`ui/mod.rs`（on_enter/reload 模式）、
  `crate::amount::format_cents` 与 Amount 键盘缓冲、i18n 文案表、主题色 `ACCENT`（create.rs 内）。

## 要创建/修改的文件（严格限定）
| 文件 | 动作 |
|---|---|
| `crates/xxjz-android/src/ui/nav.rs` | Screen 增 `Accounts` / `Categories` / `Books` |
| `crates/xxjz-android/src/ui/accounts.rs` | **新建** |
| `crates/xxjz-android/src/ui/categories.rs` | **新建** |
| `crates/xxjz-android/src/ui/books.rs` | **新建**（含币种只读列表/手填 rate 若 repo 可用） |
| `crates/xxjz-android/src/ui/mod.rs` | 挂新页面（Screen match + on_enter + reload）、XxjzApp 增数据槽位 |
| `crates/xxjz-core/src/i18n.rs` | 仅**追加**文案键（中英成对） |

**禁碰**：`xxjz-storage/**`、`xxjz-autoparse/**`、`xtask/**`、`ui/list.rs`/`ui/create.rs`（WP-06 范围）。

## 功能清单（P0 + 币种只读，勿扩）
### 账户页 Accounts
1. 列表：`list_by_book(book_id)`，行 = 名称 + 类型标签（8 类映射 i18n）+ `format_cents(balance_cents)`。
2. 净值合计行：按 account.rs 实际字段决定（无 isInclude 列则按 kind∈{现金,储蓄卡,储值卡,虚拟,投资,净资产} 累计并注释）。
3. 新建/编辑表单（同页内嵌面板）：名称、kind 选择、初始余额（分，复用 amount 输入缓冲）、
   信用卡只多显额度字段（有列才显）；保存 → insert/update；编辑不自动重算余额（余额由明细驱动）。
4. 软删（二次确认）：`soft_delete`；删除不重算余额（注释说明与原 App 同语义）。
### 分类页 Categories
1. 一级组列表（`list_groups` 签名以源码为准）→ 展开二级（`list_categories_by_group`）。
2. 新建/改名组与二级分类（TextEdit + 保存按钮）；软删均二次确认。
3. 排序字段若存在则提供上移/下移（update sort），无则略过。
### 账本页 Books
1. `list_all()` 列表：名称/币种/monthStart；当前账本高亮（XxjzApp.book_id）。
2. **切换账本**：点击行 → XxjzApp.book_id/book_name/month_start/book_currency_id 更新 + 全部页面数据 reload。
3. 新建账本：名称 + month_start(1..31) + currency_id（默认 0）；保存 → insert → 切换到新账本。
4. 编辑 month_start/改名；软删仅允许非当前账本（UI 层禁用 + 注释）。
### 币种（只读/手填，P1）
币种 repo 存在则列表 + rate 手填编辑；不存在则只展示 currency_id 并留 TODO 报告说明。

## 不做
账户图标库/排序/余额提醒/信用卡账单日分期、分类图标、自动汇率、对账、隐藏/停用开关（P2）。

## 验收命令（全部必须绿）
```
cargo fmt --all
cargo clippy -p xxjz-core -p xxjz-android --all-targets -- -D warnings
cargo test -p xxjz-core -p xxjz-android
```

## 红线（AGENTS.md）
- 金额 i64 分、时间 i64 毫秒；非测试代码禁 unwrap/expect；文案全部走 i18n 双语表。
- 页面数据一律 on_enter 时经 repo 加载，UI 层禁直接写 SQL。
