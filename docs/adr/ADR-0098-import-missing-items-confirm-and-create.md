# ADR-0098：导入预检缺失项确认后自动新建（账户/分类/成员）

- 状态：已接受（Accepted，owner 2026-12-22 拍板 Q2 选项 A：导入预检列出缺失项，用户逐项「映射到现有 / 按默认属性新建」，确认后同一事务先建后导、失败全撤、不静默新建、重名询问/消歧；C 级公共契约）
- 日期：2026-12-22
- 基线：`F:/vibecode/jizhang/rust-rewrite` main @ `ce80198`（`ce80198a7f77c07db9365acb57d8563e44da9fc7`；早期复核基线为 `cd2e578` / `345b7b9`，`345b7b9..ce80198` 的改动未触及本 ADR 引用的 Storage/Bridge 相关文件与行号；转换 Skill/门禁按检查项与章节名引用）
- 关联：`ADR-0077`（单账本主币/账户币种约束）、`ADR-0026`（期初余额基线）、`ADR-0088`（18 列标准单表与整单原子）、`ADR-0092`（图文包 v1）、`ADR-0094`（Item 89 统一面板）、[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 行角色/行键）、[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)（坏行跳过）、[ADR-0097](ADR-0097-account-init-package.md)（账户初始化包）

## 结论（日常语言）

- 导入前先预检：如果目标账本里还缺文件里用到的账户、对方账户、分类（大类/小类）或借贷成员，预检页把缺项按名称列出来，并显示「将导入到：<当前账本名>」；**确认前不写库**。
- 用户对每个缺项选择「映射到现有」或「按默认属性新建」（可改默认类型/图标/分类归属）；有重名时列出候选让用户明确选择，不猜、不静默新建；没做选择就默认整张拒绝。
- 确认后，新建的账户/分类/成员和导入明细在**同一个事务**里先建后导，任何一步失败全部回滚，不留半个账户或半批明细。
- 预检顺手列出但**不自动新建币种**：未知币种只能映射到现有币种，或先在币种管理补建后重新预检（避免猜小数位/汇率，遵守 ADR-0077）。
- 撤销导入批次只撤销本批写入的明细；本次新建的账户/分类/成员保留（不会半状态，也不删除用户可能已改名/在用的项），可到对应管理页手工删除；本 ADR 不新增一键「撤销建项」。
- **坏行跳过属于 Q4 的另一份 ADR（[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)），不在本 ADR 混入**；本 ADR 只解决「缺项可经用户确认后建项/映射」这一件事。

## 背景（现状事实）

1. **现行 v1 标准导入零新建、缺项即拒**：标准 18 列 CSV/XLSX（`standard-ledger-v1`）只带名称，账户/大类/小类/成员必须已在目标账本存在，否则逐行报 `account_not_found`/`target_account_not_found`/`group_not_found`/`category_not_found`/`member_not_found`，任一行错即整单拒绝零写入（`docs/import/standard-ledger-v1.md:75-78`；`crates/rstar-storage/src/tabular_import.rs:570-661`、`:705-717`、`:1024-1040`、`:1064-1067`；`crates/rstar-bridge/src/api.rs:6320-6340`）。
2. **查找口径**：导入查找缓存只读当前 `book_id` 的存活（`deleted=0`）行，名称 `trim` 后按精确名字匹配；同名存活多条记为 `Duplicate` → `group_ambiguous`/`category_ambiguous`/`account_ambiguous`/`target_account_ambiguous`/`member_ambiguous`，缺失记为 `None` → `*_not_found`（`tabular_import.rs:413-473`、`:574-611`、`:620-653`、`:705-717`）。软删行不参与匹配。
3. **现有创建入口与约束**（可复用其校验/默认值口径，但当前都不在导入事务内）：
   - 账户：`save_account_full_on` 校验名称非空、类型 0..7、账单日/还款日 0 或 1..31、图标 ≤64 字符、账户币种必须等于账本主币（否则 `FX_ERR:currency_invalid`）；新建写 `balance_cents = opening_balance_cents = initial_balance_cents`、`currency_id = book.currency_id`、按 `kind` 归一额度、`sort` 接队尾、`repay_day_type=Some(0)` 等默认（`crates/rstar-bridge/src/api_impl/account.rs:209-399`，关键 `:213-244`、`:272-273`、`:357-396`）。**它不检查同名**，所以库内允许同名存活账户，导入才会报 `account_ambiguous`。
   - 大类/小类：`insert_group_on` 拒绝同一 `book_id + detail_type` 下重名存活组（`CATEGORY_NAME_DUPLICATE`），`sort` 接队尾（`crates/rstar-bridge/src/api_impl/category.rs:154-184`）；`insert_category_on` 拒绝同一 `book_id + detail_type`（跨组）下重名存活小类，`sort`/`common_sort` 接队尾（`:195-231`）。`type_groups`/`categories` 只有大类→小类两级（`crates/rstar-storage/src/schema.rs:40-65`）。
   - 成员：`insert_member_on` 只校验名称非空，插入 `is_default=false` 等默认，**不查重**（`crates/rstar-bridge/src/api_impl/member.rs:211-231`）；同名成员靠导入 `member_ambiguous` 暴露。
   - 币种：导入按代码/名称查现有 `currencies`，同码/同名多条报 `currency_ambiguous`，找不到报 `csv_currency_unknown`（`tabular_import.rs:487-498`、`:760-805`）；外币快照行必须给出币种、原币金额与汇率（`:775-800`）。
4. **默认数据与新账本差异**：
   - 空库首启默认账本（`books.id=1`「日常账本」）种子有 **1 个「现金」账户、14 个大类/168 个小类、6 个成员**（`crates/rstar-storage/src/seed.rs:1178-1241`；断言 `:1255-1312`）。
   - UI 新建账本走 `insert_book_on`（`crates/rstar-bridge/src/api_impl/book.rs:258-307`），只插 `books` 行并切换当前账本，**不补种：0 账户、0 分类、0 成员**（`app/lib/src/pages/books/book_form_sheet.dart:243-255`）。所以新建账本导入标准表第一行就因缺账户/分类/成员整单拒；首启默认账本也常缺第三方来源的账户名/分类/成员。本 ADR **不改** `insert_book_on`、不自动补种，只在用户确认后按导入文件实际引用的缺项建项。
5. **事务与重算/撤销现状**：导入经 bridge 写门（`crates/rstar-bridge/src/api_impl/backup.rs:1016-1063`）调用 Storage 预校验 + 单事务应用（`tabular_import.rs:1043-1127`）；应用时写批次、逐行插入明细、收集 `account_id`/`target_account_id` 受影响账户并在末尾 `recalc_balance`、写文件指纹（`:1068-1118`）。余额 = `opening_balance_cents` + 明细净额（`crates/rstar-storage/src/repo/account.rs:616-637`）。撤销 `undo_import_batch` 按 `import_batch_id` 软删明细/派生行、置批次 `status=2, deleted=1`、重算相关账户（`crates/rstar-storage/src/csvio.rs:443-527`）；`import_batches` 无「本批新建项」字段（`crates/rstar-storage/src/migrate.rs:321-331`）。
6. **报告现状**：`ImportReportDto` 8 字段 `total/imported/skipped/batch_id/issues` + 3 个遗留计数恒 0（`crates/rstar-bridge/src/api.rs:5663-5693`）；`RowIssue { line, code, reason }` 最多 200 条、reason 为脱敏短句（`tabular_import.rs:64-106`）。游标/JSON 报告不进外部服务。

## 决策

### 1. 范围、默认行为与与 Q4 的边界

1. **本 ADR 覆盖格式**：标准单表 CSV/XLSX（v1 与 v2，v2 见[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md)）。**图文包**（`photo-package-v1`/v2）在本 ADR 仍保持整包拒绝/缺项零新建，不自动建项；若将来要支持另立/扩展 ADR。
2. **本 ADR 可自动新建的实体**：仅 `account`（含 `账户` 与 `对方账户` 列）、`group`（大类）、`category`（小类）、`member`（借贷对方成员）四类；**币种不做自动新建**（缺失/重名币种列为 `missing_items` 中的阻塞项，用户只能映射到现有币种、到币种管理页补建，或在源文件/转换 Skill 中改成已有币种；不得猜小数位/汇率，遵守 ADR-0077）。
3. **默认行为不变**：现有 `import_csv`/`import_xlsx` 签名、行为、`ImportReportDto` 字段、错误码与整单零新建保持不变；v1 规范字节不变（`docs/import/standard-ledger-v1.md` 冻结）。只有调用新预检/确认入口并提交完整选择时才建项与导入；**不调用确认接口、或缺项未全部处理、或确认列表为空且有缺项 → 整单拒绝、零写库**。
4. **不静默新建/不猜**：预检只读；任何缺项必须由用户在确认请求中逐项显式给出 `map_existing` 或 `create`；不得按名字模糊匹配、按行自动建、或给未确认的缺项补默认；同一缺项键只能有一条选择。
5. **与 Q4（坏行跳过，ADR-0096）独立及 Q2/Q4 优先级（定死）**：[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) 只处理「因行级错误（坏日期/坏金额/未知枚举等）需用户确认跳过」的行；本 ADR 只处理「其余字段合法、仅因当前账本缺账户/分类/成员而无法落库」的行。两合同互不混入、优先级如下：
   - **行含任一 Q4 行级错误**（坏日期/坏金额/未知枚举等）→ **整行归 Q4**，计入 `invalid_rows`/`issues`，即使同时缺账户/分类/成员也**不进入 `needs_mapping_rows`/`missing_items`**、不要求 resolution；用户只能按 Q4 跳过该行（或改源重新预检）或按默认整单拒；
   - **必跳整组优先（组级坏，定死）**：凡属于 `groups.has_invalid_line=true` 的退款组/组合组内**全部行**——无论自身是 Q4 坏行、无错误行还是仅缺 Q2 项者——**统一计入 `invalid_rows`（组级坏），不计入 `valid_rows`/`needs_mapping_rows`**；其缺项不列 `missing_items`、不要求 resolution、不触发建项，必须按[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) 随整组列入 `skipped_lines`（提交响应 `issues` 对非坏成员报 `skip_group_member`）；**退款父单不得填 `组合组键`（退款组与组合组不重叠，违者 `v2_combo_invalid` 整单拒，见[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) §3.6）**；
   - **不属于必跳整组的纯 Q2 缺项行**（其余字段合法、仅缺账户/分类/成员/币种）→ 计入 `needs_mapping_rows`；**不计入 `invalid_rows`、不进入 Q4 `issues`、不能被列入 Q4 `skipped_lines`**（列入即 `skip_line_not_invalid` 或 `missing_item_unresolved` 零写入）；**显式例外**：仅缺 Q2 项但落在 `has_invalid_line=true` 整组内的成员必须随整组列入 `skipped_lines`（整组规则优先，不报 `skip_line_not_invalid`），归入 `invalid_rows` 且不进 `missing_items`/不要求 resolution/不触发建项；
   - **引用组闭合（v2）**：退款组/组合组内任一成员有 Q4 错误（`groups.has_invalid_line=true`，必跳整组）时整组必须按[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) 整组跳过（`skip_group_incomplete` 拒部分选择）；**该整组全部成员（含无错误行与仅缺 Q2 项者）统一计入 `invalid_rows`，不进 `missing_items`、不要求 resolution、不触发建项、不计入 `imported`**；预检 `groups` 返回组关系；合法文件内两组互不重叠；
   - **跳过行不触发建项、其缺项不要求 resolution**；`missing_items` **只按未被跳过（含不属必跳整组）且无 Q4 错误的有效行计算**；
   - **计数守恒（定死）**：**`total = valid_rows + needs_mapping_rows + invalid_rows`**；`valid_rows` 不含缺项行与坏行、也不含必跳整组任何成员；`needs_mapping_rows` 不含必跳整组任何成员；`invalid_rows` = Q4 行级错误（含混合行）+ 必跳整组全部成员（组级坏）；混合行只计 `invalid_rows`；`no_valid_rows` 条件见 §3.1/§3.2（**② 只统计不属于必跳整组的 `needs_mapping_rows`**；纯 Q2 文件在 `import_commit_with_plan` 完整 resolution 下允许导入不误判；实际重算 `imported==0` 拒）；
   - 同一确认流程可同时携带 Q4 的 `skipped_lines` 与 Q2 的 `item_resolutions`，但任一方校验不通过都整单零写入（见 §4）；v2 结构错误（含 `v2_combo_invalid`；该码只管导入文件结构，现有 DB 组合成员同时有 live 退款由导出预检 blocking `export_refund_combo_overlap` 拦截，属[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) §7）/业务重复冲突整单拒，不进入 Q2 缺项也不进入 Q4 跳过（[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md)/[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)）。
6. **确认页必须显示目标账本**：预检/确认页显示「**将导入到：<当前账本名>**」并要求用户确认；确认前零写库；目标账本始终是当前账本（`current_book_id`/写门解析），不支持跨账本合并。

### 2. 查找/重名/两级分类/币种规则

1. **匹配键与规范化**：名称统一 `trim`（去首尾空白）；空名称或全空白视为对应原错误码（`account_required` 等）不进入建项；匹配只看当前 `book_id` 存活（`deleted=0`）行，与现有导入查找缓存一致（`tabular_import.rs:413-473`）。小类匹配沿用父组+名（`(group_id, trim(name))`，`tabular_import.rs:447-458,581-589`）：父组下找不到但同 `book_id+detail_type` 跨组存在同名小类时，列入 `missing_items` 并标 `name_conflict=true`（不能按默认同名新建，只能映射父组匹配项或改用不同 `create_name`，见 §2.3）。
2. **唯一匹配复用、缺失列出、重名阻塞**：
   - 当前账本恰好 1 条同名存活项 → 不是缺项，自动复用该 id，不新建、不改属性（已存在账户的期初/余额/其它属性不变）。
   - 0 条匹配 → 列入 `missing_items`（`ambiguous=false`），动作只能 `map_existing`（指定一个当前账本同类现存 id，若用户想手工映射）或 `create`（按默认属性新建）。
   - ≥2 条同名存活项（账户/成员可能因既有接口不查重而出现，分类/组历史数据亦可能重名）→ 列入 `missing_items`（`ambiguous=true`），并返回当前账本内的候选 `candidates`（id/名称/类型/所属大类）；确认时必须显式 `map_existing` 选定一个候选 id，不能按名猜；若用户选择 `create`，`create_name` 必须与现有存活名不同（否则 `create_name_duplicate`）。
   - 软删同名（`deleted=1`）不匹配、不恢复；按缺失处理，可新建同名存活项（与 Q5 账户初始化包的软删语义一致）。
3. **建项键（幂等键）与小类唯一域（定死）**：缺项去重与选择匹配使用规范化上下文键；**实际创建/幂等唯一域按现有数据库约束统一**：
   - 账户：`(kind="account", trim(name))`；唯一域 `(book_id, trim(name))`（存活项，与现有导入查找/新建不重名口径一致）。
   - 大类：`(kind="group", trim(name), detail_type)`；唯一域 `(book_id, detail_type, trim(name))`（现有 `insert_group_on` 按 `book_id+detail_type` 查重，`api_impl/category.rs:154-184`）。
   - **小类**：**创建幂等/唯一键统一为 `(book_id, detail_type, trim(name))`（跨父组唯一，与 `insert_category_on`/`category_name_exists(parent.book_id, parent.detail_type, &name, None)` 一致，`api_impl/category.rs:195-231`；`parent_group_name` 只是挂靠属性、不参与唯一性/幂等键）**；但**预检缺项选择键**用 `(kind="category", trim(name), detail_type, trim(parent_group_name))` 区分不同父组上下文（同一上下文多行合并一条）。**跨父组同名冲突（定死）**：同文件同 `detail_type` 下若有多个缺失小类上下文 `trim(name)` 相同但 `trim(parent_group_name)` 不同（例如「餐饮/其他」与「交通/其他」都缺「其他」），预检将每个冲突项标 `name_conflict=true` 并返回 `conflicting_parent_groups`（涉及的父组名列表）；UI 必须要求至少其中一个改选**不同的 `create_name`**（或映射到父组匹配的既有小类），不允许两者都按默认同名新建；预检/确认请求中若两个 `create` 解析出的 `(detail_type, trim(create_name))` 相同、或与当前账本存活小类（跨父组也算）同名 → 预检阶段即标冲突不可确认，服务端提交时以 `missing_item_conflict` / `create_name_duplicate` 稳定码零写入拒绝（不等到事务中途因唯一约束回滚）；为不同父组选择不同 `create_name` 后可一次成功建到各自父组。
   - 成员：`(kind="member", trim(name))`；唯一域 `(book_id, trim(name))`。
   - 选择键必须与预检缺项键一一对应；同一文件多个数据行引用同一上下文键只列一次，确认一次后所有行复用同一新建/映射 id。预检 `missing_items` 中 `name_conflict=true` 的项，确认页在用户选定不同 `create_name`/有效映射前禁用确认或提交拒 `missing_item_conflict`。
4. **两级分类与三级源**：标准表只有 `大类`/`小类` 两列（`standard-ledger-v1.md:33-52`）；第三方三级分类必须在转换 Skill 阶段由用户确认裁剪/映射成两列（[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) / Item 94），App 不凭空造第三级、不自动拆分多级字符串。若标准表里 `大类` 或 `小类` 含多级/分隔符文本，按字面名称处理：缺失时用户可把该名称建成一个大类/小类，或改源重新预检；若小类缺失，确认页允许用户选择将其挂到哪个大类下（现有或本计划新建/映射的大类，`parent_group_name` 必填且须与行 `detail_type` 一致）。大类缺失时不能先建小类；`parent_group_name` 指向的大类既不在库也未在本计划解析 → `category_parent_unresolved`。
5. **资产/默认属性（按默认属性新建）**：
   - 账户：默认 `type=0`（现金，可改为 0..7 中用户选择）、`icon=`空（可填 ≤64 字符）、`currency_id=book.currency_id`（ADR-0077：不得创建多币种账户，不接受非主币）、`opening_balance_cents=0`、`balance_cents=0`、`include_in_net=true`、`hide_type=0`、`billing_day_mode=0`、`repay_day_type=Some(0)`、信用卡额度/账单日/还款日不填（`limit/billing/repay` 无值）、`sort=队尾`（max+1），其余未提供字段与 `save_account_full_on` 新建默认一致（`api_impl/account.rs:357-396`）。**Q2 新建账户期初固定 0，不按首行金额/余额猜期初、不改已存在账户期初**；要带期初/额度/账单日/还款日/计入净资产的账户，先导 Q5 账户初始化包（[ADR-0097](ADR-0097-account-init-package.md)）或在账户页手工补，再导流水。
   - 大类：`detail_type` 取自行（仅 0..3 标准类型；同一键的 detail_type 已含在键中）、`icon`可选（≤64）、`color=None`、`sort=该类型队尾`（复用 `CategoryRepo::next_group_sort` 口径，`api_impl/category.rs:175-182`）。
   - 小类：`detail_type` 与 `group` 一致、归属到解析后的 `parent_group`（现有/viewing 新建/映射的大类 id）、`icon`可选（≤64）、`color=None`、`sort`/`common_sort=该组队尾`（复用 `insert_category_on` 口径，`:220-229`）；创建前按 `(book_id, detail_type, trim(create_name))` 全局查重（跨父组唯一）；父组只决定挂靠。
   - 成员：`is_default=false`、无头像、`deleted=false`（`api_impl/member.rs:223-229`）。
   - 所有新建项 `book_id=当前账本 id`，不能指定其它账本。
6. **不改已有项**：`map_existing` 只复用 id，不改已有账户/分类/成员的名字/类型/图标/期初/余额/归属；唯一匹配自动复用同样不改；已存在账户期初绝不重置/不重复叠加；`recalc_balance` 按公式 `opening + 明细净额` 重算（`repo/account.rs:616-637`）。

### 3. Bridge API/DTO 合同（C 级；新增预检/计划/确认字段）

1. **只读预检（与 Q4 共用入口，Q2 追加字段）**：在 [ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) 的 `import_preflight(path, now_ms, utc_offset_ms)` 返回 `ImportPreflightDto` 上**仅做加法**追加/细化：
   - `total / valid_rows / needs_mapping_rows / invalid_rows`（**计数守恒，定死**）：**`total = valid_rows + needs_mapping_rows + invalid_rows`**，每个数据行按优先级（结构错误整单拒 → 必跳整组全部成员归 `invalid_rows` → Q4 行级错误归 `invalid_rows` → 不属于必跳整组的纯 Q2 缺项归 `needs_mapping_rows` → 其余归 `valid_rows`）恰落入一类；
     - `valid_rows`：本身完全合法、无 Q4 行级错误且不需要 Q2 映射/建项、可直接写入的行数（**不含缺项行、不含坏行、也不含必跳整组内任何成员**——含无 Q4 错误且无缺项者；必跳整组成员随整组跳过并计入 `invalid_rows`，实际写入数以 `imported` 为准）；
     - `needs_mapping_rows`：**仅**无 Q4 行级错误、仅因缺项/重名项而暂时不能落库、且**不属于必跳整组（`groups.has_invalid_line=true`）**的**纯 Q2 缺项行**数；这些行不计入 `invalid_rows`、不进入 Q4 的 `issues`；行若同时含任一 Q4 行级错误则整行归 Q4，计入 `invalid_rows`/`issues`，不计入本字段、其缺项也不进 `missing_items`；**必跳整组内任何成员（含无错误行与仅缺 Q2 项者）均不计入本字段——随整组跳过并计入 `invalid_rows`，不进 `missing_items`、不要求 resolution、不触发建项（ADR-0096 §2.1/§3.3）**；
     - `invalid_rows`：Q4 行级错误（含混合错误行）的行数 **+ 属于必跳整组（`groups.has_invalid_line=true`）的全部行（无论自身有无行级错误，含无错误行与仅缺 Q2 项者；组级坏）**；无 Q2 功能时 Q4-only 基线可暂把缺项按旧码计入此处（`needs_mapping_rows=0`），**这些缺项行不属于可跳过坏行（列入 `skipped_lines` 仍拒 `skip_line_not_invalid`）**；Q2 卡合并后按本 ADR 迁移为 `needs_mapping_rows`（必跳整组成员仍直接归 `invalid_rows`），恒满足公式；
    - `missing_items: Vec<ImportMissingItemDto>`（缺项/重名项去重列表，最多 200 条；**只从当前账本+本文件内无 Q4 行级错误且不属于必跳整组（`groups.has_invalid_line=true`）的有效行计算**，混合行、跳过行与必跳整组的缺项（含无错误行与仅缺 Q2 项成员）不列入；判定基于 Q4 预检 `groups` 关系）；
   - `missing_items_truncated: bool`（唯一缺项 >200 时为 true；此时确认必拒 `too_many_missing_items`；用户需拆分文件/先手工建项/改小批）；
   - `groups: Vec<ImportRowGroupDto>`：沿用[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §2.1 的 v2 引用组关系（退款组/组合组行号与 `has_invalid_line`），Q2 用其排除必跳整组的缺项；合法文件内两组互不重叠（退款父单不得填组合组键，`v2_combo_invalid`）；v1 为空；
   - 原有 `book_id/book_name/format_version/source_sha256/duplicate_batch_id/issues/issues_truncated` 保持 Q4 语义不变（`issues_truncated` 按 `invalid_rows > 200` 计、含必跳整组非坏成员，`issues` 只列 Q4 坏行；口径与 ADR-0096 §2.1 一致）；纯缺项行的 `account_not_found`/`group_not_found`/`category_not_found`/`member_not_found`/`*_ambiguous`/`csv_currency_unknown` 等不放入 `issues`（改为 `missing_items`，避免与坏行混淆）；原有旧 `import_csv`/`import_xlsx` 仍按旧码整单拒；
   - `ImportMissingItemDto`：`kind: String`（`account`/`group`/`category`/`member`/`currency`）、`name: String`（trim 后名称，供本地 UI 显示；不写日志/外部）、`detail_type: i64`（group/category 用 0..3；account/member/currency 为 0）、`parent_group_name: String`（category 用，其余为空；作为上下文键与挂靠选择，不参与全局唯一域）、`ambiguous: bool`、`candidates: Vec<ImportEntityOptionDto>`（仅 ambiguous=true 时给出当前账本候选：`id/name/kind/detail_type/parent_group_name`）、**`name_conflict: bool`**（category 专用：同文件同 `detail_type` 下存在其它父组上下文 `trim(name)` 相同，或该名字与当前账本存活小类跨父组同名导致不能按原名新建）、**`conflicting_parent_groups: Vec<String>`**（仅 `name_conflict=true` 时列出涉及的父组名，本地预检 UI 显示用；不写日志/外部）；
   - 预检只读：不写 DB/config/批次/明细/指纹，不创建项；只返回当前账本数据，不跨账本查询。**导出前预检/导出探测不在本 ADR/DTO 内**：按[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) §7，导出由 App 内部 Rust 只读预检并沿用既有导出调用/错误返回与最小加法响应字段。
2. **确认提交（Q2 独立入口，复用同事务引擎）**：新增
   `import_commit_with_plan(path: String, now_ms: i64, utc_offset_ms: i64, allow_duplicate: Option<bool>, expected_source_sha256: String, item_resolutions: Vec<ImportItemResolutionDto>, skipped_lines: Vec<i64>) -> Result<ImportPlanCommitDto, BridgeError>`
   - 复用 Q4 的源绑定与重校验：写门/连接锁内重新读源文件、重算 SHA-256、重新完整解析校验，不信任客户端预检结论；`expected_source_sha256` 不符 → `preflight_stale` 零写入；`skipped_lines` 的语义/错误码完全沿用[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)（可为空；整组退款/组合跳过须完整，否则 `skip_group_incomplete`；跳过行不触发建项、其缺项不要求 resolution；**不属于必跳整组的**纯 Q2 缺项行不得列入 `skipped_lines`（`skip_line_not_invalid`）；**必跳整组内仅缺 Q2 项的成员必须随整组列入 `skipped_lines`、报 `skip_group_member`、不要求 resolution/不触发建项/不进 `missing_items`，并计入 `invalid_rows`（不计入 `needs_mapping_rows`）**——这是「纯 Q2 不可列 `skipped_lines`」的显式整组例外；行含任一 Q4 行级错误整行归 Q4）；
   - **`import_commit_skipping` 无 resolution 边界（定死）**：`import_commit_skipping` 无 `item_resolutions` 能力；Q2 合并后预检/重校验若发现 `needs_mapping_rows > 0`（存在未解决缺项行，无论 `valid_rows` 是否 > 0，含 `missing_items` 非空），调用 `import_commit_skipping` 必须**整单稳定拒绝 `missing_item_unresolved`**，零写入、不建批次/指纹，提示调用方改走本 ADR 的 `import_commit_with_plan(item_resolutions, skipped_lines)`；**禁止只导 `valid_rows` 而静默忽略/跳过缺项行，禁止把未解析缺项行计入 `skipped` 或 `imported`**；`imported = total - skipped` 仅在 `needs_mapping_rows == 0` 或无未解析缺项时成立；含缺项又含坏行/整组跳过的确认必须走 `import_commit_with_plan`；完整规则与 `no_valid_rows` 优先级见[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §2.2/§3.3；
   - **`no_valid_rows` 按守恒三者判定（② 只统计不属于必跳整组的 `needs_mapping_rows`，并按实际可写行重算 `imported`）**：① `valid_rows == 0 && needs_mapping_rows == 0`（`needs_mapping_rows` 不含必跳整组成员；全坏/全被整组跳过，`total == invalid_rows`）→ `no_valid_rows` 零写入；② `valid_rows == 0 && needs_mapping_rows > 0`（只统计不属于必跳整组的缺项行）且请求提交了全部 `missing_items` 的完整有效 resolution（全部 `create`/`map_existing` 校验通过）→ **允许**建项并导入（`imported = needs_mapping_rows > 0`），不误判 `no_valid_rows`；**必跳整组内仅缺 Q2 项的成员计入 `invalid_rows`（不计入 `needs_mapping_rows`），随整组跳过、不进 `missing_items`、不要求 resolution、不计入 `imported`**；若 resolution 缺失/无效则按 `missing_item_unresolved`/`missing_item_choice_invalid` 拒；③ 任一步后按实际可写行重算 `imported == 0`（含所有可写行均被跳过、或未跳缺项行均为 0）→ `no_valid_rows`，不建空批次/指纹；成功报告满足 `total = imported + skipped`（所有缺项已解析写入或整组/坏行跳过；必跳整组内缺项成员计入 `invalid_rows` 与 `skipped`、不计入 `imported`/`needs_mapping_rows`）。
   - `ImportItemResolutionDto`：`kind: String`（`account`/`group`/`category`/`member`/`currency`）、`name: String`（预检键名）、`detail_type: i64`、`parent_group_name: String`、`action: String`（`map_existing`/`create`）、`existing_id: i64`（map_existing 必填 >0；create 传 0）、`create_name: String`（create 用，空=同 `name`）、`create_account_type: i64`（account create 用，默认 0，范围 0..7）、`create_icon: String`（可选，≤64 字符）。`kind="currency"` 时只允许 `map_existing`（不能自动新建币种，遵守 ADR-0077），`existing_id` 必须指向当前库启用/未删币种，否则 `missing_item_choice_invalid`；其它非法动作同样拒 `missing_item_choice_invalid`。
   - `ImportPlanCommitDto`：`report: ImportReportDto`（沿用 Q4 的 8 字段报告语义：`total/imported/skipped/batch_id/issues` + 3 遗留计数恒 0；成功有跳过时按 Q4，无跳过则 `skipped=0`）与 `created_accounts: i64`、`created_groups: i64`、`created_categories: i64`、`created_members: i64`（本次事务内实际新建计数；复用/映射不计入）。不修改既有 `ImportReportDto` 字段、不改既有 `import_csv`/`import_xlsx` 签名/返回。
   - **确认请求必须完整**：预检 `missing_items` 中每个键必须恰有一条 resolution；缺、多、重复、键不匹配（含为混合行/跳过行/必跳整组行/未出现键提交 resolution）→ `missing_item_unresolved`；`missing_items_truncated=true` 时直接拒 `too_many_missing_items`。`map_existing` 的 `existing_id` 必须存在、未删、属于当前账本、kind/detail_type 匹配（category 还要与 `parent_group_name` 对应的父组匹配）否则 `missing_item_choice_invalid`；若原缺项为 `ambiguous=true` 且用户用 `map_existing` 未指定候选/指定了非候选 id → `missing_item_choice_invalid`/`missing_item_ambiguous`。`create` 的 key 若在建项时已唯一存在（并发/重跑，按上述唯一域：账户/成员 `book+name`；大类/小类 `book+detail_type+name`）→ 账户/大类/成员幂等复用不重复建；**小类须同时父组一致才复用，若同 `book+detail_type+trim(create_name)` 已存在但挂在不同父组 → `create_name_duplicate`（不静默改挂靠）**；若已重名存活多条 → `missing_item_ambiguous`；若 `create_name` 与当前账本同类存活项重名（账户/成员按 book+name；大类/小类按 book+detail_type+name）→ `create_name_duplicate`；**小类冲突：同文件多个 `create` 解析后 `(detail_type, trim(create_name))` 相同（跨父组）→ `missing_item_conflict` 零写入；预检已标 `name_conflict=true`，UI 必须先生成不同 `create_name` 或映射父组匹配的既有项**；分类的 `parent_group_name` 未解析/类型不符 → `category_parent_unresolved`。任何错误整单零写入（不建任何项/不写明细/批次/指纹）。
   - 错误码均新增稳定码（前缀沿用容器 `CSV_ERR:`/`XLSX_ERR:` 或统一桥错误码；实现卡锁定文案 + 中英 l10n）；既有行级码/旧接口码保持不变（[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md) §4）。
3. **报告脱敏**：`issues` 最多 200 条、`line/code/reason` 仅脱敏短句（不含整行原文、备注原文、路径、订单号、账户名）；错误文本/日志/receipt/导出提示不打印缺项名/新建名列表；`missing_items`/候选名称只在本地预检/确认 UI 响应中给用户看，不写日志、不进第三方。报告可由用户本地复制/导出。

### 4. Storage 同事务建项与回滚、幂等、重算

1. **写门与单事务**：`import_commit_with_plan` 经现有写门（`with_writable_book_resolved_gate` / 写书门，读当前账本 id）进入；在**一个数据库事务**内依次：重读源文件并核对 SHA → 完整重校验（含 Q4 跳过校验、引用组整组闭合与 Q2/Q4 优先级、`total = valid_rows + needs_mapping_rows + invalid_rows` 计数复核）→ 按用户 resolution 解析/创建/复用账户、大类、小类、成员（**创建小类前先按 `(book_id, detail_type, trim(create_name))` 全局查重并校验同批 resolution 内无同名冲突**；映射既有小类必须父组匹配）→ 校验所有行引用都能解析 → 写 `import_batches`、逐行写 `details`（**按行类别写 `from_src`：Q4/Q2 流程只对 v1/v2 普通行写 `from_src=4`，v2 退款子单/差额行按 v2 角色写 `from_src=5` 且 `detail_type` 既有规则不变；本批创建的所有行（含退款子单/差额行）一律 `import_batch_id=batch_id`；Q4/整组跳过行不写**）→ 重算所有受影响账户余额 → 写指纹 → 提交。任一步错误/注入失败立即回滚，**零新账户/零新大类/零新小类/零新成员/零明细/零批次/零指纹**，已有项/已有明细保持不变。旧 `import_csv`/`import_xlsx` 仍走原整单拒零新建路径。
2. **建项顺序与引用**：先解析/创建大类，再创建/解析小类（`parent_group_id` 用本次新建或已映射/已存在的大类 id），账户/成员可与大类并行但同一事务；随后按解析后的 id 生成 `PreparedRow` 业务引用，再插入明细。`parent_group_name` 匹配当前账本的解析后大类（现有唯一匹配或在 resolutions 中 `map_existing`/`create` 的大类）；不得引用别的账本/别的 `detail_type` 的组（`api_impl/category.rs:211-214` 的跨本校验继续成立）。小类唯一性始终按 `(book_id, detail_type, trim(name))` 全局检查（即使名字来自不同父组也不允许重复建）。
3. **幂等重跑**：第一次成功后新建项已成为当前账本存活唯一项 →
   - 同一文件再次确认（`allow_duplicate=true` 或 `undo_import_batch` 后重导）时：预检不再列这些缺项（变成唯一匹配复用），或客户端仍带 `create` resolution 时服务端在事务内发现 key 唯一存在则复用、不重复建，`created_*=0`（小类复用须同父组；若同 `book+detail_type+name` 存在但不同父组，返回 `create_name_duplicate`，不重复建也不改挂靠）；
   - 另一份文件引用相同名称：预检直接唯一匹配复用，不重复建（小类按父组唯一匹配，不会复用别组同名小类）；
   - 并发另一事务先建出同名项：本事务内重查，唯一且小类父组一致则复用；若出现多条同名存活则 `missing_item_ambiguous` 回滚，绝不建重复项；
   - 软删后重导：软删项不匹配，按缺失处理可重新新建（不 undelete，同 Q5 口径）。
4. **重名消歧**：预检将 `ambiguous=true` 缺项连同当前账本内候选（id/名/类型/所属大类等）返回；确认必须用 `existing_id` 明确选一条现有项，或 `create` 一个新名称（`create_name` 不得与现有存活同类重名）；不自动按类型/图标/最近使用猜。已有分类/组按 `insert_category_on`/`insert_group_on` 规则拒绝同账本同类型重名（`api_impl/category.rs:154-231`）；**跨父组同名小类必须预检标 `name_conflict=true`，确认请求中两个 `create` 同名 → `missing_item_conflict` 零写入；用户为其中一个选不同 `create_name`（或映射父组匹配的既有项）后成功建到各自父组，不得到提交时才因唯一约束回滚**；账户/成员新建也禁止与当前账本存活同名（`create_name_duplicate`），避免下一次导入再歧义。
5. **跨账本隔离**：所有查询（当前账本存活项）、建项（`book_id=当前账本`）、`map_existing` id 校验都限定当前账本；`existing_id` 若属别的账本/已软删/类型不符 → `missing_item_choice_invalid`，零写入；同名项在两个账本互不影响；`books_json` 不参与匹配/共享（与 ADR-0077/既有导入一致）。
6. **余额重算覆盖**：提交末尾对本次涉及的所有账户调用 `recalc_balance`（`repo/account.rs:616-637`），集合必须包含：本次新建账户、已有账户、转账 `target_account_id` 对方账户、以及 v2 可能出现的退款/差额入账账户（`from_src=5` 的 `account_id`）；新建账户 `opening_balance_cents=0`、`balance_cents` 由重算得出（等于明细净额），已有账户期初/余额按既有口径重算但不改期初。测试必须断言新账户/对方账户/退款账户余额与导出/导入对账一致（§6）。
7. **撤销与批次**：`undo_import_batch` 保持既有语义：只软删该批次 `import_batch_id=batch_id` 的全部明细与派生行（**含 v2 退款子单/差额行 `from_src=5`；本批创建的所有行一律 `import_batch_id=batch_id`**）、置批次 `status=2, deleted=1`、重算相关账户（`csvio.rs:443-527`），撤销后该批零残留、新建项保留。**本 ADR 明确：撤销批次不同撤本次新建的账户/大类/小类/成员**（不新增 `import_batches` 列/审计表，避免迁移；不删除可能已被其它流水引用/用户改名的项）；撤销后新建项保留，用户可在账户/分类/成员管理页手工删除；撤销后重导同文件复用这些项、不重复建（`created_*=0`）、重导结果幂等。UI 不显示假「撤销并删除新建项」按钮；文档/教程说明此口径。
8. **无 schema 迁移**：只读写现有 `accounts`/`type_groups`/`categories`/`members`/`details`/`import_batches` 表（`schema.rs:40-93`；`migrate.rs:321-331`），新增逻辑在 Storage/应用层；不新增表/列/索引。若后续要持久化建项审计才另立迁移 ADR。

### 5. App UI 与文案（与 Item 90 协调）

1. 导入预检页显示「**将导入到：<当前账本名>**」并要求确认；缺项按实体类型分组列出，显示哪些行引用（数量/行号范围可选）、当前候选（重名时）和默认新建属性（账户类型 0..7/图标、分类归属大类、成员默认非默认成员），用户逐项选「映射到现有 / 按默认属性新建」；**跨父组同名小类冲突项显示 `name_conflict` 与 `conflicting_parent_groups`，要求为其中一个选择不同 `create_name` 或映射父组匹配的既有项，未解决前确认按钮禁用/提交稳定拒 `missing_item_conflict`**；未全部处理时确认按钮禁用或提交被拒并显示稳定短提示（不静默）；预检页计数与 Q4 共用守恒字段（`valid_rows/needs_mapping_rows/invalid_rows/total`），坏行/必跳整组与缺项分组展示不混算。
2. 默认仍可整张放弃/取消（按默认拒绝，零写入）；确认后才调用提交；提交中/失败/成功按现有导入进度/报告展示；`created_*` 计数与报告可查看/复制；不暴露原始备注/订单号/路径/真实敏感原文。
3. 文案集中 `app/lib/src/l10n.dart` 中英成对；沿用 Item 90 已并入 main（`f3c0446`）的短文案风格与冻结 key/断言，不回填长解释、不写死 Skill 版本号/假链接；截图只放 `drafts/device/item93-*.png`，不进仓库。

## 影响文件面

- **ADR/规范/文档**：本 ADR 为 `docs/adr/ADR-0098-import-missing-items-confirm-and-create.md`（已登记 `docs/adr/README.md`）；新增独立非冻结文档 `docs/import/import-missing-items.md`（与 `docs/import/import-preflight-and-skip.md`、`docs/import/rstar-account-init-v1.md` 并列并互引；**不改** `standard-ledger-v1.md`/`.sha256`、`photo-package-v1.md`/`.sha256`）；`docs/history/CHANGELOG.md`；`docs/ui-spec/**`（页面验收登记，如需要）。Q2 不改 `standard-ledger-v2` 列/值域，v2 导入按同一建项计划处理；文档内容须与 ADR-0095/0096/0098 一致。
- **Storage**：`crates/rstar-storage/src/tabular_import.rs`（拆「只读预检/计划」与「应用」、缺失项分类与解析、建项/映射注入、跨父组同名小类冲突预检/全局唯一域校验、同事务提交、计数守恒、报告/错误码）、`csvio.rs`/`xlsx_import.rs`（预检入口/行号）、`tabular_v2.rs`（v2 预检/行角色兼容/引用组关系）；复用 `repo/{account,category,member}.rs` 的校验/创建口径（必要时加内部 helper，不改 schema）；测试 `crates/rstar-storage/tests/**`。
- **Bridge/生成物**：`crates/rstar-bridge/src/api.rs`（`ImportPreflightDto` 加法字段 `needs_mapping_rows`/`missing_items`/`missing_items_truncated`/`groups` 与计数守恒、`ImportMissingItemDto` 含 `name_conflict`/`conflicting_parent_groups`、`ImportEntityOptionDto`、`ImportItemResolutionDto`、`ImportPlanCommitDto`、`import_commit_with_plan`；保留 `import_csv`/`import_xlsx` 与 Q4 `import_commit_skipping`；**不新增导出预检 API/DTO**，导出响应加法字段见 ADR-0095 §7）、`api_impl/backup.rs` 或新 `api_impl/import.rs`、FRB 生成物 `app/lib/src/rust/api.dart`/`frb_generated.*`、重编刷新 `app/android/app/src/main/jniLibs/{arm64-v8a,x86_64}/librstar_bridge.so` 与 `scripts/native-artifacts.lock`（`docs/maintenance/pitfalls.md:70-100`）；bridge/FRB 改动串行（93-P2-4→93-P2-6→93-P2-7）。
- **App UI**：`app/lib/src/pages/import_export_page.dart`（预检/缺项分组/跨父组同名冲突提示与不同 `create_name` 编辑/逐项映射或新建/目标账本确认/计数守恒展示/报告计数）、`app/lib/src/l10n.dart`（中英成对短文案含 `missing_item_conflict`/`name_conflict`，不改 Item 90 冻结 key/断言）、`app/test/**`；模拟器截图 `drafts/device/item93-*.png`。
- **Skill（仅 Phase 1 辅助）**：93-P1-1 在 94 WP-2/7 上输出缺失项/建项清单与 `needs_user_confirmation`（B 级，不改本 ADR 的 C 级合同）；不在 Skill 自动建项或改动 App 契约。
- **门禁**：`scripts/test-floor.txt` 只升不降；`bash scripts/gate.sh`；`flutter analyze`/`dart format`/`flutter test`；bridge 改动重生成 FRB/刷新 `.so`/lock，不手改生成物。

## 测试与验收

命令与判据（全部合成数据，截图/日志只放 drafts/device/，不进仓库）：

- 命令：`cargo test -p rstar-storage -p rstar-bridge` 全过；`bash scripts/gate.sh` 退出码 0 且尾部 `GATE PASS`（不跳过 Android 除非注明理由）；`flutter analyze` 0 issue；`dart format --set-exit-if-changed` 通过；`flutter test` 全过；Skill 如改动：`py -3 skills/rstar-ledger-converter/scripts/self_test.py --root .` 退出 0 且 `self_test (repo): PASS (...)`、`bash scripts/check-import-skill.sh`、`python scripts/package_skillhub.py --check`。
- 验收矩阵（合成场景）：

| # | 场景 | 判据 |
|---:|---|---|
| 1 | 新建空账本（0 账户/0 分类/0 成员）导入缺 5 账户 + 多组分类 + 1 成员的标准 CSV/XLSX | 预检只读返回 `book_id/book_name/source_sha256/missing_items/needs_mapping_rows`（纯 Q2 缺项行计入 `needs_mapping_rows`、不计入 `invalid_rows`，且 `total = valid_rows + needs_mapping_rows + invalid_rows`）；确认前 DB/config/批次/明细零变化；确认后同一事务建项并导入，`report.imported=N`、`created_*` 与预期相等，明细/批次/指纹正确、写入行（均普通行）`from_src=4` 且 `import_batch_id=batch_id` |
| 2 | 首启默认账本（1 现金 + 168 分类 + 6 成员）导入含已有名与自定义缺项的文件 | 唯一同名现有项自动复用不新建（`created_*` 只计真正缺项）；现金账户期初/余额/属性不变；缺项按用户选择建/映射 |
| 3 | 幂等：同一文件 `allow_duplicate=true` 重导、undo 后重导、另一文件引用相同缺失名 | 第二次/另一文件不重复建账户/分类/成员；`created_*=0`；报告/余额/明细幂等；软删后同名按新建且不 undelete；小类幂等复用要求 `(book_id, detail_type, trim(create_name))` 与父组同时一致（不同父组同名不静默复用） |
| 4 | 重名/歧义：账本已有 2 个同名存活账户/成员（或分类重名）；预检返回候选；不选/乱选/建同名/改新名 | 预检 `ambiguous=true` + `candidates` 仅当前账本；未指定/选错 → `missing_item_ambiguous`/`missing_item_choice_invalid` 零写入；建同名 → `create_name_duplicate`；改 `create_name` 后成功且只建新名 |
| 5 | 两级分类：缺大类+缺小类；小类选现有/新大类；`parent_group_name` 缺失或跨 `detail_type`；三级源文本；**跨父组同名小类冲突（见 #13）** | 先建/映射大类再建小类；小类挂在确认的大类下且 `sort/common_sort` 队尾；未解析父组/类型不符 → `category_parent_unresolved` 零写入；不自动造第三级 |
| 6 | 跨账本隔离：两账本同名项；`map_existing` 传另一账本 id/软删 id/类型不符 | 仅当前账本匹配/创建；外部 id 一律 `missing_item_choice_invalid` 零写入；不泄露其它账本候选 |
| 7 | 事务/回滚：注入建项/明细/批次/指纹/重算失败；确认前改源字节；缺/多/重复 resolution；>200 缺项 | 任一失败整批回滚：新增项/明细/批次/指纹全为 0，已有项不变；源变更 `preflight_stale`；缺/多选 `missing_item_unresolved`；超限 `too_many_missing_items`；均零写入 |
| 8 | 余额/期初/重算覆盖：新账户期初 0、已有账户期初非 0、转账对方账户、v2 退款子单/差额行退款账户；含子单+差额的确认计划批次 undo 后重导 | 新账户 `balance = 明细净额`（期初 0）；已有账户期初不变、余额=期初+净额；对方账户与退款账户余额按重算正确、转账双账户合计不变；`recalc_balance` 覆盖新建/对方/退款账户；**v2 普通行 `from_src=4`、子单/差额 `from_src=5`，本批所有行 `import_batch_id=batch_id`；undo 后整批（含子单/差额）软删零残留、涉及账户重算回基线；重导复用新建项（`created_*=0`）、明细/余额幂等** |
| 9 | 报告/脱敏：成功/拒绝/问题行；扫描日志与响应 | `ImportReportDto` 字段/错误码与 Q4 一致；`issues≤200`、`reason` 为脱敏短句；错误/日志/receipt/导出提示不含整行原文/备注/路径/订单号；名称只在本地预检 UI 响应中显示 |
| 10 | 兼容与撤销：旧 `import_csv`/`import_xlsx` 缺项仍拒；v1/v2 文件；图文包；`undo_import_batch` 后新建项保留；**含 v2 退款子单+差额的批次 undo 后零残留、重导幂等** | 旧接口零新建/整单拒不变；v1/v2 均可按确认计划建项导入；图文包仍整包拒绝；**undo 只软删该批全部明细（含 `from_src=5` 子单/差额）/置批次并重算，零残留，新建项保留、无半状态；重导同文件复用新建项（`created_*=0`）、结果幂等**；`standard-ledger-v1*` 字节不变、无 schema 迁移 |
| 11 | UI/文案：确认页、目标账本、默认属性编辑、候选选择、小类冲突编辑、取消/失败/成功 | 显示「将导入到：<当前账本名>」并需确认；不确认不写库；取消/失败零写入；中英 l10n 成对；不改 Item 90 冻结 key/断言；模拟器截图 `drafts/device/item93-*.png` |
| 12 | Q2/Q4 优先级与混合错误行+跳过回归：缺账户+坏日期混合行、纯坏日期行、不属于必跳整组的纯缺项行；确认请求带混合行/跳过行缺项 resolution、不属于必跳整组的纯缺项行列入 `skipped_lines`；v2 必跳整组含仅缺 Q2 项成员（组内另一成员有 Q4 坏行，如 A 坏日期 + B 缺账户） | 混合行整行归 Q4（只计入 `invalid_rows`/`issues`），**不进入 `needs_mapping_rows`/`missing_items`**、不要求 resolution；未跳过混合行整单拒；跳过混合行后其缺项不要求 resolution、不触发建项；纯坏日期行可正常跳过；不属于必跳整组的纯缺项行计 `needs_mapping_rows` 不计 `invalid_rows`、不能被 skip（`skip_line_not_invalid`/`missing_item_unresolved`）；**必跳整组（`groups.has_invalid_line=true`）内全部成员（含 A 坏行与 B 仅缺 Q2 项者、无错误行）统一计入 `invalid_rows`（不计入 `valid_rows`/`needs_mapping_rows`）、必须随整组列入 `skipped_lines` 并整组跳过成功（不报 `skip_line_not_invalid`/`missing_item_unresolved`/`skip_group_incomplete`），提交响应 `issues` 对非错误组成员（含该仅缺项成员）报 `skip_group_member`，不进 `missing_items`、不要求 resolution、不触发建项（`created_*=0`）、不计入 `imported`；只跳部分组员/漏该成员 → `skip_group_incomplete` 零写入；全文件仅该组时 `no_valid_rows` 零写入不建空批次；合法文件内退款组/组合组互不重叠（退款父单填组合组键 `v2_combo_invalid` 整单拒）**；`missing_items` 只按未被跳过且无 Q4 错误且不属必跳整组的有效行计算；恒满足 `total = valid_rows + needs_mapping_rows + invalid_rows`；`no_valid_rows` ② 只统计不属于必跳整组的 `needs_mapping_rows`、③ 按实际重算 `imported==0`；**Q2 合并后 `import_commit_skipping` 边界：合成 `valid_rows > 0 && needs_mapping_rows > 0` 与全缺项文件直接调 `import_commit_skipping` → 整单拒 `missing_item_unresolved` 零写入、不建批次/指纹（不得只导 `valid_rows`/静默跳过缺项行/计入 `skipped` 或 `imported`）；同文件补全 resolution 调 `import_commit_with_plan`（可同时带 `skipped_lines`）→ 成功且 `total = imported + skipped`**；均零写入错误路径 |
| 13 | **跨父组同名小类冲突（Q2 唯一域）**：同 `detail_type` 下「大类A/其他」与「大类B/其他」都缺「其他」；另造一个当前账本已存在某组「其他」的对照 | 预检按上下文列两个缺项并均标 `name_conflict=true`、`conflicting_parent_groups` 含 A/B（已有「其他」时对应上下文标冲突不可按原名新建）；两 resolution 都 `create` 且 `create_name` 同名（空=同 `name`）→ 预检 UI 阻止确认、服务端 `missing_item_conflict` 零写入（不等到唯一约束回滚）；给其中一个选不同 `create_name`（如「其他B」）→ 成功在同一事务建两个不同名小类分别挂 A/B，行引用正确、`created_categories=2`；映射既有仅在父组匹配时成功；同 `(book_id, detail_type, trim(create_name))` 与存活小类同名 → `create_name_duplicate` 零写入 |
| 14 | **预检计数守恒**：纯正常 / 纯坏（纯坏日期/金额）/ 纯缺项 / 坏+缺项+正常混合 / 含退款组或组合组必跳且组内含无错误行与仅缺 Q2 项成员 / 组内 A 坏日期 + B 缺账户 | 预检恒满足 `total = valid_rows + needs_mapping_rows + invalid_rows`，每行按优先级只计一类（混合行只在 `invalid_rows`、不属于必跳整组的纯缺项只在 `needs_mapping_rows`、正常只在 `valid_rows`、**必跳整组全部成员（含无错误行与仅缺 Q2 项者）只计入 `invalid_rows`、不进 `needs_mapping_rows`/`missing_items`/不要求 resolution**）；`valid_rows` 不含缺项与坏行、也不含必跳整组任何成员；`no_valid_rows` 判据：① `valid_rows=0 && needs_mapping_rows=0`（`needs_mapping_rows` 不含必跳整组成员）→ 拒；② `valid_rows=0 && needs_mapping_rows>0`（只统计不属于必跳整组的缺项行）且 `import_commit_with_plan` 对全部 `missing_items` resolution 完整有效 → 允许导入不误判（`imported=needs_mapping_rows>0`；必跳整组内仅缺项成员计入 `invalid_rows`/`skipped`、不要求 resolution/不建项/不计入 `imported`）；③ 按实际可写行重算 `imported==0`（含所有可写行均被跳过、或未跳缺项行均为 0 等）→ 拒；**`import_commit_skipping` 遇 `needs_mapping_rows > 0` 整单拒 `missing_item_unresolved` 零写入（不落 `no_valid_rows`、不静默丢缺项行），同文件走 `import_commit_with_plan` 成功且计数守恒**；成功报告 `total = imported + skipped`；与 ADR-0096 测试 2/3/4/6/8 字段断言一致（Q4-only 基线缺项按旧码计 `invalid_rows` 且不可跳的断言归 93-P2-3/4） |

- 回归：v1 全部既有导入/导出/指纹/撤销/错误码测试与 79-D/照片包测试全过；`scripts/test-floor.txt` 只升不降；新测试覆盖注入失败回滚、幂等、重名、跨账本、两级分类、余额重算、脱敏。

## 备选与否决理由

- **选项 B（仅 Skill 生成建项清单，App 不自动建）**：owner Q2 已否决为替代方案（仅保留为 Phase 1 辅助清单，94 WP-2/7）；用户仍需手工逐个建账户/分类/成员，新建空账本导第一行仍失败。
- **选项 C（维持严拒，缺项不建）**：owner 已否决；新账本 0 账户/0 分类/0 成员与首启默认账本缺项导致常见标准表几乎无法导入，手工成本高。
- **静默按默认属性自动建项（不确认）**：会产生脏账户/脏分类（名称微小差异、误建重名、类型猜错），违反 owner「不静默新建、重名询问/消歧」；否决。
- **在导入事务外先调现有创建 API，再导入**：中途失败会留下孤立账户/分类/成员，且并发/重跑易重复；与「同一事务、失败全撤」拍板冲突；否决。
- **自动新建币种/按行猜汇率/小数位**：违反 ADR-0077 单账本主币与不猜汇率原则，外币快照行必须已有币种/原币金额/汇率；否决（币种只映射现有或用户另行补建）。
- **Q2 新建账户时按首行/目标余额填期初**：会误算历史余额且与 Q5「已有账户不叠加期初」冲突；Q2 一律期初 0，期初/额度等由 Q5 账户初始化包负责；否决。
- **沿用旧接口自动建项（不新增 API）**：会破坏 `import_csv`/`import_xlsx` 整单原子/零新建兼容与错误码；否决，必须新预检+确认入口。
- **撤销批次时连带删除本次新建项**：需把建项归属写入批次/审计表（新迁移），且删除用户已改名/被其它流水引用的项会破坏数据；本版否决，明确保留并让用户手工清理。
- **代价**：新增 bridge API/DTO/FRB 与 `.so` 刷新、Storage 预检/建项/回滚测试、UI 确认页与 l10n；旧接口保持不变；重名/跨账本/并发/两级分类/跨父组同名小类冲突/回滚测试量增加，但避免用户手工建项与脏数据。

## 回滚

- **无 DB schema 迁移**：只读写现有 `accounts`/`type_groups`/`categories`/`members`/`details`/`import_batches`（`schema.rs:40-93`；`migrate.rs:321-331`）；已建项为普通账户/分类/成员行，已导入明细为普通 `details` 行，旧版本 App 可正常读写，无需数据回滚。
- **功能回滚**：回退 Bridge（`import_commit_with_plan` 与预检加法字段）、Storage/UI/文档/FRB/`.so` 代码后，旧 `import_csv`/`import_xlsx` 仍按原整单原子/零新建合同工作；已建项与已导入明细保留且可用；若用户要清理由用户手工删除（不提供半状态自动清理）。
- **保留数据**：`undo_import_batch` 仍只撤销批次明细（含 v2 退款子单/差额行）、保留新建项（本 ADR 固定口径）；不涉及规范重建，`standard-ledger-v1` 字节始终未改，`photo-package-v1` 保持 `ce80198` 当前字节、93 各卡不改动。导出前预检/既有导出响应加法字段按[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) §7，本 ADR 不新增导出 API/DTO。
