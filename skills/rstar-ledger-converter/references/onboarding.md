# rstar-ledger-converter 第一次使用（文字教程，无截图）

本文件是 `rstar-ledger-converter` 的首启文字入口与完整教程，不依赖 Bash、不含截图（截图按 owner 决定等界面定稿后另做）。零基础六步入口见 [beginner-guide.md](beginner-guide.md)。安装包顶层另有 `QUICKSTART.md`（由仓库 `docs/skills/quick-start.md` 适配复制进安装包）；源树中没有 `QUICKSTART.md` 文件，所以本页只以文字说明，不建立指向它的相对链接。

规范语义以 [standard-ledger-v1.md](standard-ledger-v1.md)、[standard-ledger-v2.md](standard-ledger-v2.md)、[photo-package-v1.md](photo-package-v1.md)、[photo-package-v2.md](photo-package-v2.md) 与统一包 [ledger-package-v1.md](ledger-package-v1.md) 为准；账户初始化包见 [rstar-account-init-v1.md](rstar-account-init-v1.md)；严格上下文见 [book-context-v1.md](book-context-v1.md)；源格式与第三方表头见 [source-mappings.md](source-mappings.md) 和 [third-party-headers/README.md](third-party-headers/README.md)；图文包流程见 [photo-workflow.md](photo-workflow.md)；导入边界、Phase 1 规范化与隐私口径见 [import-phase1-semantics.md](import-phase1-semantics.md)；错误恢复见 [troubleshooting.md](troubleshooting.md)。

隐私底线：教程与示例全部是 100% 合成数据；不要把真实账单、真实截图、账户/卡号、商户、订单号、个人路径或令牌写进仓库、示例、草稿、对话或提交。需要云端模型处理真实数据前先取得数据主人明确同意并脱敏；优先本地离线模型与本地脚本。脚本零联网、零第三方依赖、零子进程、只读输入。错误、报告与缺失项摘要不回显源原文、备注、逐行金额、账户/卡号、订单号、名称、个人/绝对路径或损坏 `img_json`；账户初始化校验问题只给行号、稳定码与脱敏短句，不回显名称/金额/图标原文/路径；缺失项名称只写入显式本地 JSON。receipt 不回显源原文/备注/逐行金额/账户卡号/订单号/名称/绝对路径，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要，分享前请脱敏。

## 统一账单包（ledger-package-v1，Skill 2.0.0）

普通用户优先使用统一新命令：`inspect_source.py` 只读查看来源 → 审阅 `ledger-package.mapping.draft.json`（可选 `ledger-package.accounts.draft.json`）→ 在本地 TTY 运行 `safe_convert.py confirm-package` 并输入 `CONFIRM` → `build_ledger_package.py` 制作确定性 ZIP 与 `rstar-ledger-package-receipt.v1` → `validate_ledger_package.py` 离线结构校验 → `safe_convert.py verify-package` 从源、确认映射、上下文与可选确认账户重算。新流程使用 `rstar-ledger-package-mapping.v1`、`rstar-ledger-package-accounts.v1` 和 `ledger-package.mapping.{draft,confirmed}.json`、`ledger-package.accounts.{draft,confirmed}.json`；需要确认账户时，产出文件名必须分别为 `ledger-package.mapping.confirmed.json` 与 `ledger-package.accounts.confirmed.json`，不得混用旧 `rstar-mapping.v1` 或 `mapping.*.json`。旧 `preview`/`confirm`/`run`/`verify`/`missing-items`、固定适配器与旧图文包命令仍按下方原流程使用；两套 schema、文件名和确认流程互斥。

```sh
python3 scripts/inspect_source.py --input work/账单.csv
python3 scripts/safe_convert.py confirm-package --source work/账单.csv --draft work/receipts/ledger-package.mapping.draft.json --context work/book-context.v1.json --out work/receipts/ledger-package.mapping.confirmed.json
python3 scripts/build_ledger_package.py --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --out work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json
python3 scripts/validate_ledger_package.py --input work/output/ledger-package.zip
python3 scripts/safe_convert.py verify-package --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --package work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json
```

`confirm-package` 只接受本地 TTY 输入固定词 `CONFIRM`，拒绝 `--yes` 或非 TTY 并退出 `2`（`non_interactive_rejected`），写入的权威确认状态是 `status=="confirmed" && confirmed==true`；未确认或确认件与输入不一致报 `mapping_unconfirmed`。`build_ledger_package.py` 复核 schema、确认状态、`mapping_sha256`、源/表头/上下文 SHA 与可选账户确认件；源为含图 ZIP 又传 `--photos-dir` 时退出 `2`（`conflicting_photo_sources`）。缺分类或时间必须在 `missing_fields_declared` 明示，禁止编造期初、信用额度、分类或时间（`fabricated_field_rejected`）。成品 ZIP 与回执重跑字节一致；`verify-package` 检查源、确认映射、ZIP、成员四层 SHA，并真正重算源行数、输出/排除行数与四类 `i64` 分总额；行数不符报 `artifact_row_count_mismatch`，金额相差 1 分也报 `artifact_amount_mismatch`，任一成员或回执被改报 `artifact_mismatch`。确认件、回执或包成员不一致时按 [troubleshooting.md](troubleshooting.md) 的稳定码恢复，不手改成品或回执。

## 导入边界与 Phase 1 口径（必读）

- **Q1 边界**：App **不做第三方/旧账单直导**，也不自动建账户/分类/成员；第三方 8 类与旧 Rstar CSV/旧 6 表 XLSX 一律由转换 Skill 在本机离线转换，二进制 `.xls` 不支持。本 Skill 支持 18 列 v1 与 29 列 v2 标准账单，以及按内嵌账本版本识别的 `photo-package-v1`（18 列 v1 账本）与 `photo-package-v2`（版本标记 + 29 列 v2 账本；只有 `普通` 行允许挂图，`退款子单`/`退款差额` 行拒绝 `PHOTO_PKG_ERR:photo_row_not_allowed`）；App 端可用性以其发布版本为准。
- **规范化与缺失项**：编码白名单（UTF-8/BOM/GB18030/GBK）严格解码不替换；金额按用户确认规则清洗，歧义列入 mapping 待确认项（旧格式适配器报 `needs_user_confirmation`）、非法报 `amount_invalid`；日期规范化为本地墙上时间，XLSX 数值日期只在 Skill 侧按 1900/1904 规则转换（App 不解析数值日期，遇数值日期提示「日期列需为文本」）；解析限额与加密/DTD/公式/外链等稳定拒绝；`missing-items` 只读输出本地 `rstar-missing-items.v1` JSON，不建项、不写 App 库；固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告。v2 校验与 `scripts/import_key.py` 提供 `h1:` 生成/校验/文件内重复报告；图文包 v1/v2 脚本只做本地文件制作与校验，不导出 App 账本、不写 App 数据库、不实现 App 导出前预检。完整口径见 [import-phase1-semantics.md](import-phase1-semantics.md)、[standard-ledger-v2.md](standard-ledger-v2.md) 与 [photo-package-v2.md](photo-package-v2.md)。

## 第 0 步：Python 与终端自检（不自动安装）

需要 Python 3.8+。Windows 依次尝试 `py -3 --version`，没有 `py` 时试 `python --version`；macOS/Linux 试 `python3 --version`。

```powershell
py -3 --version
```

```bat
py -3 --version
```

```sh
python3 --version
```

预期：打印 Python 版本号（如 `Python 3.13.14`）且退出码 `0`。没有 Python 时先向用户说明并取得明确请求再安装；Skill 不执行安装、不联网、不 pip。Agent 若不能运行本地脚本（纯聊天环境），只能产出 `draft` 草案，不能声称已校验或已确认。

## 第 1 步：进入 Skill 根目录，先跑合成示例

解压得到 `rstar-ledger-converter/`，在该目录打开终端（路径含空格时用双引号包住；示例路径 `C:\rstar-demo\rstar-ledger-converter` 与 `/tmp/rstar-demo/rstar-ledger-converter` 请替换为实际路径）。仓库源码根目录运行时，把命令里的 `scripts\...` / `scripts/...` 换成 `skills\rstar-ledger-converter\scripts\...` / `skills/rstar-ledger-converter/scripts\...`，并同样用 `--root .`。

发布包与独立仓库只携带 UTF-8 文本：9 个合成二进制示例（`sample-ledger.xlsx`、`sample-ledger-v2.xlsx`、`legacy-fixtures/rstar-legacy-6sheet*.xlsx`、`photo-package-sample.zip`、`photo-package-export-sample.zip`、`photos-sample/receipt-{1.png,2.jpg,3.webp}`）内嵌在 `scripts/materialize_examples.py` 的 base64 常量中（逐个校验 SHA-256 与原始字节数）。**解压包首次使用先在 Skill 根运行 `python3 scripts/materialize_examples.py --out examples`（Windows `py -3 scripts\materialize_examples.py --out examples`）落盘到冻结教程使用的 `examples/...` 路径**；`--out` 指 examples 根目录（不是 Skill 根，不会产生 `examples/examples/`）。`--out` 与源 `examples/` 是同一目录时文本复制为 no-op、只还原 9 个二进制，连续执行两次幂等；指向其他目录时会复制全部文本示例并还原二进制，目标已有不同字节会报错不覆盖。仓库内运行请指向仓库外或 `target/` 下的临时目录（生成路径已在 `.gitignore`，打包器也会拒绝生成二进制），不要提交它们。

PowerShell：

```powershell
cd C:\rstar-demo\rstar-ledger-converter
py -3 scripts\materialize_examples.py --out examples
py -3 scripts\self_test.py --root .
py -3 scripts\validate_ledger_table.py examples\sample-ledger.csv --ledger-context examples\sample-ledger-context.json --json
py -3 scripts\validate_photo_package.py examples\photo-package-sample.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_account_init.py templates\rstar-account-init-v1.csv --ledger-context examples\sample-ledger-context.json --json
```

CMD：

```bat
cd /d C:\rstar-demo\rstar-ledger-converter
py -3 scripts\materialize_examples.py --out examples
py -3 scripts\self_test.py --root .
py -3 scripts\validate_ledger_table.py examples\sample-ledger.csv --ledger-context examples\sample-ledger-context.json --json
py -3 scripts\validate_photo_package.py examples\photo-package-sample.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_account_init.py templates\rstar-account-init-v1.csv --ledger-context examples\sample-ledger-context.json --json
```

macOS / Linux：

```sh
cd /tmp/rstar-demo/rstar-ledger-converter
python3 scripts/materialize_examples.py --out examples
python3 scripts/self_test.py --root .
python3 scripts/validate_ledger_table.py examples/sample-ledger.csv --ledger-context examples/sample-ledger-context.json --json
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json
```

成功判据（按命令逐一核对，不要只找 `PASS` 字样）：

1. `self_test.py --root .` 退出码 `0`。在解压后的 Skill 根运行输出 `self_test (packed): PASS (...)`；在仓库根运行同脚本（`python skills/rstar-ledger-converter/scripts/self_test.py --root .`）输出 `self_test (repo): PASS (...)`。两者的精确输出与计数如下：

   解压后的 Skill 根（packed）：

   ```text
   standard-ledger-v1.md sha256: 6776d8b669deb7ba533a8be4fe1dd5de90b055b09524a3097866927e789ef1bc
   photo-package-v1.md sha256: 86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7
   photo-package-v2.md sha256: d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387
   standard-ledger-v2.md sha256: 1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900
   ledger-package-v1.md sha256: b6f826a974d3ddfa8685af97ceb623932e0bf75c813d61fc4939fc807d842685
   self_test (packed): PASS (scripts=18, samples=5, vectors=106, security=179, roundtrip_privacy=5, strict_context=12, wizard=4, safe_convert=70, legacy_adapters=79, photo_examples=5, photo_vectors=106, account_vectors=119, ledger_packages=27)
   ```

   仓库根（repo）：

   ```text
   standard-ledger-v1.md sha256: 6776d8b669deb7ba533a8be4fe1dd5de90b055b09524a3097866927e789ef1bc
   photo-package-v1.md sha256: 86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7
   photo-package-v2.md sha256: d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387
   standard-ledger-v2.md sha256: 1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900
   ledger-package-v1.md sha256: b6f826a974d3ddfa8685af97ceb623932e0bf75c813d61fc4939fc807d842685
   self_test (repo): PASS (scripts=18, samples=5, vectors=106, security=179, roundtrip_privacy=5, strict_context=12, wizard=4, safe_convert=70, legacy_adapters=79, photo_examples=5, photo_vectors=106, account_vectors=119, ledger_packages=27)
   ```

2. `validate_ledger_table.py ... --json` 退出码 `0` 且精确输出（`format` 随输入为 `"csv"` 或 `"xlsx"`，`rows` 随数据变化）：

   ```json
   {"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}
   ```

   v2 合成示例 `examples/sample-ledger-v2.csv` / `.xlsx` 用同一命令（带 `--ledger-context examples/sample-ledger-context.json --json`）退出 `0` 且精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}`（XLSX 时 `"format":"xlsx"`）；版本识别规则见 [standard-ledger-v2.md](standard-ledger-v2.md) 第 1 节（v1 18 列表头、v2 标记 `#rstar-standard-ledger-v2` + 29 列、其他 `#rstar-standard-ledger-` 未知版本报 `standard_ledger_version_unsupported`、其它 `invalid_header`）。

3. `validate_photo_package.py ...` 退出码 `0` 且精确输出：

   ```json
   {"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}
   ```

4. `validate_account_init.py templates/rstar-account-init-v1.csv --ledger-context examples/sample-ledger-context.json --json` 退出码 `0` 且精确输出（该模板为 8 行合成示例）：

   ```json
   {"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}
   ```

   缺 `--ledger-context` 时退出 `2`，`--json` 精确输出 `{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}`；不带 `--json` 时在 stderr 输出 `error: context_required: missing required --ledger-context` 与 usage。

5. 反向核对：去掉 `--ledger-context` 时上述表格/photo 两个校验命令都退出 `2`，stdout 精确输出以下单行紧凑 JSON，不输出 `ok:true`；`validate_ledger_table.py` 不带 `--json` 时在 stderr 输出 `error: context_required: missing required --ledger-context` 与 usage：

   ```json
   {"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}
   ```

本轮不含终端截图；截图延后到界面定稿后的单独任务。

## 第 2 步：创建本地隔离工作区与严格 JSON context

源账单只读，绝不覆盖输入。工作文件放 `work/`；mapping、evidence、fixture 与 receipt 统一放 `work/receipts/`。

PowerShell：

```powershell
New-Item -ItemType Directory -Force work\raw-input, work\receipts, work\output | Out-Null
```

CMD：

```bat
mkdir work\raw-input work\receipts work\output
```

macOS / Linux：

```sh
mkdir -p work/raw-input work/receipts work/output
```

严格上下文 `rstar-book-context.v1` 必须是可被 `json.loads` 直接解析的严格 UTF-8 JSON（无注释、无尾逗号、无重复键）；可直接解析的合成模板是 [templates/book-context.v1.json](../templates/book-context.v1.json)，字段说明在 [book-context-v1.md](book-context-v1.md)，含 `KWD` 的完整合成示例是 [examples/sample-ledger-context.json](../examples/sample-ledger-context.json)。不要手抄带注释 JSON，推荐运行本地向导生成 `work/book-context.v1.json`：

PowerShell：

```powershell
py -3 scripts\make_book_context.py --out work\book-context.v1.json
```

CMD：

```bat
py -3 scripts\make_book_context.py --out work\book-context.v1.json
```

macOS / Linux：

```sh
python3 scripts/make_book_context.py --out work/book-context.v1.json
```

向导依次询问：主币 3 位 ISO 代码、主币小数位（0 或 2）、主币名称；其他币种每行 `代码,名称,小数位[,enabled[,deleted[,decimals_unknown]]]`；存活账户每行一个名称；分类每行 `类型,大类,小类1;小类2`；借贷成员每行一个名称。每类列表直接回车结束。只填名称/属性，不填余额、账号或真实交易。写出前调用与校验命令相同的严格校验；失败不写半成品。成功退出 `0` 并输出（`out` 为输出文件 basename）：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"out":"book-context.v1.json"}
```

首次跑合成示例时，可直接用示例值（`examples/sample-ledger-context.json` 的合成账户/分类/成员，含停用 `KWD`），把它复制为 `work/book-context.v1.json` 或直接把 `--ledger-context` 指向示例文件；换自己的账本时再用向导生成。注意：

- `currencies` 允许列出停用、已删、3 位小数或 `decimals_unknown=true` 的币种；只有输出行实际引用该币种时才报 `currency_disabled` / `currency_unknown` / `currency_decimals_unsupported`。
- `members` 只在某条借贷行 `借贷对方` 非空时才需要校验：此时 `members` 键必须显式存在（允许 `[]`）；缺失键报 `context_incomplete`，引用找不到报 `member_missing`，重名报 `member_ambiguous`。
- 五个表格/图文/账户初始化校验命令（`validate_ledger_table.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py`、`validate_account_init.py`）使用 `--ledger-context <ctx.json>`；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context <ctx.json>`。两者不是同一个参数名，但加载的是同一套严格校验器。账户初始化校验只从 context 读取主币代码、名称与小数位（0 或 2）。
- 推荐用本地缺失项清单（只读、不建项/不写 App 库；账户/大类/小类/成员/币种缺项与跨父组同名冲突列在显式本地 JSON，名称不回显到错误/receipt）：`python3 scripts/safe_convert.py missing-items --source <源文件> --mapping <draft-or-confirmed.json> --context work/book-context.v1.json --out work/receipts/missing-items.json`。
- 缺 `--ledger-context` 退出 `2` 且错误码 `context_required`（detail 为 `missing required --ledger-context`）；缺 `--context` 同样退出 `2` 且 detail 为 `missing required --context`。`validate_ledger_table.py` 的 `--book-base`/`--book-decimals` 不能替代 context：只传它们仍因缺少 `--ledger-context` 失败，与严格 context 同时传入报 `context_option_conflict`。

## 第 3 步：先选源类型：固定适配器 vs 8 类第三方

### 固定适配器（有版本、仓库依据与合成夹具）

范围只有旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX；按 [source-mappings.md](source-mappings.md) 的版本与逐列表头说明处理，表头必须精确匹配该适配器版本的期望列名与列序（多列、少列、改名、重排、未知表头直接拒绝，不自动修正、不退到 generic mapping）。二进制 `.xls` 不支持（报 `adapter_unsupported_xls`，退出 `2`），请先另存为 `.xlsx`。不要编造 adapter 命令或参数。不要把 `csv_xlsx_convert.py` 当成旧格式或第三方解析器——它只做标准 18 列 CSV↔标准 XLSX 互转。

固定适配器脚本随包提供：旧 CSV 用 `scripts/convert_rstar_legacy_csv.py`（`adapter_id: legacy-rstar-csv`、`adapter_version: 1.0.0`、`source_version: v1|v2|v3|v4`）；旧 6 表 XLSX 用 `scripts/convert_rstar_legacy_xlsx.py`（`adapter_id: legacy-rstar-6sheet-xlsx`、`adapter_version: 1.0.0`、`source_version: 6sheet`）。两者共享 `scripts/convert_legacy_common.py`，都必须带严格 `--context`，输出只有标准 18 列 CSV/XLSX（不含 v2 导入键或 `h1:` 内部列），源文件只读。合成夹具与期望输出在 `examples/legacy-fixtures/`（相对 Skill 根）：CSV 有 `rstar-v1-normal.csv`、`rstar-v1-foreign.csv`、`rstar-v2-normal.csv`、`rstar-v2-legacy-columns.csv`、`rstar-v2-refund-clues.csv`、`rstar-v3-normal.csv`、`rstar-v3-rate-e8.csv`、`rstar-v4-normal.csv`，XLSX 有 `rstar-legacy-6sheet.xlsx`、`rstar-legacy-6sheet-refund.xlsx`，同名 `.expected.csv` 是逐字节期望输出；正负向量见 [test-vectors/legacy-adapter-cases.json](../test-vectors/legacy-adapter-cases.json)。

命令（每条均为单行，在 Skill 根目录执行；旧 CSV v1/v2/v3/v4 共用同一组命令，默认按精确表头指纹自动识别版本，也可加 `--version v1|v2|v3|v4` 显式指定；XLSX 可加 `--version 6sheet`）：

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

两段交互确认与拒绝 `--yes`：

- `preview` 只读，退出 `0`，不写任何文件；打印 `Fixed legacy adapter preview (local only; do not upload real data):` 摘要（`adapter_id`/`adapter_version`/`source_version`/`header_sha256`/`source_file_sha256`/`context_sha256`/`input_data_rows`/`legacy_columns`/`format`/`target`/全部待确认项与候选/源前 20 行）。
- `confirm` 先打印同一份预览，再进入交互：第一段逐项解决 `confirmations`（输入候选编号或精确原文；v1 外币行还要依次输入用户确认的 `base_amount`、`orig_amount`、`rate_x1000`；v3 确认 half-up 规则；退款线索/旧列按候选选择），第二段必须输入字面量 `CONFIRM` 才原子写出 `work/receipts/*.confirmed.json`（`rstar-adapter-confirmation.v1`）。没有确认项时（如 `rstar-v4-normal.csv`、`rstar-legacy-6sheet.xlsx`）也仍须输入 `CONFIRM`。
- 不接受 `--yes`、不自动确认：传入 `--yes` 报 `error: unknown option --yes` 并退出 `2`，不写确认文件；任一确认项选「取消并停在待确认」报 `needs_user_confirmation` 退出 `1`，最后不输入 `CONFIRM` 报 `confirmation_aborted` 退出 `1`，都不写确认文件。确认文件含源/表头/context/草案哈希与全部 `resolutions`，手改或换源后 `run`/`verify` 会失败。
- 只有确认后才能 `run`（重算并严格校验后原子发布输出与 receipt 快照）和 `verify`（从源+确认+context 重算并逐字节核对 artifact/receipt/快照，不信任 receipt 字段）。`run`/`verify` 退出 `0` 时输出单行紧凑 JSON（`command` 为 `run`/`verify`、`verdict:"ok"`、`output_sha256` 两者相同）。`--receipt-dir` 默认 `work/receipts`，其下 `<run-id>/` 存 `rstar-adapter-receipt.v1.json`、确认快照与 context 快照。
- 运行期失败统一输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"...","detail":"..."}]}`，不产半成品；退出码 `0` 通过、`1` 内容/确认/校验失败（如 `adapter_header_mismatch`、`needs_user_confirmation`、`confirmation_aborted`、`artifact_mismatch`）、`2` 运行期参数/context/IO/扩展名错误（如 `context_required`、`unsupported_extension`、`adapter_unsupported_xls`、`adapter_confirmation_unreadable`）。CLI 参数解析错误（如传入 `--yes`、未知子命令或缺少必需选项）不输出 JSON：stderr 输出 `error: unknown option --yes` 等 `error: ...` 与 usage，stdout 为空，退出 `2`，不写确认文件。

合成正例精确输出（Python 3.13 实跑；输出与 `*.expected.csv` 逐字节一致）：

`rstar-v4-normal.csv`（`confirm` 输入 `CONFIRM`）退出 `0`：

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

`rstar-legacy-6sheet.xlsx`（`confirm` 输入 `CONFIRM`）退出 `0`：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"command":"confirm","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","mapping_status":"confirmed","confirmations_confirmed":0,"confirmed_sha256":"4c039ffbdb1d7c70d8e911fd98126c626b26aeaa1fd50f0e04bcd6810ea92cda"}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"run","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","verdict":"ok","output_sha256":"2583f3c2915afb9a58e94145ebcd96d9ab95e0a608bec985b35c98bb3a4e2e5d","input_data_rows":9,"output_data_rows":9,"excluded_count":0,"total_amount_cents":595233}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"verify","adapter_id":"legacy-rstar-6sheet-xlsx","adapter_version":"1.0.0","source_version":"6sheet","header_sha256":"8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad","verdict":"ok","output_sha256":"2583f3c2915afb9a58e94145ebcd96d9ab95e0a608bec985b35c98bb3a4e2e5d"}
```

`rstar-legacy-6sheet.expected.csv` 精确内容（按 `支出→收入→转账→借贷→应付→应收` 合并，UTF-8 BOM + LF）：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
支出,2026-08-15 10:30:00,餐饮,咖啡,12.34,示例银行卡,,,,,,,合成 6 表支出,,,,,
支出,2026-08-16 09:00:00,餐饮,正餐,9.99,示例现金,,待报销,是,,,,合成 6 表支出二,,,,,
收入,2026-08-17 12:00:00,薪资,工资,5000.00,示例银行卡,,,,,,,合成 6 表收入,,,,,
收入,2026-08-17 13:00:00,其他收入,报销回款,200.00,示例现金,,已报销,,,,,合成 6 表报销收入,,,,,
转账,2026-08-18 08:00:00,,,100.00,示例银行卡,示例现金,,,,,,合成 6 表转账,,,,,
借贷,2026-08-19 14:20:00,借出,,200.00,示例现金,,,,,,,合成 6 表借出,,,,,
应付款,2026-08-20 09:00:00,居住,房租,300.00,示例银行卡,,,,,未付,,合成 6 表应付款,,,,,
应付款,2026-08-20 10:00:00,居住,房租,80.00,示例信用卡,,,,,已付,,合成 6 表应付款二,,,,,
应收款,2026-08-21 10:00:00,其他收入,报销回款,50.00,示例现金,,,,,已付,,合成 6 表应收款,,,,,
```

带确认项的合成正例（交互输入与期望输出）：

- `rstar-v2-legacy-columns.csv` 有 1 项 `legacy-dropped-columns`：输入 `1` 再 `CONFIRM`，`confirmations_confirmed` 为 `1`，退出 `0`；输出与 `rstar-v2-legacy-columns.expected.csv` 逐字节一致。
- `rstar-v1-foreign.csv` 有 2 项 `v1-foreign-row-*`：第 1 项输入 `1` 后依次输入 `71.23`、`10.00`、`7123`，第 2 项输入 `2`（跳过），最后输入 `CONFIRM`；`run` 输出 `input_data_rows:3,output_data_rows:2,excluded_count:1,total_amount_cents:7423`，与 `rstar-v1-foreign.expected.csv` 逐字节一致。
- `rstar-v3-rate-e8.csv` 有 2 项（`v3-rate-e8-half-up` 与 `legacy-dropped-columns`）：依次输入 `1`、`1`、`CONFIRM`；输出与 `rstar-v3-rate-e8.expected.csv` 逐字节一致（`汇率e8` 按 `(汇率e8 + 50000) // 100000` 换算）。
- `rstar-v2-refund-clues.csv` 有 2 项退款线索：依次输入 `1`、`2`、`CONFIRM`（第一项排除源第 2 行、第二项保留源第 4 行），`run` 输出 `input_data_rows:3,output_data_rows:2,excluded_count:1,total_amount_cents:3800`，保留行（源第 3、4 行）与排除行均与 `rstar-v2-refund-clues.expected.csv` 逐字节一致；`rstar-legacy-6sheet-refund.xlsx` 有 2 项退款线索，输入 `1`、`2`、`CONFIRM`（第一项排除、第二项保留）后 `input_data_rows:3,output_data_rows:2,excluded_count:1`，与 `rstar-legacy-6sheet-refund.expected.csv` 逐字节一致。

常见负例（退出码与精确形状）：`confirm ... --yes` 在 stderr 报 `error: unknown option --yes` 与 usage、退出 `2`；对 v4 源传 `--version v1` 输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"adapter_header_mismatch","detail":"source header does not match requested legacy Rstar CSV version"}]}` 并退出 `1`；存在的 `.xls` 文件报 `adapter_unsupported_xls` 退出 `2`；`run` 缺确认文件报 `adapter_confirmation_unreadable` 退出 `2`；`verify` 遇到被改过的产物报 `artifact_mismatch` 退出 `1`。

固定适配器输出仍必须进入第 4 步的严格 context 校验与最终重算验收（`validate_ledger_table.py ... --ledger-context ... --json` 与适配器 `verify`）。App 不做第三方直导；8 类第三方来源仍走下面「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」，只用合成数据验证。

### 8 类第三方来源（逐表头说明 + mapping 草案 + 用户确认 + 脚本重放）

8 类来源：微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记。**App 不做第三方直导**，本 Skill 也不承诺自动解析所有第三方格式；统一走下面四步，不能跳步：

1. **只读识别 + 模型/人只写草案**：先读 [third-party-headers/README.md](third-party-headers/README.md) 的通用规则、问用户话术模板与对应来源逐表头说明（导出形态、含义、常见别名、单元格格式、约束/退款等底线）。只读查看用户文件实际说明段/表头行与前几行，按 [source-mappings.md](source-mappings.md) 的 `rstar-mapping.v1` schema 写 `work/receipts/mapping.draft.json`：`status` 必须为 `"draft"`、`confirmations` 必须为 `[]`；每个实际源表头列恰好绑定到 18 个目标列之一（未用写 `null`，源文件没有但用户已确认统一取值的写入 `constants`）或列入 `ignored_columns` 并写非空理由；`source_header_row` 指向真实表头所在非空记录（第 1 行是说明段则写 `2`）；写入 `source_header_sha256`、`source_file_sha256`、`context_sha256`。所有歧义（金额方向/符号、日期/缺时间/时区、状态跳过/退款/分账/中性/合并/重复、账户/分类/成员、多币种/汇率、手续费/优惠口径、未知列取舍等）写入 `ambiguities` 并给出候选与 `draft_choice`。**不猜歧义金额或日期、不编造源文件未出现的列、不静默丢弃有数据的源列；不确定就停下来按话术问用户，未答复时保持 `draft`。**
2. **本地只读预览**：脚本打印逐列绑定、忽略列、**全部歧义项与候选**、源前 20 行、映射后前 20 行与排除摘要；不写任何确认文件。
3. **本地交互确认（默认必须由用户完成）**：向导逐项显示歧义并等待用户选择候选编号或原文，最后要求输入字面量 `CONFIRM` 才写出 `work/receipts/mapping.confirmed.json`（含确认回执 `confirmations`：确认人、方法、草案/源/表头/context 哈希、每个歧义的 `{id, choice}`）。脚本不接受 `--yes` 等绕过参数；模型不得代写 `confirmations` 或替用户点击确认。若用户选择与 `draft_choice` 不同，向导报 `mapping_ambiguity_requires_new_draft` 并中止（不写文件），须按用户选择修订草案后重新预览/确认；任一步中止/输入结束都不留 confirmed。
4. **只有 confirmed mapping 才能 `safe_convert.py run/verify` 确定性重放与验收**：未确认 `draft` 直接 run 报 `mapping_not_confirmed`；确认后被语义篡改报 `mapping_confirmation_mismatch`；歧义未解决报 `mapping_ambiguity_unconfirmed`；表头指纹不符报 `mapping_header_hash_mismatch`；源/context 哈希不符报 `mapping_source_mismatch`/`mapping_context_mismatch`。失败均非 0、不产半成品。

以仓库自带钱迹合成正例演示四步（源文件 `examples/third-party-synthetic/qianji.csv`、预计算草案 `qianji.mapping.draft.json`、合成 context `examples/sample-ledger-context.json`；`source_header_row` 为 `2`，共 5 个歧义项）：

PowerShell：

```powershell
py -3 scripts\safe_convert.py preview --source examples\third-party-synthetic\qianji.csv --mapping examples\third-party-synthetic\qianji.mapping.draft.json --context examples\sample-ledger-context.json
py -3 scripts\safe_convert.py confirm --source examples\third-party-synthetic\qianji.csv --mapping examples\third-party-synthetic\qianji.mapping.draft.json --context examples\sample-ledger-context.json --out work\receipts\mapping.confirmed.json
py -3 scripts\safe_convert.py run --source examples\third-party-synthetic\qianji.csv --mapping work\receipts\mapping.confirmed.json --context examples\sample-ledger-context.json --out work\output\standard.csv --receipt-dir work\receipts
py -3 scripts\safe_convert.py verify --source examples\third-party-synthetic\qianji.csv --mapping work\receipts\mapping.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\standard.csv --receipt-dir work\receipts
```

CMD：

```bat
py -3 scripts\safe_convert.py preview --source examples\third-party-synthetic\qianji.csv --mapping examples\third-party-synthetic\qianji.mapping.draft.json --context examples\sample-ledger-context.json
py -3 scripts\safe_convert.py confirm --source examples\third-party-synthetic\qianji.csv --mapping examples\third-party-synthetic\qianji.mapping.draft.json --context examples\sample-ledger-context.json --out work\receipts\mapping.confirmed.json
py -3 scripts\safe_convert.py run --source examples\third-party-synthetic\qianji.csv --mapping work\receipts\mapping.confirmed.json --context examples\sample-ledger-context.json --out work\output\standard.csv --receipt-dir work\receipts
py -3 scripts\safe_convert.py verify --source examples\third-party-synthetic\qianji.csv --mapping work\receipts\mapping.confirmed.json --context examples\sample-ledger-context.json --artifact work\output\standard.csv --receipt-dir work\receipts
```

macOS / Linux：

```sh
python3 scripts/safe_convert.py preview --source examples/third-party-synthetic/qianji.csv --mapping examples/third-party-synthetic/qianji.mapping.draft.json --context examples/sample-ledger-context.json
python3 scripts/safe_convert.py confirm --source examples/third-party-synthetic/qianji.csv --mapping examples/third-party-synthetic/qianji.mapping.draft.json --context examples/sample-ledger-context.json --out work/receipts/mapping.confirmed.json
python3 scripts/safe_convert.py run --source examples/third-party-synthetic/qianji.csv --mapping work/receipts/mapping.confirmed.json --context examples/sample-ledger-context.json --out work/output/standard.csv --receipt-dir work/receipts
python3 scripts/safe_convert.py verify --source examples/third-party-synthetic/qianji.csv --mapping work/receipts/mapping.confirmed.json --context examples/sample-ledger-context.json --artifact work/output/standard.csv --receipt-dir work/receipts
```

`preview` 退出 `0`，关键行摘录（完整输出还含全部逐列绑定、5 个歧义的问题/候选与前后各 20 行）：

```text
Mapping review preview (local only; do not upload real data):
  status: draft
  source_format: csv
  source_header_row: 2
  ambiguities (5):
  rows: input=2 output=1 excluded=1
  source row 4: reason=user_excluded
```

`confirm` 依次输入 `1` 五次再输入 `CONFIRM`，退出 `0` 并输出：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"command":"confirm","mapping_status":"confirmed","mapping_sha256":"fe1617f2c87e6d5e42721c20f11cd0510d7573851df9d896126f57778382579a","ambiguities_confirmed":5}
```

`run` 与 `verify` 退出 `0`，合成正例精确输出（`output_sha256` 相同表示重算字节一致）：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"command":"run","verdict":"ok","output_sha256":"0aeacc0164b53b4627502b8fd16dcfaf20c2ff94e18b0a352836a98f5de2dd86","input_data_rows":2,"output_data_rows":1,"excluded_count":1}
{"ok":true,"mode":"strict_context","deliverable":true,"command":"verify","verdict":"ok","output_sha256":"0aeacc0164b53b4627502b8fd16dcfaf20c2ff94e18b0a352836a98f5de2dd86"}
```

随后用严格 context 校验生成结果（合成正例 `rows` 为 `1`）：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":1,"total_errors":0,"truncated":false,"errors":[]}
```

正负样本清单与错误码见 [test-vectors/mapping-cases.json](../test-vectors/mapping-cases.json)；更多第三方合成表头与草案见 [examples/third-party-synthetic/README.md](../examples/third-party-synthetic/README.md)。

## 第 4 步：生成、严格校验、最终重算

第三方/确认 mapping 的最终产物必须由脚本生成：`run` 从源文件 + confirmed mapping + 严格 context 生成标准 CSV/XLSX，写出 `work/receipts/<run-id>/` 快照与 receipt；`verify` 是唯一最终验收命令，从原始源 + confirmed mapping + context 重新计算到临时目录，重新解析并严格校验，再与 receipt 字段逐项比较。`verify` 完全忽略 receipt 里声称的哈希作为事实来源：手写 receipt、改 receipt、改 mapping/context/output、缺 receipt、有 receipt 无输出、拿旧 CLI 结果冒充，都会非 0 失败。成功判据是退出码 `0` 且输出单行 JSON 的 `"ok":true,"mode":"strict_context","deliverable":true,"command":"verify","verdict":"ok"` 与 `output_sha256` 和 `run` 一致；相同输入重复运行生成相同字节。

标准表校验（所有表格/photo 校验命令都必须带完整严格 `--ledger-context`）：

PowerShell：

```powershell
py -3 scripts\validate_ledger_table.py work\output\standard.csv --ledger-context work\book-context.v1.json --json
```

CMD：

```bat
py -3 scripts\validate_ledger_table.py work\output\standard.csv --ledger-context work\book-context.v1.json --json
```

macOS / Linux：

```sh
python3 scripts/validate_ledger_table.py work/output/standard.csv --ledger-context work/book-context.v1.json --json
```

需要 XLSX 时用 `csv_xlsx_convert.py --in work\output\standard.csv --out work\output\standard.xlsx`（macOS/Linux 用 `/` 路径）做标准 18 列 CSV↔XLSX 无损互转；它不校验账本引用，也不解析第三方/旧格式，最终交付仍须过 `validate_ledger_table.py --ledger-context` 与 `safe_convert.py verify`。已删除的 `--allow-nonstandard-header` 现在报 `error: unknown option`（退出 `2`）；非标准表头报 `error: invalid_header: input header must match the 18 standard columns`（退出 `1`）。

v2 文件（29 列）走同一 `validate_ledger_table.py ... --ledger-context ... --json`，`csv_xlsx_convert.py` 对 v2 无损互转时保留首行 `#rstar-standard-ledger-v2` 标记、29 列表头与全部新列/`h1:` 导入键；v1 输出仍只有 18 列且不含 `h1:` 或 v2 新列。`h1:` 导入键生成、校验与文件内重复报告用只读脚本（命令为单行，Windows 用 `py -3 scripts\import_key.py`）：

```sh
python3 scripts/import_key.py make --source-kind wechat --order-id '<原始订单号>' --json
python3 scripts/import_key.py validate --value '$h1_from_make' --json
python3 scripts/import_key.py report --ledger work/output/ledger-v2.csv
```

`make` 输出 `h1:` + sha256 或 `null`（空单号不造键），`validate` 只读判断格式，`report` 只读列文件内重复的非空导入键（稳定码 `v2_import_key_duplicate`）与涉及行号，均不回显原始订单号或键值；重复/冲突默认整单拒绝，无跳过/独立行/覆盖入口。`source_kind` 固定枚举见 [standard-ledger-v2.md](standard-ledger-v2.md) 第 4 节。

行数与金额核对口径：`input_data_rows = output_data_rows + excluded_count`，由脚本从解析结果重新计算；金额一律是 JSON 整数分（i64），脚本用整数/十进制定点汇总，不手改最终金额。receipt 只作本地核对（含行数/金额摘要，分享前自行脱敏），不进 App 导入 CSV/XLSX，也不写进图文包 ZIP。

## 第 5 步：图文包（可选）与严格 context

先让标准表严格校验通过并定稿（补图要求账单字节完全一致），再备份；图文包映射仍是固定 3 列 `数据行号,图片路径,顺序`（数据行号跳过表头和空行后从 1 起，v2 中包含退款行占号且只允许指向 `普通` 行；路径相对 `--photos-dir`，禁止绝对路径、反斜杠、`..` 与控制字符；顺序同一行从 1 连续）。可选本地 HTML/Markdown 复核页只用于你人工核对“行号↔图片/顺序”（不随包提供模板；以 [photo-workflow.md](photo-workflow.md) 与 [photo-package-v1.md](photo-package-v1.md)/[photo-package-v2.md](photo-package-v2.md) 的既有规则为准），不让云端模型默认读取真实截图；确认后由脚本冻结 mapping 哈希。

五个表格/图文/账户初始化命令都使用 `--ledger-context`（不是 `--context`），缺 context 退出 `2` 且精确输出 `context_required` 紧凑 JSON，不产出可交付文件（账户初始化输出形状见第 1 步；不含任何交付文件）。合成示例四命令（4 张示例图，使用 `examples/sample-ledger.csv`、`examples/photo-mapping-sample.csv`、`examples/photos-sample` 与严格 context）：

PowerShell：

```powershell
py -3 scripts\build_photo_package.py --ledger examples\sample-ledger.csv --mapping examples\photo-mapping-sample.csv --photos-dir examples\photos-sample --out work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\export_photo_package.py --ledger examples\sample-ledger.csv --photos-dir examples\photos-sample --mapping examples\photo-mapping-sample.csv --out work\photo-export.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-export.zip --ledger-context examples\sample-ledger-context.json
```

CMD：

```bat
py -3 scripts\build_photo_package.py --ledger examples\sample-ledger.csv --mapping examples\photo-mapping-sample.csv --photos-dir examples\photos-sample --out work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\export_photo_package.py --ledger examples\sample-ledger.csv --photos-dir examples\photos-sample --mapping examples\photo-mapping-sample.csv --out work\photo-export.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-import.zip --ledger-context examples\sample-ledger-context.json
py -3 scripts\validate_photo_package.py work\photo-export.zip --ledger-context examples\sample-ledger-context.json
```

macOS / Linux：

```sh
python3 scripts/build_photo_package.py --ledger examples/sample-ledger.csv --mapping examples/photo-mapping-sample.csv --photos-dir examples/photos-sample --out work/photo-import.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/export_photo_package.py --ledger examples/sample-ledger.csv --photos-dir examples/photos-sample --mapping examples/photo-mapping-sample.csv --out work/photo-export.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-import.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-export.zip --ledger-context examples/sample-ledger-context.json
```

精确成功输出（退出码 `0`，单行紧凑 JSON）：

- build：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`
- export：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}`
- validate（导入包/导出包相同）：`{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`

失败与缺 context 精确形状：

- 缺 `--ledger-context`（表格/photo 命令通用；退出码 `2`，build/export 不创建输出 ZIP 或 `.part`）：

  ```json
  {"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}
  ```

- 内容错误（退出码 `1`，`errors` 非空；例如把非 ZIP 文件交给 validate 得到 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"PHOTO_PKG_ERR:invalid_zip","detail":"file is not a readable ZIP archive"}]}`；标准表缺账户得到 `account_missing`/`target_account_missing` 等同样失败形状）。任何失败都不输出 `ok:true`、不留半成品。

图文包细节见 [photo-workflow.md](photo-workflow.md) 与冻结规范 [photo-package-v1.md](photo-package-v1.md)、[photo-package-v2.md](photo-package-v2.md)：单张 ≤8 MiB、总数 ≤2,000、解压图 ≤128 MiB、ZIP ≤64 MiB、条目 ≤2,500；导出三类跳过（缺图 `missing_photos`、不可打包 `unsupported_photos`、损坏引用 `invalid_refs`）合计 ≤5,000 且 `export-manifest.json` ≤1 MiB，超限报 `export_limit_exceeded` 不截断；空账单 0 行不产包；`--strip-metadata` 只去元数据，不等于画面脱敏；receipt 不会写进 App ZIP，build/export 的输出字节不因 receipt 生成变化。v2 内嵌 29 列账本与版本标记，manifest `format` 随账本版本为 `photo-package-v2`，退款行不允许挂图并返回 `PHOTO_PKG_ERR:photo_row_not_allowed`；v1 行为与字节不变。

## 账户初始化包（rstar-account-init-v1）使用教程

账户初始化包是独立单表 CSV，用于在新账本/换机时按用户确认建立账户及期初、类型、图标、信用卡额度/账单日/还款日、计入净资产；它**只处理账户实体**，不是流水表，也不是第三方账单映射，不导流水/分类/成员/币种定义/预算。完整格式与接口见 [rstar-account-init-v1.md](rstar-account-init-v1.md)，合成模板见 [../templates/rstar-account-init-v1.csv](../templates/rstar-account-init-v1.csv)，正负向量见 [../test-vectors/account-init-cases.json](../test-vectors/account-init-cases.json)。

小白照做步骤：

1. **生成/准备清单**：从模板复制一份到 `work/account-init.csv`（模板已含严格首行 `#rstar-account-init-v1` 与精确 9 列表头 `名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产`），只填账户实体字段。`类型` 仅 `现金`/`储蓄卡`/`信用卡`/`净资产`/`投资`/`储值卡`/`虚拟`/`借款负债`；`图标` 按 Unicode 字符数 ≤64；`币种` 留空或填目标账本主币 ISO/名称；期初与额度按主币小数位（0 或 2）严格定点，允许前导负号、`|cents| <= 1e13`；仅 `信用卡` 可填非零额度/账单日/还款日（日期 1..31，0 或空=无）；`计入净资产` 留空/`是`/`否`（空默认是）。不要编造卡号、到期日、共享额度组等未支持列，不要填真实个人数据；试用只用合成示例。文件名不强制，App 按内容识别。
2. **准备严格 context**：使用第 2 步同一份 `work/book-context.v1.json`（主币 `base_currency` 的 `name`/`decimals` 用于校验币种与金额；不支持多币种，也不自动创建币种）。没有 context 的校验无法通过，缺 `--ledger-context` 退出 `2` 并报 `context_required`。
3. **离线校验**（在 Skill 根目录执行，每条单行；Windows 用 `py -3` 与 `\`）：

   ```sh
   python3 scripts/validate_account_init.py work/account-init.csv --ledger-context work/book-context.v1.json --json
   ```

   成功精确输出 `{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}`（计数随行数变化；模板 8 行）。有效退出 `0`；格式/坏行拒绝退出 `1` 但 JSON 仍输出 `ok:false`、`total`/`valid_rows`/`invalid_rows` 与最多 200 条脱敏 `issues`（`line`/`code`/`reason`，不回显名称/金额/图标原文/路径）；严格 context 错误或输入文件读取失败（`CSV_ERR:io`，如缺文件/目录/不可读）退出 `2`，带 `--json` 时仍输出同形状 6 键 JSON（不带 `--json` 时写 stderr）；纯参数/用法错误（未知选项、选项缺值、重复选项、非法 `--book-decimals`，以及在已给严格 context 时缺输入位置参数）退出 `2` 且仅 stderr 报错+usage、不输出 JSON。按错误码表（[troubleshooting.md](troubleshooting.md) 的账户初始化段）修正后反复重跑至 `ok:true`。
4. **回 App 审阅确认**：在提供账户初始化入口的 App 版本中，回到 App 选择该 CSV 审阅确认（页面入口与页面级文案归后续 UI 交付、以当前发布版本为准；本 Skill 只做本地文件校验，不实现 App 预检/提交/导出，不写 App 数据库）。App 会展示目标账本并校验；行/属性问题整包拒绝、零写入。已有同名存活账户默认保持不动且**不叠加期初**（`opening_ignored=true`）；如需更新既有属性由 App 显式点名更新名单。同名同账本存活账户重名由 App 导出前阻断（`account_export_duplicate_name`），先改名/合并。
5. **顺序导入流水**：账户初始化包与流水不能同事务合并，也没有合并 API/联动一键撤销批次。两种顺序：先导账户初始化包，再导流水（流水按名匹配已有账户）；或先经 Q2 流水确认自动建账户（期初固定 0），之后再导同名初始化包（默认保持不动、不叠加期初）。写入不落 `import_batches`，需要调整/撤销时到账户管理页手工处理。
6. **不改多币种**：v1 仅支持当前账本主币，不能新建/更新多币种账户或自动建币种；`币种` 非空且不是主币 ISO/名称报 `FX_ERR:currency_invalid`。错误、issues 与输出只给源行号、稳定码、脱敏短句，不回显账户名、金额、图标原文、路径或卡号；不要把真实账户清单或名称贴进对话。

## 第 6 步：导入前验收与常见错误

导入 App 前逐项核对：

- [ ] 五个表格/图文/账户初始化校验命令都带完整严格 `--ledger-context`，无 `context_required`/`context_incomplete`/`context_unknown_field` 等 context 错误；表格/photo 校验 `total_errors:0`，账户初始化校验 `ok:true` 且 `invalid_rows:0`。
- [ ] `safe_convert.py verify` 退出 `0` 且 `verdict:"ok"`、`output_sha256` 与 `run` 一致；receipt 明确最终结果，行数守恒 `input_data_rows = output_data_rows + excluded_count`；有源总计时整数分对账通过。
- [ ] 源文件 SHA-256 未变（只读输入未被改写）；`draft`、无 receipt、缺 context 的失败产物、手改的 receipt/金额/日期都不进 App。
- [ ] 图文包可选流程的 build/export/validate 都通过；没有把 receipt、mapping 或 `photos.csv` 放进 App 导入物。
- [ ] 导入后在 App 里核对行数与抽样合成金额符合预期；真实账本操作前先备份。
- [ ] 本轮无截图要求（截图延后到界面定稿后的单独任务）。

常见错误速查（完整错误码表见 [troubleshooting.md](troubleshooting.md)）：

| 症状 | 原因 | 正确恢复 |
|---|---|---|
| Python 找不到 | 未安装或 PATH 未更新 | 取得用户明确请求后安装 Python 3.8+，新开终端再试 |
| `invalid_header` 或 `--allow-nonstandard-header` 报未知参数 | 源不是标准 18 列，或试图用已删除参数 | 该参数已删除；走固定适配器/确认 generic mapping 生成标准表 |
| `context_required` / `context_unreadable` | 漏带 `--ledger-context`/`--context`，或 context 文件不存在/不可读 | 用 `make_book_context.py` 准备严格 context，给五个校验/photo/账户初始化命令加 `--ledger-context`、给 `safe_convert.py` 加 `--context` 重跑；没有无 context 自检路径 |
| `account_dup_in_file` / `account_opening_invalid` / `account_field_not_allowed` / `CSV_ERR:account_init_version_unsupported` / `FX_ERR:currency_invalid` | 账户初始化包行内重复名、期初/额度格式、非信用卡填额度/日期、未知版本标记或非主币币种 | 按 [rstar-account-init-v1.md](rstar-account-init-v1.md) 与 [troubleshooting.md](troubleshooting.md) 的账户初始化错误码表修正 CSV（不改模板标记/9 列表头），重新运行 `validate_account_init.py ... --ledger-context ... --json` 至 `ok:true`；不写 App 库、不猜多币种 |
| `context_incomplete` / `context_unknown_field` / `context_schema_unsupported` | 严格 JSON 缺必需 key、空数组、未知字段、`schema` 不符 | 用向导补全或修正为 `rstar-book-context.v1`，不删检查、不让模型猜 |
| `account_missing` / `category_missing` / `member_missing` | 目标账本无此存活项、重名或借贷成员未确认 | 回到 Rstar 确认存活项，更新 context 重跑；不自动新建 |
| `currency_disabled` / `currency_unknown` / `currency_decimals_unsupported` | 输出行引用了停用/已删/3 位小数/未知小数位币种 | 改用主币或受支持币种，或先在账本处理币种；context 里列出这些币种本身不报错 |
| `amount_invalid` / `rate_mismatch` / `invalid_date` | 金额小数位/币种/日期/汇率规则不对 | 在 mapping 或严格 context 中修规则，不手改最终金额/日期 |
| `mapping_header_hash_mismatch` / `mapping_unbound_column` / `mapping_context_mismatch` | 源表头/源文件/context 已变，或数据作用列未绑定 | 按 8 类表头说明重新识别、预览并让用户逐项确认 mapping；固定适配器表头不匹配时不改 adapter，重新导出源 |
| `mapping_not_confirmed` / receipt 校验失败 | 用了未经用户确认的草案，或 receipt/依赖被改 | 本地向导逐项确认生成 confirmed mapping，再 `run` + `verify`；不要手写 receipt |
| `unsafe_path` / `hash_mismatch` / `invalid_export_manifest` | 图片路径越界、图片/ZIP 被改或导出清单非法（含 v1/v2 manifest `format` 与账本版本不一致） | 从原图与确认 mapping 重新生成；不要手改 ZIP 或 `photos.csv` |
| `PHOTO_PKG_ERR:photo_row_not_allowed` | v2 图文包的 `photos.csv` 映射或 manifest 跳过项 `data_row` 指向 `退款子单`/`退款差额` 行 | 改映射或跳过项只指向 `普通` 行后重跑；不要手改 ZIP，退款行不允许挂图 |
| `standard_ledger_version_unsupported` / `v2_combo_invalid` / `v2_import_key_duplicate` | 文件以 `#rstar-standard-ledger-` 开头但版本不是 v1/v2；v2 组合与退款组重叠或组合字段不合法；同文件重复非空 `h1:` 导入键 | 按 [standard-ledger-v2.md](standard-ledger-v2.md) 修正版本/行角色/组合与导入键后重跑 `validate_ledger_table.py` 或 `import_key.py report`；重复/冲突默认整单拒绝，无跳过/覆盖，不手改键值 |

## 清理与隐私

`work/receipts/` 只放本地工作文件，不进 App 导入物；receipt 不使用源原文、备注、逐行金额、账户/卡号、订单号、名称、个人/绝对路径或损坏 `img_json` 回显，但按设计含行数、排除计数与 `total_amount_cents` 总金额等聚合摘要，分享前自行脱敏。错误、报告与缺失项摘要同样不回显源原文、备注、逐行金额、名称、路径或损坏 `img_json`；缺失项名称只写入显式本地 JSON（如 `work/receipts/missing-items.json`），不进入错误 JSON、receipt 或日志。原始临时物与真实账单不得进入仓库、示例、对话或提交；示例与向量全部是合成数据。撤销本次生成可删除隔离工作目录，或按需删除 `work/` 下对应文件；不要删除用户只读源文件。需要删除本地工作目录时：PowerShell `Remove-Item -Recurse -Force work`，CMD `rmdir /s /q work`，macOS/Linux `rm -rf work`（确认路径是本次隔离工作区后再执行）。

## 维护者门禁（Git Bash / macOS / Linux；首启不需要）

普通用户按上面文字步骤使用 Skill 即可，首启不依赖 Bash。仓库维护者在仓库根运行门禁（Windows 必须用 Git Bash，不要把 `bash` 粘贴到 PowerShell/CMD；未提供 PowerShell wrapper 前只在 Git Bash 执行）：

```sh
bash scripts/check-import-skill.sh
bash scripts/check-docs.sh
python3 scripts/package_skillhub.py --check
```

测试 ZIP 自用可运行 `python3 scripts/package_import_skill.py`（输出 `dist/rstar-ledger-converter-skill-<VERSION>.zip`，`dist/` 不提交）；Q4 只构建测试 ZIP 自用与验收，不做 Release、tag、上传或公开发布（对外发布须 owner 后续明确请求）。
