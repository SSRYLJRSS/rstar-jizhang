# ADR-0072：分类拖动排序（桥接 `reorder_categories` / `reorder_groups`）

- 状态：已批准（owner 2026-12-14 确认「拖动排序真的存下来」；设计稿
  `ui-unify-design-2026-12-14.md` 第 5 章。本 ADR 记录已确认方案并实施底层）
- 相关：ADR-0071（账户拖动排序，同批体例）、ADR-0016（Flutter UI + Rust 后端）、
  ADR-0073（悬浮面板内新建分类）
- 实施：`crates/rstar-storage/src/repo/category.rs`（`reorder_groups` /
  `reorder_categories`、查重与队尾辅助）、`crates/rstar-bridge/src/api.rs`
  （两个 `pub fn` + 连接级实现 + 新建/改名查重）、FRB 生成物、双 ABI
  `librstar_bridge.so`、`scripts/native-artifacts.lock`；
  schema、CSV 列、备份格式、包名、JNI 符号名均不变

## 背景

分类顺序是数据库字段，读取顺序由 Rust 查询决定：

- 一级组按 `type_groups.sort, id`（`CategoryRepo::list_groups`）；
- 二级分类按 `categories.common_sort, sort, id`
  （`CategoryRepo::list_categories_by_group`）；
- 记账页分类树、分类管理页、快速面板 `panel_json` 都消费同一查询。

现状只有单步 `move_group` / `move_category`：每次一个独立事务。分类管理要支持
「长按拖动、顺序真正存下来」，从底拖到顶若连续调用 N 次单步接口，中途失败会留下
半套顺序，且请求次数随列表长度增长。因此需要新增两个整批重排的桥接函数。这是
公共边界新增，按 `AGENTS.md` 的 C 级流程先写 ADR、再实现。

排序不是账务事件：消费方只按顺序展示，金额、明细、报表口径都不读 `sort`，所以
重排只影响「列表长什么样」。

## 决策

### 1. 桥接函数

```rust
pub fn reorder_categories(category_ids: Vec<i64>) -> Result<(), BridgeError>
pub fn reorder_groups(group_ids: Vec<i64>) -> Result<(), BridgeError>
```

- 不新增 `book_id` / `group_id` 参数：范围由批次自身确定——第一个 id 所属的
  一级组（二级）或 `book_id + detail_type`（一级）即本批范围，其余 id 必须同属
  该范围。调用方无法把不同组/账本/类型的 id 混成一批。
- Flutter 生成签名为
  `reorderCategories({required Int64List categoryIds})`、
  `reorderGroups({required Int64List groupIds})`。

### 2. 整批校验、整批拒绝

先完成全部校验，再开始写入：

- 空列表 → 无操作（`Ok`）；
- id 重复 → 拒绝；
- 任一 id 不存在 → `NotFound`；
- 任一分类/一级组已软删（回收站内）→ 拒绝；
- 二级分类跨一级组，或一级组跨 `book_id + detail_type` → 拒绝；
- **批次必须恰好覆盖父范围内全部未删子项**：少传、多传（含递归外的 id）都拒绝。

最后一条是本 ADR 与 ADR-0071 的差异：账户重排复用组内既有 `sort` 槽位，允许只
传可见子集；分类重排要「重编号 0..N」，只传子集会让未传项与目标顺序交错，无法
确定语义，故要求全量覆盖。分类管理页与记账页都能拿到当前组的完整列表，不构成
使用障碍；搜索/筛选态不应开放拖动。

任一条件不满足都不写任何一行，接口返回错误，库内顺序保持原样。全部写入在同一
事务内完成（连接已在事务中时复用外层事务，不嵌套）。

### 3. 只改排序字段

- 一级组：`UPDATE type_groups SET sort = ?`，在 `book_id + detail_type` 范围内
  重编号 `0..N`；
- 二级分类：`UPDATE categories SET sort = ?, common_sort = ?`（同值），在组内
  重编号 `0..N`。读取顺序是 `common_sort, sort, id`，只写 `sort` 顺序不会生效。
- 不读取/重算/写入金额、明细、`use_count`；组外（或类型外）的 `sort` 与相对
  顺序完全不动。

### 4. 新建项永远在队尾

原 `insert_category_on` 只写 `sort = 当前数量`，`common_sort` 走默认 0；用户用
「上移/下移」重编号过 `common_sort` 后，新建分类会排到最前（`common_sort` 0 <
已有的 1..N）。本次同批修正：

- `CategoryRepo::next_category_sort` 取组内 `sort`、`common_sort` 两个最大值中
  较大者 + 1，新建时两字段写同一队尾值；
- `CategoryRepo::next_group_sort` 同理取一级组 `sort` 最大值 + 1（原为 `len()`，
  数据有空洞时会与已有排序并列）；
- 最大值含回收站行，避免恢复回收站分类后与新建分类排序并列。

回归：先 `move_category` 一次，再新建，断言新分类在最后。

### 5. 新建/改名查重（owner 口径）

`insert_group_on` / `insert_category_on` / `rename_group_on` /
`rename_category_on` 在 `book_id + detail_type` 范围内查同名（Rust 侧 `trim()`
后比较，只看未删行；改名排除自身），命中返回
`StorageError::Invalid("已有同名分类")`。

- 二级分类的可见性以一级组所属账本/类型为准（与 `resolve_category` 一致），
  因此按 `type_groups` 联查，而不是只看 `categories.book_id`；同一类型下跨组
  同名也算重名。
- 回收站里的同名项不阻止新建/改名：`resolve_category` 只看未删行，恢复后再出现
  的重名属于既有数据，不在本 ADR 处理范围。
- 不做唯一约束、不迁移存量重名（设计稿 §5.6：存量库可能已有重名，迁移风险大于
  收益）。

**导入链路不受影响（已核实）**：小星导入 `xxjz_import/commit.rs` 的
`Catalog::ensure_category` 先按名称 `SELECT` 已有行，未命中才直接调用
`CategoryRepo::insert_group` / `insert_category`；CSV 导入 `csvio.rs` 同样直接
走仓储。两者都不经过本次加查重的 bridge 函数，find-or-create 语义保持不变。

## 接口

Dart（FRB 生成，函数名/入参）：

```dart
Future<void> reorderCategories({required Int64List categoryIds});
Future<void> reorderGroups({required Int64List groupIds});
```

失败经 `BridgeError.message` 透传（中文，与现有分类接口一致）。

## 边界

- 不新增/修改 schema 列（复用 `sort` 与 `common_sort`）、DTO、CSV 列、备份格式、
  包名、JNI 符号。
- 公共边界新增两个 bridge 函数：必须同批重生成 FRB 产物
  （`app/lib/src/rust/api.dart`、`frb_generated.*`），用 `cargo ndk` 重编双 ABI
  `librstar_bridge.so`，`sha256sum` 重写 `scripts/native-artifacts.lock`，并过
  `scripts/check-native.sh`（16 KB 对齐 + JNI 符号）。
- 前端拖动交互由另一条线接线；本批只提供底层接口与 ADR。

## 迁移

无 schema 迁移。已有数据里的 `sort` / `common_sort` 是合法值；首次拖动后按
`0..N` 归一到本范围，未传范围（其他组/类型）不受影响。

## 测试

- storage 单测（`repo/category.rs`）：组内合法重排后顺序与 0..N、`use_count` 与
  组外顺序不变；跨组拒绝且不写入；含软删 id 拒绝；重复 id 拒绝；未覆盖全组拒绝；
  一级组在 `book_id + detail_type` 内重排；跨类型拒绝；软删组与重复 id 拒绝。
- bridge 单测（`api.rs`）：两个函数的往返顺序；跨类型批次拒绝；
  `move_category` 后新建分类仍在最后（`common_sort` 回归）；新建/改名查重
  （trim、跨组、跨类型放行、排除自身）。
- 定向验收：`cargo test -p rstar-storage -p rstar-bridge`、
  `cargo clippy -p rstar-bridge -p rstar-storage --all-targets -- -D warnings`。
- 同步重跑导入相关测试（storage 的 `xxjz_import` / `csvio`），确认 find-or-create
  不受查重影响。
- 测试只用合成数据；不碰真实账本。

## 回滚

- 数据层：`sort` / `common_sort` 是既有列，不迁移、不加列；代码回滚后库内顺序
  仍是合法值，按原查询展示。
- 代码层：删除两个桥接函数与 UI 拖动入口即可回到「上移/下移」旧行为；已保存的
  顺序无需修复。
- 需要恢复拖动前顺序时，用拖动前的备份/库副本恢复；不提供反向批量接口（顺序是
  用户偏好，不是账务数据）。

## 备选与否决理由

- **用连续 N 次 `move_category` 代替**：每次独立事务，中途失败留半套顺序；
  从底拖到顶要发几十次请求。否决。
- **只传可见子集、复用既有排序槽位**：无法与「重编号 0..N」共存，未传项会和
  目标顺序交错；分类页能拿到全量列表。否决。
- **新增 `book_id` / `group_id` 参数**：调用方可能传错范围；由批次自身推断并
  校验更严格。否决。
- **组与二级各自维护独立的排序语义**：读取顺序已固定为
  `common_sort, sort, id`，二级必须同步两个字段，否则拖动结果不可见。否决。
- **给分类表加唯一约束清理历史重名**：需要 schema 迁移与存量清洗，风险大于收益
  （设计稿 §5.6）。否决。
