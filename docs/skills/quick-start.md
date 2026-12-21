# R星记账 Skill 快速上手

R星记账提供两个可选装的 AI 助手 Skill（技能包）：

- **规则作者 Skill**（`rstar-rule-author`）：让 AI 助手按规则包 v1 规范帮你编写、校验、模拟并发布 R星记账的自动记账规则。
- **账单转换 Skill**（`rstar-ledger-converter`）：把第三方账单或旧版 R星导出整理成 R星记账可导入的 18 列标准账单 CSV/XLSX，并在本机校验；1.1.0 起还可在本机制作、导出和校验带图片的账单包（`photo-package-v1`）。

> 隐私底线：只用合成示例试用。不要把真实账单、真实截图、收款码、商户、订单号、账户、个人路径或令牌发给云端 AI 模型。
> Privacy: try the bundled synthetic examples first; never paste real bills, screenshots, payment QR codes, merchant/order/account details or tokens into a cloud model.

下面 5 步照着做即可。下载的 Skill 压缩包内附同一份快速上手（`QUICKSTART.md`），其中链接已改成包内路径或仓库地址。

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

> 图文包（带图片的账单包）的导入/导出从账单转换 Skill 1.1.0 起提供；1.0.0 只是未发布的基线版本。若你手里的包没有图文包脚本，请只做标准账单转换。

### 纯聊天云端助手

把上面提示词的第一句改成“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”，并且**只使用合成示例或已脱敏内容**。不得要求云端助手假装已经运行过本地校验或转换。

## 第 4 步：准备文件，先用合成示例试一遍

### 需要准备什么

- **账单转换 Skill**：要转换的源账单文件（CSV / XLSX 或你自行导出的明文账单）、目标账本的账户/分类/成员/币种清单（可写成脱敏 JSON 上下文，格式见包内 `examples/sample-ledger-context.json`）。带图片的账单包（1.1.0 起）还需要图片目录和固定 3 列映射模板（`templates/photo-mapping-template.csv`：`数据行号,图片路径,顺序`）；详见 [账单转换 Skill 图文包流程](../../skills/rstar-ledger-converter/references/photo-workflow.md) 与 [photo-package-v1 规范](../import/photo-package-v1.md)。
- **规则作者 Skill**：在测试设备上采集的合成证据（包名、页面文本顺序、activity、versionName/versionCode、通知文本或 OCR 行）；不要采集真实账单或截图。

### 用包内合成示例试用（不用自己的数据）

解压后进入 Skill 目录（例如 `rstar-ledger-converter/` 或 `rstar-rule-author/`）执行；Windows 上 `python3` 不可用时换成 `python` 或 `py -3`：

```sh
# 账单转换：校验自带合成示例（预期退出码 0，输出 ok:true）
python3 scripts/validate_ledger_table.py examples/sample-ledger.csv \
  --ledger-context examples/sample-ledger-context.json --json

# 账单转换：校验自带图文包合成示例，并用示例图片重新生成导入包（预期退出码 0）
python3 scripts/validate_photo_package.py examples/photo-package-sample.zip
python3 scripts/build_photo_package.py \
  --ledger examples/sample-ledger.csv \
  --mapping examples/photo-mapping-sample.csv \
  --photos-dir examples/photos-sample \
  --out build/photo-package-sample.zip

# 账单转换：从同一合成账单和图片导出 photo-package-v1 导出包并校验
python3 scripts/export_photo_package.py \
  --ledger examples/sample-ledger.csv \
  --photos-dir examples/photos-sample \
  --mapping examples/photo-mapping-sample.csv \
  --out build/photo-export-sample.zip \
  --exported-at-ms 1766300000000
python3 scripts/validate_photo_package.py build/photo-export-sample.zip

# 规则作者：校验自带合成模板（预期退出码 0，输出 {"ok":true,"warnings":[]}）
python3 scripts/validate_rule_pack.py templates/minimal.json --lint

# 任一 Skill：跑完整自测（预期退出码 0）
python3 scripts/self_test.py --root .
```

在仓库根目录里执行时，把命令开头的 `scripts/` 换成 `skills/rstar-rule-author/scripts/` 或 `skills/rstar-ledger-converter/scripts/` 即可。

### 会做什么 / 不会做什么

| 会做 | 不会做 |
|---|---|
| 在本机读取你指定的文件，按规范转换、校验、模拟、打包并给出可复现的结果 | 不联网、不自动上传文件、不创建任何账户 |
| 对缺失或不确定的字段列出待确认项，不替你猜 | 不猜测账户、分类、金额或缺失字段，不替代你确认导入 |
| 生成规则包 JSON、标准账单 CSV/XLSX、图文包和导出清单 | 不收集或保存真实账单、截图、商户、订单号、账户、令牌 |
| 由包内 `self_test.py` 复核示例与规范校验和 | 不修改你的源账单文件，不直接操作 R星记账 App 的账本 |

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
- [标准账单 v1 冻结规范](../import/standard-ledger-v1.md)
- [带图片账单包 photo-package-v1 规范（导入 + 导出）](../import/photo-package-v1.md)
- [账单转换 Skill 图文包小白流程](../../skills/rstar-ledger-converter/references/photo-workflow.md)
- [账单转换 Skill 说明](../../skills/rstar-ledger-converter/SKILL.md)
- [规则包文档索引](../rules/README.md)
