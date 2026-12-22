# 严格账本上下文 `rstar-book-context.v1`

四个表格/图文包校验命令都必须带完整严格 `--ledger-context <ctx.json>`：

- `scripts/validate_ledger_table.py`
- `scripts/build_photo_package.py`
- `scripts/export_photo_package.py`
- `scripts/validate_photo_package.py`

`scripts/safe_convert.py`（`run`/`verify`/`confirm`）使用同一严格加载器，参数名为 `--context <ctx.json>`。

不再存在无 context 的通过路径；`validate_ledger_table.py` 的旧参数 `--book-base`/`--book-decimals` 已被拒绝：只传它们仍因缺少 `--ledger-context` 失败，与严格 context 同时传入会报 `context_option_conflict`，不存在替代路径。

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

## 退出码与输出形状

四个校验/photo 命令统一要求严格 context：

- 缺 `--ledger-context`：退出码 `2`，不输出 `ok:true`、不产出任何交付物；`validate_ledger_table.py --json` 与三个 photo 命令在 stdout 输出单行紧凑 JSON：
  `{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}`
  `validate_ledger_table.py` 不带 `--json` 时在 stderr 输出 `error: context_required: missing required --ledger-context` 与 usage。
- context 文件不存在/不可读：退出码 `2`，错误码 `context_unreadable`；JSON 不可解析报 `context_invalid_json`；结构错误沿用上述失败形状并给稳定码。
- 内容行错误（如缺少账户/分类、引用不可用币种）：退出码 `1`，失败形状为 `"ok":false,"mode":"strict_context","deliverable":false` 且 `errors` 非空。
- 通过：退出码 `0`；成功 JSON 固定为单行紧凑 JSON，顶层键序 `ok,mode,deliverable,...`，其中 `"mode":"strict_context","deliverable":true`。
