# ADR-0107：统一账单导入导出包（`ledger-package-v1`）与入口 / 转换 Skill 契约

- 状态：已批准 / 生效（owner 2026-12-27 已批准公共边界与规划 v2 方向，含保留旧图片 API；经 A/B v3 delta 复核修订至 v4，无待定项）
- 日期：2026-12-27（基线 `main` @ `f323124393bfb5a4ef03de6a7827df0574e15643`，公开基线 `v1.91.0+16`）
- 关联：[ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)（标准单表）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（错误前缀注册表）、[ADR-0092](ADR-0092-standard-photo-ledger-package.md)（`photo-package-v1` 契约）、[ADR-0095](ADR-0095-standard-ledger-v2-and-export-preflight.md)（`standard-ledger-v2` 与导出预检）、[ADR-0096](ADR-0096-import-row-skip-and-batch-undo.md)（坏行跳过）、[ADR-0097](ADR-0097-account-init-package.md)（`rstar-account-init-v1`）、[ADR-0098](ADR-0098-import-missing-items-confirm-and-create.md)（缺项建项）、[ADR-0105](ADR-0105-skillhub-github-import-text-only-skills.md)（Skill 纯文本合规与物化）；并行关联：事项 110 拟落 ADR-0106，待其落库后补相对链接（自动记账开关与规则页重设计）；另注：本次不改动 ADR-0082 的规则目录与备份行为。

## 背景

1. `v1.91` 已公开的导入导出页（`app/lib/src/pages/import_export_page.dart:2837-3018`）存在 3 个割裂的导入入口（标准账单 CSV/XLSX、账户初始化清单 CSV、带图片账单包 ZIP）与 5 个导出入口（CSV、标准 XLSX、账户初始化清单、图片 ZIP、带图片账单包 ZIP），且导入导出页混入了「自动记账规则 Skill」。
2. 用户从其他记账 App 迁移数据时，需要把账户清单、交易流水与账单图片一次性打包迁移；其他 App 导出文件常缺失部分字段（如大类、账户、具体时分秒或账户类型），现有 `photo-package-v1/v2` 不含账户初始化且不提供缺项映射/坏行跳过，用户被迫拆步操作或整包失败。
3. 导出侧的「导出图片 ZIP」（`export_photos_zip`，`api.rs:6857-6864`、`photo_export.rs:28`）仅打包图片与文件名清单，无账单行对应；全仓检索确认它仅在 `import_export_page.dart:1929-1983,3000-3009` 与测试中调用，不被备份、恢复或云同步依赖。
4. 账单转换 Skill（`skills/rstar-ledger-converter/SKILL.source.md`）当前 32,027 B / 185 行，已逼近 `scripts/package_skillhub.py:98-99` 的 `32,768 B` 上限，且缺乏面向新手的首答 6 步教程、统一 ZIP 打包与四重防模型改账护栏。
5. 8 份既有导入规范（`docs/import/{standard-ledger-v1,standard-ledger-v2,photo-package-v1,photo-package-v2}.{md,sha256}`）已在 `scripts/check-import-skill.sh:68-76` 冻结 SHA-256，严禁原地修改；`docs/import/standard-ledger-v2.md:150,155,157` 与 `crates/rstar-storage/src/export_preflight.rs:651-657,694-702,850-852,859-861` 对 `group_id IS NULL` / `account_id` 缺失保持 blocking 零文件。

## 决策

### 1. 新增统一标准账单包规范 `ledger-package-v1`（冻结规范零改）

- 新增 `docs/import/ledger-package-v1.md` 与 `docs/import/ledger-package-v1.sha256`（UTF-8 无 BOM + LF），Batch 0 同步镜像至 `skills/rstar-ledger-converter/references/`，Batch 4 纳入 `scripts/check-import-skill.sh` 字节一致校验；**8 份旧冻结导入规范字节零变动**。
- 容器顶层白名单：`manifest.json`（必填，严格 JSON，≤1 MiB，`format = "rstar-ledger-package-v1"`）、**3 类可选固定成员**（`accounts.csv`、`ledger.csv` 或 `ledger.xlsx`、`photos.csv`）及 `photos/` 目录树下的安全条目（允许空 `photos/` 目录与合法路径图片文件）；历史 `photo-package-v1/v2` 分支单独允许可选顶层 `export-manifest.json`。`accounts.csv` 与 `ledger.*` 至少存在其一。
- `manifest.json.contents` 声明 3 类可选固定成员对应的 5 个字段：**只要存在 `photos.csv` 文件（含仅表头）或任意 `photos/**` 文件条目，`contents.photos_manifest` 即必填**；无 `photos.csv` 且无任意 `photos/**` 文件条目的零图包省略该字段；空 `photos/` 目录本身不构成声明条件。导出包固定省略 `conversion` 字段以保证确定性字节唯一。
- 唯一 6 步校验顺序与错误码优先级：① ZIP 容器安全；② 顶层分类：含 `manifest.json` 且 `format == "rstar-ledger-package-v1"` 进入统一包，其他 `"rstar-ledger-package-*"` 固定 `package_version_unsupported`；无 `manifest.json` 且含 **`ledger.{csv,xlsx}` 恰一个 + `photos.csv`** 走历史 `photo-package-v1/v2` 严格兼容分支并**保持原 `PHOTO_PKG_ERR:<原码>`**；其余非法 ZIP 固定 `LEDGER_PKG_ERR:missing_manifest`；③ 顶层名称与安全路径白名单（不按引用筛图）不符固定 `invalid_package_layout`，双账单固定 `multiple_ledgers`；④ `contents` 与固定成员声明不一致固定 `invalid_manifest`；⑤ 无账户且无账单固定 `empty_package`；⑥ 成员解析与 `photos.csv` ↔ `photos/**` 一一对账（缺图 `missing_photo`，多余图 `orphan_photo`）。

### 2. 导入单入口分流（Q2=A）、零 NULL 严格隔离容错（Q3=B）与无损导出阻断（Q4=A）

- **单入口分流（Q2=A）**：导入 Tab 合并为唯一主入口（清晰说明支持标准账单包 ZIP、CSV 与 XLSX），按固定优先级静默分流：ZIP（统一包 > 历史 `photo-package-v1/v2` > 拒收 `missing_manifest`）> `.csv`（**先剥前导 UTF-8 BOM** 再比对首条非空记录 `#rstar-account-init-v1` → 账户初始化流程，否则标准账单 CSV）> `.xlsx`（标准账单 XLSX）> 其他格式拒收；各类错误文案隔离不混用。
- **零 NULL 容错与 `compat_mode` 唯一规则（Q3=B，不新增公共 API/DTO 字段）**：
  - 统一包 `ledger_package_*` 入口**仅当 `manifest.kind == "import"` 时**，由内部共享解析器固定以 `compat_mode = true` 执行 L3：非转账行缺 `大类`/缺 `账户` 按 `(kind, detail_type)` 归入 `blank_field_items`，用户必选映射已有项、创建新项或跳过，**严禁向 `details` 写入 `group_id=NULL` 或 `account_id=NULL`**；日期仅 `YYYY-MM-DD` 按本地当日 `00:00:00` 解析并在预检显式计数提示；`accounts.csv` 缺 `类型` 入 `missing_account_kinds` 强制用户逐条选择 `0..7`。
  - 统一包 **`manifest.kind == "export"`** 固定以内部 `compat_mode = false` 严格校验（`group_required`/`account_required`/`date_invalid`/`account_type_invalid`，不得靠容错回导）。
  - 全部既有独立入口（`import_csv`/`import_xlsx`/`import_preflight`/`import_commit_*`/`account_init_*`）与历史 `photo-package-v1/v2` 固定内部 `compat_mode = false`，保持 100% 原严格行为与旧错误码（仅日期 CSV 仍报 `date_invalid`），冻结 `crates/rstar-storage/src/export_preflight.rs` 零修改。
- **导出阻断（Q4=A）**：`ledger_package_export_probe` 与 `ledger_package_export_begin` 按固定顺序检查：① 账本存活；② 既有 `export_preflight`（`EXPORT_ERR:*` 零文件）；③ 业务行 `<= 50,000`（`tabular_import.rs:62`、`photo_export_package.rs:267,295`）且存活账户 `<= 2,000`（`account_init.rs:34`），任一超限返回 `LEDGER_PKG_ERR:export_limit_exceeded` 零文件；④ 非主币/同名存活账户阻断裸码 `account_export_foreign_currency` / `account_export_duplicate_name`（与 `account_init_export` `account_init.rs:28-30` 一致，零文件）；⑤ 0 账户且 0 流水返回 `LEDGER_PKG_ERR:empty_package`。

### 3. 账户成员同事务语义、仅账户包与批次撤销边界（局部扩展 ADR-0097）

- 独立调用 `account_init_preflight` / `account_init_commit` / `account_init_export` 时，保持 `ADR-0097` 与 `docs/import/rstar-account-init-v1.md:11-12` 的顺序流程与严格语义完全不变。
- 作为 `ledger-package-v1` 成员导入时，在统一包单写门短事务内先于流水应用（复用 `account_init.rs:641-657` 的 `is_autocommit` 模式抽离内部 in-tx 内存成员提交 helper，直接校验成员字节 SHA），并同步更新非冻结文档 `docs/import/rstar-account-init-v1.md`（及 Skill 副本）明示该边界。
- 仅账户包（无 `ledger.*`）不写 `import_batches` 与账单指纹（`ledger_report = None`，无批次撤销入口）；含账单成员的统一包写 `import_batches`（`source = 'package_csv' | 'package_xlsx'`，零 schema 迁移，维持 v13），`undo_import_batch`（`csvio.rs:617-693`）仅软删该批次流水及挂接图片并重算余额，**新建账户保留不删**，UI 撤销确认弹窗与批次详情必须明示。补图模式（`SupplementExisting`）显式忽略包内 `accounts.csv`。

### 4. Bridge API / DTO 与 `LEDGER_PKG_ERR:` 错误前缀

- 新增 8 个公共 Bridge API（定义在 `crates/rstar-bridge/src/api.rs`，实现在 `crates/rstar-bridge/src/api_impl/ledger_package.rs`）：`ledger_package_preflight`、`ledger_package_import_{begin,poll,cancel}`、`ledger_package_export_{probe,begin,poll,cancel}`（均不新增公共 `compat_mode` 参数）。
- 新增 DTO 严格遵守 FRB 2.13.0（不用 `Option<Option<T>>`），组合复用既有 `AccountInitPreflightDto`、`ImportPreflightDto`、`ImportItemResolutionDto`、`PhotoImportModeDto`、`PhotoImportStateDto`、`PhotoImportConflictRowDto`、`PhotoExportStateDto`、`PhotoExportSkippedPhotoDto`、`CsvRowIssueDto`。
- 在 `ADR-0089` §4 错误前缀注册表追加 **`LEDGER_PKG_ERR:`**（统一包 `photos.csv` 使用 `invalid_photos_header`/`invalid_photos_row`；旧 `photo-package` 分支保留 `PHOTO_PKG_ERR:`），并在 `app/lib/src/format.dart` 同时路由 `LEDGER_PKG_ERR:` 与裸码 `account_export_duplicate_name`/`account_export_foreign_currency` 到中英 `l10n.dart`（统一前缀 `ledgerPackage*`），严禁 UI 泄露原始技术码或内部术语。
- 所有改 Bridge 批次必须重生成 FRB 绑定（`api.dart`、`frb_generated.dart`、`frb_generated.io.dart`、`frb_generated.web.dart`、`frb_generated.rs`）、重编双 ABI `librstar_bridge.so`（`arm64-v8a`、`x86_64`）并刷新 `scripts/native-artifacts.lock`。

### 5. `export_photos_zip` 原子清理与旧 API 保留边界（Owner 已定）

- **在 B2 原子清理无 UI 入口的 `export_photos_zip`（Rust + Flutter 同批，确保 B2 与后续 B3B 均能通过 `flutter analyze && flutter test`）**：删除 `crates/rstar-storage/src/photo_export.rs`、`crates/rstar-storage/src/lib.rs:24-25`（`pub mod photo_export;`——**严禁删除 `:26-27` `pub mod photo_export_package;` 与 `:28-29` `pub mod photo_package;`**）、`api.rs:6261-6270`（`PhotoZipDto`）、`api.rs:6857-6864`（`export_photos_zip`）、`api_impl/photo.rs:693-709`、`import_export_page.dart:1929-1983,3000-3009`（含相邻一个 `_divider()` 去重）、`l10n.dart:2307-2314,7868-7873,13099-13106`、`l10n_test.dart:866-870` 及 `import_export_page_test.dart:1361-1379` 的旧图片 ZIP 断言。
- **2.0 过渡期完整保留既有旧 API**：保留 7 个 `photo_import_*`/补图/清理 API（`api.rs:6763-6816`）、4 个 `photo_export_*` API（`:6820-6854`）、3 个 `account_init_*` API（`:1499-1537`）与 `photo_export_package.rs`，保证 Q2-A 分流、`v1.91` 兼容测试与 `scripts/check-write-gates.py:154-186,306-310,416-420` 冻结契约零破坏；同时在 `check-write-gates.py` 新增 `LEDGER_PKG_IMPORT_APIS`（4 项）、`LEDGER_PKG_EXPORT_APIS`（4 项）审计及 3 个具名 `self_test`（`self_test_ledger_package_readonly_audit`、`self_test_ledger_package_import_single_gate`、`self_test_ledger_package_panic_cleanup`）。

### 6. 导入导出 UI 收敛与规则 Skill 迁移落点（Q5=A，B3B→B3A 兼容拆分）

- **B3B 兼容性新增**：在 `app/lib/src/skill_links.dart` 新增 `kLedgerConverterSkillLinks`/`kRuleAuthorSkillLinks` 与 `RuleAuthorSkillCard`，将「自动记账规则 Skill」挂载到 `AutoBookkeepingView`（`app/lib/src/pages/auto/auto_bookkeeping_view.dart:256-257,653-670`）「规则」分组 `_rulesEntryCard` 下方独立 `AppCard`（稳定测试键 `auto_rule_skill_card` / `auto_rule_skill_copy`，仅 GitHub 链接复制按钮、无 SkillHub）；B3B 阶段保留 `kSkillDownloadLinks` 与 `SkillLinksCard` 双入口行为不变，确保未改动的导入页及其测试通过。不修改 `auto_rules_page.dart`、`auto_subscription_page.dart`、`auto_bookkeeping_page.dart`。
- **B3A 导入导出收敛**：导出 Tab 严格收敛为 3 项（导出 CSV、导出标准 XLSX、导出标准账单包 ZIP），清理 `_exportAccountInit`（基线 `:1485`, tile `:2989-2998` 及相邻分隔线）与 `_exportPhotoPackage`（基线 `:2496`, tile `:3010-3018` 及相邻分隔线）；导入导出页改用 `kLedgerConverterSkillLinks`（更新 `l10n.dart:8427` 文案，仅 GitHub 复制、无 SkillHub）并清理 `skill_links.dart` 旧 `kSkillDownloadLinks`/卡片规则分支；备份页（`.db`/`.rstar`/云同步）保持独立零改动。

### 7. 账单转换 Skill `2.0.0`、独立子命令契约、四重防改账与同步节奏（Q6）

- **单一版本源 `2.0.0`**：B4 升级 `skills/rstar-ledger-converter/VERSION`，放开 `scripts/package_import_skill.py:87-88` 的 `major == 1` 硬门禁（改为仅校验 SemVer `MAJOR.MINOR.PATCH`；`scripts/package_rule_skill.py:126` 属规则 Skill 不动），并原子同步 `skills/rstar-ledger-converter/scripts/ledger_common.py:39`、`skills/rstar-ledger-converter/scripts/self_test.py:324,328,329,355,356,359,361,3003,6017`、`scripts/check-import-skill.sh:231,320,1383,1386,1388,1396,1400`（及 `:95-112`/`:542-611` 必含清单）、`skills/rstar-ledger-converter/references/onboarding.md:82,92`、`docs/skills/quick-start.md:118,219,227`、`scripts/skill-distribution.json:19,26`、`app/lib/src/skill_links.dart`（仅改转换 Skill `version` 常量为 `2.0.0`，规则保持 `1.1.0`）、`app/test/skill_links_test.dart:32,45,104,132,222`（App 常量 == `VERSION`）与 `app/test/import_export_page_test.dart:545`（`:474,:499` 同步或派生）；B5 收尾同步 `docs/maintenance/pitfalls.md:284-289,409`（`:409` 改为 GitHub-only）与 `docs/maintenance/release.md:337`；`SKILL.source.md` 遵守 `package_skillhub.py:658` 不硬编码 SemVer。
- **瘦身、首答 6 步教程与现网子命令隔离**：重构 `SKILL.source.md`（从 32,027 B / 185 行降至 ≤18 KiB，保留 `check-import-skill.sh:222-227` 专项锚点），顶部硬性指令要求首次唤醒/问用法/未给源文件路径时先输出完整 6 步新手教程并指向纯文本 `references/beginner-guide.md`（首句已给路径先附 3 行速览再探查）。**严格保留现网 `safe_convert.py preview/confirm/run/verify/missing-items` 原 CLI、Schema（`rstar-mapping.v1`/`rstar-artifact-receipt.v1`）与 70 项自测完全不动**；统一包链路新增专用子命令 **`confirm-package`** 与 **`verify-package`** 及独立文件名/Schema（`rstar-ledger-package-mapping.v1` / `rstar-ledger-package-accounts.v1` / `rstar-ledger-package-receipt.v1`），互不混用。
- **四重防模型改账硬防线（Batch 4 独立实现与 5 具名负例验收）**：
  1. **映射与执行分离**：明文禁止模型手写或修改最终交易数据行与账户余额；模型仅产出独立草案文件，必须经用户本地交互执行 `safe_convert.py confirm-package`（终端输入 `CONFIRM`，拒绝 `--yes`/非 TTY 退出 `2` `non_interactive_rejected`，支持 `--accounts-draft`/`--accounts-out` 同步确认账户草案）并绑定源/表头/上下文 SHA 与规范化 `mapping_sha256` 后才允许 `build_ledger_package.py` 生成（未确认拒绝 `mapping_unconfirmed`；`--source` 为含图 ZIP 与 `--photos-dir` 互斥拒绝 `conflicting_photo_sources`）。
  2. **行数 + 分类型 `i64` 金额硬对账**：`build_ledger_package.py` 与 `verify-package` 均从 `--source` + 确认映射（+ 可选确认账户）+ `--context` 重算 `source_rows == output_rows + excluded_rows`，并分项精确核对支出/收入/转账/借贷总分值（`total_*_cents`），差 1 分或静默删行即拒绝（`artifact_amount_mismatch` / `artifact_row_count_mismatch`）。
  3. **缺字段与推断显式透明、禁止伪造**：源缺列留空并如实写入 `manifest.json.conversion.missing_fields_declared`；`inferred_count` 仅计经确认规则的确定性归一；严禁伪造期初余额、信用额度、账单日/还款日、分类或具体时间（`fabricated_field_rejected`）。
  4. **4 层 SHA-256 回执重算 `verify-package`**：独立回执绑定源、确认映射（与 `mapping_sha256` 同值）、产物 ZIP 及 `members_sha256`（实际存在成员精确键值对，缺省可选成员省略键），`verify-package` 解包逐字节重算，事后改一行或改回执必拒 `artifact_mismatch`。
- **同步推送节奏**：新增 `inspect_source.py`、`build_ledger_package.py`、`validate_ledger_package.py`（`scripts=15→18`，遵守 `self_test.py:380-396` AST 纯度）并保持 `ADR-0105` 纯文本物化合规；**必须等 App 2.0 具备统一包导入能力且获 owner 明确授权后，再执行 `scripts/sync_skill_repos.py --push SSRYLJRSS`**。

### 8. 安全边界、锁序与硬限额

- 锁序固定为 `recovery gate → PENDING_MIGRATION → CONN → 写门 → 照片代写锁 → staging 原子落位`；导入锁外 staging、单写门短事务 + `source_sha256` TOCTOU 复核 + 失败/panic 全回滚；导出只读零写门零 DML、流式写 `.part` + 原子 rename + 确定性 ZIP 字节。
- 硬限额与 `photo-package-v2` 对齐：ZIP ≤64 MiB、条目 ≤2,500、单图 ≤8 MiB（导出仅跳过）、随包图 ≤2,000 张、图解压总字节 ≤128 MiB、`photos/**` >64 KiB 压缩比 ≤100:1（`photo_package.rs:68-69`）、`manifest.json` ≤1 MiB、`photos.csv` ≤8 MiB、`ledger.*` ≤50,000 行、`accounts.csv` ≤2,000 行、跳过清单合计 ≤5,000 条、空间预留导入 `total_photo_uncompressed_bytes + 40 MiB` / 导出 `accounts_csv_bytes + ledger_csv_bytes + included_photo_bytes + manifest_bytes + 8 MiB`。

## 影响（迁移、兼容、测试与风险）

- **数据库与 `v1.91` 兼容**：零 schema 迁移（维持 v13）；库内 `import_batches`/`photo_supplement_ops` 完全保留（旧批次可撤销，历史 `xxjz-*` 只读）；单入口兼容 `v1.91` 带 BOM 账户初始化 CSV、旧 `photo-package-v1/v2` ZIP 与标准 CSV/XLSX。
- **关联文档与并行协调**：B0 更新 `ADR-0089` §4、`ADR-0092`、`docs/import/rstar-account-init-v1.md`、`docs/README.md:19`、`docs/adr/README.md`；B5 收尾更新 `docs/history/CHANGELOG.md`、`docs/maintenance/release.md:337`、`docs/maintenance/pitfalls.md:284-289,409`。与事项 110 共享 `docs/adr/README.md`、`app/lib/src/l10n.dart`、`app/lib/src/format.dart`、`scripts/native-artifacts.lock`、`scripts/test-floor.txt` 及 FRB/双 ABI `.so`；采用 `ledgerPackage*`/`autoRuleSkill*` 前缀隔离，建议按 `110 → 111` 顺序合入（或任一先合后另一方 rebase + 重生成 FRB/双 ABI + 跑 `gate.sh`），且 Batch 0 须通过 `bash scripts/check-docs.sh`（不链接未落库的 0106）。
- **主要风险与缓解**：① `SKILL.source.md` 32 KiB 门禁通过先瘦身 ≤18 KiB 化解；② Skill 首答教程运行期行为通过人工/harness 冒烟补充静态断言；③ 无真机/模拟器时真机对账项如实标 `UNVERIFIED`。

## 备选与否决理由

- **Q3-A 允许 `group_id=NULL`/`account_id=NULL` 落库并放宽 `export_preflight.rs`**：与冻结 `standard-ledger-v2`（`export_group_missing` / `export_ref_deleted`）及标准导入直接冲突；否决。
- **新增公共 `compat_mode` API 参数**：扩大 Bridge 公共边界且易被误传；改为按 `manifest.kind == "import"` 内部固定推导，否决新增公共参数。
- **复用旧 `safe_convert.py confirm/verify` 同名子命令与旧 Schema**：与既有 70 项自测及 `onboarding.md` 冲突且无法区分新旧确认件；改为独立 `confirm-package`/`verify-package` 与独立 Schema，否决覆盖旧命令。
- **同批删除旧 `photo_import_*`/`photo_export_*` API**：破坏 `check-write-gates.py:154-186` 冻结清单；按 owner 决定 2.0 过渡期保留；否决同批删除。
- **Q5 落点 B（放进 `AutoRulesPage` 顶栏或订阅页）**：与事项 110 已封板 IA 冲突；否决。
- **先于 App 2.0 推送 Skill `2.0.0` 到独立仓**：会导致 `v1.91` 用户产出无法导入的新包；否决。

## 验收

1. **自动化门禁**：`bash scripts/gate.sh` 全绿（**不得**使用 `GATE_SKIP_ANDROID=1`），含 `bash scripts/check-docs.sh`、`cargo test --workspace`（`scripts/test-floor.txt` 按实际新测试数抬高 >1126；含 Q3-B 三组隔离断言、2000/2001 账户导出上限、保留旧 API 回归）、`flutter analyze`、`flutter test`（含 `320×640 + 2.0x textScale`/48dp/`Semantics`/零技术码与内部术语/导出阻断零文件/GitHub-only 无 SkillHub/App 常量==`VERSION`/`skill_links_test.dart:32,45,104,132,222`/`import_export_page_test.dart:545`）、`rg "exportPhotosZip|export_photos_zip|_exportPhotos"` 0 命中、`python scripts/check-write-gates.py`、`bash scripts/check-import-skill.sh`（8 份旧冻结 SHA 零变动 + `ledger-package-v1` 校验 + `scripts=18` + `2.0.0` 打包通过）、`python scripts/package_skillhub.py --check`、`python scripts/sync_skill_repos.py --check`、`sha256sum -c scripts/native-artifacts.lock`。
2. **Skill 兼容、防幻觉与首答运行时冒烟**：旧 `safe_convert.py confirm/verify` 70 项自测全过；新 `confirm-package` 拒绝 `--yes`/非 TTY（退出 `2`）；新旧文件/Schema 互斥回归；5 具名负例（未确认 mapping、差 1 分金额、静默删行、伪造期初/信用额度/分类、篡改成员或回执 SHA）全部被 `build`/`verify-package` 拒绝返回稳定码；真实 harness/人工首次唤醒 Skill（未给路径）实测首条回复完整输出 6 步小白教程并指向 `references/beginner-guide.md`。
3. **真机 / 模拟器验收**：仅使用合成数据完成 Skill 产出统一包 → 导入（含缺项映射与图片）→ `adb shell sqlite3` 核对账户/明细/批次/`img_json` 零 NULL 与余额对账 → 导出标准账单包 ZIP → 导回空账本业务无损往返 + `v1.91` 旧包/BOM CSV 回归 + 备份页 `.rstar`/云备份冒烟 + **6 张具名截图**（单入口、统一预检、`320×640+2.0x` 窄屏预检、3 导出项、规则 Skill 卡、Skill 首答教程，不入库）；无设备时如实标 `UNVERIFIED`。

> **2026-12-31 修订注记（转换 Skill 3.0.0）**：转换 Skill 改为纯格式文档，仓库源仅保留
> `VERSION`、`SKILL.source.md`、`references/format-spec.md`；18 个脚本、33 个示例、4 个模板、
> 10 个测试向量与 27 篇旧参考全部删除，不再内置打包/自测/校验脚本。
> 标准账单 v1/v2、账户初始化与统一账单包的公共契约、App 行为及冻结的 `docs/import/**`
> 均不变；转换改由本机 Agent 写一次性脚本并做结构与金额对账，以 App 只读预检为准。
