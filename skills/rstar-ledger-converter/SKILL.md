---
name: rstar-ledger-converter
description: Convert third-party bills (WeChat Pay, Alipay, Xiaoxing, Qianji, Shark, Feidee, bank statements) and legacy Rstar exports (CSV v4 / 6-sheet XLSX) into the frozen 18-column Rstar standard-ledger-v1 CSV or XLSX format using zero-dependency, offline Python standard-library scripts.
---

# Rstar 账单转换 Skill（standard-ledger-v1）

本 Skill 指导你把外部账单或 Rstar 旧版导出文件转换为符合 **18 列标准单表规范** 的 CSV 或 XLSX，
并使用内置纯标准库 Python 校验器在本地反复核验至 0 错。

唯一规范语义以 [references/standard-ledger-v1.md](references/standard-ledger-v1.md) 为准
（校验和见 `references/standard-ledger-v1.sha256`，固定 LF 行尾，严禁改写）。

## 诚实隐私边界（必读）

- **脚本零联网、零第三方依赖、只读输入不回写**：Skill 内全部 Python 脚本（`validate_ledger_table.py`、`csv_xlsx_convert.py`、`self_test.py`）仅使用 Python 3.8+ 标准库在本地执行，不发起网络请求、不启动子进程、不修改源文件；错误输出已脱敏，**绝不回显原始备注、金额数值、账户/分类/成员名或绝对路径**。
- **云端模型 harness 的边界**：若用户在云端模型 harness 中使用本 Skill，**模型对话上下文受对应服务商隐私条款约束**。敏感账单请优先选用本地离线模型，并仅以本地脚本校验替代上传原始内容。
- **严禁提交或外传真实数据**：示例中全部数据均为 100% 合成数据；不要把真实账单、真实备注、账户卡号或订单号放进对话、示例或提交。

## 文件导航

- 冻结规范：[references/standard-ledger-v1.md](references/standard-ledger-v1.md)
- 源格式映射：[references/source-mappings.md](references/source-mappings.md)（微信支付、支付宝、小星记账、钱迹、鲨鱼记账、随手记、银行卡对账单、旧 Rstar CSV v4 / 6 表 XLSX）
- 模板：[templates/standard-ledger-template.csv](templates/standard-ledger-template.csv)
- 合成示例：[examples/sample-ledger.csv](examples/sample-ledger.csv)、[examples/sample-ledger.xlsx](examples/sample-ledger.xlsx)、[examples/sample-ledger-context.json](examples/sample-ledger-context.json)
- 校验向量：[test-vectors/validation-cases.json](test-vectors/validation-cases.json)
- 工具脚本（Python 3.8+ 纯标准库）：
  - [scripts/validate_ledger_table.py](scripts/validate_ledger_table.py)
  - [scripts/csv_xlsx_convert.py](scripts/csv_xlsx_convert.py)
  - [scripts/self_test.py](scripts/self_test.py)
  - `scripts/ledger_common.py`（共享实现，随包分发）

## 4 步转换 SOP

### 第 1 步：只读读取源账单与确认表头

先只读查看源文件的表头与前几行样本，确定其来源格式（参照 [references/source-mappings.md](references/source-mappings.md)）。

- 不修改原始文件；如源为加密/专有格式或受口令保护，请让用户自行导出为明文 CSV/XLSX。
- **不猜测未确认的字段**：若某列含义不明确、账户无法对应、大类缺失、转账对方账户不清或收支方向存疑，**必须列为待用户确认项**，禁止臆造账户名、分类名或金额。
- 跳过或提醒用户处理：交易关闭/取消/失败的订单、系统余额调整行、无法归属到现有账本主币的 3 位小数币种（`KWD`/`BHD`/`OMR`/`JOD`/`TND`/`LYD`/`IQD`）等。

### 第 2 步：对照目标账本账户 / 分类 / 成员映射

Rstar 导入器**严拒缺失项且零自动新建**：目标账本中不存在或重名的 `账户`、`对方账户`、`大类`、`小类` 或 `借贷对方` 会导致整文件被拒（All-or-Nothing）。

向用户确认并收集一份脱敏的目标账本映射上下文（可选 JSON，格式参考 [examples/sample-ledger-context.json](examples/sample-ledger-context.json)）：

1. 目标账本主币 ISO 代码（如 `CNY`、`USD`、`JPY`）与小数位（仅支持 `0` 或 `2`）。
2. 目标账本已有的存活账户名列表（区分借记卡、信用卡、现金、电子钱包等）。
3. 目标账本各类型下已有的一级大类与二级小类（注意：大类按 `支出`/`收入`/`借贷` 区分，转账留空）。
4. 若含 `借贷` 记录且需记录对方，收集目标账本已有的存活成员名列表。
5. 若无法确定某笔流水的对应账户或分类，在输出前请用户明确指定或先在 Rstar 内创建对应项。

### 第 3 步：写出精确 18 列标准单表（CSV 或 XLSX）

以 [templates/standard-ledger-template.csv](templates/standard-ledger-template.csv) 为起点，写出精确 18 列：

```text
类型,日期,大类,小类,金额,账户,对方账户,报销,不计收支,不计预算,收付状态,借贷对方,备注,币种,优惠,手续费,原币金额,汇率x1000
```

核心映射纪律（详见规范第 3、4 节）：

- **第 1 列 `类型`**：仅允许 `支出`/`收入`/`转账`/`借贷`/`应付款`/`应收款`；旧别名 `应付`/`应收` 必须改为 `应付款`/`应收款`。
- **第 2 列 `日期`**：统一转为本地时间 `YYYY-MM-DD HH:MM:SS`（容忍 `YYYY-MM-DD HH:MM`）。
- **第 3–4 列 `大类`/`小类`**：转账必须留空；非转账 `大类` 必填。
- **第 5 列 `金额`**：**恒为账本主币 `amount_cents` 的非负定点十进制**（禁浮点、负号、千分位、币种符号）。
- **第 7 列 `对方账户`**：转账必填且 `!= 账户`；借贷可选；收支/预记留空。
- **第 8 列 `报销`**：仅 `""`/`待报销`/`已报销`；兼容历史「收入+报销」行；转账/借贷必须留空。
- **第 11 列 `收付状态`**：仅 `应付款`/`应收款` 可填 `未付`/`已付`，其余留空。
- **第 12 列 `借贷对方`**：仅 `借贷` 可填，其余留空。
- **第 14、17、18 列（历史外币快照）**：普通行第 14 列留空或填账本主币 ISO，第 17、18 列留空；历史外币快照行须同时填非主币 ISO、原币金额（按该币种小数位）与非负整数 `汇率x1000`（允许 `0`，如 VND），并满足 `ADR-0077 §12` 容差公式。
- **第 15–16 列 `优惠`/`手续费`**：`优惠` 仅允许 `支出`/`收入`（`应付款`/`应收款`/`转账`/`借贷` 必须留空）；`手续费` 仅允许 `支出`/`转账`（`收入`/`借贷`/`应付款`/`应收款` 必须留空）。
- **数字与小数位**：日期、金额、原币金额、优惠、手续费与 `汇率x1000` 均仅接受 ASCII 数字（`0-9`）；2 位币种小数位严格 `<= 2`（`10.000` 非法），0 位币种严禁小数点（`10.0` 非法）。
- **上下文 `currencies` 严格模式**：在 `--ledger-context` JSON 中提供 `currencies` 数组时，校验器严格检查 `deleted=0`、`enabled=1`、`decimals ∈ {0, 2}`、`decimals_unknown=0`；若省略 `currencies`，则仅回退到内置 ISO 小数位表（非严格模式，无法拦截目标账本已删除或已停用的币种）。
- CSV 中含逗号、双引号或换行的备注须按 RFC 4180 双引号包裹并把内部 `"` 转义为 `""`。

### 第 4 步：反复运行本地校验器直到 0 错（按需无损互转）

Windows 下若 `python3` 不可用，可改用 `python` 或 `py -3`：

```sh
# 1) 基础格式与数值/容差校验（离线、脱敏输出）
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.csv --book-base CNY --json

# 2) 严格对照目标账本账户/分类/成员/币种校验（推荐）
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.csv \
  --ledger-context path/to/book-context.json --json

# 3) 按需在标准 CSV 与标准 XLSX（工作表名「账单」）之间无损互转
#    注意：本脚本仅处理已符合 18 列标准表的 CSV/XLSX；旧 6 表 XLSX 须先由 AI 按 source-mappings.md 映射转换。
python3 skills/rstar-ledger-converter/scripts/csv_xlsx_convert.py --in path/to/output.csv --out path/to/output.xlsx
python3 skills/rstar-ledger-converter/scripts/validate_ledger_table.py path/to/output.xlsx \
  --ledger-context path/to/book-context.json --json
```

退出码：`0` 通过、`1` 内容校验失败、`2` 参数/IO 错。根据脱敏错误码、`row` 与 `column` 逐项修正并重跑，直到 `ok: true`（0 错）。

## 不随标准表格往返的字段（须如实告知用户）

标准 CSV/XLSX 只导入可重建的业务流水；以下字段不会随表格往返：

- 照片附件（`img_json` — 请走 `.rstar` 备份 / 照片导出 / 云同步）
- 退款子单/差额行（`from_src = 5`）与系统余额对账调整行（`detail_type = 4`）
- 组合账单分组关系（`combo_group_id` / `combo_name`，导出为独立分片行）
- 拆分/合并血缘、明细关联组、核对标记、周期绑定
- 成员分摊（v12 已退场）与借贷双币种异额（`target_amount_cents`）

## 自测

```sh
python3 skills/rstar-ledger-converter/scripts/self_test.py --root .
```
