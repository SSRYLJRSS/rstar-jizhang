# 规则包 v2 编写指南

本页帮助规则作者选择、编写、校验、模拟并交付 `schema: 2` 规则包；**规范性语义只以冻结正文**
[rule-pack-v2.md](../../../docs/rules/v2/rule-pack-v2.md)（校验和见同目录 `rule-pack-v2.sha256`）为准。
本页和 [v2-fields-quick-reference.md](v2-fields-quick-reference.md) 只做工作流与速查，不新增字段、操作或内核。

规则包只支持 schema 2（`schema: 2` 且 `minEngine: 2`）。不要写旧版顶层 `extract` 对象或规则内
`extract`/`emit` 模板写法；遇到与冻结规范不一致的旧写法，按 v2 结构重写。

## 1. 先定范围

- 先确认三件事：App 包名、页面/场景、方式（`a11y` / `notice` / `ocr`）。一次只做最小可用范围。
- `schema: 2` 缺省或小于 2 的 `minEngine` 会报 `min_engine_required`，大于 2 会报 `min_engine_too_new`。
- `apps[].packageNames` 按规范 §9.1 P1 护栏放行第三方 App：`a11y` 允许非 canonical 的二段及以上前缀，
  `notice`/`ocr` 的非 canonical 只允许精确包名；仍禁自家包 `com.cxincx.rstar` 及其祖先/子包、系统 UI/输入法
  （如 `com.android.` 前缀或含 `systemui`/`inputmethod`）与吞并 canonical 的前缀（如 `com.tencent.`、
  `com.eg.`）。`com.tencent.mm`、`com.eg.android.AlipayGphone`、`com.unionpay`、`com.android.vending` 合法。
- 示例中的 id、文本、商户、金额、订单号一律使用合成数据。

## 2. 从模板起步

Skill 自带 4 个纯 v2 模板，复制最接近的一个为 `work/pack.v2.json` 后修改：

- [templates/v2-minimal-custom-app.json](../templates/v2-minimal-custom-app.json)：任意第三方 App 最小 a11y 起步；
- [templates/v2-alipay-wechat-minimal.json](../templates/v2-alipay-wechat-minimal.json)：支付宝 + 微信最小起步；
- [templates/v2-three-modes.json](../templates/v2-three-modes.json)：同包覆盖 `a11y`/`notice`/`ocr` 三种方式；
- [templates/v2-multi-version.json](../templates/v2-multi-version.json)：版本条件与通用兜底规则。

最小结构示意（完整可校验版本以模板为准）：

```json
{
  "schema": 2,
  "id": "template.v2.custom",
  "name": "示例规则包",
  "version": 1,
  "minEngine": 2,
  "apps": [
    {
      "packageNames": ["com.example.pay"],
      "name": "示例支付",
      "scenes": [{"id": "pay_success", "name": "支付成功"}],
      "rules": [
        {
          "id": "pay_success.a11y",
          "mode": "a11y",
          "scene": "pay_success",
          "when": {"all": [{"source": "a11y.texts", "op": "contains", "text": "支付成功"}]},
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

## 3. 编写前必须知道的约束

1. **严格 JSON**：UTF-8、无重复键、无注释、无尾逗号、无指数记法；深度、字符串字节数与集合长度有上限。
   未知键会先报 `unsupported_rule_feature`。
2. **白名单是闭合的**：顶层、App、scene、rule、每个 step、`when`、`select.where`、`ocr.pairs[]`、
   `emit`、`defs` 等所有嵌套对象都有固定键集。不要写规范未列出的字段，也不要凭旧版经验补字段。
3. **类型先于模板**：变量由步骤 `as` 绑定，模板只能引用已声明变量或 `now`。`emit.amount` 只接受
   `amountCents` 占位符（如 `{amount}` 或 `{amountParsed.cents}`），不能把字符串/整数当金额，也不能
   额外拼接 `¥`。`emit.empty: true` 时严禁出现 `amount`。
4. **11 原语族 + 有界 `branch`**：`when`、`select`、`transform`、`extract`、`map`、`direction`、
   `time`、`ocr`、`validate`、`emit`、`defs`（复用）与 `branch`。不要发明 `parse`、`regex`、`loop`
   或 `goto` 等未冻结操作。
5. **`extract.kind: "standaloneAmount"` 只用于 OCR**：`mode` 必须为 `ocr`，`source` 可为
   `ocr.lines` 或 `orderedLines`；`params` 只允许 `excludePairs` 与 `contextAnchors`；
   `onMultiple` 只能省略或为 `"reject"`。输出为 `{cents, sign}`；`>1` 命中报
   `MultipleAmounts/extract_ambiguous`，`0` 命中或缺少上下文锚点报 `NoAmount/amount_invalid`。
6. **冻结内核不是可改写表达式**：`builtinMoney`、`notificationAmount`、`categoryFor`、
   `ocrSignedAmount`、`unionpaySplitNode`、`pddSplitPay` 等只能按规范 §7 的参数调用；内部词表与算法
   不在规则里重新拼写。
7. **不可关闭闸门**：空文本、自家 UI、忽略页、通知营销与状态闸门、OCR 列表页/币种/时间等由引擎检查；
   `a11y` 详情页只保留 `Matched` 提交前、覆盖阻断之前的单一后置硬闸门，规则内 `validate` 的 `stop` 先于
   命中发生，不能通过自定义 `when` 绕过闸门。OCR 规则可把 `ocr:FailedPage` 或省略 `reason` 的
   `present`/`absent` 校验放在开头作为版本前探针，仅 `onFail:"continue"` 进入探针。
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

完整可运行样例见 [templates/v2-three-modes.json](../templates/v2-three-modes.json) 与
[fixtures/v2/full-standalone-amount.case.json](../fixtures/v2/full-standalone-amount.case.json)。

## 5. 常见反例（不要这样写）

| 反例 | 问题 | 正确做法 |
|---|---|---|
| `schema: 2` + `minEngine: 1` | 报 `min_engine_required` | 使用 `minEngine: 2` |
| 规则里写顶层 `extract` 对象 | v2 没有规则级 `extract` 对象，会先报未知键 | 删除该对象，改用 `steps[]` 中的 `extract` 步骤 |
| `{"op":"extract","kind":"parseAmount"}` | `parseAmount` 不是冻结 `extract.kind` | 从规范 §6.4.1 选择 `builtinMoney`、`dotTwo`、`standaloneAmount` 等已列值 |
| `{"when":{"activityIds":[],"source":"a11y.texts"}}` | 同一条件对象混用两套条件键 | 组合用 `all`/`any`/`none`/`not`；原子条件用 `source/op/text` |
| `{"emit":{"empty":true,"amount":"{amount}"}}` | `empty:true` 严禁 `amount` | 空草稿只写 `type`、`pageKind`、`sourcePolicy`（以及允许的 hints） |
| a11y 规则使用 `kind:"standaloneAmount"` | 该 kind 仅限 OCR | 放到 `mode:"ocr"` 规则 |
| `classifyCurrency` 只写 `"template": "人民币"` | 只接受 ISO 三位代码或 `null` | 搜索 `ISO_4217_ACTIVE` 后写 `"CNY"` |
| 在 `params` 里写 `regex`/`script`/`priority` | 这些键未冻结 | 只用规范列出的参数；没有等价能力就停下向用户确认，不编造字段 |
| 在 `steps` 中写 `loop`、`parse`、`if` | 未冻结操作 | 使用 `select`/`transform`/`extract`/`branch` 等冻结原语 |

如果现有冻结原语无法表达需求，不要自行添加字段或脚本；记录缺口并向用户确认。

## 6. 高频 OCR 与通知实战配方

写规则前先查本节与 [v2-fields-quick-reference.md](v2-fields-quick-reference.md)，**不要翻 `rule_sim.py`
等引擎源码**找语义；配方都落在冻结键内，超出这些原语就停下向用户确认。

**先对照页面结构选锚点**（字段快照与冻结公式见 [v2-fields-quick-reference.md](v2-fields-quick-reference.md)）：

1. **`select.anchor.label` 只做行首前缀匹配**：OCR 源按 `find_label_occurrence` 对 `text.trim()` 做前缀
   匹配（标签全 ASCII 时不区分大小写），a11y/notice 源要求整行等于标签或首次出现子串。顶栏噪声前缀
   （如 `く账单详情`）会让 `label` 锚不到，改用 `where: {op: "contains", text: "账单详情"}` 或反向锚点。
2. **`ocr.rows` 先聚行再行内按 `left` 左到右**：几何行由坐标聚出（同行判定看垂直重叠/中心差），同行多
   文字块排序后取用。标题在金额上方时用 `select.anchor.label` 的 `dir: "prev"`（基准位置 `p - 1`，
   不含标签自身）可取到上一行的标题；同行右侧小字（如右侧换算金额、右侧状态）要取左侧商户时，用
   `ocr: sameRowRight` 锚点（返回同一几何行中 `left >= label.right - lh` 的文字）配合 `￥` 前缀的
   `dir: "prev"` 取左侧商户；「支付成功」页的大金额离成功文案可能隔着广告券/提示行，用
   `ocr: nextLineBelow` 取标签正下方一行，避开同行/上方噪声。
3. **`standaloneAmount` + `direction: ocr`**：OCR 独立金额行用 `extract.kind: "standaloneAmount"`
   （仅 `mode: "ocr"`，`onMultiple` 只能省略或 `"reject"`），方向用 `direction.strategy: "ocr"`；
   需要从文字里截取片段时用 `extract.kind: "between"`（`params` 的 `startsAfter` / `endsBefore` 可选，
   `trim` 用 `"ascii"|"unicode"|"none"`），再交给 `extract.kind: "toCents"` 转分。金额比较用
   `amountCents` 整数，不要写浮点或 `¥` 拼接。
4. **`time.kind: "builtinPage"` 支持吞空格日期**：`YYYY-MM-DD`、`YYYY/MM/DD`、`YYYY年M月D日` 后面可以
   紧跟时分秒，`YYYY-MM-DDHH:MM:SS` 这种 OCR 合并行也能解析（`labels` 缺省取 `支付时间/交易时间/...`）。
   时间仍由 `utcOffsetMs` 按本机时区算出，`emit.timeFallback` 在 OCR 规则里必须是 `"reject"`。
5. **无版本差异不加 `version`**：除非页面确实因版本不同而结构变化，否则不给规则加 `version` 限制，避免
   未知版本落到 `version_not_matched`；需要时再按 [v2-multi-version 模板](../templates/v2-multi-version.json)
   配通用兜底。**OCR 手动触发不与自动通知重复**：同一笔若已有 `notice` 规则命中，就不要再叠一条 `ocr`
   规则；OCR 返回的 `activity` 可能滞后，不要用它写 OCR 的 `when`。默认账户留空交 App 处理，不猜账户名。

**通知（notice）配方**：`notice.texts` 是通知标题+正文拼接，`notice.title` / `notice.body` 分别取标题与
正文；金额用 `extract.kind: "notificationAmount"`（已覆盖 `¥`/`元`/千分位等常见形态），状态词先在 `when`
里用 `contains` 收紧（如「支付成功」「已支付」「扣款成功」），再到 `emit.pageKind` 指定 `PaySuccess` 等。
`notification_gate` 是引擎硬闸门：命中拒绝词或营销词会直接判 `notification_gate`，**不能靠 `when` 绕过**。
`NOTIF_DENY_STATUS` 共 28 词
（「退款 / 退回 / 待支付 / 待付款 / 未支付 / 支付失败 / 付款失败 / 交易失败 / 交易关闭 / 订单已关闭 /
已取消 / 验证码 / 物流 / 派送 / 签收 / 发货 / 账单提醒 / 还款 / 提现 / 转出 / 取出 / 充值 / 转入 / 提额 /
额度 / 报告 / 收益 / 先用后付」）：其中**仅「转入」在命中 `NOTIF_RECEIVE_STRONG`（「已成功收款 / 收款成功 /
收款到账」）时定向豁免**，其余 27 词在任何情况下绝不豁免（即使同时命中强收款词也照常拒绝）。命中强收款词
（或正向支出词）时营销词（优惠券/红包/立减/满减/抽奖/积分…，共 7 词）也一并豁免；否则营销词直接判
`notification_gate`。强收款词不含「入账」「的收入」，理财/基金自动转入（如含「已入账」）、余额宝/零钱通
转入、零钱提现等仍会被拦；支付宝收款通知正文「已转入余额 会员海报免费领>>」因命中「已成功收款」可正常
过闸并命中 `notice` 规则。详见 [troubleshooting.md](troubleshooting.md)。

## 7. 校验与模拟

以下命令在**解压后的 Skill 根**执行（仓库根运行时把脚本路径换成 `skills/rstar-rule-author/scripts/...`，
命令参数不变）：

```sh
python3 scripts/validate_rule_pack.py work/pack.v2.json --all-errors --lint --human
python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary
```

`validate_rule_pack.py` 通过时退出 `0`；`--human` 输出中文，`--lint` 只给提醒不改变退出码，
`--all-errors` 一次列出最多 50 条独立错误。`--schema` 选项已移除，传入会退出 `2`。
`simulate_rule_pack.py --batch` 输出中文覆盖表，正反例与 `expect` 不一致时退出 `1`；`--json` 与
`--summary` 互斥。排障时读 `cases[].result.reasonCode` 与 `cases[].expectPath`（见
[troubleshooting.md](troubleshooting.md)）。

真机采集通过 R星 App 开发者通道本机进行，**仅在用户明确同意后**执行一次本机只读 adb 端口转发（本机处理、
不上传、不收集），采完清理 `work/raw/` 原始临时物与通道缓存；规则与示例脱敏，不把真实账单、截图、商户、
订单号、账户或令牌写入规则、示例或对话。
