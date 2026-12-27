---
name: rstar-ledger-converter
description: "把第三方账单和旧版 Rstar 导出转换为冻结的 18 列 standard-ledger-v1 CSV/XLSX，支持 29 列 standard-ledger-v2 离线校验、无损互转与 h1: 导入键生成，并提供 photo-package-v1 与 photo-package-v2 图文包的导入制作、导出制作与离线校验，以及 rstar-account-init-v1 账户初始化包模板与离线校验（只处理账户实体，不导流水、不写账本、不支持多币种；本地离线、Python 3.8+ 零依赖）。两条路径：固定适配器（有版本与合成夹具）自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX；微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记 共 8 类第三方来源在 Skill 内提供逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；模型只提草案，不确定即问用户，不猜歧义或编造未出现列；App 不做第三方直导。"
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；在本地终端运行，脚本不自动安装依赖。"
---

# Rstar 账单转换 Skill（standard-ledger-v1/v2 + photo-package-v1/v2 + account-init）

本 Skill 转换外部账单/旧版导出为标准 **18 列 `standard-ledger-v1`** CSV/XLSX，支持 **29 列 `standard-ledger-v2`** 校验/无损互转/`h1:` 导入键，提供 `photo-package-v1`/`photo-package-v2` 图文包制作、导出与校验，以及 `rstar-account-init-v1` 账户初始化包模板与离线校验。版本号以 `VERSION` 为单一版本源。

规范以 [standard-ledger-v1.md](references/standard-ledger-v1.md)、[standard-ledger-v2.md](references/standard-ledger-v2.md)、[photo-package-v1.md](references/photo-package-v1.md)（+`.sha256`）、[photo-package-v2.md](references/photo-package-v2.md)（+`.sha256`）为准（冻结规范固定 LF、严禁改写）；账户初始化包见 [rstar-account-init-v1.md](references/rstar-account-init-v1.md)（非冻结、与 `docs/import` 逐字节一致）。

## 0. 第一次使用：先跑合成示例（文字步骤，无截图）

完整从零教程（三套 shell、context 向导、账户初始化包、mapping 与验收）见 [onboarding.md](references/onboarding.md)，错误恢复见 [troubleshooting.md](references/troubleshooting.md)。首启不依赖 Bash、不含截图；安装包顶层另有 `QUICKSTART.md`。

1. **检查 Python（不自动安装）**：Python 3.8+；没有时先说明并取得明确请求再安装，Skill 不联网、不安装、不 pip。运行 `py -3 --version` 或 `python3 --version`。
2. **在解压后的 Skill 根目录先跑合成示例**（仓库根把 `scripts` 换成 `skills/rstar-ledger-converter/scripts`；Windows 可用 `py -3` 并把 `/` 换 `\`）：
   解压包首次使用先运行 `python3 scripts/materialize_examples.py --out examples`（Windows `py -3 scripts\materialize_examples.py --out examples`）物化 9 个合成二进制示例；详情见 onboarding。

   ```powershell
   py -3 scripts\self_test.py --root .
   py -3 scripts\validate_ledger_table.py examples\sample-ledger.csv --ledger-context examples\sample-ledger-context.json --json
   py -3 scripts\validate_photo_package.py examples\photo-package-sample.zip --ledger-context examples\sample-ledger-context.json
   py -3 scripts\validate_account_init.py templates\rstar-account-init-v1.csv --ledger-context examples\sample-ledger-context.json --json
   ```

   ```sh
   python3 scripts/self_test.py --root .
   python3 scripts/validate_ledger_table.py examples/sample-ledger.csv --ledger-context examples/sample-ledger-context.json --json
   python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
   python3 scripts/validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json
   ```

   成功判据：`self_test.py` 退出码 `0`，输出四行规范 SHA 与 `self_test (packed): PASS (...)`，精确值与计数见 [references/onboarding.md](references/onboarding.md)；三校验命令退出 `0` 且 `ok:true`；缺 `--ledger-context` 退 `2` 并输出 `context_required`。
3. **隔离工作区与严格 context**：源文件只读，工作文件放 `work/`、mapping/receipt 放 `work/receipts/`；`rstar-book-context.v1` 格式见 [references/book-context-v1.md](references/book-context-v1.md)、模板 [templates/book-context.v1.json](templates/book-context.v1.json)，推荐用 `py -3 scripts\make_book_context.py --out work\book-context.v1.json` 生成。五个表格/图文/账户初始化校验命令必须带 `--ledger-context`；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 必须带 `--context`；缺 context 退 `2` 并报 `context_required`。
4. **先选来源路径**：旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX 走固定适配器 `convert_rstar_legacy_csv.py` / `convert_rstar_legacy_xlsx.py`（`preview` → `confirm` 逐项确认并输入 `CONFIRM` → `run` → `verify`，不接受 `--yes`；命令见 [references/onboarding.md](references/onboarding.md) 第 3 步，表头见 [references/source-mappings.md](references/source-mappings.md)；二进制 `.xls` 不支持）。8 类第三方走 [references/third-party-headers/README.md](references/third-party-headers/README.md) 的逐表头说明 + `mapping.draft.json` → 本地 `preview`（逐列绑定、全部歧义与前后 20 行）→ 用户逐项 `confirm` 生成 `mapping.confirmed.json` → `safe_convert.py run`/`verify` 重放。不确定就问用户，不猜歧义、不编造未出现列；App 不做第三方直导。
5. **生成、严格校验、最终重算**：只有确认的 mapping 才能 `safe_convert.py run`/`verify`（receipt 在 `work/receipts/`；`verify` 从源+确认 mapping+严格 context 重算，手写/篡改 receipt 必失败）。标准表最终过 `validate_ledger_table.py ... --ledger-context ... --json`；图文包 build/export/validate 带 `--ledger-context`；账户初始化包用模板后过 `validate_account_init.py ... --ledger-context ... --json`。
6. **导入前验收**：命令带严格 `--ledger-context` 且 0 错；`safe_convert.py verify` 退出 `0` 且 `verdict:"ok"`；源 SHA 未变、行数守恒、receipt 最终；`draft`/缺 context/无 receipt 不入 App；清单见 [references/onboarding.md](references/onboarding.md) 第 6 步与 [references/troubleshooting.md](references/troubleshooting.md)。

## 诚实隐私边界（必读）

- **零联网/零依赖/零子进程/只读**：脚本仅用 Python 3.8+ 标准库，不发起网络请求、不启动子进程、不修改源；错误/报告/缺项已脱敏，不回显原始备注、金额、账户/分类/成员名、订单号、键值、初始化包单元格/图标/路径或损坏 `img_json` 原文。
- **云端**：对话受服务商条款约束；敏感账单优先本地离线模型，不上传原始内容。
- **禁传真实数据**：示例/图片 100% 合成；勿把真实账单、截图、备注、卡号、订单号、个人路径或令牌写入对话/示例/提交；云端 AI 读图须主人明确同意。
- **真实能力**：固定适配器限旧 Rstar CSV/旧 6 表；8 类第三方须 mapping 草案→用户确认→脚本重放；App 不做第三方直导。

## Phase 1 导入边界与规范化（必读）

完整口径见 [import-phase1-semantics.md](references/import-phase1-semantics.md)。

- **Q1 边界**：App 不做第三方/旧账单直导，不自动建账户/分类/成员；本 Skill 支持 18 列 v1、29 列 v2、photo v1/v2 与 `rstar-account-init-v1` 离线校验，App 端可用性以发布版本为准。
- **规范化**：CSV 严格 UTF-8（可 BOM）/GB18030/GBK 解码，非法字节稳定拒绝；金额只按用户确认规则清全角数字、币种符号与合法千分位，歧义待确认（旧适配器负号报 `needs_user_confirmation`），非法交 `amount_invalid`；日期规范为本地墙钟 `YYYY-MM-DD HH:MM:SS`；XLSX 数值日期按 1900/1904、序列 0/1 零点、假闰日 60 拒绝、小数秒 half-up（仅 Skill，App 不解析数值日期）。
- **限额/恶意/缺失项**：CSV/XLSX ≤64 MiB、≤50,000 行、字段 ≤1 MiB、行 ≤4 MiB、CSV ≤256 列与 XLSX 条目/XML 限额；加密/DTD/外链/公式/路径穿越稳定拒绝；`= + - @` 开头文本按普通文本安全往返。`missing-items` 只读输出本地 `rstar-missing-items.v1`，不建项/不写库；固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:`；v2 校验与 `import_key.py` 提供 `h1:` 生成/校验/文件内重复报告，不代表 App 导出/写库。
- **隐私**：错误/报告/缺失项摘要不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、路径或损坏 `img_json`；receipt 仅含行数、排除计数与 `total_amount_cents` 等聚合摘要（分享前脱敏）；缺项名称只写显式本地 JSON；脚本离线，模型只提草案、用户确认后重放。

## 文件导航

- 规范：[standard-ledger-v1.md](references/standard-ledger-v1.md)、[standard-ledger-v2.md](references/standard-ledger-v2.md)、[photo-package-v1.md](references/photo-package-v1.md)、[photo-package-v2.md](references/photo-package-v2.md)、[rstar-account-init-v1.md](references/rstar-account-init-v1.md)（9 列账户清单，不是流水表/第三方账单）
- 边界/流程：[import-phase1-semantics.md](references/import-phase1-semantics.md)、[photo-workflow.md](references/photo-workflow.md)、[source-mappings.md](references/source-mappings.md)（账户初始化不在第三方映射内）、[third-party-headers/README.md](references/third-party-headers/README.md)
- 教程/排障/上下文：[onboarding.md](references/onboarding.md)、[troubleshooting.md](references/troubleshooting.md)、[book-context-v1.md](references/book-context-v1.md)
- 模板：[standard-ledger-template.csv](templates/standard-ledger-template.csv)、[book-context.v1.json](templates/book-context.v1.json)、[photo-mapping-template.csv](templates/photo-mapping-template.csv)、[rstar-account-init-v1.csv](templates/rstar-account-init-v1.csv)
- 示例/向量：`examples/` 下 `sample-ledger.csv`/`.xlsx`、`sample-ledger-v2.csv`/`.xlsx`、`sample-ledger-context.json`、`photo-mapping-sample.csv`、`photo-package-sample.zip`、`photos-sample/`；`test-vectors/` 下 `validation-cases.json`、`v2-cases.json`、`photo-cases.json`、[account-init-cases.json](test-vectors/account-init-cases.json)、`import-normalization-cases.json`
- 脚本（Python 3.8+ 纯标准库，位于 `scripts/`）：`validate_ledger_table.py`、`csv_xlsx_convert.py`、`import_key.py`（`h1:` 生成/校验/重复报告，不回显订单号/键值）、`make_book_context.py`、`safe_convert.py`（`preview`/`confirm`/`run`/`verify`/`missing-items`）、`convert_rstar_legacy_csv.py`、`convert_rstar_legacy_xlsx.py`、`convert_legacy_common.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py`、[validate_account_init.py](scripts/validate_account_init.py)、`self_test.py`、`ledger_common.py`

## 能力与边界

以下支持来源、能力与限制由 `scripts/skill-capabilities.json`（capability manifest）生成；修改来源或边界须同步清单并通过门禁。

- 固定适配器（有版本与合成夹具）：自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX。
- 第三方 8 类（逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；App 不做第三方直导）：微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记。
- 能力：standard-ledger-v1 18 列与 standard-ledger-v2 29 列 CSV/XLSX 校验与无损互转；h1: 导入键生成/校验与文件内重复报告（v1 输出不承载 h1:）；固定适配器（有版本与合成夹具）转换旧 Rstar CSV 与旧 6 表 XLSX；8 类第三方来源逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；photo-package-v1 与 photo-package-v2 图文包制作、导出与离线校验（按内嵌账本版本识别，v2 仅普通行可挂图）；rstar-account-init-v1 账户初始化包模板与离线校验（严格 9 列、8 类账户、仅主币、期初与信用卡字段规则；只做本地文件校验）。
- 限制：模型只提 mapping 草案，未确认草案仅标 draft，不能交付；不猜歧义金额/日期，不编造源文件未出现的列；App 不做第三方直导；v2 与 photo-package-v2 只做本地文件校验与转换；脚本不导出 App 账本、不写 App 数据库、不实现 App 导出前预检；rstar-account-init-v1 只提供模板、离线校验与教程，不实现 App 预检/提交/导出、不建账户/不写库、不支持多币种或与流水同事务合并；所有表格/photo/账户初始化校验命令必须带严格 --ledger-context，不保留无 context 通过路径；脚本零第三方依赖、零联网、零子进程、只读输入。

## 4 步转换 SOP

### 第 1 步：只读读取源账单与确认表头

先只读看源文件表头与前几行确定来源格式（见 [source-mappings.md](references/source-mappings.md) 与 [third-party-headers/README.md](references/third-party-headers/README.md)）。

- **先选路径**：旧 Rstar CSV / 旧 6 表 XLSX 走固定适配器；8 类第三方走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」；App 不做第三方直导。源文件只读；加密/专有/受口令保护格式请用户自行导出明文 CSV/XLSX。
- **不猜未确认字段**：列含义不明确、账户无法对应、大类缺失、转账对方不清或收支方向存疑时必须列为待用户确认项，禁止臆造账户/分类/金额。
- 提醒用户处理：交易关闭/取消/失败订单、系统余额调整行、当前账本无法归属主币的 3 位小数币种（`KWD`/`BHD`/`OMR`/`JOD`/`TND`/`LYD`/`IQD`）等。

### 第 2 步：对照目标账本账户 / 分类 / 成员映射

Rstar 导入器**严拒缺失项且零自动新建**：目标账本不存在或重名的 `账户`、`对方账户`、`大类`、`小类` 或 `借贷对方` 会整文件被拒（All-or-Nothing）。向用户确认脱敏目标账本映射上下文（严格 JSON `--ledger-context` 必填，格式见 [book-context-v1.md](references/book-context-v1.md)、模板 [book-context.v1.json](templates/book-context.v1.json)、示例 [sample-ledger-context.json](examples/sample-ledger-context.json)）：
1. `schema` 必须为 `"rstar-book-context.v1"`；顶层只允许 `schema`/`base_currency`/`currencies`/`accounts`/`members`/`groups`，未知键拒绝。
2. 主币 3 位 ISO 代码与可用小数位（仅 `0`/`2`）；`currencies` 非空，每项含 `code`/`name`/`decimals`/`enabled`/`deleted`/`decimals_unknown`，仅当输出行引用时才报 `currency_disabled`/`currency_unknown`/`currency_decimals_unsupported`。
3. 存活账户名列表非空、去重、无空白；`groups` 非空对象按 `支出`/`收入`/`应付款`/`应收款`/`转账`/`借贷` 列大类与小类，转账不填大类。
4. `members` 仅当借贷行 `借贷对方` 非空时必需（可为 `[]`）；无法确定账户/分类时请用户指定或先在 Rstar 创建。

推荐用向导生成（不手抄注释 JSON）：`python3 scripts/make_book_context.py --out work/book-context.v1.json`（Windows 用 `py -3` 与 `\`）。所有表格/photo/账户初始化校验带 `--ledger-context`，`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 带 `--context`；缺 context 退出码 2、`context_required`，不保留 `--book-base` 替代路径。

### 第 3 步：按用户确认的 mapping 生成精确 18 列 v1（或 29 列 v2）标准单表

模型只提 mapping 草案并把歧义列待确认；未确认草案只标 `draft`、不能交付。用户本地确认后由确定性脚本重放生成 18 列 v1；v2 仅做校验/无损互转/导入键，固定适配器与 `safe_convert.py` 只输出 v1。以 [templates/standard-ledger-template.csv](templates/standard-ledger-template.csv) 为起点对照表头：
`类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000`。

- **类型**：仅 `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款`；旧别名 `应付`/`应收` 改为 `应付款`/`应收款`。
- **日期**：`YYYY-MM-DD HH:MM:SS` 本地时间；`date_strategy.mode=auto` 规范化无歧义文本，XLSX 日期样式数值日期按 1900/1904 转文本；缺时间/日序歧义报 `needs_user_confirmation`，不猜。
- **大类/小类**：转账必须留空；非转账 `大类` 必填。**金额**：恒为账本主币 `amount_cents` 的非负定点十进制，禁浮点/负号/千分位/币种符号。**对方账户**：转账必填且 `!= 账户`，借贷可选，其余留空。**报销**：仅 `""`/`待报销`/`已报销`，转账/借贷留空。**收付状态**：仅 `应付款`/`应收款` 可填 `未付`/`已付`。**借贷对方**：仅 `借贷` 可填。
- **历史外币快照（第 14、17、18 列）**：普通行第 14 列留空或主币 ISO、第 17/18 列留空；快照行须同时填非主币 ISO、原币金额（按该币种小数位）与非负整数 `汇率x1000`（允许 `0`），满足 `ADR-0077 §12` 容差。**优惠**仅 `支出`/`收入` 可填，**手续费**仅 `支出`/`转账` 可填。
- **数字与小数位**：日期、金额、原币、优惠、手续费、`汇率x1000` 仅 ASCII 数字；2 位币种小数位 `<= 2`，0 位币种严禁小数点；输出 ASCII 定点文本，v1 不含 `h1:`。含逗号/双引号/换行的备注按 RFC 4180 引号包裹并双写 `"`。
- **严格 context**：输出行引用币种须 `deleted=0`、`enabled=1`、`decimals ∈ {0, 2}`、`decimals_unknown=0`；账户/分类/成员须在 context 中。

### 第 4 步：反复运行本地校验器直到 0 错（按需无损互转）

Windows 下若 `python3` 不可用，改用 `python` 或 `py -3` 并把 `/` 换成 `\`；每条均为可复制单行命令：

```sh
# 1) 严格对照目标账本账户/分类/成员/币种校验（必须带完整严格 --ledger-context）
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.csv --ledger-context path/to/book-context.json --json
# 2) 标准 CSV 与标准 XLSX（工作表名「账单」）无损互转（仅处理已符合 18 列标准表的 CSV/XLSX）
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

退出码：`0` 通过、`1` 内容校验失败、`2` 参数/context/IO 错。`validate_ledger_table.py --json` 成功精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}`（`format` 随输入 `csv`/`xlsx`，`rows` 随数据；v2 按稳定码、行号、列名脱敏返回），缺 `--ledger-context` 退出 2 输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`。按脱敏 `code`/`row`/`column` 修正并重跑至 `ok:true`。

## 图文包 5 步流程（photo-package-v1/v2）

小白向说明见 [references/photo-workflow.md](references/photo-workflow.md)。核心命令（Windows 用 `py -3` 与 `\`，不要复制 POSIX 续行）：

```sh
# 1) 导入制作：标准账单（v1/v2）+ 3 列映射 + 图片目录 -> 按账本版本产出 photo-package-v1/v2
python3 scripts/build_photo_package.py --ledger path/to/standard-ledger.csv --mapping path/to/photo-mapping.csv --photos-dir path/to/photos --ledger-context path/to/book-context.json --out path/to/photo-package.zip [--strip-metadata]
# 2) 导出制作：标准账单（v1/v2 CSV/XLSX）+ 图片目录 + 3 列映射 -> 带 export-manifest.json 的导出包
python3 scripts/export_photo_package.py --ledger path/to/standard-ledger.csv --photos-dir path/to/photos --mapping path/to/photo-mapping.csv --ledger-context path/to/book-context.json --out path/to/export-package.zip [--exported-at-ms <i64>]
# 3) 离线校验（v1/v2 导入包与导出包共用，必须带严格 context）
python3 scripts/validate_photo_package.py path/to/photo-package.zip --ledger-context path/to/book-context.json
```

成功输出（退出码 0）：build `{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`；export `{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}`；validate `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`。缺 `--ledger-context` 均退出 2 输出 `context_required`，不留 ZIP/半成品。

关键规则（完整见 [references/photo-package-v1.md](references/photo-package-v1.md)、[references/photo-package-v2.md](references/photo-package-v2.md)）：
- **版本与行号**：按内嵌账本识别 v1（18 列）或 v2（标记 + 29 列）；manifest `format` 必须与账本版本一致（否则 `invalid_export_manifest`），未知版本报 `standard_ledger_version_unsupported`；v2 导出写 BOM + 标记 + CRLF 的 29 列 `ledger.csv`；v2 `data_row` 含退款行占号，仅 `普通` 行可挂图，指向 `退款子单`/`退款差额` 整包拒绝 `PHOTO_PKG_ERR:photo_row_not_allowed` 且零写入，导出忽略退款行 `img_json`。
- **3 列映射模板**：`数据行号,图片路径,顺序`（`数据行号` 跳过空行从 1 起，`顺序` 同行从 1 连续；路径相对 `--photos-dir`，禁绝对路径、反斜杠、`..`、控制字符，层级 ≤6、长度 ≤200 字符）。
- **格式与限额**：仅 JPEG/JPG、PNG、WebP（扩展名 + 魔数双校验；GIF/HEIC 拒绝）；单张 ≤8 MiB、总数 ≤2,000、解压总图 ≤128 MiB、ZIP ≤64 MiB、条目 ≤2,500；压缩比 100:1 只约束 `photos/**`。零图包 `photos.csv` 仅表头、`photos/` 可缺省/为空；账单须 ≥1 数据行，0 行报「没有可转换的账目」、退出非 0、不产 ZIP/半成品。
- **`photos.csv` 4 列**：`数据行号,图片顺序,图片路径,SHA256`。导入每行顺序连续；**导出按实际随包图片每行从 1 重编 `1..M`**，原位置记在 manifest 可空 `source_order`。
- **导出三类跳过均继续**：缺图 → `missing_photos`（`missing_file`）；格式不支持/单张 >8 MiB/读取失败 → `unsupported_photos`（`unsupported_format`/`photo_too_large`/`read_error`）；`img_json` 损坏/非法 → `invalid_refs`（整行损坏固定 1 条：`key=""`、`source_order=null`、`source_index=null`、`reason="invalid_img_json"`，不回显原值/路径/控制字符）；全部跳过仍产出合法零图包。三类合计 ≤5,000 条、`export-manifest.json` 严格 JSON ≤1 MiB，超限导出报 `export_limit_exceeded` 无 ZIP/半成品（不截断/不放宽）；校验器对 manifest 强制字段/类型/上限，不满足报 `PHOTO_PKG_ERR:invalid_export_manifest`；导入制作同一输出路径重名直接拒绝，不自动重命名。
- **去元数据（可选）**：`--strip-metadata` 不改原图，仅在输出副本移除 JPEG APP1 EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP 后重算 SHA-256；无法安全解析则拒绝。去元数据不等于内容脱敏（截图画面仍可能含姓名/单号）。
- **隐私与补图**：导入 App 后原图存本机，云盘照片同步按设置上传；导出包不自动上传，存到网盘/同步文件夹由服务设置决定。补图先导入标准 CSV/XLSX，再导入内含**字节完全相同**账单的图文包可补图到既有批次而不新增明细；目标行须无已有图片且无损坏记录，冲突文案为「其中 N 行已有图片，M 行图片记录异常（无法读取图片记录），本包不能用于补图，可取消或作为新账单导入」（N=`conflict_rows`、M=`invalid_img_rows`，可重叠；`NULL`/空串/`{"s":[]}` 不算冲突）；补图可审计、可撤销。映射默认由用户手工或本地模型读图填写；云端 AI 读图须明确同意，禁止默认上传真实截图；App 不做 OCR 自动建账。

## 账户初始化包（rstar-account-init-v1，仅账户清单离线校验）

账户初始化包是**独立单表 CSV**，只处理账户实体（名称、类型、图标、币种、期初、信用卡额度/账单日/还款日、计入净资产），**不导流水、分类、成员、币种定义或预算，不是流水表，也不是第三方映射**。规范见 [references/rstar-account-init-v1.md](references/rstar-account-init-v1.md)，合成模板见 [templates/rstar-account-init-v1.csv](templates/rstar-account-init-v1.csv)，向量见 [test-vectors/account-init-cases.json](test-vectors/account-init-cases.json)。

- **命令**（必须带严格 `--ledger-context`；Windows 用 `py -3` 与 `\`）：

  ```sh
  python3 scripts/validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json
  # 成功精确输出（模板 8 行）：{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}
  ```

  JSON 顶层固定 `ok`/`format_version`/`total`/`valid_rows`/`invalid_rows`/`issues`；`issues` 最多 200 条，每条仅 `line`/`code`/`reason`（脱敏静态短句，不回显名称、金额、图标/币种原文或路径）。有效退出 0；格式/坏行拒绝退出 1（仍输出 `ok:false` 与计数/码）；严格 context 错（缺 `--ledger-context` 的 `context_required`、旧 `--book-base`/`--book-decimals` 同传的 `context_option_conflict` 等）或读取失败（`CSV_ERR:io`，如缺文件/目录/不可读）退出 2，带 `--json` 仍输出同形状 JSON；纯参数错（缺输入/未知选项/缺值/重复/非法 `--book-decimals`）退出 2 且仅 stderr 报错+usage、不输出 JSON。文件级 `line=0`（`invalid_csv` 带出错行号），数据行 `line` 为源文件 1-based 行号。
- **文件格式**：UTF-8（可带 BOM）；LF/CRLF；RFC 4180 引号/逗号/字段内换行；≤64 MiB、非空数据行 ≤2,000，空行跳过且不计入 `total`。第一条非空记录必须精确为单格 `#rstar-account-init-v1`（其它 `#rstar-account-init-` 前缀报 `CSV_ERR:account_init_version_unsupported`，其余报 `CSV_ERR:invalid_header`），第二条非空记录必须精确为 9 列：`名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`（不得增删/改名/重排）。文件级稳定码：`CSV_ERR:invalid_utf8`、`CSV_ERR:invalid_header`、`CSV_ERR:account_init_version_unsupported`、`CSV_ERR:too_many_rows`、`CSV_ERR:invalid_csv`、`CSV_ERR:io`。
- **9 列规则与稳定码**（逐条对齐 Storage `account_init.rs`）：`名称` trim 后非空且不含 NUL，否则 `account_name_invalid`；同文件 trim 后重名后者报 `account_dup_in_file`。`类型` 仅精确中文 token `现金`/`储蓄卡`/`信用卡`/`净资产`/`投资`/`储值卡`/`虚拟`/`借款负债`，否则 `account_type_invalid`。`图标` trim 后按 Unicode 字符数 ≤64，空=无，超长 `account_icon_too_long`。`币种` 空、主币 ISO（ASCII 大小写不敏感）或主币名称；其它非空值 `FX_ERR:currency_invalid`（保留前缀）；仅支持当前账本主币，不建/不更新多币种账户、不自动创建币种。`期初余额` 空=0、允许前导 `-`、按主币小数位（0 或 2）严格定点（禁浮点/千分位/币种符号/科学计数/多余小数位/正号），`|cents| <= 1e13`，否则 `account_opening_invalid`。`信用卡额度` 空或 0=无、非负严格定点且 ≤1e13，否则 `account_limit_invalid`；`账单日`/`还款日` 空或 0=无，否则整数 1..31，否则 `account_billing_date_invalid`/`account_repay_date_invalid`；仅 `信用卡` 允许非零额度/日期，其它类型非零报 `account_field_not_allowed`（填 0 或空允许；先报额度/日期非法再报字段不允许）。`计入净资产` 留空或 `是`=计入、`否`=不计入，其它 `include_in_net_invalid`。数据行列数不等于 9 报 `column_count`。
- **只读与顺序边界**：本 Skill 只提供模板、离线校验与教程，**不改账本/不写 App 数据库、不建账户、不实现 App 预检/提交/导出、不做多币种、不提供与流水同事务合并或联动撤销**。仅顺序流程：先导账户初始化包再导流水（流水按名匹配已有账户）；或先经 Q2 流水确认自动建账户（期初固定 0）后再导同名初始化包（按「已有账户」默认保持不动、不叠加期初）。同名已有账户默认保持不动、显式更新名单/单事务提交/导出由 App 处理；App 导出遇到同账本存活同名阻断为 `account_export_duplicate_name`。文件内重名与全部 9 列/文件级规则可离线先查，但账本已有账户匹配与 App 导出前预检不在 Skill 内。
- **隐私**：错误、issues 与输出只给行号、稳定码、脱敏短句，不回显账户名、金额、图标原文、卡号/到期日/共享额度组等原始值或路径；模板为 100% 合成示例。不要编造未支持的卡号/到期日/共享额度组等额外列。

## 不随标准表格往返的字段（须如实告知用户）

标准 v1 18 列只导入可重建的业务流水；v2 29 列额外承载退款子单/差额、组合组、借贷方向/对方金额/到期还款日/手续费含金额、`是否报销` 与 `h1:` 导入键（默认导出仍为 v1，只有账本含 v1 无法无损表达的内容时整文件导出 v2；图文包按内嵌账本版本输出 v1 或 v2）。两版均不随表格往返：

- 照片附件（请用本 Skill 的 `photo-package-v1`/`photo-package-v2` 图文包 / `.rstar` 备份 / 照片导出 / 云同步；v2 退款行不允许挂图）
- 系统余额对账调整行（`detail_type = 4`）
- 拆分/合并血缘、明细关联组、核对标记、周期绑定、成员分摊（v12 已退场）与其它 `.rstar` 整库备份内容

账户初始化包只建立/导出账户实体，不是流水表；不导出余额、账户 id、卡号、到期日、共享额度组、备注等未列字段。

## 自测

```sh
python3 skills/rstar-ledger-converter/scripts/self_test.py --root .
```

自测覆盖：v1/v2/图文包规范校验和与向量、v2 29 列与 `h1:` 生成/校验/重复报告及残留 `bx_state` 归一、图文包导入/导出制作与统一校验器、106 条图文包向量、119 条账户初始化向量（文件级/行级稳定码、8 类型、0/2 位小数主币、期初/额度 ±1e13、日期边界、主币 ISO/名称、引号换行/BOM/CRLF、2000/2001 行、200 条 issues 截断、IO/context/参数错误与脱敏不回显）。
