# Rstar 账单转换小白教程

这份教程面向第一次使用 `rstar-ledger-converter` 的人。所有命令都在你自己的本机终端运行；脚本只读源文件、不联网、不上传，也不会自动安装软件。真实账单、截图、账户名、订单号、个人路径或令牌不要放进云端对话、示例和提交。

## 0. 先准备

1. 确认本机有 Python 3.8 或更高版本。Windows 可运行 `py -3 --version`，macOS/Linux 可运行 `python3 --version`。
2. 解压 Skill 包后，在 Skill 根目录运行一次合成示例物化命令：

   ```sh
   python3 scripts/materialize_examples.py --out examples
   ```

3. 运行自测，退出码为 `0` 且输出 `PASS` 才继续：

   ```sh
   python3 scripts/self_test.py --root .
   ```

Windows 改用 `py -3` 和反斜杠路径。自测只用合成数据，不会接触你的真实账单。

## 通用 6 步流程

### ① 导出未加密源数据

从微信、支付宝、银行或旧 Rstar 导出 CSV/XLSX。不要选择带密码、加密压缩包或专有备份格式；如果原 App 只能导出 `xls`、加密文件或需要账号密码，请先在本机导出明文 CSV/XLSX，Skill 不索要也不处理账号密码。

图片账单另用普通图片目录或包含 `photos/` 的 ZIP；图片只接受 JPEG、PNG、WebP，单张不超过 8 MiB。不要上传真实截图到第三方服务。

### ② 文件存放位置

给这次转换单独建一个本机工作目录，例如 `work/`：

```text
work/
  你的账单.csv
  book-context.v1.json
  receipts/
    ledger-package.mapping.draft.json
    ledger-package.mapping.confirmed.json
    ledger-package.receipt.v1.json
  output/
    ledger-package.zip
```

源文件保持只读。模型只生成 mapping 草案；确认件、成品 ZIP 和回执都放在本机工作目录，不要把真实内容贴到对话里。

### ③ 一句话调用示例

可以直接告诉本地助手：

> 请只读检查 `work/你的账单.csv` 的列名，先给出缺失字段和歧义，再生成统一账单包 mapping 草案；不要猜账户、分类、金额或时间。

也可以先自己运行检查命令：

```sh
python3 scripts/inspect_source.py --input work/你的账单.csv
```

它只输出脱敏 JSON（来源类型、编码、列名、数据形状、图片提示），不输出真实路径和单元格值。看到列名和形状后，再生成严格账本上下文：

```sh
python3 scripts/make_book_context.py --out work/book-context.v1.json
```

上下文里的账户、分类和成员必须来自用户确认；缺失就问，不要编造。

### ④ 审阅确认映射草案

普通用户的新统一包命令顺序是：

```text
inspect_source.py
  → safe_convert.py confirm-package
  → build_ledger_package.py
  → validate_ledger_package.py
  → safe_convert.py verify-package
```

让本地助手或自己生成 `work/receipts/ledger-package.mapping.draft.json`。草案中的 `target_columns`、`constants`、`enums`、`exclude_rules`、`missing_fields_declared`、`inferred_fields` 都要能逐项对应源文件或用户确认。

审阅时重点看：

- 每一列的来源和含义是否明确；
- 收支方向、转账对方账户、分类和日期是否来自源文件；
- 缺失分类或时间是否明确写入 `missing_fields_declared`，而不是被悄悄补成“餐饮”或 `00:00:00`；
- 期初余额和信用额度只在账户确认件中填写真实值，缺失就留空并声明；
- 所有歧义都已解决，才进入确认。

在**本机终端**运行确认命令，终端会显示脱敏计数并要求输入固定词 `CONFIRM`：

```sh
python3 scripts/safe_convert.py confirm-package \
  --source work/你的账单.csv \
  --draft work/receipts/ledger-package.mapping.draft.json \
  --context work/book-context.v1.json \
  --out work/receipts/ledger-package.mapping.confirmed.json
```

需要账户时另加 `--accounts-draft` 和 `--accounts-out`，两者必须同时提供。`--yes` 和非 TTY 都会被拒绝；`draft` 不是交付物。确认成功后，映射会绑定源文件、表头、上下文和 `mapping_sha256`。

### ⑤ 成品 ZIP 位置与导入 R星步骤

制作统一包：

```sh
python3 scripts/build_ledger_package.py \
  --source work/你的账单.csv \
  --mapping work/receipts/ledger-package.mapping.confirmed.json \
  --context work/book-context.v1.json \
  --out work/output/ledger-package.zip \
  --receipt work/receipts/ledger-package.receipt.v1.json
```

如果图片放在本机目录，另加 `--photos-dir work/photos`。如果源文件是已经含图片的 ZIP，就不要再传 `--photos-dir`，否则会报 `conflicting_photo_sources`，程序不会猜选图片。

成品 ZIP 与独立回执都必须留在本机。先做离线校验：

```sh
python3 scripts/validate_ledger_package.py --input work/output/ledger-package.zip
```

再做最终重算：

```sh
python3 scripts/safe_convert.py verify-package \
  --source work/你的账单.csv \
  --mapping work/receipts/ledger-package.mapping.confirmed.json \
  --context work/book-context.v1.json \
  --package work/output/ledger-package.zip \
  --receipt work/receipts/ledger-package.receipt.v1.json
```

成功时 `ok:true`，`checks` 六项全为 `true`。然后在 R星里打开导入页面，选择 `work/output/ledger-package.zip`，先审阅目标账本、账户、账单行数与图片摘要，再决定是否提交。Skill 本身不会替你写 R星数据库。

### ⑥ 常见报错排查

| 现象或错误码 | 怎么处理 |
|---|---|
| `context_unreadable` / `context_invalid_json` | 检查 `--context` 是否指向严格 JSON 的 `rstar-book-context.v1` 文件；不要改用旧参数猜上下文。 |
| `mapping_unconfirmed` | 映射还是草案、`confirmed` 不是 `true`、哈希不一致或用了旧 schema；重新在本机终端确认。 |
| `non_interactive_rejected` | 在真实终端运行 `confirm-package` 并输入 `CONFIRM`；不要加 `--yes`，也不要在管道或自动化中输入。 |
| `fabricated_field_rejected` | 缺失字段被填了常量/推断值，或声明的缺失账户字段非空；删掉猜测值，保留明确声明或请用户提供事实。 |
| `artifact_row_count_mismatch` | 回执的源行数、输出行数、排除行数不能相加，或包内账单行数不等于确认映射重算结果；不要静默删行。 |
| `artifact_amount_mismatch` | 四类金额（支出/应付款、收入/应收款、转账、借贷）按整数分重算后与回执不一致；不要手改金额凑数。 |
| `artifact_mismatch` | ZIP、某个成员或回执 SHA 被改动；回到未改动的确认输入重新构建，并重新校验。 |
| `conflicting_photo_sources` | 源 ZIP 已含图片，同时又传了 `--photos-dir`；只保留一种图片来源。 |
| `unsafe_path` / `duplicate_entry` | 包里有 `../`、绝对路径、反斜杠、重复或大小写冲突路径；不要绕过安全检查。 |
| `unsupported_photo_format` / `hash_mismatch` | 图片不是 JPEG/PNG/WebP、扩展名与魔数不符，或文件被改过；用原始图片重新生成。 |
| `package_too_large` / `too_many_photos` / `photo_too_large` | 检查 ZIP、图片数量和单图大小上限；脚本不截断或放宽。 |

完整稳定码和旧版图文包错误见 [troubleshooting.md](troubleshooting.md)。

## 两套用法不要混用

### 普通用户：统一新命令

新命令使用独立协议和文件名：

- `rstar-ledger-package-mapping.v1`，文件 `ledger-package.mapping.draft.json` / `ledger-package.mapping.confirmed.json`；
- 可选 `rstar-ledger-package-accounts.v1`，文件 `ledger-package.accounts.draft.json` / `ledger-package.accounts.confirmed.json`；
- 回执 `rstar-ledger-package-receipt.v1`，文件名 `ledger-package.receipt.v1.json`；
- 子命令 `safe_convert.py confirm-package` 与 `safe_convert.py verify-package`。

普通用户只走这一套。出现 `artifacts` 或 `artifact` 时也只指新统一包及其回执。

### 旧版兼容命令

旧版 `safe_convert.py preview`、`confirm`、`run`、`verify`、`missing-items` 仍原样保留，使用 `rstar-mapping.v1` 和 `mapping.draft.json`/`mapping.confirmed.json`；旧 `photo-package-v1/v2` 的 `build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py` 也仍可用。旧命令的 70 项自测不变，但不要拿旧 mapping 文件名喂给新 `confirm-package`/`build_ledger_package.py`，也不要拿新包 mapping 喂给旧 `run`/`verify`。

## 隐私、确认和不编造原则

- 源文件只读；脚本没有联网、上传、数据库写入或子进程调用。
- 模型只提草案，人必须在本机终端确认；模型不直接写最终交易、余额、期初、信用额度、分类或时间。
- `missing_fields_declared` 是真实缺口，不是可被“补全”的空位；`inferred_fields` 只能列出经过用户确认、非敏感的确定性归一规则，不能宣称猜到了缺失事实。
- 图片路径、账户/分类/成员名、金额明细、备注、订单号、卡号和本地绝对路径不得出现在 stdout 的错误信息、示例或提交中。校验报告只给稳定码、脱敏短句、计数和 SHA。
- 如果用户只给了模糊说法，先问清楚；如果工具报错，按错误码修正输入或请用户确认，不要修改回执、包或账本去“通过检查”。
