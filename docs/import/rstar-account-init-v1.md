# 账户初始化包规范与接口（rstar-account-init-v1）

- 状态：合同依据 [ADR-0097](../adr/ADR-0097-account-init-package.md) 已批；**Storage 解析/预检/单事务 upsert/导出与 Bridge API/DTO、FRB 绑定、双 ABI `.so` 已由 93-P2-7 落地**。**账户初始化页面的导入审阅/确认、导出入口与页面级 l10n 已由 93-P2-11 落地**（`app/lib/src/pages/import_export_page.dart`、`app/lib/src/l10n.dart`），Skill 模板/校验/教程归 93-P2-8；本次无连接设备/模拟器，未执行真机截图验收。
- 互引：[`import-missing-items.md`](import-missing-items.md)（Q2 缺项确认建项）、[`import-preflight-and-skip.md`](import-preflight-and-skip.md)（Q4 预检/坏行跳过）、[ADR-0097](../adr/ADR-0097-account-init-package.md)、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)。
- 本文件是非冻结格式与接口文档；不改 `standard-ledger-v1*`、`standard-ledger-v2*`、`photo-package-v1*` 等冻结规范字节，也不新增 schema 迁移/表。

## 1. 范围与顺序边界

- 账户初始化包是独立单表 CSV（推荐文件名 `rstar-account-init-v1.csv`，App 按内容识别，不强制文件名），用于在新账本/换机时按用户确认建立账户及期初、类型、图标、信用卡额度/账单日/还款日、计入净资产。
- **只处理账户实体**：不导流水、分类、成员、币种定义或预算；v1 一个账本只支持主币，不能新建/更新多币种账户，也不自动创建币种。
- **仅顺序流程，不做同事务合并**：先导账户初始化包再导流水（流水按名匹配已有账户，不报 `account_not_found`）；或先经 Q2 流水确认自动建账户（期初固定 0），之后再导同名初始化包按「已有账户」默认保持不动、不叠加期初。本包不能与流水导入共用一次确认/事务提交，也不定义合并 API、联动撤销或一键撤销批次；与 Q2/Q4 的边界以 [`import-missing-items.md`](import-missing-items.md) 与 [`import-preflight-and-skip.md`](import-preflight-and-skip.md) 为准。
- 写入不落 `import_batches`、不新增审计表；成功或失败都不改其它账本/其它账户数据。撤销本包不提供一键批次撤销，用户通过账户管理页手工调整/删除。
- **统一标准账单包成员边界（[ADR-0107](../adr/ADR-0107-unified-ledger-package.md)）**：独立调用 `account_init_preflight`/`account_init_commit`/`account_init_export` 时保持本规范 §1 的顺序流程、严格校验与错误码不变。当 `accounts.csv` 作为 `ledger-package-v1` 的成员导入时，在统一包同一写门短事务内先于流水应用（复用内部 in-tx helper，直接校验成员内存字节与 SHA-256）；仅账户包（无 `ledger.*`）不写 `import_batches` 与账单指纹；含 `ledger.*` 的统一包撤销批次时新建账户保留不删；补图模式（`SupplementExisting`）显式忽略 `accounts.csv`（零账户写入）。

## 2. 文件格式

- 编码：UTF-8，允许开头 UTF-8 BOM；非法 UTF-8 返回 `CSV_ERR:invalid_utf8`，不静默替换。
- CSV 语义：严格 RFC 4180（引号、逗号、字段内换行/换行转义与仓库既有 CSV 解析一致）；行尾 LF/CRLF 均可。解析失败返回 `CSV_ERR:invalid_csv`（脱敏，只带行号提示）。
- 容量：文件大小 ≤64 MiB、非空数据行 ≤2,000；超过任一上限返回 `CSV_ERR:too_many_rows`。空记录跳过，不计入数据行；`total` 按跳过空行后的非空数据行计数。
- 版本标记：第一条非空记录必须精确为单格：

  ```text
  #rstar-account-init-v1
  ```

  以 `#rstar-account-init-` 开头的其它未知标记返回 `CSV_ERR:account_init_version_unsupported`；其它首行不符返回 `CSV_ERR:invalid_header`。文件为空或缺少表头也返回 `CSV_ERR:invalid_header`。
- 表头：第二条非空记录必须精确为以下 9 列（不得增删/改名/重排）：

  ```text
  名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产
  ```

- 行号：源文件 1-based；标记第 1 行、表头第 2 行、数据自第 3 行起（空行/多行字段按源文件起始行计）。文件级错误（IO/UTF-8/版本/表头/超限/解析失败）在预检与提交均返回 `BridgeError`（`CSV_ERR:*` 前缀，剥离「非法数据: 」外壳，不回显路径/原文）。
- 读取失败返回 `CSV_ERR:io`。

### 2.1 列规则

名称 `trim` 后处理；下表错误均为行级问题，进入预检/拒绝报告的 `issues`（`line/code/reason`，最多 200 条），不回显原单元格/路径/敏感值。

| 列 | 列名 | 必填 | 规则与稳定码 |
|---:|---|---|---|
| 1 | `名称` | 是 | trim 后非空且不含 NUL，否则 `account_name_invalid`；同文件内 trim 后重复时后续重复行报 `account_dup_in_file`（整包阻塞）。与目标账本匹配按 `(book_id, trim(name))` 仅看存活账户。 |
| 2 | `类型` | 是 | 精确中文 token：`现金`=0、`储蓄卡`=1、`信用卡`=2、`净资产`=3、`投资`=4、`储值卡`=5、`虚拟`=6、`借款负债`=7；其它 `account_type_invalid`。 |
| 3 | `图标` | 否 | trim 后文本，空=无；Unicode 字符数 ≤64，超长 `account_icon_too_long`。 |
| 4 | `币种` | 否 | 空，或等于当前账本主币 ISO 代码（大小写不敏感）/主币名称；其它非空值 `FX_ERR:currency_invalid`（稳定码保留 `FX_ERR:` 前缀）。新账户一律写 `currency_id = book.currency_id`；已有账户若 `currency_id != book.currency_id` 也报 `FX_ERR:currency_invalid`，不静默改多币种。 |
| 5 | `期初余额` | 否 | 空按 0；允许前导负号 `-`；按主币小数位（0 或 2）严格定点解析，禁浮点/千分位/币种符号/科学计数/多余小数位，`|cents| <= 1e13`；否则 `account_opening_invalid`。新账户写 `opening_balance_cents = balance_cents = 期初`；已有账户忽略期初（`opening_ignored = true`，不改期初/余额，不作为错误）。 |
| 6 | `信用卡额度` | 否 | 空或 0=无；非负严格定点（同小数位规则，≤1e13），否则 `account_limit_invalid`。仅 `信用卡` 允许非空/非 0；其它类型填入非 0 报 `account_field_not_allowed`（填 0 或空允许），写库按 `limit_for_kind` 归一，非信用卡/0 为无。 |
| 7 | `账单日` | 否 | 空或 0=无；否则整数 1..31，否则 `account_billing_date_invalid`。仅 `信用卡` 允许非空/非 0，其它类型填非 0 报 `account_field_not_allowed`（填 0 或空允许）；写 `billing_date` 仅信用卡 1..31，否则 NULL。 |
| 8 | `还款日` | 否 | 空或 0=无；否则整数 1..31，否则 `account_repay_date_invalid`。仅 `信用卡` 允许非空/非 0，否则 `account_field_not_allowed`（填 0 或空允许）；写 `repay_date` 仅信用卡 1..31，否则 NULL。v1 无还款日类型列，固定 `repay_day_type = Some(0)`、`billing_day_mode = 0`。 |
| 9 | `计入净资产` | 否 | `是`/`否`/空（空默认 `是`）；其它 `include_in_net_invalid`。 |

每行若是 9 列以外返回行级 `column_count`。行级错误不做坏行跳过：预检返回 `Ok(AccountInitPreflightDto)` 并列出 `issues`/`invalid_rows`，`items` 只含可解析有效行（不伪造无效行字段）；提交时任一错整包全有或全无拒绝，返回 `Ok(AccountInitReportDto { invalid_rows > 0, issues, created/updated/kept=0 })` 且数据库零写入。

## 3. 幂等 upsert 与属性归一

- 匹配键 `(book_id, trim(name))`，只匹配当前账本存活（`deleted=0`）账户：
  - 0 匹配 → 新建：写入 `kind`、`name=trim(name)`、`icon`（空为 NULL）、`currency_id=book.currency_id`、`opening_balance_cents = balance_cents = 期初`、仅信用卡 >0 的 `limit_cents`、仅信用卡 1..31 的 `billing_date`/`repay_date`、`include_in_net`、`repay_day_type=Some(0)`、`billing_day_mode=0`、`sort=队尾(max+1)`；其余字段与现有新建默认一致（卡号/到期日/共享额度组/备注/其它信息空、`hide_type=0`、`checked=0`、`deleted=0`）。
  - 1 匹配 → 已有账户：**默认保持不动**（不更新任何属性，不改期初/余额/币种）；仅当名称在 `update_existing_names` 中显式点名（trim 后精确匹配）时更新：`kind`、`icon`、`limit_cents`（按类型归一，非信用卡清空）、`billing_date`/`repay_date`（按类型归一，非信用卡清空）、`include_in_net`、`billing_day_mode=0`、`repay_day_type=Some(0)`。`name` 实际存量写法不变（trim 后同名），`opening_balance_cents`/`balance_cents` 永不变，`currency_id` 不变（必须已等主币），卡号/到期日/共享额度组/备注/排序/隐藏方式/核对等未列字段保持原值。
  - ≥2 个存活匹配 → 该行 `account_ambiguous`，整包阻塞，不猜选、不改名、不合并。
  - 同名行已软删 → 不匹配、不恢复，按新建插入新的存活账户。
- 跨账本隔离：只读写当前账本（或导出指定 `book_id`）；同名账户在其它账本互不影响。
- 幂等重跑：同文件再次提交，新账户变为已有并默认保持不动；已点名更新写回相同属性；不重复建账户、不叠加期初。第二次提交 `created = 0`，`kept`/`updated` 按选择稳定。
- 账户初始化包与 Q2 缺项建账户顺序衔接：先导本包再导流水可正常按名匹配；先经 Q2 建账户（期初 0）再导本包时保持不动不叠期初。细节见 [`import-missing-items.md`](import-missing-items.md) §5。

## 4. Bridge API 与 DTO（93-P2-7 已交付）

公开签名/DTO 定义在 `crates/rstar-bridge/src/api.rs`，实现位于 `crates/rstar-bridge/src/api_impl/account_init.rs`，Storage 在 `crates/rstar-storage/src/account_init.rs`；FRB 绑定由生成器重生成。

```rust
pub enum AccountInitActionDto { Create, KeepExisting, UpdateCandidate }

pub struct AccountInitPlanItemDto {
    pub line: i64,
    pub name: String,
    pub kind: i64,
    pub icon: String,
    pub currency_code: String,
    pub opening_balance_cents: i64,
    pub limit_cents: i64,
    pub billing_date: i64,
    pub repay_date: i64,
    pub include_in_net: bool,
    pub action: AccountInitActionDto,
    pub opening_ignored: bool,
}

pub struct AccountInitPreflightDto {
    pub book_id: i64,
    pub book_name: String,
    pub format_version: String,
    pub source_sha256: String,
    pub total: i64,
    pub create_count: i64,
    pub keep_count: i64,
    pub update_candidate_count: i64,
    pub invalid_rows: i64,
    pub issues: Vec<CsvRowIssueDto>,
    pub items: Vec<AccountInitPlanItemDto>,
}

pub struct AccountInitReportDto {
    pub book_id: i64,
    pub total: i64,
    pub created: i64,
    pub updated: i64,
    pub kept: i64,
    pub invalid_rows: i64,
    pub issues: Vec<CsvRowIssueDto>,
}

pub struct AccountInitExportDto {
    pub path: String,
    pub accounts: i64,
    pub format_version: String,
}

pub fn account_init_preflight(path: String)
    -> Result<AccountInitPreflightDto, BridgeError>;
pub fn account_init_commit(
    path: String,
    expected_source_sha256: String,
    update_existing_names: Vec<String>,
) -> Result<AccountInitReportDto, BridgeError>;
pub fn account_init_export(dir: String, book_id: i64)
    -> Result<AccountInitExportDto, BridgeError>;
```

- **`account_init_preflight(path)`（只读）**：按当前账本（`current_book_id`）读取账本名/主币/存活账户，不取写门、不写 DB/config/指纹/批次。`format_version` 恒 `"rstar-account-init-v1"`；`source_sha256` 为源文件字节 SHA-256，提交时绑定。0/空额度日期用 0 表示；`currency_code` 为账本主币 ISO；`opening_ignored=true` 仅已有匹配行。有效行 `action` 为 `Create`（新建）或 `UpdateCandidate`（已有匹配、可被 `update_existing_names` 点名）；预设计数满足 `create_count + keep_count + update_candidate_count + invalid_rows == total`：`create_count` 为新建行数、`update_candidate_count` 为有效行中匹配已有账户的行数、`keep_count` 为预检保持计数（有效已有行计入 `update_candidate_count`，预检默认 0）；selection 仅提交使用。`issues` 最多 200 条且只含脱敏短句；`items` 为全部可解析有效行（≤2,000）按源行顺序。
- **`account_init_commit(path, expected_source_sha256, update_existing_names)`**：走现有写门（`with_writable_book_resolved_gate` 绑定当前账本）并在单事务内重读源文件、先核对源字节 SHA-256 再完整重解析/校验并应用，不信任客户端预览字段。`expected_source_sha256` 不一致返回 `Err(preflight_stale)`（字面稳定码，不加容器前缀，零写入）；`update_existing_names` 每一项 trim 后必须精确对应有效行中匹配到已有账户的名称，重复（去空格后相同也算）/未知/指向新建行或空值返回 `Err(update_selection_invalid)`（零写入）。文件级错误返回 `Err(CSV_ERR:* 或 FX_ERR:*)`；写门拒绝沿用 `FX_ERR:*`；行/属性错误（含 `account_dup_in_file`/`account_ambiguous`/`FX_ERR:currency_invalid`/`account_field_not_allowed` 等）返回 `Ok(AccountInitReportDto { invalid_rows > 0, issues, created:0, updated:0, kept:0 })` 且事务回滚/零写入。成功时 `invalid_rows=0`、`issues=[]` 且 `created + updated + kept = total`；任一步 DB 失败整包回滚零残留，返回 `Err`。
- **`account_init_export(dir, book_id)`**：只读导出指定账本。先只读检查该账本全部存活账户的币种：任一存活账户 `currency_id != book.currency_id` → 阻止导出、零文件，返回 `Err(BridgeError)` 且 `message` 字面为 `account_export_foreign_currency`（不加 `CSV_ERR:` 等前缀；页面提示先在账户管理删除或停用非主币账户，因为导出格式只写账本主币）。随后检查同账本全部存活账户的 `trim(name)`；若存在 ≥2 条相同 → 阻止导出、零文件，返回字面 `account_export_duplicate_name`（先检查外币，因为币种是格式前提；页面文案提示先在账户管理改名/合并，不猜选、不改名、不漏导，报告不回显同名清单）。软删账户不计入两项阻断，跨账本同名/外币不影响；`books.currency_audit=1` 也不作为阻断依据（该标记可能由已软删外币账户、外币明细或汇率触发，必须按当前存活账户行判断）。检查通过后生成严格同格式 CSV（标记 + 表头 + 按 `sort,id` 的存活账户），写到 `dir` 下不覆盖已有文件的新 CSV（失败清理残留；返回 `path`/`accounts`/`format_version`）；导出不写 DB/config/批次。
- **错误与稳定码**：
  - 文件级：`CSV_ERR:invalid_utf8`、`CSV_ERR:invalid_header`、`CSV_ERR:account_init_version_unsupported`、`CSV_ERR:too_many_rows`、`CSV_ERR:invalid_csv`、`CSV_ERR:io`。
  - 提交/选择：`preflight_stale`、`update_selection_invalid`、写门 `FX_ERR:book_not_found`/`FX_ERR:book_deleted`/`FX_ERR:legacy_audit_pending` 等既有码。
  - 行级 `issues[].code`：`column_count`、`account_name_invalid`、`account_dup_in_file`、`account_type_invalid`、`account_icon_too_long`、`FX_ERR:currency_invalid`、`account_opening_invalid`、`account_limit_invalid`、`account_field_not_allowed`、`account_billing_date_invalid`、`account_repay_date_invalid`、`include_in_net_invalid`、`account_ambiguous`。`issues[].reason` 与错误文本只给短句，不含原始行、路径、卡号、备注或金额原文。
  - 导出：`account_export_foreign_currency`（存在非账本主币存活账户；字面 `BridgeError.message`，不加前缀/冒号；文档提示用户先到账户管理删除或停用）、`account_export_duplicate_name`（字面 `BridgeError.message`，不加前缀/冒号；文档提示用户先到账户管理改名或合并），均零文件。

## 5. 导出格式

- 严格同文件格式：UTF-8 BOM（可选容忍）+ 第一行 `#rstar-account-init-v1` + 第二行固定表头 + 每个存活账户一行，按 `sort,id` 升序；RFC 4180 转义。
- 每列取值：`名称` 写账户名；`类型` 写对应中文 token；`图标` 写账户图标文本（空则空）；`币种` 写账本主币 ISO 代码（导出仅支持全部存活账户均为账本主币，否则先以 `account_export_foreign_currency` 阻断，避免把外币账户静默标成主币或错用小数位）；`期初余额` 写 `opening_balance_cents`（按主币小数位，含负数）；`信用卡额度` 仅信用卡且 >0 写，否则空；`账单日`/`还款日` 仅信用卡且 1..31 写，否则空；`计入净资产` 写 `是`/`否`。
- **不导出**余额、账户 id、卡号、到期日、共享额度组、备注、其它信息等字段；不写其它账本数据。
- 阻断边界：只检查同账本存活账户；任一存活账户币种非账本主币先以 `account_export_foreign_currency` 阻断（优先于同名），`trim(name)` 相同 ≥2 以 `account_export_duplicate_name` 阻断，均零文件；软删账户不计数，软删外币账户或仅 `books.currency_audit=1` 不阻断，跨账本同名/外币不影响；改名/合并或处理非主币账户后重新导出通过。导出→空账本导入可一次建齐（在无阻断前提下）；导出→同账本再导入默认全部保持不动、不叠加期初。
- 导出格式表头不是 18/29 列标准流水表头，旧流水导入不会误认，只会返回 `CSV_ERR:invalid_header`。

## 6. 合成示例 CSV

```csv
#rstar-account-init-v1
名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产
日常现金,现金,cash,CNY,123.45,,,,是
工资卡,储蓄卡,bank,人民币,-50.00,,,,"否"
合成信用卡,信用卡,card,CNY,0,5000.00,5,20,是
合成负债,借款负债,loan,,-999.99,,,,是
```

- 示例仅演示格式；名称含逗号/引号/换行时必须按 RFC 4180 加引号并双写引号，例如 `"餐饮,账户"`。
- 导入前 App 必须展示目标账本名并要求用户确认；预览中的名称/图标等仅用于本地确认页，不写日志/外部。
- **App 审阅/确认/导出 UI（93-P2-11 已落地）**：
  - 「导入账户初始化清单」选文件后只读调用 `accountInitPreflight`，确认前不调用提交、不写库/批次/指纹；审阅页显示「将应用到：<账本名>」（取预检返回的当前账本名）与默认未勾选的目标确认、文件名、`total/createCount/keepCount/updateCandidateCount/invalidRows` 五计数；`items` 以虚拟滚动列表展示行号、名称、账户类型短标签、图标（空不显示占位）、币种、期初与信用卡额度（按当前 `CurrencyScope` 币种小数位格式化，0 位币种如 JPY/KRW 输出整数主单位、2 位输出两位小数；0 额度显示「无」）、账单日/还款日（0 显示「无」）、是否计入净资产与动作标签；`openingIgnored=true` 的已有账户显著提示「已有账户：期初不修改」。
  - 只有 `UpdateCandidate` 行显示默认未勾选的「更新此账户属性」复选框；提交 `accountInitCommit(path, expectedSourceSha256, updateExistingNames)` 时名单按 `items` 顺序取 trim 后名称去重，只含已勾选且有效的已有账户。`invalidRows>0` 显示「清单有错误，修正源文件后重新导入」与脱敏 `issues`（行号+本地化短句、可展开 `reason`，最多 200 条，不提供跳过勾选）并禁用提交；`total<=0` 或 `items` 为空提示无账户并禁用提交。页面仅显示顺序流程提示，不承诺与流水同事务合并，不提供撤销账户初始化按钮。
  - 仅目标已确认、`invalidRows==0`、`total>0` 且列表非空时可确认；提交中显示进度并禁用操作。成功显示「新建 X，更新 Y，保持不动 Z」与总数、轻提示成功并关闭审阅，不调用批次刷新、不写导入批次、不提供撤销；仅 `cacheCopy=true` 的缓存副本在取消/成功/离页时清理，用户源文件不删。
  - 提交返回 `invalidRows>0` 报告按失败零写入处理（显示本地化 issues、不显示成功）；`preflight_stale`（「文件已变化，请重新预检后再确认」+ 重新预检）、`update_selection_invalid`、各文件/行/FX 错误、`*_version_unsupported`（「此文件需要新版 Rstar，请升级后再导入」）与未知码均映射本地化短句，不回显原始码/路径/异常原文。
  - 「导出账户初始化清单」只读调用 `accountInitExport(dir, bookId)`（当前账本 id、现有备份目录与 SAF 保存，建议名 `rstar-account-init-v1.csv`）；成功提示已导出账户数，取消保存提示已取消并清理临时文件；`account_export_foreign_currency` 字面码本地化提示「有非账本主币的存活账户，请先到账户管理删除或停用后再导出」、`account_export_duplicate_name` 字面码本地化提示「有同名存活账户，请先到账户管理改名或合并后再导出」（错误页与轻提示一致，不回显原始码），零文件、不调用保存；其它导出错误本地化兜底。
  - 回归见 `app/test/account_init_ui_test.dart`、`app/test/export_notice_ui_test.dart`、`app/test/l10n_test.dart`；真机/模拟器截图因本次无设备未执行（如实记录）。

## 7. 验收与测试位置

- Storage 回归：`crates/rstar-storage/tests/account_init.rs`（8 类型/字段/主币/负零期初、已有默认保持与显式更新、幂等重跑、行级与文件级负例零写入、SHA/更新名单错误、SQLite trigger 注入 insert/update 回滚、导出往返与脱敏/同名阻断/软删与跨账本隔离、外币存活账户阻断与软删/`currency_audit=1`/跨账本不阻断、零位小数币种）。
- Bridge 回归：`crates/rstar-bridge/src/api/tests/item93_p2_7_tests.rs`（当前账本预检只读/提交/幂等、行错报告零写入、无效名单与文件错误前缀、导出/同名字面错误零文件/空账本往返/隐私字段省略、外币字面码无前缀零文件且软删后导出恢复、先初始化再流水与先 Q2 建账户再初始化顺序衔接、当前账本切换与旧外币只读写门拒绝）。
- FRB 生成物、双 ABI `.so` 与 `scripts/native-artifacts.lock` 随本卡刷新；`scripts/test-floor.txt` 只升。页面 UI 与中英文案接线已由 93-P2-11 落地（见 §6 与上述回归），Skill 模板/校验/教程归 93-P2-8；真机截图因无设备未执行。
