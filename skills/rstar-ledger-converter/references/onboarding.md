# 首次使用与第三方 mapping 确认流程（rstar-ledger-converter）

本文件是 `rstar-ledger-converter` 的首启文字入口与第三方 9 类 mapping 路径的逐步说明；不含截图，不依赖 Bash。安装包顶层另有 `QUICKSTART.md`（由仓库 `docs/skills/quick-start.md` 适配复制进安装包；源树中不以相对链接指向它）。规范语义仍以 [standard-ledger-v1.md](standard-ledger-v1.md)、[photo-package-v1.md](photo-package-v1.md) 为准。

## 0. Python 自检（不自动安装）

Windows（PowerShell / CMD 通用）：

```powershell
py -3 --version
```

无 `py` 时改用：

```powershell
python --version
```

macOS / Linux：

```sh
python3 --version
```

需要 Python 3.8+。没有时先向用户说明并取得明确请求再安装；Skill 不联网、不自动安装、不 pip。Agent 若不能运行本地脚本，只能产出 `draft` 草案，不能声称已校验或已确认。

## 1. 在 Skill 根目录准备隔离工作区

解压 Skill 后在该目录打开终端（路径含空格时加引号；示例路径 `C:\rstar-demo\rstar-ledger-converter` 或 `/tmp/rstar-demo/rstar-ledger-converter` 请替换为实际路径）。源账单只读，不覆盖输入；工作文件放 `work/`，mapping 与 receipt 统一放 `work/receipts/`。

PowerShell：

```powershell
py -3 scripts\self_test.py --root .
```

CMD：

```bat
py -3 scripts\self_test.py --root .
```

macOS / Linux：

```sh
python3 scripts/self_test.py --root .
```

成功判据：退出码 `0`；压缩包解压出的 Skill 目录运行出现 `self_test (packed): PASS (`（仓库根运行同脚本显示 `self_test (repo): PASS (`）。

## 2. 生成严格账本上下文（所有校验/转换命令必需）

严格 `rstar-book-context.v1` 格式与字段说明见 [book-context-v1.md](book-context-v1.md)，可直接解析的模板见 [templates/book-context.v1.json](../templates/book-context.v1.json)，含 `KWD` 的合成示例见 [examples/sample-ledger-context.json](../examples/sample-ledger-context.json)。不要手抄带注释 JSON；用本地向导生成 `work/book-context.v1.json`：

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

向导只询问名称/属性（主币、币种与小数位、存活账户、按类型的一级/二级分类、借贷成员），不填余额、账号或真实交易；写出前调用严格校验，失败不写半成品。首次跑合成示例时可直接复制 `examples/sample-ledger-context.json` 为 `work/book-context.v1.json`（示例中的合成账户/分类可直接用于本文件的合成 flow）；换自己的账本时再用向导生成。

所有表格/图文校验命令（`validate_ledger_table.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py`）必须带 `--ledger-context <ctx.json>`；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context <ctx.json>`。缺 context 退出 2 并报 `context_required`，无 `ok:true`、无半成品。

## 3. 选择来源路径：固定适配器 vs 第三方 9 类

- **固定适配器**（有版本、仓库依据与合成夹具）：旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX；转换后仍须用严格 context 校验。小星记账先补当前基线依据与合成夹具后再纳入固定适配器，不支持二进制 `.xls`。
- **第三方 9 类**（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）：不提供自动解析承诺，App 不做第三方直导。先读 [third-party-headers/README.md](third-party-headers/README.md) 的通用规则与对应来源的逐表头说明（含义、常见别名、单元格格式、约束/退款等底线、问用户话术），只读查看用户文件实际表头后走下面四步：

1. **模型/人只写草案**：生成 `work/receipts/mapping.draft.json`，`status` 必须为 `"draft"`、`confirmations` 必须为 `[]`。按实际表头逐列绑定 `target_columns`（18 个目标列，未用的写 `null`；源文件没有该列而用户已确认统一取值的写入 `constants`，如无分类列时的统一大类/小类或无账户列时用户指定的固定账户）或列入 `ignored_columns` 并写非空理由；`source_header_row` 指向真实表头所在非空记录（第 1 行是说明段则写 `2`）；`source_header_sha256`/`source_file_sha256`/`context_sha256` 分别是选中表头指纹、源文件原始字节哈希、严格 context 原始字节哈希。完整 schema 与字段约束见 [source-mappings.md](source-mappings.md) 的「`rstar-mapping.v1` 草案 / 确认文件 schema」。遇到任何歧义（金额方向/符号、日期格式/缺时间/时区、状态跳过/退款分账/中性/合并/重复、分类与账户/成员映射、多币种/汇率、手续费/优惠口径等）把全部问题与候选项写入 `ambiguities`；`draft_choice` 必须是本草案规则已实际实现的候选。不确定就停下来问用户，不猜金额/日期、不编造源文件未出现的列。
2. **本地只读预览**：脚本打印逐列绑定、忽略列、**全部歧义项与候选**、源前 20 行、映射后前 20 行与排除摘要；不写任何确认文件。

```powershell
py -3 scripts\safe_convert.py preview --source work\input.csv --mapping work\receipts\mapping.draft.json --context work\book-context.v1.json
```

```sh
python3 scripts/safe_convert.py preview --source work/input.csv --mapping work/receipts/mapping.draft.json --context work/book-context.v1.json
```

3. **本地交互确认（默认必须由用户完成）**：向导逐项显示歧义并等待用户选择候选编号或原文，最后要求用户输入字面量 `CONFIRM` 才写出 `mapping.confirmed.json`（含确认回执 `confirmations`：确认人、方法、草案/源/表头/context 哈希、每个歧义的 `{id, choice}`）。脚本不接受 `--yes` 等绕过参数；模型不得代写 `confirmations` 或替用户点击确认。若用户选择的候选与 `draft_choice` 不同，向导报 `mapping_ambiguity_requires_new_draft` 并中止（不写文件），须按用户选择修订草案后重新预览/确认；任一步中止/输入结束都不留 confirmed。

```powershell
py -3 scripts\safe_convert.py confirm --source work\input.csv --mapping work\receipts\mapping.draft.json --context work\book-context.v1.json --out work\receipts\mapping.confirmed.json
```

```sh
python3 scripts/safe_convert.py confirm --source work/input.csv --mapping work/receipts/mapping.draft.json --context work/book-context.v1.json --out work/receipts/mapping.confirmed.json
```

4. **只有 confirmed mapping 才能确定性重放与验收**：`run` 从源文件 + confirmed mapping + 严格 context 生成标准 CSV/XLSX 并写出 `work/receipts/<run-id>/` 快照与 receipt；`verify` 从原始源+confirmed mapping+context 重新计算并逐字节/逐字段核对 receipt（不信任 receipt 内声称的哈希）。未确认 `draft` 直接 run 报 `mapping_not_confirmed`；确认后被语义篡改报 `mapping_confirmation_mismatch`；歧义未解决报 `mapping_ambiguity_unconfirmed`；表头指纹不符报 `mapping_header_hash_mismatch`；context 不匹配报 `mapping_context_mismatch`。失败均非 0、不产半成品。

```powershell
py -3 scripts\safe_convert.py run --source work\input.csv --mapping work\receipts\mapping.confirmed.json --context work\book-context.v1.json --out work\output\standard.csv --receipt-dir work\receipts
py -3 scripts\safe_convert.py verify --source work\input.csv --mapping work\receipts\mapping.confirmed.json --context work\book-context.v1.json --artifact work\output\standard.csv --receipt-dir work\receipts
```

```sh
python3 scripts/safe_convert.py run --source work/input.csv --mapping work/receipts/mapping.confirmed.json --context work/book-context.v1.json --out work/output/standard.csv --receipt-dir work/receipts
python3 scripts/safe_convert.py verify --source work/input.csv --mapping work/receipts/mapping.confirmed.json --context work/book-context.v1.json --artifact work/output/standard.csv --receipt-dir work/receipts
```

成功判据：`run`/`verify` 退出码 `0` 且末尾单行 JSON 的 `ok:true`、`mode:"strict_context"`、`deliverable:true`、`verdict:"ok"`；`verify` 输出 `output_sha256` 与 `run` 一致；相同输入重复 `run` 输出与 receipt 字节一致。最终交付前还须用 `validate_ledger_table.py <out> --ledger-context <ctx> --json` 通过严格 context 校验（精确输出 `{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":N,"total_errors":0,"truncated":false,"errors":[]}`，`format` 随输入）。

### 可直接跑的合成正例（钱迹）

仓库/Skill 内已有合成夹具、预计算草案与上下文；在 Skill 根目录（或仓库根 `skills/rstar-ledger-converter/` 下）可直接跑：

```sh
python3 scripts/safe_convert.py preview --source examples/third-party-synthetic/qianji.csv --mapping examples/third-party-synthetic/qianji.mapping.draft.json --context examples/sample-ledger-context.json
python3 scripts/safe_convert.py confirm --source examples/third-party-synthetic/qianji.csv --mapping examples/third-party-synthetic/qianji.mapping.draft.json --context examples/sample-ledger-context.json --out work/receipts/mapping.confirmed.json
python3 scripts/safe_convert.py run --source examples/third-party-synthetic/qianji.csv --mapping work/receipts/mapping.confirmed.json --context examples/sample-ledger-context.json --out work/output/standard.csv --receipt-dir work/receipts
python3 scripts/safe_convert.py verify --source examples/third-party-synthetic/qianji.csv --mapping work/receipts/mapping.confirmed.json --context examples/sample-ledger-context.json --artifact work/output/standard.csv --receipt-dir work/receipts
```

预览会显示 5 个歧义项（金额方向、日期/缺时间、转账行缺对方账户跳过、早餐→咖啡分类映射、主币/多币种口径）与源/映射行；`confirm` 依次输入 `1` 五次再输入 `CONFIRM`（自动测试也通过管道向 stdin 提供这些行）；`run`/`verify` 成功后输出 1 行标准账（2 行源数据中跳过 1 行转账：`input_data_rows:2`、`output_data_rows:1`、`excluded_count:1`）。Windows 上把 `python3` 换成 `py -3`、路径分隔符换成 `\`。正负样本说明见 [test-vectors/mapping-cases.json](../test-vectors/mapping-cases.json)。

## 4. 不确定时何时停下问用户

出现以下任一情况必须暂停并保持 `draft`，不得猜默认值、不得自动新建账户/分类、不得编造源文件未出现的列，也不得静默丢弃有数据的源列：

- 金额方向/符号/千分位/货币符号口径不明，或多金额列不知取哪列；
- 日期列有多个候选、缺时间/缺秒/格式不明、时区口径不明；
- 交易状态、退款/退回/冲销、关单/取消/失败、中性交易、合并/拆分/重复行如何处理不明；
- 目标账户/大类/小类/成员无法唯一对应目标账本；
- 源出现非主币/外币线索但缺主币金额、原币金额或汇率，或目标主币不是源币种；
- 手续费/优惠口径不明、未知列不知忽略还是并入备注/绑定。

未答复时不要生成 `confirmed` 或最终账单；把问题与候选用 [third-party-headers/README.md](third-party-headers/README.md) 的通用问用户话术模板发给用户，待明确答复后改草案再确认。

## 5. 清理与隐私

`work/receipts/` 只放本地工作文件，不进 App 导入物；receipt 含行数/金额摘要，分享前自行脱敏。原始临时物与真实账单不得进入仓库、示例、对话或提交；示例与向量全部是 100% 合成数据。撤销本次生成可用隔离工作目录删除，或按需删除 `work/` 下对应文件；不要删除用户只读源文件。
