# 规则包 v2 规范（冻结）

rule-pack: v2 frozen (checksum in rule-pack-v2.sha256)

本文件是 R星记账规则包 v2（`schema: 2`、`minEngine: 2`）的冻结规范正文，也是规则作者、Rust 运行时、Dart 最小封套解析器、Python 校验器/模拟器与共享测试向量的唯一事实源。配套决策见 [ADR-0102](../../adr/ADR-0102-rule-pack-v2.md)（V2-S 最难题分支验证结论已并入 ADR 与本文）。

规范变更须新 ADR（必要时新 `schema` 版本），不得原地改写已冻结语义。修改本文件字节须同步更新同目录 `rule-pack-v2.sha256`（格式：`<64 位小写 hex>  rule-pack-v2.md`，仅 LF 行尾）。本规范不含任何真实账单、商户、截图、凭据或个人数据。

> 进度边界声明：截至 V2-0 定稿，官方 v2 规则源（`rules-source/official-v2.json`）与 38/38 等价审计尚未实施（归属 V2-4），本文件只冻结契约与语义，**不声称 38/38 已完成实测等价**。

---

## 1. 适用范围

- **App 单轨**：App 只编译和运行本规范的 `schema: 2` 规则包；`schema` 缺失或非数学整数 → `invalid_json@schema`，`schema` 为 `1`、`0`、`3` 等其它整数 → `unsupported_schema@schema`。历史 v1 文件只为仓库冻结审计保留，不构成 App 导入兼容承诺（[ADR-0108](../../adr/ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)）。
- **版本字段**：`schema == 2` 后，`minEngine` 缺省或 `< 2` → `min_engine_required`；`minEngine > 2` → `min_engine_too_new`；`minEngine == 2` → 编译为 v2。
- **单轨官方源（r3）**：官方托管规则源只维护 `rules-feed/v2/**`（4 条 v2 URL、Release tag `rules-feed-v2`、`kRulesFeedConsentVersion = 1`、无迁移 API、官方归档仅接受 `schema == 2` 且 `minEngine == 2`），详见 §11。
- **Dart 边界**：Dart 侧仅做 schema2 最小封套解析（严格 JSON、大小、顶层字段顺序、`id`/`version`/`schema`/`minEngine` 及目录展示所需的 `apps`/`scenes`/`rules` 元数据），不复制完整 v2 静态校验表；语义编译以 Rust `compile_v2_pack` 为权威。导入/更新写盘前必须通过 Rust 校验，拒绝不半存。

---

## 2. 严格 JSON 共享层与通用规则

完整继承 v1 §2 与 §3.1，全部按字节与显式栈迭代实现：

1. **字节与探针顺序**：
   - 原始字节 > `1,048,576`（1 MiB）→ `file_too_large`（wrapper ≤ 2 MiB，内嵌 `pack` 仍 ≤ 1 MiB；`official.check.json` ≤ 64 KiB）。
   - gzip `1F 8B` 或 zip `50 4B 03 04` → `zip_unsupported`。
   - 非法 UTF-8 → `invalid_utf8`。仅允许文件开头单个 BOM（`EF BB BF`），其它位置 BOM → `invalid_json`。
   - 字符串感知 JSON5 探针（`//`、`/*`、单引号、无引号键、尾逗号）→ `json5_unsupported`。
   - 严格 JSON（RFC 8259 收紧）：拒绝 `NaN`/`Infinity`、重复键（按解码后键判）、孤立代理、指数记法、`+` 前缀、前导零（`01`/`-01`）、`.5`、`1.`、未转义控制字符、尾垃圾；顶层必须是对象。
2. **容器与值限额**：对象成员数 ≤ 2000、数组元素数 ≤ 2000；解码字符串（键与值）UTF-8 字节 ≤ 4096；容器深度 ≤ 32（根容器为第 1 层）；数字 token ≤ 64 字节；`-0` = `0`，`1.0` = `1`；bool≠int；`null` 不可替代可选字段缺省（**唯一例外**：OCR 步骤 `ocr.template` 在 `action == "classifyCurrency"` 时允许显式 `null` 表示无模板回退，见 §8.1）。
3. **控制字符与空白**：解码字符串中出现 C0（`U+0000–U+001F`）或 `U+007F–U+009F` → `invalid_json`。JSON token 间空白仅限 `0x20`/`0x09`/`0x0A`/`0x0D`。
4. **两套冻结 trim 集合**：
   - `trimAscii`：`{U+0009, U+000A, U+000B, U+000C, U+000D, U+0020}`（与 v1 一致，不 trim `U+3000`）。
   - `trim`（Unicode 冻结集合）：`U+0009–U+000D`、`U+0020`、`U+0085`、`U+00A0`、`U+1680`、`U+2000–U+200A`、`U+2028`、`U+2029`、`U+202F`、`U+205F`、`U+3000`。
   - 不做 NFC/NFKC；大小写折叠仅限 ASCII（`A–Z` ↔ `a–z`）。
5. **未知键与首错顺序**：**顶层先校验 `schema == 2`，再按输入文档顺序扫描顶层未知键**；非法 schema 即使同时含未知键也报 `unsupported_schema@schema`。通过后，按顶层固定字段顺序校验并短路。**全部嵌套对象**（见 §3.6）保持先按输入文档顺序扫描未知键 → `unsupported_rule_feature`，再按固定顺序校验；数组按元素顺序短路；最后做跨字段关系（scene 未声明/跨 App → `invalid_scene`；包内重复 rule id → `invalid_json`；App > 50 或总规则 > 200 → `too_many_rules`）。
   - **顶层 `minEngine` 顺序**：`schema` 通过后仍按 `id → name → version → minEngine → ...` 短路。因此 `schema == 2` 缺省 `minEngine` 或 `< 2` 在 `minEngine` 位置报 `min_engine_required`（前提是其前 `schema`/`id`/`name`/`version` 均合法）。

---

## 3. 结构、全对象白名单、固定字段顺序与静态限额

### 3.1 顶层与主干对象固定字段顺序

- 顶层：`schema → id → name → version → minEngine → defs → apps → updateUrl → checkUpdateUrl → author → supportUri`
- `defs`：`tables → values → selectors → templates`
- `apps[]`：`packageNames → scenes → rules → name`
- `scenes[]`：`id → name → nameEn → aliases`
- `rules[]`：`id → name → mode → scene → version → when → steps → emit → examples`
- `version`：`names → codes → excludeCodes`（同 v1 §3.6：`names` 内 `prefix → any`；`codes` 内 `min → max → any`）
- `steps[]`：按 `op` 各自固定字段顺序（见 §3.6 与 §6）
- `emit`：`type → amount → currency → time → timeFallback → merchant → note → accountFrom → accountTo → orderId → categoryHint → pageKind → sourcePolicy → empty → fallbacks`
- `examples[]`：`name → texts`

### 3.2 顶层字段

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `schema` | 是 | 整数 `2` | 其它整数 → `unsupported_schema`；非整数 → `invalid_json` |
| `id` | 是 | 字符串 `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`，精确不 trim | 包公共 id；官方保留 id 为 `rstar.official` |
| `name` | 是 | 字符串，`trimAscii` 后 1..200 标量 | 展示名，不截断 |
| `version` | 是 | 整数 `0..4294967295`（u32） | 官方 v2 包从 `2` 起；更新要求严格前进 |
| `minEngine` | 是 | 非负整数（i64） | 缺省或 `< 2` → `min_engine_required`；`> 2` → `min_engine_too_new`；须为 `2` |
| `defs` | 否 | 对象，键仅 `tables`/`values`/`selectors`/`templates` | 复用 DAG（§6.11）；省略等同空对象 |
| `apps` | 是 | 数组 1..50 个对象 | `> 50` → `too_many_rules`；总规则数 1..200；空数组 → `invalid_json` |
| `updateUrl` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | 协议/host 留给更新流程 |
| `checkUpdateUrl` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | 官方包固定相对 `"official.check.json"` |
| `author` | 否 | 字符串，`trimAscii` 后 1..100 标量 | 展示元数据 |
| `supportUri` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | UI 仅允许 `https://` 可点 |

### 3.3 `apps[]`、全 App 与 P1 包名护栏

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `packageNames` | 是 | 数组 1..20 个唯一字符串 | 每项须通过 §9.1 P1 护栏并按本 App 声明规则模式检查；非法项或模式不允许 → `invalid_json`。同一 pack 跨 App 去重后的唯一 spec 最多 100 个，超限 → `invalid_json@apps` |
| `scenes` | 是 | 数组 1..100 个对象 | 同 v1 §3.4；`id` 整包唯一（`[A-Za-z0-9_.:-]{1,128}`）；引用未声明/跨 App → `invalid_scene` |
| `rules` | 是 | 数组 1..200 个对象，非空 | 总规则数 1..200，第 201 条 → `too_many_rules` |
| `name` | 否 | 字符串，`trimAscii` 后 1..200 标量 | 展示名 |

### 3.4 `rules[]`

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `id` | 是 | 字符串 `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`，精确不 trim | 整包唯一，重复 → `invalid_json` |
| `name` | 否 | 字符串，`trimAscii` 后 1..200 标量 | 展示名 |
| `mode` | 是 | 枚举 `"a11y"` / `"notice"` / `"ocr"` | 单规则单模式 |
| `scene` | 是 | 合法 scene id | 必须是同 App 已声明 scene（否则 `invalid_scene`） |
| `version` | 否 | 对象（同 v1 §3.6） | 省略=`none` 组；不可为 `null` 或 `{}` |
| `when` | 是 | 对象（可为空 `{}`） | 条件树（§6.1） |
| `steps` | 否 | 数组 0..192 个步骤对象（含 `branch` 展开计数） | 省略等同 `[]`；超限 → `invalid_json`（子码 `step_limit_exceeded`） |
| `emit` | 是 | 对象（§6.10） | 输出契约；`empty: true` 为页级空草稿 |
| `examples` | 否 | 数组 0..5 个对象（同 v1 §3.5） | 仅文档与自测，不参与运行 |

### 3.5 上限与运行预算（含 V2-S 调整）

| 类别 | 上限 | 超限行为 |
|---|---|---|
| 包字节 / App / 规则 / 场景 | ≤ 1 MiB / ≤ 50 / ≤ 200 / ≤ 100 | `file_too_large` / `too_many_rules` / `invalid_json` |
| JSON 对象·数组 / 字符串 / 深度 / 数字 token | ≤ 2000 / ≤ 4096 UTF-8 B / ≤ 32 / ≤ 64 B | `invalid_json` |
| `defs.tables`/`values`/`selectors`/`templates` | 每类 ≤ 200，四类合计 ≤ 400 | `invalid_json` |
| `defs` 单表项数 / 键值长度 / DAG 深度 | ≤ 256 项 / ≤ 128 标量 / 深度 ≤ 8（无环） | `invalid_json` |
| 规则 `steps`（含 `branch` 展开后总数） | **≤ 192**（V2-S 由 64 上调） | `invalid_json` |
| `branch` 嵌套深度 / 单规则总 `branch` 节点 | 深度 ≤ 4 / 总数 ≤ 16 | `invalid_json` |
| 选择器（`when` 内选择器 + `select` 步） | **≤ 64 / 规则**（V2-S 由 32 上调） | `invalid_json` |
| `select` `take:"all"` 结果数 / `occurrence` | ≤ 256 / `1..64` | `budget_exceeded` / `invalid_json` |
| `transform` 单步 `ops` / `replace` 对数 | ≤ 16 操作 / ≤ 32 对 | `invalid_json` |
| 标量中间值 / 输出值长度 | ≤ 4096 Unicode 标量 | `value_too_long`（不截断） |
| `validate` 单规则 `checks` | ≤ 32 | `invalid_json` |
| 载荷输入（引擎既有） | a11y ≤ 1024 节点 / OCR ≤ 256 行 / notice ≤ 128 KiB | 引擎层既有处理，不放大 |
| `a11y.extraActivities` / `standaloneAmount` 参数上限（ADR-0103） | 动态 `extraActivities` ≤ 256；`excludePairs` ≤ 64；`contextAnchors` ≤ 256（单条 1..=128 标量） | `extraActivities > 256` 仅对引用该 source 的 v2 `a11y` 规则返回 `budget_exceeded`（其它规则不受影响）；其余静态 `invalid_json` |
| 运行工作单位预算 | **10,000 / 规则、100,000 / 包 / 事件、500,000 / 每事件所有包** | `budget_exceeded`（fail-closed） |

工作单位计数规则：每次节点/行扫描、表项比较、`transform` 单字符操作、内核段处理计 1 单位；规则超限只拒该规则；包级超限跳过该包余下规则并记一次诊断；全局超限停止余下包求值并记一次诊断。所有算法为线性或 `O(n log n)`（OCR ≤ 256 行），无正则、无回溯、无递归。注：静态只读配置数组上限为 ≤ 2000 项，与运行期动态 `array<T>` 上限 ≤ 256 项并存。

### 3.6 全嵌套对象允许键与固定字段顺序表

除 §3.1 主干对象外，以下全部嵌套对象同样执行「先文档序扫未知键 → `unsupported_rule_feature`，再按固定顺序校验并短路首错」：

| 对象 | 允许键与固定顺序 | 必填/互斥说明 |
|---|---|---|
| `defs.tables.<k>` | `match → asciiCaseInsensitive → entries → fallback` | `match`（枚举 `exact\|contains\|prefix\|suffix\|token`）、`entries`（`[[k, v]...]`）必填；`asciiCaseInsensitive` 缺省 `false`；`fallback` 缺省 `"empty"`（枚举 `"keep"\|"empty"` 或字面量字符串，见 §6.5） |
| `defs.selectors.<k>` | `source → where → anchor → offset → afterIndex → afterIndexMissing → take → occurrence → require → sort → onMissing` | **禁止** `op`/`as`/`matchedIndex`/`required`；至少含 `where` 或 `anchor` 之一 |
| `when`（兼容条件根） | `activityIds → excludeActivityIds → all → any → none → pageKind` | 原子 `{ "text": str }` 或 `{ "pair": { "label": str, "value"?: str } }` |
| `when`（v2 组合根） | `all → any → none → not` | `all`/`any`/`none` 可并存（隐式 AND）；`not` 与 `all`/`any`/`none` 及原子键互斥 |
| `when`（v2 原子） | 按 `op` 见 §6.1.2 原子键表 | 禁止与 `all`/`any`/`none`/`not` 同对象并存 |
| `in`/`notIn` `values` 对象（ADR-0103） | `valueRef` / `source`（互斥单键） | 未知键先报 `unsupported_rule_feature`；空对象或双键报 `invalid_json`；`source` 仅限 `"a11y.extraActivities"`（且仅 `mode=="a11y"`） |
| `select` step | `op → as → source → where → anchor → offset → afterIndex → afterIndexMissing → matchedIndex → take → occurrence → require → sort → onMissing → required` | `op`、`as`、`source` 必填；`take` 与 `occurrence` 互斥；`take:"all"` 与 `matchedIndex` 互斥；`anchor.offset` 与顶层 `offset` 互斥（并存 → `invalid_json`） |
| `select.where`（def 引用） | `def` | 单键；值必须为 `defs.selectors` 中已定义键 |
| `select.where`（内核匹配器） | `kind` | 单键；值限 `dotTwo` / `bareCents` / `unionpayMixedNode`（见 §6.2） |
| `select.anchor`（label 型） | `label → dir → offset` | `label`、`dir` 必填；`dir` 枚举 `next|prev|nextNonEmpty`；`offset` 可选 `i32` |
| `select.anchor`（index 型） | `at` | 单键；非负整数 `0..1023`、`"last"` 或 `"value:<intPath>"`；变量形式在 `defs.selectors` 定义期仅校验路径语法，在调用点按调用帧校验为 `int`（见 §6.2、ADR-0104） |
| `select.anchor`（OCR 型） | `ocr → ref → terminal` | `ocr`、`ref` 必填；`ocr` 枚举 `sameRowRight|nextLineBelow|continuation`（公式见 §8.3）；`terminal` 仅 `continuation` 允许（元素级 Cond，须省略 `source`，见 §8.3） |
| `transform` step | `op → as → source → value → ops → matchedIndex → onMissing → required` | `op`、`as`、`source`、`ops` 必填；`value` 仅 `source=="literal"` 必填；`matchedIndex` 仅 `ops` 含 `sliceFromNode` 时允许 |
| `transform.ops[]` | 按 `op` 见 §6.3.1 操作键表 | 每项必须含 `op` |
| `extract` step | `op → as → source → kind → params → onMultiple → onMissing → required` | `op`、`as`、`source`、`kind` 必填；`params` 按 `kind` 见 §6.4.1 |
| `extract.params`（`standaloneAmount`，ADR-0103） | `excludePairs → contextAnchors` | 均可选；`excludePairs` 为 `ocr.pairs[]` 数组（≤ 64 项）；`contextAnchors` 为 `array<string>` 或 `{ "valueRef": "<key>" }`（0..=256 项，单条 1..=128 标量；对象含未知键报 `unsupported_rule_feature`，`{}`、非字符串 `valueRef` 或未定义/非字符串数组键均报 `invalid_json` 于 `...params.contextAnchors.valueRef`，解析后超 256 报 `...params.contextAnchors`，单条空/超长报 `...params.contextAnchors[i]`） |
| `map` step | `op → as → source → value → table → byHour → byHourMode → trim → onMissing → required` | `op`、`as` 必填；`table` 与 `byHour` 至少其一；`table` 存在时 `source` 必填，仅 `byHour` 时 `source` 可省略（缺省 `"event.hour"`） |
| `map.table`（内联） | `match → asciiCaseInsensitive → entries → fallback` | 同 `defs.tables.<k>` |
| `map.byHour[]` | `from → to → value` | 三键均必填；`0 <= from <= to <= 23` 且互不重叠 |
| `direction` step | `op → as → strategy → target → source → tokens → skipLabels → skipValuesOfLabels → skipNodes → conflict → onMissing → default` | `op`、`as`、`strategy` 必填；`source` 与各参数按 `strategy` 见 §6.0/§6.6（已移除不可达字段 `precedence`） |
| `direction.tokens` | `expense → income → transfer` | 值为 `defs.tables` 键名或字符串数组（≤ 256） |
| `time` step | `op → as → source → kind → labels → fallback → stale → onMissing → required` | `op`、`as`、`source`、`kind` 必填；`labels` 可选 `array<string>` 或 `{ "valueRef": "<key>" }` |
| `time.stale` | `maxAgeMs → onStale → onlyIfTimePresent` | `maxAgeMs` 必填非负整数；`onStale` 枚举 `reject|clear`（缺省 `reject`） |
| `ocr` step | `op → as → action → template → lines → pairs → ref → terminal` | `op`、`as`、`action` 必填；仅 `mode=="ocr"`；`pairs` 仅 `classifyCurrency` 允许（见 §6.8） |
| `ocr.pairs[]` | `field → labelLine → valueLines` | 三键必填；用于 `ocr.classifyCurrency.pairs` 与 `extract.params.excludePairs`（`standaloneAmount`）；`field` ∈ `"amount"\|"merchant"\|"remark"\|"status"\|"account"\|"time"\|"orderId"`；`labelLine` 为 `int` 或 `"value:<intPath>"`；`valueLines` 为 `array<int>`、`"value:<intArrayPath>"` 或单值 `"value:<intPath>"`（视为单元素数组） |
| `validate` step | `op → checks → onFail → reason` | `op`、`checks` 必填；`checks` 1..32 项 |
| `validate.checks[]` | 按 `kind` 见 §6.9.1 检查键表 | 每项必须含 `kind` |
| `equals.right`（引用包装） | `ref` | 单键；值为 §4.4 变量路径（不加 `value:` 前缀） |
| `branch` step | `op → when → then → else` | `op`、`when`、`then` 必填；`else` 可选 |
| `emit` step | `op → emit` | 双键必填（仅允许在 `branch` 的 `then`/`else` 内使用） |
| `emit.fallbacks` | `merchant → note → accountFrom → accountTo → orderId → categoryHint` | 每项为字符串数组（元素为 §4.4 变量路径） |
| `valueRef` 包装对象 | `valueRef` | 单键；值必须为 `defs.values` 中已定义键（§6.11） |
| `templateRef` 包装对象 | `templateRef` | 单键；值必须为 `defs.templates` 中已定义键（§6.11） |
| `examples[]` | `name → texts` | `texts` 必填 1..50 项 |

---

## 4. 类型系统、变量作用域与模板文法

### 4.1 值类型

v2 运行期所有绑定变量与字面量严格归入以下 7 种基础类型（禁浮点；OCR 几何结构使用 `record` 组合表达，不增第 8 种类型）：

| 类型 | 表示与约束 | 序列化（进模板时） |
|---|---|---|
| `string` | Unicode 标量串，≤ 4096 标量 | 原样输出（不做 trim） |
| `int` | checked `i64`（索引、计数、毫秒、小时） | 十进制（`-0` 归一为 `0`） |
| `amountCents` | checked `i64` 分（符号仅表示方向，入库取 `.abs()`） | 固定两位小数 `X.XX`（保留负号，如 `-1235` → `"-12.35"`，`5` → `"0.05"`） |
| `bool` | `true` / `false` | 不允许直接插值进文本模板（静态 `invalid_json`） |
| `array<T>` | 同构数组，长度 ≤ 256（输入视图 `a11y.texts` ≤ 1024、`ocr.lines` ≤ 256） | 不允许直接插值进文本模板，须用下标 `[i]` |
| `record{...}` | 具名字段记录（见下） | 不允许直接插值整条记录，须访问字段 `.field` |
| `missing` | 缺失值 | `{var}` 触发模板失败；`{var?}` 展开为 `""` |

**固定内置记录形状**：
- `ocrLine`: `record{ text: string, left: int, top: int, right: int, bottom: int, confPermille: int }`
- `orderedLines`: `record{ lines: array<ocrLine>, rows: array<array<int>>, order: array<int>, rowOf: array<int> }`
- `ocrSignedAmount`: `record{ cents: amountCents, sign: string }`（`sign` ∈ `"plus"|"minus"|"none"`；`extract.kind: "standaloneAmount"` 同样产出该记录类型或 `missing`，ADR-0103）
- `groupTotal`: `record{ count: int, amountCents: amountCents }`
- `timeValue`: `record{ epochMs: int, hour: int }`
- `unionpayState`: `record{ kind: string, account: string|missing, account2: string|missing, remark: string|missing, shop: string|missing, amount: amountCents|missing, found: bool }`
- `pddSplitPay`: `record{ multi: bool, account: string|missing }`

### 4.2 变量作用域与同名后写覆盖

- 每个步骤通过 `as: "<name>"`（正则 `^[a-z][A-Za-z0-9_]{0,63}$`）绑定变量到当前规则帧；禁止保留名 `now`、`true`、`false`、`null`。
- **允许同名 `as` 后写覆盖**（V2-S 确认，支撑拼多多 `充值金额`/`提现金额` 与云闪付标签金额后写）：后执行的步骤写入同名 `as` 时替换旧绑定；若新值为 `missing` 且步骤显式 `onMissing: "keep"`，则保留旧绑定；默认 `onMissing: "empty"` 会把绑定覆盖为 `missing`。
- **`required` 与 `onMissing` 优先级**：静态禁止 `required: true` 同时写 `onMissing: "empty"` 或 `"keep"`（→ `invalid_json`）；`required: true` 单独出现时等价 `onMissing: "reject"`；`required: false` 或省略时按 `onMissing`（默认 `"empty"`）执行。
- `branch` 内写入的绑定在 `branch` 结束后可见于后续步骤（单规则扁平帧）。
- 引用未曾声明的变量或类型不兼容 → 静态 `invalid_json`。
- 特殊只读上下文变量：`now`（`int`，事件 `nowMs`）、`event.hour`（`int|missing`，来自 `PageInput.hour`）、`event.utcOffsetMs`（`int`，来自 `PageInput.utc_offset_ms`）。

### 4.3 `emit.amount` 单位铁律

- `emit.amount` **只接受 `amountCents` 类型占位符**（如 `"{amount}"`、`"{totals[0].amountCents}"`、`"{amountParsed.cents}"`、`"{splitState.amount}"`），**禁止**把已为分的值再次交给 `parse`/`builtinMoney`/`decimal`，也禁止多余字面拼接（如 `"¥{amount}"`）或指向 `string`/`int` → 静态 `invalid_json`。
- **`emit.empty: true` 时严禁出现 `emit.amount`**（静态 `invalid_json`，字段 `emit.amount`），见 §6.10。
- 运行期入库要求 `amountCents != 0`：若 `== 0` 或 `missing` → `amount_invalid`（非 `empty` 分支）；最终草稿金额取 checked `.abs()`（`i64::MIN` 溢出 → `number_overflow`）。

### 4.4 模板文法（EBNF）

```ebnf
template    = { literal | placeholder } ;
literal     = ? 任意不含 '{' 与 '}' 的 Unicode 标量串 ? ;
placeholder = "{" path [ "?" ] "}" ;
path        = ident { "." ident | "[" index "]" } ;
ident       = [a-z] { [A-Za-z0-9_] } ;   (* 长度 1..64 *)
index       = "0" | [1-9] { [0-9] } ;    (* 非负十进制整数，0..255，禁止前导零/空格/负号 *)
```

- 整体模板长度 1..512 Unicode 标量；不支持转义花括号、不支持嵌套花括号、花括号内禁空白。
- `{now}` 始终合法，`{now?}` 静态拒绝（`invalid_json`）。
- 路径解析语义：
  - 根标识符必须是当前规则已声明变量或 `now`。
  - `.field` 要求左侧编译期类型为含 `field` 的 `record`；否则静态 `invalid_json`。
  - `[i]` 要求左侧为 `array<T>`；运行期若数组长度 `<= i`（越界）则结果为 `missing`（无 `?` → `template_failed`；有 `?` → `""`）。
  - 任意中间节点为 `missing` → 整条占位符求值为 `missing`。
- 空串规则：除 `emit.note` 允许最终空串 `""` 外，占位符展开为 `""` 或整模板结果为空串一律视作缺失。
- **`emit.merchant`/`accountFrom`/`accountTo`/`orderId`/`categoryHint` 空串归一**：`Some("")` 在输出侧按 `None`（JSON `null`）处理；`emit.note` 允许 `""`。

---

## 5. 求值模型、不可关闭闸门与 `stop` 三态

### 5.1 显式三态与候选顺序

```text
EvalOutcome = Continue | Matched(V2EvalResult) | Stop(reason)
```

- 候选顺序直接复用 77-B `source_priority::ordered_packs`（首选 pack 提前，其余按 `(importedAtMs, pack.id)` 升序）：
  - **`a11y` / `notice`**：包内按 App 声明序 → 版本组序（`rule_common::version_groups`）→ 组内规则声明序。
  - **`ocr`（专用声明序，ADR-0103 / ADR-0104）**：**不使用通用 `rule_common::version_groups` 预过滤**；按 `ordered_packs` → 按 `app.package_names` 与 `mode == Ocr` 过滤（无适用规则的包直接 `continue`）→ App 声明序 → 规则声明序逐条求值：先求值 `when`/成功锚点与否定词；命中后先执行 §8.2 的前导 OCR 探针，未因探针失败退出时才检查 `rule.version`。`overrides.ignore_version(package)` 为真时跳过版本拒绝且 `version_unknown = false`；缺版本证据时执行并置 `version_unknown = true`；有证据且不匹配时成对记 `(VersionMismatch, no_rule_matched)` 待聚合后 `Continue` → 全部未匹配按聚合优先级输出或返回 `NoRule`。
- **`Stop` 作用域规则（不预扫描）**：
  1. `validate` 的 `onFail: "stop"` 是 v2 唯一规则级 `Stop` 入口；规则 `when` 为假或未执行到 `stop` 时一律为 `Continue`。
  2. `Stop` **仅终止同一事件中其后的候选**（包含同包后续规则、后续订阅包及 builtin 兜底），不产出草稿，不跨事件泄漏；不做全包预扫描。
  3. 同一候选内若先命中 `Matched`（含 `emit.empty: true`）则立即返回，不评估其后规则（含其后的 `Stop`）。
  4. builtin 拒绝（退款/月付/红包异常等返回 `None`/`unknown()`）语义为 `Continue`，不是 `Stop`。
  5. 覆盖/禁用与 `Stop`（ADR-0103）：**禁用不预跳过**——被场景/方式禁用的候选仍正常求值；若先执行到 `validate` 的 `onFail: "stop"`，则按 `Stop` 终止同一事件后续候选；若产出 `Matched`，才由 `apply_override_block`（或 OCR 覆盖检查）阻断并保持“不切换来源”（返回 `blocked`、`draft: null`，不视为 `Stop`）。
  6. 允许第三方包使用 `stop`，但仅作用于按 `ordered_packs` 排在其后的候选。

### 5.2 v2 引擎不可关闭闸门

> 适用性前置条件（ADR-0103 / ADR-0104）：以下 v2 专属闸门仅在候选 pack 通过 `has_applicable_v2_rule(pack, pkg, mode)`（包内存在匹配 `pkg` 的 App 且存在当前 `mode` 规则）时执行；无关 pack 或当前 `mode` 无规则时直接 `continue`，不阻断后续候选。`a11y` 不执行规则前详情页预拦截；规则内 `validate` 的 `onFail:"stop"` 先于命中发生，命中前触发时仍返回 `stopped_by_rule`。唯一 `a11y` 后置硬闸门在 `Matched` 提交前、`apply_override_block` 之前执行，`detail_stale`（`reasonText: null`）优先于退款强标记 `ignored_page`（`reasonText: "refund_marker"`，区分公共 `is_ignored_page` 的 `reasonText: null`）；闸门命中即短路后续候选（v2 冻结契约例外）。

| 模式 | 不可关闭闸门 | 命中行为 |
|---|---|---|
| `a11y` | 文本为空或全部 `trimAscii` 后为空 | `unknown()`（`no_text`） |
| `a11y` | `common::is_own_ui(texts)` 或 `common::is_ignored_page(package, activity, texts)` | `unknown()`（`own_ui` / `ignored_page`） |
| `a11y` | 单一后置详情页硬闸门（仅对 `Matched` 提交前执行，优先于 `apply_override_block`）。白名单包 `com.eg.android.AlipayGphone` / `com.mybank.android.phone` / `com.tencent.mm`：`detail_like = r.page == BillDetail || texts 含 "收款详情"`，先判 `detail_like` 且过旧（`common::page_time_ms` 且 `nowMs - t > 1_800_000`，无时间/未来时间不过旧），再判 `r.page == BillDetail` 且退款强标记（`common::is_refund_marker`，不收裸 `"退款"`）。非白名单包仅当 `r.page == BillDetail` 且过旧时触发，不对非 `BillDetail` 页或因退款触发 | `draft: null`、`blocked: null`、`target_account_name: null`、`category_name: null`、`merchant: null`、`order_id: null`；白名单包保留 `account_name`，非白名单包同时将 `account_name` 置 `null`（5 个 hints 键全为 `null`）；**保留 `r.page`、`scene_id` 与命中规则信息**，短路后续候选；诊断 `detail_stale`（`reasonText: null`）优先于 `ignored_page`（`reasonText: "refund_marker"`） |
| `notice` | 文本为空或全部 `trimAscii` 后为空（允许空标题 + 非空正文） | `unknown()`（`no_text`） |
| `notice` | `subscription_notification_content_allowed(&joined)`（拒绝 §7.15 `NOTIF_DENY_STATUS` 全部 28 词，只有「转入」在命中 `NOTIF_RECEIVE_STRONG` 时定向豁免；无 `NOTIF_EXPENSE` 词且未命中 `NOTIF_RECEIVE_STRONG` 时拒绝 `NOTIF_DENY_MARKETING`） | `unknown()`（`notification_gate`） |
| `ocr` | 所有行 `text.trim().is_empty()` | `Err(OcrParseError::NoText)` |
| `ocr` | 包不在内置 OCR 与已启用订阅声明内 | `Err(OcrParseError::UnsupportedPackage)` |
| `ocr` | `is_list_page(lines)` | `Err(OcrParseError::ListPage)` |
| `ocr` | 币种分类与主币校验（见 §8.1） | `CurrencyAmbiguous` / `OCR_STORAGE_ERROR(8)` / `OCR_CURRENCY_MISMATCH(10)` |

---

## 6. 输入源类型表、11 个原语族与有界 `branch`

### 6.0 Source 运行值类型表与逐 Op 输入/输出类型表

**内置 Source 运行值类型（固定，无隐式标量↔数组包装）**：

| `source` 标识 | 运行值类型 | 缺失/空值语义 |
|---|---|---|
| `a11y.texts` | `array<string>` | 入口已保证非空且非全空白 |
| `a11y.activity` | `string \| missing` | 无 activity 时为 `missing` |
| `a11y.extraActivities` | `array<string>` | 仅 `mode=="a11y"`（ADR-0103）；取 `input.extra_ali_activities` 与 `candidates.builtin.extra_ali_activities` 去重并集；`>256` 仅使引用该 source 的 v2 `a11y` 规则返回 `budget_exceeded` |
| `a11y.package` | `string` | 运行时包名，恒非空 |
| `notice.texts` | `array<string>` | `[title, ...bodyLines]`，与 Rust `notification_amount` 入参同构；空标题保留 `""` |
| `notice.title` | `string \| missing` | `texts[0]`（若 `texts` 空则 `missing`；空标题为 `""`） |
| `notice.body` | `string \| missing` | 若 `texts.len() > 1` 取 `texts[1..]` 以单个 ASCII 空格连接，否则 `missing` |
| `ocr.lines` | `array<ocrLine>` | 原始行序；按 `sort:"ocrRows"` 或 `orderLines` 转为几何序 |
| `ocr.rows` | `array<array<int>>` | 冻结几何 `OrderedLines.rows` 行索引数组 |
| `value:<path>` | `<path>` 编译期类型 | 未声明/路径类型不符 → 静态 `invalid_json` |
| `defValues:<key>` | `string \| int \| array<string> \| array<int>` | 引用 `defs.values.<key>` |
| `literal` | `value` 字段字面量类型 | 仅允许在 `transform`/`extract`/`map` 显式 `source:"literal"` 使用 |
| `now` | `int` | 事件 `nowMs`（仅 `time` 与模板 `{now}`） |
| `event.hour` | `int \| missing` | 来自 `PageInput.hour`（0..23） |
| `event.utcOffsetMs` | `int` | 来自 `PageInput.utc_offset_ms` |

**逐 Op 输入 / 输出类型表**：

| Op | 允许输入 `source` 类型 | 输出绑定 `as` 类型 |
|---|---|---|
| `select` | **仅数组源**：`array<string>` / `array<ocrLine>` / `array<array<int>>`（`a11y.texts`、`notice.texts`、`ocr.lines`、`ocr.rows`、`value:<array>`）；禁止传 `notice.title`/`notice.body` 等标量源 | `take:"all"` → `array<T>`；其余 → `T \| missing`（`ocrLine` 锚点选择输出 `string \| missing`）；`matchedIndex` 固定 `int \| missing` |
| `transform` | `string`、`array<string>` 或 `missing`（按 `ops[0]` 要求） | 随最后一个 op：默认 `string`；`split`（无 `take`）或 `sliceFromNode` 为 `array<string>`；输入为 `missing` → 输出 `missing` |
| `extract` | 按 `kind` 见 §6.4.1（严禁标量传给数组内核） | 按 `kind` 见 §6.4.1（`onMultiple` 见下） |
| `map` | 含 `table` 时：`string \| missing`；仅 `byHour`（无 `table`）时：`int \| missing`（`source` 可省略，缺省 `"event.hour"`） | `string \| missing` |
| `direction` | 按 `strategy`：`fixed`/`page` 禁填 `source`；`sign` 必填 `string \| missing`；`tokenScan` 必填 `array<string>`；`ocr` 可选 `string \| missing`（如 `"value:amountParsed.sign"`） | `string`（`"expense"\|"income"\|"transfer"`） |
| `time` | `"a11y.texts"` (`array<string>`) / `"ocr.lines"` (`array<ocrLine>`) / `"notice.texts"` (`array<string>`) / `"value:<string\|int>"` / `"now"` (`int`) | `record{ epochMs: int, hour: int } \| missing`（`hour` 取本地小时或 `PageInput.hour`） |
| `ocr` `orderLines` | 隐式读取当前 OCR 事件行（可省略 `lines`） | `orderedLines` record |
| `ocr` `classifyCurrency` | 隐式读取当前 OCR 事件行（可省略 `lines`/`pairs` 或传 `value:<orderedLines>`） | `string`（ISO-4217 大写）或触发 `CurrencyAmbiguous` |
| `ocr` `sameRowRight`/`nextLineBelow`/`continuation` | `ref` 须为 `int`（行索引）或 `ocrLine` | `string \| missing` |
| `validate` | 各 `check.ref`/`left`/`right` 见 §6.9.1 | 无绑定（控制 `Continue`/`Stop`） |
| `branch` | `when` 布尔条件 | 无直接绑定；内层绑定在后续步骤可见 |
| `emit` | 各模板/字段见 §6.10 | 终止当前规则并产出 `Matched` |

- **`extract.onMultiple` 返回语义**（用于可能产多候选的 `kind`：`int`/`decimal`/`digits`/`between`/`dotTwo`/`bareCents`/`groupTotal`；另 `standaloneAmount`（ADR-0103）**仅允许省略或 `"reject"`**，`"first"`/`"last"`/`"allSame"` 静态报 `invalid_json`）：
  - `"first"` → 取首个匹配（单值 `T`）。
  - `"last"` → 取末个匹配（单值 `T`）。
  - `"allSame"` → 若所有匹配值规范化后全等，返回该**单值 `T`**；若存在不同值 → `extract_ambiguous`；零匹配 → `missing`。
  - `"reject"`（默认）→ 恰 1 个匹配返回该**单值 `T`**；`> 1` → `extract_ambiguous`；零匹配 → `missing`。

### 6.1 P1 `when`（条件树）

#### 6.1.1 兼容条件对象与 v2 条件对象的判定及组合键语义

- **判定规则（消除 `{}` 与 `text` 键歧义）**：
  - **空对象 `{}`**：合法，恒求值为 **`true`**，不触发混用错误。
  - 一个非空 `when` 根对象为 **兼容条件对象**，当且仅当：① 包含 `activityIds`、`excludeActivityIds`、`pageKind` 任一键，或 ② 其 `all`/`any`/`none` 内出现仅含 `"text"` 或仅含 `"pair"` 键的子对象。
  - 一个非空 `when` 根对象为 **v2 对象**，当且仅当：自身或子对象包含 `source`/`op`/`left`/`right`/`not` 任一键。
  - 若同一 `when` 根对象**同时**满足兼容与 v2 条件 → 静态 `invalid_json`。
- **组合键共存语义**：在 v2 组合对象中，`all`、`any`、`none` **允许同时出现**，按隐式 **AND** 求值（全部存在键均须为 `true`），校验顺序固定 `all → any → none`；`not` 必须单独成对象（与 `all`/`any`/`none` 及原子键互斥，违者 `invalid_json`）。组合数组不可为空（≤ 32 项，嵌套深度 ≤ 4）。

#### 6.1.2 v2 原子谓词允许键与固定顺序

| `op` | 允许键与固定顺序 | 语义 |
|---|---|---|
| `"exact"` / `"contains"` / `"prefix"` / `"suffix"` / `"absentExact"` / `"absentContains"` / `"absentPrefix"` | `source → op → text → asciiCaseInsensitive` | 对 `string` 直接判；对 `array<string>`/`array<ocrLine>`（取 `.text`）存在任一匹配（`absent*` 为无一匹配）。`source` 缺省 `"a11y.texts"` |
| `"token"` / `"tokenGuarded"` | `source → op → text → asciiCaseInsensitive → guard` | 按非 ASCII 字母数字分词匹配连续 token；`tokenGuarded` 等价 `guard: "ocrNegation"`（整行含 §8.2 `NEGATION_TOKENS` 任一词则判假） |
| `"in"` / `"notIn"` | `source → op → values` | `source` 须为 `string\|missing`（常用 `"a11y.activity"`）；缺失时正向 `false`、负向 `true`；`values` 支持静态 `array<string>`、`{ "valueRef": "<key>" }` 或 `{ "source": "a11y.extraActivities" }`（仅 `mode=="a11y"`，精确大小写敏感相等不 trim，ADR-0103） |
| `"notPrefix"` / `"notContains"` | `source → op → text → asciiCaseInsensitive` | `source` 缺失时返回 `true` |
| `"count"` | `source → op → where → cmp → value` | `where` 可选（原子 Cond）；`cmp` ∈ `eq\|ne\|lt\|le\|gt\|ge`；`value` 整数 `0..256` |
| `"first"` | `source → op → cond` | 首个非空项满足 `cond` |
| `"nth"` | `source → op → index → cond` | `index` 整数 `0..255`，越界为 `false` |
| `"unique"` | `source → op → where` | 恰有 1 项满足 `where` |
| `"intCmp"` | `op → left → cmp → right` | `left` 须为 `"value:<intPath>"` 且变量基础类型为 `int` 或 `amountCents`（否则 `invalid_json` 于 `...left`）；`right` 为 `i64` 常量或 `"value:<intPath>"`；右侧为变量时须与 `left` 同为 `int` 或同为 `amountCents`（否则 `invalid_json` 于 `...right`）；`cmp` ∈ `eq\|ne\|lt\|le\|gt\|ge`；任一 `missing` → `false`；仅 `when` 与 `branch.when` 允许 |
| `"valueEq"` | `op → left → right` | `left` 须为 `"value:<strPath>"`；`right` 为 `"value:<strPath>"` 或字符串常量；任一 `missing` → `false` |

### 6.2 P2 `select`（有序选择 + V2-S 索引与扫描顺序）

- 字段顺序（完整白名单）：`op → as → source → where → anchor → offset → afterIndex → afterIndexMissing → matchedIndex → take → occurrence → require → sort → onMissing → required`
- `source`: **仅数组源**（见 §6.0）。
- `sort`: 仅 OCR 有效，缺省 `"input"`，可选 `"ocrRows"`（使用 §8.3 `OrderedLines` 几何序）。
- `where`:
  - v2 **逐元素**原子谓词（仅允许 `exact`/`contains`/`prefix`/`suffix`/`absentExact`/`absentContains`/`absentPrefix`/`token`/`tokenGuarded`/`valueEq`；禁止数组级原子 `count`/`first`/`nth`/`unique` 及 `intCmp` → `invalid_json`）；作为逐元素谓词使用时，**必须省略 `where.source`**（显式填写 `where.source` 静态报 `invalid_json`，消除元素级 vs 全局级歧义）；或
  - 命名选择器引用 `{ "def": "<selectors 键>" }`（合并规则见 §6.11）；或
  - **内核布尔匹配器 `{ "kind": "<name>" }`**，允许值精确封闭为 3 项：
    1. `"dotTwo"`：对字符串节点，返回 `dotTwo(node) != missing`；
    2. `"bareCents"`：对字符串节点，返回 `bareCents(node) != missing`；
    3. `"unionpayMixedNode"`：对字符串节点，返回 `node.contains("交易") && node.contains("状态") && node.contains("时间")`。
- **`where` 与 `anchor` 并存执行顺序（固定，含 `defs.selectors` 展开后）**：
  1. 先按 `afterIndex`（`idx > afterIndex`）截取原 `source` 序列，保留 `(origIdx, elem)` 原始下标对；
  2. 若存在 `where`，对上述 `(origIdx, elem)` 逐元素过滤，保留匹配项及原始下标 `origIdx`；
  3. 若存在 `anchor`，在过滤后的序列上执行锚点查找（并按 `offset`、`take`、`occurrence`、`require` 选取）；
  4. `matchedIndex` 始终绑定最终命中项在**原 `source` 数组中的 0-based 原始下标 `origIdx`**（而非过滤后序列的临时下标）。
- `anchor`: 见 §3.6 三种变体。其中 label 型 `{ label, dir, offset }` 的可执行语义固定为：
  - **匹配规则**：按当前候选序列顺序逐项匹配；OCR 源调 §8.3 `find_label_occurrence`，a11y/notice 源按 v1 §4.3（`trimAscii` 后整行等于 `label`，或首次出现 `label` 子串并剥离前导 `:`/`：`/ASCII 空白得到余串）。多命中时取首个命中位置 `p`（若指定 `occurrence` 取第 `occurrence` 个；若 `require == "one"` 且 `take`/`occurrence` 均省略且命中数 > 1 → `selector_ambiguous`）。
  - **`dir` 基准位置**（`offset` 缺省 `0`）：
    - `"next"`：基准位置 `b = p + 1`（**不含**标签节点自身；`b >= len` → `missing`）。
    - `"prev"`：基准位置 `b = p - 1`（**不含**标签节点自身；`p == 0` → `missing`）。
    - `"nextNonEmpty"`：若位置 `p` 本身带非空内联余串且 `offset == 0`，直接返回该内联余串（`matchedIndex = origIdx(p)`）；否则从 `p + 1` 起取首个 `trim()` 非空的位置 `b`（无则 `missing`）。
  - **`offset` 叠加与互斥规则**：**静态禁止** `anchor.offset` 与 step 顶层 `select.offset` 同时出现（并存 → 静态 `invalid_json`，字段 `offset`）。仅出现 `anchor.offset` 时，以 `target = b + anchor.offset` 计算（若 `nextNonEmpty` 命中内联余串且 `anchor.offset != 0`，则以 `p + anchor.offset` 计算）；仅出现顶层 `select.offset` 时（用于 `anchor.at` 或无 `anchor` 命中位置），同样叠加到基准位置 `target = b + offset`。越界（`target < 0` 或 `target >= len`）→ `missing`；命中时 `matchedIndex = origIdx(target)`。
- **index 型 `anchor.at`（`0..1023` / `"last"` / `"value:<intPath>"`，ADR-0104）**：下标域是**过滤后序列位置**，执行顺序严格为 `afterIndex` 截取 → `where` 过滤 → 取 `anchor.at` → 叠加顶层 `select.offset`；`anchor.at` 不接受 `anchor.offset`。变量形式在 `defs.selectors` 定义期仅校验 `"value:<varPath>"` 语法，调用点按调用帧校验 `BaseType::Int`（拒绝未声明、非 `int` 或 `amountCents`，报 `invalid_json` 于 `...anchor.at`）。运行期变量为 `missing`、非 `int`、负数、超出过滤后长度或叠加 `offset` 后越界时，统一视为 `NotFound` 并按 `onMissing` 处理，不返回 `selector_ambiguous`。
- `afterIndex`: `"value:<intPath>"` 或非负整数常量；仅扫描索引严格大于 `afterIndex` 的节点/行（`idx > afterIndex`）。
- `afterIndexMissing`: 枚举 `"start"`（缺省，若 `afterIndex` 变量为 `missing` 则从索引 0 开始） | `"reject"`（若 `afterIndex` 变量为 `missing` 则视作未命中并按 `onMissing` 处理）。
- `matchedIndex`: 可选变量名，把最终命中节点的 0-based 原始索引以 `int` 类型绑定；未命中时绑定 `missing`；静态禁止与 `take: "all"` 并存。
- **`take` / `occurrence` / `require` 精确优先级**：
  - `take` 与 `occurrence` 互斥（同时出现 → `invalid_json`）。
  - **区分「显式传入 `take`」与「省略 `take`」**：
    - `require == "one"` 且 `take` 与 `occurrence` 均**省略**：候选 > 1 → `selector_ambiguous`；候选 == 1 → 返回该项；候选 == 0 → 缺失。
    - `require == "some"`：候选 >= 1 时按 `take`（缺省 `"first"`）返回；候选 == 0 → 缺失。
    - `require == "exact:<N>"`（`0..256`）：候选数 `!= N` → `selector_ambiguous`（或 `N==0` 缺失）；相等时按 `take` 返回。
    - `require` 省略且 `take` 省略：有效 `take` 为 `"first"`。
    - 显式 `take: "first"|"last"|"all"` 或 `occurrence: k`（1-based）：直接按指定取值，不因多候选报 `selector_ambiguous`（`occurrence > len` 为缺失）。
- 超过 `take:"all"` 上限 256 → `budget_exceeded`（不截断）。

### 6.3 P3 `transform`（有界字面清洗 + V2-S 数组切片）

- 字段顺序：`op → as → source → value → ops → matchedIndex → onMissing → required`
- `matchedIndex`: 可选，仅当 `ops` 中存在 `sliceFromNode` 时允许；绑定切片命中的 0-based 起始索引（`int | missing`，未命中回退时为 `missing`）。

#### 6.3.1 `transform.ops[]` 完整白名单与固定字段顺序

| `op` | 允许键与固定顺序 | 输入 → 输出类型 | 语义 |
|---|---|---|---|
| `"trim"` | `op` | `string → string` | 去首尾 Unicode 冻结空白集合 |
| `"trimAscii"` | `op` | `string → string` | 去首尾 ASCII 冻结空白集合 |
| `"stripPrefix"` | `op → text → require` | `string → string` | 剥除字面 `text` 前缀一次；`require:true` 未命中 → `transform_failed` |
| `"stripSuffix"` | `op → text → require` | `string → string` | 剥除字面 `text` 后缀一次 |
| `"removeLiteral"` | `op → text` | `string → string` | 删除所有非重叠字面 `text` |
| `"removeChars"` | `op → chars` | `string → string` | 删除 `chars` 字符串内的任意码点 |
| `"replace"` | `op → pairs` | `string → string` | `pairs` 为 `[[from, to]...]`（≤ 32 对，空 `from` 静态拒绝）或 `valueRef`；顺序全量字面替换 |
| `"split"` | `op → sep → take → trim` | `string → string \| array<string>` | 按字面 `sep` 拆分；`take` 省略返回 `array<string>`，或 `"first"\|"last"\|<non-neg int>` 返回 `string\|missing`；`trim` 枚举 `"ascii"\|"unicode"\|"none"`（缺省 `"none"`） |
| `"slice"` | `op → start → end` | `string → string` | 标量下标 `[start, end)`（`start`/`end` 为 `i64`，负数从尾，越界饱和；`end` 可省略=到尾） |
| `"sliceFromNode"` | `op → titles → minIndex → fallback` | `array<string> → array<string>` | `titles` 为非空 `string[]` 或 `valueRef`；`minIndex` 整数 `0..255`（缺省 `1`）；`fallback` `"all"\|"empty"`（缺省 `"all"`）。按 `titles` 优先级找首个 `idx >= minIndex && arr[idx] == title` 并返回 `arr[idx..]` |
| `"afterAnyKey"` | `op → keys → stripColon` | `string → string \| missing` | `keys` 为非空 `string[]` 或 `valueRef`（顺序敏感）；`stripColon` 布尔（缺省 `true`）。找首个出现 `key`，取其后余串并按 `trim`（及可选前导 `:`/`：`/空白）剥离；未命中返回 `missing` |
| `"truncateBefore"` | `op → text` | `string → string` | 截到首个字面 `text` 之前（不含）；未命中不变 |
| `"join"` | `op → sep` | `array<string> → string` | 按字面 `sep` 连接 |
| `"normalizeWidth"` | `op` | `string → string` | `U+FF01–FF5E` → `0x21–0x7E`、`U+3000` → `0x20` |
| `"dropTrailing"` | `op → suffixes` | `string → string` | `suffixes` 为非空 `string[]` 或 `valueRef`；按顺序剥除首个命中后缀 |
| `"asciiLower"` | `op` | `string → string` | 仅 ASCII 大写→小写 |
| `"asciiUpper"` | `op` | `string → string` | 仅 ASCII 小写→大写 |

- 任一中间/输出字符串 > 4096 标量 → `value_too_long`（不截断）。

### 6.4 P4 `extract`（结构化提取与冻结内核）

- 字段顺序：`op → as → source → kind → params → onMultiple → onMissing → required`

#### 6.4.1 `extract.kind` 输入/输出类型与 `params` 白名单表

| `kind` | 输入 `source` 类型 | 输出 `as` 类型 | `params` 允许键与固定顺序 |
|---|---|---|---|
| `"int"` | `string` | `int` | `min → max → excludeMin → excludeMax`（全可选 `i64`） |
| `"decimal"` | `string` | `amountCents` | 空或省略（`rule_common::parse_strict_amount` 口径） |
| `"digits"` | `string` | `string` | `minLen → maxLen`（可选非负 `i64`） |
| `"between"` | `string` | `string` | `startsAfter → endsBefore → trim`（`startsAfter`/`endsBefore` 可选 `string`；`trim`: `"ascii"\|"unicode"\|"none"`） |
| `"orderId"` | `string` | `string` | 空或省略（`rule_common::sanitize_order_id`） |
| `"ocrOrderId"` | `string \| array<ocrLine>` | `string` | `labels`（可选 `string[]` 或 `valueRef`；输入为数组时按 `extract_label_candidates` 取候选再调 `ocrOrderId`） |
| `"ocrContinuation"` | `orderedLines` | `string` | `ref → terminal → maxLines`（`ref`: `int` 索引；`terminal`: Cond；`maxLines`: `1..8` 缺省 `8`；按 §8.3 `extend_continuation` 执行） |
| `"bareCents"` | `string` | `amountCents` | 空或省略（§7.1） |
| `"dotTwo"` | `string` | `amountCents` | `signed`（可选 `bool`，缺省 `true`，§7.2） |
| `"builtinMoney"` | `array<string>` | `amountCents` | `priorityLabels → amountLabels → orderHints → payContext → maxAbsCents`（全可选，缺省使用 §7.3 冻结默认值） |
| `"notificationAmount"` | `array<string>` | `amountCents` | 空或省略（§7.4） |
| `"extractNumber"` | `string` | `string` | 空或省略（§7.5） |
| `"toCents"` | `string` | `amountCents` | 空或省略（§7.6） |
| `"ocrSignedAmount"` | `string` | `record{ cents: amountCents, sign: string }` | 空或省略（§7.7；溢出或 `<= 0` 返回 `missing`，不触发 `number_overflow`） |
| `"standaloneAmount"` | `array<ocrLine> \| orderedLines` | `record{ cents: amountCents, sign: string }` | `excludePairs → contextAnchors`（仅 `mode=="ocr"`；`onMultiple` 仅允许省略或 `"reject"`；`excludePairs` 为 `ocr.pairs[]` 数组 ≤ 64 项；`contextAnchors` 为 `array<string>` 或 `valueRef`、0..=256 项、单条 1..=128 标量；缺省 §8.3 23 项；ADR-0103） |
| `"groupTotal"` | `string` | `record{ count: int, amountCents: amountCents }` | `marker`（必填非空 `string`，如 `"个红包共"`，§7.8） |
| `"merchantGuess"` | `array<string>` | `string` | `accountName`（可选 `"value:<strPath>"`，§7.10） |
| `"packetSender"` | `array<string>` | `string` | 空或省略（§7.11） |
| `"unionpaySplitNode"` | `string` | `unionpayState` record | `state`（可选 `"value:<unionpayStatePath>"`，省略时使用 §7.12 默认初始 `state`） |
| `"pddSplitPay"` | `array<string>` | `pddSplitPay` record | `labelIndex`（必填 `"value:<intPath>"` 或非负 `i64`，§7.13） |
| `"categoryFor"` | `string` | `string` | `kind → hour → incoming`（`kind` 必填 `"expense"\|"income"\|"transfer"\|"borrow"`；`hour` 可选 `"event.hour"` 或 `"value:<intPath>"`；`incoming` 可选 `bool` 缺省 `false`；绑定表见 §7.14） |

### 6.5 P5 `map`（有序表映射）

- 字段顺序：`op → as → source → value → table → byHour → byHourMode → trim → onMissing → required`
- `table`: `defs.tables` 键名或内联表 `{ "match", "asciiCaseInsensitive"?, "entries", "fallback"? }`：
  - `match` 枚举（必填）：`"exact"` | `"contains"` | `"prefix"` | `"suffix"` | `"token"`。`exact`/`prefix`/`suffix`/`contains` 均在应用 `map.trim` 后的输入上比较；`token` 在应用 `map.trim` 后按非 ASCII 字母数字分词并匹配连续 token 子序列。
  - `asciiCaseInsensitive`：布尔，缺省 `false`（仅折叠 ASCII `A–Z ↔ a–z`）。
  - `entries`：顺序敏感，**首匹配胜**；空键或 `exact` 下重复键静态拒绝；表项 ≤ 256，键/值 ≤ 128 标量。
  - `fallback`：缺省 `"empty"`。`"keep"` 返回原输入值（输入 `missing` 则 `missing`）；`"empty"` 返回 `missing` 并继续走 `byHour`/`onMissing`；其它非空字符串作为字面量默认值返回（`"keep"` 与 `"empty"` 为保留关键字）。
- `byHour`: `[{ "from": 0..23, "to": 0..23, "value": "<str>" }...]`（闭区间，不重叠，最多 24 条）；时间源冻结为事件 `PageInput.hour`。
- **`byHourMode`（消除 `table` + `byHour` 组合歧义）**：枚举 `"fallback"`（**缺省**） | `"override"`：
  - `"fallback"`：先查 `table`；命中则返回 `table` 值；仅当 `table` 省略或未命中时查 `byHour`（`event.hour` 为 `missing` 或无命中则落 `table.fallback` → `onMissing`）。
  - `"override"`：先查 `byHour`；命中直接返回；未命中或 `event.hour` 为 `missing` 再查 `table` → `table.fallback` → `onMissing`。
- `trim`: `"ascii"` | `"unicode"` | `"none"`（缺省 `"none"`）。
- `onMissing`: `"empty"`（默认 → `missing`） | `"keep"`（保留原值） | `"reject"`（返回 `Continue`）。

### 6.6 P6 `direction`（方向判定）

- 字段顺序：`op → as → strategy → target → source → tokens → skipLabels → skipValuesOfLabels → skipNodes → conflict → onMissing → default`
- `strategy`:
  - `"sign"`：`source` 必填 `string | missing`，禁填 `tokens`/`skipLabels`/`skipValuesOfLabels`/`skipNodes`/`conflict`；仅看 `source` 首个非空白字符（`-`/`−`/`－` → `expense`，`+`/`＋` → `income`）。
  - `"tokenScan"`：`source` 必填 `array<string>`；`tokens` **必填**对象（`expense`/`income`/`transfer` 至少声明一项非空，省略键缺省 `[]`）。按 `source` 顺序扫描：命中 `skipNodes`（任意 `contains` 匹配）则跳过该节点；命中 `skipLabels`（`trimAscii` 精确相等）则跳过该节点，且 `skipValuesOfLabels == true`（缺省）时一并跳过紧随其后的下一个非空节点；否则依次检查 `tokens.{expense,income,transfer}`（任一 `contains` 命中记入对应方向集合）。收集完所有节点后：若命中 0 个方向 → 按 `onMissing`；命中 1 个方向 → 返回该方向；命中 >= 2 个不同方向 → 按 `conflict` 判定。
  - `"fixed"`：直接输出 `target`（`"expense"|"income"|"transfer"`）；禁填 `source`/`tokens`/`skipLabels`/`skipValuesOfLabels`/`skipNodes`/`conflict`。
  - `"page"`：按 `pageKind` 派生（`PaySuccess`→`expense`、`ReceiveSuccess`→`income`、`TransferSuccess`→`transfer`）；禁填 `source`/`tokens`/`skipLabels`/`skipValuesOfLabels`/`skipNodes`/`conflict`。
  - `"ocr"`：调用 §8.2 `resolve_direction_rule` 冻结公式（`source` 可选 `"value:<signPath>"`，取 `"plus"|"minus"|"none"`）。
- **`tokenScan` 缺省与附加参数语义**：
  - `skipLabels`：可选 `array<string>` 或 `valueRef`（缺省 `[]`，≤ 64 项）；匹配方式为 `trimAscii` 精确相等。
  - `skipValuesOfLabels`：可选 `bool`（缺省 `true`）。
  - `skipNodes`：可选 `array<string>` 或 `valueRef`（缺省 `[]`，≤ 64 项）；匹配方式为 `contains`。
  - `conflict`：可选枚举 `"reject"`（**缺省**，返回 `Continue` 并记内部原因 `direction_conflict`）| `"first"`（取首个命中的方向）| `"last"`（取最后一个命中的方向）。
  - `onMissing`：可选枚举 `"reject"`（**缺省**，返回 `Continue` 并记内部原因 `direction_missing`）| `"default"`。
  - `default`：可选枚举 `"expense"` | `"income"` | `"transfer"`；`onMissing == "default"` 时**必填**（缺省 → 静态 `invalid_json`）；`onMissing != "default"` 时**统一忽略**。
- 输出类型：`"expense"|"income"|"transfer"`（`string`）。

### 6.7 P7 `time`（时间解析）

- 字段顺序：`op → as → source → kind → labels → fallback → stale → onMissing → required`
- `source`: 见 §6.0（`"a11y.texts"` | `"ocr.lines"` | `"notice.texts"` | `"value:<path>"` | `"now"`）。
- `kind`:
  - `"epochMs"`：纯 `i64` 毫秒（同 v1 §4.6）。
  - `"v1DateTime"`：严格 `YYYY-MM-DD HH:MM:SS`（固定 UTC+8，同 v1 §4.6）。
  - `"builtinPage"`：`common::page_time_ms`（按事件 `utcOffsetMs`，支持 `YYYY-MM-DD`/`YYYY/MM/DD`/`YYYY年M月D日`/可选秒；`labels` 可为 `array<string>` 或 `{ "valueRef": "<key>" }`，缺省 `DETAIL_TIME_LABELS = ["支付时间","交易时间","付款时间","创建时间","下单时间","转账时间"]`）。
  - `"englishOcrTime"`：要求日期 + `HH:MM`（秒可选），分隔符 `-` 或 `/` 前后一致，全角数字归一，仅允许尾随空白，年份 `1900..=2100`；`labels` 可为 `array<string>` 或 `{ "valueRef": "<key>" }`，缺省 §8.3 `EN_TIME_LABELS`；缺失/非法 → `OcrParseError::NoTime`。
  - `"now"`：事件 `nowMs`。
- 输出类型：`timeValue` record（`{ epochMs: int, hour: int }`）。
- `fallback`: `"now"` | `"none"` | `"reject"`（OCR 路径固定 `"reject"`）。
- `stale`: 可选对象 `{ maxAgeMs, onStale: "reject"|"clear", onlyIfTimePresent?: bool }`。可执行语义（时间源恒为事件 `nowMs`，不读系统时钟）：
  - 若时间已解析为 `epochMs`：**当且仅当 `nowMs - epochMs > maxAgeMs` 判过旧**；未来时间（`epochMs > nowMs`）**不过旧**。
  - 若时间缺失：`onlyIfTimePresent == true`（缺省）时**不过旧**（走 `fallback`）；`onlyIfTimePresent == false` 时按**过旧**处理。
  - `onStale == "reject"`（缺省）：返回 `Continue` 并记内部原因 `detail_stale`（不绕过 §5.2 引擎闸门）；`onStale == "clear"`：将 `as` 绑定为 `missing`（不拒规则，交由后续 `emit.timeFallback` 处理）。

### 6.8 P8 `ocr`（OCR 几何与币种）

- 仅 `mode == "ocr"` 可用；非 OCR 规则使用 → 静态 `invalid_json`。
- 字段顺序：`op → as → action → template → lines → pairs → ref → terminal`
- `action`:
  - `"orderLines"` → 输出 `orderedLines` record（§8.3）。
  - `"classifyCurrency"` → 输出 `string`（大写 ISO-4217 代码）或失败 `CurrencyAmbiguous`；`template` 必填（合法 `ISO_4217_ACTIVE` 3 位大写代码字符串，或显式 `null`，**无全局默认 CNY**，见 §8.1）。可选 `lines`（`"ocr.lines"` 或 `"value:<orderedLinesPath>"`，缺省当前事件 `OrderedLines`）。可选 `pairs`（§3.6 `ocr.pairs[]` 数组）：`classify_currency_internal` 在调用无参 `build_generic_excluded(ordered)` 后，将 `pairs` 中 `field != "amount"` 项的 `labelLine` 与 `valueLines` 追加进 `excluded`，并将 `field == "amount"` 项的 `labelLine` 与 `valueLines` 标记为 `build_currency_context` 的 `label_or_value` 种子。
  - `"sameRowRight"` → `ref` 必填（`int` 行索引），输出 `string | missing`（§8.3）。
  - `"nextLineBelow"` → `ref` 必填（`int` 行索引），输出 `string | missing`（§8.3）。
  - `"continuation"` → `ref` 必填（`int` 行索引）、`terminal` 可选（Cond），输出 `string | missing`；精确算法见 §8.3 `extend_continuation`（最多 8 行）。

### 6.9 P9 `validate`（跨字段校验与 `stop`）

- 字段顺序：`op → checks → onFail → reason`
- `onFail`: `"continue"`（默认，返回 `Continue`，记 `validation_failed`） | `"stop"`（返回 `Stop(reason)`，终止同一事件后续候选，记 `stopped_by_rule`）。首个失败的 check 立即短路当前规则（不 `emit`）。
- **OCR 诊断令牌（ADR-0103）**：`reason` 命中 6 项结构化令牌（`"ocr:FailedPage"`、`"ocr:MultipleAmounts"`、`"ocr:NoAmount"`、`"ocr:NoTime"`、`"ocr:CurrencyAmbiguous"`、`"ocr:DirectionAmbiguous"`）时，令牌只进入 `ocrDiag.error`/待聚合 `OcrParseError` 槽位，**`reasonText` 恒为 `null`**；非令牌非空自定义文本才写入 `reasonText`。`onFail: "continue"` 将 `(<Variant>, validation_failed)` 成对写入待聚合槽位并继续后续候选；`onFail: "stop"` 立即终止后续候选并返回对应 `Err(<Variant>)`（无令牌则返回 `Err(NoRule)`）。

#### 6.9.1 `validate.checks[]` 完整白名单与固定字段顺序

各检查中的 `ref` 与 `equals.left` 直接使用 §4.4 变量路径（不加 `value:` 前缀）。

| `kind` | 允许键与固定顺序 | 语义 |
|---|---|---|
| `"required"` | `kind → ref` | `ref` 不为 `missing` 且对 `string` 非空 |
| `"equals"` | `kind → left → right` | `right` 为字面标量（`string`/`int`/`bool`）或 `{ "ref": "<path>" }`；规范化等值（`amountCents` 按 `i64` 分） |
| `"allSame"` | `kind → ref → field → requireNonEmpty` | `ref` 为数组（若 `missing` 且 `!requireNonEmpty` 则通过）；`field` 可选 record 字段名；`requireNonEmpty` 默认 `false` |
| `"unique"` | `kind → ref` | `ref` 数组内元素无重复（空/missing 通过） |
| `"countEq"` | `kind → ref → value` | `ref` 数组长度 `== value`（非负整数） |
| `"min"` / `"max"` | `kind → ref → value` | `ref` 为 `int`/`amountCents`；`value` 为 `i64` |
| `"present"` / `"absent"` | `kind → cond` | `cond` 为 `when` 条件 |
| `"match"` | `kind → ref → values` | `ref` 值在字面量 `values[]`（或 `valueRef`）中 |

### 6.10 P10 `emit`（输出映射、全字段表、`sourcePolicy` 与页级空草稿）

- 固定字段顺序：`type → amount → currency → time → timeFallback → merchant → note → accountFrom → accountTo → orderId → categoryHint → pageKind → sourcePolicy → empty → fallbacks`

| 字段 | 必填 | 允许形态 / 类型 | 缺省 / 回退 / 空串语义 | 失败码 |
|---|---|---|---|---|
| `type` | 是 | 字面量 `"expense"\|"income"\|"transfer"` | 禁模板；多方向用 `branch` 分路 `emit` | `invalid_json` |
| `amount` | `empty!=true` 时必填 | 仅单一 `amountCents` 占位符模板（如 `"{amount}"`） | **`empty == true` 时严禁出现**；非 0 校验后取 checked `.abs()` | 静态 `invalid_json`；运行 `template_failed`/`amount_invalid`/`number_overflow` |
| `currency` | 否 | 字符串字面量或单模板（解析为 `string`） | 仅 OCR 规则读取（`a11y`/`notice` 规则省略合法且忽略该字段）；**OCR 规则**省略 `currency` 时自动取本规则唯一 `ocr.classifyCurrency` 步骤绑定值（无或 >1 个则静态 `invalid_json`）；结果仍须 ∈ `ISO_4217_ACTIVE` 且与账本主币一致 | `CurrencyAmbiguous` / `OCR_STORAGE_ERROR(8)` / `OCR_CURRENCY_MISMATCH(10)` |
| `time` | 否 | 单占位符模板（编译期按类型区分：`int` → 毫秒值如 `"{billTime.epochMs}"`/`"{now}"`；`string` → 按 `v1DateTime` 解析） | 省略/缺失/解析失败按 `timeFallback` 处理 | 按 `timeFallback` |
| `timeFallback` | 否 | 枚举 `"now"\|"reject"` | 缺省 `"now"`（回退事件 `nowMs`）；OCR 规则必须为 `"reject"`（缺失/非法 → `NoTime`） | `NoTime` / `time_invalid` |
| `merchant` | 否 | 模板（`string` 或 `{ "templateRef": "<k>" }`） | 缺失/`""` → 试 `fallbacks.merchant` → `null` | `invalid_json`（静态语法错） |
| `note` | 否 | 模板（`string` 或 `templateRef`） | 缺失/`""` → 试 `fallbacks.note` → `merchant` → `""`（唯一允许最终 `""` 的字段） | `invalid_json` |
| `accountFrom` | 否 | 模板（`string` 或 `templateRef`） | 缺失/`""` → 试 `fallbacks.accountFrom` → `null` | `invalid_json` |
| `accountTo` | 否 | 模板（`string` 或 `templateRef`） | 缺失/`""` → 试 `fallbacks.accountTo` → `null`（`transfer` 目标缺失由桥接层按 `SkippedTransfer` 处理） | `invalid_json` |
| `orderId` | 否 | 模板（`string` 或 `{ "templateRef": "<k>" }`） | 缺失/`""` → 试 `fallbacks.orderId` → 经 `sanitize_order_id`（a11y/notice）或 `ocrOrderId`（OCR）；不合法 → `null`（不再回退） | `invalid_json` |
| `categoryHint` | 否 | 模板（`string` 或 `{ "templateRef": "<k>" }`） | 缺失/`""` → 试 `fallbacks.categoryHint` → `null` | `invalid_json` |
| `pageKind` | 否 | 字面量 `"PaySuccess"\|"ReceiveSuccess"\|"TransferSuccess"\|"BillDetail"\|"Unknown"` | 缺省按 `type` 派生：`expense`→`PaySuccess`、`income`→`ReceiveSuccess`、`transfer`→`TransferSuccess` | `invalid_json` |
| `sourcePolicy` | 否 | 字面量 `"default"\|"redPacketIn"\|"redPacketOut"` | 缺省 `"default"`；精确白名单见下 | `invalid_json`（字段 `emit.sourcePolicy`） |
| `empty` | 否 | 布尔（`true\|false`） | 缺省 `false`。设为 `true` 时**严禁**出现 `amount`；运行期产出 `Matched` 且 `draft: null`，保留 `page`/`scene_id` 与本次已解析的 hints（`merchant`/`accountFrom`/`accountTo`/`categoryHint`/`orderId`），并短路后续候选 | 静态 `invalid_json` |
| `fallbacks` | 否 | 对象（键仅 `merchant`/`note`/`accountFrom`/`accountTo`/`orderId`/`categoryHint`） | 每项为 §4.4 变量路径数组；仅当对应字段自身模板缺失/`""` 时按顺序取首个非空 `string` | `invalid_json` |

- **`sourcePolicy` 精确静态谓词与派生表**：
  - `"redPacketIn"`：仅当 `pack.id == "rstar.official"` ∧ `rule.mode == "a11y"` ∧ `app.packageNames == ["com.tencent.mm"]` ∧ `rule.scene == "wechat.red_packet_receive"` ∧ `rule.id == "wechat.a11y.red_packet_receive"` 时合法，派生 `"auto:wechat:redpacket_in"`。
  - `"redPacketOut"`：仅当 `pack.id == "rstar.official"` ∧ `rule.mode == "a11y"` ∧ `app.packageNames == ["com.tencent.mm"]` ∧ `rule.scene == "wechat.red_packet_send"` ∧ `rule.id == "wechat.a11y.red_packet_send"` 时合法，派生 `"auto:wechat:redpacket_out"`。
  - 其它任一包/规则写 `"redPacketIn"`/`"redPacketOut"` 或未知枚举值 → 静态 `invalid_json`（字段 `emit.sourcePolicy`）。
  - `"default"`：非 `rstar.official` 恒为 `auto:sub:<packId>:<ruleId>`；`rstar.official` 为：
    - `a11y` → `auto:<short_pkg(package)>:<pageKind 中文名>`（`支付成功`/`收款成功`/`转账`/`账单详情`/`未识别`）
    - `notice` → `auto:<short_pkg(package)>:notification`
    - `ocr` → `auto:<ruleIdApp>:<ruleId 剩余段以 _ 连接>`

### 6.11 P11 `defs`（静态复用 DAG）与 `branch` 控制节点

- 四类键名正则：`^[a-z][A-Za-z0-9_]{0,63}$`。编译期拓扑展开，禁止环、前向未定义、跨命名空间歧义，DAG 深度 ≤ 8。
  1. **`defs.tables`**：供 `map.table` 与 `direction.tokens` 按键名字符串引用；**保留键名**供 `categoryFor` 使用（见 §7.14）。
  2. **`defs.values`**：标量或标量数组常量；在支持 `valueRef` 的字段位置以 `{ "valueRef": "<key>" }` 引用，或在 `source` 中用 `"defValues:<key>"` 引用。
  3. **`defs.selectors`**：在 `select.where` 中以 `{ "def": "<key>" }` 引用。**展开算法**：① 查找 `defs.selectors.<key>`（未定义或循环引用 → 静态 `invalid_json`，最大展开深度 ≤ 8）；② 移除 `select.where` 上的 `def` 键；③ 若 `def.where` 自身仍为 `{ "def": "<k2>" }` 则先递归展开 `<k2>`；④ 将展开后 `def` 中的字段（`source`/`where`/`anchor`/`offset`/`afterIndex`/`afterIndexMissing`/`take`/`occurrence`/`require`/`sort`/`onMissing`）**提升合并**到当前 `select` step 上，且 **step 显式声明的字段优先级高于 `def`**；⑤ `defs.selectors` 禁止含 `op`/`as`/`matchedIndex`/`required`；⑥ 展开后：若仅含 `where` 则作为逐元素谓词过滤 `source`；若仅含 `anchor` 则直接执行锚点查找；若同时含 `where` 与 `anchor`，严格按 §6.2 固定顺序「先按 `afterIndex` + 逐元素 `where` 过滤保留原始下标，再在过滤序列上执行 `anchor` 查找，`matchedIndex` 绑定原 `source` 数组的 0-based 原始下标」。`anchor.at` 的 `"value:<intPath>"` 在定义期仅校验路径语法，展开后在调用点按调用帧校验为 `int`（错误路径 `...anchor.at`）。
  4. **`defs.templates`**：静态模板片段；在 `emit` 的 `merchant`/`note`/`accountFrom`/`accountTo`/`orderId`/`categoryHint` 中以 `{ "templateRef": "<key>" }` 引用。**静态校验在调用点按调用规则的变量帧展开校验**；未被引用的 `defs.templates` 仅检查 EBNF 语法与长度（允许定义带占位符的模板片段供多规则复用）。
- **`branch`（有界分支，非第 12 原语）**：固定键序 `op → when → then → else`。分支内允许 `{ "op": "emit", "emit": EmitObj }` 提前产出并结束当前规则。嵌套深度 ≤ 4、单规则 `branch` 节点总数 ≤ 16；无循环、无递归、无 `goto`。

---

## 7. 命名冻结内核精确契约（逐项可执行）

以下内核由引擎以确定性代码实现（Rust + Python 双端向量锁定），规则作者只可调用，不可改写其内部公式。

### 7.1 `bareCents(text: string) -> amountCents | missing`

对应 `wechat.rs::bare_cents`：`trim` 后整节点必须恰匹配 `^\d+\.\d{2}$`（无符号、无千分位），按 `common::parse_amount` 解析且结果 **严格 `> 0`**；`-1.00`/`0.00` 返回 `missing`。

### 7.2 `dotTwo(text: string, signed: bool = true) -> amountCents | missing`

消除符号与上限矛盾：先对输入做 `trim`；若 `signed == true`，剥离至多 1 个前导符号（`'-'`/`'−'`/`'－'` 记负，`'+'`/`'＋'` 记正）；对剩余无符号主体校验恰含一个 `.` 且小数段恰 2 位 ASCII 数字（整数段为 1+ ASCII 数字），随后调用 `toCents(无符号主体)`（**受 `is_amount_text` 上限 `999,999,900` 分约束**）。若结果有效且原负号为真，返回 `-cents`；否则返回 `cents`。`signed == false` 时拒绝任何前导符号。

### 7.3 `builtinMoney(texts: array<string>, params?) -> amountCents | missing`

对应 `alipay.rs::find_amount` + `common.rs::labeled_amount` / `is_amount_text` / `parse_amount`：
- 冻结默认词表：
  - `PRIORITY_LABELS` = `["实付", "付款金额", "支付金额", "订单金额", "实付金额"]`
  - `AMOUNT_LABELS` = `["金额", "实付", "应付", "合计", "需付款", "付款金额", "订单金额", "支付金额", "收款金额"]`
  - `ORDER_HINTS` = `["单号", "流水", "尾号", "时间", "日期"]`
  - `PAY_CONTEXT` = `["支付成功", "付款成功", "收款成功", "转账成功"]`
  - `maxAbsCents` = `999_999_900`
- `labeled_amount(texts, labels)`：
  1. 逐 `label` 扫 `texts`：`t = raw.trim()` 含 `label`，取 `label` 后余串调 `leading_amount_in`（剥除前导 `:： \u3000\t¥￥`，取连续 `[0-9,.]` 去 `,`，须满足 `is_amount_text`）。
  2. 若无命中，逐 `label` 扫 `texts`：`raw.trim()` 去尾 `:： \u3000` 再 `trim` 后等于 `label`，取下一节点 `leading_amount_in`。
- **5 步顺序（层 0–4）**：
  0. `labeled_amount(texts, PRIORITY_LABELS)` 命中即返回。
  1. 带 `¥`/`￥` 前缀节点：去前缀、`trim`、去 `,`、去尾 `元`；须 `is_amount_text`；`> 0` 立即返回，`== 0` 仅记首个 `zero` 延后兜底。
  2. 含 `.` 节点：`trim`、去 `,`、去尾 `元`；须 `is_amount_text`。
  3. 裸整数：不含 `.`、`is_amount_text`、非 4 位年份（`1900..=2100`）、`body.len() <= 7`、前一/当前/后一节点均不含 `ORDER_HINTS`，且满足 `with_yuan || prev 含 AMOUNT_LABELS || 全页含 PAY_CONTEXT`。
  4. 均未命中返回 `zero`（`0` 或 `missing`）。
- 零元语义（ADR-0103）：凡命中任一返回层（层 0 `labeled_amount`、层 1 `¥0.00` 兜底、层 2 小数 `0.00`、层 3 上下文裸 `0`）的 0 元均返回 `0`（由 `emit` 拒 0 报 `amount_invalid`），仅完全无候选返回 `missing`。
- `parse_amount`：第三位小数 `>= '5'` 按绝对值进 1 分，checked `i64`。

### 7.4 `notificationAmount(texts: array<string>) -> amountCents | missing`

对应 `lib.rs::notification_amount`（独立于 `builtinMoney`）：
- `NOTIF_AMOUNT_LABELS` = `["实付", "付款金额", "支付金额", "订单金额", "实付金额"]`
- `AMOUNT_SKIP_WORDS` = `["优惠", "立减", "满减", "抵扣", "券", "红包", "积分", "额度", "原价"]`
- 分句标点集合 = `{'，', ',', '。', ';', '；', '\n', '|', '、'}`；`segment_before(s, idx)` 取 `idx` 之前最近分句标点之后到 `idx` 的切片；`segment_after(s, idx)` 取 `idx` 到之后最近分句标点（或末尾）的切片。
- `numeric_candidates(s)`：扫描所有连续 `[0-9.,]+` 片段（去掉 `,`），记录原始字节范围 `(buf, start, end)`。
- `number_at(s, pos)`：从 `pos` 跳过前导 `' '/'\u3000'/'\t'/':'/'：'/'¥'/'￥'`，取 `numeric_candidates` 首个且 `rel_start == 0` 并满足 `is_amount_text`。
- 三层顺序：
  1. `labeled_amount(texts, NOTIF_AMOUNT_LABELS)` → `|parse_amount| > 0`；
  2. 逐节点找 `'¥'`/`'￥'`（不含 `'$'`）：`segment_before` 与 `segment_after` 均不含 `AMOUNT_SKIP_WORDS`，`number_at` 有效且 `|parse_amount| > 0`；
  3. 逐节点 `numeric_candidates`：含 `'.'`、`is_amount_text`、前后分句均不含 `AMOUNT_SKIP_WORDS`、前字符非 ASCII 字母、后字符非 `'年'|'月'|'日'|'版'|'%'`、`segment_before` 不含 `"日期"|"时间"|"版本"` → `|parse_amount| > 0`。
- 均无返回 `missing`。

### 7.5 `extractNumber(text: string) -> string | missing`

对应 `others.rs::extract_number`：去 `,` 后优先返回首个 `\d+\.\d+` 子串，否则返回首个 `\d+` 子串；无符号、无 `999,999,900` 上限。

### 7.6 `toCents(text: string) -> amountCents | missing`

对应 `others.rs::to_cents`：须满足 `common::is_amount_text`（含 `|cents| <= 999_999_900`）并返回 `common::parse_amount(text).abs()`。

### 7.7 `ocrSignedAmount(text: string) -> record{ cents: amountCents, sign: string } | missing`

对应 `ocr.rs::extract_signed_amount`（**无 `999,999,900` 上限**）：
1. 对输入做 `normalize_fullwidth_ascii`。
2. 逐字符扫描：连续 `is_ascii_digit() | '.' | ','` 收集为数字段 `runs[]`；段外遇到 `'+'` 置 `saw_plus = true`，遇到 `'-'` 置 `saw_minus = true`。
3. 若 `saw_plus && saw_minus` 或 `runs.len() != 1` → 返回 `missing`。
4. 去 `,` 后若为空、等于 `"."`、含超过一个 `'.'`、或 `int_part`（非空时全 ASCII 数字）/`frac_part`（全 ASCII 数字）非法 → 返回 `missing`。
5. `yuan = int_part` 解析为 `i64`（空为 `0`）；小数取前 3 位 `d1, d2, d3`（缺补 0），`cents = d1*10 + d2 + (1 if d3 >= 5 else 0)`；`total = yuan.checked_mul(100)?.checked_add(cents)?`。
6. 若 `total <= 0` 返回 `missing`；返回 `{ cents: total, sign: "plus" if saw_plus else ("minus" if saw_minus else "none") }`。

### 7.8 `groupTotal(text: string, marker: string) -> record{ count: int, amountCents: amountCents } | missing`

对应 `wechat.rs::group_total`：`trim` 后按首个 `marker`（如 `"个红包共"`）拆为 `(count, rest)`；`count.trim()` 须为纯 ASCII 数字且 `parse::<u32>() > 0`；`rest.trim_start()` 取连续 `[0-9,.]` 去掉 `,` 后调用 `common::parse_amount`（须成功且 `> 0`）；允许后续状态尾巴。

### 7.9 `ocrOrderId(raw: string) -> string | missing`

对应 `ocr.rs::normalize_order_value`：对 `raw` 做 `normalize_fullwidth_ascii`，忽略空白与 `'-'`，其余字符必须全为 ASCII 数字且总长度 `>= 8`；否则返回 `missing`。与 `rule_common::sanitize_order_id`（`[A-Za-z0-9._:-]{1,128}`）分离。

### 7.10 `merchantGuess(texts: array<string>, accountName: string|missing) -> string | missing`

对应 `lib.rs::merchant_guess`：
- `METHOD_KEYS` = `["交易方式", "付款方式", "支付方式", "资金渠道", "支付工具"]`
- `NOISE_KEYS` = `["支付成功", "付款成功", "交易方式", "付款方式", "支付方式", "资金渠道", "支付工具", "完成", "返回", "查看订单", "当前状态", "商户单号", "交易单号", "向商家付款", "二维码收款", "更改", "已选择"]`
- 遍历 `texts.take(8)`，`tt = t.trim()`：跳过空串；命中 `METHOD_KEYS` 精确相等则跳过下一非空节点；跳过 `tt` 以 `'¥'`/`'￥'` 开头、`is_amount_text(tt.replace(",", ""))`、含任一 `NOISE_KEYS` 或等于 `accountName` 的节点；返回首个 Unicode 标量数 `<= 20` 的 `tt`。

### 7.11 `packetSender(texts: array<string>) -> string | missing`

对应 `wechat.rs::packet_sender`：首个 `trim()` 后以 `"的红包"` 结尾且去掉后缀非空的节点，返回去掉后缀的前缀。

### 7.12 `unionpaySplitNode(node: string, state?: unionpayState) -> unionpayState`

对应 `others.rs::unionpay_split_node`：
- **默认初始 `state`（当 `params.state` 省略或为 `missing`）**：`{ kind: "expense", account: missing, account2: missing, remark: missing, shop: missing, amount: missing, found: false }`。
- **`strip(part, f)` 精确语义**：字面全量移除 `part.replace(f, "")`（不做 trim、不去冒号）。
- 顺序敏感 `FIELDS`（25 项）：`[交易类型, 商户名称, 乘车线路, 订单时间, 扣款时间, 交易时间, 付款卡号, 支付方式, 付款卡, 收款卡, 信用卡卡号, 订单金额, 订单编号, 订单状态, 商户订单号, 优惠抵扣, 银行名称, 交易流水号, 付款凭证号, 手机号码, 面值, 用户号, 转入卡号, 转出金额, 收款方附言]`。
- 逐项 `s = s.replace(f, " " + f)`（保留顺序副作用，如先 `付款卡号` 再 `付款卡` 得 `"  付款卡号"`）。
- `parts = s.split(' ')`（保留空段），`skipNext = false`。逐 `(idx, part)` 首匹配分支：
  - `skipNext` → `false; continue`；
  - 含 `商户名称` → `remark = part.replace("商户名称", "")`；
  - 含 `乘车线路` → `remark = part.replace("乘车线路", "")`, `shop = "公交"`；
  - 含 `订单时间|扣款时间|交易时间` 且 `idx + 1 < parts.len()` → `skipNext = true`；
  - 含 `付款卡号` → `account = part.replace("付款卡号", "")`；
  - 含 `支付方式` → `account = part.replace("支付方式", "")`；
  - 含 `付款卡` → `account = part.replace("付款卡", "")`；
  - 含 `收款卡` 且 `kind == "income"` → `account = part.replace("收款卡", "")`；
  - 含 `交易类型` → `v = part.replace("交易类型", "")`; 若 `remark` 为 `missing` 则 `remark = v`; 若 `v == "信用卡还款"` 则 `kind = "transfer"`；
  - 含 `信用卡卡号` → `account2 = part.replace("信用卡卡号", "")`; 若 `account` 为 `missing` 则 `account = ""`；
  - 否则若 `!found && part` 含 `'¥'` → `s2 = part.replace(['¥','-','+',','], "")`，`toCents(s2)` 成功则 `amount = c`, `found = true`, `part` 以 `'+'` 开头时 `kind = "income"`。
- 混排节点布尔谓词 `unionpayMixedNode(node)`：`node.contains("交易") && node.contains("状态") && node.contains("时间")`。

### 7.13 `pddSplitPay(texts: array<string>, labelIndex: int|missing) -> pddSplitPay`

- 若 `labelIndex` 为 `missing`、`< 0` 或 `labelIndex + 1 >= texts.len()` → 返回 `{ multi: false, account: missing }`。
- 设 `s = texts[labelIndex + 1]`。若 `s` 含 `'：'`：若 `s` 含 `'\n'` 则 `rows = s.split('\n')`；否则若 `labelIndex + 2 < texts.len()` 且 `texts[labelIndex + 2]` 含 `'：'` 则 `rows = [s, texts[labelIndex + 2]]`；否则 `rows = []`。当 `rows.len() == 2` 且每行 `split('：')` 后第 2 段存在、以 `'¥'` 开头且 `is_amount_text(extractNumber(该段))` 为真 → 返回 `{ multi: true, account: missing }`。
- 否则返回 `{ multi: false, account: s }`（单行 `"名称：¥金额"` 原样保留为 `account`）。
- 调用方契约：`multi == true` 时仅放弃赋值账户，**不得清空已有账户、不得阻断草稿、不得写成 `validate stop`**。

### 7.14 `categoryFor(text: string, kind: string, hour: int|missing, incoming: bool = false) -> string | missing`

对应 `mapping.rs::category_for`：
- **绑定 `defs.tables` 保留键（形状为 §3.6 标准 `match:"contains"` 表，顺序敏感，先命中胜）**：
  - `kind == "transfer"` → 消费 `defs.tables.categoryTransfer`（默认：含 `还`/`白条`/`花呗`/`月付` → `"信用还款"`，否则回退 `"账户互转"`）。
  - `kind == "borrow"` → 消费 `defs.tables.categoryBorrow`（默认：含 `"备用金取出"` → `"借入"`；含 `"备用金归还"` → `"还款"`；否则 `incoming ? "借入" : "借出"`）。
  - `kind == "income"` → 消费 `defs.tables.categoryIncome`（默认：含 `退`/`返` → `"退款返款"`；`工资`/`薪` → `"工资薪水"`；含 `收款` 且不含 `群收款` → `"营业收入"`；`补偿` → `"福利补贴"`；`收益` → `"利息"`；否则 `missing`）。
  - `kind == "expense"` → 按顺序执行：
    1. 消费 `defs.tables.categoryExpense`（默认全量 147 条顺序敏感表已逐字冻结于附录 [`references/category-expense-default.md`](references/category-expense-default.md)；条目值为 `"$meal"` 时按餐时分派：`hour` 在 `4..=9` → `"早餐"`、`10..=14` → `"午餐"`、`15..=20` → `"晚餐"`、其余及 `hour == missing` → `"夜宵"`（对齐 `mapping.rs`）；注：`充值 → 虚拟充值` 在公交/通卡分支之前，因此 `"深圳通充值"` 命中 `"虚拟充值"`）。
    2. 若未命中且含以下 25 个公交/通卡词之一：`乘车, 公共交通, 公交, 通卡, 交通卡, 交通联合, 城市通, 交通汽运, 琴岛通, 燕赵通, 武汉通, 明珠卡, 盛京通, 长安通, 吉林通, 潇湘卡, 深圳通, 赣州通, 岭南通, 泉城通, 绍兴通, 绿城通, 天府通, 甬城通, 东莞通` → 若含 `"充"` 返回 `"公交卡充值"`，否则若含 `"地铁"`/`"轨道"` 且不含 `"公交"` 返回 `"地铁"`，否则返回 `"公交"`。
    3. 若未命中且含 `便利, 超市, 京东, 拼多多, 天猫, 淘宝, 闲鱼` → 返回 `"购物其它"`。
    4. 否则返回 `missing`。
- 若 `defs.tables` 未声明上述保留键，引擎直接使用内置冻结表（语义与 `mapping.rs` 逐字一致）；若声明则须为标准表结构且以声明序求值。
- 输入文本来源：a11y `BillDetail` 优先 `商品`/`商品名称`/`交易说明` 否则 `note`；通知取 `note`；微信红包固定 `"红包"` / `"礼金红包"`。

### 7.15 通知闸门冻结词表（`lib.rs`）

- `NOTIF_EXPENSE` = `["支付成功", "付款成功", "成功付款", "已成功付款", "扣款成功", "交易成功", "已支付", "购买成功", "支出"]`
- `NOTIF_INCOME` = `["收款到账", "收款成功", "已成功收款", "入账", "的收入"]`
- `NOTIF_RECEIVE_STRONG` = `["已成功收款", "收款成功", "收款到账"]`（只用于定向豁免「转入」与营销词；刻意不含宽泛的「入账」「的收入」，避免理财/基金自动转入被误记收入）
- `NOTIF_DENY_STATUS` = `["退款", "退回", "待支付", "待付款", "未支付", "支付失败", "付款失败", "交易失败", "交易关闭", "订单已关闭", "已取消", "验证码", "物流", "派送", "签收", "发货", "账单提醒", "还款", "提现", "转出", "取出", "充值", "转入", "提额", "额度", "报告", "收益", "先用后付"]`
- `NOTIF_DENY_MARKETING` = `["优惠券", "消费券", "红包", "立减", "满减", "抽奖", "积分"]`
- `subscription_notification_content_allowed(joined: string) -> bool`（Rust 与 Python 逐字等价）：
  1. `received_strong = NOTIF_RECEIVE_STRONG` 任一词包含于 `joined`。
  2. 遍历 `NOTIF_DENY_STATUS`：命中 `k` 时仅当 `k == "转入" && received_strong` 豁免，其余 27 词在任何情况下绝不豁免，直接返回 `false`。
  3. `txn = NOTIF_EXPENSE` 任一词命中 `joined` 或 `received_strong`。
  4. 若 `!txn` 且 `NOTIF_DENY_MARKETING` 任一词命中 `joined` 返回 `false`；否则返回 `true`。

---

## 8. OCR 专属契约（全量冻结词表、几何候选与诊断）

### 8.1 保守币种分类与冻结 `ISO_4217_ACTIVE`

- **无全局默认 CNY**：每条 OCR 规则必须显式声明 `template`（合法 `ISO_4217_ACTIVE` 3 位大写代码或显式 `null`）。官方 v2 配置：19 条中文规则 `"CNY"`；2 条英文规则（`wechat.ocr.pay_detail_en`、`wechat.ocr.receive_detail_en`）`null`。
- **冻结 `ISO_4217_ACTIVE`（163 项，与 `ocr.rs` 逐字一致，去旧 `HRK`，`PKR` 唯一）**：
  ```text
  AED AFN ALL AMD ANG AOA ARS AUD AWG AZN BAM BBD BDT BGN BHD BIF BMD BND BOB BOV
  BRL BSD BTN BWP BYN BZD CAD CDF CHE CHF CHW CLP CNY COP COU CRC CUP CVE CZK DJF
  DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GNF GTQ GYD HKD HNL HTG
  HUF IDR ILS INR IQD IRR ISK JMD JOD JPY KES KGS KHR KMF KPW KRW KWD KYD KZT LAK
  LBP LKR LRD LSL LYD MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MXV MYR MZN
  NAD NGN NIO NOK NPR NZD OMR PAB PEN PGK PHP PKR PLN PYG QAR RON RSD RUB RWF SAR
  SBD SCR SDG SEK SGD SHP SLE SOS SRD SSP STN SVC SYP SZL THB TJS TMT TND TOP TRY
  TTD TWD TZS UAH UGX USD USN UYU UZS VED VES VND VUV WST XAF XCD XCG XOF XPF YER
  ZAR ZMW ZWG
  ```
- **符号扫描 `scan_symbols`（`¥`/`￥` 明确不参与扫描）**：
  - `€`→`EUR`、`£`→`GBP`、`円`→`JPY`、`₩`→`KRW`、`฿`→`THB`、`₹`→`INR`、`₽`→`RUB`、`₺`→`TRY`。
  - `$` 前缀（大小写不敏感、左边界非 ASCII 字母数字）：`US$`→`USD`、`HK$`→`HKD`、`NT$`→`TWD`、`AU$`/`A$`→`AUD`、`CA$`/`C$`→`CAD`、`SG$`/`S$`→`SGD`；无匹配前缀置 `bare_dollar = true` → `CurrencyAmbiguous`。
- **ISO / `RM` 扫描**：连续 3 位大写 ASCII 且左右非 ASCII 字母：`RMB`→`CNY`，其余仅收集 `ISO_4217_ACTIVE` 内代码，**未知三字母 ISO（如 `XYZ`）直接忽略**；独立 `RM`（左右非 ASCII 字母）→ `MYR`。
- **拉丁币种词表 `LATIN_CURRENCY_WORDS`**（按 ASCII 小写分词连续子序列匹配）：
  - `us dollar` / `us dollars` → `USD`；`hong kong dollar` / `hong kong dollars` → `HKD`；`japanese yen` → `JPY`；`euro` / `euros` → `EUR`；`british pound` / `british pounds` → `GBP`；`chinese yuan` / `renminbi` → `CNY`。
- **中文币种词表 `ZH_CURRENCY_WORDS`（24 对，仅在 currency context 行扫描）**：
  - `瑞士法郎→CHF`、`新加坡元→SGD`、`印度卢比→INR`、`澳门元→MOP`、`新台币→TWD`、`人民币→CNY`、`美元→USD`、`日元→JPY`、`日币→JPY`、`港元→HKD`、`港币→HKD`、`欧元→EUR`、`英镑→GBP`、`韩元→KRW`、`澳元→AUD`、`加元→CAD`、`瑞郎→CHF`、`卢布→RUB`、`台币→TWD`、`泰铢→THB`、`越南盾→VND`、`印尼盾→IDR`、`林吉特→MYR`、`迪拉姆→AED`。
  - `ZH_AMBIGUOUS_WORDS` = `["外币", "比索", "里亚尔"]`（命中置 `ambiguous_word = true`）。
- **`NON_CURRENCY_LABELS`（47 项）**：`商户全称, 商户名称, 商户, 付款商家, 付款备注, 备注, 说明, 交易说明, 商品, 商品名称, 商品说明, 收款方, 付款方, 收款人, 付款人, 对方账号, 对方, 支付方式, 付款方式, 收款方式, 账户, 交易时间, 支付时间, 付款时间, 创建时间, 下单时间, 转账时间, 交易单号, 交易订单号, 商户单号, 付款单号, 订单编号, Merchant, Remark, Note, Memo, Description, Payee, Payer, Payment Method, Transaction No., Transaction No, Transaction ID, Order Number, Payment Time, Transaction Time, Created Time`。
- **`CURRENCY_LABELS`（5 项）**：`币种, 货币, Currency, Currency Type, 结算币种`。
- **`build_generic_excluded(ordered)`**（无 `rule_pairs` 参数，与 `ocr.rs:2856` 一致）：仅对每个 `label ∈ NON_CURRENCY_LABELS`（ASCII 标签大小写不敏感）按 `ordered.order` 查找 `find_label_occurrence`：命中则排除标签行；若无 inline 值，再排除 `same_row_right_text`（否则 `next_line_below`）的值行。
- **`classify_currency_internal(ordered, rule_pairs, template)`**（与 `ocr.rs:3105` 一致）：先调用 `let mut excluded = build_generic_excluded(ordered)`，**再在函数外层**把 `rule_pairs` 中 `field != Amount` 的 `label_line` 与 `value_lines` 追加置 `excluded[i] = true`，然后调用 `build_currency_context(ordered, rule_pairs, &excluded)`。
- **`build_currency_context(ordered, rule_pairs, excluded)`**：
  1. `seed` 集合 = 未排除且符合任一条件的行：`Amount` pair 的 label/value 行、含任意 ASCII 数字（经全角归一）的 `amount_like` 行、或 `CURRENCY_LABELS` 候选的 label/value 行。
  2. 对每个含 `seed` 行的几何行 `r`：行 `r` 内未排除且 `trim` 标量数 `<= 40` 的行置 `context = true`；相邻行 `r±1` 内未排除且 `trim` 标量数 `<= 24` 的行置 `context = true`。
  3. 若全页无任何 `amount_like` 行，所有未排除且 `trim` 标量数 `<= 32` 的行置 `context = true`。
- **判定顺序**：`bare_dollar || ambiguous_word || explicit.len() > 1` → `CurrencyAmbiguous`；`explicit.len() == 1` → 返回该 ISO；`explicit.is_empty()` → 取 `template`（须在 `ISO_4217_ACTIVE` 内，否则或 `null` → `CurrencyAmbiguous`）。**不引入 `currency_invalid` 运行原因**；账本主币不符/非法沿用既有 `OCR_STORAGE_ERROR(8)` / `OCR_CURRENCY_MISMATCH(10)`。

### 8.2 锚点、失败/否定顺序与方向规则

- **状态、OCR 探针与版本顺序（ADR-0103 / ADR-0104）**：按 §5.1 OCR 专用声明序逐条评估，先评估 `when`/成功锚点（`all_text` 与 `status_any`）；`when` 命中后，先执行规则开头连续满足 `onFail:"continue"`、`reason` 省略或为 `"ocr:FailedPage"`、且全部 check 仅为 `present`/`absent` 的 `validate` 探针，再检查 `rule.version`。探针与后续步骤共享同一条预算链和 `when` 参与行，但不保留变量帧；探针失败时，带 `reason:"ocr:FailedPage"` 成对记 `(FailedPage, validation_failed)`，省略 `reason` 成对记 `(NoRule, validation_failed)`，结束当前候选并跳过版本检查，绝不记 `VersionMismatch`。`onFail:"stop"` 不进入探针并保持 §5.1 的 `Stop` 语义。探针通过后才检查版本：`overrides.ignore_version(package)` 为真时跳过版本拒绝且 `version_unknown = false`；缺版本证据时执行并置 `version_unknown = true`；有证据且不匹配时成对记 `(VersionMismatch, no_rule_matched)` 后 `Continue`；无关页面绝不报 `VersionMismatch`。探针失败与通过后的剩余步骤都从各自确定边界继续，已消耗预算不重复扣费，也不因探针改写原有 trace、`version_unknown` 或诊断聚合顺序。
- **英文整行否定守卫 `NEGATION_TOKENS`（19 词）**：`not, no, never, unpaid, unreceived, failed, fail, failure, pending, waiting, cancelled, canceled, refunded, refund, declined, expired, closed, void, voided`。同一行出现任一词即令正向锚点失效；`none_text` 使用无守卫 token 子序列匹配。
- **冻结方向锚点集合**：
  - `GENERIC_EXPENSE_ANCHORS` = `["交易成功"]`
  - `ZH_EXPENSE_ANCHORS` = `["支付成功", "付款成功", "扣款成功", "消费成功", "已支付", "交易成功", "付款完成"]`
  - `ZH_INCOME_ANCHORS` = `["收款成功", "收款到账", "已到账", "已收款", "已存入零钱"]`
  - `ZH_ANY_SUCCESS_ANCHORS` = `ZH_EXPENSE_ANCHORS ∪ ZH_INCOME_ANCHORS`
  - `MERCHANT_TRANSFER_DIRECTION`：`expense_anchors = ZH_EXPENSE_ANCHORS`，`income_anchors = ["商家转账"] ∪ ZH_INCOME_ANCHORS`，`english = false`
  - `EN_DIRECTION`：`expense_anchors = ["Payment Successful", "Payment Completed"]`，`income_anchors = ["Payment Received", "Payment Received Successfully"]`，`english = true`
- **6 条官方 OCR 规则基准参数（`ocr.rs::OCR_RULES`）**：

| `id` | `version_prefix` | `all_text` | `status_any` | `currency` | `page_kind` | `emit_kind` | `locale` |
|---|---|---|---|---|---|---|---|
| `wechat.ocr.pay_detail` | `"8.0."` | `["支付成功"]` | `[]` | `"CNY"` | `PaySuccess` | `expense` | `zh` |
| `wechat.ocr.merchant_transfer` | `"8.0."` | `["商家转账"]` | `[]` | `"CNY"` | `TransferSuccess` | `income` | `zh` |
| `wechat.ocr.bill_detail` | `"8.0."` | `["账单详情"]` | `[]` | `"CNY"` | `BillDetail` | 按方向 | `zh` |
| `alipay.ocr.bill_detail` | `null` | `[]` | `["账单详情", "支付成功"]` | `"CNY"` | `BillDetail` | 按方向 | `zh` |
| `wechat.ocr.pay_detail_en` | `"8.0."` | `["Amount"]` | `["Payment Successful", "Payment Completed"]` | `null` | `PaySuccess` | `expense` | `en` |
| `wechat.ocr.receive_detail_en` | `"8.0."` | `["Amount"]` | `["Payment Received", "Payment Received Successfully"]` | `null` | `ReceiveSuccess` | `income` | `en` |

- **`resolve_direction_rule`**：
  - `explicit_sign == Minus`：英文模式下若同时命中 `income` → `DirectionAmbiguous`，否则 `Expense`。
  - `explicit_sign == Plus`：英文模式下若同时命中 `expense_strong` → `DirectionAmbiguous`，否则 `Income`。
  - `explicit_sign == None`：强支出与收入同时命中 → `DirectionAmbiguous`；否则优先级 `expense_strong > income > expense_generic`；均无 → `DirectionAmbiguous`。
- **备注拼接**：`merge_merchant_remark_note(merchant, remark)` 在两者均非空且不同时以 `" · "` 连接；两者均空时 `note = ""`。

### 8.3 几何排序、标签候选提取、独立金额行与诊断

- **`OrderedLines`（ADR-0104）**：`height = max(bottom - top, 1)`；`sameRow` 在垂直重叠 `overlap > 0` 时仅判 `overlap * 2 >= min(height)`，否则判 `|centerY1 - centerY2| <= min(height)`；初排按 `(top + bottom, left, top, index)`，依次为每行遍历**全部已有行**查找首个同行，行序按成员 `(top, bottom, left, index)` 字典序最小元组排序，行内按 `(left, top, index)` 排序。生产 OCR 行的坐标已是 `i32`；模拟器把任意 `i64` fixture 坐标夹紧到 `COORD_CLAMP = 536_870_911 = i32::MAX / 4`、`conf_permille` 夹紧到 `0..=1000` 后以 `i32::try_from` 窄化（禁用 `as`）。`OrderedLines` 内部的差、中心与重叠中间量使用 `i64`，故即使原生坐标接近 `i32` 极值也不溢出。
- **有序 OCR 源与原始下标**：`time(builtinPage|englishOcrTime)` 先按几何阅读序解包 `(origIdx, text)`，解析结果和参与行始终回填原始 `origIdx`；`eval_when` 只在 `source == "ocr.lines"`（以及 OCR 模式省略 `source` 的默认 `OcrLines`）按几何序取首个命中，`value:<subset>` 与普通数组保持自身顺序。多命中置信度统计继续使用原行下标，夹紧后的 `min_conf_permille` 对应真实参与行。
- **`find_label_occurrence(text, label, ci)`**（与 `ocr.rs:1739` 一致）：对 `t = text.trim()` 做前缀匹配（`ci` 时 ASCII 小写比较）；余串为空或全由 `[:： \u3000\t]` 组成返回 `Some(None)`；首字符须属于分隔符（`:： \u3000\t`）、值首字符（ASCII 数字或 `+-−－＋$¥￥€£₩฿₹₽₺`）或 `label` 以 `'.'` 结尾且首字符 ASCII 字母数字；计算 `remainder = rest.trim_start_matches([':', '：', '.', ' ', '\u{3000}', '\t']).trim()`（**含尾部 `.trim()`**），空则返回 `Some(None)`，否则返回 `Some(Some(remainder))`。
- **`extend_continuation(ordered, last_idx, terminal?, maxLines = 8)`**（用于 `ocr.continuation`、`extract.ocrContinuation` 与 `select.anchor.ocr.continuation`；**无 `terminal` 默认模式对应 `ocr.rs:2091::extend_order_continuation` 匹配规则，`maxLines = 8` 上限、`terminal` 停止与单空格拼接为 v2 泛化扩展**）：
  - **`terminal` Cond 约束（元素级 Cond）**：与 `select.where` 一致，**必须省略 `source`**（显式填写 → 静态 `invalid_json`）；仅允许逐元素文本谓词（`exact`/`contains`/`prefix`/`suffix`/`absentExact`/`absentContains`/`absentPrefix`/`token`/`tokenGuarded`）及其 `all`/`any`/`none`/`not` 组合（禁止 `count`/`first`/`nth`/`unique`/`intCmp`/`valueEq`/`in`/`notIn`/`notPrefix`/`notContains`）；恒以当前候选行原始文本 `next.text` 作为求值对象。
  - 若 `last_idx` 越界或 `missing` 返回 `missing`。设 `last_line = ordered.lines[last_idx]`、`lh = height(last_line)`、`last_row = ordered.row_of[last_idx]`、`pos` = `last_idx` 在 `ordered.order` 中的下标、`out = last_line.text.trim()`、`count = 1`。
  - 逐 `next_idx` ∈ `ordered.order[pos + 1 ..]`：
    1. 若 `ordered.row_of[next_idx] <= last_row`：`continue`。
    2. 若 `count >= maxLines`：`break`。
    3. 设 `next = ordered.lines[next_idx]`、`trimmed = normalize_fullwidth_ascii(next.text.trim())`。
    4. 若指定 `terminal` Cond 且以 `next.text` 求值返回 `true`：`break`。
    5. 若未指定 `terminal`（默认订单号续行模式）：若 `trimmed.is_empty()` 或存在非 `(is_ascii_alphanumeric || is_whitespace || '-')` 字符：`break`。
    6. 几何门槛：`next.top < last_line.bottom - lh || next.top > last_line.bottom + lh * 3 || (x_overlap(last_line, next) <= 0 && |next.left + next.right - last_line.left - last_line.right| > max(last_line.right - last_line.left, lh * 3))` → `break`。
    7. 若未指定 `terminal` 直接 `out.push_str(&trimmed)`；指定 `terminal` 时以单空格 `" "` 拼接 `trimmed`；`count += 1`。
  - 返回 `out`。
- **`same_row_right_text(ordered, label_idx)`**：同行其他非空行中满足 `o.left >= label.right - lh` 者按 `(left, idx)` 排序以单空格拼接。
- **`next_line_below(ordered, label_idx)`**：从 `label_row + 1` 起找 `row_top >= label.top + lh / 2` 的行；行内候选须非空且满足 `degenerate || overlap > 0 || center_diff <= max(label_w + cand_w, lh * 3)`（`center_diff = |cand.left + cand.right - (label.left + label.right)|`）；取 `score = min(-overlap, center_diff)` 最小者。
- **`extract_label_candidates(ordered, label, ci)`**：按 `ordered.order` 逐行优先级：**inline（非空） → `same_row_right_text` → `next_line_below`**。
- **时间与订单标签**：
  - `ZH_TIME_LABELS` = `["支付时间", "交易时间", "付款时间", "创建时间", "下单时间", "转账时间"]`
  - `EN_TIME_LABELS` = `["Payment Time", "Transaction Time", "Created Time"]`
  - `ZH_ORDER_LABELS` = `["交易单号", "交易订单号", "交易号", "商户单号", "订单编号", "付款单号"]`
  - `EN_ORDER_LABELS` = `["Transaction No.", "Transaction No", "Transaction ID", "Order Number"]`
- **独立金额行（绑定 `extract.kind: "standaloneAmount"`，ADR-0103）**：
  - `STANDALONE_AMOUNT_CONTEXT_ANCHORS`（23 项）= `["账单详情", "商家转账", "支付时间", "交易时间", "付款时间", "下单时间", "转账时间", "付款方式", "支付方式", "收款方式", "商品说明", "当前状态", "商户名称", "商户全称", "付款商家", "收款方", "转账金额", "交易单号", "交易订单号", "商户单号", "付款单号", "订单编号", "付款备注"]`。
  - `extract_standalone_amount(text)`：经全角归一后，仅允许可选符号（`+`/`-`）+ 可选币种符号（`¥￥$€£₩฿₹₽₺`）+ 整数（可标准 3 位千分位）+ `.` + 恰 2 位小数 + 可选尾 `元`/货币符号；再调用 `extract_signed_amount`。
  - 规则调用执行契约（仅 `mode == "ocr"`，`onMultiple` 仅允许省略或 `"reject"`）：排除集 = `build_generic_excluded(&ordered)` ∪ `params.excludePairs` 全部 `labelLine`/`valueLines`（越界索引安全忽略）；按 `ordered.order` 跳过排除行调用 `extract_standalone_amount`；`has_standalone_amount_context` 逐字对标 `ocr.rs:3215-3221`，按 `ordered.lines` 顺序遍历**全部行（含被排除行）**做大小写敏感 `line.text.contains(anchor)` 短路检查（显式 `contextAnchors: []` 恒为 `false`）；`>1` 命中固定成对记 `(MultipleAmounts, extract_ambiguous)` 并结束当前规则、`Continue`；`0` 命中或 `!has_standalone_amount_context` 固定成对记 `(NoAmount, amount_invalid)`（不写 `extract_missing` 进 OCR 槽位）；唯一命中将 `idx` 追加至参与行参与 `min_conf_permille` 计算。
- **诊断字段（不改 `OcrParsed` 公共结构，经 additive `OcrEvalDiag`/`OcrParsedWithDiag`/`parse_ocr_candidates_with_diag` 输出，ADR-0103）**：
  - 参与行集合（从 v2 规则执行踪迹收集）：`when` 命中的 `all_text`/`status` 行 + 规则内 `select`/`ocr` 命中的全部 label 行与 value 行 + 独立金额行 + `time` 命中的时间行 + `direction` 命中的方向行 + `ocrOrderId` 命中的订单行。
  - `min_conf_permille`：参与行最低 `conf_permille` 经 `clamp(0, 1000)`（无参与行则 1000）。
  - `low_confidence`：`min_conf_permille < 600`；仅作诊断 note，不拒绝。
  - `rule_id`：命中规则的稳定 `id`（v2 订阅写入 `OcrEvalDiag.rule_id`，`OcrParsed.rule_id` 保持 `None`）；`version_unknown`：沿用 v1 §4.9 收窄语义；`ocrDiag.error` 严格取 `OcrParseError::name()`（覆盖禁用为小写 `"scene_disabled"` / `"mode_disabled"`）。
- **13 变体 `OcrParseError` → 诊断/聚合完整冻结表（唯一事实源，ADR-0103）**：
  - 待聚合槽位以 `(OcrParseError, ReasonCode)` **成对存储**，优先级：`1 (前置闸门立即终止) > 2 (覆盖阻断立即终止) > 3 (同级首个) > 4 (FailedPage) > 5 (VersionMismatch) > 6 (NoRule)`；最终 `ocrDiag.error` 与 `reasonCode` 恒取**同一获胜槽位**。
  - 6 项 `ocr:<Variant>` 诊断令牌（`"ocr:FailedPage"`、`"ocr:MultipleAmounts"`、`"ocr:NoAmount"`、`"ocr:NoTime"`、`"ocr:CurrencyAmbiguous"`、`"ocr:DirectionAmbiguous"`）在 `onFail: "continue"` 下将 `(<Variant>, validation_failed)` 成对写入待聚合槽位并继续后续候选，在 `onFail: "stop"` 下立即终止后续候选并返回对应 `Err(<Variant>)`（`reasonCode: "stopped_by_rule"`）；命中令牌时 `reasonText` 恒为 `null`。非金额字段 `extract_ambiguous` 不映射 `MultipleAmounts`，终态归类 `NoRule` / `reasonCode: "extract_ambiguous"`。

| `OcrParseError` 变体（共 13 项） | 优先级 | `outcome`（常规 / `stop`） | `ocrDiag.error` | `reasonCode`（常规 / `ocr:<Variant>` 令牌 / `stop`） | `reasonText` | `versionUnknown` |
|---|---|---|---|---|---|---|
| `NoText` | 1 | `"no_match"` | `"NoText"` | `"no_text"` | `null` | `false` |
| `UnsupportedPackage` | 1 | `"no_match"` | `"UnsupportedPackage"` | `"unsupported_package"` | `null` | `false` |
| `ListPage` | 1 | `"no_match"` | `"ListPage"` | `"list_page"` | `null` | `false` |
| `SceneDisabled` | 2 | `"blocked"` | `"scene_disabled"` | `"scene_disabled"` | `null` | 同命中规则 |
| `ModeDisabled` | 2 | `"blocked"` | `"mode_disabled"` | `"mode_disabled"` | `null` | 同命中规则 |
| `MultipleAmounts` | 3 | `"no_match"` / `"stopped"` | `"MultipleAmounts"` | 金额 `extract`/`standaloneAmount` 歧义 → `"extract_ambiguous"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `CurrencyAmbiguous` | 3 | `"no_match"` / `"stopped"` | `"CurrencyAmbiguous"` | `"currency_ambiguous"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `DirectionAmbiguous` | 3 | `"no_match"` / `"stopped"` | `"DirectionAmbiguous"` | `"direction_ambiguous"` 或 `"direction_conflict"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `NoTime` | 3 | `"no_match"` / `"stopped"` | `"NoTime"` | `"time_invalid"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `NoAmount` | 3 | `"no_match"` / `"stopped"` | `"NoAmount"` | `"amount_invalid"`（`emit.amount` 缺失/0 元或 `standaloneAmount` 0 命中/缺上下文）/ 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `FailedPage` | 4 | `"no_match"` / `"stopped"` | `"FailedPage"` | 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `VersionMismatch` | 5 | `"no_match"` | `"VersionMismatch"` | `"no_rule_matched"`（33 项枚举不含 `version_mismatch`，由 `ocrDiag.error` 区分） | `null` | `false` |
| `NoRule` | 6 | `"no_match"` / `"stopped"` | `"NoRule"` | 无规则命中 → `"no_rule_matched"`；非金额 `extract_ambiguous` → `"extract_ambiguous"` / 无令牌 `stop` → `"stopped_by_rule"` | 非令牌文本或 `null` | `false` |

---

## 9. 全 App P1 护栏、系统集合与账户归一发生点

### 9.1 `CANONICAL_APPS`（`catalog.rs` 权威）与 P1 护栏

`CANONICAL_APPS` 保留 10 个应用的 canonical 场景/包名事实源供社区与第三方规则包复用，但它不再是 `rule-pack-v2` 允许写入的唯一包列表；官方 v2 规则包自 v5 起只维护支付宝、微信、京东、美团与大众点评 4 个核心 App。全部第三方 App 可按以下 P1 规则进入 `packageNames`：

- 通用基础护栏：`catalog::is_valid_pkg_spec(spec)` 通过、含点号；终止点前缀去尾点后至少两段；禁自家 `com.cxincx.rstar` 及祖先/子包；ASCII 小写含 `systemui`/`inputmethod` 或覆盖 `com.android.systemui` 的前缀（如 `com.android.`）拒绝；非 canonical 前缀不得覆盖任一 canonical spec（如 `com.tencent.`、`com.eg.` 拒绝）。`com.android.vending`、`com.android.chrome` 等精确包合法。
- 按模式护栏：`a11y` 允许通过基础护栏的非 canonical 两段以上前缀；`notice`/`ocr` 对非 canonical App 只允许精确包名。同一 App 只要存在 `notice` 或 `ocr` 规则，非 canonical 前缀即静态拒绝；canonical 前缀不在此限。
- 静态唯一包上限：同一 pack 跨 App 去重后的 `packageNames` 最多 100 个，第 101 个 → `invalid_json@apps`。
- 运行期集合上限：`compute_sets` 按当前规则模式再次过滤，`watch`/`notice`/`ocr` 三类集合各最多 512 项；超限截断并向 `WatchedRefresh.warnings` 追加 `watched_set_limit_exceeded` / `notice_set_limit_exceeded` / `ocr_set_limit_exceeded`。系统内置初始集合仍先进入对应集合，再应用硬上限。

| `key` | `packageNames`（精确/前缀 spec） | 内置 `watch` | 内置 `notice` | 内置 `ocr` |
|---|---|---|---|---|
| `alipay` | `com.eg.android.AlipayGphone` | 是 | 是 | 是 |
| `wechat` | `com.tencent.mm` | 是 | 是 | 是 |
| `jd` | `com.jingdong.app.mall`, `com.jd.jrapp`, `com.jd.waimai` | 是 | 是 | 否 |
| `taobao` | `com.taobao.taobao`, `com.tmall.wireless` | 是 | 否 | 否 |
| `meituan` | `com.sankuai.`, `com.dianping.v1` | 是 | 是（`meituan`/`takeoutnew`/`dianping.v1`） | 否 |
| `pdd` | `com.xunmeng.pinduoduo` | 否 | 否 | 否 |
| `dcep` | `cn.gov.pbc.dcep` | 否 | 否 | 否 |
| `unionpay` | `com.unionpay` | 否 | 否 | 否 |
| `douyin` | `com.ss.android.ugc.` | 否 | 否 | 否 |
| `mybank` | `com.mybank.android.phone` | 否 | 否 | 否 |

- `compute_sets` 动态增补机制不变，但官方 v2（v5 起）只覆盖 4 个核心 App：安装官方 v2 后 `watch`（9 包/5 App）、`notice`（8 包）与 `ocr`（2 包）集合均与内置初始集合一致，不再增补拼多多/数字人民币/云闪付/抖音/网商银行；这些 App 由社区/第三方 v2 规则包经 P1 护栏适配。UI、同意说明与发布说明如实写 4 App，并由门禁做安装前后快照断言。

### 9.2 账户归一发生点（golden 对齐 `ParseOutcome`）

| 场景 | `ParseOutcome.account_name` 发生点 | 规则要求 |
|---|---|---|
| 支付宝 / 网商 | `parse_alipay` 内已调 `alipay::normalize_account`（`余额`/`账户余额` → `支付宝`，含 `邮储银行信用购` → `花呗`） | 在规则 `map` 内完成归一 |
| 微信通用（a11y/notice） | 返回 `wechat::find_account` 原值（如 `零钱`/`零钱通`）；由 bridge `auto.rs::canonical_account_name` 归一为 `微信零钱`/`微信零钱通` | 规则保留原值，不提前归一 |
| 微信红包 | `build_red_packet_outcome` 直接输出 `微信零钱`/`微信零钱通` | 规则直接输出长名 |
| 拼多多 | `parse_pdd` 收尾 `多多钱包余额` → `多多钱包` | 在规则收尾 `map` 内归一 |

- 两项旧 `auto_rules.ini` 覆盖（O6 / ADR-0103）：`extra_ali_activities` 由 bridge 合入 `PageInput`（`a11y.extraActivities`）供 v2 `a11y` 规则读取；`category_overrides` 仅在 v2 `a11y` 与 `notice` 命中且 `draft.is_some()` 后按 `note` 关键词覆盖 `category_name`（优先于规则 `categoryHint`），**OCR 不应用**。

---

## 10. 错误码矩阵、旧客户端拒码与运行原因映射

### 10.1 静态校验稳定错误码

复用 v1 §7.1 全部 10 个稳定码（`invalid_json`、`json5_unsupported`、`zip_unsupported`、`file_too_large`、`invalid_utf8`、`unsupported_schema`、`min_engine_too_new`、`unsupported_rule_feature`、`invalid_scene`、`too_many_rules`），**仅新增 1 个稳定码**：

| 错误码 | 触发场景 | 字段路径 |
|---|---|---|
| `min_engine_required` | `schema == 2` 且 `minEngine` 缺省或 `< 2` | `minEngine` |

### 10.2 解析器拒码矩阵（schema 优先）

| 解析器 | 输入 | 首个稳定码 | 字段路径 |
|---|---|---|---|
| 当前 App | `schema: 1`（即使同时混入 v2 键或未知键） | `unsupported_schema` | `schema` |
| 当前 App | `schema: 3` / `schema: 0`（即使同时含未知键） | `unsupported_schema` | `schema` |
| 当前 App | `schema` 缺失或非数学整数 | `invalid_json` | `schema` |
| 当前 App | `schema: 2` 顶层含未知键 | `unsupported_rule_feature` | 顶层首个未知键 |
| 当前 App | `schema: 2` 嵌套对象含未知键 | `unsupported_rule_feature` | 嵌套对象首个未知键 |
| 当前 App | `schema: 2` 且 `minEngine` 缺省或 `< 2` | `min_engine_required` | `minEngine` |
| 当前 App | `schema: 2` 且 `minEngine > 2` | `min_engine_too_new` | `minEngine` |
| 当前 App | 完整 `schema: 2` 非官方包 `emit.sourcePolicy != "default"` | `invalid_json` | `apps[0].rules[0].emit.sourcePolicy` |

### 10.3 运行期内部原因码（仅诊断/模拟器，不改公共结果码）

| 原因码 | 触发点 |
|---|---|
| `no_match` / `no_rule_matched` | 条件未命中或无候选规则 |
| `no_text` / `own_ui` / `ignored_page` / `unsupported_package` / `list_page` / `notification_gate` | §5.2 模式不可关闭闸门（`a11y` 详情页为命中后硬闸门） |
| `disabled_by_override` / `scene_disabled` / `mode_disabled` | 覆盖/禁用阻断 |
| `selector_missing` / `selector_ambiguous` / `anchor_not_found` / `anchor_ambiguous` | `select` 未命中或 `require` 歧义 |
| `transform_failed` / `value_too_long` | `transform` `require:true` 未命中或标量 > 4096 |
| `extract_missing` / `extract_ambiguous` / `number_overflow` / `amount_invalid` / `template_failed` | `extract`/模板/金额校验失败 |
| `map_missing` | `map` `onMissing:"reject"` |
| `direction_missing` / `direction_ambiguous` / `direction_conflict` | `direction` 缺失/冲突 |
| `time_invalid` / `detail_stale` | `time` 非法或详情 > `DETAIL_STALE_MS` |
| `ocr_anchor_missing` / `currency_ambiguous` | OCR 锚点缺失或 §8.1 币种歧义（无 `currency_invalid`） |
| `validation_failed` / `stopped_by_rule` | `validate` 失败（`onFail:"continue"` / `"stop"`） |
| `budget_exceeded` | 规则/包/全局预算或 `take:"all"` 超 256 |

---

## 11. 官方 v2 单轨 Feed 与发布约束（r3 摘录）

- **单轨 URL（4 条，Rust/Dart 四个常量完全一致）**：
  1. `https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json`
  2. `https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json`
  3. `https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json`（canonical `officialUrl`）
  4. `https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json`
- **`official.check.json`**：单行 `{"id":"rstar.official","version":<n>}\n`（≤ 64 KiB，不含 `schema`/`minEngine`/sha）；`official.json` 的 `checkUpdateUrl` 固定为相对 `"official.check.json"`。官方 v2 包 `version` 从 `2` 起；Release tag 固定 `rules-feed-v2`（5 资产 + `release-assets.sha256`）。
- **同意版本（r3 + P2=A）**：`kRulesFeedConsentVersion = 1`；首次启动提示后弹一次 v2 同意说明；拒绝/撤回不请求 v2 URL，随包种子或本地已有 v2 包仍可离线使用。
- **随包官方 v2 种子（O3①，V2-6S 必做）**：APK 随包携带与 `rules-feed/v2/official.json` 同字节的种子资产 + `.sha256`；仅在无有效官方订阅时校验 SHA 并本地安装一次，不覆盖更高版本，不撤销用户主动删除/停用。
- **无迁移 API / 仅 v2 归档（r3 + P1=A + O4）**：无 `migrate_official_subscription_source`；保留 `official_id_source_conflict`（占用官方 ID 的非官方订阅提示删除后重装）；归档上限 `OFFICIAL_ARCHIVE_MAX = 3`，**归档恢复仅接受 `schema == 2` 且 `minEngine == 2`（非 schema 2 按 `unsupported_schema` 拒绝）**，恢复默认暂挂自动更新。行为回滚 = 发布更高版本 v2 修复包或恢复上一 v2 归档。
- **V2-7（77-C）硬前置（执行前必须满足）**：`rules-feed/v2/**` 与 Release `rules-feed-v2` 已发布、owner 授权 `--remote` 通过、V2-4 真实内置 oracle 审计与 V2-5 golden/分支覆盖矩阵/独立复核通过、升级矩阵与回滚演练通过。

---

## 12. 示例与向量

- 最小可用合成示例：[`examples/minimal.json`](examples/minimal.json)
- 全特性合成示例：[`examples/full-features.json`](examples/full-features.json)
- 测试向量骨架：[`test-vectors/README.md`](test-vectors/README.md)、[`test-vectors/schema-cases.skeleton.json`](test-vectors/schema-cases.skeleton.json)（正式 `validation-cases.json` 由 V2-1 产出，`simulate-cases.json` 由 V2-2 产出）
- 冻结默认分类附录：[`references/category-expense-default.md`](references/category-expense-default.md)（147 条顺序敏感 `categoryExpense` 全量表）
- 校验和：`rule-pack-v2.sha256`（LF 原始字节 SHA-256，校验命令：`sha256sum -c rule-pack-v2.sha256`）
