# ADR-0083：单币种账本方向与纯数字显示层收敛

- 状态：**已接受（2026-12-18；owner 已确认口径，B1–B4 已实施）**。本 ADR 为单币种方向（B1/B2/B3/B4）的前置决策记录；公共边界不变（不改 schema/DTO/FRB 签名/CSV 列/备份格式/包名/JNI 符号）。2026-12-19 局部修订已获 owner 批准生效（§3 第 5 条 A06 模板按名映射、§7.3/§8 第 3 条对接 Q1 18 列标准单表与历史外币快照导出策略，待实施）。
- 状态注记（2026-12-22，ADR-0094）：保留单币种/显示契约；仅描述 `AutoPanel` 0 位小数显示限制/原生面板契约的条文（如 §4 第 3 条、§7 第 2 条、§8 第 5 条）不再适用，由 ADR-0094 取代，新面板由共享格式化与 `l10n.dart` 承担。
- 日期：2026-12-17（草案）；实施：B1–B4（2026-12-17 ~ 2026-12-18）。
- 相关：ADR-0077（多币种账本与汇率，本 ADR 修订其 §7 显示与 Stage 1 外币记账入口口径，保留其余条文）、ADR-0081（schema v12 清理式迁移，CSV v4/DTO 保留不变，旧外币明细展示/编辑按本 ADR）、ADR-0082（自动记账规则目录/覆盖/备份，无展示边界改动）、ADR-0027（本地日历区间）、ADR-0037（v5.2 UI 视觉）、ADR-0031（非人民币账本设计门）。
- 依据：owner 已确认的单币种口径（2026-12-17）与两路复查通过的实施方案。
- 范围：全部 Dart 显示层、只读页、输入后缀、跨账本对比与搜索、旧保存筛选归一、模板/旧外币明细的 UI 兼容策略、升级提示在 app 层的配置键、0 位小数展示修复范围；不新增 Rust 拒绝/迁移校验。

## 背景

1. ADR-0077 Stage 1 上线后，记账页可经币种轮盘选外币、金额右侧显示 `符号 ISO`、明细行可显示原币 + 折算两行与币种胶囊，多个页面各自挂 `CurrencyPill`。这与 owner 已确认的「一个账本只能用一个货币、只读金额只显示数字（仅首页本月结余 Hero 保留账本币种胶囊）」方向冲突。
2. 现有显示用 `MoneyText`/`moneyTextOf` 默认附带 `¥ CNY` 风格单位，导致胶囊、符号/代码、单位后缀在不同页面重复出现且易漏改；逐调用点传 `showUnit: false` 无法保证未迁移页面收敛。
3. UI 写入当前仍暴露币种轮盘、换算预览、最近币种等入口，保存按所选币种写快照；但 owner 口径为本阶段 UI 写入固定按当前账本主币直记，不换账本币种、不做存量换算。
4. Rust 桥接/CSV v2/v4/旧备份/复制路径仍保留多币种兼容行为；本阶段不把它收紧为数据库不变量，只做 UI 写入约定 + 展示/编辑兼容归一，并在 ADR 中如实列明边界与已知限制。
5. 跨账本对比标题带 ` · code`、跨账本搜索用根 `CurrencyScope` 小数位而非目标账本、旧保存筛选带 `currencyId` 可能过滤掉新的 identity（`currency_id=0`）明细、0 位币种在回收站/图表/迁移预览/自动通知处仍有两位显示问题。

## 决策

### 1. 口径：一个账本一个主币种

1. 一个账本的主币种就是 `books.currency_id`（Plan B：该账本全部 `_cents` 金额列均为主币种 1/100 主单位）。有效显示币种仍由 Rust `display_currency_for_book` 唯一判定：`currency_id != 0 && currency_audit == 1` 的旧非 RMB 待审计只读账本显示 CNY/2 位且保持只读；其余按书币种。Dart 继续经 `displayCurrencyForBook*` 做字段映射，不二次判定。
2. 新建账本仍可选币种（自助选择器/`CurrencyWheelPicker` 仅用于此），但**本阶段不提供更换账本币种入口、不做存量换算**；已有账本保持当前 `books.currency_id`（默认 CNY，既有非 CNY 保持）。不新增「主币种」设置；编辑账本币种仍禁用。
3. 币种管理页、FX 设置/历史汇率/手动覆盖、`currencies` 目录与 `decimals` 保留现状；`CurrencyScope` 仍提供当前有效显示币种与目录。`fx_recent_currency_ids` 配置键/API 保留（新建账本表单等既有写入不动），但记账页不再读取/更新「最近币种」。

### 2. 显示层：纯数字为固有行为，仅首页 Hero 保留胶囊

1. 所有只读金额**只显示数字**：保留小数位（0/2）、千分位、负号/显式符号、既有数字样式/对齐/颜色/布局，不重做视觉；不显示币种符号、ISO 代码、单位后缀、胶囊。旧 `DetailDto.currency_note` 字段与 DTO 保留不变，只读页不再展示该旧原币提示串。
2. **唯一展示币种文字处**是首页「本月结余」Hero 右上角的账本币种胶囊（`CurrencyPill` / `CardCurrencyHeader`，显示当前有效账本币种代码，含 `CurrencyPillTier.balance`）。其余页面/组件（列表、日历、日卡、搜索、筛选、预算、账户、图表、封面卡等）不得出现币种胶囊，也不得拼接 `code`/`symbol`/`unit`。
3. 实现采用「数字为固有行为」：`MoneyText` 与 `moneyTextOf` 恒输出纯数值，删除 `showUnit` 参数/字段与 `currency.unit` 拼接；`formatMoney`/`formatMoneySigned` 删除 `unit` 参数；`currency` 参数仅用于取 `decimals ?? 2`。`moneyNumberTextOf`/`moneyInputTextOf`/`formatMoneyNumber`/`formatCents` 保留。
4. 删除旧折算展示组件与解析：`currency_display.dart`、`currency_amount_block.dart`（`CurrencyAmountBlock`、`_ConvertedLine`、`CurrencyInlineAmount`、`resolveDetailAmount`/`CurrencyResolution`）与对应测试。`moneyKindForDetailType`/`explicitSignForDetailType` 与 `kTrailingAmountMaxWidth` 迁入 `money_text.dart`（或统一由该文件导出）；`CardCurrencyHeader` 迁入 `currency_pill.dart`。`CurrencyPill` 仅首页 Hero（及 debug 陈列页示例）使用。
5. `DetailRow` 不读 `currencyAmountCents`/`currencyId`/汇率快照：有 `detail` 时仅 `detailType 0/1` 由 `detailType` 定色（支出/收入），借贷（3）/系统（4）等其余类型保留调用方 `amountKind`（按 `detail.sign` 保留既有收支配色），显式符号取 `explicitSignForDetailType(detail.sign)`，金额恒为主币 `amountCents` 单行数字；无 `detail` 时沿用外部 `amountKind`/`signed`；`currency`/作用域只决定小数位；不再有 pending 占位或「加载失败」分支。
6. 跨账本对比：每个账本只显示 `book.name` + 数字，去掉 ` · code` 与单位；混合判定按**有效显示币种身份**（`effectiveCurrencyKey(CurrencyInfo) => '${code}/${decimals}'`，不能比较名义 `id`，因旧 `currency_audit=1` 非 RMB 账本显示 CNY/2 位但 `id` 仍为名义原币）去重后是否 >1；>1 才显示一条无币种代码/符号的提示（`reportCompareMixedCurrencyNotice`，文案不含「币种」字样）；同币种/单账本不显示。`reportCompareBooksHint` 同步改为不含「币种」字样。
7. 跨账本搜索：目标账本由 `SearchFilterResult.currency`（Dart 侧可选字段，不改 Rust DTO）携带目标账本有效显示币种；`SearchPage` 汇总与结果行用局部 `CurrencyScope`/显式 `currency` 按目标账本 `decimals` 格式化，无任何单位/代码；未指定时回退当前作用域。
8. 旧保存筛选归一：`SavedFilterStore` 读旧 JSON 时把 `currencyId` 一律归一为 `-1`，写回始终 `-1`；`SearchPage._applySavedFilter` 在搜索前防御性复制并把 `currencyId` 设为 `-1`，避免旧 `currencyId: 1` 在 SQL 过滤掉新 identity（`currency_id=0`）明细；`SearchFilterDto.currency_id` 与 SQL 字段保留不改，筛选页删除币种筛选 UI/状态/未用字段，`_buildFilter` 固定 `-1`。
9. 只读输入后缀：账户/预算/预算项/周期/应收/搜索筛选等金额输入框删除 `suffixText`/`suffix` 中的 `.unit` 单位；非币种后缀（如 `periodDay`/`cycleExecuteCount`/`installmentPeriods`）保留。`AmountInput`/`tryParseAmountText` 按 scope/目标币种 `decimals` 解析。
10. `l10n.dart` 新增/更新键全部中英成对；旧键保留并标注历史（`filterCurrency`/`filterAmountRangeNote`、3A-1 旧加载/折算语义键、`xxjzSheetCountAmount`/`xxjzSheetResultAmount` 仍在用且输出纯数字）。展示文案不得含币种符号/代码。

### 3. 写入约定与兼容归一（Rust 边界诚实化）

1. **本阶段只在 UI 写入口固定主币 identity（`currencyId: 0`）；不新增 Rust 拒绝/迁移校验，单币种是 UI 写入约定而非数据库不变量。**
2. UI 记账/编辑/模板/退款/组合/周期/账户/预算/搜索筛选金额输入等一律按当前有效显示账本币种的 `decimals` 解析，保存固定 `currencyId: 0`（`currencyAmountCents: 0`，identity 约定 `rate_e8=1e8`/`rate_x1000=1000`）。记账页隐藏币种轮盘、`create.currencyUnit`、换算预览、手动汇率入口与最近币种读写。
3. 旧外币明细（历史备份/CSV v2/v4/旧客户端写入的非零 `currency_id` 行）在只读页只显示主币 `amountCents` 单行数字；编辑按主币 `amountCents` 回填；保存经现有 `resolve_amount_inner` identity 分支与 `update_detail_on_impl`/`write_detail_snapshot` 更新快照为 identity/空值，原币 `currency_id`/`currency_amount_cents`/汇率快照被覆盖；原币信息仅保留在旧备份/历史 CSV 或尚未编辑的旧行中。不新增 Rust 迁移去改写存量明细。
4. 模板：主币模板与 identity 模板（`currencyId == 0` 或等于当前主币 id）按主币金额正常显示/应用/重命名/删除并归一保存。旧外币模板（`currencyId != 0 && currencyId != 当前主币 id`）为 legacy：只显示 `legacyForeignTemplateHint`（不显示原数值），应用时不把原数值当主币金额（清空金额输入、保留类型/分类/账户/备注等非金额字段）并提示 `legacyForeignTemplateApplied` 需重存；重命名禁用，删除可用。判定 helper 统一定义在 `template_sheet.dart` 顶层并显式接收主币 `CurrencyInfo`（不从 `CurrencyScope` 隐式取值或回落 CNY）。Rust 模板提取 `fields_from_detail` 同样固定主币 identity 并取明细主币金额（不复制旧外币快照）。
5. 兼容路径保持现状并如实记录（不是本阶段新增行为）：
   - `save_template_on` 仍校验并允许保存非零 `currency_id` 模板；
   - `resolve_amount_inner`/`convert_currency_amount` 仍保留换算分支与公式；旧/外部调用传非零币种仍可写外币金额/快照；
   - CSV v2/v4 导入仍可在源基准币匹配时写外币行（`currency_id=foreign`、`currency_amount_cents=orig`）；旧备份/旧库迁移保留外币行；
   - `copy_details_on` 克隆完整明细与币种快照；`copy_templates_to_book_on` 原样复制模板 JSON（不换算）；`split_detail` 拒绝外币明细、`merge_details` 要求币种/快照一致，现有约束不改；*(2026-12-19 修订，已获 owner 批准生效 · A06 / BE-17：`copy_templates_to_book_on` 改为按名映射 `account_id`/`target_account_id`/`group_id`/`category_id`——同类型且 `deleted = 0`，重名或缺失一律置 `0`、不自动建项，UI 提示用户补选。)*
   - `save_currency_on` 没有「禁用被使用币种」的拦截校验；`delete_currency_on` 只检查在用的 books/accounts/details（未删），不检查 templates/cycles/软删 details 的引用。本阶段不改这两处，记为既有边界/风险。
6. 不升 schema v13、不改 CSV v4 列/备份格式/`DetailDto`/`BookDto`/`AppInfo` 结构、不改 FRB 签名（目标 0 个公共 DTO 改动）。生成物禁止手改；Rust 内部实现调整（回收站按显示小数位预格式化、`fields_from_detail` 归一主币 identity）按流程重建双 ABI `.so`、刷新 `jniLibs` 并更新 `scripts/native-artifacts.lock`（`sha256sum -c` 通过）。

### 4. 0 位小数修复范围

1. 回收站只读 DTO 的 `amount_text` 按账本有效显示币种 `decimals` 预格式化（0 位 half-up 整数，与 Dart `formatCents` 一致；保留 `currency_audit=1` 非 RMB 仍按 CNY/2 位）；`RecycleRowDto` 结构不变。
2. 图表轴/刻度与 tooltip 按 scope/目标币种小数位格式化（`万` 为数值缩量非币种单位）；迁移预览根 gate 通过 `pending_app_info` 的显式 display currency 参数格式化；恢复/备份/云恢复预览在预览 DTO 不暴露候选库币种时按当前 scope/2 位兜底（列为已知限制）。混合账本迁移清理预览行无逐行 display decimals，按传入/当前 scope 的单个 `currency` decimals 格式化（列为已知限制）。
3. `AutoPanel.kt` 与 `auto.rs notice_text` 本阶段不改：内部 cents 始终 1/100 主单位，无 100 倍金额错误，缺陷仅为 0 位账本原生面板预填/提示显示 `.00`、允许小数输入并按既有舍入落盘，以及通知固定两位；列为已知限制（精确修复需扩展 `panel_json`/Kotlin 契约，属后续公共边界变更）。
4. 输入解析保持 `AmountInput`/`tryParseAmountText`：0 位禁止小数点、显示无小数；导入校验逻辑不改。

### 5. 非金额元数据例外（穷举）

以下位置允许出现币种文字/符号，不属于只读金额展示，不得被本 ADR 的纯数字规则误删：

1. 新建账本选择器与 `CurrencyWheelPicker`（选择币种时的符号/代码/名称）；
2. 币种管理页与 FX 设置（汇率/币种元数据，包括 `books_page.dart`、`book_form_sheet.dart`）；
3. 迁移预览的 `currencyName`（元数据列）；
4. 旧非 RMB 待审计只读提示（说明账本按 CNY 显示/只读的原因）；
5. debug 设计陈列页（`design_gallery_page.dart`，release 不注册）的 demo 文本与 Hero 胶囊示例；
6. 跨账本对比的混合提示文案（提示本身不含币种代码/符号，仅说明口径不同）；
7. 首页「本月结余」Hero 的账本币种代码胶囊（唯一生产展示位置）；
8. `l10n.dart` 中合法的 CNY 元数据文案、`currency.dart`/`money_text.dart`/`amount.dart` 的定义常量与 `fx/**` 网络/FX 元数据、生成物 `lib/src/rust/**`/`frb_generated.*`。

### 6. 升级提示（app 层配置键，无 schema/迁移）

1. 一次性提示使用 app 层配置键 `mc_single_currency_notice`（`kSingleCurrencyNoticeKey`），**不复用** `mc_v11_upgrade_notice`；判定 `shouldShowSingleCurrencyNotice(String? raw) => raw != '0'`：缺 key/新装/无账本/旧备份首次启动展示一次，`'0'` 不展示，读取异常返回 false 不写标记；关闭写 `'0'`，写失败忽略（下次可能再提示，不阻塞）。
2. Body 严格使用 owner 原句：中文「虽然现在支持多个货币，但一个账本只能用一个货币」，英文「Although multiple currencies are supported, each ledger can use only one currency.」；标题/按钮键为 `singleCurrencyNoticeTitle`/`singleCurrencyNoticeAction`。展示在 app 启动任务中与 v11 提示串行（避免弹窗叠加）。

### 7. 与 ADR-0077/0081 的关系

1. **取代 ADR-0077 §7 的展示口径**（符号+ISO 代码右侧贴边、`showUnit`、明细折算行、行尾胶囊）与 **Stage 1 外币记账入口/轮盘口径**（记账页金额区单位/币种轮盘/手动汇率/换算预览入口、模板保留原币换算）；记账/模板/编辑的 UI 写入改为固定主币 identity。
2. **保留 ADR-0077 其余条文**：Plan B 金额语义与 `_cents` 列含义、快照字段语义、Stage 3 `convert_book_currency` 与转换公式/resolver 能力（保留供未来/外部 API 使用）、`currency_audit=1` 只读与按 CNY 显示、审计门 `ensure_book_writable`、FX 源/缓存/隐私/手动覆盖、币种目录管理、历史日期规则、CSV 与备份结构、§13 panel JSON 契约（AutoPanel 本阶段不改）。
3. **与 ADR-0081**：schema v12、`DetailDto`/`Template*`/`SearchFilterDto`、CSV v4 列与 XLSX 10 列结构均不变；旧外币明细的展示/编辑归一、旧外币模板 legacy 提示与保存筛选 `currencyId` 归一属 UI 层兼容策略，不改迁移/存储/DTO。*(2026-12-19 修订，已获 owner 批准生效 · Q1 方案 A / [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)：标准导出/导入统一为 18 列标准单表，第 5 列恒为账本主币 `amount_cents`，第 14/17/18 列按 [ADR-0077](ADR-0077-multi-currency-ledger.md) §12 保留并无损往返历史外币快照，单币种账本留空 17–18 列；旧 CSV v4 / 旧 6 表 XLSX 不再直导，由 Conversion Skill 转换。)*
4. 与 ADR-0082 无展示边界重叠；自动规则目录/覆盖/备份不涉及金额展示或币种选择。

### 8. 已知限制（明确记录，不在本阶段修）

1. Rust 桥接/CSV v2/v4/旧客户端/旧备份/copy 路径不强制单币种，旧外币快照仍可能存在/产生；单币种不是数据库不变量。
2. 旧外币明细首次编辑保存后原币快照被 identity/空值覆盖，原币信息仅在旧备份/历史 CSV 或未编辑旧行中保留。
3. 旧外币模板无法安全换算：不显示/不填原值，需用户按当前账本重新填写；`copy_templates_to_book_on` 原样复制不换算（identity/主币模板复制到异币种账本按目标主币解释，legacy 仍提示）。*(2026-12-19 修订，已获 owner 批准生效 · A06 / Q1：模板跨账本复制改按名映射不自动建项；历史外币快照明细的表格导出/导入按 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 18 列方案保留 17–18 列，不再局限于旧 CSV v4。)*
4. 恢复/备份/云恢复预览在候选库币种不可得（不改 DTO）时按当前 scope/2 位兜底；迁移预览跨多个账本且 0/2 位不同时，清理项行按单个传入/scope `currency` 的 decimals 格式化（`DeletedDetailDto`/`ComboSplitDetailDto` 无逐行 display decimals）。
5. `AutoPanel.kt` 0 位账本预填/提示显示 `.00` 并允许小数输入；`auto.rs notice_text` 固定 2 位；无 100 倍错误。
6. 跨账本混合币种对比不换算，仅显示无币种文字提示；跨账本搜索目标账本加载失败时回退当前 scope 可能位数偏差。
7. 旧保存筛选 `currencyId` 归一 `-1` 会放宽旧保存筛选结果；`SearchFilterDto` 与 SQL 字段保留。
8. `save_currency_on` 无禁用校验、`delete_currency_on` 引用检查不覆盖 templates/cycles/软删明细（既有边界）。
9. `xxjz` 导入与其他既有换算 API 行为保留（仅 UI 引用移除，不改公式）。

## 影响（迁移、兼容、测试）

- **数据与公共边界**：无 schema/迁移/备份格式/CSV 列/DTO/FRB 签名/JNI 符号变更；B3 因 Rust 内部实现调整（回收站/模板提取）重建了双 ABI `.so` 并同步刷新 `jniLibs` 与 `scripts/native-artifacts.lock`（`sha256sum -c` 通过），生成物未手改。旧库/旧备份直接打开，旧外币明细与旧模板按上文归一/legacy 策略呈现。
- **UI 行为变化**：除首页 Hero 外所有金额显示为纯数字；记账/编辑/模板/退款/组合/输入后缀不再出现币种轮盘、单位后缀与换算预览；保存按主币 identity；跨账本对比去 code 并按有效显示币种身份提示；搜索按目标账本 decimals；旧保存筛选 `currencyId` 归一 `-1`。
- **不受影响的既有保护**：币种管理/FX/新建账本选择器/隐私开关、`currency_audit=1` 只读与 CNY 显示、`v11_upgrade_notice`、旧 `currency_ui_guard_test.dart` 与旧 allowlist。既有 Rust 多币种测试与兼容路径保留。
- **测试**：删除被删组件专属测试并迁移有价值用例；更新显示期望为纯数字；新增/保留 Hero 唯一胶囊、旧外币单行主币数字、有效币种对比（含 audit=1 边界）、跨账本 0 位搜索、旧保存筛选归一、旧模板 legacy、回收站/迁移预览/图表 0 位、升级提示等合成回归。全量 `bash scripts/gate.sh` 在最终批收口执行。
- **守护**：已新增精确规则守护（按接收者表达式匹配 `.code`/`.symbol`、Dart 字符串字面量扫描过滤 `$` 插值、allowlist line-allow/file-exclusion schema，见 `docs/maintenance/currency-display-allowlist.md`），不削弱旧 `currency_ui_guard_test.dart`；不得把普通业务页整文件豁免。

## 备选与否决理由

- **逐页 `showUnit: false`**：保留 `MoneyText`/`moneyTextOf` 默认单位，调用点 100+，未迁移页/图表/对话框易漏，新页面也需记得传 false；改为数字为固有行为（编译期暴露遗漏），否决。
- **新建 `MoneyNumberText` 全量替换**：双组件长期并存、替换量最大且可能误用旧组件；否决。
- **更换账本币种/全量换算存量**：需 Stage 3 `convert_book_currency`、历史汇率、备份/回滚/审计与真机验证，超出本阶段范围；本阶段不提供入口、不做换算，否决。
- **新增 Rust 拒绝/迁移校验强制单币种**：属公共边界与数据迁移变更，影响旧客户端/旧备份/CSV/复制路径，且本阶段目标只是 UI 写入约定与展示收敛；按 owner/lead 裁决不做，记为已知边界。
- **扩展恢复预览 DTO/迁移预览 DTO/`panel_json` 以取候选库/每行 decimals**：触及公共边界与双 ABI `.so`/FRB 生成物，另立卡片；本阶段按根 gate 显式 currency + 恢复路径 scope/2 位兜底列限。
- **旧外币模板静默按主币数值应用或静默换算**：前者把原币数值误当主币金额，后者在无可靠历史汇率/UI 约定的情况下增加复杂度并可能算错；改为提示重存且不应用原值，否决。
- **保留旧保存筛选 `currencyId` 原值过滤**：旧 `currencyId != 0` 会过滤掉新 identity 明细导致空结果；归一 `-1` 放宽匹配，DTO/SQL 保留，否决原样透传。
- **跨账本对比以 `effective.id` 判混合**：旧 `currency_audit=1` 账本名义 id 为原外币但有效显示为 CNY，会误报混合；改用 `code/decimals` 有效身份键，否决比较 id。
