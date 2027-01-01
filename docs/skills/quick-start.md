# R星记账 Skill 快速上手

R星记账提供两个可选装的 AI 助手 Skill（技能包）：

- **规则作者 Skill**（`rstar-rule-author`）：让 AI 助手按当前冻结的规则包 v2 规范帮你编写、校验、模拟并交付 R星记账的自动记账规则（只支持 schema 2，不区分旧版）。
- **账单转换 Skill**（`rstar-ledger-converter`）：纯文本格式文档，把第三方账单或旧版 R星导出整理成 R星记账可导入的 18 列 `standard-ledger-v1`、29 列 `standard-ledger-v2` 或 `rstar-ledger-package-v1` 统一 ZIP；由用户本机 Agent 用自身工具只读探查、确认映射、写一次性脚本转换并做结构与金额对账。包内没有脚本、示例、模板或校验器，不联网、不外发真实账单。

> 隐私底线：示例与提交只用合成或脱敏数据；规则作者的真机采集走 R星 App 开发者通道本机进行（只有你自己明确同意，或把 App「开发者选项」页显示的连接命令贴给 Agent 后，才执行那一次按页面显示端口的一次性本机只读端口转发）、只在本机处理、不上传。不要把未脱敏的真实账单、真实截图、收款码、商户、订单号、账户、个人路径或令牌发给云端 AI 模型。
> Privacy: use synthetic or redacted data for examples and commits; rule authors sample their own phone through the Rstar developer channel, only on-device and never upload; a single local read-only adb port forward is run only after you explicitly agree. Never paste unredacted real bills, screenshots, payment QR codes, merchant/order/account details or tokens into a cloud model.

下面 5 步照着做即可。下载的 Skill 压缩包内附同一份快速上手（`QUICKSTART.md`），其中链接已改成包内路径或仓库地址。账单转换的格式速查见 [format-spec.md](../../skills/rstar-ledger-converter/references/format-spec.md)；规则作者的编写指南与速查见 [规则作者指南](../../skills/rstar-rule-author/references/v2-authoring-guide.md)、[字段速查](../../skills/rstar-rule-author/references/v2-fields-quick-reference.md) 与 [排障](../../skills/rstar-rule-author/references/troubleshooting.md)。

## 第 1 步：确认你用的是哪类 AI 助手

| 类别 | 典型形态 | 能不能运行本地脚本 | 能做什么 |
|---|---|---|---|
| **A. 能执行本地脚本的 Agent** | 桌面 / IDE / 命令行助手，有本地文件和 shell/Python 执行能力，支持技能目录读取 | 能 | 加载 Skill 目录；账单转换由 Agent 用自身工具写一次性脚本，规则作者可运行包内校验、模拟、自测脚本；文件与产物留在本机 |
| **B. 纯聊天云端助手** | 网页或手机 App 里的聊天窗口，不能执行本地脚本，也不能读取你电脑上的目录 | 不能 | 只能把 `SKILL.md` 和规范文本作为提示词或附件粘贴，让它按规范手工产出文本/JSON；不能声称已运行本地校验或转换 |

- 具体哪些助手、哪个版本支持 Skills / 技能目录，请以该助手官方文档为准；本页不列举未经核实的支持名单。
- 纯聊天云端助手的对话和附件会发到云端（见第 5 步），所以只适合贴合成示例或已脱敏文本。
- 参考：[Agent Skills 规范](https://agentskills.io/specification)（Skill 目录与 `SKILL.md` 元数据约定）。

## 第 2 步：添加 / 加载 Skill

### A. 能执行本地脚本的 Agent

1. 从 GitHub 仓库 / Release 页面获取对应 ZIP：
   - 规则作者：`rstar-rule-author-skill-<版本>.zip`
   - 账单转换：`rstar-ledger-converter-skill-<版本>.zip`
2. 解压后得到 `rstar-rule-author/` 或 `rstar-ledger-converter/` 一个目录；两者都有 `SKILL.md`、`QUICKSTART.md`、`README.md`、`LICENSE`、`references/`、`VERSION`、`SHA256SUMS`。账单转换是纯文本文档，不含 `scripts/`；规则作者另含其自身工具与模板。
3. 把这个**整个目录**放到你所用的 AI 助手官方文档指定的 skills / 技能目录（Windows、macOS、Linux 路径不同，以助手自己的说明为准；也有的助手在页面里提供“安装 Skill / 导入目录”入口）。
4. 新开一个会话，确认助手能列出或读取 `SKILL.md`；只需要 `SKILL.md` 所在的目录，不需要你运行任何服务器，也不需要把目录上传到网络。

校验下载是否完整（可选，在解压后的目录里用 Git Bash 或 macOS/Linux 终端执行；Windows 也可以用 `certutil -hashfile <文件> SHA256` 逐个核对）：

```sh
sha256sum -c SHA256SUMS
```

### B. 纯聊天云端助手

- 纯聊天助手不能加载 Skill 目录，也不能运行脚本。
- 打开你下载的 Skill 里的 `SKILL.md`，把全文粘贴进对话（或作为附件上传）；需要规范细节时再粘贴 `references/` 里的对应文件（如规则包规范、账单格式速查）。
- 在提示词里明确告诉它“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”。
- 产出（JSON / CSV / XLSX 文本）由你复制回本机处理；**不要把真实账单、截图、账户、商户或令牌粘贴给云端助手**。

## 第 3 步：复制第一条提示词

下面两段提示词写给**能执行本地脚本的 Agent**，把 `<...>` 换成你的文件或需求后直接复制。

### 规则作者 Skill

```text
请先阅读并使用 R星规则作者 Skill（SKILL.md），用我自己的真实手机和真实 App 制作自动记账规则包。先立刻告诉我 Skill 已加载成功，再引导我自己在手机上打开开发者选项 → USB 调试、开启 R星无障碍与「真机采样通道」，需要时开启「持续监测通知」「本机 OCR」；我未明确同意前不要替我碰手机或执行任何手机命令，我把「开发者选项」页显示的连接命令贴给你或明确同意后，只按页面实际端口执行那一次本机只读端口转发。然后问我想定制哪几个软件（我只说软件名，你负责查包名）以及页面场景和方式（a11y/notice/ocr/全要），不要问我要旧版还是新版；开着通道常驻采集（不用每次手点胶囊），深度不够用 ?depth= 逐页重试（OCR 不支持就用人话说明本机不支持），完整 JSON 先原样存到本机 work/raw/ 再脱敏成最小正例/反例 fixture；每采完一类页面先问我是否收集完整，确认后再写该页规则，全部采完前不要打包也不要交测试包；写规则前先查 references/ 配方，不要翻引擎源码或自造长文档，从最接近的模板写成 work/pack.v2.json，用一条组合命令运行 validate_rule_pack.py --all-errors --lint --human 和 simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary；长任务每 6–8 次工具调用或阶段切换就播报进度；全部采完后在本机生成临时测试包给我自己导入实测，测完我删测试规则和账单、关通道；最后问我选多 App 合并、订阅链接还是按 App 分包交付，用中文给出规则文件位置、覆盖表与用法，全程只在本机处理、不收集不上传，规则和示例不含个人隐私。
```

### 账单转换 Skill

```text
请先阅读并使用 R星账单转换 Skill（SKILL.md）。这是纯格式文档，没有包内脚本；请只用你当前可用的本地工具处理我的源文件：先只读探查编码、容器、列名和歧义，展示脱敏的列映射与缺失项并等我确认；再按规范写一次性本地脚本，选择 18 列 standard-ledger-v1、29 列 standard-ledger-v2 或带账户/图片/待确认缺项的 rstar-ledger-package-v1 ZIP，完成结构和“支出/收入/转账/借贷”分项金额对账；最后给出本机成品路径和 R星导入预检步骤。不要猜测或编造账户、分类、期初、信用额度、时间或金额，不要上传真实账单到云端，也不要要求我运行不存在的包内命令。我的文件是：<文件名>。
```

- **账单转换边界**：Skill 不提供 `scripts/`、模板、示例或 `self_test.py`。转换 Agent 先用自身工具只读探查，展示并确认列映射，再写一次性脚本、做结构与金额对账，最后交给 R星导入页只读预检；细节见 [format-spec.md](../../skills/rstar-ledger-converter/references/format-spec.md)。

### 纯聊天云端助手

把上面提示词的第一句改成“你无法运行本地脚本，请只按规范输出文本/JSON，并告诉我应在本地运行哪些校验命令”，并且**只使用合成示例或已脱敏内容**。不得要求云端助手假装已经运行过本地校验或转换。

## 第 4 步：准备文件，先用自带模板与合成示例试跑

### 需要准备什么

- **账单转换 Skill**：要转换的本机源文件（CSV/XLSX，或用户描述的外部导出）和用户确认的目标账本信息。不需要也不生成 `rstar-book-context.v1`、映射 JSON 模板或旧图文包；有账户、图片、缺项确认或 v2 高级字段时，按 [format-spec.md](../../skills/rstar-ledger-converter/references/format-spec.md) 选择标准 CSV/XLSX 或 `rstar-ledger-package-v1` ZIP。
- **规则作者 Skill**：自己的手机和真实 App；在本机通过 R星 App 开发者通道常驻采集页面/通知/OCR（`a11y`/`notice`/`ocr`；只有你把「开发者选项」页显示的连接命令贴给 Agent 或明确同意后，Agent 才执行那一次按页面实际端口的一次性本机只读 `adb` 端口转发，其余手机命令一律不做）；`a11y` 深度不够逐页用 `?depth=` 重试，`OCR` 本机不支持就如实说明、不换别的办法硬采；完整 JSON 先存 `work/raw/`，采完立即清理原始临时物和通道缓存并脱敏成最小正例/反例 fixture；每采完一类页面先问你是否收集完整再写该页规则，全部采完前不打包不交测试包；暂未连机时可用粘贴的脱敏文本或 `make_fixture.py` 生成合成样例并标「待真机验证」。

### 先用自带模板与合成示例试跑

账单转换 Skill 不含示例、模板、脚本或 `self_test.py`；请按 [format-spec.md](../../skills/rstar-ledger-converter/references/format-spec.md) 的合成样例，在仓库外或 `target/` 临时目录自行准备合成源文件，再让本机 Agent 按四步流程转换和对账。

规则作者 Skill 先按自身文档用自带模板试跑工具；真实 App 的规则按第 3 步提示词通过 R星开发者通道采集并脱敏后编写。进入解压后的 `rstar-rule-author/`（Windows 用 `py -3 scripts\...`）执行：

```sh
# 规则作者：校验自带合成模板（预期退出码 0，精确输出 {"ok":true,"warnings":[]}）
python3 scripts/validate_rule_pack.py templates/v2-minimal-custom-app.json --lint

# 规则作者：跑完整自测（预期退出码 0）
python3 scripts/self_test.py --root .
```

在仓库根目录里执行规则作者命令时，把开头的 `scripts/` 换成 `skills/rstar-rule-author/scripts/`；本轮教程只给文字步骤与可复制命令，不含截图（截图延后到界面定稿后的单独任务）。

### 会做什么 / 不会做什么

| 会做 | 不会做 |
|---|---|
| 在本机读取你指定的文件，按规范转换、校验、模拟或打包并给出可复现的结果 | 不联网、不自动上传文件、不创建任何账户 |
| 对缺失或不确定的字段列出待确认项，不替你猜 | 不猜测账户、分类、金额或缺失字段，不替代你确认导入 |
| 生成规则包 JSON、标准账单 CSV/XLSX 或统一导入 ZIP | 不收集或保存真实账单、截图、商户、订单号、账户、令牌；规则作者的真机采集只在本机处理、不上传，原始临时物与通道缓存用完即清 |
| 规则作者可用包内 `self_test.py`；账单转换由 Agent 用自身工具校验并按清单对账 | 不修改你的源账单文件，不直接操作 R星记账 App 的账本 |

## 账单转换 Skill（纯文档）怎么用

- **仓库源只有 3 个文本文件**：`VERSION`、Skill 正文源文件（打包后为 `SKILL.md`）、`references/format-spec.md`；发布 ZIP 另含 `LICENSE`、`QUICKSTART.md`、`README.md`、`references/SOURCES.md` 与 `SHA256SUMS`，没有脚本、模板、示例、测试向量或二进制。
- **先选输出**：
  - 纯流水，无图片/账户初始化/高级字段：18 列 `standard-ledger-v1` CSV（或 `账单` 工作表的 XLSX，日期列写文本）。
  - 需要账户、图片，或源缺大类/账户/账户类型：`rstar-ledger-package-v1` ZIP，`manifest.kind="import"`。
  - 有退款、组合、借贷方向、对方金额、到期还款日、手续费含金额、报销原值或 `h1:`：29 列 `standard-ledger-v2`。
- **四步主流程**：
  1. Agent 用自身工具只读探查编码、容器、列名、行数、日期/金额形态和歧义，不回显真实值。
  2. 展示脱敏的列映射、缺失项、转换规则和显式排除行数，请用户确认账户/分类/方向/币种；确认前不交付成品。
  3. 写本机一次性脚本转换，金额用整数分或十进制定点，时间写本地墙上时间；按需组装统一包并写 `conversion` 审计摘要。
  4. 做结构与“支出/收入/转账/借贷”分项金额对账，给出本机成品路径、行数、总分、排除计数和 SHA-256，再让用户在 R星导入页只读预检并确认提交。
- **自检重点**：UTF-8/无 NUL、精确表头与版本标记、合法日期/枚举/定点金额、名称与转账条件、v2 引用关系、ZIP 根白名单/manifest/stats、图片魔数与 SHA-256；`源有效行数 = 输出行数 + 显式排除行数`，四类金额差均为 0 分。
- **统一包便利**：只有 `kind="import"` 才允许缺大类/账户、账户空类型或仅日期等待 App 确认；提交前绝不写 NULL，结构错误仍整单拒绝。不要为新任务生成历史 `photo-package-v1/v2`、`rstar-book-context.v1` 或旧 `rstar-mapping.v1`。
- **规则作者 Skill** 仍按其独立版本、工具与文档发布；账单转换的精简不改变规则作者流程。

## 第 5 步：本地与云端 AI 的隐私差别

| 场景 | 文件在哪 | 会不会出设备 | 建议 |
|---|---|---|---|
| 本地 Agent / 账单转换自身工具 | 只在你指定的本机目录 | 账单转换文档不联网；Agent 是否联网取决于其产品 | 处理真实数据首选；确认助手不会把文件内容发给云端 |
| 规则作者包内脚本 | 只在你指定的本机目录 | 不会；脚本零联网、零第三方依赖，也不调用 adb | 真机采集由用户在本机用 R星 App 开发者通道执行（仅在用户明确同意后执行一次本机只读 adb 端口转发）、脱敏后再写 fixture |
| 能执行本地脚本的 Agent + 云端模型 | 脚本在本机运行，但对话与附件取决于该助手的产品形态 | 你让它读入对话/附件的内容可能按服务商条款上传 | 用合成数据；真实 App 先在本机只读脱敏，未脱敏账单/截图不要发给云端 |
| 纯聊天云端助手 | 对话、粘贴的文本、上传的附件都在云端 | 会按服务商条款记录，可能用于改进服务 | 只用合成示例；不要粘贴真实账单、截图、账户、商户或令牌 |

- 文件内容进入模型上下文前，请先看清助手的隐私设置与条款；真实账单必须由数据主人明确同意并优先脱敏。
- 发布/上传 Skill 包或 GitHub Release 由仓库 owner 授权后执行；普通使用不需要联网上传任何内容。

## 进一步阅读

- [规则包 v2 冻结规范](../rules/v2/rule-pack-v2.md)
- [规则作者编写指南](../../skills/rstar-rule-author/references/v2-authoring-guide.md)
- [规则作者字段速查](../../skills/rstar-rule-author/references/v2-fields-quick-reference.md)
- [规则作者排障](../../skills/rstar-rule-author/references/troubleshooting.md)
- [规则作者 R星开发者通道真机采集速查](../../skills/rstar-rule-author/references/device-sampling-optional.md)
- [标准账单 v1 冻结规范](../import/standard-ledger-v1.md)
- [标准账单 v2 规范](../import/standard-ledger-v2.md)
- [统一账单包 ledger-package-v1 规范](../import/ledger-package-v1.md)
- [账户初始化包 rstar-account-init-v1 规范与接口](../import/rstar-account-init-v1.md)
- [账单转换 Skill 格式速查](../../skills/rstar-ledger-converter/references/format-spec.md)
- [账单转换 Skill 说明](../../skills/rstar-ledger-converter/SKILL.source.md)
- [规则包文档索引](../rules/README.md)
