# 规则包 v2 编写指南

本页帮助规则作者选择、编写、校验、模拟并打包 `schema: 2` 规则包；**规范性语义只以冻结正文**
[rule-pack-v2.md](../../../docs/rules/v2/rule-pack-v2.md)（校验和见同目录
`rule-pack-v2.sha256`）为准。本页和 [v2-fields-quick-reference.md](v2-fields-quick-reference.md)
只做工作流与速查，不新增字段、操作或内核。

v1（`schema: 1`）与 v2（`schema: 2`）并行存在。v1 的规范、示例、向量、模板与 CLI 输出/退出码保持不变；
v2 不使用 v1 的顶层 `extract` 对象或规则内 `extract`/`emit` 模板写法。

## 1. 先选版本与范围

- 新规则要使用变量、步骤、命名内核、OCR 独立金额行、`stop` 三态或页级空草稿时，使用 v2：
  `schema: 2` 且 `minEngine: 2`。`schema: 2` 缺省或小于 2 会报 `min_engine_required`，大于 2 会报
  `min_engine_too_new`。
- 维护已冻结的 v1 规则时，继续按 [rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md) 与该版本的
  样例/教程操作，不把 v1 字节改成 v2。
- v2 的 `apps[].packageNames` 按规范 §9.1 P1 护栏放行全部第三方 App：`a11y` 允许非 canonical 的
  2+ 段前缀，`notice`/`ocr` 的非 canonical 只允许精确包名；仍禁自家包 `com.cxincx.rstar` 及其祖先/子包、
  系统 UI/输入法（如 `com.android.` 前缀或含 `systemui`/`inputmethod`）与吞并 canonical 的前缀
  （如 `com.tencent.`、`com.eg.`）。`com.tencent.mm`、`com.eg.android.AlipayGphone`、`com.unionpay`、
  `com.android.vending` 等合法；示例中的 id、文本、商户、金额、订单号一律使用合成数据。

## 2. v2 的最小结构

可复制 [templates/v2-minimal.json](../templates/v2-minimal.json) 起步，只有 App、scene 和一条 `a11y` 规则：

```json
{
  "schema": 2,
  "id": "template.v2.minimal",
  "name": "规则作者最小模板 v2（合成）",
  "version": 1,
  "minEngine": 2,
  "apps": [
    {
      "packageNames": ["com.eg.android.AlipayGphone"],
      "scenes": [{"id": "template.v2.alipay.pay_success"}],
      "rules": [
        {
          "id": "template.v2.alipay.pay_success.a11y",
          "mode": "a11y",
          "scene": "template.v2.alipay.pay_success",
          "when": {
            "all": [{"source": "a11y.texts", "op": "contains", "text": "支付成功"}]
          },
          "steps": [
            {"op": "extract", "as": "amount", "source": "a11y.texts", "kind": "builtinMoney", "required": true}
          ],
          "emit": {"type": "expense", "amount": "{amount}", "pageKind": "PaySuccess", "sourcePolicy": "default"}
        }
      ]
    }
  ]
}
```

要覆盖更多已冻结特性，可复制 [templates/v2-full-featured.json](../templates/v2-full-featured.json)。
它包含 `defs`、a11y/notice/ocr 三模式、`select`/`transform`/`extract`/`map`/`direction`/`time`/`ocr`/
`validate`/`branch`/`emit`，以及 OCR 的 `extract.kind: "standaloneAmount"`。

## 3. 编写前必须知道的约束

1. **严格 JSON**：继承 v1 的字节/探针、UTF-8、重复键、数字、深度与长度限制；不支持 JSON5、zip/gzip、
   注释、尾逗号或指数记法。未知键会先报 `unsupported_rule_feature`。
2. **白名单是闭合的**：顶层、App、scene、rule、每个 step、`when`、`select.where`、`ocr.pairs[]`、
   `emit`、`defs` 等所有嵌套对象都有固定键集。不要写规范未列出的字段；也不要凭 v1 经验补字段。
3. **类型先于模板**：变量由步骤 `as` 绑定，模板只能引用已声明变量或 `now`。`emit.amount` 只接受
   `amountCents` 占位符（如 `{amount}` 或 `{amountParsed.cents}`），不能把字符串/整数当金额，也不能
   额外拼接 `¥`。`emit.empty: true` 时严禁出现 `amount`。
4. **11 原语族 + 有界 `branch`**：`when`、`select`、`transform`、`extract`、`map`、`direction`、
   `time`、`ocr`、`validate`、`emit`、`defs`（复用）与 `branch`。不要发明 `parse`、`regex`、`loop`
   或 `goto` 等未冻结操作。
5. **`extract.kind: "standaloneAmount"` 只用于 OCR**：`mode` 必须为 `ocr`，`source` 可为
   `array<ocrLine>` 或 `orderedLines`；`params` 只允许 `excludePairs` 与 `contextAnchors`；
   `onMultiple` 只能省略或为 `"reject"`。输出为 `{cents, sign}`；`>1` 命中报
   `MultipleAmounts/extract_ambiguous`，`0` 命中或缺少上下文锚点报 `NoAmount/amount_invalid`。
6. **冻结内核不是可改写表达式**：`builtinMoney`、`notificationAmount`、`categoryFor`、
   `ocrSignedAmount`、`unionpaySplitNode`、`pddSplitPay` 等只能按规范 §7 的参数调用；内部词表与算法
   不在规则里重新拼写。
7. **不可关闭闸门**：空文本、自家 UI、忽略页、通知营销与状态闸门、OCR 列表页/币种/时间等由引擎检查；
   `a11y` 详情页只保留 `Matched` 提交前、覆盖阻断之前的单一后置硬闸门，规则内 `validate` 的 `stop` 先于命中发生，不能通过自定义 `when` 绕过闸门。OCR 规则可把 `ocr:FailedPage` 或省略 `reason` 的 `present`/`absent` 校验放在开头作为版本前探针，仅 `onFail:"continue"` 进入探针。
8. **`stop` 只从 `validate.onFail: "stop"` 进入**：它仅终止同一事件中排在后面的候选；`continue` 只记
   `validation_failed` 并继续。不要用 `emit.empty` 当作 `stop`，也不要用禁用规则制造来源切换。
9. **值引用与 defs**：`valueRef` 只能引用 `defs.values`；`templateRef` 只能引用 `defs.templates`；
   `select.where` 的 `def` 只能引用 `defs.selectors`；引用未定义键是静态 `invalid_json`。
10. **OCR 币种不猜默认值**：`classifyCurrency.template` 必须显式为合法 ISO 或 `null`；不要写规范未列
    的“默认 CNY”。OCR 规则的 `timeFallback` 必须为 `"reject"`。
11. **`intCmp` 同型与动态下标**：`intCmp` 两侧可以是 `int` 或 `amountCents`，但变量对变量时必须同型；
    `select.anchor.at` 可用 `"value:<intPath>"`，其值是 `afterIndex`/`where` 过滤后的序列位置，再叠加
    顶层 `offset`，调用 `defs.selectors` 时在下标点按调用帧校验为 `int`。

## 4. 正确示例：OCR 独立金额行

下面的步骤只使用冻结键；`excludePairs` 排除非主金额行，`contextAnchors` 可使用 `defs.values` 键：

```json
{
  "op": "extract",
  "as": "amountParsed",
  "source": "ocr.lines",
  "kind": "standaloneAmount",
  "params": {
    "excludePairs": [
      {"field": "remark", "labelLine": 4, "valueLines": [5]}
    ],
    "contextAnchors": {"valueRef": "standaloneAnchors"}
  },
  "required": true
}
```

在 `emit` 中用 `{amountParsed.cents}` 输出金额，并通过 `ocr.classifyCurrency` 显式绑定币种，例如：

```json
{
  "type": "expense",
  "amount": "{amountParsed.cents}",
  "currency": "{currency}",
  "time": "{paidTime.epochMs}",
  "timeFallback": "reject",
  "pageKind": "BillDetail",
  "sourcePolicy": "default"
}
```

完整可运行样例见 [templates/v2-full-featured.json](../templates/v2-full-featured.json) 与
[fixtures/v2/full-standalone-amount.case.json](../fixtures/v2/full-standalone-amount.case.json)。

## 5. 常见反例（不要这样写）

| 反例 | 问题 | 正确做法 |
|---|---|---|
| `schema: 2` + `minEngine: 1` | 报 `min_engine_required` | 使用 `minEngine: 2` |
| `"extract": {"amount": {...}}` 放进 v2 规则 | v2 没有 v1 的规则级 `extract` 对象，会先报未知键 | 删除该对象，改用 `steps[]` 中的 `extract` 步骤 |
| `{"op":"extract","kind":"parseAmount"}` | `parseAmount` 不是冻结 `extract.kind` | 从规范 §6.4.1 选择 `builtinMoney`、`dotTwo`、`standaloneAmount` 等已列值 |
| `{"when":{"activityIds":[],"source":"a11y.texts"}}` | 同一条件对象混用 v1/v2 键 | v2 使用原子 `source/op/text` 或组合 `all/any/none/not`；不要混用 |
| `{"emit":{"empty":true,"amount":"{amount}"}}` | `empty:true` 严禁 `amount` | 空草稿只写 `type`、`pageKind`、`sourcePolicy`（以及允许的 hints） |
| a11y 规则使用 `kind:"standaloneAmount"` | 该 kind 仅限 OCR | 放到 `mode:"ocr"` 规则 |
| `classifyCurrency` 只写 `"template": "人民币"` | 只接受 ISO 三位代码或 `null` | 搜索 `ISO_4217_ACTIVE` 后写 `"CNY"` |
| 在 `params` 里写 `regex`/`script`/`priority` | 这些键未冻结 | 只用规范列出的参数；没有等价能力就停下向用户确认，不编造字段 |
| 在 `steps` 中写 `loop`、`parse`、`if` | 未冻结操作 | 使用 `select`/`transform`/`extract`/`branch` 等冻结原语 |

如果现有冻结原语无法表达需求，不要自行添加字段或脚本；记录缺口并向用户/维护者确认，等待新规范/ADR。

## 6. 校验、模拟与自测

以下命令在**解压后的 Skill 根**执行（仓库根运行时把脚本路径换成 `skills/rstar-rule-author/scripts/...`，
并把 `--root .` 保留在仓库根）：

```sh
python3 scripts/validate_rule_pack.py templates/v2-minimal.json --schema 2 --json
python3 scripts/validate_rule_pack.py templates/v2-full-featured.json --schema 2 --json
python3 scripts/simulate_rule_pack.py --pack templates/v2-full-featured.json --fixture fixtures/v2/full-standalone-amount.case.json --json
python3 scripts/self_test.py --root .
python3 scripts/self_test.py --root . --v2
```

Windows 用 `py -3 scripts\...` 与反斜杠路径。`validate_rule_pack.py --schema 2` 退出 0 输出
`{"ok":true}`；加 `--lint` 仍输出 `{"ok":true,"warnings":[]}`（v2 的 lint 警告为空，纯语法/静态检查，
不是运行验收）。`simulate_rule_pack.py` 会按包内 `schema` 自动进入 v2 模拟；fixture 文件中的 `expect`
由 `self_test.py` 严格比对，CLI 只读取 `fixture` 与 `overrides`。

`self_test.py --root .` 默认同时校验 v1 五条输出与 v2 的规范校验和、225 条 validation、202 条 simulate、
两个仓内 v2 示例、两个 Skill 内 v2 模板及两个 v2 fixture；为保持旧教程的逐字节输出，默认不加打印 v2
摘要行。需要查看 v2 摘要时追加 `--v2`，它会额外打印 `rule-pack-v2.md sha256`、`v2-validation`、
`v2-simulate` 三行；两个 v2 示例、两个 v2 模板与两个 v2 fixture 在默认与 `--v2` 下都会严格校验。

打包后 `self_test.py` 会改读包内 `v2/rule-pack-v2.md`、`v2/examples/`、`v2/test-vectors/` 与包内模板/
fixture；两种根都按仓库同一份 225/202 向量与冻结规范校验。打包命令：

```sh
python scripts/package_rule_skill.py --out dist/rstar-rule-author-skill-check.zip
```

只在测试设备/合成数据上工作；不把真实账单、截图、商户、订单号或令牌写入规则或示例。
