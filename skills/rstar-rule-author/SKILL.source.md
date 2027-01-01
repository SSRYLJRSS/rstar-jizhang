---
name: rstar-rule-author
description: "按冻结的 rule-pack-v2 规范编写、校验、模拟 R星记账规则包（规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例））.真机采样走 R星 App 开发者通道（仅在用户明确同意后执行一次本机只读 adb 端口转发；a11y/notice/ocr，可调 depth）；完整 JSON 先存本机 work/raw/ 再脱敏成 fixture；只在本机处理、不修改手机或账本、不上传不收集，规则与示例不含个人隐私；离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。Use when authoring or updating a rule pack, checking strict JSON validation errors, simulating a11y/notice/OCR rules with fixtures captured via the Rstar developer channel or synthetic ones, or troubleshooting rule imports and updates."
compatibility: "Python 3.8+ 标准库，零第三方依赖；真机采样走 R星 App 开发者通道（仅在用户明确同意后执行一次本机只读 adb 端口转发；Skill 脚本不调用 adb），不联网、不上传。"
---

# R星规则包作者

本 Skill 按用户自己的手机和真实 App 编写、校验并模拟 R星记账自动记账规则包。只支持当前冻结的
规则包 schema 2（规则包内 `schema: 2`、`minEngine: 2`），不写也不维护旧版规则包。

隐私口径：**本机处理、不收集不上传、规则与示例脱敏无个人数据**。Agent 只在用户本机读取用户自己手机上的
界面、通知或 OCR，临时处理、不改手机、不改账本；写入规则与 fixture 前把真实金额、商户、姓名、账号、
订单号、时间戳换成占位值；采完立刻删除原始临时物与通道缓存。若 Agent 接入云端模型，提醒用户不要把
未脱敏的真实账单或截图直接发给云端。正文本身不含连接命令；只有 `references/device-sampling-optional.md`
在用户明确同意后才列一次性只读转发的细节。

## 六步主流程

### 第 1 步：加载回报与用户自准备

先做三件事：**立刻回复「Skill 已加载成功」**，确认能读到本目录的 `scripts/`、`templates/`、`references/`，
再开始引导；拿到回复前不要先探查环境、不要翻旧会话、不要碰手机。

引导用户**自己在手机上**打开 R星记账「设置 → 通用 → 关于上方『开发者选项』」，开启「真机采样通道」，
确认「无障碍服务」运行中；要采通知再开「持续监测通知」并给通知使用权，要采 OCR 再确认「本机 OCR」可用
（仅 Android 12+ 且 arm64）。需要用户自己打开系统「开发者选项 → USB 调试」并允许电脑时，只用人话引导，
**不要自己动手或代劳**。

正文不提连接命令；只有用户把「开发者选项」页显示的连接命令原样贴给 Agent、或明确同意后，才按页面显示的
实际端口执行**那一条**本机只读端口转发（同会话不再重复问），其余任何手机操作或推送命令一律禁止；细节见
[references/device-sampling-optional.md](references/device-sampling-optional.md)。

### 第 2 步：问目标 App、场景与方式

问用户想定制哪几个软件，**只说软件名即可**，由 Agent 用本机已存信息或用户贴出的包名确认包名与版本，
不经手命令。再逐个 App 问清要覆盖哪些场景（如支付成功、账单详情、转账、红包、收款通知）以及方式：
`a11y`（无障碍读界面）、`notice`（读通知栏）、`ocr`（截图识别），或三种都要；未指定时默认最稳的 `a11y`。
不要问用户「要旧版还是新版」，一律使用 schema 2。

按目标从 4 个模板起步（都在 `templates/`）：

- 任意第三方 App 最小起步：`v2-minimal-custom-app.json`
- 支付宝 + 微信最小起步：`v2-alipay-wechat-minimal.json`
- 支付宝 a11y + 微信 notice / ocr（两 App 三方式，OCR 示例带版本条件，`--lint` 会提示补通用兜底）：`v2-three-modes.json`
- 多版本适配（版本条件 + 通用兜底）：`v2-multi-version.json`

### 第 3 步：常驻采集与样本确认

通道开总开关即**常驻**回环服务，电脑可直接拉取，**不必每次手点悬浮胶囊**；胶囊单击采 a11y、长按采 OCR、
拖动贴边。默认端口 `18765`，被占用会顺延（以「开发者选项」页面的「当前端口」为准）。`/capture` 只接受
`mode=a11y|ocr`，通知走 `/events`（最多 20 条，满了顶掉旧事件，要及时拉）；`GET /latest?depth=N` 在请求
深度大于缓存时会**重采一次**，不是纯读。OCR 返回的 `activity` 可能滞后，不要拿它写 OCR 规则。a11y 采不到
预期文字时逐页试探深度（`?depth=40` 再到 `?depth=64`，节点截断加 `maxNodes=800`）；OCR 不可用就用人话
说明本机不支持，**不要换别的办法硬采**。完整命令、`meta` 字段与错误码见
[references/device-sampling-optional.md](references/device-sampling-optional.md)。

原始 JSON 先原样存到本机 `work/raw/`（不上传），再脱敏成 `.case.json`：真实金额、商户、姓名、账号、
订单号、通知标题/正文、时间戳一律换占位值，保留节点/文本顺序与 OCR 坐标；`a11y` 取脱敏后的
`rstarTexts`（或按节点顺序），`notice` 取事件顶层 `rstarTexts`，`ocr` 取脱敏后的 `lines[]`；
`nowMs`/`hour`/`utcOffsetMs` 改固定合成值并补 `ledgerCurrency: "CNY"`。

**硬闸门**：每采完**一类页面**，先整理脱敏样本清单并问用户「当前页面样本是否已收集完整、还有无遗漏？」，
确认后才写该页规则；**全部页面/App 采完前，既不打包也不交测试包**。用户暂时不想开通道时，可让用户粘贴
脱敏文本，或用 `make_fixture.py` 先生成合成正例/反例（省略 `--text` 用默认合成文本，反例用
`--expect no_match`），交付时标「待真机验证」：

```sh
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-success.a11y.case.json --expect matched
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-reject.a11y.case.json --expect no_match --text 支付失败
```

### 第 4 步：编写与批量校验

从最接近的模板写 `work/pack.v2.json`，只做最小修改；**先查 `references/` 里的配方**（OCR/通知实战配方、
字段速查、排障），**不要翻 `rule_sim.py` 等引擎源码**找语义，也不要自造长说明文档或反复小步编辑。本步只
产 `work/pack.v2.json` 与 `work/fixtures/`，不打包。写规则时守住这些边界：

- 只用冻结字段和 11 个原语族：`when`、`select`、`transform`、`extract`、`map`、`direction`、`time`、
  `ocr`、`validate`、`emit`、`defs`，以及有界的 `branch`；不要发明 `parse`、`regex`、`loop` 等字段。
- 金额用 `{amount}` 这类 `amountCents` 占位符；`emit.empty: true` 时不要写 `amount`。
- `when` 的 v2 原子条件用 `source/op/text`，组合用 `all`/`any`/`none`/`not`；每个 step 的 `as` 绑定
  一个变量，模板只能引用已绑定变量或 `now`，占位符不能带空格。
- `ocr` 规则用 `extract.kind: "standaloneAmount"` 处理独立金额行；非官方 App 的 `notice`/`ocr` 只允许
  精确包名；无版本差异不加 `version`；OCR 手动触发不与自动通知重复。
- 写不出时停下向用户确认需求，不要编造字段或改冻结规范。

写完用一个组合命令同时跑校验与批量模拟（在 Skill 根目录执行）：

```sh
python3 scripts/validate_rule_pack.py work/pack.v2.json --all-errors --lint --human && python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary
```

第一条退出码 `0` 通过、`1` 内容有错、`2` 用法或文件问题；第二条看中文覆盖表，确认每个正例都命中、每个反例
都不命中；失败时按 [references/troubleshooting.md](references/troubleshooting.md) 查 `reasonCode`/`expectPath` 修正。

**进度播报**：Agent 只能在工具调用边界发言，长任务不要静默超过 60–90 秒——每完成 1 个子阶段、或连续
6–8 次工具调用，就播报 1–2 句「现在做到哪一步、下一步做什么、还差什么」。阅读配方与改规则都算在阶段内，
不要为了“看全”而反复 grep 源码。

### 第 5 步：用户自测与清理

全部页面/App 采完并确认后，才在本机生成临时测试包交给用户**自己导入**（Agent 不向手机导入、不替用户
点）。用户按提示自行支付或打开账单页实测，Agent 配合核对规则是否命中与字段是否正确；没命中的回到第 4 步
改规则、重跑组合命令。

确认可用后清理：删掉电脑上的临时测试包与 `work/raw/`；引导用户**在 App 里先删临时测试规则、再删测试
账单**（顺序反了会留下无规则可删的测试账目），然后关闭「真机采样通道」开关并移除端口转发（如已建立）。

### 第 6 步：询问交付形式

清理完显式问用户要哪种交付：① **多 App 合并成一个规则包**；② **公开 HTTPS 订阅链接**（用户自备托管，
Agent 只给整理好的 JSON，**不自动上传**）；③ **按 App 拆分的独立包**。按选择交付时用中文给出规则包位置、
脱敏 fixture 位置、`--summary` 覆盖表，以及仍标「待真机验证」的内容；说明原始采集物已清理、成品不含隐私。
更新订阅时保持 `id` 不变并递增 `version`；导入路径：R星记账 → 自动记账 → 规则管理 → 规则订阅 → `+` →
「从本地文件导入」或「从链接导入」（见 [references/publishing-and-updates.md](references/publishing-and-updates.md)）。

## 防跑偏刹车

用户要的是规则包和可核对的覆盖表，不是维护者流程。以下事情在这个主流程里不要做：

- 不要先跑 `self_test.py`，不要搭 AVD/模拟器，不要拉全量 golden 或冻结向量；
- 不要写百例对比脚本，不要为了“完整”扩张测试矩阵；
- 不要写打包、门禁、同步独立仓库等维护者步骤；
- 不要为了通过检查而删功能、降级校验或放宽冻结规范；
- 不要修改仓库里的冻结规范和测试向量（本 Skill 只读引用）；
- 未获用户明确同意就零连接命令、零手机操作，不点屏、不装 App、不代用户开启权限；
- 不要联网拉取 `official.json`，也不要为了“找语义”反复翻引擎源码；
- 不要自造大段说明文档来回 Edit，只在用户要交付时给覆盖表与位置；
- 不要让长任务连续静默超过 60–90 秒（按第 4 步播报约定）。

## 参考文档

- 编写指南：[references/v2-authoring-guide.md](references/v2-authoring-guide.md)
- 字段速查：[references/v2-fields-quick-reference.md](references/v2-fields-quick-reference.md)
- 排障与错误码：[references/troubleshooting.md](references/troubleshooting.md)
- 发布、更新与分享：[references/publishing-and-updates.md](references/publishing-and-updates.md)
- R星开发者通道真机采集速查：[references/device-sampling-optional.md](references/device-sampling-optional.md)
  （正文不含连接命令；参考文档保留同意后才可用的一次性只读转发细节）

冻结规范正文（仓库内只读）：
[rule-pack-v2.md](../../docs/rules/v2/rule-pack-v2.md)（校验和见同目录 `rule-pack-v2.sha256`）。

## 能力与边界

- 支持来源：用户自己手机上的真实 App 页面/通知/OCR（通过 R星 App 开发者通道本机采集，仅在用户明确同意后执行一次本机只读 adb 端口转发，本机脱敏）+ 用户粘贴的脱敏文本 + 本地合成 fixture。
- 能力：规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例）。
- 限制：本机处理、不收集不上传：仅通过 R星 App 开发者通道本机采集（仅在用户明确同意后执行一次本机只读 adb 端口转发）查看用户手机页面/通知/OCR，不修改手机或账本，采完即清 work/raw/ 原始物与通道缓存；规则与示例脱敏、不含个人隐私：真实金额、商户、账号、订单号、时间戳等一律替换成占位值；脚本零依赖、零联网、不自动安装软件或调用 adb；只接受冻结的 schema 2 字段与内核，不接受旧版规则包；对外发布须仓库 owner 明确请求。

## 维护者

打包、门禁、SkillHub 与独立仓库同步、旧版资产维护见
[docs/maintenance/rule-skill-dev.md](https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/maintenance/rule-skill-dev.md)。
