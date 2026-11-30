# WP-22 bridge 补齐（标签 / 角色 / 商家 / 配置项 / 备注历史 / 搜索）

## 前置

- storage 侧 **已存在** repo：`tag.rs`（组+标签+link/unlink）、`member.rs`（含 set_detail_shares）、
  `shop.rs`（组+商家）、`config.rs`。本包**不在 storage 重写业务**，只补缺失的查询与 bridge 薄封装。
- 需同步 `details` 的扩展字段入参/出参（优惠/退款/手续费/不计入/商家/图片/地址）。

## 交付

### 1. `crates/xxjz-bridge/src/api.rs` 新增函数（全部 `with_conn` + `*_on` 双生，零新增业务逻辑）

标签：
- `list_tags(book_id) -> Vec<TagDto>`（含 group_id/name/color）
- `list_tag_groups(book_id) -> Vec<TagGroupDto>`
- `insert_tag(book_id, group_id, name, color) -> i64`
- `update_tag(id, name, color)` / `soft_delete_tag(id)`
- `list_detail_tags(detail_id) -> Vec<i64>` / `set_detail_tags(detail_id, Vec<i64>)`

角色（成员）：
- `list_members(book_id) -> Vec<MemberDto>`（含 is_default）
- `insert_member(book_id, name, is_default) -> i64` / `update_member` / `soft_delete_member`
- `list_detail_members(detail_id) -> Vec<MemberShareDto>` / `set_detail_members(detail_id, Vec<MemberShareDto>)`

商家：
- `list_shops(book_id) -> Vec<ShopDto>`（含 group/address）
- `insert_shop(book_id, group_id, name, address) -> i64` / `update_shop` / `soft_delete_shop`

配置项（通用 KV）：
- `get_config(key) -> String`（不存在返回空串）/ `set_config(key, value)`
- 预置键常量：`hide_amount` `theme_mode` `amount_color_swap` `month_start_day`
  `home_show_quick_entry` `home_data_slots` `detail_list_style`

备注历史：
- `recent_remarks(book_id, limit) -> Vec<String>`（按 remark 非空去重，按最近使用时间排序）

搜索：
- `search_details(book_id, keyword, filter: SearchFilterDto, limit, offset) -> Vec<DetailDto>`
  - 关键词匹配：备注 / 分类名 / 组名 / 标签名 / 商家名 / 金额（支持 `>100` `=88.5` `<=50`）
  - 过滤器：金额区间、日期区间、账本、分类、账户、标签、角色、商家、币种、报销态、
    有图片/有退款/有优惠/不计入收支
  - SQL 全部参数化；金额用 i64 分比较；排序 = 时间倒序（金额排序由参数指定）

DTO 扩展：`DetailDto` 增加
`tag_ids: Vec<i64>`、`member_ids: Vec<i64>`、`shop_id: i64`、`shop_name: String`、
`preferential_cents: i64`、`refund_cents: i64`、`fee_cents: i64`、`include_in_budget: bool`、
`photo_count: i64`、`address: String`。

### 2. 测试（每条至少 1 个）

- 标签：建组→建标签→link 两笔→list_detail_tags → unlink → 消失。
- 角色：默认角色唯一性；set_detail_members 覆盖写；分摊合计 = 明细金额（storage 已有校验）。
- 商家：按名查重（`find_by_name`）→ 插入重复名不产生第二条。
- 配置：未设置取空串；设置后重启连接仍读到（落库）。
- 备注历史：插 3 笔备注（含重复、含空）→ 返回去重且按时间倒序。
- 搜索：`>100`、`=88.5`、分类名、标签名、日期区间各 1 条断言；limit/offset 分页。

### 3. 流程（必做，AGENTS §2）

1. `cargo fmt --all` → `cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings`
2. `cargo test --workspace --features xxjz-android/host-preview`
3. `flutter_rust_bridge_codegen generate`（**必须**，否则 Dart 侧无新函数；生成后 `flutter analyze` 0 issue）
4. `cargo ndk -t arm64-v8a -t x86_64 build -p xxjz-bridge --release`，把 `.so` 覆盖到
   `app/android/app/src/main/jniLibs/{arm64-v8a,x86_64}/`，并校验
   `llvm-nm -D` 有新符号、`llvm-readelf -l` LOAD 对齐 `0x4000`。
5. `cd app && flutter analyze` 与 `flutter build apk --release`

> 第 3、4 步跑完后，任何在跑的 Flutter 装机都必须重装，否则 FRB content hash 不匹配会启动崩溃。

## 红线

- 禁止在 bridge 里写业务规则（分摊、余额、搜索口径中的业务判断都放 storage）。
- 禁止 `unwrap()`；金额 i64 分；时间为 i64 毫秒。
- 不得改动 `crates/xxjz-android/**`。

## 验收（主导执行）

- 四门 + codegen + jniLibs 校验复跑。
- 抽查 6 个新函数 SQL 是否参数化、DTO 字段是否与 Dart 端一致。
- 用 Flutter 侧临时调试入口调用 `search_details(">100")` 验证返回条数与列表一致。

## 完成记录（✅ 已验收 2026-11-29）

### 交付
- `crates/xxjz-bridge/src/api.rs` 5026 → 6143 行：**+21 个 pub fn**（标签 7 / 角色 6 / 商家 4 / 配置 2 / 备注 1 / 搜索 1）
  + 7 个 `CONFIG_KEY_*` 常量；`DetailDto` +10 字段；新 DTO 6 个（TagGroup/Tag/Member/MemberShare/Shop/SearchFilter）。
- `crates/xxjz-storage/src/repo/search.rs`（新，431 行）：`SearchRepo`、`SearchFilter`、金额表达式解析、
  LIKE 转义、`recent_remarks`。**SQL 全部占位符参数化**，唯一 `format!` 用于 LIKE 模式值（已转义）。
- storage 小改：member（默认唯一 + 分摊合计校验）、tag（组列表 + `set_detail_tags`）、
  shop（组列表 + 按名去重插入）、detail（`map` 提为 `pub(crate)`）。
- 重新生成 FRB 绑定与双 ABI `.so`（2131944 / 2316992 字节）。

### 测试
新增 9 个测试（bridge 6 + storage 3），独立复跑 **294 passed / 0 failed**；fmt 干净；clippy `-D warnings` 零告警。

### 一致性校验（主导复跑）
- `rustContentHash = -1013905642`（Dart）↔ `FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH = -1013905642`（Rust）一致。
- 双 ABI LOAD `p_align = 0x4000`；jniLibs mtime 17:48（晚于 codegen 17:43）。
- release APK 装机启动正常，logcat 无 content hash / Bad state / FATAL（之前并行导致的不一致已消除）。

### 已知限制（需后续 schema v2 迁移，写 ADR）
1. `tags` 无 `color` 列、`shops` 无 `address` 列、`details` 无 `preferential_cents/fee_cents/address` 列 →
   这些入参**只接收不落库**，DTO 返回空串/0；`has_preferential` 筛选暂不生效。
2. FRB 2.13 不导出 `pub const &str` 到 Dart（`RECYCLE_TAB_*` 亦同）→ Dart 侧需本地常量或后续加 `config_keys()`。
3. `DetailDto` 每行额外查标签/成员（N+1）；50 条上限内可接受，量大需批量预取。
4. 搜索金额表达式仅支持单条件（`>100`/`=88.5`/`<=50`），不支持区间与多关键词。
5. storage 新增两条校验（默认成员唯一、分摊合计 == 明细金额）；导入器走裸 SQL 不受影响。
