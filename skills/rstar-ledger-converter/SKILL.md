---
name: rstar-ledger-converter
description: "把第三方账单和旧版 Rstar 导出转换为冻结的 18 列 standard-ledger-v1 CSV/XLSX，支持 29 列 standard-ledger-v2 离线校验与 h1: 导入键生成（v2 需新版 Rstar，App 侧 v2 导入导出由后续卡落地），并提供 photo-package-v1 图文包制作、导出与离线校验（本地离线、Python 3.8+ 零依赖）。两条路径：固定适配器（有版本与合成夹具）自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX；小星记账先补当前基线依据与合成夹具后再纳入固定适配器。微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记 共 9 类第三方来源在 Skill 内提供逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；模型只提草案，不确定即问用户，不猜歧义或编造未出现列；App 不做第三方直导。"
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；在本地终端运行，脚本不自动安装依赖。"
---

# Rstar 账单转换 Skill（standard-ledger-v1/v2 + photo-package-v1）

本 Skill 把外部账单或 Rstar 旧版导出转换为符合 **18 列 `standard-ledger-v1`** 的 CSV/XLSX，
也支持 **29 列 `standard-ledger-v2`** 的离线校验、无损互转与 `h1:` 导入键生成（v2 需新版
Rstar，App 侧 v2 导入导出由后续卡落地）。还提供 `photo-package-v1` 带图片账单包的导入制作、
导出制作与离线校验（导入 + 导出同一契约，可互导）。版本号以包内 `VERSION` 为单一版本源，
本文件不写死版本号。

规范语义以 [references/standard-ledger-v1.md](references/standard-ledger-v1.md)（v1 冻结，校验和
`references/standard-ledger-v1.sha256`）、[references/standard-ledger-v2.md](references/standard-ledger-v2.md)
（v2，校验和 `references/standard-ledger-v2.sha256`）为准，均固定 LF、严禁改写；图文包以
[references/photo-package-v1.md](references/photo-package-v1.md) 为准（校验和
`references/photo-package-v1.sha256`，固定 LF、逐字节冻结；只接受 18 列 v1 账单，遇到 v2 明确拒绝）。

## 0. 第一次使用：先跑合成示例（文字步骤，无截图）

完整从零教程（三套 shell 单行命令、严格 context 向导、第三方 mapping 与导入前验收）见
[references/onboarding.md](references/onboarding.md)，错误恢复见
[references/troubleshooting.md](references/troubleshooting.md)。首启不依赖 Bash、不含截图；安装包顶层另有 `QUICKSTART.md`（本页不链接源树不存在的文件）。

1. **检查 Python（不自动安装）**：需要 Python 3.8+；没有时先向用户说明并取得明确请求再安装，Skill 不联网、不安装、不 pip。

   ```powershell
   py -3 --version
   ```

   ```sh
   python3 --version
   ```

2. **进入解压后的 Skill 根目录，先跑合成示例**（仓库根运行时 `scripts` 换成 `skills/rstar-ledger-converter/scripts`；Windows 可用 `py -3` 并把 `/` 换 `\`）：

   ```powershell
   py -3 scripts\self_test.py --root .
   py -3 scripts\validate_ledger_table.py examples\sample-ledger.csv --ledger-context examples\sample-ledger-context.json --json
   py -3 scripts\validate_photo_package.py examples\photo-package-sample.zip --ledger-context examples\sample-ledger-context.json
   ```

   ```sh
   python3 scripts/self_test.py --root .
   python3 scripts/validate_ledger_table.py examples/sample-ledger.csv --ledger-context examples/sample-ledger-context.json --json
   python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
   ```

   成功判据：`self_test.py` 退出码 `0`；先输出 v1/photo/v2 三行规范 SHA（精确值见 [references/onboarding.md](references/onboarding.md)），再输出 `self_test (packed): PASS (scripts=13, samples=5, vectors=106, security=179, roundtrip_privacy=5, strict_context=12, wizard=4, safe_convert=70, legacy_adapters=79, photo_examples=5, photo_vectors=82)`，仓库根输出同计数但为 `self_test (repo): PASS (...)`；表格校验退出 `0` 且精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}`（XLSX 时 `"format":"xlsx"`；v2 示例 `sample-ledger-v2.csv`/`.xlsx` 为 `rows`:7）；图文包校验退出 `0` 且输出 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`。缺 `--ledger-context` 均退出 `2` 并输出 `context_required`（不输出 `ok:true`）。

3. **准备隔离工作区与严格 context**：源文件只读，工作文件放 `work/`、mapping/receipt 放 `work/receipts/`；`rstar-book-context.v1` 格式见 [references/book-context-v1.md](references/book-context-v1.md)，模板 [templates/book-context.v1.json](templates/book-context.v1.json)；推荐本地向导生成（写出前调用同一严格校验）：

   ```powershell
   py -3 scripts\make_book_context.py --out work\book-context.v1.json
   ```

   ```sh
   python3 scripts/make_book_context.py --out work/book-context.v1.json
   ```

   四个表格/图文校验命令必须带 `--ledger-context`；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 必须带 `--context`。缺 context 退 `2` 并报 `context_required`，没有无 context 路径。

4. **先选来源路径**：旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX 走固定适配器 `convert_rstar_legacy_csv.py` / `convert_rstar_legacy_xlsx.py`（`preview` → `confirm` 逐项确认并输入 `CONFIRM` → `run` → `verify`，不接受 `--yes`；命令见 [references/onboarding.md](references/onboarding.md) 第 3 步，表头见 [references/source-mappings.md](references/source-mappings.md)；小星记账待补依据与夹具，`.xls` 不支持）；9 类第三方（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）走 [references/third-party-headers/README.md](references/third-party-headers/README.md) 的逐表头说明 + `mapping.draft.json` → 本地 `preview`（逐列绑定、全部歧义与前后 20 行）→ 用户逐项 `confirm` 生成 `mapping.confirmed.json` → `safe_convert.py run`/`verify` 重放。不确定就停下来问用户，不猜歧义金额/日期、不编造未出现列；App 不做第三方直导。

5. **生成、严格校验、最终重算**：只有用户确认的 mapping 才能 `safe_convert.py run`/`verify`（receipt 在 `work/receipts/`；`verify` 从原始源+确认 mapping+严格 context 重算核对，手写/篡改 receipt 必失败）。命令见 [references/onboarding.md](references/onboarding.md) 第 3–4 步；标准表最终还须过 `validate_ledger_table.py ... --ledger-context ... --json`。图文包为可选流程，build/export/validate 全部带 `--ledger-context`，缺 context 退出 `2` 且不留 ZIP/半成品。

6. **导入前验收**：表格/图文命令带严格 `--ledger-context` 且 0 错；`safe_convert.py verify` 退出 `0` 且 `verdict:"ok"`；源 SHA 未变、行数守恒、receipt 最终；`draft`/缺 context/无 receipt 不入 App。清单见 [references/onboarding.md](references/onboarding.md) 第 6 步与 [references/troubleshooting.md](references/troubleshooting.md)。

## 诚实隐私边界（必读）

- **脚本零联网、零第三方依赖、只读输入不回写**：Skill 内全部 Python 脚本（含 v2 校验、转换与 `import_key.py`）仅使用 Python 3.8+ 标准库在本地执行，不发起网络请求、不启动子进程、不修改源文件；错误、报告与缺失项已脱敏，**绝不回显原始备注、金额数值、账户/分类/成员名、订单号、键值、绝对路径或损坏的 `img_json` 原文**。
- **云端模型 harness 的边界**：云端模型对话上下文受服务商隐私条款约束；敏感账单优先本地离线模型，仅以本地脚本校验替代上传原始内容。
- **严禁提交或外传真实数据**：示例数据与图片均为 100% 合成；不要把真实账单、截图、备注、卡号、订单号、个人路径或令牌放进对话、示例或提交。云端 AI 读图/整理须先取得图片主人明确同意，禁止默认上传真实截图。
- **转换能力真相**：固定适配器（有版本与合成夹具）自动转换旧 Rstar CSV 与旧 6 表 XLSX；小星记账先补依据与合成夹具后再纳入。9 类第三方走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」，模型只提草案、不直接写最终列，不确定即问用户；App 不做第三方直导。

## Phase 1 导入边界与规范化（必读）

完整口径见 [references/import-phase1-semantics.md](references/import-phase1-semantics.md)。

- **Q1 边界**：App 只接收 18 列 `standard-ledger-v1` CSV/XLSX 与 `photo-package-v1` 图文包，不做第三方/旧账单直导，也不自动建账户/分类/成员；9 类第三方与旧 Rstar 导出只在转换 Skill 本机离线转换，小星暂非固定适配器、`.xls` 不支持。App 侧 v2 导入导出由后续卡落地，本 Skill 不虚称当前 App 已支持 v2。
- **规范化**：CSV 仅 UTF-8（可带 BOM）/GB18030/GBK 严格解码，非法字节稳定拒绝不替换；金额只按用户确认规则清全角数字、币种符号与合法千分位，歧义列入待确认项（旧适配器遇负号等报 `needs_user_confirmation`），非法保留交 `amount_invalid`；日期规范化为本地墙上时间 `YYYY-MM-DD HH:MM:SS`；XLSX 日期样式数值日期按 1900/1904、序列 0/1 零点、假闰日 60 拒绝、小数秒 half-up 转换（仅 Skill 侧，App 不解析数值日期，遇数值日期提示「日期列需为文本」）。
- **限额/恶意/缺失项**：CSV/XLSX ≤64 MiB、≤50,000 行、字段 ≤1 MiB、行 ≤4 MiB、CSV ≤256 列与 XLSX 条目/XML 限额；加密/DTD/外链/公式/路径穿越稳定拒绝；`= + - @` 开头文本按普通文本安全往返。`missing-items` 只读输出 `rstar-missing-items.v1` 本地 JSON，不建项、不写 App 库；固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告。v2 校验与 `import_key.py` 提供 `h1:` 生成/校验/文件内重复报告，只做文件校验，不导出 App 账本、不写 App 数据库、不实现 App 导出前预检或 `photo-package-v2`。
- **隐私**：错误、报告与缺失项摘要不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、绝对路径或损坏 `img_json`；receipt 不回显源原文/备注/逐行金额/账户卡号/订单号/名称/绝对路径，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要（分享前请脱敏）；缺项名称仅写入显式本地 JSON；脚本本地离线不上传，模型只提草案、用户确认后脚本重放。

## 文件导航

- 冻结规范：[references/standard-ledger-v1.md](references/standard-ledger-v1.md)、[references/standard-ledger-v2.md](references/standard-ledger-v2.md)（v2 需新版 Rstar，App 侧 v2 导入导出由后续卡落地）
- 导入边界、Phase 1 规范化与隐私口径：[references/import-phase1-semantics.md](references/import-phase1-semantics.md)
- 图文包规范（导入 + 导出）：[references/photo-package-v1.md](references/photo-package-v1.md)
- 图文包小白流程：[references/photo-workflow.md](references/photo-workflow.md)
- 首次使用与第三方 mapping 预览/逐项确认/重放命令：[references/onboarding.md](references/onboarding.md)
- 排障（错误码 → 原因 → 修复 → 重跑）：[references/troubleshooting.md](references/troubleshooting.md)
- 严格账本上下文 `rstar-book-context.v1`：[references/book-context-v1.md](references/book-context-v1.md)
- 源格式映射：[references/source-mappings.md](references/source-mappings.md)（固定适配器、mapping 草案、用户确认与脚本重放边界）
- 第三方 9 类逐表头说明：[references/third-party-headers/README.md](references/third-party-headers/README.md)（逐表头含义/别名/格式/约束、问用户话术、草案示例与向量索引）
- 模板：[templates/standard-ledger-template.csv](templates/standard-ledger-template.csv)、[templates/book-context.v1.json](templates/book-context.v1.json)
- 图文包映射模板：[templates/photo-mapping-template.csv](templates/photo-mapping-template.csv)
- 合成示例：[examples/sample-ledger.csv](examples/sample-ledger.csv)、[examples/sample-ledger.xlsx](examples/sample-ledger.xlsx)、[examples/sample-ledger-v2.csv](examples/sample-ledger-v2.csv)、[examples/sample-ledger-v2.xlsx](examples/sample-ledger-v2.xlsx)、[examples/sample-ledger-context.json](examples/sample-ledger-context.json)、[examples/photo-mapping-sample.csv](examples/photo-mapping-sample.csv)、[examples/photo-package-sample.zip](examples/photo-package-sample.zip)（示例图片在 `examples/photos-sample/`）
- 校验向量：[test-vectors/validation-cases.json](test-vectors/validation-cases.json)、[test-vectors/v2-cases.json](test-vectors/v2-cases.json)、[test-vectors/photo-cases.json](test-vectors/photo-cases.json)、[test-vectors/import-normalization-cases.json](test-vectors/import-normalization-cases.json)
- 工具脚本（Python 3.8+ 纯标准库）：
  - [scripts/validate_ledger_table.py](scripts/validate_ledger_table.py)
  - [scripts/csv_xlsx_convert.py](scripts/csv_xlsx_convert.py)
  - [scripts/import_key.py](scripts/import_key.py)（`h1:` 导入键生成/校验与文件内重复报告，不回显订单号或键值）
  - [scripts/make_book_context.py](scripts/make_book_context.py)（严格 context 本地向导）
  - [scripts/safe_convert.py](scripts/safe_convert.py)（只读预览 `preview`、本地逐项确认 `confirm`、用户确认 mapping 的确定性重放 `run` 与重算验收 `verify`、本地缺失项清单 `missing-items`）
  - [scripts/convert_rstar_legacy_csv.py](scripts/convert_rstar_legacy_csv.py)（旧 Rstar CSV v4/v1/v2/v3 固定适配器）
  - [scripts/convert_rstar_legacy_xlsx.py](scripts/convert_rstar_legacy_xlsx.py)（旧 6 表 XLSX 固定适配器）
  - `scripts/convert_legacy_common.py`（旧格式适配器共享确认/重放/回执引擎，随包分发）
  - [scripts/build_photo_package.py](scripts/build_photo_package.py)（图文包导入制作）
  - [scripts/export_photo_package.py](scripts/export_photo_package.py)（图文包导出制作）
  - [scripts/validate_photo_package.py](scripts/validate_photo_package.py)（导入/导出统一离线校验）
  - [scripts/self_test.py](scripts/self_test.py)
  - `scripts/ledger_common.py`（共享实现，随包分发）

## 能力与边界

以下支持来源、能力与限制由 `scripts/skill-capabilities.json`（capability manifest）生成；修改来源或边界须同步该清单并通过门禁。

- 固定适配器（有版本与合成夹具）：自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX；小星记账先补当前基线依据与合成夹具后再纳入固定适配器。
- 第三方 9 类（逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；App 不做第三方直导）：微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记。
- 能力：standard-ledger-v1 18 列与 standard-ledger-v2 29 列 CSV/XLSX 校验与无损互转（v2 需新版 Rstar，App 侧 v2 导入导出由后续卡实现）；h1: 导入键生成/校验与文件内重复报告（v1 输出不承载 h1:）；固定适配器（有版本与合成夹具）转换旧 Rstar CSV 与旧 6 表 XLSX（小星记账待补依据+夹具）；9 类第三方来源逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；photo-package-v1 图文包制作、导出与离线校验。
- 限制：模型只提 mapping 草案，未确认草案仅标 draft，不能交付；不猜歧义金额/日期，不编造源文件未出现的列；App 不做第三方直导；v2 只做文件校验与导入键生成，不导出 App 账本、不写 App 数据库、不实现 App 导出前预检或 photo-package-v2；所有表格/photo 校验命令必须带严格 --ledger-context，不保留无 context 通过路径；脚本零第三方依赖、零联网、零子进程、只读输入。

## 4 步转换 SOP

### 第 1 步：只读读取源账单与确认表头

先只读查看源文件的表头与前几行样本，确定其来源格式（参照 [references/source-mappings.md](references/source-mappings.md)；第三方 9 类逐表头说明见 [references/third-party-headers/README.md](references/third-party-headers/README.md)）。

- **先选路径**：旧 Rstar CSV / 旧 6 表 XLSX 走有版本与合成夹具的固定适配器（小星记账先补依据+夹具后再纳入）；9 类第三方来源（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」；App 不做第三方直导。
- 不修改原始文件；如源为加密/专有格式或受口令保护，请让用户自行导出为明文 CSV/XLSX。
- **不猜测未确认的字段**：若某列含义不明确、账户无法对应、大类缺失、转账对方账户不清或收支方向存疑，**必须列为待用户确认项**，禁止臆造账户名、分类名或金额。
- 跳过或提醒用户处理：交易关闭/取消/失败的订单、系统余额调整行、无法归属到现有账本主币的 3 位小数币种（`KWD`/`BHD`/`OMR`/`JOD`/`TND`/`LYD`/`IQD`）等。

### 第 2 步：对照目标账本账户 / 分类 / 成员映射

Rstar 导入器**严拒缺失项且零自动新建**：目标账本中不存在或重名的 `账户`、`对方账户`、`大类`、`小类` 或 `借贷对方` 会导致整文件被拒（All-or-Nothing）。

向用户确认并收集一份脱敏的目标账本映射上下文（严格 JSON `--ledger-context` 必填，格式见 [references/book-context-v1.md](references/book-context-v1.md)、可解析模板 [templates/book-context.v1.json](templates/book-context.v1.json)、合成示例 [examples/sample-ledger-context.json](examples/sample-ledger-context.json)）：

1. `schema` 必须为 `"rstar-book-context.v1"`；顶层只允许 `schema`/`base_currency`/`currencies`/`accounts`/`members`/`groups`，未知键拒绝。
2. 账本主币 3 位 ISO 代码（如 `CNY`、`USD`、`JPY`）与可用小数位（仅 `0`/`2`）；`currencies` 非空且每项含 `code`/`name`/`decimals`/`enabled`/`deleted`/`decimals_unknown`，可列停用/已删/3 位小数/未知小数位币种，仅当输出行引用时才报 `currency_disabled`/`currency_unknown`/`currency_decimals_unsupported`。
3. 目标账本存活账户名列表（非空、去重、无空白名称）；`groups` 非空对象按 `支出`/`收入`/`应付款`/`应收款`/`转账`/`借贷` 分组列出一级大类与二级小类，转账不填大类。
4. `members` 仅当借贷行 `借贷对方` 非空时需要校验（此时必须显式给出，可为 `[]`）；无法确定某笔流水的账户或分类时请用户指定或先在 Rstar 创建。

推荐用本地向导生成 `work/book-context.v1.json`（不手抄注释 JSON，写出前调用同一严格校验）：

```sh
python3 scripts/make_book_context.py --out work/book-context.v1.json
```

所有表格/photo 校验命令必须带完整严格 `--ledger-context`，`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 必须带严格 `--context`；缺 context 直接失败（退出码 2、`context_required`），不输出 `ok:true`，也不保留 `--book-base` 替代路径。第三方 mapping 的预览、确认与重放步骤见 [references/onboarding.md](references/onboarding.md)。

### 第 3 步：按用户确认的 mapping 生成精确 18 列 v1（或 29 列 v2）标准单表（CSV 或 XLSX）

模型只提 mapping 草案并把歧义列为待确认项；未确认草案只标 `draft`、不能交付。用户通过本地复核确认后，由确定性脚本按已确认 mapping 重放生成精确 18 列 v1；v2 仅做离线校验/无损互转/导入键，不改变固定适配器与 `safe_convert.py` 只输出 v1 的边界。以 [templates/standard-ledger-template.csv](templates/standard-ledger-template.csv) 为起点核对：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
```

核心映射纪律（详见规范第 3、4 节）：

- **第 1 列 `类型`**：仅允许 `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款`；旧别名 `应付`/`应收` 必须改为 `应付款`/`应收款`。
- **第 2 列 `日期`**：统一转为本地时间 `YYYY-MM-DD HH:MM:SS`；`date_strategy.mode=auto` 识别常见无歧义格式并规范化为文本，XLSX 日期样式数值日期按 1900/1904 规则转为文本（不猜缺时间/日序歧义，遇歧义报 `needs_user_confirmation`）。
- **第 3–4 列 `大类`/`小类`**：转账必须留空；非转账 `大类` 必填。
- **第 5 列 `金额`**：**恒为账本主币 `amount_cents` 的非负定点十进制**（禁浮点、负号、千分位、币种符号）。
- **第 7 列 `对方账户`**：转账必填且 `!= 账户`；借贷可选；收支/预记留空。
- **第 8 列 `报销`**：仅 `""`/`待报销`/`已报销`；兼容历史「收入+报销」行；转账/借贷必须留空。
- **第 11 列 `收付状态`**：仅 `应付款`/`应收款` 可填 `未付`/`已付`，其余留空。
- **第 12 列 `借贷对方`**：仅 `借贷` 可填，其余留空。
- **第 14、17、18 列（历史外币快照）**：普通行第 14 列留空或填主币 ISO，第 17、18 列留空；快照行须同时填非主币 ISO、原币金额（按该币种小数位）与非负整数 `汇率x1000`（允许 `0`，如 VND），并满足 `ADR-0077 §12` 容差。
- **第 15–16 列 `优惠`/`手续费`**：`优惠` 仅 `支出`/`收入` 可填；`手续费` 仅 `支出`/`转账` 可填，其余类型留空。
- **数字与小数位**：日期、金额、原币金额、优惠、手续费与 `汇率x1000` 仅接受 ASCII 数字；2 位币种小数位 `<= 2`（`10.000` 非法），0 位币种严禁小数点（`10.0` 非法）。源文件可先严格解码与清洗全角数字/已确认千分位/币种符号；输出只写标准 ASCII 定点文本，v1 不含 `h1:`。
- **严格 context**：`--ledger-context` 为版本化严格 JSON（必填），严格检查 `currencies`/`accounts`/`groups`（借贷行带非空 `借贷对方` 时还需 `members`），并核对输出行引用币种 `deleted=0`、`enabled=1`、`decimals ∈ {0, 2}`、`decimals_unknown=0`。
- CSV 中含逗号、双引号或换行的备注须按 RFC 4180 双引号包裹并把内部 `"` 转义为 `""`。

### 第 4 步：反复运行本地校验器直到 0 错（按需无损互转）

Windows 下若 `python3` 不可用，可改用 `python` 或 `py -3` 并把 `/` 换成 `\`；以下每条均为可复制的单行命令：

```sh
# 1) 严格对照目标账本账户/分类/成员/币种校验（必须带完整严格 --ledger-context）
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.csv --ledger-context path/to/book-context.json --json
# 2) 按需在标准 CSV 与标准 XLSX（工作表名「账单」）之间无损互转
#    注意：本脚本仅处理已符合 18 列标准表的 CSV/XLSX；
#    旧 Rstar CSV/旧 6 表由固定适配器转换，9 类第三方来源走表头说明+mapping 草案+用户确认+脚本重放。
python3 skills/rstar-ledger-converter/scripts/csv_xlsx_convert.py --in path/to/output.csv --out path/to/output.xlsx
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.xlsx --ledger-context path/to/book-context.json --json
# 2b) v2 示例校验与 h1: 导入键（只读、不回显订单号/键值；v2 互转保留标记、29 列与 h1:）
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py skills/rstar-ledger-converter/examples/sample-ledger-v2.csv --ledger-context path/to/book-context.json --json
python3 skills/rstar-ledger-converter/scripts/import_key.py make --source-kind wechat --order-id <原始订单号> --json
python3 skills/rstar-ledger-converter/scripts/import_key.py report --ledger path/to/ledger-v2.csv
# 3) 用户确认的 mapping 重放与最终重算验收（receipt 只放 work/receipts/）
python3 skills/rstar-ledger-converter/scripts/safe_convert.py run --source work/input.csv --mapping work/receipts/mapping.confirmed.json --context work/book-context.v1.json --out work/output/standard.csv --receipt-dir work/receipts
python3 skills/rstar-ledger-converter/scripts/safe_convert.py verify --source work/input.csv --mapping work/receipts/mapping.confirmed.json --context work/book-context.v1.json --artifact work/output/standard.csv --receipt-dir work/receipts
```

退出码：`0` 通过、`1` 内容校验失败、`2` 参数/context/IO 错。`validate_ledger_table.py --json` 成功精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}`（`format` 随输入 `csv`/`xlsx`，`rows` 随数据变化；v2 按稳定码、行号、列名脱敏返回），缺 `--ledger-context` 退出 2 并输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`。根据脱敏错误码、`row` 与 `column` 逐项修正并重跑至 `ok: true`（0 错）。

## 图文包 5 步流程（photo-package-v1）

小白向逐步说明见 [references/photo-workflow.md](references/photo-workflow.md)。核心命令如下：

```sh
# 1) 导入制作：标准账单 + 3 列映射 + 图片目录 -> 可导入 App 的图文包（成功输出严格 JSON，如 photos=4）
python3 scripts/build_photo_package.py --ledger path/to/standard-ledger.csv --mapping path/to/photo-mapping.csv --photos-dir path/to/photos --ledger-context path/to/book-context.json --out path/to/photo-package.zip [--strip-metadata]
# 2) 导出制作：标准账单（CSV/XLSX）+ 图片目录 + 3 列映射 -> 带 export-manifest.json 的导出包
python3 scripts/export_photo_package.py --ledger path/to/standard-ledger.csv --photos-dir path/to/photos --mapping path/to/photo-mapping.csv --ledger-context path/to/book-context.json --out path/to/export-package.zip [--exported-at-ms <i64>]
# 3) 离线校验（导入包与导出包共用同一校验器，必须带严格 context）
python3 scripts/validate_photo_package.py path/to/photo-package.zip --ledger-context path/to/book-context.json
```

Windows 下把 `python3` 换成 `py -3`、路径 `/` 换成 `\`；三条命令均为单行，不要复制 POSIX 续行。

三个图文包命令成功均输出单行紧凑 JSON（退出码 0）：build 为 `{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`；export 为 `{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}`；validate 为 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`。缺 `--ledger-context` 均退出 2 并输出 `context_required` 紧凑 JSON，不留下 ZIP/半成品。

关键规则（完整语义以 [references/photo-package-v1.md](references/photo-package-v1.md) 为准）：

- **固定 3 列映射模板**：`数据行号,图片路径,顺序`（UTF-8；`数据行号` 跳过空行从 1 起，`顺序` 同行从 1 连续；路径相对 `--photos-dir`，禁绝对路径、反斜杠、`..`、控制字符，层级 ≤6、长度 ≤200 字符）。
- **格式与限额**：仅 JPEG/JPG、PNG、WebP（扩展名 + 魔数双校验；GIF/HEIC 拒绝）；单张 ≤8 MiB、总数 ≤2,000、解压总图 ≤128 MiB、ZIP ≤64 MiB、条目 ≤2,500；压缩比 100:1 只约束 `photos/**`（`ledger.xlsx` 的 XML 不受误拒）。
- **零图与空账本**：零图包 `photos.csv` 仅表头，`photos/` 可缺省或为空；账单须 ≥1 数据行，0 行报「没有可转换的账目」、退出非 0、不产 ZIP/半成品。
- **`photos.csv` 4 列**：`数据行号,图片顺序,图片路径,SHA256`。导入时每行顺序连续；**导出时按实际随包图片每行从 1 连续重编 `1..M`**（跳过缺图/不可打包/损坏后不断号），原位置只记在 manifest 的可空 `source_order`。
- **导出三类跳过，均继续不中断**：缺图 → `missing_photos`（`missing_file`）；格式不支持/单张 >8 MiB/读取失败 → `unsupported_photos`（`unsupported_format`/`photo_too_large`/`read_error`，单张 >8 MiB 只跳过、不是整包失败）；`img_json` 损坏/非法 → `invalid_refs`（整行损坏固定 1 条：`key=""`、`source_order=null`、`source_index=null`、`reason="invalid_img_json"`，绝不回显原值/路径/控制字符）。全部被跳过仍产出合法零图包并在 manifest 列明。
- **清单硬上限**：三类跳过合计 ≤5,000 条，`export-manifest.json` 严格 JSON ≤1 MiB；超限导出报 `export_limit_exceeded`、退出非 0、无 ZIP/半成品（不截断、不放宽）；校验器对任何 manifest 强制严格 JSON/固定字段/类型/上限，不满足报 `PHOTO_PKG_ERR:invalid_export_manifest`。
- **重名冲突**：导入制作时同一输出路径重名直接拒绝，不自动重命名、不加冲突后缀。
- **去 EXIF/GPS（可选）**：`build_photo_package.py --strip-metadata` 不改原图，仅在输出副本移除 JPEG APP1 EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP 后重算 SHA-256；无法安全解析则拒绝。**去元数据不等于内容脱敏**（截图画面仍可能含姓名、单号）。
- **隐私与去向**：导入 App 后原图保存在本机，若开启云盘照片同步会按现有设置上传（确认前可跳转关闭）；导出包不会自动上传，保存到网盘/同步文件夹时由对应服务设置决定上传/备份。
- **补图**：先导入标准 CSV/XLSX，再导入内含**字节完全相同**账单的图文包，可补图到既有批次而不新增明细。补图要求目标行无已有图片且图片记录无损坏；冲突时文案为「其中 N 行已有图片，M 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入」（N=`conflict_rows` 总数、M=`invalid_img_rows`，可重叠；`NULL`/空串/`{"s":[]}` 不算冲突）。补图可审计、可撤销。
- **AI 边界**：映射默认由用户手工填写或本地模型读图填写；云端 AI 读图必须用户明确同意，禁止默认上传真实截图；App 不做 OCR 自动建账。

## 不随标准表格往返的字段（须如实告知用户）

标准 v1 18 列只导入可重建的业务流水；v2 29 列额外承载退款子单/差额、组合组、借贷方向/对方金额/到期还款日/手续费含金额、`是否报销` 与 `h1:` 导入键（默认导出仍为 v1，只有账本含 v1 无法无损表达的内容时整文件导出 v2，App 侧导出与预检由后续卡落地）。两版均不随表格往返：

- 照片附件（`img_json` 不随表格本身往返；请用本 Skill 的 `photo-package-v1` 图文包 / `.rstar` 备份 / 照片导出 / 云同步；photo-package-v1 只接受 v1）
- 系统余额对账调整行（`detail_type = 4`）
- 拆分/合并血缘、明细关联组、核对标记、周期绑定、成员分摊（v12 已退场）与其它 `.rstar` 整库备份拥有的内容

## 自测

```sh
python3 skills/rstar-ledger-converter/scripts/self_test.py --root .
```

自测覆盖：v1/v2/图文包规范校验和与向量、v2 29 列与 `h1:` 生成/校验/重复报告及残留 `bx_state` 归一、图文包导入/导出制作与统一校验器、73+ 条图文包向量（多图/多行/XLSX/空清单/同内容复用/GIF/HEIC 拒绝/EXIF 去除/3 图缺 1 重编往返/三类跳过/单张 >8 MiB/零图两形态/0 行不产包/5,000 与 5,001 边界/manifest >1 MiB/整行损坏固定向量/脱敏 `key`/补图解析/安全负例）。
