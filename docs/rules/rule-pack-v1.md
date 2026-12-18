# 规则包 v1 规范（冻结）

rule-pack: v1 frozen (checksum in rule-pack-v1.sha256)

本文件是 R星记账规则包 v1 的冻结规范正文，也是规则作者、校验器、模拟器、Rust 运行时与共享测试向量的唯一事实源。所有校验规则、限额、字段顺序、运行语义、错误码、规范化与哈希向量均已冻结；实现必须与本文一致。规范语义变更须新 ADR（必要时新 schema 版本），不得原地改 v1 语义。修改本文件字节必须同步更新 `rule-pack-v1.sha256`；校验和格式为 `<64 位小写 hex>  rule-pack-v1.md`。本规范配套严格 JSON 合成示例见 `examples/minimal.json` 与 `examples/multi-version.json`；规范不含任何真实账单、商户、截图、凭据或个人数据。

## 1. 术语与范围

- **规则包（pack）**：单个严格 JSON 文件，顶层 `schema` 必须为 `1`。订阅存储的 wrapper 不是规则包；Rust 运行时忽略顶层 `updateUrl`/`checkUpdateUrl`/`author`/`supportUri`（只由 Dart 用于展示与更新流程），但校验必须接受它们并原样保留。
- **采集模式（mode）**：`a11y`（无障碍事件）、`notice`（通知监听）、`ocr`（截图 OCR）。每条规则只属于一个模式。
- **App 条目**：`apps[]` 数组元素，用 `packageNames[]` 匹配运行时包名；精确包名大小写敏感相等，前缀 spec 以 `.` 结尾并按字符串前缀匹配。同一订阅内一个 App 条目即一个应用键 `sub:<pack_id>:<app_index>`（`app_index` 为 0-based 数组下标）。
- **场景（scene）**：`apps[].scenes[]` 声明的稳定 id；`rule.scene` 必须引用同一 App 已声明的 scene。未引用 scene 在静态校验通过后丢弃（lint warning）。声明内置同名 scene id 时展示名仍取内置 l10n。
- **版本证据（version evidence）**：`VersionInfo { name: Option<String>, code: Option<i64> }`。name 证据 = name 经 ASCII trim 后非空；code 证据 = code 为 `Some(≥0)`。JNI 输入中 `versionCode < 0` 或空/全 ASCII 空白 name 归一为 `None`，name 以 ASCII trim 后存储。内置 App 的规则/行为不受版本组与手选影响。
- **主币（ledgerCurrency）**：当前账本主币的规范大写 ISO-4217 代码；仅 OCR 草稿写入时校验币种与主币一致。
- **合成数据**：示例、共享向量与测试只用合成文本、合成包名/版本、合成账本数据；不得写入真实商户、真实订单号、真实账单、截图 content、令牌或 PII。

## 2. 严格 JSON 共享层（冻结）

三端（Rust）与 Dart、Python 工具必须使用同一解析顺序、限额与错误语义；Dart 使用显式栈迭代扫描器（禁止深递归导致 `StackOverflowError` 逃逸），Python 使用显式栈迭代解析（禁止依赖 `json.loads` 默认宽松行为）。

### 2.1 字节与探针顺序

按以下顺序判定，命中即返回对应错误（错误码见 §7）：

1. **大小**：规则包原始字节 > 1 MiB（1,048,576 字节）→ `file_too_large`（读取前按文件长度即可拒绝）。订阅 wrapper 单文件 ≤ 2 MiB，wrapper 内 `pack` 原始字节仍须 ≤ 1 MiB；更新检查响应 ≤ 64 KiB（见 §6）；模拟器 CLI 的 fixture/overrides 文件 ≤ 2 MiB（见附录 A）。
2. **压缩魔数**：原始字节以 gzip `1F 8B` 或 zip `50 4B 03 04` 开头 → `zip_unsupported`。
3. **严格 UTF-8**：字节必须是合法 UTF-8，否则 `invalid_utf8`。只允许剥除文件开头的**单个** BOM（`EF BB BF`，U+FEFF）；其它位置的 BOM 非法（`invalid_json`）。
4. **字符串感知 JSON5 语法探针**：单遍状态机同时跳过双引号字符串与单引号字符串及其转义（反斜杠转义下一字符，含 `\\`、`\"`、`\'`、`\uXXXX`；字符串内换行/未闭合按当前状态交给后续严格解析），仅在字符串外识别以下 JSON5 语法特征：`//` 行注释、`/*` 块注释、单引号字符串/键、无引号对象键、尾逗号。任一命中 → `json5_unsupported`。合法 JSON 字符串值内的 `https://`、`/*...*/` 等字样不误判。
5. **严格 JSON（RFC 8259 加本规范收紧）**：拒绝注释、单引号、无引号键、尾逗号、`NaN`/`Infinity`、重复键、孤立代理、指数记法、非 UTF-8 及尾垃圾；满足 §2.2 全部限额。严格 JSON 的结构/字段错误（缺 `schema`/必填字段、旧式键或未知键、类型/长度/枚举错误等）走 §3 对应稳定错误码，不因旧式键名改判为 JSON5 语法错误；字符串值包含 JSON5 相关字样也不误判。严格 JSON 顶层必须是对象，否则 `invalid_json`（根为标量/数组仍按共享层接受，但规则包校验拒绝）。

### 2.2 严格 JSON 限额与类型

- **对象/数组项数**：对象成员数 ≤ 2000、数组元素数 ≤ 2000；第 2001 项拒绝（内部子码 `json_too_long`，公共边界归 `invalid_json`）。成员/元素按解析顺序计数。
- **字符串字节**：任意解码后的字符串（对象键与字符串值，含 `\uXXXX` 及代理对完全解码后）按 **UTF-8 字节**计 ≤ 4096；第 4097 字节拒绝（内部 `json_too_long`）。不得用 UTF-16 码元或字符数代替。
- **数字 token 文法**：`-?(0|[1-9][0-9]*)(\.[0-9]+)?`，token 总字节 ≤ 64。`-0` 合法且值为 0；拒绝 `+` 前缀、前导零（`01`/`-01`）、`.5`、`1.`、指数（`1e3`/`1E3`）、`NaN`/`Infinity`。数字按数学值解释：`-0` = 0，`1.0` = 1；整数字段要求数学值为整数且在 i64 范围内，非整数小数（如 `1.5`）或越界 → `invalid_json`。不存在浮点字段。
- **字段级整数范围**：`schema` 必须整数且等于 1；`version` 为 0..4294967295（u32 max）；`minEngine` 为非负整数且 >1 时 `min_engine_too_new`；`codes.min`/`codes.max`/`codes.any`/`excludeCodes` 为非负 i64；`version` 信封中的 `version` 见 §6。
- **类型严格**：bool 不等于 int（`true`/`false` 不得替代 0/1，反之亦然）；字符串不自动转换数字/布尔；`null` 不得替代可选字段缺省（可选字段出现且为 `null` → `invalid_json`）；对象/数组类型精确。
- **重复键**：按完整解码后的键判定；`{"a":1,"a":2}` 重复 → `invalid_json`。对象键同样受 UTF-8 4096 字节限制。
- **深度**：只计容器层数，根容器（根对象或根数组）为第 1 层；仅 `{}`/`[]` 计层；进入容器时若层数 > 32 → `json_too_deep`。标量根合法（深度 0 容器）；32 层容器（含内部标量或仅容器边界）通过，33 层拒绝。不得按“值递归深度 0..32”导致多容一层。
- **严格字符串转义**：双引号字符串允许 RFC 8259 转义（`\"`、`\\`、`\/`、`\b`、`\f`、`\n`、`\r`、`\t`、`\uXXXX`）；`\uXXXX` 代理对完整解码为一个码点，孤立高/低代理 → `invalid_json`；未转义控制字符非法。
- **空白**：仅 `0x20`、`0x09`、`0x0A`、`0x0D` 可在 token 之间/首尾出现，不得出现在 token 内部（数字、字面量、字符串内部受各自规则约束）。根值后仅可有上述空白，尾垃圾 → `invalid_json`。

### 2.3 公共错误映射

- `parse_pack_raw` 与 `parse_wrapper_bytes` 在公共边界把内部 `json_too_deep`、`json_too_long`、`unsupported_number` 与严格 JSON 语法错统一归 `invalid_json`；内部诊断/测试/lint 可保留 `detail` 子码，不新增对外稳定码。
- `file_too_large`、`zip_unsupported`、`invalid_utf8`、`json5_unsupported` 保持独立返回；`unsupported_schema`、`min_engine_too_new`、`unsupported_rule_feature`、`invalid_scene`、`too_many_rules` 由 §3 校验返回。
- 校验器/工具错误对象只含稳定码、字段路径与简短 detail，不含输入原文、绝对路径、URL/token 或敏感内容。

## 3. 规则包结构、字段表与静态校验

### 3.1 通用校验规则与顺序

- **字符串规则**：任意解码字符串（键与值）中出现 C0 控制字符 `U+0000–U+001F` 或 `U+007F–U+009F` → `invalid_json`。长度按 Unicode 标量计数（Rust `chars().count()`、Dart `runes.length`、Python 码点）。下表“ASCII trim”指仅剥除首尾 `0x09/0x0A/0x0B/0x0C/0x0D/0x20`，不 trim U+3000 或其它 Unicode 空白。
- **未知键扫描**：每个对象先按输入文档顺序扫描未知键；首个未列出键 → `unsupported_rule_feature`（含已删除字段与未来保留形状）。之后按固定字段顺序逐字段做类型/必填/长度/枚举等校验并短路返回首个错误，最后做跨字段关系。未知键扫描先于必填/缺字段检查。
- **固定字段顺序**：
  - 顶层：`schema → id → name → version → minEngine → apps → updateUrl → checkUpdateUrl → author → supportUri`
  - App：`packageNames → scenes → rules → name`
  - Scene：`id → name → nameEn → aliases`
  - Rule：`id → name → mode → scene → version → when → extract → emit → examples`
  - Version：`names → codes → excludeCodes`（`names` 内 `prefix → any`；`codes` 内 `min → max → any`）
  - When：`activityIds → excludeActivityIds → all → any → none → pageKind`（条件按数组顺序）
  - Extract：`amount → merchant → orderId → time → account → accountTo → note`（字段内 `from → type → label → take → optional`）
  - Emit：`type → amount → currency → time → merchant → note → accountFrom → accountTo → orderId → categoryHint`
  - Examples：`name → texts`
  - 数组按元素顺序、App 按数组顺序短路返回首个错误。
- **关键跨字段错误码**：`schema != 1` → `unsupported_schema`；`minEngine > 1` → `min_engine_too_new`；包内重复 rule id 在第二处 → `invalid_json`；未声明/跨 App `rule.scene` → `invalid_scene`；App 数 >50 或包内总规则数 >200 在越界元素处 → `too_many_rules`。
- **表格中“原样/trim 后”**：原样表示不改变存储内容；trim 后表示按 ASCII trim 结果存储并据此判长度/唯一性。不可截断超长值。

#### 字符串规范化表

| 字段类 | 空白与存储 | 长度/非空 | 错误码 |
|---|---|---|---|
| 顶层 `name`；App `name`；Scene `name`/`nameEn`；`aliases[]`；`author`；`pair.label`；`extract.label`；`names.prefix`；`names.any[]`；`examples[].name` | ASCII trim 后存储 | 对 trim 后结果判 1..上限且非空；不可截断；`aliases[]` 去重后互异（按 trim 后值） | 通用 `invalid_json`；Scene `aliases` 相关为 `invalid_scene` |
| `updateUrl` / `checkUpdateUrl` / `supportUri` | 原样存储；首尾出现 ASCII 空白即拒 | 原值 1..2048 Unicode 标量；控制字符全局拒 | `invalid_json` |
| `when.text`、`emit.*` 模板、`examples[].texts`、`activityIds[]` / `excludeActivityIds[]` | 原样存储不 trim；活动 ID 首尾空白不视为非法但按原值精确匹配 | 原值非空且 ≤ 各自上限（模板/文本 512，活动 ID 256）；活动 ID 唯一 | `invalid_json` |
| `id`、`packageNames[]`、`scene.id`、各种枚举、token、`emit.type` | 精确匹配，首尾空白非法 | 原值进入对应正则/长度/枚举校验 | `invalid_json`；Scene `id`/`rule.scene` 相关为 `invalid_scene` |
| URL 语义 | 只做长度/控制字符/首尾空白检查；协议/host 留给更新解析（§6） | — | — |

### 3.2 顶层字段

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `schema` | 是 | 整数，必须 = 1 | 类型/整数错 `invalid_json`；值 ≠1 → `unsupported_schema` |
| `id` | 是 | 字符串，正则 `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`，精确不 trim | 包公共 id；用于 wrapper 文件名 sha256(utf8(id)) 与更新同 id 判定 |
| `name` | 是 | 字符串，trim 后 1..200 Unicode 标量 | 展示名；不可截断 |
| `version` | 是 | 整数 0..4294967295（u32 max） | 包版本；更新要求严格前进（§6） |
| `minEngine` | 是 | 非负整数（i64 范围）；>1 → `min_engine_too_new` | 当前引擎版本 1，因此只接受 0 或 1 |
| `apps` | 是 | 数组 1..50 个对象；空数组 `invalid_json`；>50 `too_many_rules` | App 条目按声明顺序评估；总规则数 1..200 |
| `updateUrl` | 否 | 字符串 1..2048；原样；首尾 ASCII 空白即拒 | 可选更新/来源元数据；协议/host 不在此校验 |
| `checkUpdateUrl` | 否 | 字符串 1..2048；原样；首尾 ASCII 空白即拒 | 可选检查地址；相对/跨 host 合法性只在更新流程判（§6） |
| `author` | 否 | 字符串，trim 后 1..100 | 展示元数据；Rust 运行时忽略 |
| `supportUri` | 否 | 字符串 1..2048；原样；首尾 ASCII 空白即拒 | 展示元数据；仅 `https://` 可点由 UI 判定 |

未列出顶层字段 → `unsupported_rule_feature`。包内总规则数为所有 `apps[].rules[]` 之和，必须 1..200；第 201 条规则处 → `too_many_rules`。

### 3.3 `apps[]`

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `packageNames` | 是 | 数组 1..20 个唯一字符串 | 每个为合法精确包名或前缀 spec：ASCII 字符集 `[A-Za-z0-9_.-]`，长度 1..128，不以 `.` 开头、不含 `..`；以 `.` 结尾者为前缀 spec（匹配 `starts_with`），否则精确相等（大小写敏感）。重复/非法 → `invalid_json` |
| `scenes` | 是 | 数组 1..100 个对象 | 每个见 §3.4；整包 scene id 唯一；被规则引用的 scene 必须在本 App 声明 |
| `rules` | 是 | 数组 1..200 个对象，**非空**；空数组 `invalid_json` | 每个规则见 §3.5；规则 id 整包唯一；总规则数 ≤200 |
| `name` | 否 | 字符串，trim 后 1..200 | App 展示名；不可截断 |

未列出 App 字段（包括已删除的 `modes`、`icon`）→ `unsupported_rule_feature`。`apps[].rules` 不可为空；`apps[]` 不可为空。

### 3.4 `scenes[]`

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `id` | 是 | 字符串，正则 `[A-Za-z0-9_.:-]{1,128}`，精确不 trim | scene_id；整个规则包唯一（跨 App 也不得重复）；非法/重复/缺类型 → `invalid_scene` |
| `name` | 否 | 字符串，trim 后 1..100 | 当前语言中文/默认展示名；不可截断；非法文本按通用 `invalid_json` |
| `nameEn` | 否 | 字符串，trim 后 1..100 | 英文展示名；同上 |
| `aliases` | 否 | 数组 0..10 个字符串 | 每项 ASCII trim 后 1..50 且非空、按 trim 后值互异；空数组允许；非数组/超限/项非法/重复 → `invalid_scene` |

未列出 Scene 字段 → `unsupported_rule_feature`。规则引用的 scene 必须已在本 App 的 `scenes[]` 中声明；引用未声明或其它 App 的 scene（包括内置 scene id 未在本 App 显式声明）→ `invalid_scene`。声明内置同名 id 的展示名仍取内置 l10n。校验通过后未被任何规则引用的 scene 从编译结果丢弃（lint warning 提示）。

### 3.5 `rules[]`

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `id` | 是 | 字符串，正则 `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`，精确不 trim | **整包唯一**；第二处重复 → `invalid_json` |
| `name` | 否 | 字符串，trim 后 1..200 | 规则展示名；不可截断 |
| `mode` | 是 | 枚举 `a11y`、`notice`、`ocr`（精确） | 规则仅在该模式评估 |
| `scene` | 是 | 字符串，合法 scene id | 必须是同一 App 已声明的 scene.id；缺失/类型错/非法/未声明/跨 App → `invalid_scene` |
| `version` | 否 | 对象；出现不得为 `null` 且不得为空对象；键仅 `names`/`codes`/`excludeCodes`，至少一项非空（见 §3.6） | 省略=通用（`none` 组）；不可为 `null` → `invalid_json` |
| `when` | 是 | 对象；可为空对象 `{}`；键仅 `activityIds`/`excludeActivityIds`/`all`/`any`/`none`/`pageKind`（见 §3.7） | 缺失→`invalid_json`；空对象合法（但仍受模式空文本闸门等运行约束） |
| `extract` | 否 | 对象；省略合法、不得为 `null`；键仅 `amount`/`merchant`/`orderId`/`time`/`account`/`accountTo`/`note`（见 §3.8） | 省略=无提取字段；`null` → `invalid_json` |
| `emit` | 是 | 对象；键仅 `type`/`amount`/`currency`/`time`/`merchant`/`note`/`accountFrom`/`accountTo`/`orderId`/`categoryHint`（见 §3.9） | `type`、`amount` 必填；`type` 为字面量 |
| `examples` | 否 | 数组 0..5 个对象；每项仅 `name`（可选字符串，trim 后 1..100）与 `texts`（必填数组 1..50 个非空字符串，各 1..512，原样不 trim）；仅文档不参与运行 | 未知键/非法项 → `invalid_json`（项内未知键按未知扫描 `unsupported_rule_feature`）；空数组允许 |

未列出 Rule 字段（包括已删除的 `modes`、`direction`、`locale`）→ `unsupported_rule_feature`。

### 3.6 `version` 约束对象

- 省略 `version` = 通用（`none` 组）。出现时必须是对象、不得为 `null`、不得为空对象（`{}` → `invalid_json`）；键仅 `names`、`codes`、`excludeCodes`，且至少一项非空。每个部分出现时类型必须为对象/数组且非空（`names`/`codes` 至少含一个键；`excludeCodes` 数组 1..50 项）。
- `names`：对象，键仅 `prefix`、`any`，至少一项存在且非空。
  - `prefix`：字符串，ASCII trim 后存储，1..64 Unicode 标量、trim 后非空；长度对 trim 后结果判，不可截断。
  - `any`：数组 1..50 个字符串，每项 ASCII trim 后存储、1..64、trim 后非空，按 trim 后值唯一。
- `codes`：对象，键仅 `min`、`max`、`any`，至少一项存在且非空。
  - `min`/`max`：非负 i64 整数（`i64` 范围内，数学整数）；若两者都存在必须 `min <= max`，否则 `invalid_json`。
  - `any`：数组 1..50 个唯一非负 i64 整数。
- `excludeCodes`：数组 1..50 个唯一非负 i64 整数。
- 未列出键（如 `names.regex`）→ `unsupported_rule_feature`；负数/重复项/类型错 → `invalid_json`。混合声明（如 `names`+`codes`+`excludeCodes`）合法，为单一版本约束/单组。

### 3.7 `when` 条件对象

- `when` 必填对象，可为空对象 `{}`；键仅 `activityIds`、`excludeActivityIds`、`all`、`any`、`none`、`pageKind`；未列出键（如 `engine`、`pairs`、`direction`、`locale`、`scene`、`currency`）→ `unsupported_rule_feature`。
- `activityIds` / `excludeActivityIds`：出现时为数组 1..50 个字符串；每项原样存储不 trim，长度 1..256 且非空，按原值在数组内唯一（首尾空白不视为非法但按原值精确匹配）；类型/空数组/重复/超长 → `invalid_json`。
- `all` / `any` / `none`：出现时为数组 1..50 个条件对象；空数组非法（`invalid_json`）。条件对象键仅允许 `text` 或 `pair`；任何未列出键按未知键扫描 → `unsupported_rule_feature`。
  - `{ "text": "<字符串>" }`：只允许单键 `text`；值为非空字符串 1..512，原样存储不 trim；空串/超长/类型错/multi-key（同时含 `pair`）→ `invalid_json`。
  - `{ "pair": { "label": "<字符串>", "value"?: "nextLine"|"sameLine"|"nextText" } }`：只允许单键 `pair`；`pair` 对象键仅 `label`（必填字符串，trim 后 1..200、trim 后非空）与 `value`（可选，枚举精确 `nextLine`/`sameLine`/`nextText`，缺省 `nextLine`）。`pair` 非对象/缺 label/类型错/枚举错/multi-key → `invalid_json`；`pair` 内额外键 → `unsupported_rule_feature`；裸 `{}` 条件 → `invalid_json`。
- `pageKind`：若出现必须是精确枚举 `PaySuccess`、`ReceiveSuccess`、`TransferSuccess`、`BillDetail`、`Unknown` 之一，否则 `invalid_json`。`pageKind` 只覆盖输出页面类型，不参与过滤；未写时由 `emit.type` 派生：`expense`→`PaySuccess`、`income`→`ReceiveSuccess`、`transfer`→`TransferSuccess`。
- 条件语义（运行期）：`all` 每个条件都满足；`any` 任一条件满足（非空时）；`none` 任一条件都不满足。`text` 条件为任一原始文本包含该子串（大小写敏感、不 trim 原文）。`pair` 条件按 §4.3 的 label 取值算法能取得非空结果即满足。`activityIds` 非空时输入 activity 必须存在且精确等于其中一项；`excludeActivityIds` 中项等于输入 activity 时拒绝（输入无 activity 时不因该列表拒绝）。

### 3.8 `extract` 提取对象

- 可省略（省略=空提取）；出现时必须是对象、不得为 `null`；键仅 `amount`、`merchant`、`orderId`、`time`、`account`、`accountTo`、`note`；未列出键 → `unsupported_rule_feature`。每个字段值必须是对象（不得为 `null`），键仅 `from`、`type`、`label`、`take`、`optional`，未列出键 → `unsupported_rule_feature`。
- 字段内固定校验顺序 `from → type → label → take → optional`：

| 属性 | 必填 | 约束 |
|---|---|---|
| `from` | 是 | 精确枚举 `label`、`lineAfter.label`、`notice.title`、`notice.text`、`now`；缺失/类型错/枚举错 → `invalid_json` |
| `type` | 否 | 精确枚举 `string`、`decimal`、`int`、`epochMs`，缺省 `string`；其它值/类型错 → `invalid_json` |
| `label` | 仅 label 源必填 | 仅 `from` 为 `label` 或 `lineAfter.label` 时允许；字符串 trim 后 1..200、trim 后非空；缺 label → `invalid_json`；非 label 源出现 `label`（即使 `null`）→ `invalid_json` |
| `take` | 否 | 仅 label 源允许；枚举精确 `nextLine`、`sameLine`、`nextText`；缺省：`from=label` 时 `nextText`，`from=lineAfter.label` 时 `nextLine`；类型错/枚举错/非 label 源出现 → `invalid_json` |
| `optional` | 否 | 布尔（`true`/`false`），缺省 `false`；非布尔/`null` → `invalid_json` |

- `from=now` 只允许缺省 `type` 或 `type="string"`（其它 type → `invalid_json`），禁止 `label`/`take`（出现 → `invalid_json`）。`from=notice.title`/`notice.text` 禁止 `label`/`take`。
- 静态校验的阶段只检查上述类型/枚举/范围；模板变量合法性（§3.9）在 `emit` 校验时依据已声明的 extract 字段集合检查；`emit` 在 `extract` 之后校验。

### 3.9 `emit` 输出对象与模板静态语法

- `emit` 必填对象；键仅 `type`、`amount`、`currency`、`time`、`merchant`、`note`、`accountFrom`、`accountTo`、`orderId`、`categoryHint`；未列出键（包括已删除的 `item`、`channel`）→ `unsupported_rule_feature`。
- `type` 必填、必须精确字面量 `expense`、`income`、`transfer` 之一；非字符串/其它值（含带 `{` 的模板）→ `invalid_json`。
- `amount` 必填、字符串模板，原样不 trim，长度 1..512 Unicode 标量；空串/超长/非字符串 → `invalid_json`。
- 其余可选模板：若出现必须是非空字符串 1..512 Unicode 标量（原样不 trim，空串 → `invalid_json`；`null`/非字符串 → `invalid_json`）。
- **模板静态语法**（所有 `emit.amount` 与其它模板字段）：
  - 仅允许字面文本与占位符 `{var}` 或 `{var?}`。`var` 必须是已声明在 `extract` 中的字段名（`amount`/`merchant`/`orderId`/`time`/`account`/`accountTo`/`note`）或特殊变量 `now`；`{now}` 始终允许，不要求 `extract` 声明；`{var}` 指向未在 `extract` 声明的变量 → `invalid_json`。
  - `?` 只允许普通变量（不得 `{now?}`；`{now?}` → `invalid_json`）。
  - 括号内禁止任何空白字符（如 `{ amount }` 非法）；`{}`、`{{amount}}`、嵌套花括号、未闭合 `{`、多余 `}`、括号内其它字符、未知变量均 → `invalid_json`。
  - 不支持转义花括号；字面文本原样保留空格（不做 trim）；除 `{var}`/`{var?}` 外，字面文本中不得出现 `{` 或 `}`。单模板整体长度 1..512 Unicode 标量。
- `examples`：见 §3.5；顺序 `name → texts`；每项仅 `name`（可选）与 `texts`（必填）；`texts` 数组 1..50 个字符串，每项原样不 trim、1..512 且非空；`name` trim 后 1..100；空 `examples` 数组合法；仅文档，不参与校验运行求值。

### 3.10 确定性错误与首错字段路径

- 校验器必须按 §3.1 顺序返回**首个**错误；`expect.field` 需要锁定首错字段时使用路径字符串：顶层字段名（如 `author`、`supportUri`）、数组用 `name[index]`（如 `rules[0].id`）、嵌套对象用 `.` 连接。对应对象内位置无法归到具体字段时可为 `null`；未提供字段路径的断言只比较 `ok` 与 `code`。
- 所有长度拒绝不得静默截断；所有列表出现即受下限/上限约束（明确写 0.. 的如 `aliases`、`examples` 数组除外）。

## 4. 运行语义冻结（规范 = 实现 = 向量）

### 4.1 评估顺序与覆盖阻断

- 订阅 pack 按 wrapper `importedAtMs` 升序、同值按 `pack.id` 字典序升序；pack 内按 App 声明顺序；App 内按版本组顺序（§5.3）；组内按规则声明顺序；首个产出合法草稿的规则即止。
- 只有草稿产出后才执行覆盖阻断 `apply_override_block`：若规则 scene 或 mode 被用户覆盖禁用，清空草稿、标记 `blocked`（`scene_disabled` 或 `mode_disabled`）、立即返回，不回退其它规则/版本组/下一 pack/内置。无命中才进入下一 pack/内置；OCR 无内置命中→`NoRule`。
- 内置解析/OCR 前缀/`ignore_version`/空版本语义保持 ADR-0082，`common.rs` 不改；版本组/手选只作用于 v1 订阅规则。

### 4.2 运行时 ASCII trim 与页面类型

- v1 专用 ASCII trim 集合固定为 `{0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20}`；**不 trim U+3000 或其它 Unicode 空白**。用于 label 匹配/余串、`VersionInfo.name`、数值/时间/int/orderId 解析前的 trim；`when.text` 子串匹配不 trim 原文；`string` 提取值不 trim。
- `pageKind`：仅覆盖输出页面类型，不参与条件过滤；未写时按 `emit.type` 派生（`expense`→`PaySuccess`、`income`→`ReceiveSuccess`、`transfer`→`TransferSuccess`）。

### 4.3 label/pair 取值算法

- 输入文本顺序：a11y/notice 保持原文本顺序；OCR 先按 `(top, left)` 稳定排序（相同坐标保持原相对顺序）。label 按 §3.7/§3.8 已 ASCII trim 存储。
- 逐文本对原文做 ASCII trim；trim 后空串跳过：
  1. 若 trim 后整行 `== label`：
     - `take == sameLine` → 立即返回 `None` **终止整个搜索**（不再看后续文本）；
     - 否则（`nextLine`/`nextText`）→ 返回后续第一个 ASCII trim 后非空的文本（返回其 trim 后内容）；若后续没有非空文本则返回 `None`（终止）。
  2. 否则在该文本中找 `label` 首次出现位置（`find`，对原文搜索）：
     - 取 label 之后的余串，先做 ASCII trim，再反复去掉前导 `:`、`：` 与 ASCII 空白（不处理 U+3000）；若余串非空 → **立即返回余串**（不看 `take`）；
     - 若余串为空：`take == sameLine` → 立即返回 `None` 终止整个搜索；否则返回后续第一个 ASCII trim 后非空的文本；无后续非空文本则 `None`。
  3. 本行不含 label 则继续下一行；遍历完无结果返回 `None`。
- `nextLine == nextText`（两者行为一致：取后续首个非空文本）。`when` 的 `pair` 条件、`extract` 的 `label`/`lineAfter.label` 来源均使用该算法：`from=label` 缺省 take `nextText`，`from=lineAfter.label` 缺省 take `nextLine`（允许显式 `take` 覆盖）。`when.pair` 的 `value` 缺省 `nextLine`，条件满足当且仅当算法返回非空值。

### 4.4 `extract` 与值类型

- 按固定字段顺序 `amount → merchant → orderId → time → account → accountTo → note` 求值所有声明字段：所有非 optional 字段必须成功；任一失败整条规则不产出（即使模板未引用该字段）。`optional=true` 字段失败或为空 → `None`，不中止规则；optional 不改变成功值的保存。
- 来源取值：
  - `from=label` / `from=lineAfter.label`：用 §4.3 算法，label 必填，take 缺省按上节。
  - `from=notice.title`：取 `texts[0]`（无标题列表为空时为缺失）；`notice.text`：若 `texts.len() > 1` 取 `texts[1..]` 以单个 ASCII 空格连接，否则缺失。通知允许空标题+非空正文，此时 `texts[0]=""` 保留。
  - `from=now`：当前毫秒 `now_ms` 的十进制字符串（typeof string，仅默认/`string`）。
- 值类型：
  - `string`：来源原始字符串非空（`len > 0`）即成功；不 trim；全空白也成功；空串视为失败（optional → None，否则规则不产出）。提取值原样用于模板/回退，不 trim。
  - `int`：先 ASCII trim，再按 `parse_i64_ascii`：可选 ASCII `+`/`-`，随后 1 个及以上 ASCII 数字；允许前导零；`-0` → 0；不得有内部空白或下划线；结果必须为 i64 范围；失败即该字段失败。成功值规范化为十进制整数文本。
  - `decimal`：按 §4.5 的 `parse_v1_amount` 解析为分；成功后格式化为两位小数文本（负号+整数+`.`+两位，如 `-1235`→`"-12.35"`、`1234`→`"12.34"`、`5`→`"0.05"`）；解析失败即字段失败。
  - `epochMs`：按 §4.6 时间算法解析为毫秒整数文本；失败即字段失败。
- optional 字段失败/空 → `None`；非 optional 失败 → 规则不产出。

### 4.5 金额解析 `parse_v1_amount`

- 输入先 ASCII trim；可选 ASCII `+` 或 `-` 前缀；整数部为 1 个及以上 ASCII 数字；可选 `.` 后跟 0 个及以上 ASCII 数字（`12.` 合法；`.5` 拒绝）；除符号/数字/最多一个小数点外任何字符（逗号、内部空白、货币符号、科学计数、Unicode 符号、多个点等）失败。
- 分 = 整数部×100 + 前两位小数（不足补零，如 `.5` 不允许但 `0.5`→50）；第 3 位小数为 ASCII 数字且 ≥ `5` 时，按绝对值向大方向进 1 分（后续位数忽略）；负号在最后施加（如 `-12.345`→`-1235`）。
- 所有乘法/加法/进位/取负使用 checked i64 运算，任何溢出即失败；`-0` 值 0。该函数为 v1 专用，不改内置 `common::parse_amount`。
- `emit.amount` 最终解析结果必须 > 0，否则整条规则不产出（`amount_invalid`）；`extract.decimal` 只要求解析成功并格式化。

### 4.6 时间解析 `epochMs`

- 输入先 ASCII trim。若整体可按 §4.4 的 `parse_i64_ascii` 解析为 i64（可选 ASCII `+`/`-`、前导零允许），则直接把该整数作为 UTC 毫秒值（如 `+0001` → 1ms；`-0` → 0；溢出失败）。
- 否则必须严格匹配 `YYYY-MM-DD HH:MM:SS`：恰 19 个 ASCII 字符，固定分隔符 `-`、`-`、空格、`:`、`:`；无前后尾垃圾。年 `0000..9999`、月 `01..12`、日必须符合 proleptic Gregorian 月份天数与闰年规则（年份整除 400 为闰；整除 100 不整除 400 非闰；其它整除 4 为闰；因此 `0000-02-29` 合法、`0000-02-30` 非法）；时 `00..23`、分 `00..59`、秒 `00..59`。
- 该字符串按固定 **UTC+8** 本地时间解释：计算对应 UTC 毫秒 = 自 `1970-01-01 00:00:00 UTC` 起的毫秒数减去 8 小时。全程 checked 运算，溢出失败。`extract.time` 非 optional 失败→整条规则不产出；`emit.time` 失败/空/`"now"`→回退 `now_ms`。

### 4.7 模板运行规则

- 静态校验通过后才运行。`{var}`：变量值为 `None` 时该模板解析返回 `None`；`{var?}`：变量值为 `None` 时展开为空串；`{now}`：展开为当前 `now_ms` 的十进制毫秒字符串。
- **模板结果为空串一律视为解析失败/缺失**（包括 `{var?}` 全部展开空或字面文本与变量组合为空的情况）。字面文本原样保留空格，不做 trim。
- 模板解析结果定义：若任一必需 `{var}` 为 `None` 或遇到空结果语义，视为该模板解析失败；否则为完整字符串。

### 4.8 `emit` 回退表（逐项写死）

“`resolved`” = 对应 emit 字段模板解析结果；字符串“非空”一律指 `len > 0` 原样不 trim（模板解析失败或空结果视为缺失）。`extract.*` 值均为 §4.4 求值后的原样非空值或 `None`。

| emit 字段 | 取值顺序与失败行为 |
|---|---|
| `type` | 字面量决定 kind 并影响缺省 page；无模板 |
| `amount` | `resolved` 必须非空且 `parse_v1_amount` 成功且结果 > 0；否则整条规则不产出。模板解析失败/结果空串 → `template_failed`；解析失败或 ≤0 → `amount_invalid` |
| `time` | `resolved` 非空→按 §4.6 解析；解析失败/空串/`"now"`/模板解析失败→回退 `now_ms` |
| `merchant` | `emit.merchant` 非空→用；否则 `extract.merchant` 非空→用；否则 `None` |
| `note` | `emit.note` 非空→用；否则 `extract.note` 非空→用；否则 `emit.merchant` 非空→用；否则 `extract.merchant` 非空→用；否则 `""` |
| `accountFrom` | `emit.accountFrom` 非空→用；否则 `extract.account` 非空→用；否则 `None`（后续映射沿用 auto.rs） |
| `accountTo` | `emit.accountTo` 非空→用；否则 `extract.accountTo` 非空→用；否则 `None`（transfer 目标不可解析→`SkippedTransfer`） |
| `currency` | `emit.currency` 模板结果为非空→ASCII trim+ASCII 大写；否则（缺失/模板解析失败/模板结果空串）→`CNY`；仅 OCR 读取，a11y/notice 忽略（lint 警告）。其余 OCR 校验见 §4.9 |
| `orderId` | `emit.orderId` 非空→用；否则 `extract.orderId` 非空→用；否则 `None`；随后 `sanitize_v1_order_id`：ASCII trim，空→`None`；长度 1..128 且每个字符 ∈ `[A-Za-z0-9._:-]`；否则视为无效→`None`（**不合法后不再试其它模板/来源**） |
| `categoryHint` | `emit.categoryHint` 非空→用；否则 `None` |

- `V1EvalResult.order_id: Option<String>` = `sanitize_v1_order_id` 结果；`ParseOutcome.order_id` 为新增字段（同时填充 OCR 路径）。JNI 三入口（a11y/notice/ocr）优先取 `outcome.order_id`，为 `None` 时使用既有 `find_strong_order_id`/`ocr_order_id`；存库键与格式不变。
- 模板阶段失败分类：`emit.amount` 的模板解析失败或模板结果空串计为 `template_failed`；解析成功但 `parse_v1_amount` 失败/≤0 计为 `amount_invalid`。其它 emit 模板失败按上表回退，不单独终止规则。

### 4.9 模式闸门、币种与版本诊断

- **a11y**：在遍历订阅前先判 `texts` 为空或**所有文本 ASCII trim 后为空**→不产出（与 notice 一致）；再判 `is_own_ui(texts) || is_ignored_page(package, activity, texts)` 为真→无订阅命中；之后进入订阅循环。`emit.currency` 忽略。
- **notice**：`texts` 为空或所有文本 ASCII trim 后为空→不产出；允许空标题+非空正文（保留 `texts[0]=""`）；订阅包只经内容闸门 `subscription_notification_content_allowed`（拒绝词/非支付+营销词拒绝，不走内置白名单），以动态白名单为准。`emit.currency` 忽略。
- **ocr**：全行空→`NoText`；包非内置且非订阅支持→`UnsupportedPackage`；`is_list_page`→`ListPage`；币种读取 `emit.currency`：
  - 缺失、模板解析失败或模板结果为空串 → 缺省 `CNY`；
  - 否则对 `resolved` 做 ASCII trim + ASCII 大写：若 trim 后为空（如字面量全 ASCII 空白）或不是合法 ISO-4217 现行活跃 alpha-3 代码 → 存储错误 `OCR_STORAGE_ERROR(8)` / `invalid parsed currency`（模拟向量 reason `ocr_invalid_currency`）；
  - 合法 ISO-4217 但 ≠ 账本主币 `ledgerCurrency` → `OCR_CURRENCY_MISMATCH(10)` / `FX_ERR:ocr_currency_mismatch`（模拟向量 reason `ocr_currency_mismatch`）；
  - 合法且等于主币 → 产出草稿，草稿币种为规范化大写代码。非 CNY 账本必须显式提供有效 `emit.currency`（空字面量在静态校验已拒；此处指模板结果空/trim 后空等）。
  - ISO-4217 合法集合与既有活跃 alpha-3 白名单完全一致（包含常见 `CNY`、`USD`、`EUR`、`JPY` 等；旧 `HRK` 不在内；三位大写精确匹配）；白名单同 `crates/rstar-autoparse/src/ocr.rs` 的 `ISO_4217_ACTIVE`/`is_iso_currency_code`。`US`、`ZZZ` 等非法；`usd` 经运行 ASCII 大写后为 `USD` 合法。
- **`version_unknown` 收窄语义**：仅当 `!ignore_version`、手动无效（无或 stale）、自动最终命中 `none` 组，且本 App **当前模式规则**中存在至少一个约束组因缺少对应证据（需要 name 而 name 无证据，或需要 code 而 code 无证据）未参与自动匹配时为 `true`；跨模式约束组不计。只用于 OCR 诊断 notes，不改变产出/UI/阻断；`ignore_version=true` 或手动命中或命中约束组或应用无约束：`false`。
- **lint warnings（仅 Python `--lint`）**：输出 `{ok:true,warnings:[...]}` 且退出 0；谓词固定：① 无正向 `when`（`activityIds` 空且 `all` 空且 `any` 空；`none`/`excludeActivityIds`/`pageKind` 不计）；② 未被任何规则引用的 scene；③ 规则缺 `examples`；④ 非 OCR 规则写了 `emit.currency`。运行期/导入不新增 warning 返回。

## 5. 版本约束与多版本规则组（D2）

### 5.1 组定义、canonical 与哈希

- 组 = 同一订阅 App 条目内规范化 `version` 约束完全相同的规则集合；每条规则恰属一组；组内保持规则声明顺序；`first_index` = 组内规则在 App 规则数组中的最早声明索引（0-based）；省略 `version` 的规则同属 `none` 组；混合约束（如 `names`+`codes`+`excludeCodes`）为单组并保留全部字段。默认/内置 App 无版本组（`version_groups=[]`、`selected=None`、`fallback=false`）。
- 组 `kind` 统一优先级：`names_any` 非空→`names`；否则 `prefix` 非空→`prefix`；否则 `codes` 或 `excludeCodes` 任一非空→`codes`；否则 `none`（不存在 `mixed`）。
- canonical JSON 字节：UTF-8 无 BOM、无任何空白、无尾换行，键序固定：
  `{"codesAny":[<int升序>],"codesMax":<int|null>,"codesMin":<int|null>,"excludeCodes":[<int升序>],"namesAny":[<string升序>],"prefix":<string|null>}`
  - 数值十进制无前导零；缺失字段→`null`；`codesAny`/`excludeCodes` 按整数值升序；`namesAny` 按 **UTF-8 字节序升序**；字符串 JSON 最小转义仅 `"`→`\"`、`\`→`\\`，其余原样 UTF-8（控制字符已禁）；`prefix`/`namesAny` 使用 ASCII trim 后存储值。
  - 组 `id` = `sha256(canonical_utf8).hex`（64 位小写十六进制）。Rust 用 workspace 既有 `sha2 = "0.10"`（加入 `rstar-autoparse` 直接依赖边）；Python 用 `hashlib.sha256`；禁止手写哈希。
- 固定向量（三端锁定）：

| 约束 | canonical（UTF-8 字节） | sha256 |
|---|---|---|
| `none` | `{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],"namesAny":[],"prefix":null}` | `022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899` |
| `names.any=["8.0.50"]` | `{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],"namesAny":["8.0.50"],"prefix":null}` | `6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0` |
| `names.prefix="8.0."` | `{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],"namesAny":[],"prefix":"8.0."}` | `af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128` |
| `{names:{prefix:"8.0."},codes:{min:100,max:200,any:[101,100]},excludeCodes:[150]}` | `{"codesAny":[100,101],"codesMax":200,"codesMin":100,"excludeCodes":[150],"namesAny":[],"prefix":"8.0."}` | `d0fd57e1b09ca55c7091856325de1cc9e8bba5bbfe3297dc73e45c84c7b39825` |
| `names.any` 含 U+E000 与 U+1F600（😀），UTF-8 字节序 U+E000（`EE 80 80`）在 😀（`F0 9F 98 80`）前 | canonical 原样 UTF-8、不做 `\u` 转义：`codesAny/codesMax/codesMin/excludeCodes` 同上，`namesAny` 依次为 U+E000 实际字符与 `😀`，`prefix=null` | `d1df8475dbad84e395603ee9633e24f93cfff06597ea3b1aec19d8b59a981294` |

### 5.2 版本证据与自动组匹配

- 证据：name = `VersionInfo.name` ASCII trim 后非空；code = `Some(≥0)`。未知版本时 name 无证据、code 无证据。
- 自动组匹配 = **所有已声明条件 AND**：
  - `names_any` 非空：需 name 证据且 name 精确等于其中一项（大小写敏感）；
  - `prefix` 存在：需 name 证据且 `name.starts_with(prefix)`（大小写敏感）；
  - `codes.min` 存在：需 code 证据且 `code >= min`；
  - `codes.max` 存在：需 code 证据且 `code <= max`；
  - `codes.any` 非空：需 code 证据且 `code` 属于该集合；
  - `excludeCodes` 非空：需 code 证据且 `code` 不在该集合；
  - 任一已声明条件缺对应证据 → 组不匹配；`none` 组始终匹配。条件按以上全部同时成立（AND）。

### 5.3 自动排序、手动选择、ignore 与 `version_unknown`

- **自动排序**（当前模式的候选组 = 含至少一条当前模式规则的组）：tier1 有 `names_any`；tier2 有 `prefix`（同 tier 内 prefix 的 Unicode 标量长度降序）；tier3 有 codes/exclude；tier4 `none`；同 tier 按 `first_index` 升序。只对版本匹配的组逐组尝试（`none` 总匹配）；每组内按规则声明顺序仅尝试当前模式规则；组失败继续下一匹配组（含通用兜底）。未知版本只可能匹配 `none` 组；无匹配组且无 `none` → 本 pack 无结果（不回退“全部规则”）。`RuleVersionGroupDto` 输出按同一自动优先级排序，`rule_count` 为该组全部规则数（跨模式/场景）。
- **真值表（写死，按优先级判定）**：

| 情形（优先级） | 行为 |
|---|---|
| `ignore_version=true`（包级） | 忽略版本条件与分组；当前模式规则按 App 声明顺序逐条尝试；首个合法草稿→覆盖阻断（不回落）；无→下一 pack/内置；UI 禁用组行（自动行清除入口按 UI 卡）；DTO `selected/fallback` 仍按存储值 |
| 非 ignore，stored 有效（id 在本 App groups） | **只**跑该组当前模式规则（跳过版本校验，版本不匹配/未知均允许）；有合法草稿→阻断/返回；该组当前模式无规则或规则全失败→本 pack 无结果，**不回退自动组**；下一 pack/内置 |
| 非 ignore，stored 为 stale（不在本 App groups） | 按自动评估；DTO `selected=stale id`、`fallback=true`；UI 自动行选中+提示；存储保留直到点自动/选新组；同 id 约束回归则恢复手动 |
| 非 ignore，无有效手动（无存储或 stale） | 按 §5.3 自动排序逐组尝试；组失败继续下一组；命中首个合法草稿即止；全部失败→下一 pack/内置 |
| 手动组当前模式无规则/条件或提取失败 | 只跑该组，无合法草稿即结束本 pack，**不试自动组**；下一 pack/内置 |
| 场景/方式禁用 | 仅草稿产出后判；禁用→清草稿、`blocked`、立即返回，不回退 |
| 内置 App | `version_groups=[]`/`selected=None`/`fallback=false`，无手选 UI；内置行为不变；`ignore_version` 包级仍作用于同包订阅规则 |
| 同包多订阅/多 App 条目 | 选择存 `[version:<app_key>]`，`app_key = sub:<pack_id>:<app_index>`，各条目独立；pack 更新致 `app_index` 变化→新 key 无存储=自动，旧段保留为 orphan |

- `version_unknown` 按 §4.9 收窄语义执行。
- **DTO/UI 契约要点（C4 落地）**：`RuleVersionGroupDto { id, kind: "none"|"prefix"|"names"|"codes", prefix, names_any, codes_min, codes_max, codes_any, exclude_codes, rule_count }`（无 `"mixed"`；混合约束填全部结构化字段）；`RuleAppDto` 增 `version_groups`（按自动优先级排序）、`selected_version_group`（scoped 存储的非 auto 值，含 stale，与 ignore 无关）、`version_group_fallback`（selected 为 Some 且不在本 App groups）；内置 App 固定 `[]/None/false`；`RuleVersionDto.kind` 与新组共用统一优先级；`RuleCatalogDto.schema_version` 仍 1（仅进程内）。详情页仅在 `!builtin && (hasVersionConstraints || versionGroups.length > 1 || selectedVersionGroup != null || versionGroupFallback)` 显示版本规则卡，位于忽略版本卡之后、场景标题之前；自动行选中条件 `selected==null || fallback`，ignore 时组行全部禁用但若有 stored/fallback 自动行仍可点清除 orphan；新 l10n 键为 `autoRulesVersionGroupTitle`、`autoRulesVersionGroupAuto`、`autoRulesVersionGroupFallback`、`autoRulesVersionGroupIgnoreNote`、`autoRulesVersionGroupUnknownHint`、`autoRulesVersionGroupCodesRange(min,max)`、`autoRulesVersionGroupCodesAny(list)`、`autoRulesVersionGroupExcludeCodes(list)`；已装但 versionName 空/versionCode 缺失显示未知提示（手选组仍跳过版本校验）。

### 5.4 手动选择存储、写方与备份/降级

- **格式（`auto_overrides.ini` schema 仍 1，`.rstar` v3/v4 不变）**：
  - 新增可选段 `[version:<app_key>]`，段内唯一 key `version_group = <64 位小写 hex>`；`<app_key>` 合法 `[A-Za-z0-9_.:-]{1,128}`；`auto` 值等同缺省（新写方不写该段）。
  - 旧 Rust 解析器遇该段头记 `unknown_section` warning 并忽略（不影响 `ignore_version`/scene）；新解析器：非法段头→`unknown_section`；重复段后段覆盖前段并记 `duplicate_section`；重复 key 后值覆盖并记 `duplicate_key`；非法值→`invalid_value` 忽略该行；空白/`auto`→`None`。
  - `Overrides` 增 `version_group_scoped(app_key) -> Option<&str>`（精确 `appKey`，不做 `.` 后缀匹配）；`ignore_version`/scene 维持 `[app:<pkg>]` 精确→最长 `.` 后缀；`AppOverride` 不改。
- **Dart 写方 `AutoOverridesFile`**：`write({overrideKeys, ignoreVersion, scenes, String? appKey, String? versionGroup})` / `buildContent(...)`：
  - `appKey == null`：不管理任何 `[version:]` 段；
  - `versionGroup == null`：目标 `[version:<appKey>]` 段**逐字节保留**（含重复段、注释、空白、行尾），缺省不创建；切换场景/方式/ignore 传 `null`；
  - `versionGroup == "auto"`：删除全部目标 `[version:<appKey>]` 段（不写替代），保留其它 appKey/注释/orphan；
  - `versionGroup == <64hex>`：校验合法后删除全部目标段，在受管 `[app:]`/scene 段后追加规范段 `[version:<appKey>]\nversion_group = <id>\n`；非法值抛 `AutoOverridesException("invalid_value")`；
  - `_parseHeader` 识别 `^\[version:([A-Za-z0-9_.:-]{1,128})\]$`（及其它合法段/未知注释/orphan）；未知段保留不重写；本 App `[app:*]`/scene 段按原规则重建；`[meta]` 不变；256 KiB 上限/原子替换/失败回滚旧字节不变。
- **备份与降级（明确记录）**：旧 Rust 忽略 `[version:]`（warning）；旧 Dart 写方重建时丢弃未知段 → **降级旧版后手选可能丢失**（无发布版包含新格式；写入 release 说明与 ADR-0084）。`.rstar` v3/v4 原样拷贝该文件：新备份带选择；旧备份无段=自动；v1/v2 恢复保持本机规则；orphan 段占 256 KiB 预算并保留，超限 `overrides_too_large`。

## 6. 更新协议、`checkUpdatePayload` 与旧包兼容

- **入站严格解析 `parseCheckUpdatePayload`**：检查更新响应 ≤ 64 KiB；按 §2.1 的严格 UTF-8（允许单个开头 BOM）/字符串感知 JSON5 探针/严格 JSON 扫描（同限额/深度/重复键/指数/尾垃圾规则）。顶层必须是对象且**恰有**两个键：`id`（字符串，长度 1..128、非空、无控制字符）与 `version`（非负 i64 整数，数学整数）；任何不合法、重复键、指数、超限、未知键、缺键或多键 → 返回 `null`，上层回退全量检查；合法返回 `(id, version)` 元组。不得用宽松 `jsonDecode` 接受重复键/指数。
- **更新基准与检查**：链接订阅的更新基准永远是本地 wrapper 的 `sourceUrl`（不落盘包内 `updateUrl` 为基准）；文件订阅首次由包内 `updateUrl` 经用户确认后固化 `updateBaseUrl` 锚点，之后检查/全量只用锚点。`checkUpdateUrl` 只允许相对当前基准解析后仍为同 host 的 `https` 地址（端口缺省/443 归一）；绝对 URL、协议相对 `//host` 或跨 host/异协议 → 视为无效（内部稳定码 `invalid_update_url`，不请求），跳过检查直接回退全量。无可用更新地址时 UI 不出现「检查更新」，不写占位/不置灰假按钮。
- **检查与全量**：检查响应严格解析成功、`id` 与本地一致、`version <= 本地` → 「已是最新」；`version > 本地` → 全量拉取。全量拉取按 §2/§3 完整校验；要求 `id == 本地 id`（否则 `id_mismatch` 不写入）且 `version` 严格大于本地（否则 `version_not_advanced`）；失败保留旧包旧锚点；只有全量失败才向用户报错。重复 id 导入确认后也要求新 `version` 严格大于本地版本；取消不改；不按 URL 去重。
- **原子落盘与隐私**：保留既有 `enabled`/`displayName`/`sourceUrl`/`sourceKind`/`importedAtMs`/`sourceFileName`；按来源维护 `updateBaseUrl`；更新 `pack`/`version`/`updatedAtMs`/`packSha256` 后原子替换并刷新缓存/快照；已有覆盖保留（消失的 scene 成 orphan）。不自动后台重试/轮询。日志/错误/文案只显示脱敏 URL（scheme+host+path，query/fragment 隐藏，疑似 token 段打码），不写完整 URL/token/原文。v4 明文备份包含规则覆盖与订阅（含 `sourceUrl`/`updateBaseUrl` 等 URL），须向用户明确隐私提醒；不携带 token。
- **旧 wrapper / 旧包兼容（v1 未发布）**：预发布旧 wrapper（含已删字段/未知键/截断/`version:null`/未声明内置 scene 等）由 `scan_subscriptions` 归 `CorruptSubscription{error_code}`，**原文件不删不改**、不进 catalog、不参与 `active_packs`；更新/重导合法包原子替换；删除照旧。`.rstar` v3/v4 恢复含旧 wrapper 时恢复本身成功、损坏订阅不崩溃、可删除。发布说明在 C3/C4 的 `docs/maintenance/release.md` 与 `docs/history/CHANGELOG.md` 写明「预发布 v1 包须按冻结规范重导；正式版未发布旧格式包」。`v1export` 产物只是内置结构样例（不保证与内置求值等价），不是可消费订阅包。

## 7. 稳定错误码（冻结）

### 7.1 校验/导入

| 错误码 | 触发场景 |
|---|---|
| `invalid_json` | 严格 JSON 语法/限额映射错、字段类型/必填/长度/枚举/模板静态语法/数字范围/重复 rule id/重复键/孤立代理/尾垃圾/其它位置 BOM 等 |
| `json5_unsupported` | 字符串感知探针发现 JSON5 语法特征（`//`、`/*`、单引号、无引号键、尾逗号） |
| `zip_unsupported` | 原始字节为 gzip `1F 8B` 或 zip `PK\x03\x04` 魔数 |
| `file_too_large` | 规则包原始字节 > 1 MiB（或 wrapper / 更新响应 / CLI 输入超各自上限） |
| `invalid_utf8` | 非合法 UTF-8 字节 |
| `unsupported_schema` | `schema != 1` |
| `min_engine_too_new` | `minEngine > 1` |
| `unsupported_rule_feature` | 任何对象出现未列出字段/已删除字段（未知键按输入文档顺序首个） |
| `invalid_scene` | scene id 非法/重复、scene/aliases 相关形状错、`rule.scene` 缺失/非法/未声明/跨 App |
| `too_many_rules` | App 数 >50 或包内总规则数 >200（越界元素处） |

规则作者无需识别任何第三方 JSON5 专有错误码：JSON5 语法统一 `json5_unsupported`，严格 JSON 结构/字段错走本表对应码。

### 7.2 订阅/存储/更新

`too_many_subscriptions`、`rules_storage_limit`、`storage_error`、`storage_conflict`、`duplicate_subscription_id`、`version_not_advanced`、`id_mismatch`、`invalid_display_name`、`invalid_url`、`invalid_update_url`（仅内部诊断/测试稳定码，不直接显示给用户）、`not_found`、`network_error`、`timeout`、`recovery_active`、`rollback_incomplete`。

### 7.3 运行时/覆盖与 warning

- 运行时/覆盖：`overrides_too_large`、`installed_apps_failed`、`icons_unavailable`/`icons_invalid_request`（图标通道）。
- 覆盖 warning：`unknown_section`、`unknown_key`、`duplicate_section`、`duplicate_key`、`invalid_schema`、`invalid_value`、`mixed_app_override`。
- 内部诊断子码（非对外稳定码）：`json_too_deep`、`json_too_long`、`unsupported_number` 与严格 JSON 语法错在公共边界统一映射 `invalid_json`。
- 结果码语义：a11y/notice 场景或方式禁用为 `RESULT_DISABLED(4)`（不回退）；OCR 阻断为 `OCR_NOT_RECOGNIZED(0)` + `scene_disabled`/`mode_disabled`；OCR 币种非法 `OCR_STORAGE_ERROR(8)` / `invalid parsed currency`，合法但不等于主币 `OCR_CURRENCY_MISMATCH(10)` / `FX_ERR:ocr_currency_mismatch`；数值 0–5 与 0–10 既有结果码不改、不新增。

## 附录 A：测试向量信封、必需用例与 simulate/CLI 契约（规范摘录）

### A.1 信封与加载断言

- 三文件同构严格 JSON（全部走 §2 严格解析）：`{ "vectorSchema": 1, "suite": "validation" | "simulate" | "override", "spec": "rule-pack-v1", "cases": [ ... ] }`。每个 case 必须有唯一 kebab-case `id`。
- Rust/Dart/Python 加载器先断言：`vectorSchema == 1`、`suite` 匹配文件、`spec == "rule-pack-v1"`、`cases.length >=` 下限（`validation` ≥80、`simulate` ≥40、`override` ≥15）、`id` 唯一、必需 id 全部存在；空文件/漏 id 直接失败。
- 向量文件位于 `docs/rules/test-vectors/{validation,simulate,override}-cases.json`（C3/C4 创建；本 C0 不创建）。

### A.2 必需用例 id（锁定集合，至少包含）

- `validation`：`valid-minimal`、`valid-full`、`valid-multi-version`、`valid-builtin-scene-declared`、`json5-comment`、`json5-single-quote`、`json5-unquoted-key`、`json5-trailing-comma`、`zip-gzip-magic`、`zip-magic`、`invalid-utf8`、`depth-32-ok`、`depth-33-reject`、`string-4096-ok`、`string-4097-reject`、`collection-2000-ok`、`collection-2001-reject`、`exponent-reject`、`duplicate-key`、`duplicate-key-unicode-escape`、`lone-surrogate-reject`、`unknown-top`、`unknown-app`、`unknown-scene`、`unknown-rule`、`unknown-version`、`unknown-when`、`unknown-condition`、`unknown-pair`、`unknown-extract-field`、`unknown-extract-prop`、`unknown-emit`、`unknown-examples-item`、`removed-app-modes`、`removed-app-icon`、`removed-rule-modes`、`removed-emit-item`、`removed-emit-channel`、`unsupported-schema`、`min-engine-too-new`、`too-many-apps`、`too-many-rules`、`empty-rules`、`duplicate-rule-id-pack`、`duplicate-scene-id`、`rule-scene-unresolved-builtin-without-declaration`、`rule-scene-wrong-app`、`version-null-reject`、`version-empty-object-reject`、`version-negative-code-reject`、`version-min-gt-max-reject`、`when-empty-object-ok`、`pagekind-invalid-reject`、`condition-text-and-pair-reject`、`extract-take-invalid-enum`、`extract-take-non-string`、`extract-label-non-string`、`extract-now-take-forbidden`、`extract-null-reject`、`emit-type-dynamic-reject`、`emit-type-literal-ok`、`emit-template-unclosed`、`emit-template-unknown-var`、`emit-template-var-without-extract`、`emit-template-whitespace-reject`、`emit-template-optional-var`、`emit-template-now-optional-reject`、`emit-template-extra-close`、`emit-template-literal-spaces-ok`、`examples-object-ok`、`examples-unknown-field-reject`、`control-char-any-string-reject`、`overlong-name-reject-no-truncate`、`url-outer-space-reject`、`label-trim-store`、`order-unknown-before-schema`、`order-schema-before-missing-id`、`order-app0-before-app1`、`order-unknown-before-missing-required`、`number-leading-zero-reject`、`number-negative-leading-zero-reject`、`number-negative-zero-ok`、`number-plus-reject`、`number-1-0-ok`、`order-top-author-before-supporturi`、`emit-template-empty-string-reject`。
- `simulate`：`a11y-basic-expense`、`a11y-version-exact-wins`、`a11y-version-prefix-longest`、`a11y-version-codes-range`、`a11y-version-tie-declaration`、`a11y-version-mixed-constraint`、`a11y-unknown-version-generic-fallback`、`a11y-no-match-no-generic`、`a11y-manual-group-skips-version`、`a11y-manual-group-missing-mode`、`a11y-manual-group-condition-fail-no-fallback`、`a11y-ignore-version-wins-manual`、`a11y-manual-group-stale-fallback-auto`、`a11y-scene-disabled-blocks`、`a11y-mode-disabled-blocks`、`a11y-own-ui-gate`、`a11y-ignored-page-gate`、`a11y-pagekind-output-only`、`a11y-label-substring-sameline`、`a11y-amount-negative-rounding`、`a11y-time-utc8-leap`、`a11y-order-id-rule-priority`、`a11y-order-id-invalid-fallback`、`a11y-currency-ignored`、`notice-empty-title-body-ok`、`notice-all-empty-reject`、`notice-deny-status`、`notice-deny-marketing`、`notice-paid-keyword-overrides-marketing`、`notice-version-group`、`ocr-version-name-code-match`、`ocr-unknown-version-generic-only`、`ocr-currency-default-cny-mismatch-non-cny`、`ocr-currency-custom-match`、`ocr-list-page-reject`、`ocr-unsupported-package`、`multi-pack-order-imported-at-id`、`version-unknown-diagnostic-true`、`version-unknown-diagnostic-false`、`ocr-currency-invalid-iso`、`version-unknown-cross-mode-false`、`a11y-empty-texts-reject`、`a11y-all-whitespace-reject`、`a11y-when-empty-now-still-rejects-empty`、`emit-note-empty-falls-to-merchant`、`emit-orderid-empty-falls-to-extract`、`emit-orderid-invalid-sanitize-fail-fallback`、`ocr-currency-whitespace-reject`、`ocr-currency-missing-default-cny`、`ocr-currency-empty-template-defaults-cny`、`extract-string-whitespace-ok`、`time-i64-plus-leading-zero-ok`、`time-year-0000-leap-ok`、`time-invalid-0000-02-30-reject`。
- `override`：`parse-ignore-version`、`parse-version-group-scoped`、`parse-duplicate-section`、`parse-invalid-value`、`parse-mixed-ignore-keys`、`parse-orphan-scene`、`parse-unknown-section-on-version`、`write-preserve-version-on-ignore-toggle`、`write-preserve-version-on-scene-toggle`、`write-clear-version-auto`、`write-set-version-group`、`write-preserve-other-app-version-section`、`write-preserve-orphans-and-comments`、`write-omit-auto`、`write-preserve-stale-id`。

### A.3 case 形状

- `validation`：`{"id":"...","inputBase64":"<原始字节的 base64>","expect":{"ok":true|false,"code":"<稳定码>|null","field":"<首错字段路径>|null"}}`；不设 `input` 文本字段，所有输入走 `inputBase64` 原始字节；`ok=true` 时 `code` 为 `null` 或省略；`field` 仅在需要锁定首错字段/校验顺序的用例给出（如 `order-top-author-before-supporturi` 必须给出 `field`，路径如 `author`/`supportUri`/`rules[0].id`）；所有向量实现必须按 §3.1 固定顺序返回首错。
- `simulate`：`{"id":"...","packs":[{"importedAtMs":<int>,"pack":{<完整严格 v1 pack>}}],"fixture":{"mode":"a11y|notice|ocr","package":"...","activity":"...","versionName":"...","versionCode":<int>,"nowMs":<int>,"hour":<int>,"utcOffsetMs":<int>,"texts":["..."],"lines":[{"text":"...","left":<int>,"top":<int>,"right":<int>,"bottom":<int>,"confPermille":<int>}],"ledgerCurrency":"CNY"},"overrides":{"ignoreVersionPackages":["..."],"versionGroups":{"<appKey>":"<64hex|auto>"},"scenes":{"<pkg>":{"<sceneId>":{"enabled":<bool>,"modesOff":["a11y|notice|ocr"]}}}},"expect":{...}}`。`overrides` 可省略默认空；fixture 只模拟订阅 v1 规则（无内置规则；未知版本用空/全空白 `versionName` 与负 `versionCode` 表示）。
- `expect` 唯一形状（**无 `currencyMismatch` 字段**）：`{"matchedPackId":string|null,"matchedRuleId":string|null,"sceneId":string|null,"page":"PaySuccess|ReceiveSuccess|TransferSuccess|BillDetail|Unknown|None","blocked":null|"scene_disabled"|"mode_disabled","versionUnknown":bool,"draft":{"kind":"expense|income|transfer","amountCents":<int>,"occurredAtMs":<int>,"note":"...","merchant":"...","accountName":"...","targetAccountName":"...","categoryName":"...","orderId":string|null,"currency":string|null}|null,"reason":null|"<reason>"}`。
  - `draft.currency`：OCR 为规范化大写币种；a11y/notice 为 `null`。
  - `draft.note/merchant/accountName/targetAccountName/categoryName` 无→`""`；`orderId` 无→`null`；`account` 未映射保留原提取名或 `""`（按字段语义）。
  - `reason` 枚举唯一：`no_text|own_ui|ignored_page|unsupported_package|list_page|notification_gate|manual_group_missing_for_mode|manual_group_no_draft|version_not_matched|condition_failed|extract_failed|template_failed|amount_invalid|ocr_invalid_currency|ocr_currency_mismatch|no_rule_matched`。
  - 优先级：模式前置闸门（`no_text/own_ui/ignored_page/unsupported_package/list_page/notification_gate`，`page` 为 `None`、IDs/scene 为 `null`、draft 为 `null`）→ 手动组无当前模式规则 `manual_group_missing_for_mode`（IDs/scene `null`）→ 自动无匹配/无候选规则 `version_not_matched`（IDs/scene `null`）→ 有候选规则时逐条评估，未产出时记录**最后一条被评估规则**的失败阶段（when 不满足→`condition_failed`；extract→`extract_failed`；模板解析失败/空串→`template_failed`；amount 解析失败/≤0→`amount_invalid`），`matchedPackId/matchedRuleId/sceneId/page` 取该规则；手动组已有规则但全失败→`manual_group_no_draft`（IDs 取最后评估规则，保留其具体阶段信息于断言，仅需 reason 时取此码）；`no_rule_matched` 仅当没有任何候选规则且非上述情况（如 packs 为空）。
  - 覆盖阻断：`blocked` 非空、`draft:null`、`reason:null`，IDs/page 保留被阻断规则。
  - **OCR 币种分层**：非 ISO/空非法→`reason:"ocr_invalid_currency"`、`draft:null`、`blocked:null`，保留命中规则 `matchedPackId/matchedRuleId/sceneId/page`；合法 ISO ≠ `ledgerCurrency`→`reason:"ocr_currency_mismatch"`、`draft:null`、`blocked:null`，同样保留命中 ID；合法且等于主币→`draft` 含 `currency`、`reason:null`。对应 Rust：前者 `OCR_STORAGE_ERROR(8)`/`invalid parsed currency`，后者 `OCR_CURRENCY_MISMATCH(10)`/`FX_ERR:ocr_currency_mismatch`。
  - 固定示例：`ocr-currency-default-cny-mismatch-non-cny`（ledger USD，未写 `emit.currency`→CNY）expect `draft:null, blocked:null, reason:"ocr_currency_mismatch"` 且 IDs 为命中规则；`ocr-currency-custom-match`（ledger USD，`emit.currency:"usd"`→USD）expect `draft.currency:"USD", reason:null`；`ocr-currency-invalid-iso`（`emit.currency:"US"`）expect `reason:"ocr_invalid_currency", draft:null`；`ocr-currency-whitespace-reject`（`emit.currency:"   "`，schema 允许非空字符串、运行 trim 后空）expect `reason:"ocr_invalid_currency", draft:null`；`ocr-currency-missing-default-cny`（ledger CNY、未写 `emit.currency`）expect `draft.currency:"CNY", reason:null`；`ocr-currency-empty-template-defaults-cny`（已声明 optional extract 字段缺失，`emit.currency:"{merchant?}"` 展开空串→按缺失→CNY）expect `draft.currency:"CNY", reason:null`。
- `override` 用例覆盖 `auto_overrides.ini` 解析与 `AutoOverridesFile` 写入/保留/清除/回滚语义，沿用上述 15 个必需 id；override 语义由 Rust/Dart 测试消费。

### A.4 CLI 契约与 Python 工具约束

- `validate_rule_pack.py <path> [--json] [--lint]`：退出 0 = 合法（`--lint` 返回 `{ok:true,warnings}` 且退出 0）；1 = 输入内容非法（含 >1 MiB `file_too_large`、坏 UTF-8 `invalid_utf8`、JSON/schema/字段错；`--json` 输出 `{ok:false,errors:[{code,path,detail}]}`）；2 = 环境/用法错（缺参、未知参数、路径不存在、不可读、目录）。无网络、无子进程、无 `eval`。
- `simulate_rule_pack.py --pack <file> --fixture <file> [--overrides <file>] [--json]`：`--pack` 为单个 v1 pack 文件，按 `importedAtMs=0` 包装成单元素 `packs`（fixture 内 `packs` 被忽略）；`--fixture` 为 simulate case 对象（读取其 `fixture`/`overrides`，`expect` 忽略）；`--overrides` 是 JSON overrides 对象（同 case `overrides` schema），提供时**整体替代** fixture 的 `overrides`；退出码同 validate（内容非法含 pack >1 MiB/坏 UTF-8/坏 fixture/坏 overrides JSON→1；参数/IO/路径/目录/fixture 或 overrides 文件 >2 MiB→2）；0 含合法无命中（`draft:null`+`reason`）；`--json` 固定键序紧凑输出；错误不含绝对路径/原文。
- Python 工具实现约束：Python 3.8+ 标准库、零第三方、无网络/无 subprocess/无 `eval`/`exec`；输入 `stat` 限 pack ≤1 MiB、fixture/overrides ≤2 MiB；纯 Python 迭代严格 JSON 解析同 §2；自写公历/UTC+8/金额/trim/模板/orderId 算法与 §4 一致，不用 `datetime`/locale；不改输入文件。`self_test.py --root <dir>` 双根探测（repo root 或 skill root）、规范 sha 校验、信封/必需 id/下限断言、跑全部 validation+simulate 用例与 examples、校验 override 信封/必需 id/下限但不执行其语义；失败退出 1 只输出 id/码；成功打印 sha256 与各 suite 用例数。
