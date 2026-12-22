# 第三方合成表头样例（`examples/third-party-synthetic/`）

本目录全部为 **100% 合成数据**，仅用于演示第 9 类第三方来源的实际表头识别、mapping 草案与问用户流程；**不是标准 18 列输出，也不是任何 App 官方导出格式或固定列名承诺**。真实账单、真实账户/商户/订单号、个人路径不得进入本目录。标准 18 列规范见 [standard-ledger-v1.md](../../references/standard-ledger-v1.md)，9 类逐表头说明见 [references/third-party-headers/README.md](../../references/third-party-headers/README.md)。

- 各 CSV 文件第 1 行为合成说明段（模拟真实导出前置说明行），第 2 行为合成表头行，之后为合成数据行；分析时必须先定位实际表头行，不能按固定行号。
- 美团、京东、银行对账单、钱迹、鲨鱼记账、随手记的列名属于「常见可能名称/按实际表头识别」的合成示意，不代表官方导出一定包含这些列。
- 小星记账夹具为 JSON 描述的合成六表参考表头（仅列旧文档有参考列名的四表；应付款/应收款不编造列名）；当前基线未落地固定适配器，且不支持二进制 `.xls`。
- 每条样例的入口/草案/必须确认项/过滤规则也记录在 [test-vectors/third-party-header-cases.json](../../test-vectors/third-party-header-cases.json) 的 9 个 Phase 1 向量条目中；`bindings`/`ignored_columns` 是可读草案说明，机器可校验的 `rstar-mapping.v1` 字段见 [references/source-mappings.md](../../references/source-mappings.md)，银行向量中的 `币种` 只绑定、不在 `ignored_columns` 重复。
- 钱迹合成正例 [qianji.mapping.draft.json](qianji.mapping.draft.json) 与 [qianji.csv](qianji.csv) + [examples/sample-ledger-context.json](../sample-ledger-context.json) 配套（`source_header_row: 2`、5 个歧义项、逐项 `confirm` 后 `run`/`verify` 字节一致），完整步骤见 [references/onboarding.md](../../references/onboarding.md)，正负样本清单见 [test-vectors/mapping-cases.json](../../test-vectors/mapping-cases.json)。

| 来源 | 合成样例 | 说明 |
|---|---|---|
| 微信支付 | [wechat-pay.csv](wechat-pay.csv) | 含普通支出与「已全额退款」待确认行；配套正例草案 [wechat-pay.mapping.draft.json](wechat-pay.mapping.draft.json)（演示 `constants` 分类、金额符号清洗、退款排除） |
| 支付宝 | [alipay.csv](alipay.csv) | 含交易成功支出与退款成功待确认行 |
| 美团 | [meituan.csv](meituan.csv) | 合成示意表头；含支出与退款待确认行 |
| 京东 | [jd.csv](jd.csv) | 合成示意表头；含支出与已取消行 |
| 银行对账单 | [bank-statement.csv](bank-statement.csv) | 合成示意表头；含借方、贷方与合计行 |
| 小星记账 | [xiaoxing.json](xiaoxing.json) | 合成 JSON 四表示意；`.xls` 不支持、待补依据+夹具 |
| 钱迹 | [qianji.csv](qianji.csv) | 合成示意表头；含支出与缺对方账户的转账行；配套正例草案 [qianji.mapping.draft.json](qianji.mapping.draft.json) |
| 鲨鱼记账 | [shayu.csv](shayu.csv) | 合成示意表头；故意缺少账户列以演示必须询问用户 |
| 随手记 | [shouji.csv](shouji.csv) | 合成示意表头；含支出、转账与成员/项目/商家扩展列 |
