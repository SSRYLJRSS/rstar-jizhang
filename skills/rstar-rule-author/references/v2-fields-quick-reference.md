# 规则包 v2 字段速查

本页是 [rule-pack-v2.md](../../../docs/rules/v2/rule-pack-v2.md) 的非规范性速查，只列常用入口与已冻结
名称；遇到类型、互斥、顺序、默认值或运行语义问题，以冻结规范为准。**不要添加本页未列出的字段。**

## 顶层与主干

| 对象 | 固定字段顺序（未列出的键拒绝） |
|---|---|
| 顶层 | `schema → id → name → version → minEngine → defs → apps → updateUrl → checkUpdateUrl → author → supportUri` |
| `defs` | `tables → values → selectors → templates` |
| `apps[]` | `packageNames → scenes → rules → name` |
| `scenes[]` | `id → name → nameEn → aliases` |
| `rules[]` | `id → name → mode → scene → version → when → steps → emit → examples` |
| `emit` | `type → amount → currency → time → timeFallback → merchant → note → accountFrom → accountTo → orderId → categoryHint → pageKind → sourcePolicy → empty → fallbacks` |

- `schema` 必须为 `2`，`minEngine` 必须为 `2`；`mode` ∈ `a11y | notice | ocr`。
- `apps[].packageNames` 通过规范 §9.1 P1 护栏：`a11y` 允许非 canonical 的 2+ 段前缀，`notice`/`ocr`
  的非 canonical 仅允许精确包名；仍禁自家包、系统 UI/输入法前缀与吞并 canonical 的前缀。每包去重后
  最多 100 个唯一 spec。
- 顶层 `id` 不可用官方保留 id `rstar.official`（官方包由发布流程生成）。

## Source 与值的类型

| `source` | 运行值 |
|---|---|
| `a11y.texts` | `array<string>` |
| `a11y.activity` | `string \| missing` |
| `a11y.extraActivities` | `array<string>`（仅 `a11y`，动态上限 256） |
| `a11y.package` | `string` |
| `notice.texts` / `notice.title` / `notice.body` | `array<string>` / `string \| missing` / `string \| missing` |
| `ocr.lines` / `ocr.rows` | `array<ocrLine>` / `array<array<int>>` |
| `value:<path>` | 已绑定变量的编译期类型 |
| `defValues:<key>` | `defs.values.<key>` 的标量/数组类型 |
| `literal` | 仅 `transform`/`extract`/`map` 显式字面量 |
| `now` / `event.hour` / `event.utcOffsetMs` | `int` / `int \| missing` / `int` |

基础值类型：`string`、`int`、`amountCents`（整数分）、`bool`、`array<T>`、`record{...}`、`missing`；
不使用浮点。模板占位符只有 `{path}` 与 `{path?}`（`{now}` 可用，`{now?}` 非法）；路径只允许
`ident(.field|[index])*`，不支持表达式、函数调用或嵌套花括号。

## 步骤（`steps[]`）

| `op` | 必填/关键字段 | 作用 |
|---|---|---|
| `select` | `op → as → source → where → anchor → offset → afterIndex → afterIndexMissing → matchedIndex → take → occurrence → require → sort → onMissing → required` | 数组选择/过滤/锚点/索引选择；`take` 与 `occurrence` 互斥 |
| `transform` | `op → as → source → value → ops → matchedIndex → onMissing → required` | 有界清洗/切片；`ops` 使用下方列表 |
| `extract` | `op → as → source → kind → params → onMultiple → onMissing → required` | 调用冻结内核；`kind` 使用下方列表 |
| `map` | `op → as → source → value → table → byHour → byHourMode → trim → onMissing → required` | 顺序表/小时映射 |
| `direction` | `op → as → strategy → target → source → tokens → skipLabels → skipValuesOfLabels → skipNodes → conflict → onMissing → default` | 方向：`sign / tokenScan / fixed / page / ocr` |
| `time` | `op → as → source → kind → labels → fallback → stale → onMissing → required` | 时间：`epochMs / v1DateTime / builtinPage / englishOcrTime / now` |
| `ocr` | `op → as → action → template → lines → pairs → ref → terminal` | OCR 动作：`orderLines / classifyCurrency / sameRowRight / nextLineBelow / continuation` |
| `validate` | `op → checks → onFail → reason` | `checks` 1..32；`onFail` 为 `continue`（缺省）或 `stop` |
| `branch` | `op → when → then → else` | 有界分支；`then`/`else` 可用 `emit` 步骤 |
| `emit` | `op → emit` | 仅 `branch` 内提前产出；其余规则用规则级 `emit` |

### `extract.kind`（冻结名称）

`int`、`decimal`、`digits`、`between`、`orderId`、`ocrOrderId`、`ocrContinuation`、`bareCents`、`dotTwo`、
`builtinMoney`、`notificationAmount`、`extractNumber`、`toCents`、`ocrSignedAmount`、`standaloneAmount`、
`groupTotal`、`merchantGuess`、`packetSender`、`unionpaySplitNode`、`pddSplitPay`、`categoryFor`。

- `standaloneAmount`：仅 `mode:"ocr"`；`source` 为 `ocr.lines` 或 `orderedLines`；`params` 只允许
  `excludePairs`、`contextAnchors`；`onMultiple` 省略或 `"reject"`；输出 `record{cents,sign}` 或 `missing`。
- `builtinMoney`：输入 `array<string>`；参数 `priorityLabels`、`amountLabels`、`orderHints`、`payContext`、
  `maxAbsCents` 可选。
- `categoryFor`：`params.kind` ∈ `expense | income | transfer | borrow`；可选 `hour`、`incoming`。
- `groupTotal`：`params.marker` 必填；`pddSplitPay`：`params.labelIndex` 必填。

### `transform.ops[]`（冻结名称）

`trim`、`trimAscii`、`stripPrefix`、`stripSuffix`、`removeLiteral`、`removeChars`、`replace`、`split`、
`slice`、`sliceFromNode`、`afterAnyKey`、`truncateBefore`、`join`、`normalizeWidth`、`dropTrailing`、
`asciiLower`、`asciiUpper`。

### `when` 原子操作（冻结名称）

文本匹配：`exact`、`contains`、`prefix`、`suffix`、`absentExact`、`absentContains`、`absentPrefix`、
`token`、`tokenGuarded`；集合/存在：`in`、`notIn`、`notPrefix`、`notContains`、`count`、`first`、`nth`、
`unique`；值比较：`intCmp`、`valueEq`。组合根只允许 `all`、`any`、`none`、`not`（`not` 只能单独成对象）。
`intCmp.left` 为 `int | amountCents`，`right` 为整数常量或同型变量（变量混型报 `right`）。
`select.anchor.at` 还允许 `"value:<intPath>"`，引用 `afterIndex`/`where` 过滤后序列的位置并叠加顶层
`offset`；`defs.selectors` 在调用点按调用帧校验为 `int`。OCR 开头的连续 `present`/`absent` 校验在
`onFail:"continue"` 且 `reason` 省略或为 `ocr:FailedPage` 时先于版本检查执行。

## `validate.checks[]` 与 `emit` 要点

`validate.checks[]` 的 `kind`：`required`、`equals`、`allSame`、`unique`、`countEq`、`min`、`max`、
`present`、`absent`、`match`。OCR 的 `reason` 可使用 6 个诊断令牌：`ocr:FailedPage`、
`ocr:MultipleAmounts`、`ocr:NoAmount`、`ocr:NoTime`、`ocr:CurrencyAmbiguous`、`ocr:DirectionAmbiguous`。

- `emit.type` 只能是 `expense | income | transfer` 字面量；`amount` 非空草稿必填且只能是一个
  `amountCents` 占位符；`empty: true` 时禁止 `amount`。
- `emit.currency` 仅 OCR 读取；OCR 规则省略时必须有且仅有一个 `ocr.classifyCurrency` 绑定，且其
  `template` 显式为 ISO 三位代码或 `null`。
- `emit.timeFallback` 为 `now | reject`，OCR 规则必须是 `reject`；`pageKind` 为 `PaySuccess |
  ReceiveSuccess | TransferSuccess | BillDetail | Unknown`。
- `emit.sourcePolicy` 只允许 `default | redPacketIn | redPacketOut`；后两者仅在官方包的指定微信红包
  规则上合法，非官方包只能写 `default`。
- `fallbacks` 只允许 `merchant → note → accountFrom → accountTo → orderId → categoryHint`，每项是
  变量路径字符串数组。

## 高频 OCR 与通知实战配方（速查）

配方全部落在冻结键内；写规则前先查这里与 [v2-authoring-guide.md](v2-authoring-guide.md) §6，**不要翻
`rule_sim.py` 等引擎源码**找语义。

| 场景 | 冻结键/原语 | 要点 |
|---|---|---|
| 顶栏噪声前缀（`く账单详情`） | `select.where: {op: "contains", text: "..."}` | `select.anchor.label` 只对 `text.trim()` 做**行首前缀匹配**（OCR 源 `find_label_occurrence`，ASCII 标签不区分大小写；a11y/notice 源整行等于标签或首次出现子串），锚不到时改 `contains` 或反向锚点 |
| 标题在金额上方 | `select.anchor.label.dir: "nextNonEmpty"` / `"prev"` | `dir` 枚举 `next` / `prev` / `nextNonEmpty`；`prev` 基准位置 `p - 1`（不含标签自身），`nextNonEmpty` 取标签后首个非空行；`offset` 可微调 |
| 同行右侧小字 / 取左侧商户 | `ocr` 步 `action: "sameRowRight"` / `select.anchor.ocr: "sameRowRight"` | 同一几何行中 `left >= label.right - lh` 的文字；可由 `￥` 前缀锚点再 `dir: "prev"` 取左侧商户 |
| 「支付成功」大金额避广告券 | `select.anchor.ocr: "nextLineBelow"` / `ocr` 步 `action: "nextLineBelow"` | 从标签下一几何行找 `top >= label.top + lh/2` 的行，按重叠/中心差打分；比同行右侧更稳，避开同行噪声 |
| 行序 | `ocr.rows`（`array<array<int>>`）/ `ocr` 步 `action: "orderLines"` | `ocr.rows` 由坐标先聚几何行、行内按 `(left, top, index)` 左到右排序；`ocr.lines` 保持原下标 |
| OCR 独立金额行 | `extract.kind: "standaloneAmount"` + `direction.strategy: "ocr"` | 仅 `mode: "ocr"`，`params` 只允许 `excludePairs`/`contextAnchors`，`onMultiple` 省略或 `"reject"`；`>1` 命中报 `MultipleAmounts/extract_ambiguous`，`0` 命中报 `NoAmount/amount_invalid`（不写 OCR 槽位为 `extract_missing`）；`direction.strategy` 枚举含 `ocr` |
| 截片段再转分 | `extract.kind: "between"` → `"toCents"` | `between` 参数 `startsAfter`/`endsBefore` 可选 `string`，`trim` 为 `"ascii"|"unicode"|"none"`；金额比较用 `amountCents`，不写浮点 |
| 吞空格日期 | `time.kind: "builtinPage"` | 支持 `YYYY-MM-DD`/`YYYY/MM/DD`/`YYYY年M月D日` + 可选秒；`YYYY-MM-DDHH:MM:SS` 合并行也能解析，按 `utcOffsetMs` 算本地时间；OCR 规则 `emit.timeFallback` 必须 `reject` |
| 版本差异 | 规则 `version` 可省 | 无版本差异不加 `version`，避免未知版本 `version_not_matched`；需要时配通用兜底（见 [v2-multi-version 模板](../templates/v2-multi-version.json)） |
| 手动 OCR 与自动通知 | 不重复建规则 | 同一笔已有 `notice` 规则命中就不再叠 `ocr` 规则；OCR 返回的 `activity` 可能滞后，不要写进 OCR `when` |
| 通知金额 / 状态 | `extract.kind: "notificationAmount"`；`when` 用 `contains` 收紧 | 状态词（支付成功/已支付/扣款成功）先收紧；`notification_gate` 的 `NOTIF_DENY_STATUS` 28 词属硬闸门，**不能靠 `when` 绕过**：其中仅「转入」在命中 `NOTIF_RECEIVE_STRONG`（已成功收款/收款成功/收款到账）时定向豁免，其余 27 词任何情况绝不豁免，且命中强收款词时营销词也一并豁免（详见 [troubleshooting.md](troubleshooting.md)） |
| 默认账户 | `emit.accountFrom`/`accountTo` 留空 | 不猜账户名，交 App 处理 |

## 常见错误码速查

| 错误码 | 常见原因 |
|---|---|
| `unsupported_rule_feature` | 对象出现未冻结键（首先按输入文档序扫描） |
| `min_engine_required` | `schema: 2` 但缺 `minEngine` 或 `< 2` |
| `min_engine_too_new` | `minEngine > 2` |
| `unsupported_schema` | `schema` 不是 2（包括旧版 `schema: 1`） |
| `invalid_scene` | rule 引用了未声明或跨 App 的 scene |
| `too_many_rules` | 规则/App 数量超静态上限 |
| `invalid_json` | 类型、固定字段顺序、互斥、未知枚举值或跨字段约束失败 |

静态校验成功不等于运行一定命中；继续用合成 fixture 运行 `simulate_rule_pack.py --batch --check-expect --summary`。
维护者可用 `self_test.py --root .` 检查规范、纯 v2 向量与模板/fixture 自测（通过输出 `PASS`）。
