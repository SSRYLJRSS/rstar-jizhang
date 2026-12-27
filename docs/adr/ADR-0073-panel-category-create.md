# ADR-0073：悬浮面板内新建分类（`QuickEntry` JNI）

- 状态：已批准（owner 2026-12-14 确认「悬浮面板里也能新建分类」；设计稿
  `ui-unify-design-2026-12-14.md` §5.4、§8.6）
- 状态注记（2026-12-22，ADR-0094）：保留分类新建 JNI/错误码合同；原生 `AutoPanelCategoryPicker` UI 部分由 ADR-0094 取代。
- 相关：ADR-0020（原生悬浮窗）、ADR-0066（通知常驻栏快速记账）、
  ADR-0072（分类排序与新建查重）
- 实施：`crates/rstar-bridge/src/auto_jni.rs`（两个 JNI 导出）、
  `crates/rstar-bridge/src/api.rs`（`insert_group_on` / `insert_category_on`
  提升为 `pub(crate)`）、`app/android/app/src/main/java/com/cxincx/rstar/QuickEntry.java`
  （静态 native 方法）；FRB、双 ABI `.so`、`scripts/native-artifacts.lock` 同批刷新；
  面板 Kotlin UI 接线由另一条线完成

## 背景

快速记账面板（`AutoPanel.kt` / `AutoPanelCategoryPicker.kt`）是原生 Kotlin 视图，
不能挂 Flutter 组件，也不能直接调 FRB。现有 JNI 只覆盖事件、规则、面板数据、
确认/丢弃草稿，没有建分类的入口；用户在付款页发现分类不够时，只能回到应用分类
管理页新建，面板会被关掉，体验割裂。

新建分类的 Rust 路径已经存在：`insert_group_on` / `insert_category_on`
（bridge）→ `CategoryRepo::insert_group` / `insert_category`（storage）。需要的是
一条从原生面板直达该路径的 JNI，以及明确的返回值约定。

## 决策

### 1. JNI 挂在 `QuickEntry`，不碰 `RstarAccessibilityService`

`RstarAccessibilityService.java` 是原生壳里行数只减不增的文件（当前 209 行为上限，
`scripts/check-native.sh` 按此设限）。新建分类与「快速记账」一样只需要一个数据库
路径，不需要 Service 实例，因此加在已有的 `QuickEntry` 静态 native 方法旁：

```java
static native long nativeCreateGroup(
        String dbPath, long bookId, int detailType, String name);
static native long nativeCreateCategory(
        String dbPath, long bookId, long groupId, String name);
```

`dbPath` 由 Kotlin 侧传入（面板不是 Android 组件，拿不到 `Context`；调用方用
`service.filesDir/ledger.db`，与 `nativeQuickConfirm` 同一路径）。Rust 侧用
`rstar_storage::open` 打开短连接，用完即关。

### 2. 返回 id 或错误码

返回 `long`：**正值为新分类 id**；负值为错误码，与 Rust
`auto_jni::category_result` 逐值一致（跨语言契约，改值前先改本 ADR）：

| 值 | Java 常量 | 含义 |
|---|---|---|
| -1 | `CAT_ERR_NAME` | 空名（`trim()` 后为空） |
| -2 | `CAT_ERR_DUPLICATE` | 同一 `book_id + detail_type` 已有同名分类 |
| -3 | `CAT_ERR_PARENT` | 父组不存在/不属于当前账本、或其他参数非法 |
| -4 | `CAT_ERR_STORAGE` | 打开库或写入失败 |

错误文案由 Kotlin 侧按码本地化（与 `QuickEntry.reason` 同一模式）；本批不新增
`strings.xml` 条目，避免与面板视觉线抢同一批资源。

### 3. Rust 复用现有新建路径

`insert_group_on` / `insert_category_on` 改为 `pub(crate)`，JNI 直接调用，不复制
逻辑：

- 空名、同名查重（`ADR-0072` §5）、队尾排序（`sort` 与 `common_sort` 同值）都在
  同一函数内生效，面板新建与应用内新建行为一致；
- 导入链路的 find-or-create 走 `CategoryRepo`，不经过这两个函数，不受查重影响
  （核实见 ADR-0072 §5）。

### 4. Kotlin 侧追加并选中，不整面板重建

JNI 返回新 id 后，面板把新项**追加进内存列表并选中**，用返回的 id 定位：

- 新建一级：追加到当前类型的组列表末尾，切到新组，右列进入空态；
- 新建二级：追加到当前组的分类列表末尾，选中新分类并回填；
- 不重新拉取 `panel_json`、不重建整个面板，避免闪烁与滚动位置丢失；
- 失败按返回码就地提示（空名/重名/存储失败），不清空输入、不关面板。

理由：新建项的排序是确定的队尾（ADR-0072 §4），本地追加与库内顺序一致；按 id
选中不依赖位置，重名被挡在写入前，不会出现「选中了别的分类」。

### 5. 与主应用并发写库

面板与应用可能同时写同一个 `ledger.db`：

- 所有连接（`rstar_storage::open`）统一执行
  `PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;`（`apply_pragmas`），
  面板的短连接同样如此；写冲突时 SQLite 最多等待 5 秒再报 `database is locked`，
  不会立即失败；
- 新建是单条 `INSERT` 加之前的只读校验，事务窗口很短；排序/生命周期写入是独立
  短事务；
- 验证方式：Rust 单测确认 `open` 后 `PRAGMA busy_timeout` 返回 5000（见测试）；
  真机并发验证（面板与应用同时操作）留给装机验收，不在本批（本批不装机）。

## 接口

JNI 符号（公共边界，需过 `check-native.sh` 的 JNI 符号检查）：

```text
Java_com_cxincx_rstar_QuickEntry_nativeCreateGroup
Java_com_cxincx_rstar_QuickEntry_nativeCreateCategory
```

Java 调用方（`AutoPanel` / `AutoPanelCategoryPicker`）只依赖
`QuickEntry.nativeCreateGroup` / `nativeCreateCategory` 与
`QuickEntry.CAT_ERR_*` 常量；UI 接线不在本批允许路径内。

## 边界

- 不改 `RstarAccessibilityService.java`（行数只减不增）、不改 `AutoPanel*.kt`
  （另一条线在做）、不改 schema / DTO / CSV / 备份格式 / 包名。
- JNI 符号是公共边界：新增后必须重编双 ABI `.so`、刷新
  `scripts/native-artifacts.lock`，并在真机验收时确认启动与面板不因符号缺失崩溃。
- 面板写入不新增业务校验口径：空名/重名/父组存在性由 Rust 统一判断。

## 迁移

无数据迁移。已有分类与排序字段不变；面板新建的分类与主应用新建完全同构。

## 测试

- `api.rs` 单测：新建一级/二级的返回值、同名拒绝（trim、跨组同类型）、队尾
  排序（含 `move_category` 后的 `common_sort` 回归）。
- storage 单测覆盖查重辅助与重排（ADR-0072）。
- 定向验收：`cargo test -p rstar-storage -p rstar-bridge`、
  `cargo clippy -p rstar-bridge -p rstar-storage --all-targets -- -D warnings`、
  `bash scripts/check-native.sh`（NDK 可用时校验 JNI 符号与 16 KB 对齐）。
- 真机（装机验收另行安排）：面板新建后列表立即出现并选中；新建重名/空名提示；
  与应用同时写库不出现 `database is locked` 弹错。
- 测试只用合成数据。

## 回滚

- 代码层：删除 `QuickEntry` 的两个 native 方法与 `auto_jni.rs` 的两个导出，面板
  回到「不能新建」；`insert_*_on` 的 `pub(crate)` 可一并收回。
- 数据层：面板建出的分类就是普通分类，可改名/软删；回滚不需要数据修复。
- `.so` 与 lock 成对回滚到上一版本即可恢复旧符号集。

## 备选与否决理由

- **加到 `RstarAccessibilityService.java`**：该文件行数只减不增，且新建分类不需要
  Service 实例。否决。
- **新建 `CategoryBridge.java`**：与 `QuickEntry` 职责相近、都要 `System.loadLibrary`
  和 `dbPath`，单独建类只会多一份样板；挂在 `QuickEntry` 更集中。否决（保留将来
  拆分空间）。
- **返回带文案的字符串/JSON**：跨语言契约更大、需要处理 JNI 字符串生命周期；
  现有快速记账已用整数结果码 + Java 本地化，沿用同一模式。否决。
- **新建后重新拉 `panel_json` 重建面板**：闪烁、丢滚动位置，且队尾顺序已确定，
  本地追加即可。否决。
- **面板直接写库（Kotlin 内建 SQLite 连接）**：违背「Dart/原生都不直接写 SQL、
  一切经 Rust」的架构边界。否决。
