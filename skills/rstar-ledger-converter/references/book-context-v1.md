# 严格账本上下文 `rstar-book-context.v1`

五个表格/图文包/账户初始化校验命令都必须带完整严格 `--ledger-context <ctx.json>`：

- `scripts/validate_ledger_table.py`
- `scripts/build_photo_package.py`
- `scripts/export_photo_package.py`
- `scripts/validate_photo_package.py`
- `scripts/validate_account_init.py`（只从 context 取主币 `base_currency` 的 `name`/`decimals`；仅支持主币，`decimals` 必须为 0 或 2）

`scripts/safe_convert.py`（`preview`/`confirm`/`run`/`verify`）使用同一严格加载器，参数名为 `--context <ctx.json>`。

首次使用步骤见 [onboarding.md](onboarding.md)，错误恢复见 [troubleshooting.md](troubleshooting.md)，导入边界、Phase 1 规范化与隐私口径见 [import-phase1-semantics.md](import-phase1-semantics.md)。

不再存在无 context 的通过路径；`validate_ledger_table.py` 与 `validate_account_init.py` 的旧参数 `--book-base`/`--book-decimals` 已被拒绝：只传它们仍因缺少 `--ledger-context` 失败，与严格 context 同时传入会报 `context_option_conflict`，不存在替代路径。

## 文件格式

- UTF-8 编码的严格 JSON：不允许注释、重复键、`NaN`/`Infinity` 或尾逗号；顶层必须是对象。
- 可直接解析的合成模板见 [templates/book-context.v1.json](../templates/book-context.v1.json)，含 `KWD` 的完整合成示例见 [examples/sample-ledger-context.json](../examples/sample-ledger-context.json)。
- 字段说明在本文档，不要往 JSON 里写注释或字段说明。

## 顶层字段

| 字段 | 必需 | 规则 |
|---|---|---|
| `schema` | 是 | 必须精确为 `"rstar-book-context.v1"` |
| `base_currency` | 是 | 非空 3 位字母 ISO 代码（如 `CNY`、`JPY`），必须在 `currencies` 中且可用、小数位为 `0` 或 `2` |
| `currencies` | 是 | 非空数组，列出账本币种（可包含停用、已删、3 位小数或 `decimals_unknown=true` 的币种） |
| `accounts` | 是 | 非空、去重、无空白名称的存活账户名数组 |
| `groups` | 是 | 非空对象，按交易类型（`支出`/`收入`/`应付款`/`应收款`/`转账`/`借贷`）列出 `一级大类 -> [二级小类, ...]`；列表可为空数组，名称不可空白或重复 |
| `members` | 条件必需 | 当任意 `借贷` 行 `借贷对方` 非空时必须显式存在（可为 `[]`）；没有任何非空 `借贷对方` 时可省略 |

每个 `currencies` 项必须且只能包含六个字段：

| 字段 | 类型 | 说明 |
|---|---|---|
| `code` | 字符串 | 3 位大写 ISO 代码，不可重复 |
| `name` | 字符串 | 非空显示名 |
| `decimals` | 非负整数 | 允许 0、2、3 等；只有输出行实际引用时才要求为 0 或 2 |
| `enabled` | 布尔 | 是否启用 |
| `deleted` | 布尔 | 是否已删除 |
| `decimals_unknown` | 布尔 | 小数位是否未知 |

未知顶层键或未知币种项字段报 `context_unknown_field`；缺字段、空数组、重复/空白名称、类型错误报 `context_incomplete`；`schema` 不符报 `context_schema_unsupported`。

## 币种与成员按引用校验

`currencies` 只做结构校验：列出停用、已删、`KWD` 等 3 位小数或 `decimals_unknown=true` 的币种不会让 context 本身失败。只有当输出行实际引用该币种时才报：

- 停用（`enabled=false`）→ `currency_disabled`
- 已删（`deleted=true`）或不存在 → `currency_unknown`
- `decimals_unknown=true` 或小数位不是 `0`/`2` → `currency_decimals_unsupported`

`members` 规则：

- 没有非空 `借贷对方` 的借贷行：省略 `members` 或写 `"members": []` 都合法；
- 有非空 `借贷对方` 的借贷行而缺少 `members` 键 → `context_incomplete`；
- `members: []` 或引用不存在的成员 → `member_missing`；
- 引用在 `members` 中重名的成员 → `member_ambiguous`。

## 本地向导

不要手抄带注释 JSON。推荐在本地终端运行向导生成 `work/book-context.v1.json`：

```sh
python3 scripts/make_book_context.py --out work/book-context.v1.json
```

Windows 上 `python3` 不可用时改用 `python` 或 `py -3`。向导只询问名称与属性，不填写余额、账号或真实交易；写出前会调用与所有校验命令相同的严格校验，校验失败不写半成品。

向导提示：

1. 主币 3 位代码（默认 `CNY`）与主币名称、小数位；
2. 其他币种：每行 `代码,名称,小数位[,enabled[,deleted[,decimals_unknown]]]`，直接回车结束；
3. 账户：每行一个存活账户名，直接回车结束；
4. 分类：每行 `类型,大类,小类1;小类2`，直接回车结束；
5. 借贷成员：每行一个成员名，直接回车结束（直接回车得到 `[]`）。

成功退出 `0` 并输出单行紧凑 JSON（`out` 为输出文件 basename，例如 `book-context.v1.json`）：

```json
{"ok":true,"mode":"strict_context","deliverable":true,"out":"book-context.v1.json"}
```

失败时退出 `1` 或 `2`，不写半成品；按提示修正输入后重跑。

## 与 `rstar-mapping.v1` 确认/重放的关系

第三方 9 类（微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记）的 mapping 草案/确认/重放与本文的严格 context 绑定：

- `mapping.draft.json` / `mapping.confirmed.json` 中必须写入 `context_sha256`（即当前严格 context 文件原始字节的 SHA-256）；换 context（哪怕只改格式/顺序/空白）都要重新生成并确认 mapping。
- `safe_convert.py confirm` 生成确认记录时同时写入 `context_sha256` 与 `source_file_sha256` / `source_header_sha256` / `draft_mapping_sha256`；`run` / `verify` 会用同一严格加载器读取 `--context` 并与 mapping/确认记录逐项比对，缺 context 退 2 + `context_required`，context 结构错误退 2 + `context_*` 稳定码，context 被改或与 mapping 不一致退 1 + `mapping_context_mismatch`。
- 输出行的账户、大类/小类、成员、币种均按本文的 strict context 校验；context 里列出的停用/已删/3 位小数币种只有在输出行实际引用时才报错。
- 源文件解析先按 UTF-8（可带 BOM）/GB18030/GBK 白名单严格解码（非法字节报 `invalid_utf8` 不替换，UTF-16/32 BOM 报 `unsupported_encoding`），并受 64 MiB 文件、1 MiB 字段、4 MiB 行、50,000 数据行与 XLSX 条目/XML 限额约束；金额与日期仅按用户确认规则和 XLSX 日期样式规范化，公式/外链/DTD/路径穿越等稳定拒绝。XLSX 日期样式数值日期仅由 Skill 侧按 1900/1904 规则转换（序列 0/1 零点、假闰日 60 拒绝、小数秒 half-up、按本地墙上时间不换算时区），**App 不支持数值日期**，遇数值日期提示「日期列需为文本」；`= + - @` 开头文本按普通文本安全往返。详见 [import-phase1-semantics.md](import-phase1-semantics.md)。
- 本地缺失项清单 `safe_convert.py missing-items --source <源> --mapping <draft-or-confirmed.json> --context <严格 ctx> [--out <本地 json>]` 只读列出账户/大类/小类/成员/币种缺项、候选与跨父组同名冲突（最多 200 条，字段见 [source-mappings.md](source-mappings.md)）；行级判定与 `validate_table` 对齐，含其他行级错误（坏日期/金额、外币快照/汇率、停用或不支持币种、未知非 ISO 币种等）的行整行跳过，重名引用标 `ambiguous:true` 并按 context 出现次数给出 `candidates`，借贷行带成员而 strict context 缺 `members` 键报 `context_incomplete`；该命令只读、不自动建项、不写 App 库/账本。缺项名称只写在显式本地 JSON，不进入错误 JSON、receipt 或日志。固定适配器、`safe_convert.py`、`missing-items` 与 v1 输出不承载 `h1:` 或重复/冲突报告；v2 文件校验与 `scripts/import_key.py` 提供 `h1:` 生成/校验/文件内重复报告（只读文件、不写 App DB、不做 App 导出前预检，App 侧 v2 由后续卡实现）。当前 App 只接收标准 18 列 CSV/XLSX 与 `photo-package-v1`，不做第三方/旧账单直导。
- mapping 的完整字段（源列绑定、忽略列、枚举、金额/日期策略、排除规则、歧义项/候选、确认记录）见 [source-mappings.md](source-mappings.md) 的「`rstar-mapping.v1` 草案 / 确认文件 schema」；本地可复制命令见 [onboarding.md](onboarding.md)。

## 退出码与输出形状

五个校验/photo/账户初始化命令统一要求严格 context：

- 缺 `--ledger-context`：退出码 `2`，不输出 `ok:true`、不产出任何交付物；`validate_ledger_table.py --json` 与三个 photo 命令在 stdout 输出单行紧凑 JSON：
  `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`
  `validate_account_init.py --json` 在 stdout 输出 `{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}`；两者不带 `--json` 时在 stderr 输出 `error: context_required: missing required --ledger-context` 与 usage。
- context 文件不存在/不可读：退出码 `2`，错误码 `context_unreadable`；JSON 不可解析报 `context_invalid_json`；结构错误沿用上述失败形状并给稳定码。
- 内容行错误（如缺少账户/分类、引用不可用币种）：退出码 `1`，失败形状为 `"ok":false,"mode":"strict_context","deliverable":false` 且 `errors` 非空。
- 通过：退出码 `0`；成功 JSON 固定为单行紧凑 JSON，顶层键序 `ok,mode,deliverable,...`，其中 `"mode":"strict_context","deliverable":true`。合成示例的精确成功输出：
  - `validate_ledger_table.py <csv> --ledger-context <ctx> --json`：`{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}`（XLSX 输入时 `"format":"xlsx"`，`rows` 随数据变化）；
  - `validate_photo_package.py <zip> --ledger-context <ctx>`：`{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}`；
  - `build_photo_package.py ... --ledger-context <ctx>`：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}`；
  - `export_photo_package.py ... --ledger-context <ctx>`：`{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}`；
  - `validate_account_init.py <csv> --ledger-context <ctx> --json`：`{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}`（模板 8 行；计数随数据变化；issues 最多 200 条且只含 line/code/reason）。
- 内容错误（退出码 `1`）的失败形状为 `"ok":false,"mode":"strict_context","deliverable":false` 且 `errors` 非空；例如把示例账单的一个账户名改成不存在的账户后，`validate_ledger_table.py ... --json` 精确输出：

  ```json
  {"ok":false,"mode":"strict_context","deliverable":false,"format":"csv","rows":9,"total_errors":3,"truncated":false,"errors":[{"code":"account_missing","row":4,"column":"账户","detail":"account does not exist in target book"},{"code":"target_account_missing","row":9,"column":"对方账户","detail":"target account does not exist in target book"},{"code":"account_missing","row":10,"column":"账户","detail":"account does not exist in target book"}]}
  ```
