---
name: rstar-rule-author
description: "按冻结的 rule-pack-v2 规范编写、校验、模拟 R星记账规则包（规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例））。可用本机 adb 只读采集用户手机上真实 App 的 a11y/notice/ocr 页面信息，在本机脱敏后写入 fixture；只读、不修改手机或账本、不上传不收集，规则与示例不含个人隐私；离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。Use when authoring or updating a rule pack, checking strict JSON validation errors, simulating a11y/notice/OCR rules with fixtures captured read-only via adb or synthetic ones, or troubleshooting rule imports and updates."
compatibility: "Python 3.8+ 标准库，零第三方依赖；真机采样由用户在本机终端用 adb 只读执行（Skill 脚本不调用 adb），不联网、不上传。"
---

# R星规则包作者

本 Skill 按用户自己的手机和真实 App 编写、校验并模拟 R星记账自动记账规则包。只支持当前冻结的
规则包 schema 2（规则包内 `schema: 2`、`minEngine: 2`），不写也不维护旧版规则包。

隐私口径：**本机只读、不收集不上传、规则与示例脱敏无个人数据**。Agent 只在用户本机用 `adb` 只读
查看用户自己手机上的界面、通知或截图，临时处理、不改手机、不改账本；写入规则与 fixture 前把真实
金额、商户、姓名、账号、订单号换成占位值；采完立刻删原始临时物。若 Agent 接入云端模型，提醒用户
不要把未脱敏的真实账单或截图直接发给云端。

## 六步主流程

### 第 1 步：导入 Skill

用户把 R星规则作者的 GitHub 地址交给本地 Agent，说「导入这个 skill，我要定制自动记账规则」。
确认 Agent 能读取本 Skill 目录（`SKILL.md` 与它引用的 `scripts/`、`templates/`），再进入下一步。

### 第 2 步：新手连机准备

用三句话带用户连上手机，然后在本机终端运行 `adb devices` 确认状态是 `device`：

1. 用数据线把手机连到电脑；
2. 手机打开「开发者选项 → USB 调试」；
3. 手机弹出的授权窗口点「允许」。

`adb devices` 出现 `device` 就够用，无需 Root、无需模拟器、无需装测试 App；显示 `unauthorized`
让用户重新确认弹窗，看不到设备就检查数据线和驱动。

### 第 3 步：问目标 App，自动识别包名

问用户想定制哪几个软件，**只说软件名即可**。Agent 优先查常见 App 的已知包名，或用
`adb shell pm list packages` 匹配；仍不确定时让用户在自己的手机上打开该 App，Agent 只读查当前
前台包名并记录版本：

```sh
adb shell dumpsys activity activities | grep mResumedActivity
adb shell dumpsys window | grep mCurrentFocus
adb shell dumpsys package <包名>
```

前两条任一条能读到前台包名即可（取组件名里 `/` 前的包名，Windows 把 `grep` 换成 `findstr`）；
`dumpsys package` 记下 `versionName` / `versionCode` 供规则的版本条件参考。

### 第 4 步：问页面场景与方式

逐个 App 问清要覆盖哪些场景（如支付成功、账单详情、转账、红包、收款通知），以及选哪种方式：
`a11y`（无障碍读界面）、`notice`（读通知栏）、`ocr`（截图识别），或三种都要。用户没指定时
默认先做最稳的 `a11y`。不要问用户「要旧版还是新版」，一律使用 schema 2。

按目标从 4 个模板起步（都在 `templates/`）：

- 任意第三方 App 最小起步：`v2-minimal-custom-app.json`
- 支付宝 + 微信最小起步：`v2-alipay-wechat-minimal.json`
- 支付宝 a11y + 微信 notice / ocr（两 App 三方式，OCR 示例带版本条件，`--lint` 会提示补通用兜底）：`v2-three-modes.json`
- 多版本适配（版本条件 + 通用兜底）：`v2-multi-version.json`

### 第 5 步：引导真机操作并只读采集

按场景让用户在自己手机上打开对应页面或触发一条通知，Agent 用 `adb` 只读拉取最小信息，本机处理、
不上传：

```sh
# a11y：读当前页面的节点文字与顺序
adb shell uiautomator dump /sdcard/rstar-ui.xml
adb pull /sdcard/rstar-ui.xml work/raw/ui.xml

# notice：只筛目标 <包名> 的通知标题与正文
adb shell dumpsys notification --noredact

# ocr：本地看文字与坐标，整理成 OCR 行
adb exec-out screencap -p > work/raw/screen.png
```

采完立刻清理：`adb shell rm -f /sdcard/rstar-ui.xml`，并删除本地 `work/raw/` 下的 XML、通知文本
与截图。把结构里的真实金额、商户、姓名、账号、订单号、时间戳换成占位值（如 `¥12.34`、
`示例商户`）后，写入本地测试 fixture（正例 + 反例）。

连机、PowerShell 的重定向写法与更多细节见
[references/device-sampling-optional.md](references/device-sampling-optional.md)。

**可选退路**：用户暂时没连手机或不想打开真实 App 时，可让用户粘贴脱敏文本，或用 `make_fixture.py`
先生成合成正例/反例（省略 `--text` 用默认合成文本，反例用 `--expect no_match`），交付时标「待真机验证」：

```sh
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-success.a11y.case.json --expect matched
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-reject.a11y.case.json --expect no_match --text 支付失败
```

选 `notice`/`ocr` 时把 `--mode` 换成对应方式，并让规则与样本的文本与该方式的默认文本或 `--text`
一致；需要一个规则包同时覆盖三种方式时从 `templates/v2-three-modes.json` 起步。

### 第 6 步：写规则、两条命令校验、人话交付与分享

从最接近的模板写 `work/pack.v2.json`，只做最小修改。写规则时守住这些边界：

- 只用冻结字段和 11 个原语族：`when`、`select`、`transform`、`extract`、`map`、`direction`、`time`、
  `ocr`、`validate`、`emit`、`defs`，以及有界的 `branch`。不要发明 `parse`、`regex`、`loop` 等字段。
- 金额用 `{amount}` 这类 `amountCents` 占位符；`emit.empty: true` 时不要写 `amount`。
- `when` 的 v2 原子条件用 `source/op/text`，组合用 `all`/`any`/`none`/`not`。
- 每个 `steps` 里的 `as` 绑定一个变量；模板只能引用已绑定变量或 `now`，占位符不能带空格。
- `ocr` 规则用 `extract.kind: "standaloneAmount"` 处理独立金额行；非官方 App 的 `notice`/`ocr`
  只允许精确包名。
- 写不出时停下向用户确认需求，不要编造字段或改冻结规范。

改完立刻跑这两条命令（都在 Skill 根目录执行）：

```sh
python3 scripts/validate_rule_pack.py work/pack.v2.json --all-errors --lint --human
python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary
```

第一条看校验是否通过、有哪些提醒（退出码 `0` 通过，`1` 内容有错，`2` 用法或文件问题）；第二条看中文
覆盖表，确认每个正例都命中、每个反例都不命中。按提示修正，直到两条都符合预期。

交付时用中文只给用户能直接用的结果：

1. 规则包文件位置（如 `work/pack.v2.json`）与脱敏后的 fixture 位置；
2. 中文覆盖表（直接贴 `--summary` 输出）：应用 / 方式 / 场景 / 正例 / 反例 / 结果；
3. 三种使用与分享方式：
   - **自己导入**：R星记账 → 自动记账 → 规则管理 → 规则订阅 → `+` → **从本地文件导入**，选择生成的 JSON；
   - **发文件分享**：把 `pack.v2.json` 直接发给别人，对方同样「从本地文件导入」；
   - **订阅源分享**：把 JSON 上传到公开 HTTPS 直链（如 GitHub Raw / 静态托管），对方选「**从链接导入**」
     填 `https://...`；后续更新保持 `id` 不变并递增 `version`；
4. 标出哪些内容还是「待真机验证」，以及真机上应该核对什么；说明原始采集物已清理、成品不含个人隐私。

## 防跑偏刹车

用户要的是规则包和可核对的覆盖表，不是维护者流程。以下事情在这个主流程里不要做：

- 不要先跑 `self_test.py`，不要搭 AVD/模拟器，不要拉全量 golden 或冻结向量；
- 不要写百例对比脚本，不要为了“完整”扩张测试矩阵；
- 不要写打包、门禁、同步独立仓库等维护者步骤；
- 不要为了通过检查而删功能、降级校验或放宽冻结规范；
- 不要修改仓库里的冻结规范和测试向量（本 Skill 只读引用）。

## 参考文档

- 编写指南：[references/v2-authoring-guide.md](references/v2-authoring-guide.md)
- 字段速查：[references/v2-fields-quick-reference.md](references/v2-fields-quick-reference.md)
- 排障与错误码：[references/troubleshooting.md](references/troubleshooting.md)
- 发布、更新与分享：[references/publishing-and-updates.md](references/publishing-and-updates.md)
- 真机 adb 只读采集速查：[references/device-sampling-optional.md](references/device-sampling-optional.md)

冻结规范正文（仓库内只读）：
[rule-pack-v2.md](../../docs/rules/v2/rule-pack-v2.md)（校验和见同目录 `rule-pack-v2.sha256`）。

## 能力与边界

- 支持来源：用户自己手机上的真实 App 页面/通知/截图（本机 adb 只读采集并在本机脱敏）+ 用户粘贴的脱敏文本 + 本地合成 fixture。
- 能力：规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例）。
- 限制：本机只读、不收集不上传：adb 只读查看用户手机页面/通知/截图，不修改手机或账本，采完即清原始临时物；规则与示例脱敏、不含个人隐私：真实金额、商户、账号、订单号、时间戳等一律替换成占位值；脚本零依赖、零联网、不自动安装软件或调用 adb；只接受冻结的 schema 2 字段与内核，不接受旧版规则包；对外发布须仓库 owner 明确请求。

## 维护者

打包、门禁、SkillHub 与独立仓库同步、旧版资产维护见
[docs/maintenance/rule-skill-dev.md](https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/maintenance/rule-skill-dev.md)。
