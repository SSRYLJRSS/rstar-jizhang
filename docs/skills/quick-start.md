# R星记账 Skill 快速上手

R星记账提供两个可选装的 AI 助手 Skill（技能包）：

- **规则作者 Skill**（`rstar-rule-author`）：让 AI 助手按当前冻结的规则包 v2 规范帮你编写、校验、模拟并交付 R星记账的自动记账规则（只支持 schema 2，不区分旧版）。
- **账单转换 Skill**（`rstar-ledger-converter`）：把第三方账单或旧版 R星导出整理成 R星记账可导入的 18 列 `standard-ledger-v1` CSV/XLSX，并在本机校验；1.1.0 起可制作、导出和校验带图片的账单包（`photo-package-v1`），1.2.0 起支持 29 列 `standard-ledger-v2` 离线校验、无损互转与 `h1:` 导入键生成/校验/重复报告，1.3.0 起图文包脚本同时支持 `photo-package-v1` 与 `photo-package-v2`（按内嵌账本版本识别，v2 仅普通行可挂图），1.4.0 起提供 `rstar-account-init-v1` 账户初始化包模板与离线校验（仅账户清单，不是流水表/第三方账单，不导流水、不写 App 账本、不支持多币种）。

> 隐私底线：只用合成示例试用。不要把真实账单、真实截图、收款码、商户、订单号、账户、个人路径或令牌发给云端 AI 模型。
> Privacy: try the bundled synthetic examples first; never paste real bills, screenshots, payment QR codes, merchant/order/account details or tokens into a cloud model.

下面 5 步照着做即可。下载的 Skill 压缩包内附同一份快速上手（`QUICKSTART.md`），其中链接已改成包内路径或仓库地址。账单转换的完整从零文字教程分别见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md) / [排障](../../skills/rstar-ledger-converter/references/troubleshooting.md)；规则作者的编写指南与速查见 [规则作者指南](../../skills/rstar-rule-author/references/v2-authoring-guide.md)、[字段速查](../../skills/rstar-rule-author/references/v2-fields-quick-reference.md) 与 [排障](../../skills/rstar-rule-author/references/troubleshooting.md)。

## 第 1 步：确认你用的是哪类 AI 助手

| 类别 | 典型形态 | 能不能运行 Skill 里的脚本 | 能做什么 |
|---|---|---|---|
| **A. 能执行本地脚本的 Agent** | 桌面 / IDE / 命令行助手，有本地文件和 shell/Python 执行能力，支持技能目录读取 | 能 | 加载 Skill 目录，运行包内 `scripts/` 里的校验、转换、模拟、自测脚本；文件与产物留在本机 |
| **B. 纯聊天云端助手** | 网页或手机 App 里的聊天窗口，不能执行本地脚本，也不能读取你电脑上的目录 | 不能 | 只能把 `SKILL.md` 和规范文本作为提示词或附件粘贴，让它按规范手工产出文本/JSON；不能声称已运行本地校验或转换 |

- 具体哪些助手、哪个版本支持 Skills / 技能目录，请以该助手官方文档为准；本页不列举未经核实的支持名单。
- 纯聊天云端助手的对话和附件会发到云端（见第 5 步），所以只适合贴合成示例或已脱敏文本。
- 参考：[Agent Skills 规范](https://agentskills.io/specification)（Skill 目录与 `SKILL.md` 元数据约定）。

## 第 2 步：添加 / 加载 Skill

### A. 能执行本地脚本的 Agent

1. 从 SkillHub 页面（国内入口）或 GitHub Release 页面下载对应 ZIP：
   - 规则作者：`rstar-rule-author-skill-<版本>.zip`
   - 账单转换：`rstar-ledger-converter-skill-<版本>.zip`
2. 解压后得到 `rstar-rule-author/` 或 `rstar-ledger-converter/` 一个目录；里面应当有 `SKILL.md`、`QUICKSTART.md`、`README.md`、`LICENSE`、`references/`、`scripts/`、`SHA256SUMS` 等文件。
3. 把这个**整个目录**放到你所用的 AI 助手官方文档指定的 skills / 技能目录（Windows、macOS、Linux 路径不同，以助手自己的说明为准；也有的助手在页面里提供“安装 Skill / 导入目录”入口）。
4. 新开一个会话，确认助手能列出或读取 `SKILL.md`；只需要 `SKILL.md` 所在的目录，不需要你运行任何服务器，也不需要把目录上传到网络。

校验下载是否完整（可选，在解压后的目录里用 Git Bash 或 macOS/Linux 终端执行；Windows 也可以用 `certutil -hashfile <文件> SHA256` 逐个核对）：

```sh
sha256sum -c SHA256SUMS
```

### B. 纯聊天云端助手

- 纯聊天助手不能加载 Skill 目录，也不能运行脚本。
- 打开你下载的 Skill 里的 `SKILL.md`，把全文粘贴进对话（或作为附件上传）；需要规范细节时再粘贴 `references/` 里的对应文件（如规则包规范、标准账单规范）。
- 在提示词里明确告诉它“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”。
- 产出（JSON / CSV / XLSX 文本）由你复制回本机，再用包内脚本校验；**不要把真实账单、截图、账户、商户或令牌粘贴给云端助手**。

## 第 3 步：复制第一条提示词

下面两段提示词写给**能执行本地脚本的 Agent**，把 `<...>` 换成你的文件或需求后直接复制。

### 规则作者 Skill

```text
请先阅读并使用 R星规则作者 Skill（SKILL.md），只用合成数据为我制作一个 App 的规则包。只问我 App 包名、页面/场景和方式（a11y/notice/ocr）这三件事，不要问我要旧版还是新版；复制最接近的模板写成 work/pack.v2.json，缺样本时按选定方式用 make_fixture.py 分别生成正例（--expect matched）和反例（--expect no_match）并标注“待真机验证”，然后运行 validate_rule_pack.py --all-errors --lint --human 和 simulate_rule_pack.py --batch --check-expect --summary，最后用中文给出文件位置、覆盖表和 App 导入路径。不要把任何真实账单、截图、商户或账户信息写入文件或发送给云端。
```

### 账单转换 Skill

```text
请先阅读并使用 R星账单转换 Skill（SKILL.md），优先按统一账单包 ledger-package-v1 流程把下面的账单文件转成导入 ZIP：先只读识别来源、生成映射草案，说明缺失字段与歧义，再让我在本地终端输入 CONFIRM，随后制作确定性 ZIP、独立回执并重算行数、四类分金额和四层 SHA；若是已按 standard-ledger-v2 29 列导出的文件，也只在本机做离线校验（不写 App 数据库、不导出 App 账本）；旧版兼容需求才按 photo-package-v1/v2 或标准账单命令处理，缺图按规范列明；如需要准备账户初始化清单，按 rstar-account-init-v1 模板与规范只在本机生成/校验（仅账户实体、仅主币、不与流水同事务合并）。不要猜测或编造账户、分类、期初、信用额度或时间；只在本机运行脚本，不要上传到云端。我的文件是：<文件名>。
```

- **普通用户与旧版兼容两条路径**：普通用户优先走统一新命令 `inspect_source.py` → `safe_convert.py confirm-package` → `build_ledger_package.py` → `validate_ledger_package.py` → `safe_convert.py verify-package`；它使用 `rstar-ledger-package-mapping.v1`、`rstar-ledger-package-accounts.v1`、`ledger-package.mapping.{draft,confirmed}.json`、`ledger-package.accounts.{draft,confirmed}.json` 与 `rstar-ledger-package-receipt.v1`。旧 Rstar CSV（v4/v1/v2/v3）/ 旧 6 表 XLSX 仍走固定适配器 `convert_rstar_legacy_csv.py` / `convert_rstar_legacy_xlsx.py`（`preview` → `confirm` 逐项确认并输入 `CONFIRM` → `run` → `verify`，不接受 `--yes`）；微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记 共 8 类第三方来源的旧版兼容流程仍按 [源格式映射](../../skills/rstar-ledger-converter/references/source-mappings.md) 与 [第三方逐表头说明](../../skills/rstar-ledger-converter/references/third-party-headers/README.md) 使用 `mapping.draft.json`/`mapping.confirmed.json`、`safe_convert.py preview/confirm/run/verify`。新旧 schema 与文件名互斥，不能混用；二进制 `.xls` 不支持（请先另存为 `.xlsx`），不要编造 adapter 命令/参数，App 不做第三方直导。完整步骤见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md) 与 [小白教程](../../skills/rstar-ledger-converter/references/beginner-guide.md)。

> 图文包（带图片的账单包）的导入/导出从账单转换 Skill 1.1.0 起提供；1.2.0 增加 `standard-ledger-v2` 离线校验与 `h1:` 导入键助手；1.3.0 支持 `photo-package-v2` 图文包（同时兼容 v1）；1.4.0 增加 `rstar-account-init-v1` 账户初始化包模板与离线校验（仅账户清单，不写账本）；2.0.0 增加统一账单包 `ledger-package-v1` 制作、校验与回执重算，并保留旧命令兼容。若你手里的包没有对应脚本，请只做该版本支持的标准账单转换；当前 App 不直接支持第三方/旧账单直导，App 端统一包、账户初始化页面与旧图文包可用性以其发布版本为准。

### 纯聊天云端助手

把上面提示词的第一句改成“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”，并且**只使用合成示例或已脱敏内容**。不得要求云端助手假装已经运行过本地校验或转换。

## 第 4 步：准备文件，先用合成示例试一遍

### 需要准备什么

- **账单转换 Skill**：要转换的源账单文件（CSV / XLSX，或含图的外部 ZIP）、目标账本的严格 JSON 上下文（`rstar-book-context.v1`，格式见包内 `references/book-context-v1.md`，模板 `templates/book-context.v1.json`，可用 `scripts/make_book_context.py` 本地向导生成）。统一包新命令使用 `--context`，旧表格/photo/账户初始化校验命令使用 `--ledger-context`，缺 context 都直接失败。统一新流程先只读运行 `inspect_source.py`，审阅 `ledger-package.mapping.draft.json` 与可选 `ledger-package.accounts.draft.json`，在本地 TTY 运行 `safe_convert.py confirm-package` 输入 `CONFIRM`，再 `build_ledger_package.py`、`validate_ledger_package.py`、`safe_convert.py verify-package`；详见 [统一包规范](../import/ledger-package-v1.md)。旧图文包兼容流程仍需要图片目录和固定 3 列映射模板（`templates/photo-mapping-template.csv`：`数据行号,图片路径,顺序`），详见 [账单转换 Skill 图文包流程](../../skills/rstar-ledger-converter/references/photo-workflow.md)、[photo-package-v1 规范](../import/photo-package-v1.md) 与 [photo-package-v2 规范](../import/photo-package-v2.md)（v2 中 `数据行号` 含退款行占号，仅 `普通` 行可挂图，指向退款行报 `photo_row_not_allowed`）。v2 文件按 [standard-ledger-v2 规范](../import/standard-ledger-v2.md) 校验，`h1:` 导入键由 `scripts/import_key.py` 生成/校验/报告。账户初始化清单使用模板 `templates/rstar-account-init-v1.csv` 与 `scripts/validate_account_init.py`，规范见 [rstar-account-init-v1](../import/rstar-account-init-v1.md)。
- **规则作者 Skill**：App 包名、页面/场景和方式；优先用脱敏或合成文本，缺样本时用 `make_fixture.py` 分别生成最小正例（`--expect matched`）与反例（`--expect no_match`），不必先采真机证据。

### 用包内合成示例试用（不用自己的数据）

解压后进入 Skill 目录（例如 `rstar-ledger-converter/` 或 `rstar-rule-author/`）执行；Windows 上把 `python3 scripts/...` 换成 `py -3 scripts\...` 并改用 `\` 路径（账单转换完整命令见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md)；规则作者见 [编写指南](../../skills/rstar-rule-author/references/v2-authoring-guide.md)）。转换 Skill 解压后首次使用先运行 `python3 scripts/materialize_examples.py --out examples` 物化 9 个合成二进制示例（4 个 XLSX、2 个 ZIP、3 张图片，按内嵌 base64 还原并校验 SHA-256；发布包与独立仓库只含文本）。以下每条命令均为单行，不要复制 POSIX 续行：

```sh
# 账单转换：解压后首次使用先物化合成二进制示例（幂等，可重复运行；生成物不入库）
python3 scripts/materialize_examples.py --out examples

# 账单转换：校验自带合成示例（预期退出码 0，精确输出严格 JSON）
# {"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}
python3 scripts/validate_ledger_table.py examples/sample-ledger.csv --ledger-context examples/sample-ledger-context.json --json

# 账单转换：校验自带 v2 合成示例（精确输出 rows 为 7；XLSX 时 format 为 xlsx）
# {"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}
python3 scripts/validate_ledger_table.py examples/sample-ledger-v2.csv --ledger-context examples/sample-ledger-context.json --json

# 账单转换：h1: 导入键生成/校验与只读重复报告（不回显原始订单号或键值）
python3 scripts/import_key.py make --source-kind wechat --order-id '<原始订单号>' --json
python3 scripts/import_key.py report --ledger examples/sample-ledger-v2.csv

# 账单转换：校验自带图文包合成示例，并用示例图片重新生成导入包（预期退出码 0）
# validate 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}
# build 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/build_photo_package.py --ledger examples/sample-ledger.csv --mapping examples/photo-mapping-sample.csv --photos-dir examples/photos-sample --out work/photo-import.zip --ledger-context examples/sample-ledger-context.json

# 账单转换：从同一合成账单和图片导出 photo-package-v1 导出包并校验
# export 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}
python3 scripts/export_photo_package.py --ledger examples/sample-ledger.csv --photos-dir examples/photos-sample --mapping examples/photo-mapping-sample.csv --out work/photo-export.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-export.zip --ledger-context examples/sample-ledger-context.json

# 账单转换：离线校验账户初始化模板（预期退出码 0，模板 8 行）
# 精确输出 {"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}
python3 scripts/validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json

# 规则作者：校验自带合成模板（预期退出码 0，精确输出 {"ok":true,"warnings":[]}）
python3 scripts/validate_rule_pack.py templates/v2-minimal-custom-app.json --lint

# 任一 Skill：跑完整自测（预期退出码 0）
# 转换 Skill 在解压后的 Skill 根先输出五行规范 SHA（v1 6776d8b6...ef1bc / photo v1 86531657...fa4d7 / photo v2 d79d0164...1387 / v2 1ed8930e...d900 / ledger package b6f826a9...42685），再输出 self_test (packed): PASS (scripts=18, samples=5, vectors=106, security=179, roundtrip_privacy=5, strict_context=12, wizard=4, safe_convert=70, legacy_adapters=79, photo_examples=5, photo_vectors=106, account_vectors=119, ledger_packages=30)；仓库根输出 self_test (repo): PASS (同计数)
# 规则作者 Skill 退出 0 并输出完全一致的 PASS（纯 v2 校验/模拟向量、示例、模板、合成 fixture 与工具层自测）
python3 scripts/self_test.py --root .
```

缺 `--ledger-context` 时上述表格/photo 校验命令退出码 2 并精确输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`，不输出 `ok:true`（`validate_account_init.py --json` 则输出上节所列独立 JSON 形状，`issues[0].code` 为 `context_required`）；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context`，缺 context 同样退出 2 且 detail 为 `missing required --context`。

在仓库根目录里执行时，把命令开头的 `scripts/` 换成 `skills/rstar-rule-author/scripts/` 或 `skills/rstar-ledger-converter/scripts/` 即可；仓库内的物化输出请指向仓库外或 `target/` 临时目录（例如 `python3 skills/rstar-ledger-converter/scripts/materialize_examples.py --out target/materialized-examples`），生成二进制不提交。本轮教程只给文字步骤与可复制命令，不含截图（截图延后到界面定稿后的单独任务）。

### 旧 Rstar CSV / 旧 6 表 XLSX 固定适配器（合成夹具实跑）

固定适配器脚本随包提供：旧 Rstar CSV（v4/v1/v2/v3）用 `scripts/convert_rstar_legacy_csv.py`（`adapter_id: legacy-rstar-csv`、`adapter_version: 1.0.0`），旧 6 表 XLSX 用 `scripts/convert_rstar_legacy_xlsx.py`（`adapter_id: legacy-rstar-6sheet-xlsx`、`adapter_version: 1.0.0`、`source_version: 6sheet`）；共享 `scripts/convert_legacy_common.py`，都必须带严格 `--context`，输出只有标准 18 列 CSV/XLSX（不含 v2 导入键或 `h1:` 内部列），源文件只读。合成夹具与期望输出在 Skill 根的 `examples/legacy-fixtures/`（CSV 有 `rstar-v1-normal.csv`、`rstar-v1-foreign.csv`、`rstar-v2-normal.csv`、`rstar-v2-legacy-columns.csv`、`rstar-v2-refund-clues.csv`、`rstar-v3-normal.csv`、`rstar-v3-rate-e8.csv`、`rstar-v4-normal.csv`，XLSX 有 `rstar-legacy-6sheet.xlsx`、`rstar-legacy-6sheet-refund.xlsx`，同名 `.expected.csv` 是逐字节期望输出），正负向量见 `test-vectors/legacy-adapter-cases.json`。二进制 `.xls` 不支持（报 `adapter_unsupported_xls`，退出 `2`，请先另存为 `.xlsx`）；固定适配器只覆盖上述旧 Rstar 来源，不要编造 adapter 命令或参数。App 不做第三方直导；8 类第三方仍按「逐表头说明 + `mapping.draft.json` → 用户逐项 `confirm` → `safe_convert.py run/verify` 重放」。只使用合成夹具，真实账单/个人路径/令牌不进对话、示例或提交。

以下每条均为可复制单行命令（在 Skill 根目录执行；旧 CSV v1/v2/v3/v4 共用同一组命令，默认按精确表头指纹自动识别版本，也可加 `--version v1|v2|v3|v4`；XLSX 可加 `--version 6sheet`）：

PowerShell：

```powershell
py -3 scripts\convert_rstar_legacy_csv.py preview --source examples\legacy-fixtures\rstar-v4-normal.csv --context examples\sample-ledger-context.json
py -3 scripts\convert_rstar_legacy_csv.py confirm --source examples\legacy-fixtures\rstar-v4-normal.csv --context examples\sample-ledger-context.json --out work\receipts\v4.confirmed.json
py -3 scripts\convert_rstar_legacy_csv.py run --source examples\legacy-fixtures\rstar-v4-normal.csv --confirmed work\receipts\v4.confirmed.json --context examples\sample-ledger-context.json --out work\output\v4.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_csv.py verify --source examples\legacy-fixtures\rstar-v4-normal.csv --confirmed work\receipts\v4.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\v4.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_xlsx.py preview --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --context examples\sample-ledger-context.json
py -3 scripts\convert_rstar_legacy_xlsx.py confirm --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --context examples\sample-ledger-context.json --out work\receipts\6sheet.confirmed.json
py -3 scripts\convert_rstar_legacy_xlsx.py run --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --confirmed work\receipts\6sheet.confirmed.json --context examples\sample-ledger-context.json --out work\output\6sheet.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_xlsx.py verify --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --confirmed work\receipts\6sheet.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\6sheet.csv --receipt-dir work\receipts
```

CMD：

```bat
py -3 scripts\convert_rstar_legacy_csv.py preview --source examples\legacy-fixtures\rstar-v4-normal.csv --context examples\sample-ledger-context.json
py -3 scripts\convert_rstar_legacy_csv.py confirm --source examples\legacy-fixtures\rstar-v4-normal.csv --context examples\sample-ledger-context.json --out work\receipts\v4.confirmed.json
py -3 scripts\convert_rstar_legacy_csv.py run --source examples\legacy-fixtures\rstar-v4-normal.csv --confirmed work\receipts\v4.confirmed.json --context examples\sample-ledger-context.json --out work\output\v4.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_csv.py verify --source examples\legacy-fixtures\rstar-v4-normal.csv --confirmed work\receipts\v4.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\v4.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_xlsx.py preview --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --context examples\sample-ledger-context.json
py -3 scripts\convert_rstar_legacy_xlsx.py confirm --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --context examples\sample-ledger-context.json --out work\receipts\6sheet.confirmed.json
py -3 scripts\convert_rstar_legacy_xlsx.py run --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --confirmed work\receipts\6sheet.confirmed.json --context examples\sample-ledger-context.json --out work\output\6sheet.csv --receipt-dir work\receipts
py -3 scripts\convert_rstar_legacy_xlsx.py verify --source examples\legacy-fixtures\rstar-legacy-6sheet.xlsx --confirmed work\receipts\6sheet.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\6sheet.csv --receipt-dir work\receipts
```

macOS / Linux：

```sh
python3 scripts/convert_rstar_legacy_csv.py preview --source examples/legacy-fixtures/rstar-v4-normal.csv --context examples/sample-ledger-context.json
python3 scripts/convert_rstar_legacy_csv.py confirm --source examples/legacy-fixtures/rstar-v4-normal.csv --context examples/sample-ledger-context.json --out work/receipts/v4.confirmed.json
python3 scripts/convert_rstar_legacy_csv.py run --source examples/legacy-fixtures/rstar-v4-normal.csv --confirmed work/receipts/v4.confirmed.json --context examples/sample-ledger-context.json --out work/output/v4.csv --receipt-dir work/receipts
python3 scripts/convert_rstar_legacy_csv.py verify --source examples/legacy-fixtures/rstar-v4-normal.csv --confirmed work/receipts/v4.confirmed.json --context examples/sample-ledger-context.json --artifact work/output/v4.csv --receipt-dir work/receipts
python3 scripts/convert_rstar_legacy_xlsx.py preview --source examples/legacy-fixtures/rstar-legacy-6sheet.xlsx --context examples/sample-ledger-context.json
python3 scripts/convert_rstar_legacy_xlsx.py confirm --source examples/legacy-fixtures/rstar-legacy-6sheet.xlsx --context examples/sample-ledger-context.json --out work/receipts/6sheet.confirmed.json
python3 scripts/convert_rstar_legacy_xlsx.py run --source examples/legacy-fixtures/rstar-legacy-6sheet.xlsx --confirmed work/receipts/6sheet.confirmed.json --context examples/sample-ledger-context.json --out work/output/6sheet.csv --receipt-dir work/receipts
python3 scripts/convert_rstar_legacy_xlsx.py verify --source examples/legacy-fixtures/rstar-legacy-6sheet.xlsx --confirmed work/receipts/6sheet.confirmed.json --context examples/sample-ledger-context.json --artifact work/output/6sheet.csv --receipt-dir work/receipts
```

两段交互确认与拒绝 `--yes`：`preview` 只读、退出 `0`、不写文件；`confirm` 先打印预览，第一段逐项解决 `confirmations`（输入候选编号或精确原文；v1 外币行依次输入 `base_amount`、`orig_amount`、`rate_x1000`；v3 确认 half-up 规则；退款线索/旧列按候选选择），第二段必须输入字面量 `CONFIRM` 才写出 `work/receipts/*.confirmed.json`（无确认项时也仍须输入 `CONFIRM`）。脚本不接受 `--yes` 或自动确认：传入 `--yes` 在 stderr 报 `error: unknown option --yes` 与 usage、stdout 为空并退出 `2`，不输出 JSON；选「取消并停在待确认」报 `needs_user_confirmation` 退出 `1`；最后不输入 `CONFIRM` 报 `confirmation_aborted` 退出 `1`，均不写确认文件。确认后才能 `run`（原子发布输出与 `work/receipts/<run-id>/` 回执快照）和 `verify`（从源+确认+context 重算并逐字节核对，不信任 receipt 字段）。退出码：`0` 通过；`1` 内容/确认/校验失败（如 `adapter_header_mismatch`、`needs_user_confirmation`、`confirmation_aborted`、`artifact_mismatch`）；`2` 运行期参数/context/IO/扩展名错误（如 `context_required`、`unsupported_extension`、`adapter_unsupported_xls`、`adapter_confirmation_unreadable`）。运行期失败统一为 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"...","detail":"..."}]}`，不产半成品；CLI 参数解析错误（如 `--yes`、未知子命令或缺少必需选项）不产 JSON：stderr 输出 `error: ...` 与 usage、stdout 为空、退出 `2`。

合成正例精确输出（Python 3.13 实跑；与 `*.expected.csv` 逐字节一致）。`rstar-v4-normal.csv` 的 `confirm` 输入 `CONFIRM`、`run`、`verify` 均退出 `0`：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"command":"confirm","adapter_id":"legacy-rstar-csv","adapter_version":"1.0.0","source_version":"v4","header_sha256":"4977f2e7f13f0177fed63b11bbfbdec621ece6d8f132d52dac6c68a41d39a387","mapping_status":"confirmed","confirmations_confirmed":0,"confirmed_sha256":"76014075a360579d66c10b5114fd9349faabad5600d6ee3a824291ecd493df93"}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"run","adapter_id":"legacy-rstar-csv","adapter_version":"1.0.0","source_version":"v4","header_sha256":"4977f2e7f13f0177fed63b11bbfbdec621ece6d8f132d52dac6c68a41d39a387","verdict":"ok","output_sha256":"c6e431d7c85c9a746eb718880bc27bddea99185c7c36a7344873b8252fc59b8c","input_data_rows":5,"output_data_rows":4,"excluded_count":1,"total_amount_cents":521919}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"verify","adapter_id":"legacy-rstar-csv","adapter_version":"1.0.0","source_version":"v4","header_sha256":"4977f2e7f13f0177fed63b11bbfbdec621ece6d8f132d52dac6c68a41d39a387","verdict":"ok","output_sha256":"c6e431d7c85c9a746eb718880bc27bddea99185c7c36a7344873b8252fc59b8c"}
```

`rstar-v4-normal.expected.csv` 精确内容（UTF-8 BOM + LF；18 列标准表，不含 `h1` 或 v2 导入键；`validate_ledger_table.py ... --ledger-context ... --json` 退出 `0` 且 `rows` 为 `4`）：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
支出,2026-08-15 10:30:00,餐饮,咖啡,12.34,示例银行卡,,,,,,,合成 v4 普通消费,CNY,,,,
转账,2026-08-16 09:15:00,,,100.00,示例银行卡,示例现金,,,,,,合成 v4 转账,CNY,,,,
收入,2026-08-17 12:00:00,薪资,工资,5000.00,示例银行卡,,,,,,,合成 v4 工资,CNY,,,,
支出,2026-08-19 14:20:00,餐饮,正餐,106.85,示例银行卡,,,,,,,合成 v4 外币快照,USD,,,15.00,7123
```

`rstar-legacy-6sheet.xlsx` 的 `confirm` 输入 `CONFIRM`、`run`、`verify` 均退出 `0`：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"command":"confirm","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","mapping_status":"confirmed","confirmations_confirmed":0,"confirmed_sha256":"4c039ffbdb1d7c70d8e911fd98126c626b26aeaa1fd50f0e04bcd6810ea92cda"}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"run","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","verdict":"ok","output_sha256":"2583f3c2915afb9a58e94145ebcd96d9ab95e0a608bec985b35c98bb3a4e2e5d","input_data_rows":9,"output_data_rows":9,"excluded_count":0,"total_amount_cents":595233}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"verify","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","verdict":"ok","output_sha256":"2583f3c2915afb9a58e94145ebcd96d9ab95e0a608bec985b35c98bb3a4e2e5d"}
```

6 表合并输出与 `rstar-legacy-6sheet.expected.csv` 逐字节一致（按 `支出→收入→转账→借贷→应付→应收` 合并，`validate_ledger_table.py ... --json` 退出 `0` 且 `rows` 为 `9`）；片段：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
支出,2026-08-15 10:30:00,餐饮,咖啡,12.34,示例银行卡,,,,,,,合成 6 表支出,,,,,
支出,2026-08-16 09:00:00,餐饮,正餐,9.99,示例现金,,待报销,是,,,,合成 6 表支出二,,,,,
```

带确认项的正例：`rstar-v2-legacy-columns.csv` 有 1 项 `legacy-dropped-columns`（输入 `1` 再 `CONFIRM`）；`rstar-v1-foreign.csv` 有 2 项外币确认（依次输入 `1`、`71.23`、`10.00`、`7123`、`2`、`CONFIRM`，`output_data_rows:2,excluded_count:1`）；`rstar-v3-rate-e8.csv` 有 2 项（依次输入 `1`、`1`、`CONFIRM`）；`rstar-legacy-6sheet-refund.xlsx` 有 2 项退款线索（输入 `1`、`2`、`CONFIRM`，`output_data_rows:2,excluded_count:1`）；各自输出与同名 `.expected.csv` 逐字节一致。负例：对 v4 源传 `--version v1` 输出 `adapter_header_mismatch` 并退出 `1`；存在的 `.xls` 文件报 `adapter_unsupported_xls` 退出 `2`；`verify` 遇到被改过的产物报 `artifact_mismatch` 退出 `1`。固定适配器输出仍须进入本页所述严格 context 校验与最终重算验收。

### 会做什么 / 不会做什么

| 会做 | 不会做 |
|---|---|
| 在本机读取你指定的文件，按规范转换、校验、模拟、打包并给出可复现的结果 | 不联网、不自动上传文件、不创建任何账户 |
| 对缺失或不确定的字段列出待确认项，不替你猜 | 不猜测账户、分类、金额或缺失字段，不替代你确认导入 |
| 生成规则包 JSON、标准账单 CSV/XLSX、图文包和导出清单 | 不收集或保存真实账单、截图、商户、订单号、账户、令牌 |
| 由包内 `self_test.py` 复核示例与规范校验和 | 不修改你的源账单文件，不直接操作 R星记账 App 的账本 |

### 统一账单包（ledger-package-v1）怎么用（转换 Skill 2.0.0）

- **普通用户优先用新命令**：在 Skill 根目录先运行 `python3 scripts/inspect_source.py --input work/账单.csv`，只读确认来源类型、编码、列名、行数和图片提示；模型据此审阅或生成 `work/receipts/ledger-package.mapping.draft.json`（可选 `ledger-package.accounts.draft.json`）。缺分类、时间、期初或信用额度时只写进 `missing_fields_declared`，不要编造。
- **必须本地确认**：普通用户在自己的终端运行 `python3 scripts/safe_convert.py confirm-package --source work/账单.csv --draft work/receipts/ledger-package.mapping.draft.json --context work/book-context.v1.json --out work/receipts/ledger-package.mapping.confirmed.json`，看到脱敏摘要后输入固定词 `CONFIRM`。非 TTY 或 `--yes` 会被拒绝（退出 `2`，`non_interactive_rejected`）；未确认映射不能制作（`mapping_unconfirmed`）。
- **制作与四重对账**：运行 `python3 scripts/build_ledger_package.py --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --out work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json`。成品写到 `work/output/`，回执写到 `work/receipts/`；同一输入重跑 ZIP 与回执字节一致。含图 ZIP 源和 `--photos-dir` 不能同时给（`conflicting_photo_sources`）。
- **校验后再导入 R星**：先运行 `python3 scripts/validate_ledger_package.py --input work/output/ledger-package.zip` 和 `python3 scripts/safe_convert.py verify-package --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --package work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json`；成功时回执六项 `checks` 全为 `true`，行数、四类 `i64` 分总额和源/映射/包/成员四层 SHA 任一不符都拒绝。随后在 R星导入页选择该 ZIP，审阅目标账本与统计摘要后由用户提交；Skill 本身不写 App 数据库。
- **旧版兼容命令不混用**：如果已有流程依赖 `safe_convert.py preview/confirm/run/verify/missing-items`、`rstar-mapping.v1`、`mapping.draft.json`/`mapping.confirmed.json`，继续按旧步骤执行；不要把这些文件传给统一新命令，也不要把 `ledger-package.mapping.*.json` 传给旧命令。旧 70 项自测与旧图文包命令保留，普通用户的新转换优先用上面的统一流程。

### 带图片账单包（photo-package-v1/v2）怎么用（转换 Skill 2.0.0，旧版兼容命令）

- **在 App 里导入**：打开导入/导出页的「导入带图片的账单包（ZIP）」。App 会先只读检查包内图片张数、解压后大小和可用空间，再让你确认。可以把它当作一份新账单导入；如果之前导入过字节完全相同的标准账单，也可以选择给已有账单补图。补图成功后可在成功卡片或批次记录里撤销，撤销只移除这次补上的图片，未被其他记录引用的新图片文件会从 App 删除，撤销记录会保留供审计。
- **在 App 里导出**：打开「导出带图片的账单包（ZIP）」。它会导出当前账本的全部业务流水（包括不计收支、转账和借贷），不导出已删除与系统对账行；v2 账本中退款子单/退款差额随父单进入账本但不挂图片。账本一条业务流水都没有时，App 会提示「无业务流水可导出」，不调用写入也不生成空包；有业务流水但没有图片时，可以导出合法的零图包。
- **三类跳过都要列明**：缺图记为 `missing_photos`（`missing_file`）；存在但打包不了记为 `unsupported_photos`（格式不支持、单张超过 8 MiB、读取失败）；图片记录损坏或引用非法记为 `invalid_refs`。单张超过 8 MiB 只跳过这一张，不是整包失败，也不会伪造一张图。原始 `img_json` 里的非法路径、绝对路径或损坏内容不会原样回显到主界面、清单或报告；合法相对键只作为 `key` 写入清单/报告，主界面只显示文件名；损坏/非法引用的 `key` 固定为空。
- **原来排第几张与包里排第几张**：`photos.csv` 的「图片顺序」按实际放进包的图片，每行从 1 连续重排为 `1..M`，不沿用缺图留下的断号。原位置只写在 `export-manifest.json` 的可空 `source_order`（原图片记录里的顺序，从 1 起）；如果是非法/损坏元素且还能确定数组下标，再记可空 `source_index`（从 0 起）。整行 `img_json` 语法损坏时，固定只记 1 条 `invalid_refs`：`source_order` 和 `source_index` 都为空、`key` 为空串、`reason` 为 `invalid_img_json`。
- **损坏位置的显示**：普通明细显示「导出的第 N 条流水 · 第 K 张 · 文件名 · 原因」，其中 K 优先取 `source_order`，其次取 `source_index + 1`。整行图片记录损坏、位置确实不知道时，整句固定为「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」，不会写成「第 位置未知… 张」。
- **5,000 条是所有跳过清单的共同上限**：缺图、不可打包、图片记录损坏三类合计不能超过 5,000 条，`export-manifest.json` 最终严格 JSON 不能超过 1 MiB；导入和导出使用同一上限，恰好 5,000 条允许，5,001 条不允许。导出超限会报 `export_limit_exceeded` 且不留下文件或半成品；导入或离线校验遇到超限或非法清单会报 `PHOTO_PKG_ERR:invalid_export_manifest`。空账本 0 行不产包：App 提示「无业务流水可导出」，Skill 报「没有可转换的账目」。
- **Skill 2.0.0 的旧版兼容用法**：转换 Skill 2.0.0 保留 `build_photo_package.py`（做导入包）、`export_photo_package.py`（做可再导入的导出包）和 `validate_photo_package.py`（导入/导出统一校验），三个命令都必须带严格 `--ledger-context`；规则作者 Skill 仍按其独立版本发布。按内嵌账本自动识别 v1（18 列）或 v2（版本标记 + 29 列）：v2 包 manifest `format` 为 `photo-package-v2`，`数据行号` 含退款行占号且只有 `普通` 行可挂图（指向退款行报 `PHOTO_PKG_ERR:photo_row_not_allowed`），manifest `format` 与账本版本不一致报 `invalid_export_manifest`，未知版本报 `standard_ledger_version_unsupported`；v1 包行为与字节不变。用 Skill 导出时，同样把缺图、不可打包、损坏引用写进清单，不截断、不放宽；校验器输出 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}` 才算通过；缺 context 退出码 2 并输出 `context_required`。脚本只在本机读写，不联网、不上传。
- **保存位置与隐私**：导入后原图会保存在本机；如果已开启云盘照片同步，会按现有设置上传，导入前可在设置里检查或关闭。导出包不会自动上传；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。图片文件里的 EXIF/GPS 不会由 App 自动移除，分享前请自行检查；PNG/JPEG/WebP 以外的格式（如 GIF、HEIC）不会入包。

### 账户初始化包（rstar-account-init-v1）怎么用

- **是什么**：独立单表 CSV，只处理账户实体（名称、类型、图标、币种、期初余额、信用卡额度、账单日、还款日、计入净资产），用于新账本/换机时按用户确认建立账户及期初。**不是流水表、不是第三方表头映射**，不导流水、分类、成员、币种定义或预算；v1 仅支持当前账本主币，不新建/更新多币种账户、不自动创建币种。规范见 [rstar-account-init-v1](../import/rstar-account-init-v1.md)，Skill 内副本 `references/rstar-account-init-v1.md`。
- **模板与校验**：从包内 `templates/rstar-account-init-v1.csv` 复制后编辑（严格首行 `#rstar-account-init-v1` + 精确 9 列表头 `名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`；不要增删/改名/重排，不要编造卡号、到期日、共享额度组等未支持列）。模板 8 行覆盖 8 种类型中文 token（`现金`/`储蓄卡`/`信用卡`/`净资产`/`投资`/`储值卡`/`虚拟`/`借款负债`）、信用卡额度/日期、正/负/零期初、计入净资产与币种写法。离线校验命令（必须带严格 `--ledger-context`）：

  ```sh
  python3 scripts/validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json
  # 精确输出（模板 8 行）：{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}
  ```

  JSON 顶层固定 `ok`/`format_version`/`total`/`valid_rows`/`invalid_rows`/`issues`；`issues` 最多 200 条且每条只有 `line`/`code`/`reason`（脱敏短句，不回显账户名、金额、图标原文、路径或卡号）。有效退出 `0`；格式/坏行拒绝退出 `1`（仍输出 `ok:false` 与计数/码）；严格 context 错误或输入读取失败（`CSV_ERR:io`，如缺文件/目录/不可读）退出 `2`，带 `--json` 时仍输出同形状 6 键 JSON（缺 `--ledger-context` 且带 `--json` 时精确输出 `{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}`）；纯参数/用法错误（未知选项、选项缺值、重复选项、非法 `--book-decimals`，以及在已给严格 context 时缺输入位置参数）退出 `2` 且仅 stderr 报错+usage、不输出 JSON（即使带 `--json`）。错误码表见包内 `references/troubleshooting.md`。
- **边界与顺序**：`validate_account_init.py` 只做本地文件校验，不写 App 数据库/账本、不建账户、不实现 App 预检/提交/导出、不做多币种。App 端账户初始化入口以发布版本为准；在支持的版本中由 App 展示目标账本并审阅确认，已有同名存活账户默认保持不动且**不叠加期初**，显式更新名单由 App 提交；App 导出遇同账本存活同名阻断 `account_export_duplicate_name`。仅顺序流程：先导账户初始化包再导流水；或先经 Q2 流水自动建账户（期初 0）后再导同名初始化包（默认保持不动）。不承诺与流水同事务合并，不提供合并 API 或一键撤销批次；只改当前账本主币，不支持多币种。
- **隐私**：模板与示例为 100% 合成；错误/报告不回显账户名、金额、图标原文、路径或卡号等原始值；真实账户清单只在本地处理，不要上传或粘贴给云端模型。

## 导入边界与 Phase 1 规范化（必读）

完整细节与错误码见 [导入边界、Phase 1 规范化与隐私口径](../../skills/rstar-ledger-converter/references/import-phase1-semantics.md)。

- **App 导入边界**：**App 不做任何第三方账单或旧 Rstar 导出直导**，也不会自动建账户、分类或成员；本 Skill 支持 18 列 v1 / 29 列 v2 标准账单、统一 `ledger-package-v1`、`photo-package-v1` / `photo-package-v2` 与 `rstar-account-init-v1` 账户初始化包的本地模板/转换/校验，App 端导入导出与账户初始化入口可用性以其发布版本为准（旧 App 与旧 `photo-package-v1` 校验器会拒绝 v2 包）。
- **Skill 做什么**：第三方 8 类（微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记）只在转换 Skill 内离线走「逐表头说明 + mapping 草案 + 用户本地逐项确认 + 脚本重放」；旧 Rstar CSV/旧 6 表 XLSX 走固定适配器的 `preview` → `confirm`（输入 `CONFIRM`）→ `run` → `verify`，不产出 mapping 草案。二进制 `.xls` 不支持（先另存为 `.xlsx`）；不要声称支持尚未内置的适配器或导出变体。
- **编码**：CSV 只接受 UTF-8（可带 BOM）或 GB18030/GBK 严格解码；非法字节报 `invalid_utf8`，不静默替换或忽略；UTF-16/UTF-32 BOM 报 `unsupported_encoding`；输出始终为标准 UTF-8/BOM LF 或最小 OOXML XLSX。
- **金额**：只按用户确认的 mapping 规则清全角数字/标点、币种符号和合法千分位（如 `1,234.50` 可去逗号；`1,23`、`12,34.56`、多点/科学计数非法）；方向/符号/多币种等歧义必须列入 mapping 待确认项（旧格式适配器遇负号等报 `needs_user_confirmation`），未被规则清除的非法值保留交 `amount_invalid`，不静默改数。
- **日期**：常见无歧义文本规范化为 `YYYY-MM-DD HH:MM:SS`，缺时间/日序歧义（含仅日期及缺时间的非法日期）报 `needs_user_confirmation`，带时间的非法日历/时间（如 `2026-02-30 10:00`）报 `invalid_date`，带时间的合法闰日 `2024-02-29 10:00` 可用。XLSX 日期样式数值日期仅由 Skill 侧按 1900/1904 规则转换（序列 0/1 零点、假闰日 60 拒绝、小数秒 half-up、按本地墙上时间不做时区换算）；**App 不支持数值日期解析**，遇 XLSX 数值日期提示「日期列需为文本」。
- **限额与恶意表格**：CSV/XLSX 文件 ≤64 MiB、数据行 ≤50,000、单字段 ≤1 MiB、单行 ≤4 MiB、CSV ≤256 列、XLSX ZIP 条目 ≤256、单 XML ≤16 MiB、累计 XML ≤48 MiB；加密文件/ZIP、DTD/ENTITY、路径穿越、符号链接、公式 `<f>`、外部链接稳定拒绝，不执行公式或外链。以 `= + - @` 开头的文本字段按普通文本安全往返，不写公式标签。
- **缺失项清单与 v2**：`safe_convert.py missing-items` 只读输出本地 `rstar-missing-items.v1` JSON（最多 200 项），只列缺账户/大类/小类/成员/币种与歧义候选；不自动建项、不写 App 数据库/账本。固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告；v2 文件用 `validate_ledger_table.py` 校验（29 列、严格 context、稳定码脱敏），`h1:` 由 `scripts/import_key.py make/validate/report` 生成/校验/报告重复（默认整单拒绝、无跳过/独立行/覆盖）；`photo-package-v1` 只接受 v1 账本，`photo-package-v2` 只接受 v2 账本且仅普通行可挂图。
- **隐私**：错误、报告与缺失项摘要不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、绝对路径或损坏 `img_json`；receipt 不回显源原文/备注/逐行金额/账户卡号/订单号/名称/绝对路径，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要（分享前请脱敏）；缺项名称只写入显式本地 JSON；Skill 脚本本地离线、零联网、不上传；云端模型只提草案，真实数据先取得明确同意并脱敏。

## 第 5 步：本地与云端 AI 的隐私差别

| 场景 | 文件在哪 | 会不会出设备 | 建议 |
|---|---|---|---|
| 本地模型 / 离线脚本（包内 `scripts/`） | 只在你指定的本机目录 | 不会；包内脚本零联网、零第三方依赖 | 处理真实数据首选；仍建议先备份、只在需要时读取 |
| 能执行本地脚本的 Agent + 云端模型 | 脚本在本机运行，但对话与附件取决于该助手的产品形态 | 你让它读入对话/附件的内容可能按服务商条款上传 | 用合成数据；必须处理真实数据时先确认数据不被上传并取得明确同意 |
| 纯聊天云端助手 | 对话、粘贴的文本、上传的附件都在云端 | 会按服务商条款记录，可能用于改进服务 | 只用合成示例；不要粘贴真实账单、截图、账户、商户或令牌 |

- 本地/离线脚本本身不联网，但“使用云端模型的 Agent”读取文件时，文件内容仍会进入模型上下文；请先看清助手的隐私设置与条款。
- 如果要把真实账单或截图交给云端模型，先得到数据主人的明确同意，并优先脱敏（去掉姓名、账号、商户、订单号、收款码等）。
- 发布/上传 Skill 包、GitHub Release 或 SkillHub 由仓库 owner 授权后执行；普通使用不需要联网上传任何内容。

## 进一步阅读

- [规则包 v2 冻结规范](../rules/v2/rule-pack-v2.md)
- [规则作者编写指南](../../skills/rstar-rule-author/references/v2-authoring-guide.md)
- [规则作者字段速查](../../skills/rstar-rule-author/references/v2-fields-quick-reference.md)
- [规则作者排障](../../skills/rstar-rule-author/references/troubleshooting.md)
- [规则作者可选真机只读采样](../../skills/rstar-rule-author/references/device-sampling-optional.md)
- [标准账单 v1 冻结规范](../import/standard-ledger-v1.md)
- [标准账单 v2 规范](../import/standard-ledger-v2.md)
- [统一账单包 ledger-package-v1 规范](../import/ledger-package-v1.md)
- [带图片账单包 photo-package-v1 规范（导入 + 导出）](../import/photo-package-v1.md)
- [带图片账单包 photo-package-v2 规范（导入 + 导出）](../import/photo-package-v2.md)
- [账户初始化包 rstar-account-init-v1 规范与接口](../import/rstar-account-init-v1.md)
- [导入边界、Phase 1 规范化与隐私口径](../../skills/rstar-ledger-converter/references/import-phase1-semantics.md)
- [账单转换 Skill 图文包小白流程](../../skills/rstar-ledger-converter/references/photo-workflow.md)
- [账单转换小白教程](../../skills/rstar-ledger-converter/references/beginner-guide.md)
- [账单转换首次使用文字教程](../../skills/rstar-ledger-converter/references/onboarding.md)
- [账单转换排障](../../skills/rstar-ledger-converter/references/troubleshooting.md)
- [账单转换 Skill 说明](../../skills/rstar-ledger-converter/SKILL.source.md)
- [规则包文档索引](../rules/README.md)
