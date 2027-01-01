# v2 规则包表达能力审计（官方 v5，三方逐字段一致）

- 审计日期：2027-01-01
- 官方源：`rules-source/official-v2.json`（`id: rstar.official`，schema 2 / version 5 / minEngine 2）
- 官方源体量：`186202` bytes（`181.8 KiB`，目标 `< 300 KiB`，硬上限 `1 MiB`），`4` App / `15` 场景 / `41` 规则（上限 `200`）
- 官方源 SHA-256：`58801a10820d3066d0709bca0b542855d073245829066fead81738457d5da412`
- 输入：`rules-source/expressiveness-cases-v2.json`（64 条合成用例：19 条保留的 v1 基准用例与 `expressiveness-cases.json` 的 `caseId`/`expect` 一一对应，45 条 v3 迁移用例覆盖全部 23 条 v3 规则）
- 机器可读结果：`rules-source/expressiveness-v2-result.json`
- 审计脚本：`scripts/audit-v2-expressiveness.py`（`--write` 确定性生成，`--check` 逐字节校验）

## 1. 结论摘要

| 指标 | 结果 |
|---|---|
| 用例 / App / 场景 / 唯一 `(sceneId, mode)` | 64 / 4 / 15 / 27 |
| `v2Covered` / `partial` / `excluded` | **64 / 0 / 0** |
| 三方逐字段一致（Rust v2 == Python v2 == case.expect） | **YES（0 差异）** |
| 结果分布 | `draft=48`、`emptyDraft=1`、`noMatch=15` |
| `official-v2.json` 规则数 / 大小 | 41 / 186202 bytes（达标 <300 KiB） |
| 发布状态 | 未发布（v5 规则源待随下次签名 Release APK 生效；本审计不宣称发布完成） |

> 诚实口径说明：本表 64/64 一致证明官方 v5 包与 Rust v2 / Python v2 模拟器在 64 条合成输入上逐字段零差异；其中 19 条保留旧规则基准用例仍与 v1 冻结 expect 逐字段一致，45 条 v3 迁移用例的 expect 与 v3 合成 fixture 关键字段一致并由 Rust/Python 双端复核；其中 2 条 OCR 用例为非草稿错误路径，正向 OCR 抽取及全分支覆盖由 **v5 golden（`official-feed-golden-v5.json`）** 承接。

## 2. 相对 77-A v1 审计的订正（历史）与 v5 口径说明

- **v1Covered 仅子集说明**：77-A v1 审计最终结论为 v1Covered=0、partial=2（alipay/mybank a11y pay_success 仅标准版式子集，在余额归一/元后缀/退款词/仅支付方式/子串匹配 5 类反例上与内置分叉）、zero-coverage excluded=36。
- **27→28 场景计数订正**：r1 方案曾将排除清单唯一场景误写为 27；经核对 expressiveness-cases.json 集合，零覆盖排除唯一场景为 28（合计排除含 2 条部分覆盖为 29）。v1 冻结文件与历史报告按 U9 保持只读不改。
- **4 条 notice `builtinRuleId` 订正**：`alipay.receive -> alipay.notice.receive`、`jd.receive -> jd.notice.receive`、`meituan.receive -> meituan.notice.receive`、`douyin.receive -> douyin.notice.receive`
- **`caseId` vs `ruleId`**：v5 保留的 19 条旧规则基准用例中 2 条 caseId 与 ruleId 不同：jd.receive -> jd.notice.receive、meituan.receive -> meituan.notice.receive；45 条 v3 迁移用例以合成 fixture id 为 caseId，ruleId 为 v5 规范 id。
- **样本偏差与未决长尾**：
  - 19 条保留的旧规则基准用例（支付宝 3 a11y、微信 6 a11y + 2 英文 OCR、京东 4、美团 3，另含 1 条支付宝 OCR 错误路径）expect 与 v1 冻结 expect 逐字段一致；微信旧 a11y 输入显式 versionCode=3239 命中 codes.max 旧版组。
  - 45 条 v3 迁移用例覆盖全部 23 条 v3 规则：alipay_notice_receive_gate_blocked 由旧引擎 notification_gate 改为新闸门正例；wechat transfer_detail→wechat.transfer、pay_notice→wechat.pay_success/wechat.receive 按 v5 规范 sceneId 重映射。
  - 旧 v4 的 6 个非核心 App（网商银行/淘宝/拼多多/数字人民币/云闪付/抖音）用例随官方源 v5 收敛移除；其期望保留在归档的旧 v4 产物与 v1 冻结产物中，只作历史证据。
  - 2 条保留的 OCR 错误路径用例（wechat.ocr.receive_detail_en→NoRule、alipay.ocr.bill_detail→NoTime）与 v3 fixture 一致；正向 OCR 抽取及全分支回归由 v5 golden（official-feed-golden-v5.json）承接。

## 3. 64 行三方 diff 表（Rust v2 == Python v2 == case.expect）

| # | caseId | ruleId | mode | app | scene | v2Class | 结果 | 规则命中 | 金额(分) | source / ocrError | 三方一致 | diff |
|---:|---|---|---|---|---|---|---|---|---:|---|---|---|
| 1 | `wechat.a11y.pay_success` | `wechat.a11y.pay_success` | a11y | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.a11y.pay_success` | 2345 | `auto:mm:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 2 | `wechat.ocr.pay_detail_en` | `wechat.ocr.pay_detail_en` | ocr | wechat | `wechat.pay_success` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 3 | `wechat.a11y.receive` | `wechat.a11y.receive` | a11y | wechat | `wechat.receive` | v2Covered | draft | `wechat.a11y.receive` | 1234 | `auto:mm:收款成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 4 | `wechat.ocr.receive_detail_en` | `wechat.ocr.receive_detail_en` | ocr | wechat | `wechat.receive` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 5 | `wechat.a11y.red_packet_receive` | `wechat.a11y.red_packet_receive` | a11y | wechat | `wechat.red_packet_receive` | v2Covered | draft | `wechat.a11y.red_packet_receive` | 888 | `auto:wechat:redpacket_in` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 6 | `wechat.a11y.red_packet_send` | `wechat.a11y.red_packet_send` | a11y | wechat | `wechat.red_packet_send` | v2Covered | draft | `wechat.a11y.red_packet_send` | 1 | `auto:wechat:redpacket_out` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 7 | `wechat.a11y.transfer` | `wechat.a11y.transfer` | a11y | wechat | `wechat.transfer` | v2Covered | draft | `wechat.a11y.transfer` | 10000 | `auto:mm:转账` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 8 | `wechat.a11y.bill_detail` | `wechat.a11y.bill_detail` | a11y | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 9 | `alipay.a11y.pay_success` | `alipay.a11y.pay_success` | a11y | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.a11y.pay_success` | 2345 | `auto:AlipayGphone:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 10 | `alipay.a11y.transfer` | `alipay.a11y.transfer` | a11y | alipay | `alipay.transfer` | v2Covered | draft | `alipay.a11y.transfer` | 10000 | `auto:AlipayGphone:转账` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 11 | `alipay.a11y.bill_detail` | `alipay.a11y.bill_detail` | a11y | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.a11y.bill_detail` | 2345 | `auto:AlipayGphone:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 12 | `alipay.ocr.bill_detail` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | noMatch | `-` | - | `NoTime` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 13 | `jd.a11y.pay_success` | `jd.a11y.pay_success` | a11y | jd | `jd.pay_success` | v2Covered | draft | `jd.a11y.pay_success` | 2345 | `auto:mall:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 14 | `jd.notice.pay_success` | `jd.notice.pay_success` | notice | jd | `jd.pay_success` | v2Covered | draft | `jd.notice.pay_success` | 8800 | `auto:mall:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 15 | `jd.a11y.bill_detail` | `jd.a11y.bill_detail` | a11y | jd | `jd.bill_detail` | v2Covered | emptyDraft | `jd.a11y.bill_detail` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 16 | `jd.receive` | `jd.notice.receive` | notice | jd | `jd.receive` | v2Covered | draft | `jd.notice.receive` | 1200 | `auto:mall:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 17 | `meituan.a11y.bill_detail` | `meituan.a11y.bill_detail` | a11y | meituan | `meituan.bill_detail` | v2Covered | draft | `meituan.a11y.bill_detail` | 2345 | `auto:meituan:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 18 | `meituan.notice.bill_detail` | `meituan.notice.bill_detail` | notice | meituan | `meituan.bill_detail` | v2Covered | draft | `meituan.notice.bill_detail` | 2345 | `auto:meituan:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 19 | `meituan.receive` | `meituan.notice.receive` | notice | meituan | `meituan.receive` | v2Covered | draft | `meituan.notice.receive` | 888 | `auto:meituan:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 20 | `alipay_bill_detail_ocr_merchant_pay` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 2345 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 21 | `alipay_bill_detail_ocr_negative_closed` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 22 | `alipay_bill_detail_ocr_qr_pay` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 56 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 23 | `alipay_bill_detail_ocr_qr_receive` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 78 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 24 | `alipay_bill_detail_ocr_red_packet_in` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 88 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 25 | `alipay_bill_detail_ocr_transfer_in` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 1234 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 26 | `alipay_bill_detail_ocr_transfer_in_no_order` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.ocr.bill_detail` | 1234 | `auto:alipay:ocr_bill_detail` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 27 | `alipay_notice_negative_chat` | `alipay.notice.pay_expense` | notice | alipay | `alipay.pay_success` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 28 | `alipay_notice_negative_weather` | `alipay.notice.pay_expense` | notice | alipay | `alipay.pay_success` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 29 | `alipay_notice_pay_expense` | `alipay.notice.pay_expense` | notice | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.notice.pay_expense` | 1234 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 30 | `alipay_notice_pay_expense_2` | `alipay.notice.pay_expense` | notice | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.notice.pay_expense` | 88 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 31 | `alipay_notice_receive` | `alipay.notice.receive_success` | notice | alipay | `alipay.receive` | v2Covered | draft | `alipay.notice.receive_success` | 1234 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 32 | `alipay_notice_receive_2` | `alipay.notice.receive_success` | notice | alipay | `alipay.receive` | v2Covered | draft | `alipay.notice.receive_success` | 678 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 33 | `alipay_notice_receive_gate_blocked` | `alipay.notice.receive_success` | notice | alipay | `alipay.receive` | v2Covered | draft | `alipay.notice.receive_success` | 1234 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 34 | `alipay_pay_success_ocr_negative_failed` | `alipay.ocr.pay_success` | ocr | alipay | `alipay.pay_success` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 35 | `alipay_pay_success_ocr_qr` | `alipay.ocr.pay_success` | ocr | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.ocr.pay_success` | 1234 | `auto:alipay:ocr_pay_success` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 36 | `alipay_pay_success_ocr_touch` | `alipay.ocr.pay_success` | ocr | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.ocr.pay_success` | 678 | `auto:alipay:ocr_pay_success` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 37 | `alipay_receive_home_negative` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.bill_detail` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 38 | `wechat_bill_detail_ocr_credit_repay` | `wechat.ocr.bill_detail.credit_repay` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.credit_repay` | 4560 | `auto:wechat:ocr_bill_detail_credit_repay` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 39 | `wechat_bill_detail_ocr_generic` | `wechat.ocr.bill_detail.generic` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.generic` | 999 | `auto:wechat:ocr_bill_detail_generic` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 40 | `wechat_bill_detail_ocr_group_collection` | `wechat.ocr.bill_detail.group_collection` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.group_collection` | 188 | `auto:wechat:ocr_bill_detail_group_collection` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 41 | `wechat_bill_detail_ocr_merchant_pay` | `wechat.ocr.bill_detail.merchant_pay` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.merchant_pay` | 1234 | `auto:wechat:ocr_bill_detail_merchant_pay` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 42 | `wechat_bill_detail_ocr_merchant_pay_tencent` | `wechat.ocr.bill_detail.merchant_pay` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.merchant_pay` | 200 | `auto:wechat:ocr_bill_detail_merchant_pay` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 43 | `wechat_bill_detail_ocr_merchant_transfer` | `wechat.ocr.bill_detail.merchant_transfer` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.merchant_transfer` | 234 | `auto:wechat:ocr_bill_detail_merchant_transfer` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 44 | `wechat_bill_detail_ocr_negative_failed` | `wechat.ocr.bill_detail.generic` | ocr | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 45 | `wechat_bill_detail_ocr_qr_pay` | `wechat.ocr.bill_detail.qr_pay` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.qr_pay` | 999 | `auto:wechat:ocr_bill_detail_qr_pay` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 46 | `wechat_bill_detail_ocr_qr_receive` | `wechat.ocr.bill_detail.qr_receive` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.qr_receive` | 188 | `auto:wechat:ocr_bill_detail_qr_receive` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 47 | `wechat_bill_detail_ocr_red_packet_receive` | `wechat.ocr.bill_detail.red_packet_receive` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.red_packet_receive` | 188 | `auto:wechat:ocr_bill_detail_red_packet_receive` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 48 | `wechat_bill_detail_ocr_red_packet_send` | `wechat.ocr.bill_detail.red_packet_send` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.red_packet_send` | 123 | `auto:wechat:ocr_bill_detail_red_packet_send` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 49 | `wechat_bill_detail_ocr_refund` | `wechat.ocr.bill_detail.refund` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.refund` | 123 | `auto:wechat:ocr_bill_detail_refund` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 50 | `wechat_bill_detail_ocr_transfer_in` | `wechat.ocr.bill_detail.transfer_in` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.transfer_in` | 6600 | `auto:wechat:ocr_bill_detail_transfer_in` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 51 | `wechat_bill_detail_ocr_transfer_out` | `wechat.ocr.bill_detail.transfer_out` | ocr | wechat | `wechat.bill_detail` | v2Covered | draft | `wechat.ocr.bill_detail.transfer_out` | 1800 | `auto:wechat:ocr_bill_detail_transfer_out` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 52 | `wechat_bill_list_ocr_negative` | `wechat.ocr.bill_detail.generic` | ocr | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `ListPage` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 53 | `wechat_notice_negative_chat` | `wechat.notice.pay_done` | notice | wechat | `wechat.pay_success` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 54 | `wechat_notice_negative_pay_score` | `wechat.notice.pay_done` | notice | wechat | `wechat.pay_success` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 55 | `wechat_notice_negative_refund_no_amount` | `wechat.notice.receive_qr` | notice | wechat | `wechat.receive` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 56 | `wechat_notice_pay_done` | `wechat.notice.pay_done` | notice | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.notice.pay_done` | 1234 | `auto:mm:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 57 | `wechat_notice_receive_qr` | `wechat.notice.receive_qr` | notice | wechat | `wechat.receive` | v2Covered | draft | `wechat.notice.receive_qr` | 678 | `auto:mm:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 58 | `wechat_pay_success_ocr_pdd` | `wechat.ocr.pay_success` | ocr | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.ocr.pay_success` | 1234 | `auto:wechat:ocr_pay_success` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 59 | `wechat_pay_success_ocr_qr` | `wechat.ocr.pay_success` | ocr | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.ocr.pay_success` | 321 | `auto:wechat:ocr_pay_success` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 60 | `wechat_red_detail_ocr_receive_negative` | `wechat.ocr.bill_detail.red_packet_receive` | ocr | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 61 | `wechat_red_detail_ocr_send` | `wechat.ocr.red_packet_send` | ocr | wechat | `wechat.red_packet_send` | v2Covered | draft | `wechat.ocr.red_packet_send` | 666 | `auto:wechat:ocr_red_packet_send` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 62 | `wechat_transfer_detail_ocr_in_received` | `wechat.ocr.transfer_in_received` | ocr | wechat | `wechat.transfer` | v2Covered | draft | `wechat.ocr.transfer_in_received` | 666 | `auto:wechat:ocr_transfer_in_received` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 63 | `wechat_transfer_detail_ocr_out_pending` | `wechat.ocr.transfer_out_pending` | ocr | wechat | `wechat.transfer` | v2Covered | draft | `wechat.ocr.transfer_out_pending` | 250 | `auto:wechat:ocr_transfer_out_pending` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 64 | `wechat_transfer_detail_ocr_out_received` | `wechat.ocr.transfer_out_received` | ocr | wechat | `wechat.transfer` | v2Covered | draft | `wechat.ocr.transfer_out_received` | 321 | `auto:wechat:ocr_transfer_out_received` | OK | 0 diffs (builtin == rust_v2 == py_v2) |

## 4. 隐私扫描结果

- 扫描文件：`rules-source/official-v2.json`、`rules-source/expressiveness-cases-v2.json`
- 命中统计：`abs_windows_path=0, users_home=0, email=0, url=0, phone_like=0, token_like=0, bankcard_like=0`（合成订单号白名单 `6` 处）
- 说明：合成订单号 4200001234567890、0000000000000000、20260101000000001 分别来自 v1 与 v3 合成 fixture 的占位订单号；无真实账单、截图、邮箱、手机号、令牌或本机绝对路径。

## 5. 复现命令

```bash
python scripts/audit-v2-expressiveness.py --check
python skills/rstar-rule-author/scripts/self_test.py --v2
python scripts/check-rule-v2-parity.py --all
bash scripts/check-rules-feed.sh
```

## 6. 未确认 / 后续门禁（不宣称已完成）

- 真机实测：支付宝「已转入余额」收款、余额宝转入拦截、微信 8.0.81 版本路由与 OCR 坐标（ADR-0112 后续）
- rules-feed-v2 首次 GitHub Release 与 check-rules-feed.sh --remote（owner 授权后）
- 下一次签名 Release APK 经 verify_release_apk.sh 验签、装机与库内对账
