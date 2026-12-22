# 第三方 9 类来源逐表头说明（总览与通用规则）

> 适用 Skill：`rstar-ledger-converter`。本目录说明 9 类第三方账单导出形态、逐表头含义/别名/单元格格式/约束与过滤底线、不确定时的问用户话术、mapping 草案示例及合成夹具/向量。
>
> **不是自动解析承诺**：本 Skill 当前不内置第三方账单解析器，App 也不提供第三方账单直导入口。第三方来源一律走「只读查看实际表头 → 逐表头说明判断列对应 → 生成 `mapping.draft.json` → 用户逐项确认并生成 `mapping.confirmed.json` → `safe_convert.py run/verify` 确定性重放与验收」。模型只提草案与问题，不猜歧义金额/日期，不编造源文件未出现的列，不直接写最终 18 列。
>
> **隐私边界**：本目录、示例与测试向量全部只使用合成表头与合成值；真实账单原文、真实账户/商户/订单号、个人路径不得写入仓库、示例、对话或提交。

## 两类路径与边界

- **固定适配器**：仅服务有版本、有仓库依据且有合成源夹具/期望向量的来源——旧 Rstar CSV（v4/v1/v2/v3）与旧 6 表 XLSX；小星记账先补当前基线依据与合成夹具后再另卡立项，当前不把旧文档列名当成已实现固定适配器，也不支持二进制 `.xls`。
- **第三方 9 类**：微信支付、支付宝、美团、京东、银行对账单、小星记账、钱迹、鲨鱼记账、随手记。全部按本目录说明走「表头说明 + mapping 草案 + 用户确认 + 脚本重放」，不因暂无固定解析脚本而省略或拒绝说明。
- **目标格式**：冻结的 [standard-ledger-v1.md](../standard-ledger-v1.md) 18 列标准单表（CSV 或工作表名 `账单` 的 XLSX）；列序与值域不变。所有表格校验命令均须带完整严格 `--ledger-context`（以当前脚本与门禁口径为准）。

## 9 类来源文档与合成样例索引

| 来源 | 依据状态 | 逐表头说明 | 合成表头样例 | 向量 |
|---|---|---|---|---|
| 微信支付 | 公开常见版本，仓库未固化导出解析器；按实际表头核对 | [wechat-pay.md](wechat-pay.md) | [wechat-pay.csv](../../examples/third-party-synthetic/wechat-pay.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 支付宝 | 旧 ADR-0060 / 历史 `csvio.rs` 证实过部分别名；当前基线已移除适配器，按实际表头核对 | [alipay.md](alipay.md) | [alipay.csv](../../examples/third-party-synthetic/alipay.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 美团 | 仓库无依据且公开文档未确认固定列名：常见可能名称/按实际表头识别 | [meituan.md](meituan.md) | [meituan.csv](../../examples/third-party-synthetic/meituan.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 京东 | 仓库无依据且公开文档未确认固定列名：常见可能名称/按实际表头识别 | [jd.md](jd.md) | [jd.csv](../../examples/third-party-synthetic/jd.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 银行对账单 | 各行格式差异大，无固定列名：按实际表头识别 | [bank-statement.md](bank-statement.md) | [bank-statement.csv](../../examples/third-party-synthetic/bank-statement.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 小星记账 | 仓库历史文档/ADR-0067 记录六表列名参考；当前基线待补依据+夹具，不支持 `.xls` | [xiaoxing.md](xiaoxing.md) | [xiaoxing.json](../../examples/third-party-synthetic/xiaoxing.json) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 钱迹 | 仓库无依据且公开文档未确认固定列名：常见可能名称/按实际表头识别 | [qianji.md](qianji.md) | [qianji.csv](../../examples/third-party-synthetic/qianji.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 鲨鱼记账 | 仓库无依据且公开文档未确认固定列名：常见可能名称/按实际表头识别 | [shayu.md](shayu.md) | [shayu.csv](../../examples/third-party-synthetic/shayu.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |
| 随手记 | 仓库无依据且公开文档未确认固定列名：常见可能名称/按实际表头识别 | [shouji.md](shouji.md) | [shouji.csv](../../examples/third-party-synthetic/shouji.csv) | [third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) |

合成样例总说明见 [examples/third-party-synthetic/README.md](../../examples/third-party-synthetic/README.md)；旧 Rstar CSV / 旧 6 表固定适配器映射见 [source-mappings.md](../source-mappings.md)。

## 通用工作流（四步，不能跳步）

> **空值口径**：源单元格的空串/空白表示「未提供」，不等于 `0`、空分类或默认账户；日期、金额、方向、账户、分类等关键字段为空时必须列入待确认，不得补默认。未知枚举/状态值同样不得猜。

1. **只读识别**：只读打开本地文件，先找说明段/元信息行之后的真实表头行，逐列登记实际表头（不假设所有版本列序一致）；确认来源类型、编码、分隔符、工作表/多账本结构。敏感原值只在本机查看，不复制进对话或仓库。
2. **逐列绑定草案**：按对应来源文档，对每个实际出现的源列给出「绑定到目标 18 列某一列」或「列入 `ignored_columns` 并写原因」。必须覆盖所有可能影响金额、日期、类型、排除决策、币种或备注的列；每个目标数据相关列都有绑定或明确待确认项。源文件未出现的列绝不能出现在绑定里，也不能假设它存在。
3. **歧义问用户**：金额方向/符号、日期列选择与缺失时间、退款/关单/中性交易/合并行、账户/分类/成员对应、多币种与主币金额/汇率、手续费/优惠口径、未知列取舍等，全部列入必须确认项并向用户提问；用户未答复时**暂停并保持 `draft`**，不猜默认值。
4. **用户确认后脚本重放**：模型只生成 `work/receipts/mapping.draft.json`（无最终 `confirmations`）。用户通过本地复核预览前 20 行、逐列表头绑定与全部歧义项并逐项确认后，本地向导生成 `work/receipts/mapping.confirmed.json`；随后由 `safe_convert.py run/verify` 按已确认 mapping 与严格 context 确定性重放、生成标准 18 列表并核验收据。未确认草案永远不能当 final 交付；重放失败或歧义未确认必须停下。

### 两层表头约束（固定适配器 vs generic mapping）

- **固定适配器层**：实际表头必须精确等于该适配器版本的期望列名与列序（哈希一致）；多列、少列、改名、重排、未知表头直接拒绝（如 `adapter_header_mismatch` / `adapter_missing_header` / `adapter_unexpected_header`），不自动修正、不退回 generic。
- **generic mapping 层**：显式允许改名/重排，但必须满足：mapping 带头部哈希且等于实际表头；每个目标数据相关列有绑定；每个有数据作用的源列被绑定或列入 `ignored_columns` 且写原因；无重复目标绑定、无冲突映射或猜测默认；源文件与目标 context 哈希须匹配。校验失败使用独立稳定码（如 `mapping_header_hash_mismatch` / `mapping_unbound_column` / `mapping_duplicate_target`），不得与固定适配器层混用口径。

### 通用底线：退款 / 关单 / 中性交易 / 合并行 / 手续费 / 优惠

- **退款/退回**：优先按状态与备注线索标为待确认；退款行与原单同时出现时不得双记，也不得擅自冲销原单。由用户选择跳过退款行、仅保留原单、仅保留退款行或单独处理，并在 mapping 中记录。
- **关单/失败/取消**：交易关闭、已取消、支付失败、待付款、退款成功等非成功状态默认跳过并报告原因；是否保留必须经用户确认，不得混入正常收支。
- **中性交易**：`收/支` 为 `不计收支`、`/` 或支付方式/提现/充值/理财/还款等不构成收支的行，默认列入待确认；用户可选择跳过、记为转账（须补齐对方账户）或保留为 `不计收支=是`。
- **合并行/拆分**：同一订单多行、合并账单分组、拆分子单或汇总行，不得按猜测去重或合并；必须向用户确认哪些行保留以及金额口径，源行数与输出行数 + 排除数的关系须可核对。
- **手续费**：仅标准 `支出`/`转账` 允许写第 16 列 `手续费`；独立手续费列/行或从金额中扣除的手续费须用户确认口径，不能把手续费重复计入金额，也不能给 `收入`/`借贷`/`应付款`/`应收款` 填手续费。
- **优惠**：仅标准 `支出`/`收入` 允许写第 15 列 `优惠`；优惠/立减/红包/抵扣与金额是「原价减优惠」还是「已实付」须按实际表头与用户确认，不能重复扣减或凭空补列。
- **外币/多币种**：缺少主币金额、原币金额或汇率信息时禁止自行联网查汇率或猜测换算；按待确认处理，必要时用户补值后再生成；`KWD`/`BHD`/`OMR`/`JOD`/`TND`/`LYD`/`IQD` 等 3 位小数币种不能作为可入账主币/快照直接写入。

## 通用问用户话术模板（可复制）

以下模板适用全部 9 类；具体来源的额外问题见各自文件。**未答复时统一回复/动作：暂停生成，保持 `draft`，不产出 `confirmed`/final，不猜默认值。**

```text
【确认账户】源文件的「{支付方式/账户列}」值「{值}」应映射到目标账本哪个账户？
选项：A. 精确同名账户「{账户A}」；B. 其他已有账户「{请填写}」；C. 先跳过这些行。
未收到确认前我不会生成最终账单。

【确认方向】源行「{行摘要}」无法唯一判断是支出还是收入（或属于中性交易）。
选项：A. 支出；B. 收入；C. 转账（对方账户：{请填写}）；D. 记为不计收支=是；E. 跳过不导入。
请选择；未确认前暂停。

【确认分类】源行「{行摘要}」的大类/小类在目标账本中无法唯一对应。
选项：A. 大类「{候选}」/小类「{候选}」；B. 我在 R星账本先创建后再通知你；C. 先跳过。
请指定大类与小类（转账行按规范留空）；未确认前暂停。

【确认状态与退款】检测到 {N} 行状态为「{状态}」或疑似退款/退回（依据：{列名与值}）。
选项：A. 全部跳过；B. 仅保留原交易并跳过退款行；C. 仅保留退款行；D. 保留为不计收支=是；E. 其他（请说明）。
未确认前暂停，不会自行冲销或去重。

【确认合并/重复行】检测到同一订单/同金额同类可能为合并行或重复行。
选项：A. 按源行全部保留（不去重）；B. 提供去重规则（{请填写}）；C. 跳过指定行（请列出行号）。
未确认前暂停。

【确认时间】源文件日期列「{列名}」缺失时间部分或格式为「{格式}」。
选项：A. 按 00:00:00 补齐；B. 按指定列/时间「{请填写}」；C. 该列不是交易日期，改用「{列名}」；D. 跳过这些行。
未确认前不补默认时间。

【确认金额/手续费/优惠】源文件金额列「{列名}」为「{示例值}」，另有「{手续费/优惠列与值}」。
选项：A. 第 5 列金额取「{列名}」，手续费/优惠写入对应列；B. 第 5 列金额已扣除手续费/优惠，手续费/优惠列忽略；C. 其他口径（请说明）。
未确认前不计算、不猜测。

【确认多币种】检测到非主币「{币种}」或缺少主币金额/原币金额/汇率。
选项：A. 我提供主币金额、原币金额与汇率x1000；B. 按账本主币处理（仅当我明确确认）；C. 跳过这些行。
禁止自行联网拉汇率或猜测换算；未确认前暂停。

【确认未知列】实际表头含未在说明中出现的列「{列名}」，样例值「{脱敏/合成示意}」。
选项：A. 忽略且不写入标准表（理由：{请确认}）；B. 归入备注（写入方式：{请填写}）；C. 映射到目标列「{列名}」（仅标准 18 列内）。
未确认前不得擅自丢弃或编造列义。
```

## 通用 `rstar-mapping.v1` 草案骨架（机器可校验字段）

完整 schema、字段约束、金额/日期策略、排除原因枚举与确认记录见 [source-mappings.md](../source-mappings.md) 的「`rstar-mapping.v1` 草案 / 确认文件 schema」。下面只示意最小形状：模型只写 `status: "draft"` 且 `confirmations: []`；实际表头未出现的源列不得写进 `target_columns`；每个实际源表头列恰好绑定一次或列入 `ignored_columns` 并写理由；全部歧义写入 `ambiguities` 并给候选，`draft_choice` 必须是草案已实际实现的候选。

```json
{
  "schema": "rstar-mapping.v1",
  "mapping_id": "{来源}-{合成标识}",
  "mapping_version": 1,
  "status": "draft",
  "source_format": "csv",
  "source_header_row": 2,
  "source_header_sha256": "{选中表头指纹}",
  "source_file_sha256": "{源文件原始字节 SHA-256}",
  "context_sha256": "{严格 context 原始字节 SHA-256}",
  "target_columns": {
    "类型": "收/支",
    "日期": "交易时间",
    "大类": null,
    "小类": null,
    "金额": "金额(元)",
    "账户": "支付方式",
    "对方账户": null,
    "报销": null,
    "不计收支": null,
    "不计预算": null,
    "收付状态": null,
    "借贷对方": null,
    "备注": "商品",
    "币种": null,
    "优惠": null,
    "手续费": null,
    "原币金额": null,
    "汇率x1000": null
  },
  "constants": {"大类": "{用户确认的统一大类}", "小类": "{用户确认的统一小类}"},
  "ignored_columns": [
    {"column": "订单号", "reason": "仅用于去重/审计，不映射标准 18 列"}
  ],
  "enums": {
    "类型": {"支出": "支出", "收入": "收入"},
    "账户": {"{支付方式原值}": "{目标账本已有账户名}"}
  },
  "amount_strategy": {"mode": "direct", "strip_symbols": ["¥", "￥"], "strip_thousands": true},
  "date_strategy": {"mode": "standard"},
  "exclude_rules": [
    {"column": "收/支", "equals": "不计收支", "reason": "neutral"}
  ],
  "ambiguities": [
    {
      "id": "amb-account",
      "topic": "account_mapping",
      "question": "支付方式X对应目标账本哪个已有账户？",
      "candidates": ["映射到示例银行卡", "跳过这些行"],
      "draft_choice": "映射到示例银行卡"
    }
  ],
  "confirmations": []
}
```

> 草案中的 `confirmations` 必须为 `[]`；模型不得代写确认记录。用户通过 `safe_convert.py preview` 看全部歧义与前后各 20 行预览，再由 `safe_convert.py confirm` 逐项选择候选并输入 `CONFIRM` 后，本地向导才写出带 `confirmations` 的 `mapping.confirmed.json`；随后 `safe_convert.py run/verify` 确定性重放与验收。9 类说明中 `bindings`/`must_confirm` 等中文表格仅是草案说明，机器文件以 `source-mappings.md` 的 schema 为准。
