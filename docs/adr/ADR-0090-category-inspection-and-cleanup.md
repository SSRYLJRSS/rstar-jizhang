# ADR-0090：分类检查、重复清理与默认分类去重

- 状态：**已批准 / 生效（owner 2026-12-21 明确批准 C 级 74-1；owner 2026 批准 Q3 方案 A 检查分类体验修订）**
- 日期：2026-12-21（基线 `origin/main` @ `4e3a0572cec673b178b0e1aaa8ef0abf69cae47d`）
- 关联：[ADR-0072](ADR-0072-category-reorder.md)（分类排序与同类型查重）、[ADR-0077](ADR-0077-multi-currency-ledger.md)（多币种账本写门与 `FX_ERR:`）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（Bridge 契约与机器错误前缀）
- 范围：分类检查共享归属/有效类型解析、`inspect_categories` 只读检查报告（含关联账单笔数与子类预览）、`soft_delete_category_items` IMMEDIATE 批量软删、默认种子与复制分类不变量、分类页三点菜单与检查结果 Sheet（懒加载、智能保留、明细展示）。不改 schema、备份格式、CSV 列、`details`/预算/统计口径，不调用 `purge`，不做物理删除，不自动清理存量库。

## 背景

1. 默认种子包含 14 个一级组、168 个二级分类；同一 `detail_type` 内名称唯一且非空，但跨类型存在 4 对同名二级分类（`漏记款`、`保险`、`基金`、`股票`）。分类查重与解析一直按 `book_id + detail_type` 作用域，跨类型同名合法，不能误删。
2. 数据库没有分类名称唯一约束；旧版本、恢复包、手工改库或禁用外键写入可能带入同类型重名、空白/视觉空白名称、父组不存在/已软删的孤儿分类，以及分类 `book_id`/`detail_type` 与父组不一致的归属异常。纯 Dart 读取 `listCategoryTree` 看不到已删父组、不存在父组与存储归属差异。
3. 现有单条软删不带跨存储账本的批量原子校验；检查与批量删除若各自解释归属，易出现「检查归父组账本、删除按自身」的错位或部分成功。需要共享 resolver 与单事务整批回滚。

## 决策

### 1. 共享 scope resolver 与问题规则

`crates/rstar-storage/src/repo/category.rs` 新增 `resolve_category_scope(node_kind, stored_book_id, stored_detail_type, parent)`，检查与批量删除共用：

- **一级组**：`scope_book_id = row.book_id`，`effective_detail_type = row.detail_type`，无父组。
- **二级分类，父组行存在（无论 live 或已软删）**：`scope_book_id = parent.book_id`，`effective_detail_type = parent.detail_type`；同时保留 `stored_book_id = category.book_id`、`stored_detail_type = category.detail_type`。
- **二级分类，父组行不存在（孤儿）**：回退 `category.book_id` / `category.detail_type` 作为 scope 与有效类型。

问题以枚举集合 `issues: Vec<i64>` 表示（非位掩码，升序不重复）：

| 值 | 常量 | 含义 | key |
|---:|---|---|---|
| 1 | `dup_group` | 同 `scope_book_id + effective_detail_type` 下 live 一级组 `trim(name)` 相同且非空 | 重复组内 live 节点生成 |
| 2 | `dup_category` | 仅 `parent_exists && !parent_deleted` 时，同 `scope_book_id + effective_detail_type` 下 live 二级分类 `trim(name)` 相同且非空（跨组也算） | 重复分类内 live 节点生成 |
| 3 | `blank_like` | 名称仅由 Unicode 空白（含 U+3000、NBSP 等）或零宽字符 U+200B/U+200C/U+200D/U+FEFF 组成 | 恒为 `null` |
| 4 | `orphan_missing` | live 二级分类的父组行不存在 | 恒为 `null` |
| 5 | `orphan_deleted` | live 二级分类的父组行已软删 | 恒为 `null` |
| 6 | `book_mismatch` | 父组行存在且 `category.book_id != parent.book_id` | 仅可与其他规则同时出现 |
| 7 | `type_mismatch` | 父组行存在且 `category.detail_type != parent.detail_type` | 仅可与其他规则同时出现 |

语义边界：

- 仅首尾空白、`trim(name)` 非空且不重名的节点不报、不删、不提示；可见文本中间夹零宽字符不归一化、不单独报。重名比较严格按 `trim(name)` 整串相等且非空，不归一化零宽字符；空白名称即使同时命中重名，`duplicate_group_key` 仍为 `null`，不进入重复聚类。
- 孤儿（`issues` 含 4/5）即使与 live 兄弟同名也不参与 `dup_category`，不生成 `duplicate_group_key`，不进入重复聚类；只按异常项展示。
- 跨 `detail_type` 同名合法；空一级组不报错。
- 每个节点最多一条 DTO，多问题合并到同一 `issues` 列表。
- `duplicate_group_key`（仅存在重复且非空白时非空）格式固定为：
  - 一级组：`group:<scope_book_id>:<effective_detail_type>:<percentEncode(trim(name))>`
  - 二级分类：`cat:<scope_book_id>:<effective_detail_type>:<percentEncode(trim(name))>`
  - 名称编码与 Dart `Uri.encodeComponent` 等价，仅保留 unreserved `A-Za-z0-9-_.!~*'()`，其余 UTF-8 字节大写 `%XX`；仅做整串等值比较，不解析回名称。
- `descendant_live_count`：一级组为其下 live 二级分类数；二级分类为 0。
- `used_detail_count`：关联的未软删明细笔数（`details.deleted = 0`）。二级分类为自身 `details.category_id` 引用数；一级组为其全部 live 子分类引用数之和（已软删明细不计，已软删子分类不计入组）。只读事务内用单条 `SELECT category_id, COUNT(*) FROM details WHERE category_id IS NOT NULL AND deleted = 0 GROUP BY category_id` 加载（走 `idx_details_category`），不逐节点查询；批量删除的二次校验不依赖该展示字段，传空映射避免写事务内重复统计。
- `sample_children`：仅一级组非空，为其前 3 个 live 子分类原始名称（按分类 id 升序，来自既有 `live_children_by_group` 结果，零额外 SQL）；二级分类为空列表。名称保持库内原值（不 trim、不截断），仅用于展示预览。
- `deletable`：`scope_writable && node live && 节点自身 stored_book_id == scope_book_id`；一级组还要求其全部 live 子分类 `stored_book_id == scope_book_id`（已 `deleted=1` 的子分类不参与级联、不校验、不改写）。

### 2. Bridge 检查 API 与只读报告

公开签名与 DTO 形状固定为：

```rust
pub fn inspect_categories(scope_book_id: i64) -> Result<CategoryCheckReportDto, BridgeError>;

pub struct CategoryCheckReportDto {
    pub scope_book_id: i64,
    pub scope_writable: bool,
    pub nodes: Vec<CategoryCheckNodeDto>,
}

pub struct CategoryCheckNodeDto {
    pub node_kind: i64,             // 0=一级组, 1=二级分类
    pub id: i64,
    pub name: String,
    pub stored_book_id: i64,
    pub stored_detail_type: i64,
    pub scope_book_id: i64,
    pub effective_detail_type: i64,
    pub parent_group_id: i64,       // 一级组为 0
    pub parent_group_name: String,
    pub parent_exists: bool,
    pub parent_deleted: bool,
    pub issues: Vec<i64>,
    pub duplicate_group_key: Option<String>,
    pub descendant_live_count: i64,
    pub used_detail_count: i64,     // 未软删明细引用数；一级组为其 live 子分类合计
    pub sample_children: Vec<String>, // 一级组前 3 个 live 子分类原始名；二级分类为空
    pub deletable: bool,
}
```

- 只返回 `issues` 非空的 live 节点；健康账本返回空 `nodes`。按 `(effective_detail_type, node_kind, trim(name), id)` 稳定排序。
- 新增字段均为只读派生数据，不写回分类表、不改 `details`/预算/统计口径；软删明细与软删子分类不计入。
- 单个只读事务快照内完成全部读取；写入侧并发提交不会让报告读到分类/父组半态。
- `scope_book_id` 对应账本已删（`book_deleted`）或旧非 RMB 待审计（`legacy_audit_pending`）时不报错，返回只读报告：`scope_writable = false`，全部节点 `deletable = false`；仅账本行不存在（`book_not_found`）使 `inspect_categories` 返回 `FX_ERR:book_not_found:`。

### 3. Bridge 批量软删 API 与事务契约

```rust
pub fn soft_delete_category_items(
    request: CategoryCleanupRequestDto,
) -> Result<CategoryCleanupResultDto, BridgeError>;

pub struct CategoryCleanupRequestDto {
    pub scope_book_id: i64,
    pub group_ids: Vec<i64>,
    pub category_ids: Vec<i64>,
}

pub struct CategoryCleanupResultDto {
    pub affected_group_ids: Vec<i64>,
    pub affected_category_ids: Vec<i64>, // 含组级联子分类，去重升序
    pub affected_groups: i64,
    pub affected_categories: i64,
}
```

严格契约：

1. 同一列表内重复 id 先去重；两类列表去重后均为空时直接返回零结果，不报错、不开事务、不调写门。
2. 先过统一连接/恢复门/待迁移闸门与事务外 `ensure_book_writable(conn, request.scope_book_id)`；scope 账本已删或 legacy-audit 时整批拒绝并保留 `book_deleted`/`legacy_audit_pending` 错误码（Dart 映射为 `categoryCheckStorageReadonly`），零写入。
3. 取得单个 `IMMEDIATE` 写锁后、任何 UPDATE 之前，在同一事务内重新执行完整写门 `ensure_book_writable`（书存在/未软删、`legacy_audit`、`currency_id != 0 && currency_audit == 1` 的旧非 RMB 待审计只读等全部只读条件）；事务外写门通过后若被并发改为只读态，仍在写前以既有稳定码拒绝并回滚零写入。随后把实际 `scope_writable` 传给与 `inspect_categories` 同一套规则（同一 resolver 与问题判定函数）重算全部 live 节点当前状态，并二次校验显式选中的 live 组/分类及组级联的全部 live 子分类：选中节点必须仍存在 issue 且 `deletable == true`，统一 resolver 后 `scope_book_id == request.scope_book_id`、未软删，且所有将被改动行的 `stored_book_id == request.scope_book_id`。任一不满足（放错列表、不存在、已删、跨账本/类型、检查后并发改名/换父组/软删/跨账本修改导致当前不再命中问题或不可删）整批回滚并返回稳定可重检错误码 `CATEGORY_CHECK_ERR:stale:`，不部分删除；Dart 按稳定码映射本地化「重新检查」提示，不展示内部码或诊断串。
4. 一级组软删前先执行固定级联 SQL：`UPDATE categories SET deleted = 1 WHERE group_id = ?1 AND deleted = 0`，只动 live 子分类；不复用既有单条 `soft_delete_group` 的无过滤级联 SQL，不改其语义。已 `deleted=1` 且存储于其它账本 A 的子分类不被读取、校验、触碰或阻塞。
5. 写入只置 `deleted=1`；不调用 `purge`、不物理删除、不改 `details`/预算/统计口径；组与子分类同时选中时结果去重；所有被删行均存储于 `scope_book_id`，回收站归属当前账本。`restore_group` 既有语义不变（不级联恢复子分类），确认文案明确分别恢复。
6. 跨存储账本 `book_mismatch` 节点只展示、不可删除：`deletable=false`，UI 固定文案 `categoryCheckBookMismatchManual`；强行提交整批拒绝并回滚。

### 4. 默认种子与复制分类

- 默认种子不变（14 组 / 168 项）；新增不变量测试锁定同类型名称唯一且非空、无首尾空白，跨类型 `保险`/`基金`/`漏记款`/`股票` 4 对同名仍合法且不产生重复聚类 key。
- `copyCategories` 维持 trim 去重、来源/目标跨组 first-wins、空白/全角/NBSP 跳过、空白组只累计子分类数而不计组本身；目标已有历史重复不清理也不新增第三份，重复复制幂等。
- 不自动清理存量库；用户主动「检查分类」查看问题并自选删除。

### 5. 分类页 UI 与 l10n

- 顶栏三点菜单保持 `categories.groupMenu`，移除整体 `enabled`，改逐项启用：`检查分类` 始终可用；`重命名大类`/`删除` 仅选中 live 一级组时启用且删除用破坏色。「检查分类」在页面初始信息未就绪时先尝试取得当前账本再打开 Sheet，取不到时显示本地化可重试提示，不保留静默空操作。
- 检查结果 Sheet（`CategoryCheckSheet`，PickerSheet `scrollable:false` 固定底栏）：
  - 顶栏标题「检查分类」+ 重新检查按钮 + 返回关闭；作用域说明「当前账本 · 全部类型」。
  - 按 `effective_detail_type` 筛选并显示节点数；汇总「涉及 N 个节点，共 M 项问题」；切换筛选保留全局已选，底部按 `(node_kind,id)` 唯一计数。
  - 智能保留仅在 Sheet 内存态，默认「保留内容最多」，可切「保留最早」「保留最新」；每个重复聚类按策略选 1 个建议保留项：「保留内容最多」先比 `used_detail_count` 降序、再比 `descendant_live_count` 降序、仍平手取 id 较小；「保留最早」取 id 最小；「保留最新」取 id 最大。加载/重检/切换策略时重算保留项并重置默认选择：重复簇内可删的非保留项默认勾选，建议保留项与异常项不勾选，只读 scope 不勾选。
  - 每行展示绿色「建议保留」或被勾选时的红色「待清理」徽标；非保留项提供轻按钮「设为保留」：新保留项取消勾选，旧保留项若可删则加入选择。手动勾选某组保留项致整组全勾时，组顶部显示橙色警告「该组无保留项，将全部软删」。
  - 「全选待删」只勾当前筛选下可删的非保留项，并取消当前筛选下可见的保留项，保留其它筛选下的选择；「清空」保持清空全部选择。只读 scope 下保留徽标仍展示，但不允许勾选、设为保留或删除。
  - 每个节点一行一个 Checkbox；勾选行以整行合并 Semantics 提供「节点名 + 建议保留（若生效）+ 连带/子类预览 + 所属大类 + 关联账单笔数 + 相对创建时间 + 问题标签 + 选中状态」标签，不可删除时附带原因（跨账本归属异常/含跨本子分类/存储账本只读），整行可点不拆出无标签焦点；`duplicate_group_key != null` 进入重复聚类卡（按类型 + 名称标题），其余进异常项卡；孤儿/空白不进重复聚类。卡片内展示「关联 N 笔账单」、一级组「连带 N 个二级分类 / 含：前 3 个子类名（多出的加 等）」、二级分类「所属大类：XX」、簇内按 id 相对标注「创建较早」「创建较新」（中间节点不标）；重复聚类卡不再展示冗余的「与另 X 项重名」芯片（聚类标题已说明重名，Semantics 仍保留 issue 名称）。正文（作用域/筛选/策略/汇总/操作/列表）在同一滚动区内，列表用 `ListView.builder` 懒加载，聚类/异常分组与类型计数缓存并在加载或切筛选时重算，单选只更新选择集合；320dp + 2.0x 中英文不溢出。
  - `scope_writable=false` 顶部显示 `categoryCheckStorageReadonly`（`存储账本只读/已删除` / `Book storage is read-only or deleted`）横幅，全部 Checkbox 禁用/不可勾选，全选、清空、删除按钮禁用，不发起删除请求。
  - `deletable=false` 不提供可勾选 Checkbox；`book_mismatch` 行固定中文「跨账本归属异常：需手工/专项迁移修复，不在本卡删除」/英文 `Cross-book ownership mismatch: repair manually or via a migration task; not deleted here`；含跨存储 live 子分类的一级组显示不可删说明。
  - 删除按钮在已选 0 或只读 scope 时禁用；二次确认标题「删除所选分类？」，正文包含 X 组 / Y 分类 / 其中 Z 个组级联、历史明细保留、同账本回收站分别恢复、孤儿恢复后可能仍不可见、跨账本归属异常不参与本批，并新增保留汇总行「将保留 X 个、软删 Y 个重复项（含级联子类 Z 个）、历史账单不受影响」：保留数为重复聚类中不会被显式或级联软删的节点数，软删数为受影响的一级组数与二级分类数之和（含级联子分类），Z 为组级联数。
  - 取消确认不调用 API；失败内联显示并保留选择与列表（`FX_ERR:book_deleted:` / `FX_ERR:legacy_audit_pending:` 映射只读提示，`CATEGORY_CHECK_ERR:stale:` 映射重新检查提示）；成功后留在层内刷新报告并提示「已删除 X 个分类，剩余 Y 项问题」，不立即调用 `onDeleted`；记录本次打开后发生过删除，仅当 Sheet 关闭（`dispose`）时触发一次 `onDeleted` 重载分类页树/样式/选中组；若关闭时仍有加载在途，等该加载完成后再通知，避免与 Sheet 刷新并发读写 SQLite。
- l10n 集中 `app/lib/src/l10n.dart`（接口 + 中英实现），新增 `categoryCheck*`、`clearSelection` 等 key（含策略、保留/待清理徽标、设为保留、0 保留警告、保留汇总、关联账单笔数、子类预览、相对创建时间）；英文不引入术语禁用词。不新增 Rust 依赖或 schema。

### 6. FRB、双 ABI 与验收

- 重新执行 FRB 2.13.0 codegen，更新 Rust `crates/rstar-bridge/src/frb_generated.*` 与 Dart `app/lib/src/rust/{api,frb_generated,frb_generated.io,frb_generated.web}.dart`；禁止手改生成物。
- 重新编译 arm64-v8a / x86_64 `librstar_bridge.so`，复制到 `app/android/app/src/main/jniLibs/{arm64-v8a,x86_64}/`，同步刷新 `scripts/native-artifacts.lock` 并通过 `scripts/check-native.sh`。
- 新增 Rust storage/bridge 合成数据测试覆盖：共享 resolver、种子不变量、空白/全角/NBSP/零宽、孤儿缺失/已删、跨账本/类型不一致、重复聚类 key 编码、只读 scope 报告、单读快照并发、关联明细笔数与子类预览字段（软删明细/已删子分类排除、组合计、前 3 子类采样、同簇重复分类自身计数）、空选择零结果、IMMEDIATE 事务与二次校验整批回滚（同作用域改名/换父组/软删/跨账本、稳定码 `CATEGORY_CHECK_ERR:stale:`）、事务外写门通过后写锁取得前第二连接改为 `legacy_audit_pending` 的完整写门零写入回归、跨账本禁止、组级联只动 `deleted=0`、`details`/预算/模板/周期/自动规则/统计接口不变、恢复组不级联恢复。
- 新增 Dart 测试覆盖：复制分类历史重复/空白不变量、菜单始终可用与逐项禁用、初始加载中/加载失败点击检查分类可重试、Sheet 加载/空/错误重试、筛选计数/全选待删/清空/切换保留、多问题单节点、跨账本不可选、只读禁用、取消无写入、确认文案（含保留/软删/级联汇总）与级联去重、智能保留三策略与切换重置、设为保留互换、0 保留警告、关联账单/子类预览/所属大类/相对创建时间展示与冗余重名芯片移除、93 节点大列表懒加载、删除成功刷新且关闭时 `onDeleted` 仅通知一次、失败保留与只读/可重检错误映射、真实 320dp 视口 + 2.0x 中英文及确认弹窗无溢出、勾选行整行 Semantics 标签、l10n 中英齐全与固定文案。
- 自动化验收：Rust workspace 测试、`flutter analyze`、`flutter test`、`bash scripts/gate.sh` 全绿；结果见提交与门禁日志。真机/模拟器实测未在本卡环境执行，不在此伪造真机结论。

## 影响（迁移、兼容、测试）

- 新增 Bridge 公开函数/DTO 与 FRB 生成物，属公共边界扩展；调用方仅新增分类页入口与 Sheet，不移除或改变既有 API/DTO。
- 不改 schema/备份格式/CSV 列/包名/JNI 符号；不新增依赖。
- 既有 `soft_delete_group`/`soft_delete_category`/`restore_group` 语义保持；批量接口独立实现，不调用 `purge`。
- 旧库脏数据保持原样直至用户主动检查并选择删除；删除后的软删行可在当前账本回收站通过既有恢复入口查看，组与子分类需分别恢复。

## 备选与否决理由

- **只做 Dart 浅检查或逐条单删**：无法发现父组已删/不存在、存储归属不一致，也无跨行原子保证；否决。
- **自动启动清理或自动去重**：会误删用户自定义同名/空组，扩大行为面与打扰；否决。
- **在检查阶段或批量删除阶段自动改写 `book_id`/`detail_type` 修复归属**：属数据迁移语义，超出本卡；仅展示 `book_mismatch` 并要求手工/专项迁移，否决自动改写。
- **把孤儿并入重名聚类**：与 `category_name_exists`/`resolve_category` 的 live 父组口径不一致，会误导用户删除；否决。
- **使用 `with_writable_book_on` 的 DEFERRED 事务**：并发写入下可能升级写锁失败或产生竞态；批量删除必须使用 `IMMEDIATE` 事务并二次校验，否决 DEFERRED。
- **组级联复用既有单删 SQL（无 `deleted=0` 过滤）**：会误更新存储于其它账本且已软删的子分类行；否决，固定 `WHERE group_id = ?1 AND deleted = 0`。
