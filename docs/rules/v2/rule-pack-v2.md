# 规则包 v2 规范（冻结）

rule-pack: v2 frozen (checksum in rule-pack-v2.sha256)

本文件是 R星记账规则包 v2（`schema: 2`、`minEngine: 2`）的冻结规范正文，也是规则作者、Rust 运行时、Dart 最小封套解析器、Python 校验器/模拟器与共享测试向量的唯一事实源。配套决策见 [ADR-0102](../../adr/ADR-0102-rule-pack-v2.md) 与 V2-S 验证报告 [v2-hard-branch-spike.md](../../reports/v2-hard-branch-spike.md)。

规范变更须新 ADR（必要时新 `schema` 版本），不得原地改写已冻结语义。修改本文件字节须同步更新同目录 `rule-pack-v2.sha256`（格式：`<64 位小写 hex>  rule-pack-v2.md`，仅 LF 行尾）。本规范不含任何真实账单、商户、截图、凭据或个人数据。

> 进度边界声明：截至 V2-0 定稿，官方 v2 规则源（`rules-source/official-v2.json`）与 38/38 等价审计尚未实施（归属 V2-4），本文件只冻结契约与语义，**不声称 38/38 已完成实测等价**。

---

## 1. 与 v1 的关系及适用范围

- **v1 冻结不变**：`docs/rules/rule-pack-v1.md` 等 9 个 v1 冻结文件、v1 向量、Skill v1 冻结拷贝、`v1rules.rs` 的 `schema == 1` 分支及既有第三方 v1 规则包语义逐字节保持不变。
- **schema 分派**：
  - `schema == 1` → 沿用 v1 规范与求值器。
  - `schema == 2` → 走本规范。`minEngine` 缺省或 `< 2` → `min_engine_required`；`minEngine > 2` → `min_engine_too_new`；`minEngine == 2` → 编译为 v2。
  - `schema` 为 `0`/`3` 等其它整数 → `unsupported_schema`。
- **单轨官方源（r3）**：官方托管规则源只维护 `rules-feed/v2/**`（4 条 v2 URL、Release tag `rules-feed-v2`、`kRulesFeedConsentVersion = 1`、无迁移 API、仅保留 v2 三版本归档），详见 §11。
- **Dart 边界**：Dart 侧仅做 schema2 最小封套解析（严格 JSON、大小、顶层字段顺序、`id`/`version`/`schema`/`minEngine` 及目录展示所需的 `apps`/`scenes`/`rules` 元数据），不复制完整 v2 静态校验表；语义编译以 Rust `compile_pack` 为权威。导入/更新写盘前必须通过 Rust 校验，拒绝不半存。

---

## 2. 严格 JSON 共享层与通用规则

完整继承 v1 §2 与 §3.1，全部按字节与显式栈迭代实现：

1. **字节与探针顺序**：
   - 原始字节 > `1,048,576`（1 MiB）→ `file_too_large`（wrapper ≤ 2 MiB，内嵌 `pack` 仍 ≤ 1 MiB；`official.check.json` ≤ 64 KiB）。
   - gzip `1F 8B` 或 zip `50 4B 03 04` → `zip_unsupported`。
   - 非法 UTF-8 → `invalid_utf8`。仅允许文件开头单个 BOM（`EF BB BF`），其它位置 BOM → `invalid_json`。
   - 字符串感知 JSON5 探针（`//`、`/*`、单引号、无引号键、尾逗号）→ `json5_unsupported`。
   - 严格 JSON（RFC 8259 收紧）：拒绝 `NaN`/`Infinity`、重复键（按解码后键判）、孤立代理、指数记法、`+` 前缀、前导零（`01`/`-01`）、`.5`、`1.`、未转义控制字符、尾垃圾；顶层必须是对象。
2. **容器与值限额**：对象成员数 ≤ 2000、数组元素数 ≤ 2000；解码字符串（键与值）UTF-8 字节 ≤ 4096；容器深度 ≤ 32（根容器为第 1 层）；数字 token ≤ 64 字节；`-0` = `0`，`1.0` = `1`；bool≠int；`null` 不可替代可选字段缺省（**例外**：OCR 规则 `currency.template` 允许显式 `null` 表示无模板回退，见 §8.1）。
3. **控制字符与空白**：解码字符串中出现 C0（`U+0000–U+001F`）或 `U+007F–U+009F` → `invalid_json`。JSON token 间空白仅限 `0x20`/`0x09`/`0x0A`/`0x0D`。
4. **两套冻结 trim 集合**：
   - `trimAscii`：`{U+0009, U+000A, U+000B, U+000C, U+000D, U+0020}`（与 v1 一致，不 trim `U+3000`）。
   - `trim`（Unicode 冻结集合）：`U+0009–U+000D`、`U+0020`、`U+0085`、`U+00A0`、`U+1680`、`U+2000–U+200A`、`U+2028`、`U+2029`、`U+202F`、`U+205F`、`U+3000`。
   - 不做 NFC/NFKC；大小写折叠仅限 ASCII（`A–Z` ↔ `a–z`）。
5. **未知键与首错顺序**：每个对象先按输入文档顺序扫描未知键，首个未列出键 → `unsupported_rule_feature`；再按 §3.1 固定字段顺序校验类型/必填/长度/枚举并短路返回首个错误；数组按元素顺序短路；最后做跨字段关系（scene 未声明/跨 App → `invalid_scene`；包内重复 rule id → `invalid_json`；App > 50 或总规则 > 200 → `too_many_rules`）。

---

## 3. 结构、固定字段顺序与静态限额

### 3.1 固定字段顺序

- 顶层：`schema → id → name → version → minEngine → defs → apps → updateUrl → checkUpdateUrl → author → supportUri`
- `defs`：`tables → values → selectors → templates`
- `apps[]`：`packageNames → scenes → rules → name`
- `scenes[]`：`id → name → nameEn → aliases`
- `rules[]`：`id → name → mode → scene → version → when → steps → emit → examples`
- `version`：`names → codes → excludeCodes`（同 v1 §3.6：`names` 内 `prefix → any`；`codes` 内 `min → max → any`）
- `when`：v2 条件树（§6.1）或 v1 兼容对象（`activityIds → excludeActivityIds → all → any → none → pageKind`）；**同一 `when` 对象内禁止混用 v1 键（`activityIds`/`excludeActivityIds`/`pageKind` 或原子 `text`/`pair`）与 v2 键（`source`/`op`/`left`/`right`/`not`）**，混用 → `invalid_json`（旧 v1 客户端在未知键扫描时先报 `unsupported_rule_feature`）。
- `steps[]`：按 `op` 各自固定字段顺序（见 §6）。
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
| `apps` | 是 | 数组 1..50 个对象 | `> 50` → `too_many_rules`；总规则数 1..200 |
| `updateUrl` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | 协议/host 留给更新流程 |
| `checkUpdateUrl` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | 官方包固定相对 `"official.check.json"` |
| `author` | 否 | 字符串，`trimAscii` 后 1..100 标量 | 展示元数据 |
| `supportUri` | 否 | 字符串 1..2048，原样不 trim，首尾 ASCII 空白拒 | UI 仅允许 `https://` 可点 |

### 3.3 `apps[]` 与 `CANONICAL_APPS` 约束

| 字段 | 必填 | 类型/约束 | 说明 |
|---|---|---|---|
| `packageNames` | 是 | 数组 1..20 个唯一字符串 | **v2/schema2 静态校验要求每项精确等于 §9.1 `CANONICAL_APPS` 中某包名或前缀 spec**；非法/不在列表 → `invalid_json`。v1 保持既有 `is_valid_pkg_spec` 不收紧 |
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
| `emit` | 是 | 对象（§6.10） | 输出契约；支持 `empty:true` 页级空草稿 |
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
| 运行工作单位预算 | **10,000 / 规则、100,000 / 包 / 事件、500,000 / 每事件所有包** | `budget_exceeded`（fail-closed） |

工作单位计数规则：每次节点/行扫描、表项比较、`transform` 单字符操作、内核段处理计 1 单位；规则超限只拒该规则；包级超限跳过该包余下规则并记一次诊断；全局超限停止余下包求值并记一次诊断。所有算法为线性或 `O(n log n)`（OCR ≤ 256 行），无正则、无回溯、无递归。

---

## 4. 类型系统、变量作用域与模板文法

### 4.1 值类型

v2 运行期所有绑定变量与字面量严格归入以下 7 种类型（禁浮点）：

| 类型 | 表示与约束 | 序列化（进模板时） |
|---|---|---|
| `string` | Unicode 标量串，≤ 4096 标量 | 原样输出（不做 trim） |
| `int` | checked `i64`（索引、计数、毫秒、小时） | 十进制（`-0` 归一为 `0`） |
| `amountCents` | checked `i64` 分（符号仅表示方向，入库取 `.abs()`） | 固定两位小数 `X.XX`（保留负号，如 `-1235` → `"-12.35"`，`5` → `"0.05"`） |
| `bool` | `true` / `false` | 不允许直接插值进文本模板（静态 `invalid_json`） |
| `array<T>` | 同构数组，长度 ≤ 256（或输入节点视图 ≤ 1024） | 不允许直接插值进文本模板，须用下标 `[i]` |
| `record{...}` | 具名字段记录（如 `groupTotal` 的 `{count, amountCents}`、`time` 的 `{epochMs, hour}`、`ocrSignedAmount` 的 `{cents, sign}`、`pddSplitPay` 的 `{multi, account}`） | 不允许直接插值整条记录，须访问字段 `.field` |
| `missing` | 缺失值 | `{var}` 触发模板失败；`{var?}` 展开为 `""` |

### 4.2 变量作用域与同名后写覆盖

- 每个步骤通过 `as: "<name>"`（正则 `^[a-z][A-Za-z0-9_]{0,63}$`）绑定变量到当前规则帧；禁止保留名 `now`、`true`、`false`、`null`。
- **允许同名 `as` 后写覆盖**（V2-S 确认，支撑拼多多 `充值金额`/`提现金额` 与云闪付标签金额后写）：后执行的步骤写入同名 `as` 时替换旧绑定；若新值为 `missing` 且步骤显式 `onMissing: "keep"`，则保留旧绑定；默认 `onMissing: "empty"` 会把绑定覆盖为 `missing`（若需不覆盖，规则作者应把写操作放在 `branch` 内或用 `onMissing: "keep"`）。
- `branch` 内写入的绑定在 `branch` 结束后可见于后续步骤（作用域为单规则扁平帧，不嵌套词法块）。
- 静态校验阶段追踪每变量可能类型与 `defs` 引用；引用未曾声明的变量或类型不兼容 → `invalid_json`。
- 特殊只读上下文变量：`now`（`int`，事件 `nowMs`）、`event.hour`（`int` 或 `missing`，来自 `PageInput.hour`）、`event.utcOffsetMs`（`int`，来自 `PageInput.utc_offset_ms`）。

### 4.3 `emit.amount` 单位铁律

- `emit.amount` **只接受 `amountCents` 类型变量引用**（如 `"{amount}"` 或 `"{totals[0].amountCents}"` 或 `"{parsed.cents}"`），**禁止**把已为分的值再次交给 `parse`/`builtinMoney`/`decimal` 解析（杜绝 100 倍错账）。
- 若 `emit.amount` 指向 `string`/`int` 或含多余字面拼接（如 `"¥{amount}"`）→ 静态 `invalid_json`。
- 当 `emit.empty == true` 时，`emit.amount` 允许省略或指向 `missing`（详见 §6.10）。
- 运行期入库要求 `amountCents != 0`：若 `== 0` 或 `missing` → `amount_invalid`（非 `empty` 分支）；最终草稿金额取 checked `.abs()`（`i64::MIN` 溢出 → `number_overflow`）。

### 4.4 模板文法（EBNF）

```ebnf
template   = { literal | placeholder } ;
literal    = ? 任意不含 '{' 与 '}' 的 Unicode 标量串 ? ;
placeholder= "{" path [ "?" ] "}" ;
path       = ident { "." ident | "[" index "]" } ;
ident      = [a-z] { [A-Za-z0-9_] } ;   (* 长度 1..64 *)
index      = "0" | [1-9] { [0-9] } ;    (* 非负十进制整数，0..255，禁止前导零/空格/负号 *)
```

- 整体模板长度 1..512 Unicode 标量；不支持转义花括号、不支持嵌套花括号、花括号内禁空白。
- `{now}` 始终合法，`{now?}` 静态拒绝（`invalid_json`）。
- 路径解析语义：
  - 根标识符必须是已声明变量或 `now`。
  - `.field` 要求左侧编译期类型为含 `field` 的 `record`；否则静态 `invalid_json`。
  - `[i]` 要求左侧为 `array<T>`；运行期若数组长度 `<= i`（越界）则结果为 `missing`（无 `?` → `template_failed`；有 `?` → `""`）。
  - 任意中间节点为 `missing` → 整条占位符求值为 `missing`。
- 空串规则：除 `emit.note` 允许最终空串 `""` 外，占位符展开为 `""` 或整模板结果为空串一律视作缺失（在必填字段如 `emit.amount` 报 `template_failed`；在可选字段如 `merchant`/`accountFrom`/`accountTo`/`orderId`/`categoryHint` 按回退链跳过或落 `null`）。
- **`emit.merchant`/`accountFrom`/`accountTo` 空串归一**：`Some("")` 在输出侧按 `None`（JSON `null`）处理（对齐 `parse_other` 的 `.filter(!empty)`）；`emit.note` 允许 `""`。

---

## 5. 求值模型、不可关闭闸门与 `stop` 三态

### 5.1 显式三态与候选顺序

```text
EvalOutcome = Continue | Matched(V1EvalResult) | Stop(reason)
```

- v1 规则保持 `Option` 适配：`Some(r)` → `Matched(r)`，`None` → `Continue`，无 `Stop`。
- 候选顺序直接复用 77-B `source_priority::ordered_packs`（首选 pack 提前，其余按 `(importedAtMs, pack.id)` 升序）→ 包内按 App 声明序 → 版本组序（同 v1 §5.3）→ 组内规则声明序 → builtin 兜底（77-C 后为 `NoRule`）。三模式（`a11y`/`notice`/`ocr`）一致。
- **`Stop` 作用域规则（不预扫描）**：
  1. `validate` 的 `onFail: "stop"` 是 v2 唯一规则级 `Stop` 入口；规则 `when` 为假或未执行到 `stop` 时一律为 `Continue`。
  2. `Stop` **仅终止同一事件中其后的候选**（包含同包后续规则、后续订阅包及 builtin 兜底），不产出草稿，不跨事件泄漏；不做全包预扫描。
  3. 同一候选内若先命中 `Matched` 则立即返回，不评估其后规则（含其后的 `Stop`）。
  4. builtin 拒绝（退款/月付/红包异常等返回 `None`/`unknown()`）语义为 `Continue`，不是 `Stop`。
  5. 覆盖/禁用先于 `Stop`：被场景/方式禁用的规则**不参与 `Stop`**；若某规则先产出 `Matched`（含 `emit.empty: true`），随后被 `apply_override_block` 阻断，则保持“不切换来源”（返回 `blocked`、`draft: null`），不视为 `Stop`。
  6. 允许第三方包使用 `stop`，但仅作用于按 `ordered_packs` 排在其后的候选。

### 5.2 v2 引擎不可关闭闸门（先于规则与 `validate stop`）

以下闸门由引擎强制执行，规则无法关闭或绕过（v1 保持现状不改）：

| 模式 | 不可关闭闸门 | 命中行为 |
|---|---|---|
| `a11y` | 文本为空或全部 `trimAscii` 后为空 | `unknown()`（`no_text`） |
| `a11y` | `common::is_own_ui(texts)` 或 `common::is_ignored_page(package, activity, texts)` | `unknown()`（`own_ui` / `ignored_page`） |
| `a11y` | v2 详情页退款闸门：结果 `pageKind == BillDetail` 或文本含 `收款详情` 时执行 `common::is_refund_marker(texts)`（不收裸 `"退款"`，避免误杀 `"申请退款"` 按钮） | 无草稿（`draft: null`，保留 `page`/`scene_id` 与前置字段，不产出账单） |
| `a11y` | v2 详情页过旧闸门：`pageKind == BillDetail` 或文本含 `收款详情` 时用 `common::page_time_ms(texts, utcOffsetMs)` 取页面时间；仅当**存在可解析时间**且 `nowMs - t > DETAIL_STALE_MS`（`1_800_000` ms = 30 分钟）判过旧（无时间不过旧；未来时间 `nowMs < t` 不过旧） | 无草稿（`draft: null`，诊断 `detail_stale`） |
| `notice` | 文本为空或全部 `trimAscii` 后为空（允许空标题 + 非空正文） | `unknown()`（`no_text`） |
| `notice` | `subscription_notification_content_allowed(&joined)`（拒绝 `NOTIF_DENY_STATUS`；无支出词时拒绝 `NOTIF_DENY_MARKETING`） | `unknown()`（`notification_gate`） |
| `ocr` | 所有行 `text.trim().is_empty()` | `Err(OcrParseError::NoText)` |
| `ocr` | 包不在内置 OCR 与已启用订阅声明内 | `Err(OcrParseError::UnsupportedPackage)` |
| `ocr` | `is_list_page(lines)` | `Err(OcrParseError::ListPage)` |
| `ocr` | 币种分类与主币校验（见 §8.1） | `CurrencyAmbiguous` / `OCR_STORAGE_ERROR(8)` / `OCR_CURRENCY_MISMATCH(10)` |

---

## 6. 11 个原语族与有界 `branch`

`steps[]` 支持以下 11 族中的执行型原语及有界控制节点 `branch`；`when` 为规则入口条件，`defs` 为包级静态定义。

### 6.1 P1 `when`（条件树）

- 组合节点：`{ "all": [Cond...] }`、`{ "any": [Cond...] }`、`{ "none": [Cond...] }`、`{ "not": Cond }`（数组非空，单层 ≤ 32，嵌套深度 ≤ 4）。
- v1 兼容对象：`{ "activityIds"?, "excludeActivityIds"?, "all"?, "any"?, "none"?, "pageKind"? }`（原子 `{ "text": ... }` 与 `{ "pair": ... }` 同 v1 §3.7/§4.3），不得与 v2 键混用。
- v2 原子节点字段：`source → op → text / values / index / cond / left / right / asciiCaseInsensitive / guard`。
  - `source` 枚举：`"a11y.texts"`（默认）、`"a11y.activity"`、`"a11y.package"`、`"notice.title"`、`"notice.body"`、`"ocr.lines"`、`"ocr.rows"`、`"value:<ident>"`。
  - 文本谓词 `op`：`"exact"`、`"contains"`、`"prefix"`、`"suffix"`、`"token"`（按非 ASCII 字母数字分词；支持 `asciiCaseInsensitive: bool`，缺省 `false`；支持 `guard: "ocrNegation"` 做整行 `NEGATION_TOKENS` 否定守卫）、`"tokenGuarded"`（等价 `token` + `guard:"ocrNegation"`）、`"absentExact"`、`"absentContains"`、`"absentPrefix"`。
  - activity 谓词（`source: "a11y.activity"`）：`"in"`、`"prefix"`、`"contains"`、`"suffix"`、`"notIn"`、`"notPrefix"`、`"notContains"`；activity 缺失时正向为 `false`、负向为 `true`。
  - 集合谓词：`"count"`（配 `where`? + `cmp: eq|ne|lt|le|gt|ge` + `value: 0..256`）、`"first"`（首非空项满足 `cond`）、`"nth"`（`index: 0..255`，越界为 `false`）、`"unique"`（恰好 1 项满足 `where`）。
  - **整数比较谓词（V2-S 新增）**：`{ "op": "intCmp", "left": "value:<intVar>", "cmp": "eq|ne|lt|le|gt|ge", "right": "value:<intVar>" | <i64> }`，用于比较 `select.matchedIndex` 或其他 `int` 变量以实现文档扫描顺序判定（例如判断 `rechargeIdx > goodsIdx`）。两侧编译期必须为 `int`；任一为 `missing` 时结果为 `false`。
  - **字符串等值/引用比较**：`{ "op": "valueEq", "left": "value:<strVar>", "right": "value:<strVar>" | "<literal>" }`（任一为 `missing` 时 `false`）。
- 失败：规则条件为 `false` → `Continue`（非错误）。

### 6.2 P2 `select`（有序选择 + V2-S 索引与扫描顺序）

- 字段顺序：`op → as → source → where → anchor → offset → afterIndex → matchedIndex → take → occurrence → require → sort → onMissing → required`
- `op`: `"select"`。
- `source`: `"a11y.texts"` | `"ocr.lines"` | `"ocr.rows"` | `"notice.title"` | `"notice.body"` | `"value:<arrayVar>"`。
- `sort`: 仅 OCR 有效，缺省 `"input"`，可选 `"ocrRows"`（使用 §8.3 `OrderedLines` 冻结几何序）。
- `where`: `when` 原子谓词，或命名选择器引用 `{ "def": "<selectors 键>" }`，或内核匹配器（如 `{ "kind": "dotTwo" }`、`{ "kind": "unionpayMixedNode" }`）。
- `anchor`: `{ "label": "<str>", "dir": "next|prev|nextNonEmpty", "offset"?: i32 }` | `{ "at": <int| "last"> }` | OCR 几何锚点 `{ "ocr": "sameRowRight" | "nextLineBelow" | "continuation", "ref": "<rowOrLineVar>", "terminal"?: Cond }`。
- `offset`: `i32` 相对命中位置偏移（0=命中本身，1=其后第 1 项，-1=其前第 1 项；越界 → `missing`）。
- **`afterIndex`（V2-S 新增）**：`"value:<intVar>"` 或非负整数常量；仅扫描索引严格大于 `afterIndex` 的节点/行（`idx > afterIndex`）。若引用变量为 `missing` → 视作无下界（从索引 0 开始）或按 `onMissing` 处理（显式 `afterIndexMissing: "start"|"reject"`，缺省 `"start"`）。
- **`matchedIndex`（V2-S 新增）**：可选变量名（`^[a-z][A-Za-z0-9_]{0,63}$`），把最终命中节点的 0-based 原始索引以 `int` 类型绑定到该变量；若未命中或 `take: "all"`（多元素）→ 绑定为 `missing`（静态禁止 `take: "all"` 同时配 `matchedIndex`）。
- `take`: `"first"` | `"last"` | `"all"`（缺省 `"first"`）；`occurrence`: `1..64`（与 `take:"all"` 互斥）。
- `require`: `"one"` | `"some"` | `"exact:<N>"`；`require:"one"` 且候选 > 1 且未指定 `take`/`occurrence` → `selector_ambiguous`。
- `onMissing`: `"empty"`（默认，写 `missing`） | `"keep"`（保留同名旧绑定） | `"reject"`（规则返回 `Continue`）。
- `required`: 布尔，缺省 `false`（`true` 等价 `onMissing: "reject"`）。

### 6.3 P3 `transform`（有界字面清洗 + V2-S 数组切片）

- 字段顺序：`op → as → source → value → ops → onMissing → required`
- `source`: `"a11y.texts"` | `"ocr.lines"` | `"ocr.rows"` | `"notice.title"` | `"notice.body"` | `"value:<path>"` | `"literal"`（配 `value`）；其中 `<path>` 遵循 §4.4 路径文法（`ident { "." ident | "[" index "]" }`）。输出类型随最后一步操作决定（默认 `string`；`split` 全量/`sliceFromNode` 为 `array<string>`）。
- 单步 `ops[]`（≤ 16 步，全部无正则、无 locale）：
  - `trim`（Unicode 冻结集合） / `trimAscii`（ASCII 集合）
  - `stripPrefix` / `stripSuffix`（字面 `text`，可选 `require: bool`）
  - `removeLiteral`（删所有非重叠字面 `text`） / `removeChars`（删码点集 `chars`）
  - `replace`（`pairs: [[from, to]...]`，≤ 32 对，顺序执行，空 `from` 静态拒绝）
  - `split`（`sep`，可选 `take: "first"|"last"|<index>`、`trim: "ascii"|"unicode"|"none"`）
  - `slice`（标量下标 `[start, end)`，负数为从尾，越界饱和）
  - **`sliceFromNode`（V2-S 新增，节点数组切片）**：输入必须为 `array<string>`；字段 `titles: [<str>...]`（按优先级顺序查找）、`minIndex: 0..255`（缺省 `1`，用于跳过 index 0 标题）、`fallback: "all"|"empty"`（缺省 `"all"`）。语义：按 `titles` 优先级顺序依次扫描数组，寻找**首个满足 `idx >= minIndex && arr[idx] == title`** 的索引 `ix`；找到则返回 `arr[ix..]`（新 `array<string>`），找不到则按 `fallback` 返回全量或空数组。若需同时记录切片起始索引，可配合 `matchedIndex` 字段。
  - **`afterAnyKey`（V2-S 新增）**：输入为 `string`；字段 `keys: [<str>...]`（顺序敏感）与可选 `stripColon: bool`（缺省 `true`）。寻找首个在输入中出现的 `key`，取其后余串并按 `trim`（及可选前导 `:`/`：`/空白）剥离；未命中返回 `missing`。
  - `truncateBefore`（截到首个字面 `text` 之前，不含）
  - `join`（`array<string>` 按字面 `sep` 连接）
  - `normalizeWidth`（`U+FF01–FF5E` → ASCII `0x21–0x7E`、`U+3000` → `0x20`）
  - `dropTrailing`（按有序字面后缀表剥除，首命中即止）
  - `asciiLower` / `asciiUpper`（仅 ASCII）
- 任一中间/输出字符串 > 4096 标量 → `value_too_long`（不截断）。

### 6.4 P4 `extract`（结构化提取与冻结内核）

- 字段顺序：`op → as → source → kind → params → onMultiple → onMissing → required`
- `source`: `"a11y.texts"` | `"ocr.lines"` | `"notice.title"` | `"notice.body"` | `"value:<path>"` | `"literal"`。
- `params`: 可选对象，传递给对应 `kind` 的冻结参数（如 `groupTotal` 的 `{ "marker": "个红包共" }`、`categoryFor` 的 `{ "kind": "expense|income|transfer", "hour"?: "event.hour" }`、`pddSplitPay` 的 `{ "labelIndex": "value:<intVar>" }`、`builtinMoney` 的 `defs` 表引用、`int` 的 `min`/`max`/`excludeRange`、`digits` 的 `minLen`/`maxLen`、`between` 的 `startsAfter`/`endsBefore`、`merchantGuess` 的 `{ "accountName"?: "value:<strVar>" }`、`unionpaySplitNode` 的 `{ "state"?: "value:<recordVar>" }`）。
- 通用 `kind`（返回精确类型，禁二义）：
  - `"int"` → `int`（`[+-]?[0-9]+`，checked `i64`，可配 `min`/`max`/`excludeRange`）
  - `"decimal"` → `amountCents`（v1 `parse_v1_amount` 口径，第三位四舍五入，checked `i64`，无符号上限）
  - `"digits"` → `string`（连续 ASCII 数字，可选长度范围 `minLen`/`maxLen`）
  - `"between"` → `string`（`startsAfter` 与 `endsBefore` 字面之间）
  - `"orderId"` → `string`（v1 `sanitize_v1_order_id`：`trimAscii`、1..128、`[A-Za-z0-9._:-]`；不合法则 `missing`）
  - `"ocrOrderId"` → `string`（§7.8 `normalize_order_value`：全角归一、去空白与 `-`、纯 ASCII 数字且长度 ≥ 8；不合法则 `missing`）
  - `"ocrContinuation"` → `string`（§8.3 续行拼接，≤ 8 行）
- 命名冻结内核 `kind`（语义完整锁定于 §7）：
  - `"bareCents"` → `amountCents`
  - `"dotTwo"` → `amountCents`
  - `"builtinMoney"` → `amountCents`
  - `"notificationAmount"` → `amountCents`
  - `"extractNumber"` → `string`（无符号、首个小数否则整数、无上限）
  - `"toCents"` → `amountCents`（`is_amount_text` + `parse_amount`，上限 `999,999,900` 分）
  - `"ocrSignedAmount"` → `record{ cents: amountCents, sign: string }`（`"plus"|"minus"|"none"`，无 `999,999,900` 上限）
  - `"groupTotal"` → `record{ count: int, amountCents: amountCents }`
  - `"merchantGuess"` → `string`
  - `"packetSender"` → `string`
  - `"unionpaySplitNode"` → `record{ kind: string, account: string|missing, account2: string|missing, remark: string|missing, shop: string|missing, amount: amountCents|missing, found: bool }`
  - `"pddSplitPay"` → `record{ multi: bool, account: string|missing }`
  - `"categoryFor"` → `string`
- `onMultiple`: `"first"` | `"last"` | `"allSame"` | `"reject"`（缺省 `"reject"`）。

### 6.5 P5 `map`（有序表映射）

- 字段顺序：`op → as → source → table → byHour → trim → onMissing`
- `source`: `"value:<path>"` 或 `"literal"`（配 `value`）；`<path>` 遵循 §4.4。
- `table`: `defs.tables` 键名或内联表 `{ "match": "exact|contains|prefix|suffix|token", "asciiCaseInsensitive"?: bool, "entries": [[k, v]...], "fallback"?: "keep"|"empty"|"<literal>" }`。
- `entries` 顺序敏感，**首匹配胜**；空键静态拒绝；`exact` 模式下重复键静态拒绝；表项 ≤ 256，键/值 ≤ 128 标量。
- `byHour`: `[{ "from": 0..23, "to": 0..23, "value": "<str>" }...]`（闭区间，不重叠，最多 24 条）；时间源冻结为事件 `PageInput.hour`（`missing` 时按 `fallback` / `onMissing` 处理，不重算）。
- `onMissing`: `"empty"`（默认 → `missing`） | `"keep"`（保留原值） | `"reject"`（返回 `Continue`）。

### 6.6 P6 `direction`（方向判定）

- 字段顺序：`op → as → strategy → target → source → tokens → skipLabels → skipValuesOfLabels → skipNodes → precedence → conflict → onMissing → default`
- `source`: 可选，`"value:<path>"`（如 `"value:amountParsed.sign"`）。
- `strategy`:
  - `"sign"`：仅看选定金额符号（`-`/`−`/`－` → `expense`，`+`/`＋` → `income`）。
  - `"tokenScan"`：按源顺序扫描；命中 `skipLabels` 时跳过标签节点及其值节点（`skipValuesOfLabels` 默认 `true`）；否则查 `tokens.{expense,income,transfer}` 表；`conflict: "reject"|"first"|"last"`。
  - `"fixed"`：直接输出 `target`（`"expense"|"income"|"transfer"`）。
  - `"page"`：按 `pageKind` 派生（v1 兼容）。
  - `"ocr"`：调用 §8.2 `resolve_direction_rule` 冻结公式（强支出/收入/通用支出优先级与英文符号冲突规则）。
- 输出类型为 `string`（枚举 `"expense"|"income"|"transfer"`）。

### 6.7 P7 `time`（时间解析）

- 字段顺序：`op → as → source → kind → labels → fallback → stale`
- `kind`:
  - `"epochMs"`：纯 i64 毫秒（同 v1 §4.6）。
  - `"v1DateTime"`：严格 `YYYY-MM-DD HH:MM:SS`（固定 UTC+8，同 v1 §4.6）。
  - `"builtinPage"`：`common::page_time_ms`（按事件 `utcOffsetMs`，支持 `YYYY-MM-DD`/`YYYY/MM/DD`/`YYYY年M月D日`/可选秒；可由 `labels` 指定标签表）。
  - `"englishOcrTime"`：要求日期 + `HH:MM`（秒可选），分隔符 `-` 或 `/` 前后一致，全角数字归一，仅允许尾随空白，年份 `1900..=2100`；缺失/非法 → `NoTime`。
  - `"now"`：事件 `nowMs`。
- 输出类型：`record{ epochMs: int, hour: int }`（当 `utcOffsetMs` 存在时 `hour` 按 `(epochMs + utcOffsetMs)` 本地日历小时计算，否则取 `PageInput.hour`）。
- OCR 路径时间必需（缺失/非法 → `OcrParseError::NoTime`），不做 30 分钟过旧；a11y 详情过旧由引擎层 §5.2 闸门统一执行。

### 6.8 P8 `ocr`（OCR 几何与币种）

- 仅 `mode == "ocr"` 可用；非 OCR 规则使用 → 静态 `invalid_json`。
- 字段顺序：`op → as → action → template → lines → pairs → ref → terminal`
- `action`:
  - `"classifyCurrency"` → 输出 `string`（大写 ISO-4217 代码）或失败 `CurrencyAmbiguous`；`template` 为 `"CNY"` 等合法 ISO 字符串或显式 `null`（**无全局默认 CNY**，见 §8.1）。
  - `"orderLines"` → 按 §8.3 冻结几何构建 `OrderedLines`。
  - `"sameRowRight"` / `"nextLineBelow"` / `"continuation"` → 几何候选选择。

### 6.9 P9 `validate`（跨字段校验与 `stop`）

- 字段顺序：`op → checks → onFail → reason`
- `checks[]`（≤ 32 项），顺序短路，首个失败触发 `onFail`。各检查中的 `ref` 与 `equals.left` 直接使用 §4.4 变量路径（不加 `value:` 前缀）；`equals.right` 可为字面标量或 `{ "ref": "<path>" }`：
  - `required`（`ref` 不为 `missing` 且对 string 非空）
  - `equals`（`left`、`right` 规范化等值；`amountCents` 按 `i64` 分）
  - `allSame`（`ref` 数组内元素全等；可配 `field` 如 `amountCents`，`requireNonEmpty` 默认 `false`）
  - `unique`（`ref` 数组内无重复）
  - `countEq`（`ref` 数组长度 `== value`）
  - `min` / `max`（`int`/`amountCents` 范围）
  - `present` / `absent`（`cond` 为 `when` 条件）
  - `match`（`ref` 值在字面量 `values[]` 中）
- `onFail`: `"continue"`（默认，返回 `Continue`） | `"stop"`（返回 `Stop(reason)`，终止同一事件后续候选）。

### 6.10 P10 `emit`（输出映射、`sourcePolicy` 与页级空草稿）

- 字段顺序：`type → amount → currency → time → timeFallback → merchant → note → accountFrom → accountTo → orderId → categoryHint → pageKind → sourcePolicy → empty → fallbacks`
- `type`: **必填字面量** `"expense"` | `"income"` | `"transfer"`（禁止模板；多方向须用 `branch` 分路 `emit`）。
- `pageKind`: 可选 `"PaySuccess"|"ReceiveSuccess"|"TransferSuccess"|"BillDetail"|"Unknown"`；缺省由 `type` 派生：`expense`→`PaySuccess`、`income`→`ReceiveSuccess`、`transfer`→`TransferSuccess`。
- `amount`: `amountCents` 类型占位符（如 `"{amount}"`）；`empty != true` 时必填且运行期必须非 0（否则 `amount_invalid`），入库取 `.abs()`。
- **`empty`（V2-S 新增，页级空草稿）**：布尔，缺省 `false`。设为 `true` 时产出 `Matched` 但 `draft: null`，保留 `page`/`scene_id` 与本次已解析的 `accountFrom`/`accountTo`/`categoryHint`/`merchant`（hints），短路后续候选（对齐云闪付/拼多多无金额或门控失败时的内置 `ParseOutcome`）。不得与非空 `amount` 混淆：若 `empty: true` 且 `amount` 存在且不为 `missing` → 静态允许仅在 `branch` 的失败/缺金额分支内使用，推荐不填 `amount`。
- **`sourcePolicy`（安全，取代自由字面量 `emit.source`）**：枚举 `"default"`（缺省） | `"redPacketIn"` | `"redPacketOut"`。
  - **非 `rstar.official` 包**：只允许 `"default"`；写入 `"redPacketIn"`/`"redPacketOut"` 或其他任意值 → 静态 **`invalid_json`**（字段 `emit.sourcePolicy`）。
  - **固定来源派生表**：

| 包身份 | `sourcePolicy` | mode | 派生 `DraftBill.source` |
|---|---|---|---|
| 非 `rstar.official` | `"default"` | 任意 | `auto:sub:<packId>:<ruleId>` |
| `rstar.official` | `"default"` | `a11y` | `auto:<short_pkg(package)>:<pageKind 中文名>`（`short_pkg` = 包名最后 `.` 段；`pageKind` 中文名：`支付成功`/`收款成功`/`转账`/`账单详情`/`未识别`） |
| `rstar.official` | `"default"` | `notice` | `auto:<short_pkg(package)>:notification`（如 `auto:mm:notification`） |
| `rstar.official` | `"default"` | `ocr` | `auto:<ruleIdApp>:<ruleId 剩余段以 _ 连接>`（如 `auto:wechat:ocr_pay_detail_en`） |
| `rstar.official` | `"redPacketIn"` | `a11y` | `auto:wechat:redpacket_in`（仅允许微信收红包规则） |
| `rstar.official` | `"redPacketOut"` | `a11y` | `auto:wechat:redpacket_out`（仅允许微信发红包规则） |

  - bridge `auto.rs::is_red_packet_source`（前缀 `auto:wechat:redpacket`）不改；安全性由仅官方包可使用红包策略保证。
- `time` / `timeFallback`: 缺省 `"now"`，可选 `"reject"`（OCR 规则固定 `"reject"`）。
- `fallbacks`: 可选对象，指定 `note`/`merchant`/`accountFrom`/`accountTo`/`orderId` 的回退变量名数组（顺序取首个非空）。
- `orderId`: 经 `sanitize_v1_order_id`（a11y/notice）或 `ocrOrderId`（OCR）校验，不合法 → `null`（不再试其他来源）。
- `merchant`/`accountFrom`/`accountTo`: 空串归一为 `null`；`note` 允许 `""`。

### 6.11 P11 `defs`（静态复用 DAG）与 `branch` 控制节点

- `defs` 四类键名须匹配 `^[a-z][A-Za-z0-9_]{0,63}$`：`tables`（P5 表）、`values`（标量/标量数组常量）、`selectors`（P2/P4 可复用选择器配置）、`templates`（静态模板片段）。编译期拓扑展开，禁止环、前向未定义、跨命名空间歧义，DAG 深度 ≤ 8。
- **`branch`（有界分支，非第 12 原语）**：`{ "op": "branch", "when": Cond, "then": [Step...], "else"?: [Step...] }`，分支内允许 `{ "op": "emit", "emit": EmitObj }` 提前产出并结束当前规则。深度 ≤ 4、单规则 `branch` 节点总数 ≤ 16；无循环、无递归、无 `goto`。

---

## 7. 命名冻结内核精确契约

以下内核由引擎以确定性代码实现（Rust + Python 双端向量锁定），规则作者只可调用，不可改写其内部公式：

1. **`bareCents(text: string) -> amountCents | missing`**（对应 `wechat.rs::bare_cents`）：`trim` 后整节点必须恰匹配 `^\d+\.\d{2}$`（无符号、无千分位），`parse_amount(s)` 且结果 **严格 `> 0`**；`-1.00`/`0.00` 返回 `missing`。
2. **`dotTwo(text: string) -> amountCents | missing`**：输入须经前置 `transform` 去货币符号/千分位/空白；整串必须恰有两位小数尾（`dot_tail_len == 3`，即 `^\d+\.\d{2}$` 或带 `+`/`-` 号），按 `toCents` 转分并保留符号语义；`0` 按调用方过滤。
3. **`builtinMoney(texts: array<string>, defsParams) -> amountCents | missing`**（对应 `alipay.rs::find_amount` + `common.rs::is_amount_text`/`parse_amount`）：
   - 分层：① 优先标签（`实付`/`付款金额`/`支付金额`/`订单金额`/`实付金额`）→ ② 带 `¥`/`￥`（跳过 0 元延后兜底，去 `,` 与尾 `元`）→ ③ 带小数点（可带 `元`）→ ④ 裸整数（仅当有金额标签、带 `元` 或处于支付成功上下文，排除 4 位年份 `1900..=2100` 及相邻单号/流水/尾号/时间/日期节点）。
   - `parse_amount`：第三位小数 `>= '5'` 按绝对值进 1 分，checked `i64`；`is_amount_text` 限定 `|cents| <= 999_999_900`。只有 0 元时延后到后续层均无非零候选才返回 `0`。
4. **`notificationAmount(texts: array<string>) -> amountCents | missing`**（V2-S 新增独立核）：
   - 与 `builtinMoney` 不同，固定三层，跳过词表 = `[优惠, 立减, 满减, 抵扣, 券, 红包, 积分, 额度, 原价]`：
     1. 标签优先（顺序：`实付`, `付款金额`, `支付金额`, `订单金额`, `实付金额`）：文本内找到标签取其后 `leading_amount`（跳过 `:`/`：`/空白/`¥`/`￥`，取 `[0-9,.]+` 去逗号须满足 `is_amount_text`），或全角/空白 trim 后整节点等于标签取下一节点 `leading_amount`；需 `|parse_amount| > 0`。
     2. 货币符号：仅 `¥`/`￥`（不含 `$`），逐出现位置检查 `segment_before`（自上一 `，,。;；\n|、` 起）与 `segment_after` 均不含跳过词，且数字有效且 `|parse_amount| > 0`。
     3. 小数兜底：含 `.` 且 `is_amount_text` 的候选，前后段均无跳过词、前一字符非 ASCII 字母、后一字符非 `年`/`月`/`日`/`版`/`%`、`segment_before` 不含 `日期`/`时间`/`版本`。
   - 均无或仅 0 元 → `missing`。
5. **`extractNumber(text: string) -> string | missing`**（对应 `others::extract_number`）：提取首个带小数点否则首个连续整数数字串；无符号、无 `999,999,900` 上限。
6. **`toCents(text: string) -> amountCents | missing`**（对应 `others::to_cents`）：须满足 `common::is_amount_text`（含 `999,999,900` 上限）并返回 `common::parse_amount`。
7. **`ocrSignedAmount(text: string) -> record{ cents: amountCents, sign: string } | missing`**：OCR 独立符号/逗号/四舍五入核，**无 `999,999,900` 上限**。
8. **`groupTotal(text: string, marker: string) -> record{ count: int, amountCents: amountCents } | missing`**（对应 `wechat.rs::group_total`）：如 `marker="个红包共"`，匹配 `<正整数 N><marker><空白><连续数字/逗号/小数点>`，`N > 0` 且金额可解析为分；允许尾部状态文本。
9. **`ocrOrderId(raw: string) -> string | missing`**（对应 `ocr.rs::normalize_order_value`）：全角 ASCII 归一，忽略空白与 `-`，其余字符须全为 ASCII 数字且长度 `>= 8`；与 v1 `sanitize_v1_order_id`（`[A-Za-z0-9._:-]{1,128}`）明确分离。
10. **`merchantGuess(texts: array<string>, accountName: string|missing) -> string | missing`**（对应 `lib.rs::merchant_guess`）：遍历前 8 节点，跳过空节点、`METHOD_KEYS` 及其后 1 个值节点、`¥`/`￥` 开头、金额节点、噪声关键词与等于 `accountName` 的节点；返回首个长度 `<= 20` 标量的节点。
11. **`packetSender(texts: array<string>) -> string | missing`**（对应 `wechat.rs::packet_sender`）：首个 `trim` 后以 `"的红包"` 结尾且前缀非空的节点，返回去掉后缀的前缀。
12. **`unionpaySplitNode(node: string, state: record) -> record`**（V2-S 冻结，对应 `others.rs` 云闪付混排节点拆分）：
    - 顺序敏感 `FIELDS`（25 项）：`[交易类型, 商户名称, 乘车线路, 订单时间, 扣款时间, 交易时间, 付款卡号, 支付方式, 付款卡, 收款卡, 信用卡卡号, 订单金额, 订单编号, 订单状态, 商户订单号, 优惠抵扣, 银行名称, 交易流水号, 付款凭证号, 手机号码, 面值, 用户号, 转入卡号, 转出金额, 收款方附言]`。
    - 按顺序逐项执行字面全量替换 `s = s.replace(f, " " + f)`（保留顺序副作用，如先 `付款卡号` 再 `付款卡` 产生 `"  付款卡号"`）。
    - `parts = s.split(' ')`（保留空段），`skipNext = false`。逐 `(idx, part)` 首匹配分支：
      - `skipNext` → 置 `false` 并 `continue`；
      - 含 `商户名称` → `remark = strip("商户名称")`；
      - 含 `乘车线路` → `remark = strip("乘车线路")`, `shop = "公交"`；
      - 含 `订单时间|扣款时间|交易时间` 且 `idx + 1 < len` → `skipNext = true`；
      - 含 `付款卡号` → `account = strip("付款卡号")`；
      - 含 `支付方式` → `account = strip("支付方式")`；
      - 含 `付款卡` → `account = strip("付款卡")`；
      - 含 `收款卡` 且 `kind == "income"` → `account = strip("收款卡")`；
      - 含 `交易类型` → `v = strip("交易类型")`; 若 `remark` 缺失则 `remark = v`; 若 `v == "信用卡还款"` 则 `kind = "transfer"`；
      - 含 `信用卡卡号` → `account2 = strip("信用卡卡号")`; 若 `account` 缺失则 `account = ""`；
      - 否则若 `!found && part` 含 `'¥'` → 去掉 `¥`/`-`/`+`/`,` 后 `toCents`；成功则 `amount = c`, `found = true`, `part` 以 `'+'` 开头时 `kind = "income"`。
    - **关键约束**：金额必须位于独立段（`订单金额 ¥88.80` 有效；`订单金额¥88.80` 因含中文段导致 `toCents` 失败、`found` 保持 `false`）。
13. **`pddSplitPay(texts: array<string>, labelIndex: int) -> record{ multi: bool, account: string|missing }`**（V2-S 冻结）：
    - 若 `texts[labelIndex + 1]` 缺失 → `{multi:false, account:missing}`。
    - 设 `s = texts[labelIndex + 1]`。若 `s` 含 `'：'`：若 `s` 含 `'\n'` 则 `rows = s.split('\n')`，否则若 `texts[labelIndex + 2]` 存在且含 `'：'` 则 `rows = [s, texts[labelIndex + 2]]`，否则 `rows = []`。当 `rows.len() == 2` 且每行 `split('：')` 后第 2 段存在、以 `'¥'` 开头且 `is_amount_text(extractNumber(该段))` 为真 → 返回 `{multi:true, account:missing}`。
    - 否则返回 `{multi:false, account:s}`（单行 `"名称：¥金额"` 原样保留为账户）。
    - **调用方契约**：`multi == true` 时仅放弃赋值账户，**不得清空已有账户、不得阻断草稿、不得写成 `validate stop`**。
14. **`categoryFor(text: string, kind: string, hour: int|missing) -> string | missing`**（对应 `mapping.rs::category_for`）：
    - 消费 `defs` 中按源码顺序排列的 `transfer`/`borrow`/`income`/`expense` 关键词表（顺序敏感，先匹配先得）。
    - 餐饮时段规则：`hour` 为 `4..=9` → `"早餐"`、`10..=14` → `"午餐"`、`15..=20` → `"晚餐"`、其余（`21..=23`/`0..=3`）→ `"夜宵"`。
    - 输入文本来源：a11y `BillDetail` 优先 `商品`/`商品名称`/`交易说明` 否则 `note`；通知取 `note`；微信红包固定 `"红包"` / `"礼金红包"`。

---

## 8. OCR 专属契约（保守币种、方向、几何、诊断）

### 8.1 保守币种分类

- **无全局默认 CNY**：每条 OCR 规则必须显式声明 `currency.template`（合法 ISO-4217 活跃 3 位大写代码或显式 `null`）。官方 v2 配置：`wechat.ocr.pay_detail`、`wechat.ocr.merchant_transfer`、`wechat.ocr.bill_detail`、`alipay.ocr.bill_detail` 为 `"CNY"`；英文 `wechat.ocr.pay_detail_en`、`wechat.ocr.receive_detail_en` 为 `null`。
- **扫描规则（与 `ocr.rs` 一致）**：
  - `scan_symbols`：`$ € £ 円 ₩ ฿ ₹ ₽ ₺`。**`¥`/`￥` 不参与符号扫描**（中文规则依赖 `template: "CNY"`；英文 `template: null` + `¥12.34` → `CurrencyAmbiguous`）。
  - `$` 前缀映射（`dollar_prefix_iso`，大小写不敏感、左边界非 ASCII 字母数字）：`US$`→`USD`、`HK$`→`HKD`、`NT$`→`TWD`、`AU$`/`A$`→`AUD`、`CA$`/`C$`→`CAD`、`SG$`/`S$`→`SGD`；裸 `$` 标记 `bare_dollar = true` → `CurrencyAmbiguous`。
  - `scan_iso_tokens`：连续 3 位大写 ASCII 且左右非 ASCII 字母；`RMB` → `CNY`；其余仅收集 `ISO_4217_ACTIVE` 白名单内代码，**未知三字母 ISO（如 `XYZ`）直接忽略**。
  - `scan_rm`：独立 `RM` → `MYR`。
  - 拉丁词与中文词（仅在 currency context 行扫描中文词；`外币`/`比索`/`里亚尔` 置 `ambiguous_word = true`）。
- **判定顺序**：`bare_dollar || ambiguous_word || explicit.len() > 1` → `CurrencyAmbiguous`；`explicit.len() == 1` → 返回该 ISO；`explicit.is_empty()` → 取 `template`（须在 `ISO_4217_ACTIVE` 内，否则或 `template == null` → `CurrencyAmbiguous`）。
- **不引入 `currency_invalid` 运行原因**；账本主币不符/非法沿用既有 `OCR_STORAGE_ERROR(8)` / `OCR_CURRENCY_MISMATCH(10)`，不改/不增 0–10 结果码。

### 8.2 失败/否定顺序与方向规则

- **状态与否定顺序**：先评估 `all_text` 与 `status_any`，命中后才检查 `none_text`。仅出现失败/待处理状态且无成功锚点时返回 `NoRule`（非 `FailedPage`）；成功状态命中且另行含否定词时返回 `FailedPage`。
- **英文整行否定守卫**：`NEGATION_TOKENS`（19 词）= `not, no, never, unpaid, unreceived, failed, fail, failure, pending, waiting, cancelled, canceled, refunded, refund, declined, expired, closed, void, voided`。同一行出现任一词即令正向锚点失效；`none_text` 使用无守卫 token 子序列匹配。
- **`resolve_direction_rule`**：按 `expense_anchors`（区分强支出与 `GENERIC_EXPENSE_ANCHORS` 通用支出）与 `income_anchors` 扫描（带整行守卫）：
  - `explicit_sign == Minus`：英文模式下若同时命中 `income` → `DirectionAmbiguous`，否则 `Expense`。
  - `explicit_sign == Plus`：英文模式下若同时命中 `expense_strong` → `DirectionAmbiguous`，否则 `Income`。
  - `explicit_sign == None`：强支出与收入同时命中 → `DirectionAmbiguous`；否则优先级为 `expense_strong > income > expense_generic`；均无 → `DirectionAmbiguous`。
- **备注拼接**：`merge_merchant_remark_note(merchant, remark)` 在两者均非空且不同时以 `" · "` 连接；英文无备注/商户均空时 `note = ""`。

### 8.3 几何、时间与诊断

- `OrderedLines`：`height = max(bottom - top, 1)`；`sameRow` = 垂直重叠×2 ≥ `min(height)` 或 `|centerY1 - centerY2| ≤ min(height)`；行序按 `(top + bottom, left, top, index)` 稳定排序，行内按 `(left, index)`。
- 诊断字段（不改 `OcrParsed` 公共结构，订阅路径须填真实值）：
  - `min_conf_permille`：参与行最低 `conf_permille` 经 `clamp(0, 1000)`。参与行集合 = `all_text` 行 + `status` 行 + 全部 pair 的 label/value 行 + 独立金额行 + 时间行 + 方向行 + 订单行。
  - `low_confidence`：`min_conf_permille < 600`；仅作诊断 note，不拒绝。
  - `rule_id`：命中规则的稳定 `id`。
  - `version_unknown`：沿用 v1 §4.9 收窄语义（空版本放行并标记）。

---

## 9. 10 个 canonical App、系统集合与账户归一发生点

### 9.1 `CANONICAL_APPS`（`catalog.rs` 权威）

| `key` | `packageNames`（精确/前缀 spec） | 内置 `watch` | 内置 `notice` | 内置 `ocr` |
|---|---|---|---|---|
| `alipay` | `com.eg.android.AlipayGphone` | 是 | 是 | 是 |
| `wechat` | `com.tencent.mm` | 是 | 是 | 是 |
| `jd` | `com.jingdong.app.mall`, `com.jd.jrapp`, `com.jd.waimai` | 是 | 是 | 否 |
| `taobao` | `com.taobao.taobao`, `com.tmall.wireless` | 是 | 否 | 否 |
| `meituan` | `com.sankuai.`, `com.dianping.v1` | 是 | 是（`meituan`/`takeoutnew`/`dianping.v1`） | 否 |
| `pdd` | `com.xunmeng.pinduoduo` | 官方 v2 增补 | 否 | 否 |
| `dcep` | `cn.gov.pbc.dcep` | 官方 v2 增补 | 否 | 否 |
| `unionpay` | `com.unionpay` | 官方 v2 增补 | 否 | 否 |
| `douyin` | `com.ss.android.ugc.` | 官方 v2 增补 | 官方 v2 增补 | 否 |
| `mybank` | `com.mybank.android.phone` | 官方 v2 增补 | 否 | 否 |

- `compute_sets` 动态增补机制不变：安装官方 v2 后，`watch` 覆盖 10 App（增 5）、`notice` 增抖音（`com.ss.android.ugc.`）、`ocr` 不变（仍仅微信/支付宝）。UI、同意说明与发布说明如实写 10 App（O5），并由门禁做安装前后快照断言。

### 9.2 账户归一发生点（golden 对齐 `ParseOutcome`）

| 场景 | `ParseOutcome.account_name` 发生点 | 规则要求 |
|---|---|---|
| 支付宝 / 网商 | `parse_alipay` 内已调 `alipay::normalize_account`（`余额`/`账户余额` → `支付宝`，含 `邮储银行信用购` → `花呗`） | 在规则 `map` 内完成归一 |
| 微信通用（a11y/notice） | 返回 `wechat::find_account` 原值（如 `零钱`/`零钱通`）；由 bridge `auto.rs::canonical_account_name` 归一为 `微信零钱`/`微信零钱通` | 规则保留原值，不提前归一 |
| 微信红包 | `build_red_packet_outcome` 直接输出 `微信零钱`/`微信零钱通` | 规则直接输出长名 |
| 拼多多 | `parse_pdd` 收尾 `多多钱包余额` → `多多钱包` | 在规则收尾 `map` 内归一 |

- 两项旧 `auto_rules.ini` 覆盖（O6）：`extra_ali_activities` 由 bridge 合入 `PageInput` 供 v2 alipay/mybank 规则读取；`category_overrides` 在 v2 草稿产出后按 `note` 关键词覆盖 `category_name`（优先于规则 `categoryHint`）。

---

## 10. 错误码矩阵与旧客户端拒码

### 10.1 静态校验稳定错误码

复用 v1 §7.1 全部 10 个稳定码（`invalid_json`、`json5_unsupported`、`zip_unsupported`、`file_too_large`、`invalid_utf8`、`unsupported_schema`、`min_engine_too_new`、`unsupported_rule_feature`、`invalid_scene`、`too_many_rules`），**仅新增 1 个稳定码**：

| 错误码 | 触发场景 | 字段路径 |
|---|---|---|
| `min_engine_required` | `schema == 2` 且 `minEngine` 缺省或 `< 2` | `minEngine` |

### 10.2 解析器拒码矩阵（不改 v1 首错顺序）

| 解析器 | 输入 | 首个稳定码 | 字段路径 |
|---|---|---|---|
| 旧 Rust v1 / 旧 Dart v1 | 真实 official-v2（含 `defs`/`steps`） | `unsupported_rule_feature` | 首个未知键（如 `defs`） |
| 旧 Rust v1 / 旧 Dart v1 | 仅含 v1 顶层键的 `schema: 2` 壳 | `unsupported_schema` | `schema` |
| 新引擎（schema1/2 分派） | `schema: 3` / `schema: 0` | `unsupported_schema` | `schema` |
| 新引擎 | `schema: 1` 内混入 v2 键 | `unsupported_rule_feature` | 首个未知键 |
| 新引擎 | `schema: 2` 且 `minEngine` 缺省或 `< 2` | `min_engine_required` | `minEngine` |
| 新引擎 | `schema: 2` 且 `minEngine > 2` | `min_engine_too_new` | `minEngine` |
| 新引擎 | 非官方包 `emit.sourcePolicy != "default"` | `invalid_json` | `emit.sourcePolicy` |

### 10.3 运行期内部原因码（仅诊断/模拟器，不改公共结果码）

```text
no_match, no_text, own_ui, ignored_page, unsupported_package, list_page,
notification_gate, disabled_by_override, scene_disabled, mode_disabled,
selector_missing, selector_ambiguous, anchor_not_found, anchor_ambiguous,
transform_failed, value_too_long,
extract_missing, extract_ambiguous, number_overflow, amount_invalid, template_failed,
map_missing, direction_missing, direction_ambiguous, direction_conflict,
time_invalid, detail_stale, ocr_anchor_missing, currency_ambiguous,
validation_failed, stopped_by_rule, budget_exceeded
```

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
- **无迁移 API / 仅 v2 归档（r3 + P1=A + O4）**：无 `migrate_official_subscription_source`；保留 `official_id_source_conflict`（占用官方 ID 的非官方订阅提示删除后重装）；归档上限 `OFFICIAL_ARCHIVE_MAX = 3`，仅 v2 版本，恢复默认暂挂自动更新。行为回滚 = 发布更高版本 v2 修复包或恢复上一 v2 归档。
- **V2-7（77-C）硬前置**：`rules-feed/v2/**` 与 Release `rules-feed-v2` 已发布、owner 授权 `--remote` 通过、V2-4 真实内置 oracle 审计与 V2-5 golden/分支覆盖矩阵/独立复核通过、升级矩阵与回滚演练通过。

---

## 12. 示例与向量

- 最小可用合成示例：[`examples/minimal.json`](examples/minimal.json)
- 全特性合成示例：[`examples/full-features.json`](examples/full-features.json)
- 测试向量骨架：[`test-vectors/README.md`](test-vectors/README.md)、[`test-vectors/schema-cases.skeleton.json`](test-vectors/schema-cases.skeleton.json)（正式 `validation-cases.json` 由 V2-1 产出，`simulate-cases.json` 由 V2-2 产出）
- 校验和：`rule-pack-v2.sha256`（LF 原始字节 SHA-256，校验命令：`sha256sum -c rule-pack-v2.sha256`）
