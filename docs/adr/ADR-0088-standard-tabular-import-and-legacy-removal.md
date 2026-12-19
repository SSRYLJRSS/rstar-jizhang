# ADR-0088：删除旧导入器并统一为 18 列标准单表 CSV/XLSX 导入导出契约

- 状态：**提议（草案，待 owner 明确书面批准 M-GATE 后解锁 Batch 1 实现；其中 Q1 方案 A「18 列统一标准单表」已由 owner 于 2026-12-19 拍板确认）**
- 日期：2026-12-19（基线 `origin/main` @ `18d3bca9790ad0553535ffa4ac34bf7e9ec45334`）
- 决策编号：§6 数据导入重构 + Q1（方案 A，owner 2026-12-19 已定）
- 关联：[ADR-0027](ADR-0027-local-calendar-windows.md)（本地日历窗口）、[ADR-0049](ADR-0049-import-duplicate-detection.md)（文件重复指纹，本 ADR 修订其移除映射列身份部分）、[ADR-0077](ADR-0077-multi-currency-ledger.md)（§12 历史外币快照校验公式）、[ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md)（修订 §12 导出列与 §13 `test-floor` 显式例外）、[ADR-0083](ADR-0083-single-currency-ledger-display.md)（修订 §7.3/§8 标准导出与历史外币快照说明）、[ADR-0086](ADR-0086-schema-v13-refund-parent-id.md)（WP-05+WP-06 同分支联合合并）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（`CSV_ERR:` / `XLSX_ERR:` 错误码）
- 取代关系：
  - **整份取代（6 份）**：[ADR-0010](ADR-0010-importer-deps.md)、[ADR-0011](ADR-0011-objectbox-lmdb.md)、[ADR-0041](ADR-0041-import-preflight-candidate-publish.md)（通用备份恢复由 `backup.rs` / [ADR-0087](ADR-0087-db-rescue-contract.md) 承接）、[ADR-0043](ADR-0043-xxjz-lch-device-import.md)、[ADR-0044](ADR-0044-xxjz-legacy-password-compat.md)、[ADR-0060](ADR-0060-alipay-bill-import.md)；
  - **局部取代（1 份）**：[ADR-0067](ADR-0067-xxjz-sheet-import.md)（仅小星六表导入部分由本 ADR 取代；[ADR-0068](ADR-0068-cloud-photo-incremental-backup.md) 照片云同步保持有效）。
- 范围：删除全部旧导入器及 11 个旧导出 API / 9 个旧 DTO、收敛 Cargo 依赖、新建统一 `tabular_import.rs` 与 `xlsx_import.rs`、冻结 18 列标准单表 CSV/XLSX 导入导出契约、旧导出断代与 Conversion Skill 规范/隐私边界、历史 `xxjz-*` 数据只读保留、`scripts/test-floor.txt` 显式例外。

## 背景

1. 基线长期并存四套导入路径（ObjectBox `.lch` LMDB、小星六表 `.xls`+图片 ZIP、通用列映射 CSV v1/v2/v3、支付宝 CSV 预设），带来严重缺陷与维护负担：`DB-02`（ZIP 索引错位 + Zip-Bomb）、`BE-08`（`FbTable::slot_pos` 越界 panic）、`BE-11`（v3 守卫死代码）、`BE-12`（小星六表复用/指纹漂移）、`CT-10`（`same_name_existing` 恒假）、`BE-05`/`CT-11`（绕过 `recovery_gate`）以及 `heed`/`flatbuffers`/`vendor/lmdb-master-sys` 交叉编译包袱。
2. 既有导出格式分裂：CSV v4（14 列）缺「不计收支/收付状态」，XLSX（6 表 10 列）缺「币种/优惠/手续费/借贷对方」，且 `csvio.rs` 导出混出系统行与退款子单。
3. **owner 已定 Q1（2026-12-19，方案 A）**：放弃双轨旧格式，统一为 **18 列标准单表**（CSV 与 XLSX 100% 同构），保留历史外币快照 17–18 列、删除重复「基准金额」列；外部账单与 Rstar 旧版导出统一交由离线 Conversion Skill 转换。

## 决策

### 1. 旧导入器全量删除清单（WP-06）

#### 1.1 模块、依赖与文件

- **整删 Rust 目录/文件**：`crates/rstar-storage/src/importer/**`（9 文件）、`crates/rstar-storage/src/xxjz_import/**`（8 文件）、`crates/rstar-storage/examples/xxjz_diag.rs`、`vendor/lmdb-master-sys/**`。
- **Cargo 依赖与 feature 瘦身**：移除根 `Cargo.toml` 的 `heed`/`flatbuffers`/`[patch.crates-io]`、`crates/rstar-storage/Cargo.toml` 的 `heed`/`flatbuffers`/`host-import`、`crates/rstar-bridge/Cargo.toml` 的 `features = ["host-import"]`、`crates/xtask/{Cargo.toml, src/main.rs}` 的 `import`/`probe-db`/`host-import`/`clap`（保留 `logcat`）；清理 `crates/rstar-storage/src/lib.rs`、`legacy_v12.rs:728`。保留 `zip`（7.4.0）与 `sha2`（`.rstar`/XLSX/照片导出共用）。
- **清理 `csvio.rs` 旧分支**：删除 CSV v1/v2/v3 兼容导入、自定义列映射与支付宝预设导入代码。
- **清理 Flutter 与测试**：删除 `app/lib/src/pages/xxjz_sheet_import_page.dart`、`app/lib/src/xxjz_sheet_import_service.dart`、`app/test/xxjz_sheet_{import,ui}_test.dart`、`main.dart:295` 路由；精简 `import_export_page.dart`（删 `_XxjzLastImport`/`_undoXxjz`/`_openXxjzSheetImport`/`_importMapped`/`_importAlipay`/`CsvMappingSheet`）与 `l10n.dart`；迁移/更新 `crates/rstar-storage/tests/s59_v12.rs:486-526`、`e2e_import_restore.rs`、`api.rs:14878-14886,14958-14968` 测试 helper、`app/test/{l10n_test,currency_display_3a1_test,csv_import_l10n_test,backup_records_test}.dart`。
- **同步文档**：Batch 1（WP-06）更新 `docs/maintenance/pitfalls.md:27`（删 `--features host-import`）、`docs/ui-spec/07-spec-settings-admin.md:90`（改标准 CSV/XLSX 导入描述）。

#### 1.2 删除的 11 个导出 API 与 9 个 DTO

- **11 个导出 API（基线 `api.rs` 行号实测）**：
  1. `inspect_xxjz_import` (`:11683`)
  2. `reprepare_xxjz_import` (`:11748`)
  3. `commit_xxjz_import` (`:11792`)
  4. `cancel_xxjz_import` (`:11862`)
  5. `inspect_xxjz_sheet_import` (`:12142`)
  6. `commit_xxjz_sheet_import` (`:12290`)
  7. `cancel_xxjz_sheet_import` (`:12395`)
  8. `undo_xxjz_sheet_import` (`:12409`)
  9. `preview_csv_columns` (`:12567`)
  10. `import_csv_mapped` (`:12580`)
  11. `import_alipay_csv` (`:12629`)
- **9 个 DTO（基线 `api.rs` 行号实测）**：`CsvColumnsDto` (`:10408`)、`CsvColumnMappingDto` (`:10417`)、`XxjzBookDto` (`:11495`)、`XxjzPreviewDto` (`:11516`)、`XxjzCommitDto` (`:11565`)、`XxjzSheetAccountTotalDto` (`:11883`)、`XxjzSheetPreviewDto` (`:11894`)、`XxjzSheetCommitDto` (`:11953`)、`XxjzSheetUndoDto` (`:11990`)。
- **删 `api.rs:77-90`**（`From<xxjz_import::*>`）与 `:11580-12440` 私有 xxjz 辅助及静态表。
- **明确保留**：`export_csv`、`export_xlsx`、`import_csv`、`list_import_batches`、`undo_import_batch`、`import_rule_subscription`（规则订阅）。

### 2. 统一 18 列标准单表结构（Q1 方案 A，owner 2026-12-19 已定）

新建 `crates/rstar-storage/src/tabular_import.rs` 与 `crates/rstar-storage/src/xlsx_import.rs`（纯 Rust 基于既有 `zip = 7.4.0`，零新依赖）。**CSV 与 XLSX（工作表名 `账单` 或首个工作表）100% 同构**，已删除重复「基准金额」列：

| 列序 | 列名 | 必填 | 类型与精确值域 | 映射与校验规则 |
|---:|---|---|---|---|
| 1 | `类型` | 是 | `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款` | 对齐基线 `csvio.rs:1982-1990` `parse_type`：`支出`→`(0,is_pre=0)`、`应付款`→`(0,1)`、`收入`→`(1,0)`、`应收款`→`(1,1)`、`转账`→`(2,0)`、`借贷`→`(3,0)`；导出双向无损写出；Skill 负责将外部别名 `应付`/`应收` 映射为 `应付款`/`应收款` |
| 2 | `日期` | 是 | 本地时间 `YYYY-MM-DD HH:MM:SS`（容忍 `YYYY-MM-DD HH:MM` 补 `:00`） | 按调用方 `utc_offset_ms` 转 `time_ms: i64` UTC 毫秒（ADR-0027）；校验合法日历日 |
| 3 | `大类` | 非转账必填 | 一级分类名（转账留空；支出/收入/借贷必填） | 严格匹配当前账本同 `detail_type` 且 `deleted=0` 的 `type_groups` |
| 4 | `小类` | 否 | 二级分类名（可空） | 非空时必须在该大类下唯一匹配存活 `categories` |
| 5 | `金额` | 是 | 非负定点十进制（**恒为账本主币 `details.amount_cents`**；2 位小数或 0 位整数） | 严格解析 `i64` 分（禁浮点），`0 <= cents <= MAX_CONVERT_AMOUNT_CENTS (1e13)`；无论普通行还是历史外币快照行，本列一律是权威主币 `amount_cents` |
| 6 | `账户` | 是 | 出账/主账户名（非空） | 严格匹配当前账本存活 `accounts` → `account_id` |
| 7 | `对方账户` | 转账必填 | 转入账户名（转账必填且 `!= 账户`；借贷可选；收支留空） | 匹配当前账本存活 `accounts` → `target_account_id` |
| 8 | `报销` | 否 | `""`/`待报销`/`已报销` | `bx_state (0/1/2)`；**兼容历史「收入+报销」行**：导出与导入对 `支出`/`收入`（含 `应付款`/`应收款`）均接受并无损保留 `0/1/2`，仅对 `转账`/`借贷` 拒绝非 0（UI 新建/编辑收口与 `set_bx_state_on` 禁非支出置非 0 独立生效） |
| 9 | `不计收支` | 否 | `""`/`是` | `not_include (0/1)` |
| 10 | `不计预算` | 否 | `""`/`是` | `budget_exclude (0/1)`（对齐 A13） |
| 11 | `收付状态` | 否 | `""`/`未付`/`已付`（仅 `应付款`/`应收款` 生效） | `paid (0/1)`；非预记行留空 |
| 12 | `借贷对方` | 否 | 成员名（仅 `借贷` 生效，ADR-0081） | 匹配当前账本存活 `members` 写 `detail_members` |
| 13 | `备注` | 否 | UTF-8 文本（支持 CSV 双引号与换行） | `remark` |
| 14 | `币种` | 否 | 普通行留空或等于目标账本主币 ISO（优先，大小写不敏感）/名；历史快照行为非主币 ISO/名，须命中库内 `deleted=0, enabled=1, decimals∈{0,2}, decimals_unknown=0` | 判定规则：历史外币快照行 ⟺ `币种` 非空且 `C != book_base`，或第 17/18 列任一非空。普通行第 17/18 列均空，入库 identity（`currency_id=0, currency_amount_cents=None, rate_x1000=1000, rate_e8=1e8, source="identity", date="", est=false`）；导出时普通行写主币 ISO、快照行写外币 ISO |
| 15 | `优惠` | 否 | 非负定点金额（仅 `支出`/`收入` 允许；`转账`/`借贷` 留空，对齐 B09） | `preferential_cents: i64` |
| 16 | `手续费` | 否 | 非负定点金额（仅 `支出`/`转账` 允许；`收入`/`借贷` 留空） | `fee_cents: i64` |
| 17 | `原币金额` | 否（快照必填） | 普通行留空；历史外币快照行必填（按 `C.decimals` 解析，`0 <= orig <= 1e13`） | `currency_amount_cents: Option<i64>`；导出普通行留空、快照行写 `currency_amount_cents` |
| 18 | `汇率x1000` | 否（快照必填） | 普通行留空；历史外币快照行必填，非负整数 `0..=MAX_RATE_X1000 (10_000_000)`（允许 `0`，如 VND 镜像） | `currency_rate_x1000: i64`；校验完全复用 [ADR-0077](ADR-0077-multi-currency-ledger.md) §12（基线 `csvio.rs:1900-1970`）：`base = 第 5 列` 为权威值不重算；`orig==0` 须 `base==0`（`rate_e8 = rate>0 ? rate*100_000 : 1e8`）；`orig>0 && base==0` 拒 `CSV_ERR:rate_underflow:`；`orig>0 && base>0` 走 i128 容差 `1_000_000*|base*1000 - orig*rate| <= orig*500_005 + tol_cents*1_000_000_000`（2 位主币 `tol=1`、0 位 `tol=100`），反推 `rate_e8 = round_div_half_up(base*1e8, orig)` 校验 `1..=MAX_RATE_E8`，落库 `source="tabular_v1", date="", est=true` |

标准 CSV 行示例（合成数据）：

```csv
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
支出,2026-08-15 10:30:00,餐饮,咖啡,71.23,招商银行,,,,,,,"海外咖啡",USD,,,10.00,7123
应付款,2026-08-16 09:00:00,居住,房租,3000.00,招商银行,,,,,未付,,"八月预记房租",CNY,,,,
```

### 3. 导出排除集合与明确不往返字段

1. **导出范围**：仅导出可重建的用户业务流水：`WHERE d.book_id = ?1 AND d.deleted = 0 AND d.detail_type IN (0, 1, 2, 3) AND d.from_src <> 5`（排除系统对账行 `detail_type = 4` 与退款子单/差额行 `from_src = 5`；拆分子单与合并结果本身为存活业务行会正常导出）。
2. **明确不随标准表往返字段**（必须在导入/导出页向用户如实说明）：
   - 照片附件（`img_json` — 走 `.rstar` 备份 / 照片导出 / 云同步）；
   - 退款子单与退款差额行（`from_src = 5`）及系统余额对账调整行（`detail_type = 4`）；
   - 组合账单分组关系（`combo_group_id` / `combo_name`，导出为独立分片行）；
   - 拆分/合并血缘（`split_parent_id` / `merged_into_id`）、明细关联组（`detail_links`）、核对标记（`checked`）、周期绑定（`cycle_id`）；
   - 成员分摊（v12 已退场）与借贷双币种异额（`target_amount_cents`）。

### 4. 单一导入校验、事务与统一签名

1. **缺失账户/分类严拒零新建**：遇目标账本不存在或重名的账户、大类、小类或借贷成员，**一律判为行级校验错误**并写入 `ImportReportDto.issues`（`CsvRowIssueDto { line, code, reason }`），绝不自动创建账户/分类/成员。
2. **整单事务（All-or-Nothing）与 `ImportReportDto.total` 复用**：先完整解析并校验全部数据行；**任一行错误即整文件拒绝、零写入数据库**，复用现有 `ImportReportDto`（`api.rs:10376-10397`：**字段名恒为 `total`**，拒绝时 `imported = 0`、`skipped = error_count`、`batch_id = 0`、`issues` 最多 200 条，不改名）；全部通过后在**单事务**内入库（`from_src = 4`）、写 `import_batches(source = 'csv' | 'xlsx')`、写指纹 `import_fp:{book_id}:{sha256}`、重算涉及账户余额并返回 `{ total, imported, skipped: 0, batch_id, issues: [] }`。
3. **统一 Bridge 签名**：
   - 新增 `import_xlsx(path: String, now_ms: i64, utc_offset_ms: i64, allow_duplicate: Option<bool>) -> Result<ImportReportDto, BridgeError>`，与 `import_csv`（`api.rs:12545`）参数顺序与类型 100% 一致；
   - 两者均由 `fx::ensure_book_writable` 门禁保护（`legacy_audit_pending` 只读本拒写）；
   - **XLSX 安全红线**：基于既有 `zip = 7.4.0`，单 XML 条目 `.take(16 MiB + 1)`、单表上限 50,000 行、拒绝外部 DTD/Entity。
4. **重复指纹与旧导出断代**：
   - 判重键仅用 `(book_id, 源文件字节 SHA-256)`（移除旧 ADR-0049 的映射列字段身份），默认拒绝并报原批次号，`allow_duplicate = Some(true)` 放行；
   - 旧 Rstar CSV v4（14 列）与旧 6 表 XLSX（10 列）不再被 App 直接导入：表头校验返回 `CSV_ERR:invalid_header:` / `XLSX_ERR:invalid_header:`，指引用户使用 Conversion Skill 转换。
5. **历史 `xxjz-*` 数据只读保留**：库内已有 `source LIKE 'xxjz-%'` 批次及明细零删除；`undo_import_batch` 对 `source LIKE 'xxjz-%'` 返回只读历史归档不可撤销提示。

### 5. Conversion Skill 与隐私边界（WP-08）

离线 Skill（规划路径 `skills/rstar-ledger-converter/`，冻结规范规划路径 `docs/import/standard-ledger-v1.md` + `.sha256` 并配置 `.gitattributes` `docs/import/** -text` 固定 LF）覆盖微信支付、支付宝、小星记账、钱迹、鲨鱼记账、随手记、银行卡对账单，以及 **旧 Rstar CSV v4 / 旧 6 表 XLSX** 转换映射：

- 脚本要求：Python 3.8+ 纯标准库、`Decimal` 严禁浮点、零联网、零第三方依赖、只读输入不回写、错误输出脱敏（不回显备注/金额/绝对路径）；
- **诚实隐私边界**：必须在 `SKILL.md` 明文说明「Skill 内全部 Python 脚本零联网、零依赖、只读本地执行；若用户在云端模型 harness 中使用，模型对话上下文受对应服务商隐私条款约束，敏感账单优先选用本地离线模型并仅以本地脚本校验替代上传」；
- 门禁脚本（规划路径 `scripts/check-import-skill.sh`）将接入 `scripts/gate.sh`。

### 6. `scripts/test-floor.txt` 显式例外

相对 [ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md) §13「`test-floor.txt` 只升不降」约定，本 ADR 记录**一次性显式例外**：WP-06 删除旧导入器专属测试时（当前基线 `1144`），允许**同提交**按「删减旧导入测试数 vs 新增标准导入测试数」的真实总用例数更新 `scripts/test-floor.txt`，并在提交说明中逐项记账。严禁借例外删除任何活测试或用空断言凑数；WP-07 起恢复只升不降。

## 影响（迁移、兼容、测试）

- **依赖与体积**：移除 `heed`/`flatbuffers`/`clap` 与 `vendor/lmdb-master-sys/`，消除 Android 交叉编译 LMDB 补丁包袱。
- **用户升级影响**：历史 `xxjz-*` 账单完整保留且可正常记账/查看/备份；仅旧导出文件（CSV v4 14 列 / 6 表 XLSX 10 列）需经 Conversion Skill 转为 18 列标准表后导入。
- **与 ADR-0081/0083 的关系**：修订 `ADR-0081 §12`（导出列断代）、`ADR-0081 §13`（`test-floor` 例外）、`ADR-0083 §7.3/§8`（导出格式与历史外币快照策略）。
- **验收测试（全合成数据）**：18 列标准 CSV 与 XLSX 导出→导入往返（含系统/退款行排除、USD 7.1234 / JPY 24.199 / VND `rate_x1000=0` 无损往返、历史 `收入+报销(bx_state=1/2)` 往返、`应付款`/`应收款` `is_pre=1` 往返、缺失账户/分类整单拒绝零新建、单行错整单回滚、`ImportReportDto.total` 与 `issues`、重复指纹与撤销、XLSX Zip-Bomb 防护、旧表头拒绝、历史 `xxjz-*` 只读不可撤销）。

## 备选与否决理由

- **Q1 选项 A2（纯 16 列，移除 17–18 列）**：会导致历史外币快照无法随表格导出，只能靠 `.rstar`/`.db` 备份恢复；owner 已否决并选定 18 列。
- **Q1 选项 B（维持 CSV 14 列 + XLSX 6 表 10 列并新增 6 表 XLSX 导入器）**：长期维护两套分裂列集合，Skill 须双轨转换；owner 已否决。
- **保留重复「基准金额」列（19 列）**：与第 5 列 `金额` 语义重复且易错列；已删除，定稿 18 列。
- **导入时自动创建缺失账户/分类**：易因命名微小差异产生脏账户/脏分类且与 A06（模板按名映射不自动建项）冲突；否决。

## 风险与基线核对说明

- **基线核对已证实**：11 个旧导入 API 与 9 个旧 DTO 行号、`import_csv`（`api.rs:12545`）、`ImportReportDto.total`（`api.rs:10376-10397`）、`parse_type`（`csvio.rs:1982-1990`）、`MAX_CONVERT_AMOUNT_CENTS`/`MAX_RATE_X1000`/容差公式（`csvio.rs:1895-1970`）、`scripts/test-floor.txt = 1144` 均已在基线 `18d3bca` 核实。
- **已知差异备注**：本 ADR 中标准导入历史外币快照行的 `currency_rate_source` 拟写 `"tabular_v1"`（区别于旧 `"csv_v2"`），WP-06 实施时须确保 `fx` / 审计 / 报表模块对 `"tabular_v1"` 与 `"csv_v2"` 同等兼容（按非空/估算快照处理）。
- **审批门（M-GATE）**：Q1 已由 owner 于 2026-12-19 定案；本 ADR 全文获 owner 明确书面批准后方可解锁 WP-06 实现。
