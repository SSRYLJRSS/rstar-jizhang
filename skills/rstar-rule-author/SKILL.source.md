---
name: rstar-rule-author
description: "按冻结的 rule-pack-v2 规范编写、校验、模拟 R星记账规则包（规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例））。仅使用测试设备与合成数据，不接触真实账单、截图或令牌；离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。Use when authoring or updating a rule pack, checking strict JSON validation errors, simulating a11y/notice/OCR rules with synthetic fixtures, or troubleshooting rule imports and updates."
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；可选真机采样由用户在终端只读执行 adb（Skill 脚本不调用）。"
---

# R星规则包作者

本 Skill 帮你为任意第三方 App 编写、校验并模拟 R星记账自动记账规则包。只支持当前冻结的
规则包 schema 2（规则包内 `schema: 2`、`minEngine: 2`），不写也不维护旧版规则包。

只用合成数据：不接触真实账单、截图、商户、账户、订单号、令牌或个人路径。规则里的应用名、
场景名、示例文本都用合成值。

## 四步主流程

### 第 1 步：定范围（最多问 3 个问题）

只问必要的三件事，然后直接开始：

1. 哪个 App（包名，如 `com.example.pay`）；
2. 哪个页面或场景（如支付成功、账单详情）；
3. 用哪种方式（`a11y` 无障碍文本、`notice` 通知、`ocr` 截图识别）。

不要问用户“要旧版还是新版”，一律使用 schema 2。若用户没说，默认先做最稳的 `a11y`。

按目标从 4 个模板起步（都在 `templates/`，只使用合成数据）：

- 任意第三方 App 最小起步：`v2-minimal-custom-app.json`
- 支付宝 + 微信最小起步：`v2-alipay-wechat-minimal.json`
- 支付宝 a11y + 微信 notice / ocr（两 App 三方式，OCR 示例带 `8.0.` 版本条件，`--lint` 会提示补通用兜底）：`v2-three-modes.json`
- 多版本适配（版本条件 + 通用兜底）：`v2-multi-version.json`

### 第 2 步：收最小样本

优先让用户粘贴脱敏或合成的页面文本、通知文本、OCR 文本行；不要索要真实截图或账单。
没有样本时，按第 1 步选定的方式用 `make_fixture.py` 分别生成正例与反例（两条命令各写一个文件）：
省略 `--text` 时用该方式的默认合成文本，反例用 `--expect no_match` 配一段不会命中的文本。下面是 `a11y` 示例：

```sh
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-success.a11y.case.json --expect matched
python3 scripts/make_fixture.py --mode a11y --package com.example.pay --out work/fixtures/pay-reject.a11y.case.json --expect no_match --text 支付失败
```

选 `notice`/`ocr` 时把 `--mode` 换成对应方式，并让规则/样本的文本与该方式的默认文本或 `--text` 一致；
需要一个规则包同时覆盖三种方式时从 `templates/v2-three-modes.json` 起步（支付宝 a11y + 微信 notice/ocr），
样本的包名、文本按该模板的 `when`/`examples` 生成。

造出来的样例是合成推测，不是真机结论：交付时把尚未在真机确认的样本与规则标成
「待真机验证」。可选真机只读采样见 `references/device-sampling-optional.md`，不在主流程里。

### 第 3 步：写规则并跑两条命令

复制一个最接近的模板为 `work/pack.v2.json`，只做最小修改。基本骨架：

```json
{
  "schema": 2,
  "id": "your.pack.id",
  "name": "你的规则包名称",
  "version": 1,
  "minEngine": 2,
  "apps": [
    {
      "packageNames": ["com.example.pay"],
      "name": "示例应用",
      "scenes": [{"id": "pay_success", "name": "支付成功"}],
      "rules": [
        {
          "id": "pay.success.a11y",
          "mode": "a11y",
          "scene": "pay_success",
          "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "支付成功"}]},
          "steps": [
            {"op": "extract", "as": "amount", "source": "a11y.texts", "kind": "builtinMoney", "required": true}
          ],
          "emit": {"type": "expense", "amount": "{amount}", "pageKind": "PaySuccess", "sourcePolicy": "default"},
          "examples": [{"name": "合成示例", "texts": ["支付成功", "¥12.34"]}]
        }
      ]
    }
  ]
}
```

写规则时守住这些边界：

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

第一条看校验是否通过、有哪些提醒（退出码 `0` 通过，`1` 内容有错，`2` 用法或文件问题）；
第二条看中文覆盖表，确认每个正例都命中、每个反例都不命中。按提示修正，直到两条都符合预期。

### 第 4 步：人话交付

交付时只给用户能直接用的结果：

1. 规则包文件位置（如 `work/pack.v2.json`）与所有合成样例位置；
2. 中文覆盖表（直接贴第二条命令的 `--summary` 输出）：应用 / 方式 / 场景 / 正例 / 反例 / 结果；
3. App 导入路径：打开 R星记账 → 自动记账 → 规则管理 → 规则订阅 → 右上角 `+` → 导入本地文件，
   选择生成的 JSON；
4. 明确写出哪些内容还是「待真机验证」，以及真机上应该核对什么。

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
- 发布与更新：[references/publishing-and-updates.md](references/publishing-and-updates.md)
- 可选真机只读采样：[references/device-sampling-optional.md](references/device-sampling-optional.md)

冻结规范正文（仓库内只读）：
[rule-pack-v2.md](../../docs/rules/v2/rule-pack-v2.md)（校验和见同目录 `rule-pack-v2.sha256`）。

## 能力与边界

- 支持来源：用户粘贴的脱敏或合成文本 + 本地合成 fixture（可选测试设备只读采样由用户终端执行；Skill 脚本不调用 adb）。
- 能力：规则包 schema 2 严格 JSON 校验、--all-errors 多错收集、--human 中文错误与 --lint 静态提示；a11y/notice/ocr 合成 fixture 模拟（--batch 批量、--summary 中文覆盖表、--check-expect 期望核对）；make_fixture.py 生成最小合成样本（a11y/notice/ocr，可用 --expect 指定正例或反例）。
- 限制：只用测试设备与合成数据，不接触真实账单、截图、令牌或真实订单号；零依赖、零联网、不自动安装软件或调用 adb；只接受冻结的 schema 2 字段与内核，不接受旧版规则包；对外发布须仓库 owner 明确请求。

## 维护者

打包、门禁、SkillHub 与独立仓库同步、旧版资产维护见
[docs/maintenance/rule-skill-dev.md](https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/maintenance/rule-skill-dev.md)。
