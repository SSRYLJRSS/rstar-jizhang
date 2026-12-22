# ADR-0077：多币种账本与汇率（Plan B、高精度汇率与旧非 RMB 审计门）

- 编号说明：契约原稿编号为 ADR-0076，但 0076 已被 `ADR-0076-member-tag-shop-retirement-plan-b.md` 占用，本文顺延为 ADR-0077。
- 状态：**提议（Proposed，待 owner 最终确认公共边界后批准）**；owner 2026-12-15 已批准 Stage 1 范围与 schema v11 实施；后续 schema v12 由 ADR-0081 定义（`detail_members` 无金额仅借贷对方、旧 `member_amount_json` 删除；本 ADR 的 Plan B 金额/汇率/审计/显示语义继续有效）。
- 状态注记（2026-12-22，ADR-0094）：保留单账本主币/账户币种合同；§13 中 2026-12-17 提到 `AutoPanel` 的旧 UI 注记由 ADR-0094 取代（见该节末尾 2026-12-22 注）。
- 相关：ADR-0027（本地日历区间由宿主计算）、ADR-0031（非人民币账本设计门；本 ADR 采用其方案 B 并把短期止血转为长期语义，获批后由文档卡更新 ADR-0031 状态与索引）、ADR-0037（v5.2 UI 视觉）、ADR-0045/0047/0048（只加不删迁移）、ADR-0058（自动记账 INI 规则）、ADR-0075（跨账本转移 v2）
- 依据：合并方案 `multicurrency-plan-merged-2026-12-15.md`、调查 A/B、三轮两路契约互审（2026-12-15，基线 `origin/main` @ `7f27e8b`；第三轮 UX B1 与 facts R7–R8/n1–n4 已吸收）。Stage 1 实施契约见根目录 `PLAN-mc-stage1-contract-2026-12-15.md`。
- 范围：本文只定语义与公共边界。**owner 2026-12-15 第二轮拍板 Q1 B 后，原「Stage 2A 外币记账」核心并入 Stage 1**：Stage 1 包含新换算主路径、外币记账/轮盘、新建账本可选启用币种、旧写入门禁按范围解除、CSV v1/v2 收紧（映射页仅保留 v1/v2 字段）；Stage 2 剩余 CSV v3 导出/XLSX/JNI panel/通知与自动记账规则、v3 的 4 个映射字段/下拉与 `CsvColumnMappingDto` 扩字段等；Stage 3 为账本切换币种 `convert_book_currency`。

## 背景

现有底层只有半套多币种：

- `currencies` 只有 `id/code/name/rate_x1000/use/auto/custom/sort/deleted`，没有 `symbol`、`decimals`、高精度或带日期的汇率（`crates/rstar-storage/src/schema.rs:28-38`）；种子只插 CNY（`crates/rstar-storage/src/seed.rs:1026-1031`）；`CurrencyRepo::list_all` 不过滤 `use`（`crates/rstar-storage/src/repo/currency.rs:120-126`）。
- `details` 已有 `currency_id/currency_amount_cents/currency_rate_x1000`（`schema.rs:102-105`），但没有汇率日期/来源，且 `rate_x1000` 对 JPY≈0.041、KRW≈0.005、VND≈0.0003 严重失真；`to_base_cents_inner` 截断（`crates/rstar-bridge/src/api.rs:8154-8157`），`currency_amount_fields` 忽略 `baseCurrencyId`（`api.rs:8166-8189`），`convert_currency` 对 `rate<=0` 静默回退 1000（`api.rs:2020-2033`）。
- 新建账本拒绝非 RMB（`api.rs:5578-5585`），非 RMB 账本统一只读（`api.rs:436-452`；ADR-0031）。
- 全 App 显示层固定两位小数、无币种参数（`app/lib/src/amount.dart:106-115`、`app/lib/src/design/components/money_text.dart:47-61,71-100`），金额硬编码 `¥`/`s.yuan`；图标轴写死中文「万」（`app/lib/src/pages/charts/report_charts.dart:38-46`）。
- 聚合/统计/预算/搜索按 `amount_cents` 直接计算；Plan B 把它定义为「所属账本主币种」后，这些 SQL 结构不变且天然得到账本本币口径。

**owner 已拍板（不再待确认）**：**Plan B**（`amount_cents` = 账本主币种）+ 账本可一键换算存量；非 RMB 账本记账默认账本主币；汇率源 Frankfurter v2 主 + ECB 兜底 + 缓存 + 手动覆盖；按交易日期历史汇率（缺失用最近可得日并标日期）、JPY/KRW 0 位、3 位小数币种本期排除、换算前自动备份可恢复；显示「符号+ISO 代码」（`¥ CNY`）；轮盘滚动预览 + 点确定；符号/单位放数字右侧贴边、负数负号最前；Android 选币器自绘；自动记账规则本期不做 UI 只留数据空位；撤销复用现有备份服务；舍入 = **half-up**；**CSV v3 导出留到 Stage 2**；账本切换币种 = Stage 3 独立 `convert_book_currency`，不扩展 `update_book`；**Q1 B** Stage 1 就让记账页可选外币（2A 外币记账核心并入 Stage 1）；**Q2 B** Stage 1 收紧 CSV v1/v2 导入与必要行错误文案，按第三轮 R8(b) **映射页只保留 v1/v2 字段、v3 的 4 个映射字段/下拉与 `CsvColumnMappingDto` 扩字段延到 Stage 2**；**Q3 A** 旧非 RMB 待审计只读账本按 CNY 显示 + 只读审计提示。

**Stage 1 总不变量**：既有已存金额值与 CNY 账本记账语义不变（显示格式按修订规范统一、CSV 非法行按 Q2 B 收紧属于已批准行为变化）；旧非 RMB 待审计只读账本（`currency_id != 0 && currency_audit == 1`）仍不可写且显示 CNY，新建非 RMB（`audit=0`）与已审计确认（`audit=2`）按书币种显示且可写；3 位小数/小数位未知币种排除；缺率不静默 1:1；任何写入口都走新换算 `convert_currency_amount` 并写快照。

## 决策

### 1. 口径：Plan B

1. `details.amount_cents`、账户余额/期初、预算、周期、模板等所有 `_cents` 金额列的含义统一为**所属账本主币种（`books.currency_id`）的 1/100 主单位**；不是人民币，也不再是「全局基准币」。
2. 明细原币快照：`currency_id`（`0` = 与账本主币直记，非 0 = 原币 id）、`currency_amount_cents`（原币金额，直记行为空/0）、`currency_rate_e8`（原币→账本主币）、`currency_rate_date/source/est`。快照一经写入不随当前汇率重算。
3. 现有 CNY 账本零数据迁移：`amount_cents` 原本就是人民币，语义切换后仍是本币。
4. 成员分摊：`detail_members.amount_cents` 与 legacy `details.member_amount_json` 统一按账本主币种存储；存在分摊时须维持 `Σ shares == amount_cents`；账本切换/明细改金额时按父明细同一汇率同步换算，舍入差额由最后一个成员吸收。
5. 账户：有效账户的 `accounts.currency_id` 应等于所属账本主币种；Stage 1 起新建/修改账户校验该一致性，新建账本/默认账户以账本主币初始化；历史不一致账户按 §8 审计标记，不自动改写。
6. 软删/回收站明细、退款子单、组合成员、拆分/合并来源行都属于账本存量；批量换算必须覆盖。
7. 跨账本能力：不同币种账本之间的明细转移保持拒绝（`currency_mismatch`）；跨账本复制模板在 Stage 3 按目标账本换算或拒绝；跨币种跨账本转账留待 Stage 3。
8. **Stage 1 账本创建与主币**：新建账本允许选择 `enabled && decimals ∈ {0,2} && decimals_unknown=0` 的币种（含 CNY 与非 RMB）；新账本 `currency_audit=0`，默认账户与主币一致。`update_book` 仍不能改币种；切换存量账本币种只走 Stage 3 `convert_book_currency`。

### 2. 舍入、溢出与金额边界

1. 舍入固定 **half-up（远离零四舍五入）**：正数 .5 进位，负数按绝对值对称，如 0.5 分→1 分、-0.5 分→-1 分；不用 half-even。
2. **只在最终目标最小单位上舍入一次**：交叉汇率经 CNY 有理数一次算出，禁止中间截断。`i64` 分存储，中间量 `i128`，全部 `checked_*`，溢出返回错误，不饱和、不截断、不用浮点。
3. 存储统一 ×100 主单位（所有币种）；显示/输入按 `decimals` 控制。目标 `decimals=0` 结果必须是 100 分整数倍。
4. 边界：`|amount_cents| <= 10_000_000_000_000`（1e13），`rate_e8 ∈ [1, 1_000_000_000_000]`（1e12）；越界/溢出返回 `FX_ERR:amount_overflow` 或 `FX_ERR:rate_invalid`。
5. `0` 金额恒等（不查汇率、不查账本币种可用率，但仍校验账本可写/币种存在）；同币种换算恒等（`currency_amount_cents=0, rate_e8=1e8, source=identity`）。正负号由调用方保留，换算对绝对值执行并保留符号。
6. `round_div_half_up(num, den)`：`den <= 0 → rate_invalid`；先 `checked_abs`/`checked_mul`/`checked_add` 处理 `i128::MIN`、`den*2`、`a*2+den` 溢出；结果超 i64 → `amount_overflow`，绝不 debug panic。`convert_with_rate/convert_with_ratio` 的 `amount` 先经 `i128::from(amount).checked_abs()` 判界（`i64::MIN` 不 panic，直接 `amount_overflow`）。

### 3. 汇率精度、方向、唯一读取优先级与交叉汇率快照

1. 精度单位：`rate_e8` 为 `i64`，`1e8=1.0`。禁止 `f32/f64` 进入任何汇率/金额运算或存储；汇率十进制字符串由整数解析（不接受指数/负号/空白，最多 8 位小数，第 9 位起 half-up 到 8 位；结果 0 或 >`MAX_RATE_E8` 为 `rate_invalid`）。
2. **方向约定**：
   - `currencies.rate_e8`：**1 单位该币种 = X CNY**（CNY per unit），CNY 固定 `1e8`；手动覆盖/旧数据回退/展示缓存，不用于在线历史换算权威读取。
   - `exchange_rates.rate_e8`（base 固定 `CNY`）：**1 CNY = X 单位 quote**（quote per CNY），例如 CNY→JPY `24.199` 记 `2_419_900_000`。
   - `details.currency_rate_e8`：**1 单位原币 = X 单位账本主币**，与旧 `currency_rate_x1000` 同向；直记行 `1e8`。
   - `fx_lookup_rate(from_code, to_code, local_date)` 的 `rate_e8` 同向：**1 单位 from = rate_e8/1e8 单位 to**。
3. `currencies.rate_x1000` 仅兼容旧读取；新写入镜像 `round_half_up(rate_e8 / 100_000)`，**不 clamp 最小值**（可为 0）。新换算不读它。`rate_x1000` 输入上界 `<= 10_000_000`（`MAX_RATE_E8/100000`），用 `checked_mul(100_000)`，越界/负值 `rate_invalid`。
4. 某币种日期 `D` 的 CNY-per-unit 唯一解析：
   1. `currencies.rate_source='manual'` → 用 `currencies.rate_e8`（source=manual，date 空，est=0）；
   2. 否则查 `exchange_rates`（`base_code='CNY', quote_code=币种, rate_date <= D`，`ORDER BY rate_date DESC, CASE source WHEN 'frankfurter' THEN 0 ELSE 1 END`，取一条）→ `quote_per_cny_e8`，以有理数 `num=1e8, den=quote_per_cny_e8`（落盘前不取整）参与换算；无 `<=D` 行则取最早 `rate_date > D` 一行并 `est=1`；
   3. 否则 `currencies.rate_e8 > 0` 且 `rate_source ∈ {'legacy_x1000','frankfurter','ecb'}` → 用其 `rate_e8`（source 取该值，date 取 `currency_rate_date`，legacy 为空，est=1）；
   4. 否则 `FX_ERR:rate_missing`；**绝不静默 1:1**。
5. **交叉汇率固定经 CNY**：`ratio(X→B)=cny_per_unit(X)/cny_per_unit(B)`，每个腿是有理数 `num/den`，合并为单个 `RateRatio`（gcd 约分），最后一次性 `round_half_up(amount_cents*num, den*minor_scale)`；不引入两套优先级。Frankfurter 请求 `base=CNY&quotes=...`，ECB 由 Rust 归一化为 CNY 基准入库（§10）。
6. **交叉汇率 DTO 与快照精度（修正第二轮 R1）**：
   - `amount_cents` 由精确有理数一次舍入，权威；`currency_rate_e8` 为合并比值展示/审计定点 `round_half_up(ratio_value × 1e8)`，范围 `1..=MAX_RATE_E8`。
   - **删除「复算容差 ≤1 最小单位/单腿精确相等」一般断言**：e8 比值最大误差约 `0.5e-8`，复算误差随金额线性增长。审计/校验以精确 `RateRatio` 复算 `amount_cents` 为准；若必须用 e8 快照复算，上界为：目标 2 位 `≤ |amount_cents| × 5e-9 + 1` 分；目标 0 位 `≤ |amount_cents| × 5e-9 + 100` 分（最终目标最小单位 100 分加两次舍入）。单腿仅在比值本身可精确落在 e8 时（identity、手动/legacy 的 CNY-per-unit e8、或 quote_per_cny_e8 能整除 1e16 使 `1e16/quote` 为整数）要求相等；逆汇率（如 CNY→JPY）不要求精确。
   - 测试必须含大金额 `amount_cents = 1_000_000_000` 与 `MAX_CONVERT_AMOUNT_CENTS` 的 USD→EUR 交叉及 CNY→JPY 逆汇率复算落界；精确 `RateRatio` 复算等于 `amount_cents`。
   - `CurrencyConversionDto.rate_legs: Vec<FxRateLegDto>`（0/1/2 条；`code/cny_per_unit_e8_rounded/rate_date/source/estimated`；换算数学用未取整有理数）。
   - 明细快照 4 列组合：单腿取该腿 date/source/est；交叉 `currency_rate_source='cross'`，`currency_rate_date` 取两条非空腿较早者（单空取非空、双空空），`currency_rate_est = OR`。
7. `currencies.rate_e8` 回填：`rate_x1000 * 100_000` 仅当 `rate_x1000 ∈ [1, 92233720368547]`（SQL 用该阈值防 REAL 溢出），否则 0；`rate_source='legacy_x1000'`/`legacy_invalid`；不增加精度。旧非 CNY 币种 `decimals=2, decimals_unknown=1`。

### 4. 小数位与 3 位小数币种排除层

1. 支持 `decimals ∈ {0,2}`；0 位输入禁止小数点、显示无小数；2 位主流。
2. **3 位及以上小数币种（KWD/BHD/OMR/JOD/TND/LYD/IQD 等）本期排除**，拒绝层全覆盖：
   - DB：`currencies.decimals CHECK (decimals IN (0,2))`；
   - 币种新增/编辑/在线目录同步：`decimals` 不在 `{0,2}` 拒绝或跳过不写入；
   - 所有选币器/账本币种选择：`enabled && decimals ∈ {0,2} && decimals_unknown=0` 才列出可选；管理页显示但不可选；
   - 导入（CSV v1/v2/v3、未来 XLSX、ObjectBox、小星、支付宝）：引用 3 位/未知小数位币种报行级错误；
   - 保存明细/新建或修改账本/切换目标：`currency_id` 指向 `decimals_unknown=1` 或非法 decimals → `FX_ERR:decimals_unsupported`；
   - 历史 v10 旧非 CNY 币种无法判定真实小数位，统一 `decimals=2, decimals_unknown=1`；Stage 1 起禁止用于新选择/新写入/新建账本/CSV 新行；已有明细可显示与删除，编辑保存被拒（除非切换为合法币种）。
3. 未来支持 3 位需另立 ADR。

### 5. 历史日期规则

1. 交易时间 UTC 毫秒；日/月边界由宿主本地日历计算并显式传入（ADR-0027）。换算/保存 API 接收 `local_date: "YYYY-MM-DD"`，Rust 校验格式与真实日历日期（非法 → `FX_ERR:rate_invalid` 或 `FX_ERR:invalid_date` 并入 `rate_invalid` 细节），不猜时区。
2. 取值：`rate_date <= local_date` 最近一条；同日多源 frankfurter > ecb；无更早取最早可得日（`>local_date`）并 `est=1`。
3. 快照落盘 `currency_rate_date/source/est`：source 值域 `identity|manual|frankfurter|ecb|legacy_x1000|legacy_invalid|csv_v2|cross`；日期不等于交易本地日期即 `est=1`；manual 日期空/est=0；交叉按 §3.6。UI 显示汇率日期/来源/估算标记。
4. Stage 3 一键换算逐笔按交易本地日期查历史汇率，缺任一必需汇率整单拒绝。
5. 导入按账单日期取历史汇率，缺日期用导入日并在 source/date 标注。

### 6. 失败策略与稳定错误码

- 所有新换算/汇率/币种/账本校验错误前缀 `FX_ERR:<code>: <人读细节>`。稳定码：`rate_missing`、`rate_invalid`、`decimals_unsupported`、`decimals_immutable`、`amount_overflow`、`currency_not_found`、`currency_disabled`、`currency_read_only`、`currency_exists`、`currency_invalid`、`book_not_found`、`legacy_audit_pending`、`invalid_url`、`consent_required`、`consent_version`、`fx_network`（仅 Dart 设置页展示）、`internal`。
- 缺汇率、汇率非正/超界、3 位/未知小数位、溢出、停用币种、旧审计只读账本都返回错误；**不静默 1:1、不回退 1000、不截断、不部分提交**。批量/导入逐行失败并回报原因；多步写入同事务。

### 7. 显示、输入与 Stage 1 外币记账入口

> **2026-12-17 修订（ADR-0083）**：本节第 1、2、3、6、9、10、11、12 条中关于展示口径（符号+ISO 右侧贴边、`showUnit`、折算行、行尾胶囊）、记账页外币入口/轮盘/换算预览入口、写入口径与旧原币提示展示的口径已被 [ADR-0083](ADR-0083-single-currency-ledger-display.md) 取代：只读金额恒为纯数字（仅首页本月结余 Hero 保留账本币种胶囊），UI 写入固定主币 identity（`convert_currency_amount` 仅作为 Rust/外部兼容 API 保留），旧外币明细单行主币数字、旧外币模板 legacy 提示重存，`DetailDto.currency_note` 字段保留但只读页不再展示。本节第 4、5、7、8 条（`currency_audit=1` 只读按 CNY 显示/`CurrencyScope`/单一 display helper/数据来源单一）继续有效；Stage 3/FX/币种目录/审计门与 §13 panel JSON 不变。

1. **Stage 1 用户可见范围（Q1 B）**：Stage 1 即开放外币记账。预置 15 币种以 `use=1` 写入（管理页可停用）；所有选择器过滤 `enabled && decimals∈{0,2} && decimals_unknown=0`。记账页金额区右侧单位显示当前所选币种（默认账本主币），点击打开自绘**币种轮盘**；符号/单位右侧贴边、负数负号最前、数字等宽。换算预览调用 `convert_currency_amount`（含目标单位与汇率日期/来源/`≈`）；缺率/3 位/未知小数位在界面明确报错并**阻止保存**，提供手动汇率入口；不静默 1:1、不回落旧 `convertAmount`。
2. **所有写入口统一新路径**：新建/编辑明细、模板应用/编辑、退款/组合/拆分写入、周期/自动确认等，只要涉及选择币种，都经 `convert_currency_amount`/同一内部解析器按交易本地日期换算并写快照；输入中的客户端汇率不再可信（从输入 DTO 移除 `currency_rate_x1000`，由 Rust 解析）。旧 `convert_currency`、`currency_amount_fields`、`to_base_cents_inner` 退出写/预览主路径并在 Stage 1 删除或改私有测试专用；Dart `CreateDataSource.convertAmount` 改调 `convert_currency_amount({bookId, selectedCurrencyId, inputCents, localDate})`。
3. **模板/编辑/旧外币明细**：模板保留所选原币与原币金额（不保留旧汇率为权威）；应用模板时按当前交易日期新换算预览，保存由 Rust 重算；旧外币明细编辑按原币与原币金额回填，用新路径重算，缺率阻止保存；引用 `decimals_unknown=1`/`currency_rate_source='legacy_invalid'` 的旧行编辑保存返回稳定错误（可改选合法币种或删除）。不得静默把原币金额当主币，也不得静默改币种。
4. **旧非 RMB 只读账本显示（Q3 A；B1 修正）**：仅 `books.currency_id != 0 && books.currency_audit == 1`（旧非 RMB 待审计）的账本 Stage 1 一律只读；UI 按 **CNY 单位**显示（`¥ CNY`）并显示「待币种审计·只读」提示，**不得按书币种（如 USD）渲染**；`currency_audit=0` 新建非 RMB 与 `currency_audit=2` 已审计确认按书币种显示且可写；`currency_audit=1` 的 CNY 账本金额仍按 CNY、可写。
5. **单一 display helper（修正第二轮 R6/R3 + 第三轮 B1/n4）**：由 bridge/Rust 统一计算账本有效显示币种 `display_currency_for_book`：`currency_id != 0 && currency_audit == 1` → CNY；否则书币种。`BookDto/AppInfo` 暴露有效显示字段（`display_currency_code/symbol/decimals`、`currency_audit`、`legacy_audit_read_only`），名义 `currency_id/currency_code` 保留；`legacy_audit_read_only` 与 `CurrencyConversionDto.display_legacy_audit_read_only` 同条件 `currency_id != 0 && currency_audit == 1`。Dart 定义唯一 `displayCurrencyForBook`，**入参固定为 `display_currency_*` 名义字段**：`{currencyId, currencyAudit, displayCurrencyCode, displayCurrencySymbol, displayCurrencyDecimals}`，只做字段映射返回 `CurrencyInfo`，不二次判定币种（判定唯一在 Rust），重复调用幂等；仅供 `CurrencyScope`、`ListPage` 钻取、报表多账本对比及所有跨账本摘要共用，禁止各自直接取名义书币种字段；`legacyAuditReadOnly` 仅对 `currencyId != 0 && currencyAudit == 1` 为 true。真值表测试：`(1,0)→USD 可写`、`(1,1)→CNY 只读`、`(1,2)→USD 可写`、`(0,1)→CNY 可写`（Rust `display_currency_for_book` 与 Dart `displayCurrencyForBook` 各一条）。
6. **显示格式**：符号+ISO 代码统一数字右侧贴边，如 `-1,234.56 ¥ CNY`、0 位 `-1,234 ¥ JPY`；符号空退化代码；关键金额/`DetailRow` 用 `FittedBox(scaleDown)`，单位不被省略；`DetailRow` 右列 48% 预算含单位，320dp/1.5 倍字号验证。
7. **数据来源单一**：符号/小数位/代码只从 `currencies` 经 DTO 下发；不在 Flutter/Kotlin 维护渲染用映射表。ISO 0/2 位白名单放 Rust（`rstar-core`，仅用于接受外部目录新增币种），Dart 扫描器不维护第二张表。
8. `CurrencyScope` 挂 `MaterialApp.builder`，由会话 controller（`openDb/switchBook/restore`）刷新；非当前账本显示显式传 `displayCurrencyForBook` 结果。
9. `MoneyText`/`formatMoney`/`formatCents`/`AmountInput`/`tryParseAmountText`/`KeyPad allowDecimal` 按币种驱动；0 位显示 `major=(abs(cents)+50)~/100`，输入 `cents=integer*100`；`MoneyText` 增加 `currency:` 显式参数与 `showUnit`，`text` getter 固定为仅基于显式 `currency` 字段、不读 context（build 内解析 scope）；解析 helper 统一 `int? tryParseAmountText(String text,{int decimals=2})`。
10. **Stage 1 轮盘规格（2026-12-19 修订，事项 65，owner 明确要求「与屏幕等宽、别割裂」）**：选择币种弹层改为**与屏幕等宽的底部 sheet**：拖拽把手（32×4）、28dp 顶部连续圆角、`Tokens.scrim` 遮罩，点遮罩/系统返回/下拉均恢复原币种。该外壳在 `currency_wheel_picker.dart` 内以 `showModalBottomSheet` + `Tokens` 自建为专属外壳，**不复用、不修改 `PickerSheet` API**（不新增 `minHeightRatio` 等紧凑参数）。轮盘交互与内容（`ListWheelScrollView.useDelegate`、行高 48dp、竖屏露 4 行/横屏或高度不足 3 行、分组「常用/最近/全部（可搜索）」、`configs.fx_recent_currency_ids` 记录最近使用并随备份、滚动仅预览、点「确定」提交、取消/遮罩/返回恢复原币种、无障碍候选行点击+确认）全部不变。唯一标题 `s.fxWheelTitle` 与唯一关闭入口 `Icons.close`（tooltip `s.cancel`）保留在轮盘内部标题行，外壳不再叠加第二标题或返回按钮。原「锚定紧凑弹层/不盖自绘键盘/不复用全高 `PickerSheet` 或先加紧凑参数」的措辞随本条修订失效：唯一调用点 `book_form_sheet.dart` 没有自绘键盘，原键盘理由不再成立。Android 原生面板币种留 Stage 2 独立卡。
11. 需修订 UI 规范随 ADR 获批在 Stage 1 文档同批：`01-target-design.md:67-70`（单位右侧/负号最前）、`02-page-specs.md:82`（金额右对齐）、`00-execution-contract.md:101`（轮盘紧凑弹层例外）、`ui-spec/04-spec-create.md:26,30,31`（移除人民币 chip，改金额右侧币种/轮盘）、`02-page-specs.md:249`（非人民币限制改为审计只读本 CNY 显示）、`ADR-0037` 注记、截图规范 `05-test-acceptance.md:152`。
12. **旧原币提示串**：`DetailDto.currency_note` 旧串保留不动（旧呈现继续读取），结构化原币提示字段/提示位延到 Stage 2，不在 Stage 1 扩展 DTO 或改写旧串生成逻辑。
13. **Stage 1 已知限制（非 CNY 主币账本选 CNY）**：C6 resolver 以 `selected_currency_id=0` 表示账本主币，而预置 CNY 行 id 恰为 0；非 CNY 主币账本选 CNY 暂不可用（`selected_currency_id=0` 与 CNY id=0 冲突），Stage 1 轮盘剔除 CNY 行并显示轻提示，**Stage 后续用哨兵值区分主币直记与显式 CNY**（不阻塞本批）。

### 8. Schema v11、迁移、旧非 RMB 审计门与旧导入

1. schema v10→v11 增量迁移（DDL `currencies` 7 列、`exchange_rates`、`details` 4 列、`books.currency_audit/ms`；见 PLAN §1）。迁移不插入预置币种；升级库写 `configs.mc_v11_upgrade_notice=1`（仅已有账本），1A 首次打开展示一次后清除该 config（置 0/删除）并加重开测试。
2. 审计标记 `books.currency_audit`：`0=无待审计`、`1=历史数据待审计`、`2=已审计确认`。
3. v11 审计谓词（先更新 currencies/details 快照后执行，含软删）：
   - `books.currency_id <> 0`；
   - 账户 `accounts.currency_id <> books.currency_id`；
   - 明细 `details.currency_id <> 0 AND details.currency_id <> books.currency_id`；
   - 明细 `details.currency_rate_source='legacy_invalid'` **或引用的币种 `currencies.rate_source='legacy_invalid'`**；
   - 引用 `currencies.decimals_unknown=1` 的明细。
   否则 0。迁移 SQL、ObjectBox 导入重算 helper 与测试矩阵同一谓词。
4. **写入门禁（替代 `ensure_rmb_ledger`，修正 R4）**：`ensure_book_writable(conn, book_id)`：
   - `book.currency_id == 0`（CNY）：任何 `currency_audit` 值 Stage 1 均可写（保持既有 CNY 行为；`audit=1` 只表示旧行待审计，旧外币行编辑走新换算路径）；
   - `book.currency_id != 0 && book.currency_audit == 1`：返回 `FX_ERR:legacy_audit_pending`（旧非 RMB 只读门保留）；`book.currency_id != 0` 且 `currency_audit == 0`（新建非 RMB）或 `== 2`（已审计确认）可写；
   - `convert_currency_amount` 在 identity/零金额短路**之前**执行该门禁（旧非 RMB 不可返回 identity 假成功）；CNY `audit=1` 允许 CNY 基准与外币 selected（新路径写安全快照，审计标记不自动清除）；未知账本 `book_not_found`。
5. **旧 ObjectBox 导入（v11 之后）**：`importer/migrate.rs` 的 `import_currencies`、`import_books`、`import_details` 以及 **`ensure_rmb`** 全部写 v11 新列：`ensure_rmb` 补 `symbol='¥', decimals=2, decimals_unknown=0, rate_e8=1e8, rate_source='base', rate_date='', rate_updated_ms=0`；导入完成后按 §8.3 重算审计。旧备份/`.rstar` 恢复走候选副本迁移触发同样回填。
6. **Stage 1 明细写入**：所有新写入（含 CSV、模板、自动、周期）写完整快照（identity/合法汇率），不再有「Stage 1 默认 0 表示未记录」的过渡约定；未记录 0 只存在于 v10 迁移前的旧数据规则中（由 v11 回填与导入器处理）。
7. **升级不可逆**：旧 App 拒收 v11；提示文案覆盖升级前备份/旧版拒收/回滚丢失；备份 `REQUIRED_TABLES` 版本感知（v≤10 旧表，v≥11 含 `exchange_rates`）；`.rstar` manifest 不变。
8. **预置目录**：15 币种见 PLAN §4.1，Stage 1 全部 `use=1`（enabled）、`decimals_unknown=0`、非 CNY 可在线同步/选择；`ensure_preset_currencies` 在 bridge `open_db` **每次打开（含同路径快路径）**幂等调用，并在 `restore_backup`/`commit_rstar_restore` 成功后显式调用；按 `UPPER(code)` 查重含 `deleted=1`，删除不复活；不放进 `rstar_storage::open`/`seed_default_data`。

### 9. 账本切换币种与一键换算（Stage 3 语义）

> **2026-12-17 注记（ADR-0083）**：本节 Stage 3 能力与公式保留为未来方向；本阶段（单币种 UI 方向）不提供切换账本币种入口、不做存量换算，已有账本保持当前 `books.currency_id`。

1. 入口为账本编辑表单币种区（使用同一轮盘）；**owner 已拍板 Stage 3 新增独立 `convert_book_currency`，不扩展 `update_book`**。切换 = 单事务全量换算存量并更新 `books.currency_id`。
2. 存量列清单：`details.amount_cents/currency_amount_cents/currency_rate_*/refund_amount_cents/preferential_cents/fee_cents/target_amount_cents`、`details.member_amount_json`、`detail_members.amount_cents`（含软删/退款/组合/拆分/合并来源行）、`accounts.opening_balance_cents/balance_cents/limit_cents/max_limit_cents`、`budgets.limit_cents`、`budget_items.amount_cents/carry_over_cents/transfer_amount_cents`、`cycles.amount_cents/not_include_sum_cents/handle_fee_cents`、`cycles.data_json` 金额项、`templates.detail_json` 金额/币种字段、`credit_fees.value_cents`。
3. 每条明细以「原币种 + 原币金额」为锚按交易本地日期历史汇率折到新主币；无原币快照（旧主币直记）行按记录历史主币金额按切换日或交易日期可得历史换算并标 `estimated=1`，不得 1:1；原币==新主币只重标身份。
4. 缺汇率/3 位/溢出整单拒绝并列出缺失币种/日期；换算前自动本地备份（复用 `backup_service.dart`），结果页恢复入口 + 二次确认；写审计记录（旧/新币种、笔数、来源/日期分布、估算数、时间、备份引用）。
5. 并发写保护：事务内完成；自动/周期写入检查账本币种/epoch 或返回冲突。

### 10. 汇率源、缓存、隐私与离线

1. 主源 **Frankfurter v2**；兜底 **ECB eurofxref daily XML**；不引入 open.er-api/exchangerate.host。
2. 真实响应格式（2026-12-15 实测，夹具按此）：
   - `GET /v2/rates?base=CNY&quotes=...` 返回**数组** `[{"date","base","quote","rate"}]`，每项自带 date，同一响应可混合日期；
   - `GET /v2/currencies` 返回数组，字段 `iso_code/name/symbol/type/start_date/end_date`；过滤 `type=="currency"`、3 位大写、有效期内，排除 crypto/过期；
   - ECB 单引号 `<Cube time='...'>`/`<Cube currency='USD' rate='1.0754'/>`，**无 EUR 自身行**（EUR 视为 1）；缺 CNY 无法归一化→报错不写；缺失币种跳过计数。
3. 网络只在 Dart `dart:io HttpClient`（`followRedirects=false`、超时 5s），无新 pub/Rust 依赖/网络框架/WorkManager；Dart 用不经过 double 的最小 JSON/XML 扫描器取原始十进制字符串交 Rust；换算/舍入/存储全在 Rust；`rstar-core` 零 IO。
4. 隐私同意：只发送币种代码；**默认开关与首次同意已由 [ADR-0085](ADR-0085-fx-default-on-consent.md) 修订**：`fx_get_settings` 返回的 `enabled` 为「`consent_version==1` 且 `fx_enabled` 未显式关闭（非 `"0"`/`"false"`）」的复合值，未同意始终关闭/零 HTTP，同意后缺 `fx_enabled` 键默认开启；首次启动在升级/单币种提示之后弹一次同意，同意只写 consent，拒绝写 `fx_enabled="0"` 并保留 URL/源顺序且不再弹，设置页手动开启需 `fx_accept_consent(1)` 后 `fx_set_settings(enabled=true, 保留当前值)` 写回 `"1"`；Rust `fx_set_settings` 仍强制 `enabled=true` 需 `consent_version==1`；`fx_accept_consent` 仅版本 1；关闭后零 HTTP；自托管仅 `https://`（无 debug 例外），Rust URL 字符/长度校验，Dart 固定路径并核对 scheme/host。
5. 刷新/TTL：仅前台；`now-last_sync_ms > 12h`、手动刷新、首次开启、管理页刷新；无后台任务；失败顺序 Frankfurter→ECB→过期缓存→手动→`rate_missing`；同步失败记录 `last_error` 不阻塞保存；源日期 ≤48h 普通显示，>48h 或源不可用标「已过期」，周末不误标。
6. 手动覆盖：输入「1 单位该币种 = X CNY」十进制串，`fx_set_manual_rate(currency_id, rate_decimal: String)` Rust 解析写 `rate_e8/rate_source='manual'/rate_date=''`；清除 `fx_clear_manual_rate` 从该币种最新 `exchange_rates` 行（按 `rate_date DESC, CASE source` 取一）派生：`cny_per_unit_e8 = round_half_up(1e16, quote_per_cny_e8)`（校验 `1..=MAX_RATE_E8`），`rate_source`/`rate_date` 取该行，镜像 `rate_x1000=round_half_up(rate_e8,100000)`；无行则清零；与在线同步共用同一 `derive_cache_from_quote_per_cny` helper。汇率写入唯一 helper（`save_currency` 正 rate、`set_currency_rate`、`fx_set_manual_rate` 共用；`rate_x1000` 上界检查、同事务）。
7. **`fx_store_quotes` 真值表（修正第二轮 R4/R2）**：校验结构后**同一事务**执行写表与缓存，结构错误整次回滚，单条跳过计入 skipped：
   - 结构：`source ∈ {frankfurter,ecb}`；frankfurter 必须 `base_code=="CNY"`；ecb 必须 `base_code=="EUR"` 且 quotes 含 `CNY` 且可解析非零；缺 CNY/非法 base/source → 整次 `FX_ERR:rate_invalid`（缺 CNY 用 `rate_missing` 或 `rate_invalid` 统一 `rate_invalid` 细节）。
   - `quote_code=="CNY"`（任何 source）：**永不写 exchange_rates**，计入 `skipped`；ECB 中仅用于归一化。
   - Frankfurter：`quote_per_cny_e8 = parse(rate_decimal)`；写入 `base_code='CNY', quote_code, rate_e8, rate_date, source, fetched_ms`。
   - ECB：对每个非 CNY 输入 `quote_per_cny_e8 = round_half_up(r_quote_e8 * 1e8, r_cny_e8)`（i128 checked，结果 `1..=MAX_RATE_E8`）；**Rust 额外派生 EUR 行**：`r_eur = 1e8` → `quote_per_cny_e8(EUR) = round_half_up(1e8 * 1e8, r_cny_e8)`；输入若含 `quote_code=="EUR"` 跳过计入 skipped（不重复写）；派生 EUR 行计入 `stored`（`stored` 可比输入有效条数多 1，文档/测试写明，不要求 `stored+skipped==quotes.len`）。**n1**：派生 EUR 行同样受可写历史报价条件约束（EUR 必须存在于 `currencies` 且 `deleted=0`、`decimals∈{0,2}`、`decimals_unknown=0`）；不满足（如用户软删 EUR）则不写该行、不计 `stored`，也不计 `skipped`（非输入条）。
   - 可写历史报价条件（含 ECB 派生 EUR）：币种存在于 `currencies`（`deleted=0`）且 `decimals∈{0,2}` 且 `decimals_unknown=0`；停用（`use=0`）**允许写历史**但缓存不更新；未知/3 位/`decimals_unknown=1`/已删除/非法十进制(0/越界/格式)/非法日期 → 跳过 `skipped += 1`（派生 EUR 条件不满足时不计 skipped）。
   - 缓存更新仅 `id<>0 AND auto=1 AND use=1 AND rate_source<>'manual' AND decimals_unknown=0` 且 code 命中本次报价（含 ECB 派生 EUR）：`cny_per_unit_e8 = derive_cache_from_quote_per_cny(quote_per_cny_e8)`，写 `rate_e8/rate_source/rate_date/rate_updated_ms`，镜像 `rate_x1000`（可为 0）；`currencies_updated` 计数。
   - `stored` = 写入 exchange_rates 行数（含 ECB 派生 EUR）；`currencies_updated` 缓存行数；`skipped` = 输入未写入条数。
8. **`fx_record_sync_result`**：`ok=true` 更新 `last_sync_ms=at_ms`、`last_sync_ok=1`、`last_source`、`last_rate_date`（非空才写）、`last_error=''`；`ok=false` **仅**写 `last_sync_ok=0`、`last_error`，保留上次成功的 `last_sync_ms/last_source/last_rate_date`；不改汇率表。测试覆盖失败保留。
9. **目录同步白名单**：新增 `fx_merge_catalog(entries) -> {inserted, updated, skipped}`；Dart 只把外部条目的 `iso_code/name/symbol` 送入 Rust（过滤 type/日期仍可在 Dart 做原始字符串判断）；Rust 用 `rstar_core::currency::iso_decimals_supported(code) -> Option<i64>` 作为唯一 0/2 位白名单接受新币种，3 位/未知跳过（n3：与 PLAN §2.1 同名）；已有币种仅填空白 symbol/name，不覆盖用户值；新增行 `use=0, auto=1, custom=0` 由用户在管理页启用。删除 Dart `iso_currency_meta.dart` 映射表；显示仍只读 DTO。
10. 币种目录：预置 15 币种 Stage 1 全部启用；其余通过 `fx_merge_catalog` 或手动新增；`list_currencies` 返回全部未删行含 enabled；所有选择器过滤 `enabled && decimals∈{0,2} && decimals_unknown=0`（管理页除外）。

### 11. 自动记账最小预留

1. 规则仍零依赖 INI；未知 section/key 忽略是前向兼容契约（`rules.rs:47-61,98-102`）；固化测试并文档说明未来可追加 `[currency]`。
2. `auto_maps` 无需 schema 改动，`kind` 常量新增 `CURRENCY = "currency"`（`automap.rs:9-24`），本期不启用。
3. **本期不做**：规则 UI/设置入口/占位页/假按钮、`DraftBill/ParseOutcome/AutoDraft` 编码、通知路径规则接入、l10n 空键。Stage 1 自动确认写入按账本主币直记（`currency_id=0` identity 快照），不是外币选择；JNI/面板选币 Stage 2。

### 12. CSV v1/v2/v3、XLSX 与备份格式

> **2026-12-19 修订（已获 owner 批准生效 · Q1 方案 A / [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)）**：旧 CSV v1/v2/v3 兼容导入、自定义列映射与旧 6 表 XLSX 导出将于 WP-06 断代，统一收口为 **18 列标准单表**（CSV 与 XLSX 100% 同构；已删重复「基准金额」列，第 5 列 `金额` 恒为账本主币 `details.amount_cents`）。历史外币快照的导出/导入映射与 i128 容差校验公式继续沿用本节第 1 条（第 14 列 `币种`、第 17 列 `原币金额`、第 18 列 `汇率x1000`；普通行 17–18 列留空），落库来源标记拟记 `"tabular_v1"`。

1. **Q2 B：Stage 1 收紧 v1/v2 导入（R7 修正）**：
   - v2 导出列/格式不变（仍 `HEADER_V2`）；`currency_id=0` 直记行币种名按有效显示币种 `display_currency_for_book(book)` 解析（n2）：CNY 账本/新非 RMB 账本按书主币名称，旧非 RMB 只读账本（`currency_id != 0 && currency_audit == 1`）按 CNY 名称导出（不拒绝导出，与 §7.4 唯一显示口径及该文件 CNY 基准语义一致）；外币行取该币种自身 `name`。修复当前 SQL `JOIN cur ON cur.id=d.currency_id` 在非 RMB 账本错显人民币问题，保证 v2 导出/收紧后导入往返一致。
   - 币种列同时匹配非删币种 `code`（忽略大小写）优先、`name` 回退；空单元格 = 账本主币。币种必须 `deleted=0, enabled=1, decimals∈{0,2}, decimals_unknown=0`，否则行错误（不静默落 RMB）；金额/基准/原币均须 `0 <= |cents| <= MAX_CONVERT_AMOUNT_CENTS(1e13)`，否则行错误。
   - v1（14 列）：仅接受解析币种 == 账本主币的行；金额按账本主币解析；外币行/未知币种/3 位/未知小数位**行错误跳过**，不再按当前汇率换算。
   - v2（17 列）**来源账本主币判定（R7②，最保守，不扩 DTO/签名）**：v2 无来源主币字段。先识别基准行（第 16 列原币金额为空）；若文件含基准行，逐行按共用规则解析第 13 列币种（空单元格按目标主币 `B` 解析），全部基准行必须解析为**同一合法币种** `S`；无基准行（全外币行）、多个不同币种或任一基准行币种不可解析时 `S = None`。基准行仅当 `S == Some(B)` 且该行币种 == B 接受；外币行仅当 `S == Some(B)` 接受：`S == None` → 行错误 `csv_v2_source_base_unknown`，`S != B` → 行错误 `csv_v2_source_base_mismatch`。**跨主币导入一律拒绝行，绝不把来源基准金额写入目标账本**；无基准行无法判定来源主币时拒绝外币行并提示；标准导入与映射导入同规则。
   - v2 基准行（解析币种 == B）：第 5 列与第 15 列均非空且相等，原币列空或等于基准金额，汇率列空或 `1000`；写 `currency_id=0, rate_e8=1e8, rate_x1000=1000, source=identity, date='', est=0`。
   - v2 外币行（`S == Some(B)`，解析币种 C 合法且 `C != B`；`C == B` 但原币列非空 → 行错误）：第 5 列空或等于原币金额、第 15 列基准金额非空、第 16 列原币金额非空、第 17 列 `rate_x1000` 为整数且 `0 <= rate_x1000 <= 10_000_000`（**允许 0**，高精度镜像可舍入为 0，如 VND）。**R7① 规则**：
     - `orig == 0`：须 `base == 0`；`rate_e8 = rate_x1000 > 0 ? rate_x1000×100000 : 1e8`。`orig == 0 && base != 0` → 行错误 `csv_v2_foreign_row_invalid`；`orig > 0 && base == 0` → 行错误 `csv_v2_rate_underflow`（v2 无法恢复有效汇率，明确拒绝）。
     - `orig > 0 && base > 0`：**基准金额（第 15 列）为权威**，`amount_cents = base` 原样入库不重算；容差校验 `1_000_000 × |base×1000 − orig×rate_x1000| <= orig×500_005 + tol_cents×1_000_000_000`（i128 checked；`tol_cents = 2 位目标 1 分 / 0 位目标 100 分`；界推导：`rate_x1000` 镜像相对误差 ≤ `0.0005 + 5e-9 = 0.000500005`，乘原币分 + 一次目标舍入），否则行错误 `csv_v2_rate_mismatch`；该界覆盖旧截断（误差 <1 分）、旧 half-up 与新精确 `RateRatio` 导出（USD 7.1234、JPY 24.199、VND 镜像 0）；`currency_rate_e8 = round_div_half_up(base×1e8, orig)` 反推并校验 `1..=MAX_RATE_E8`（i128 checked），`currency_rate_x1000 = rate_x1000`；写快照 `currency_id=C, currency_amount_cents=Some(orig), currency_rate_e8, date='', source='csv_v2', est=1`。审计对 v2 导入行用 e8 复算按 §3.6 的 e8 误差界（2 位 `|orig|×5e-9+1` 分）核对，不要求精确相等。
     - 行错误稳定键：`csv_currency_unknown`、`csv_currency_disabled`、`csv_currency_decimals_unsupported`、`csv_v1_foreign_currency`、`csv_amount_overflow`、`csv_v2_source_base_unknown`、`csv_v2_source_base_mismatch`、`csv_v2_base_row_invalid`、`csv_v2_foreign_row_invalid`、`csv_v2_rate_invalid`、`csv_v2_rate_mismatch`、`csv_v2_rate_underflow`；计入 skipped 经 `CsvRowIssue.reason` 输出、Dart l10n 映射；整文件结构错仍拒绝。
   - 测试：高精度往返 USD 7.1234/JPY 24.199/VND 镜像 0；跨主币 CNY→USD 账本外币行拒绝（`csv_v2_source_base_mismatch`，库内零新增）；全外币无基准行拒绝（`csv_v2_source_base_unknown`）；旧非 RMB 只读账本按 CNY 取名导出。
2. **映射 DTO/UI（Q2 B，Stage 1 1E；R8(b)）**：Stage 1 只做 v1/v2 收紧校验与必要行错误文案/l10n；映射页保持现有 v1/v2 字段，不加 4 个 v3 下拉与别名；`CsvColumnMappingDto` Stage 1 **不新增** `currency_code`、`rate_e8`、`rate_date`、`rate_source`（结构不变、无需 FRB 重生成/双 `.so`/lock）；`import_csv_mapped` 与标准导入共用收紧校验（含来源主币判定）；v1/v2 收紧无需新增 DTO 字段（来源主币由文件基准行判定，无基准行则拒绝外币行）。4 个 v3 下拉与 `CsvColumnMappingDto` 扩字段延到 Stage 2（与 v3 导出同批）。
3. **CSV v3**：表头 19 列 `HEADER_V3 = 类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源`；第 13 列 ISO code；第 15 列基准金额=账本主币分；16 原币金额；17 `rate_e8` 原币→基准（直记 `100000000`）；18/19 日期/来源。Stage 1 只落 `HEADER_V3` 常量与 v3 纯解析/校验函数单测（code 匹配、未知/3 位/未知小数位/非法汇率行错误、校验 `基准金额 == convert_with_rate(原币, 汇率e8, 基准 decimals)` half-up、日期/来源枚举）；**不经 bridge/UI/映射字段，导出仍 `HEADER_V2` 留 Stage 2 切换**。
4. **XLSX**：Stage 2 建议明细 sheet 追加 `币种代码,原币金额,汇率e8,汇率日期,汇率来源` 5 列并账单本币位输出；需 ADR+owner 确认；Stage 1 不动。
5. **备份**：v11 快照带新表/列/审计标记；`.rstar` manifest 不变；旧 App 拒收 v11；`REQUIRED_TABLES` 版本感知；v10 含外币明细的 CNY 账本恢复后 `currency_audit=1`（仍可写），CNY 无外币明细为 0。

### 13. JNI / panel JSON 币种字段契约（Stage 2/独立卡，先定义）

> **2026-12-17 注记（ADR-0083）**：本节 panel JSON/JNI/`notice_text` 契约本阶段不变（AutoPanel 与 `auto.rs notice_text` 不改），仅将 0 位账本下原生面板预填/提示显示 `.00` 与通知固定两位列为已知限制；展示层纯数字收敛不改变本节字段契约。
>
> **2026-12-22 注记（ADR-0094）**：上条中 `AutoPanel` 原生面板 UI 部分由 ADR-0094 取代，新 Flutter 面板由共享格式化与 `l10n.dart` 承担；单账本主币/账户币种合同与本节的 JNI/panel JSON 字段契约保留。

1. 悬浮面板 JSON 增量：顶层必有 `"currencyId":0,"currencyCode":"CNY","currencySymbol":"¥","currencyDecimals":2`（当前账本有效显示币种；旧非 RMB 只读账本按 §7.4 显示 `¥ CNY` + `"currencyAuditReadOnly":true`）；Stage 2 选币追加 `"currencies":[...]` 与 `"selectedCurrencyId":0`；Kotlin 不本地换算，不下发 `rateE8`。
2. JNI 保存签名 Stage 2 扩展追加 `long currencyId, String localDate`；旧符号名不变，Java/Rust 同批更新；缺率返回 `ERR_CURRENCY = 8`。
3. `RstarAccessibilityService.java` 行数上限 209，改 JNI 前先降行数，不增权限。
4. 通知正文 `notice_text` Stage 2 用统一格式器输出如 `已添加：分类 23.45 ¥ CNY`；锁屏公开版仍不显示金额。
5. 上述均为公共边界，Stage 1 不改 JNI/panel JSON。

## 影响（迁移、兼容、测试）

### 兼容矩阵

| 对象 | 变化 | 旧数据/旧客户端 | Stage 1 是否实施 |
|---|---|---|---|
| schema v10→v11 | 加列/加表/回填（溢出保护），不改历史金额 | CNY 零迁移；旧备份经迁移；旧 App 拒收 v11 | 是（C1） |
| 旧非 RMB 账本/异常历史 | `currency_audit=1`；旧非 CNY `decimals_unknown=1` | **Stage 1 仍只读 + 按 CNY 单位显示 + 审计提示**；CNY `audit=1` 可写；旧备份同样标记 | 标记 C1；显示 C5；解锁留 Stage 2/3 |
| 新建非 RMB 账本 | 允许选 enabled 合法 decimals 币种，`currency_audit=0` | 旧版本宏观行为变化（已批准 Q1 B）；旧 App 不读 v11 | 是（C6/C7） |
| 新写入明细 | 所有写路径写完整快照，绝不再写默认 0 | 旧数据 v10 迁移回填；不再有过渡归一化 | 是（C6/C7） |
| 旧 ObjectBox 导入 | 写入新列/审计/完整 CNY 元数据（含 `ensure_rmb`） | host-import 测试 | 是（C9） |
| 预置币种 | Stage 1 15 条 `use=1` 启用，仅管理页可停用；所有选择器过滤 enabled+有效 decimals | 旧 CNY 用户可选外币（Q1 B）；桥接夹具更新 | 是（C4） |
| `currencies.rate_x1000` | 保留并镜像（可 0）；`rate_e8` 高精度主字段；输入上界 1e7 | 旧 UI/CSV/导入仍可读；新换算不读 | 是（C1/C4/C6） |
| 旧非 RMB 只读门 | `ensure_rmb_ledger` → `ensure_book_writable`；旧非 RMB audit=1 仍 `legacy_audit_pending` | 旧 CNY 行为不变；新建非 RMB 可写 | 是（C6） |
| `amount_cents` 语义 | 定义改为账本主币种（CNY 不变） | CNY 零迁移；写路径 Stage 1 切换 | 是（C6/C7） |
| `CurrencyDto`/`BookDto`/`AppInfo` | 只加字段（symbol/decimals/decimals_unknown/enabled/rate_e8/source/date；BookDto/AppInfo 有效显示币种与 audit） | FRB 重生成；更新构造夹具 | 是（C3） |
| `convert_currency`/`currency_amount_fields` | 旧函数退出写/预览主路径；新 `convert_currency_amount` 切主路径 | Dart `convertAmount` 改新签名；输入移除 `currency_rate_x1000`，加 `local_date` | 是（C3/C6/C7） |
| 模板/旧外币明细编辑 | 新换算路径、缺率阻止保存；不再信任旧快照来自动通过 | 旧数据可编辑但需可用汇率/合法币种 | 是（C6/C7） |
| 账户币种 | Stage 1 起新建/修改账户币种=账本主币；新账本默认账户同币种 | 历史不一致审计不自动改 | 是（C6） |
| CSV v1/v2/v3 | **Stage 1 收紧 v1/v2**（基准权威+容差、来源主币判定拒绝跨主币）+ 必要行错误 l10n；映射页保持 v1/v2、`CsvColumnMappingDto` 不扩字段（v3 4 字段/下拉延 Stage 2）；v3 仅常量/纯函数单测；导出仍 v2 | 旧 v2 合法文件（含旧截断）兼容；高精度行往返不失败；跨主币/非法行改行错误；导出不拒绝 | 是（C9） |
| XLSX | Stage 2 追加 5 列 | 无导入，需确认 | 否 |
| 备份/`.rstar` | v11 快照；manifest 不变；`REQUIRED_TABLES` 版本感知 | 旧 App 拒收；v10 含外币明细审计=1 | C1/C9 |
| JNI/panel JSON | Stage 2 预留契约 | Stage 1 零变化 | 否 |
| Flutter UI | MoneyText 等按币种驱动，右侧单位，Stage 1 轮盘选币，旧非 RMB 显示 CNY，清理 ¥/s.yuan/裸调用 | 显示规范变化，金额值不变；合成夹具 | 是（C5/C7） |
| 账本切换币种 | Stage 3 独立 `convert_book_currency`；`update_book` 不改币种 | 旧调用点不变 | 否（Stage 3） |

### 测试矩阵

`docs/adr/ADR-0031-non-rmb-ledger-gate.md:44-51` 与 `repair-plan-2026-11-30/01-accounting-time-currency.md:178-182` 原矩阵保留并补充：

| 场景 | 期望 |
|---|---|
| CNY 账本选 CNY/USD/EUR；USD 账本选 USD/EUR；新建非 RMB 账本 | 同币种恒等；交叉经 CNY 有理数一次 half-up；0 位/2 位目标正确；3 位/未知小数位拒绝；新建账本非 CNY 可写 |
| 快照复算精度 | `amount_cents` 精确等于 `RateRatio` 复算；e8 复算落界 `|amount|*5e-9+1`(2 位)/`+100`(0 位)；大金额 1e9 与 1e13 交叉/逆汇率测试；可精确落 e8 的单腿才要求相等 |
| 旧非 RMB 只读门与显示 | 旧非 RMB audit=1（`currency_id != 0 && currency_audit == 1`）重算/写入均 `legacy_audit_pending`；`convert_currency_amount` 在 identity 前拒绝；显示 `¥ CNY` + 审计提示（含钻取/报表对比）；CNY audit=1 可写；`display_currency_for_book`/`displayCurrencyForBook` 真值表 `(1,0)→USD、(1,1)→CNY 只读、(1,2)→USD、(0,1)→CNY 可写` 且重复调用幂等 |
| 模板/编辑/旧外币明细 | 走新换算预览/保存；缺率/3 位阻止保存；不出现旧 `convertAmount`/1:1；`legacy_invalid`/`decimals_unknown` 编辑报稳定错误 |
| 预算/首页/图表/净资产 | 同账本同口径（`amount_cents`=本币），跨账本显式 `displayCurrencyForBook` |
| 边界/舍入 | `rate<=0`/缺失/超界/截断/i64/i128 溢出/`i64::MIN`/`i128::MIN` 返回错误无 panic；0.5 分→1、-1、0 位 100 分整数倍、仅一次舍入、第 9 位进位；0 金额短路不查率 |
| 历史日期 | 取 `rate_date <= local_date` 最近；无更早取最早可得 `est=1`；周末/假日日期；源 `CASE` 优先级；非法 `local_date` 拒绝 |
| 手动覆盖/清除 | manual 优先；清除按显式公式从最新在线缓存恢复（含镜像/源优先级），无则清零 |
| 小数位 | JPY/KRW/VND 输入/展示/换算；3 位在 CRUD/同步/选择/导入/新建账本/保存全拒；旧 `decimals_unknown=1` 不可选/不可保存 |
| 成员分摊+外币 | 分摊存账本主币；`Σ shares == amount_cents`；差额吸收 |
| 旧库升级回填 | `_cents` 逐列相等（含软删）；`typeof='integer'`；审计谓词含币种 `rate_source='legacy_invalid'` 与 `decimals_unknown`；溢出阈值；v10 含外币明细恢复 `audit=1`、无外币 `audit=0` |
| 预置/恢复 | 15 条预置启用；`open_db` 快路径与 `.db`/`.rstar` 恢复后立即存在 15 条、幂等不重复；删除不复活 |
| CSV | v1 外币/未知行错误、基准行通过；v2 code 优先/name 回退、空基准/未知/3 位/非法率/容差边界行错误、旧截断兼容、基准金额权威、高精度往返（USD 7.1234/JPY 24.199/VND 镜像 0）、来源主币判定（CNY→USD 跨主币拒绝 `csv_v2_source_base_mismatch`、无基准行 `csv_v2_source_base_unknown`）、写入 `csv_v2` 快照、旧非 RMB 只读按 CNY 取名导出；v3 纯函数 half-up 校验/3 位拒绝；映射页保持 v1/v2（`CsvColumnMappingDto` 不扩字段）；导出仍 v2 |
| ObjectBox 导入 | 含/不含 CNY 源行均写完整 CNY 元数据；非 RMB/外币明细快照/审计正确；旧金额列不变；host-import 实跑 |
| 自动记账预留 | 未知 `[currency]` section 忽略且解析等于 builtin；常量存在不启用 |
| FX 源/缓存/隐私 | Frankfurter 数组混合日期、ECB 单引号/派生 EUR（EUR 不存在或软删/非法时跳过不写且不计 stored，n1）/缺 CNY 报错；CNY 永不入表计入 skipped；停用写历史不更新缓存、未知/decimals_unknown 跳过；同事务；失败保留上次成功日期；关闭零请求；仅 HTTPS/禁重定向；catalog 白名单在 Rust（`iso_decimals_supported`） |
| 显示/输入/轮盘 | 右侧单位/负号最前；0 位 prefill/format/parse；跨账本/旧非 RMB 显示 CNY；320dp/1.5x；轮盘预览/取消/确认/最近/无障碍；非 CNY 主币账本选 CNY 暂不可用（`selected_currency_id=0` 与 CNY id=0 冲突，已知限制，后续哨兵解决）；guard 测试与 ¥/s.yuan 清零 |
| 升级提示 | 升级库展示一次后 config 清除，重开不再弹；备份页常驻提示；发布说明含单向升级 |
| Stage 2 契约 | v3 导出切换、XLSX 5 列、JNI/panel 币种字段/`ERR_CURRENCY=8`、通知正文 |

## 红线约束

- 不新增 Rust crate、pub 依赖或网络框架；不引入 tokio/WorkManager/第二套日志生态；Flutter 用 SDK `ListWheelScrollView`，Android framework 自绘不引 AndroidX/Material。
- 禁浮点存钱/存汇率；金额 `i64` 分、时间 `i64` UTC 毫秒、汇率 `i64` e8；仅渲染换算可带原因局部放宽 lint。`rstar-core` 零 IO；换算纯函数在 core，SQL/缓存/查询在 storage，网络在 Dart。
- 软删优先、多步写入同事务、迁移幂等、替换可回滚；合成回归；测试只用合成数据；`scripts/check-source.sh:53` 对新增源码 `amount_cents=` 判红，迁移/回归测试避免该字面量（不改门禁）。
- 公共边界（DDL、DTO、bridge 签名、CSV/XLSX 列、备份格式、JNI 符号/panel JSON）先 ADR + owner 明确确认再实现；生成物 `api.dart`、`frb_generated.*`、`jniLibs/*/librstar_bridge.so`、`scripts/native-artifacts.lock` 禁手改，按 `docs/maintenance/pitfalls.md:65-84` 重生成并跑 `bash scripts/gate.sh`。
- 旧非 RMB 待审计只读本（`currency_id != 0 && currency_audit == 1`）Stage 1 不可写且按 CNY 显示，不按书币种误导；`audit=0/2` 按书币种可写；缺率绝不 1:1；3 位币种排除；不暴露占位/假按钮。

## 备选与否决理由

- **Plan A（`amount_cents` 永远存人民币）**：报表/预算/搜索/跨账本全部改动大且口径不稳；否决。
- **按切换日当前汇率一键换算**：历史金额不可复现；否决，按交易日期历史汇率 + 快照。
- **本期支持 3 位小数**：需改分存储模型；拒绝并显式报错。
- **继续 `rate_x1000` 或多套汇率真相**：精度不够且漂移；e8 + 唯一优先级 + 明确方向。
- **静默 1:1 / `rate<=0` 回退 1000**：把缺失汇率伪装正确；返回稳定错误码。
- **保留旧 `convert_currency` 与 `convert_currency_amount` 并行/客户端传汇率**：会产生两套口径与旧截断/1:1 旧路径；Stage 1 切唯一新路径并移除输入汇率。
- **旧非 RMB 只读本按书币种显示**：重现「数值按人民币、符号按美元」误导；Q3 A 按 CNY + 提示。
- **Stage 1 只做目录/汇率/静态显示、外币记账留 Stage 2（原 Q1 A）**：owner 否决 Q1 A，选 B 将 2A 核心提前以尽早可用并迫使所有入口走新换算。
- **e8 快照固定容差 ≤1 分/单腿精确**：对逆汇率大金额不成立；改精确有理数复算 + 推导上界。
- **用 Dart/Flutter 映射表或 `iso_currency_meta.dart` 决定小数位**：与数据层漂移；白名单下放 Rust，显示只读 DTO。
- **v2 导入按 `rate_x1000` 精确重算并假定来源主币**：新写入精确 `RateRatio` 行的高精度镜像无法往返（USD 7.1234/JPY 24.199/VND 失败），且跨主币会把来源基准金额静默写入目标账本；改为基准金额权威 + 推导容差 + 来源主币判定拒绝异主币/无基准行文件。
- **Stage 1 扩 `CsvColumnMappingDto`/映射页支持 v3 字段**：与「v3 仅常量/纯函数、不经 bridge/UI」矛盾且引入无消费方入口；按 R8(b) 延到 Stage 2。
- **`update_book` 顺手切币种**：违反 owner 决定与审计/备份要求；Stage 3 独立 `convert_book_currency`。
- **自动记账规则 JSON/占位入口**：违反 ADR-0058 与 release 红线；只留兼容测试与常量。
- **自建第二套撤销状态机**：复用现有备份服务。
- **Android `NumberPicker`/debug HTTP 例外**：观感不符/ release `.so` 无法判断；自绘与仅 HTTPS。

## 未决确认项

owner 已拍板全部语义选择题（含 Q1 B、Q2 B、Q3 A 与 half-up / CSV v3 导出留 Stage 2 / `convert_book_currency`），并按第三轮 R8(b) 确认 Stage 1 映射页仅 v1/v2、v3 映射字段与 `CsvColumnMappingDto` 扩字段延 Stage 2。本 ADR 保持 Proposed，待 owner 对最终修订后的公共边界（schema v11、DTO/bridge 签名、CSV 映射 DTO（Stage 1 结构不变）、文档状态更新）最终确认后批准实施。

## 第三轮复核修订记录（2026-12-15）

| 编号 | 改动位置 |
|---|---|
| UX B1 | §7.4、§7.5、§8.4、总不变量、兼容矩阵、红线、测试矩阵：只读/CNY 显示谓词统一 `currency_id != 0 && currency_audit == 1`；真值表测试 `(1,0)→USD/(1,1)→CNY/(1,2)→USD/(0,1)→CNY 可写`。 |
| facts R7 | §12.1：v2 基准金额权威 + 推导容差 + 反向推导 `currency_rate_e8` + `rate_x1000` 允许 0 + `csv_v2_rate_underflow`；来源主币由基准行判定，跨主币/无基准行拒绝（`csv_v2_source_base_mismatch`/`csv_v2_source_base_unknown`）；测试矩阵同步。 |
| facts R8 (b) | 范围、Q2 B、§12.2、§12.3、兼容矩阵、测试矩阵、备选：Stage 1 映射页仅 v1/v2，`CsvColumnMappingDto` 不扩字段/不加 4 个 v3 下拉，v3 映射字段延 Stage 2。 |
| n1 | §10.7、测试矩阵：ECB 派生 EUR 需 EUR 存在且 `deleted=0`/合法 decimals，否则不写不计 `stored`（也不计 `skipped`）。 |
| n2 | §12.1：旧非 RMB 只读账本（`audit==1`）v2 导出不拒绝、直记行按 CNY 名称（与 §7.4 一致）。 |
| n3 | §10.9：白名单符号改为 `rstar_core::currency::iso_decimals_supported(code) -> Option<i64>`。 |
| n4 | §7.5：`displayCurrencyForBook` 入参固定为 `display_currency_*` 名义字段，只做字段映射、重复调用幂等。 |
