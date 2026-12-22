# R星记账 Skill 快速上手

R星记账提供两个可选装的 AI 助手 Skill（技能包）：

- **规则作者 Skill**（`rstar-rule-author`）：让 AI 助手按规则包 v1 规范帮你编写、校验、模拟并发布 R星记账的自动记账规则。
- **账单转换 Skill**（`rstar-ledger-converter`）：把第三方账单或旧版 R星导出整理成 R星记账可导入的 18 列标准账单 CSV/XLSX，并在本机校验；1.1.0 起还可在本机制作、导出和校验带图片的账单包（`photo-package-v1`）。

> 隐私底线：只用合成示例试用。不要把真实账单、真实截图、收款码、商户、订单号、账户、个人路径或令牌发给云端 AI 模型。
> Privacy: try the bundled synthetic examples first; never paste real bills, screenshots, payment QR codes, merchant/order/account details or tokens into a cloud model.

下面 5 步照着做即可。下载的 Skill 压缩包内附同一份快速上手（`QUICKSTART.md`），其中链接已改成包内路径或仓库地址。两个 Skill 的完整从零文字教程（三套 shell 单行命令、精确输出、常见错误恢复，无截图）分别见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md) / [排障](../../skills/rstar-ledger-converter/references/troubleshooting.md) 与 [规则作者 onboarding](../../skills/rstar-rule-author/references/onboarding.md) / [排障](../../skills/rstar-rule-author/references/troubleshooting.md)。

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
请先阅读并使用 R星规则作者 Skill（SKILL.md），只用合成数据和测试设备证据，为我制作一个 App 规则包 v1。先问我 App 包名、场景清单和目标版本，再按规范生成、运行本地校验与模拟，并输出可直接导入的 JSON。不要把任何真实账单、截图、商户或账户信息写入文件或发送给云端。
```

### 账单转换 Skill

```text
请先阅读并使用 R星账单转换 Skill（SKILL.md），把下面的账单文件转换为 standard-ledger-v1 18 列 CSV 或 XLSX；如需要打包带图片的账单包，按 photo-package-v1 规范只在本机生成/校验，缺图按规范列明。先确认来源格式和缺失字段，不要猜测账户/分类；只在本机运行脚本，不要上传到云端。我的文件是：<文件名>。
```

- **两条路径**：旧 Rstar CSV / 旧 6 表 XLSX 属于固定适配器范围（有版本与合成夹具，当前基线尚无固定适配器脚本，不编造脚本名）；微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记 共 9 类第三方来源按 [源格式映射](../../skills/rstar-ledger-converter/references/source-mappings.md) 与 [第三方逐表头说明](../../skills/rstar-ledger-converter/references/third-party-headers/README.md) 走「逐表头说明 + mapping 草案 + 用户确认 + 脚本重放」：模型只写 `work/receipts/mapping.draft.json`，本地 `safe_convert.py preview` 看全部歧义与前后 20 行，用户逐项 `confirm` 生成 `mapping.confirmed.json` 后才由 `safe_convert.py run/verify` 重放；不确定就问用户，不猜歧义金额/日期、不编造未出现列；App 不做第三方直导。完整步骤见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md)。

> 图文包（带图片的账单包）的导入/导出从账单转换 Skill 1.1.0 起提供；1.0.0 只是未发布的基线版本。若你手里的包没有图文包脚本，请只做标准账单转换。

### 纯聊天云端助手

把上面提示词的第一句改成“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”，并且**只使用合成示例或已脱敏内容**。不得要求云端助手假装已经运行过本地校验或转换。

## 第 4 步：准备文件，先用合成示例试一遍

### 需要准备什么

- **账单转换 Skill**：要转换的源账单文件（CSV / XLSX 或你自行导出的明文账单）、目标账本的严格 JSON 上下文（`rstar-book-context.v1`，格式见包内 `references/book-context-v1.md`，模板 `templates/book-context.v1.json`，可用 `scripts/make_book_context.py` 本地向导生成；所有表格/photo 校验命令都必须带 `--ledger-context`，缺 context 直接失败）。带图片的账单包（1.1.0 起）还需要图片目录和固定 3 列映射模板（`templates/photo-mapping-template.csv`：`数据行号,图片路径,顺序`）；详见 [账单转换 Skill 图文包流程](../../skills/rstar-ledger-converter/references/photo-workflow.md) 与 [photo-package-v1 规范](../import/photo-package-v1.md)。
- **规则作者 Skill**：在测试设备上采集的合成证据（包名、页面文本顺序、activity、versionName/versionCode、通知文本或 OCR 行）；不要采集真实账单或截图。

### 用包内合成示例试用（不用自己的数据）

解压后进入 Skill 目录（例如 `rstar-ledger-converter/` 或 `rstar-rule-author/`）执行；Windows 上把 `python3 scripts/...` 换成 `py -3 scripts\...` 并改用 `\` 路径（三套 shell 完整命令与精确输出见 [账单转换 onboarding](../../skills/rstar-ledger-converter/references/onboarding.md) 与 [规则作者 onboarding](../../skills/rstar-rule-author/references/onboarding.md)）。以下每条命令均为单行，不要复制 POSIX 续行：

```sh
# 账单转换：校验自带合成示例（预期退出码 0，精确输出严格 JSON）
# {"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}
python3 scripts/validate_ledger_table.py examples/sample-ledger.csv --ledger-context examples/sample-ledger-context.json --json

# 账单转换：校验自带图文包合成示例，并用示例图片重新生成导入包（预期退出码 0）
# validate 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}
# build 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/build_photo_package.py --ledger examples/sample-ledger.csv --mapping examples/photo-mapping-sample.csv --photos-dir examples/photos-sample --out work/photo-import.zip --ledger-context examples/sample-ledger-context.json

# 账单转换：从同一合成账单和图片导出 photo-package-v1 导出包并校验
# export 精确输出 {"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}
python3 scripts/export_photo_package.py --ledger examples/sample-ledger.csv --photos-dir examples/photos-sample --mapping examples/photo-mapping-sample.csv --out work/photo-export.zip --ledger-context examples/sample-ledger-context.json
python3 scripts/validate_photo_package.py work/photo-export.zip --ledger-context examples/sample-ledger-context.json

# 规则作者：校验自带合成模板（预期退出码 0，精确输出 {"ok":true,"warnings":[]}）
python3 scripts/validate_rule_pack.py templates/minimal.json --lint

# 任一 Skill：跑完整自测（预期退出码 0）
# 转换 Skill 在解压后的 Skill 根输出 self_test (packed): PASS (scripts=9, samples=3, vectors=39, security=6, roundtrip_privacy=5, strict_context=12, wizard=4, safe_convert=48, photo_examples=5, photo_vectors=82)；仓库根输出 self_test (repo): PASS (同计数)
# 规则作者 Skill 退出 0 并输出规范 SHA 与 validation: 130 cases / simulate: 55 cases / override: 21 cases (envelope only) / examples: 2（没有 PASS 行，也没有 {"ok":true}）
python3 scripts/self_test.py --root .
```

缺 `--ledger-context` 时上述表格/photo 校验命令退出码 2 并精确输出 `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`，不输出 `ok:true`；`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify` 使用 `--context`，缺 context 同样退出 2 且 detail 为 `missing required --context`。

在仓库根目录里执行时，把命令开头的 `scripts/` 换成 `skills/rstar-rule-author/scripts/` 或 `skills/rstar-ledger-converter/scripts/` 即可。本轮教程只给文字步骤与可复制命令，不含截图（截图延后到界面定稿后的单独任务）。

### 会做什么 / 不会做什么

| 会做 | 不会做 |
|---|---|
| 在本机读取你指定的文件，按规范转换、校验、模拟、打包并给出可复现的结果 | 不联网、不自动上传文件、不创建任何账户 |
| 对缺失或不确定的字段列出待确认项，不替你猜 | 不猜测账户、分类、金额或缺失字段，不替代你确认导入 |
| 生成规则包 JSON、标准账单 CSV/XLSX、图文包和导出清单 | 不收集或保存真实账单、截图、商户、订单号、账户、令牌 |
| 由包内 `self_test.py` 复核示例与规范校验和 | 不修改你的源账单文件，不直接操作 R星记账 App 的账本 |

### 带图片账单包（photo-package-v1）怎么用（转换 Skill 1.1.0）

- **在 App 里导入**：打开导入/导出页的「导入带图片的账单包（ZIP）」。App 会先只读检查包内图片张数、解压后大小和可用空间，再让你确认。可以把它当作一份新账单导入；如果之前导入过字节完全相同的标准账单，也可以选择给已有账单补图。补图成功后可在成功卡片或批次记录里撤销，撤销只移除这次补上的图片，未被其他记录引用的新图片文件会从 App 删除，撤销记录会保留供审计。
- **在 App 里导出**：打开「导出带图片的账单包（ZIP）」。它会导出当前账本的全部业务流水（包括不计收支、转账和借贷），不导出已删除、系统对账和退款系统行。账本一条业务流水都没有时，App 会提示「无业务流水可导出」，不调用写入也不生成空包；有业务流水但没有图片时，可以导出合法的零图包。
- **三类跳过都要列明**：缺图记为 `missing_photos`（`missing_file`）；存在但打包不了记为 `unsupported_photos`（格式不支持、单张超过 8 MiB、读取失败）；图片记录损坏或引用非法记为 `invalid_refs`。单张超过 8 MiB 只跳过这一张，不是整包失败，也不会伪造一张图。原始 `img_json` 里的非法路径、绝对路径或损坏内容不会原样回显到主界面、清单或报告；合法相对键只作为 `key` 写入清单/报告，主界面只显示文件名；损坏/非法引用的 `key` 固定为空。
- **原来排第几张与包里排第几张**：`photos.csv` 的「图片顺序」按实际放进包的图片，每行从 1 连续重排为 `1..M`，不沿用缺图留下的断号。原位置只写在 `export-manifest.json` 的可空 `source_order`（原图片记录里的顺序，从 1 起）；如果是非法/损坏元素且还能确定数组下标，再记可空 `source_index`（从 0 起）。整行 `img_json` 语法损坏时，固定只记 1 条 `invalid_refs`：`source_order` 和 `source_index` 都为空、`key` 为空串、`reason` 为 `invalid_img_json`。
- **损坏位置的显示**：普通明细显示「导出的第 N 条流水 · 第 K 张 · 文件名 · 原因」，其中 K 优先取 `source_order`，其次取 `source_index + 1`。整行图片记录损坏、位置确实不知道时，整句固定为「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」，不会写成「第 位置未知… 张」。
- **5,000 条是所有跳过清单的共同上限**：缺图、不可打包、图片记录损坏三类合计不能超过 5,000 条，`export-manifest.json` 最终严格 JSON 不能超过 1 MiB；导入和导出使用同一上限，恰好 5,000 条允许，5,001 条不允许。导出超限会报 `export_limit_exceeded` 且不留下文件或半成品；导入或离线校验遇到超限或非法清单会报 `PHOTO_PKG_ERR:invalid_export_manifest`。空账本 0 行不产包：App 提示「无业务流水可导出」，Skill 报「没有可转换的账目」。
- **Skill 1.1.0 的用法**：转换 Skill 1.1.0 内置 `build_photo_package.py`（做导入包）、`export_photo_package.py`（做可再导入的导出包）和 `validate_photo_package.py`（导入/导出统一校验），三个命令都必须带严格 `--ledger-context`；规则作者 Skill 仍是 `1.0.0`。用 Skill 导出时，同样把缺图、不可打包、损坏引用写进清单，不截断、不放宽；校验器输出 `{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}` 才算通过；缺 context 退出码 2 并输出 `context_required`。脚本只在本机读写，不联网、不上传。
- **保存位置与隐私**：导入后原图会保存在本机；如果已开启云盘照片同步，会按现有设置上传，导入前可在设置里检查或关闭。导出包不会自动上传；你选择保存到网盘或同步文件夹时，该位置可能按对应服务设置上传/备份。只想保留在本机请选本地文件夹。图片文件里的 EXIF/GPS 不会由 App 自动移除，分享前请自行检查；PNG/JPEG/WebP 以外的格式（如 GIF、HEIC）不会入包。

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

- [规则包 v1 冻结规范](../rules/rule-pack-v1.md)
- [规则作者 Skill 详细教程](../../skills/rstar-rule-author/references/authoring-tutorial.md)
- [规则作者首次使用文字教程](../../skills/rstar-rule-author/references/onboarding.md)
- [规则作者排障](../../skills/rstar-rule-author/references/troubleshooting.md)
- [标准账单 v1 冻结规范](../import/standard-ledger-v1.md)
- [带图片账单包 photo-package-v1 规范（导入 + 导出）](../import/photo-package-v1.md)
- [账单转换 Skill 图文包小白流程](../../skills/rstar-ledger-converter/references/photo-workflow.md)
- [账单转换首次使用文字教程](../../skills/rstar-ledger-converter/references/onboarding.md)
- [账单转换排障](../../skills/rstar-ledger-converter/references/troubleshooting.md)
- [账单转换 Skill 说明](../../skills/rstar-ledger-converter/SKILL.md)
- [规则包文档索引](../rules/README.md)
