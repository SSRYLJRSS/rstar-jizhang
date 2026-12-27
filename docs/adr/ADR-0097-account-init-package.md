# ADR-0097：账户初始化包（rstar-account-init-v1）

- 状态：已接受（Accepted，owner 2026-12-22 拍板 Q5 选项 A：提供账户初始化包；固定文件格式、字段、幂等 upsert 与预览/确认合同；已有账户默认保持不动且不叠加期初；导出前同账本同名存活账户阻断；v1 仅顺序流程，不承诺与流水导入同事务合并）；仓库 Skill 源文件名等结构约定被 [ADR-0105](ADR-0105-skillhub-github-import-text-only-skills.md) 取代（2026-12-27）
- 日期：2026-12-22
- 基线：main @ `ce80198`（`ce80198a7f77c07db9365acb57d8563e44da9fc7`；早期复核基线为 `cd2e578` / `345b7b9`，`345b7b9..ce80198` 的改动未触及本 ADR 引用的 Storage/Bridge 相关文件与行号；Skill/门禁按检查项与章节名引用）
- 关联：`ADR-0077`（多币种账本与账户币种=账本主币约束）、`ADR-0088`（标准流水导入）、`ADR-0092`（图文包）、`ADR-0026`（期初余额基线）、[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 标准账本）、[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)（预检/确认流程）、[ADR-0098](ADR-0098-import-missing-items-confirm-and-create.md)（缺失项确认新建）

## 结论（日常语言）

- 给新账本/换机准备一个**账户初始化清单**：一行一个账户，带名字、类型、图标、币种（只能是账本主币）、期初余额、信用卡额度/账单日/还款日、是否计入净资产。
- 导入前 App 先显示审阅页（将应用到哪个账本、哪些将新建、哪些已存在保持不动/可确认更新属性），用户确认后才写入；任何一步失败全部回滚，不留一半账户。
- **已存在的同名账户默认保持不动，绝不重复叠加期初余额**；用户可逐项确认更新它的其它属性，但期初余额仍不改（要改期初请在账户页手工改）。重名/重复会明确提示让用户改名，不猜。
- 一个账本里所有账户币种必须相同（=账本主币，ADR-0077），这个包不能创建多币种账户。

## 背景（现状事实）

1. `accounts` 表字段齐全：`type`（0 现金/1 储蓄卡/2 信用卡/3 净资产/4 投资/5 储值卡/6 虚拟/7 借款负债）、`name`、`icon`、`icon_res`、`currency_id`、`balance_cents`、`opening_balance_cents`（该列由 `crates/rstar-storage/src/migrate.rs:244` 加入）、`limit_cents`、`max_limit_cents`、`billing_date`、`repay_date`、`repay_day_type`、`include_in_net`、`hide_type`、`card_num`、`other_info`、`remark`、`sort`、`expire_date`、`shared_limit_group`、`billing_day_mode`、`checked`、`deleted` 等（`crates/rstar-storage/src/schema.rs:68-93`；Rust 结构见 `crates/rstar-storage/src/repo/account.rs:13-70`）。
2. **余额公式**：账户余额 = `opening_balance_cents` + 明细净额（`repo/account.rs:81-143`，`recalc_balance` 见 `:616-637`）；期初是独立基线，不随明细重算覆盖。新账户当前的创建入口为 `save_account_full`/`save_account_full_on`（`crates/rstar-bridge/src/api_impl/account.rs:203-399`）：新建时 `balance_cents = opening_balance_cents = initial_balance_cents`（`:375-396`），编辑时只改属性不改余额/期初（`:290-355`）。
3. **账户币种约束**：新建/编辑账户时若 `currency_id > 0` 必须等于账本 `currency_id`，否则报 `FX_ERR:currency_invalid`（`api_impl/account.rs:295-303,365-374`；`ADR-0077` §5/§11）；实际新建总写入 `currency_id = book.currency_id`（`:374-379`）。多币种账户是产品/契约不支持，不是导入缺口。
4. **额度/日期规则**：额度只对信用卡且 >0 保留，其余为 `NULL`（`limit_for_kind`，`api_impl/account.rs:166-171`）；账单日/还款日为 0（空）或 1..31（`:222-238`）；新建默认 `repay_day_type=Some(0)`、`billing_day_mode` 输入 0/1、隐藏方式 0/1、`max_limit_cents` 仅 >0 写入（`:231-244,344-352,382-395`）；图标文本 ≤64 字符（`:272-273`）。
5. **现状缺口**：标准流水表只带账户名并按名匹配存活账户（`tabular_import.rs:416-425,1244`），不带账户实体属性；新账本 `insert_book_on` 只插 `books` 并切换（`crates/rstar-bridge/src/api_impl/book.rs:258-307`，0 账户），首启默认账本只有 1 个现金账户（`seed.rs:1178-1241`）；账户属性/期初无法随导入建立。owner 2026-12-22 Q5 拍板选 A：要。

## 决策

### 1. 文件格式：单一严格 CSV（`rstar-account-init-v1`）

1. **容器**：单个 UTF-8 CSV 文件（推荐文件名 `rstar-account-init-v1.csv`，App 按内容识别，不强制文件名）；允许开头 UTF-8 BOM；行尾 LF 或 CRLF；RFC 4180 引号/逗号/换行规则与现有 CSV 解析一致（`csvio.rs:221-...` `parse_csv_records_raw`）；文件大小 ≤64 MiB、数据行 ≤2,000（账户数量合理上限；超过稳定错误 `CSV_ERR:too_many_rows`）；非法 UTF-8 → `CSV_ERR:invalid_utf8`，不静默替换。不处理加密文件/其它编码（Skill 先转 UTF-8）。
2. **版本标记与表头**：第一条非空记录精确为单格 `#rstar-account-init-v1`；第二条精确为 9 列表头（不得增删/改名/重排）：
   `名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`
   以 `#rstar-account-init-` 开头的未知标记 → `CSV_ERR:account_init_version_unsupported` 并提示升级；其它不符 → `CSV_ERR:invalid_header`。
3. **字段语义**（每行一个账户；空行跳过；错误只给稳定码+行号+脱敏原因，不回显整行原文）：

| 列 | 列名 | 必填 | 规则 |
|---:|---|---|---|
| 1 | `名称` | 是 | 去首尾空白后非空、不含 NUL；同文件内不得重复（`account_dup_in_file`）；目标账本按 `(book_id, trim(name))` 匹配存活账户，重名/重复由 §2 处理 |
| 2 | `类型` | 是 | 中文 token 映射 schema 类型：`现金`=0、`储蓄卡`=1、`信用卡`=2、`净资产`=3、`投资`=4、`储值卡`=5、`虚拟`=6、`借款负债`=7（`schema.rs:72`；`api_impl/account.rs:217-221` 校验 0..7）；其他值 `account_type_invalid` |
| 3 | `图标` | 否 | 文本，空=无；长度 ≤64 字符（对齐 `api_impl/account.rs:272-273`） |
| 4 | `币种` | 否 | 空或等于当前账本主币 ISO 代码（大小写不敏感）/名称；其它币种一律 `FX_ERR:currency_invalid`（复用现有错误前缀/码，`api_impl/account.rs:297-303,366-372`）；新账户写入 `currency_id = book.currency_id`；不得创建/改成多币种账户（ADR-0077） |
| 5 | `期初余额` | 否 | 空按 0；允许带负号（借款负债等），按账本主币小数位（0 或 2 位）严格定点解析，禁浮点/千分位/币种符号/科学计数，`|cents| <= 1e13`；新账户写入 `opening_balance_cents` 且 `balance_cents = opening`；**已有账户忽略此列，不修改、不叠加**（`opening_balance_ignored_for_existing` 仅预览提示，不报错） |
| 6 | `信用卡额度` | 否 | 空或 0 = 无；非负定点（按主币小数位，≤1e13）；仅 `类型=信用卡` 允许非空/非 0（对齐 `limit_for_kind`，`api_impl/account.rs:166-171`），其他类型填了报 `account_field_not_allowed`；写入 `limit_cents`（非信用卡/0 为 `None`） |
| 7 | `账单日` | 否 | 空或 0 = 无，否则 1..31 整数（对齐 `api_impl/account.rs:222-238`）；仅 `类型=信用卡` 允许非空；写入 `billing_date` |
| 8 | `还款日` | 否 | 空或 0 = 无，否则 1..31 整数；仅 `类型=信用卡` 允许非空；写入 `repay_date`；v1 无「还款日类型」列，固定默认 `repay_day_type=Some(0)`（固定日），`billing_day_mode=0`；以后加列须新版本标记/新表头 |
| 9 | `计入净资产` | 否 | `是` / `否` / 空（空默认 `是`，对齐 `schema.rs:83` 默认 1）；其他 `include_in_net_invalid`；写入 `include_in_net` |

4. **行级错误策略**：本包在 v1 **不做坏行跳过**（账户是流水依赖对象，跳一行可能连带误导），预检列出问题、提交时全有或全无拒绝零写入；用户修正后重新预检。行号口径为源文件 1-based（标记第 1 行、表头第 2 行、数据第 3 行起）。

### 2. 幂等 upsert 与“已有账户不叠加期初”

1. **匹配键**：`(book_id, trim(name))` 只匹配当前账本存活（`deleted=0`）账户；跨账本同名互不影响。
   - 0 个匹配 → 新建：写入全部属性，`balance_cents = opening_balance_cents = 期初余额`，`currency_id = book.currency_id`，`sort` 接到队尾（同 `save_account_full_on:360-364`），其余未提供字段保持默认（`card_num/expire/shared_limit_group` 等为空，`hide_type=0` 等）。
   - 1 个匹配 → 已有账户：**默认保持不动**（包括不改期初、不改余额、不改属性）；只有用户在确认请求的 `update_existing_names` 显式点名的账户才更新属性：`kind/name(不变)/icon/limit/billing/repay/include_in_net`（币种必须仍等于账本主币；额度/日期按类型规则归一，非信用卡清空）；**`opening_balance_cents` 和 `balance_cents` 永不因本包改变**，本期初列被忽略并在预览显示“已有账户：期初不修改”；其它未在格式中的字段（卡号/到期日/共享额度组/备注/排序等）保持原值。
   - ≥2 个存活匹配（目标账本已有重名）→ 整包阻塞 `account_ambiguous`（要求用户先改名/合并，不猜选哪一个）；同文件重复名 `account_dup_in_file`。
   - 同名行已软删（`deleted=1`）不匹配、不恢复；若只有已删同名则按新建处理（新建存活账户；不 undelete 旧记录）。
2. **幂等重跑**：同一文件重复提交，新建账户变成已有并默认保持不动，已选更新账户写回相同属性，绝不重复建账户、绝不重复加期初；第二次 `created=0`，`kept`/`updated` 计数按选择稳定。新建账户与明细导入分开时，余额公式 `opening + 明细净额` 由后续明细导入 `recalc_balance` 正确计算（`repo/account.rs:81-143`）。
3. **与 Q2 自动建项/流水导入的关系（v1 仅顺序流程，定死）**：流水导入预检发现“缺失账户”按 Q2（owner 2026-12-22 拍板 A）默认属性新建（期初 0、基础属性），之后若再导账户初始化包会按名匹配为已有并默认保持不动，**不会叠加期初**；要带期初建账户，应在导流水前先导账户初始化包，或导入流水后在账户页手工调期初。**本版不提供账户初始化包与流水导入同一确认流程/同一事务合并提交，也不定义合并调用、错误码或联动撤销（Q2/Q4 ADR 亦未定义）；上述“先导账户初始化包，再导流水（或导入后手工补期初）”是唯一支持顺序，分两次独立提交、各自单事务全有或全无。如将来确需同事务合并，须另立 ADR（扩展 API/签名、顺序、失败回滚与撤销语义后再承诺并测试），不在 v1 范围。**
4. **单账本主币约束**：写入前读取当前账本 `currency_id`；新账户一律写账本主币；已有账户若历史遗留 `currency_id != book.currency_id` 则阻塞 `FX_ERR:currency_invalid`，不自动改多币种、不静默篡改；`类型`/币种/额度/日期校验复用 `save_account_full_on` 口径（`api_impl/account.rs:209-398`）。不支持新建/更新多币种账户，不导入币种定义。

### 3. 预览/确认接口与导出（C 级；Bridge API/DTO）

1. **只读预览**：新增 `account_init_preflight(path: String) -> Result<AccountInitPreflightDto, BridgeError>`（只读，不写库）。返回：
   - `book_id: i64`、`book_name: String`（UI 显示「将应用到：<book_name>」并要求确认）；
   - `format_version: String`（`"rstar-account-init-v1"`）、`source_sha256: String`；
   - `total: i64`、`create_count: i64`、`keep_count: i64`、`update_candidate_count: i64`、`invalid_rows: i64`；
   - `issues: Vec<CsvRowIssueDto>`（坏行 `line/code/reason`，最多 200）；
   - `items: Vec<AccountInitPlanItemDto>`（每行：`line`、`name`、`kind`、`icon`、`currency_code`、`opening_balance_cents: i64`、`limit_cents: i64`、`billing_date: i64`、`repay_date: i64`、`include_in_net: bool`、`action`（`Create` / `KeepExisting` / `UpdateCandidate`）、`opening_ignored: bool`（已有账户为 true，提示期初不修改））。上限 2,000 行可全量审阅；金额用 i64 分。
2. **确认提交**：新增 `account_init_commit(path: String, expected_source_sha256: String, update_existing_names: Vec<String>) -> Result<AccountInitReportDto, BridgeError>`（或等价结构；字段合同如下）：
   - 写门/当前账本解析与事务：与现有写路径一致（`with_writable_book_resolved_gate`/`with_writable_book_value_on`），在单事务内先完整重读/重校验文件，再应用；不信任客户端预览字段。
   - `expected_source_sha256` 与当前文件字节不符 → `preflight_stale`，零写入；`update_existing_names` 只能包含已在预览中出现且匹配到已有账户的名称，否则 `update_selection_invalid`，零写入；含重复/未知值同样拒绝。
   - `AccountInitReportDto`：`book_id`、`total`、`created`、`updated`、`kept`、`invalid_rows`、`issues`（拒绝时列出问题，≤200）；成功时 `created+updated+kept = total`、`invalid_rows=0`；任一行/属性错误 → 整包全撤（`created=0, updated=0, kept=0, invalid_rows>0, issues` 或 BridgeError），数据库零新账户、零属性变更。
   - 预览/报告不含其它账本数据、不回显路径/真实敏感原文；报告可由用户复制/导出本地。
3. **可选导出**：提供当前账本账户清单导出（同一 CSV 格式：标记+表头+按 `sort,id` 的存活账户；`币种` 写账本主币 ISO；`期初余额` 写 `opening_balance_cents`；写额度/账单日/还款日/计入净资产；不导出余额、id、卡号、到期日、共享额度组、备注等未列入字段），本地临时文件经现有 SAF 保存流程落盘（同 CSV 导出模式，无网络）。
   - **导出前预检（定死）**：导出前只读检查当前账本全部存活（`deleted=0`）账户，若存在 ≥2 个账户 `trim(name)` 相同 → **阻止导出、零文件写入**，返回稳定错误码 `account_export_duplicate_name`（实现卡锁定最终码/前缀与中英 l10n 文案，提示用户先到账户管理改名/合并）；**不猜选哪个、不静默改名、不跳过/漏导同名账户、不导出重复名清单**。用户改名/处理后重新导出预检通过才可导出。导出测试/文档不得承诺「任何已有账本都能一次导出并重导」——只有无同名存活账户（处理后）才承诺**导出→空账本导入可一次性建齐账户和期初**；导出→同账本再导入默认全部“保持不动”，不叠加期初。该导出是独立可选操作，不塞进冻结的 `standard-ledger-v1` 或 `photo-package-v1` 顶层白名单。

### 4. 审计与撤销口径

- 写入全部在一个事务内，失败自动回滚零残留；成功后的“反向撤销”在本版**不提供一键撤销批次**（不改 `import_batches`/不新增审计表，避免迁移）：用户可在账户管理页删除本次新建账户（无明细时可删）或手工改回属性；要一键撤销/审计快照需另立新表/迁移 ADR。ADR 明示此限制，UI 不提供假撤销按钮。
- **v1 不定义账户初始化包与流水导入同一事务提交或批次撤销联动**：账户初始化包只按本 ADR 自身单事务提交（失败整包回滚），与 Q2/Q4 流水导入分两次独立流程、顺序衔接；如将来要合并提交/联动撤销，须另立 ADR 固定调用、回滚与撤销合同后再实现。

## 影响文件面

- 规范/文档：新增 `docs/import/rstar-account-init-v1.md`（文件格式/字段/示例合成 CSV；含导出前同名存活账户阻断规则，与 ADR-0097 §3.3 一致）、`docs/adr/README.md` 登记；`docs/history/CHANGELOG.md`；Skill 模板/教程见 Phase 2 Skill 卡；与 `docs/import/import-preflight-and-skip.md`、`docs/import/import-missing-items.md` 互引并保持一致。
- Storage：新增 `crates/rstar-storage/src/account_init.rs`（严格解析、预览/计划、校验、upsert/事务、导出序列化）或复用 `csvio.rs` 解析；`crates/rstar-storage/src/lib.rs` 导出；账户仓 `repo/account.rs` 可能补内部辅助（不改 schema）；测试 `crates/rstar-storage/tests/**`。
- Bridge/生成物：`crates/rstar-bridge/src/api.rs`（`AccountInitPreflightDto`/`AccountInitPlanItemDto`/`AccountInitReportDto`、`account_init_preflight`/`account_init_commit`/可选导出 API）、`api_impl/account.rs` 或新 `api_impl/account_init.rs`、FRB 生成物、`app/lib/src/rust/api.dart`、`frb_generated.*`、重编并刷新 `jniLibs/{arm64-v8a,x86_64}/librstar_bridge.so`、`scripts/native-artifacts.lock`（`docs/maintenance/pitfalls.md:70-100`）；bridge/FRB 改动串行。
- App UI：`app/lib/src/pages/import_export_page.dart`（账户初始化导入/审阅/确认/导出入口与文案）、`app/lib/src/l10n.dart`（中英成对短句；Item 90 已合入，不改 90 冻结 key/断言）、`app/test/**`；截图 `drafts/device/item93-*.png`。
- Skill（Phase 2）：`skills/rstar-ledger-converter/templates/rstar-account-init-v1.csv`、校验/生成脚本、`references/**`、`test-vectors/**`、`SKILL.md`、打包门禁 `scripts/check-import-skill.sh`/`scripts/skill-distribution.json`/`SOURCES.md`（如新增文件）。
- 门禁：`scripts/test-floor.txt` 只升不降；`bash scripts/gate.sh`。

## 测试与验收

- 命令：`cargo test -p rstar-storage -p rstar-bridge`；`bash scripts/gate.sh` 退出 0 + 尾部 `GATE PASS`；`flutter analyze` 0、`dart format --set-exit-if-changed`、`flutter test` 全过；如 Skill 模板加入：`py -3 skills/rstar-ledger-converter/scripts/self_test.py --root .` 输出 `self_test (repo): PASS (...)`、`bash scripts/check-import-skill.sh`、`python scripts/package_skillhub.py --check` 通过；模拟器/真机截图放 `drafts/device/item93-*.png`（真机另行授权）。
- 必验场景（全合成数据）：
  1. 新建 8 种类型账户（覆盖 0..7 中文 token）、图标、币种=账本主币、正/负/零期初、信用卡额度/账单日/还款日、计入净资产是/否；DB `accounts` 字段逐项一致，新账户 `balance_cents = opening_balance_cents`，`currency_id = book.currency_id`，`limit_cents` 仅信用卡 >0 保留。
  2. 已有账户（期初 50000、带明细余额 60000）导入同名且清单期初写 100000：默认保持不动，期初仍 50000、余额仍 60000；显式列入 `update_existing_names` 后仅更新类型/图标/额度/账单日/还款日/计入净资产，期初/余额/卡号等仍不变；重复提交同一文件幂等（无重复账户、期初不叠加）。
  3. 校验负例：非法 UTF-8、错误版本标记/表头、重复文件名（`account_dup_in_file`）、目标账本重名（`account_ambiguous`）、非主币（`FX_ERR:currency_invalid`）、非信用卡填额度/日期（`account_field_not_allowed`）、日期/额度/期初非法、超过 2,000 行（`CSV_ERR:too_many_rows`）、缓存 SHA 不匹配（`preflight_stale`）、无效更新名单（`update_selection_invalid`）；全部零写入。
  4. 预览只读：调用 preflight 前后 DB/账户表无变化；显示当前账本名；已有账户 `opening_ignored=true`；`items` 覆盖所有行（≤2,000）。提交成功报告计数正确；注入建项/更新失败（事务内）整包回滚零残留（新账户不出现、已有属性不变）。
  5. 导出→空账本导入：无同名存活账户时字段/期初一致；**导出前同名存活账户负例：同账本两个存活账户 `trim(name)` 相同 → 导出被阻止并返回 `account_export_duplicate_name`/提示先改名、零文件、不静默改名/不漏导；改名后再导出→空账本一次性建齐一致**；导出→同账本重导：全部保持不动、期初不叠加；导出不含余额/id/卡号等字段；中文/英文 l10n、截图、`flutter test` 通过。
  6. 多币种账户约束：任何币种写法若解析为其它币种都被 `FX_ERR:currency_invalid` 拒绝；不出现同一账本多币种账户。
  7. 与 Q2/Q4 联动（仅顺序流程）：先导账户初始化包再导流水，流水按名匹配不 `account_not_found`；先导流水时缺账户按 Q2 默认建项（期初 0），之后再导账户初始化包按同名已存在处理、不叠加期初；只导缺失账户默认建项（期初 0）后手工补期初可正常重算；**不测试/不承诺账户初始化包与流水同一确认流程或同事务合并提交（不属 v1 合同，如另立 ADR 再做）**。
  8. 导出同名边界：同账本 2 个存活同名账户（含仅首尾空白差异的 `trim(name)` 相同）导出预检失败；软删同名账户不计入存活/不阻塞；跨账本同名互不影响（只检查当前账本）；改名/合并后导出成功且空账本导入全部建齐（不丢任何存活账户）。

## 备选与代价

- **选项 B（不做初始化包，只手工建账户/清单提示）**：省开发，但新账本/换机仍要手工录账户类型/期初/额度/账单日/还款日；owner 已选 A。
- **把账户字段塞进标准流水表新增列/扩展 `photo-package-v1` manifest**：破坏 v1 冻结规范、流水表每行重复账户属性易冲突；否决，独立清单文件。
- **JSON/新二进制包**：仓库无 JSON 依赖（`crates/rstar-storage/Cargo.toml` 仅 thiserror/rusqlite/log/zip/sha2），需新解析器/依赖或自写；CSV 用户可审阅、可表格编辑、与 Skill 模板一致；否决。
- **已有账户直接按清单覆盖期初**：会产生重复叠加/覆盖历史期初风险；否决，已有账户期初永不改（手工编辑另走现有账户页）。
- **用账户币种扩展多币种账户**：违反 ADR-0077 与现有 `currency_invalid` 校验；否决。
- **代价**：新增一个格式/新接口/UI 审阅、重名/幂等/回滚测试与 Skill 模板；不做一键撤销/审计表（明确说明，用户用现有账户管理修正）。

## 回滚

- 无 DB schema 迁移：只读写现有 `accounts` 字段（`schema.rs:68-93`；`repo/account.rs:13-70`）；新账户/更新均为普通账户记录，旧版本 App 完全可读写；无数据回滚步骤。
- 事务失败自动回滚；功能回滚只需回退 Bridge/Storage/Skill/UI/文档代码，已创建/更新的账户保留且可正常使用；导出格式旧版本不认识该 CSV 时不会误当标准流水导入（它不符合 18 列标准表头，会按 `invalid_header` 拒绝，不会写库）。`standard-ledger-v1` 规范字节未改；`photo-package-v1` 保持 `ce80198` 当前字节、93 各卡不改动。
