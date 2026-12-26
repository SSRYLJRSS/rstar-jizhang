# v2 规则包表达能力审计（V2-4B，三方逐字段一致）

- 审计日期：2026-12-26
- 官方源：`rules-source/official-v2.json`（`id: rstar.official`，schema 2 / version 2 / minEngine 2）
- 官方源体量：`278021` bytes（`271.5 KiB`，目标 `< 300 KiB`，硬上限 `1 MiB`），`10` App / `29` 场景 / `38` 规则（上限 `200`）
- 官方源 SHA-256：`76a1f5c757bd01d94512db633fea5271b1e2e45c50c1a2d9425bdeedbb55e783`
- 输入：`rules-source/expressiveness-cases-v2.json`（38 条合成用例，与 `expressiveness-cases.json` 的 `caseId`/`expect` 一一对应）
- 机器可读结果：`rules-source/expressiveness-v2-result.json`
- 审计脚本：`scripts/audit-v2-expressiveness.py`（`--write` 确定性生成，`--check` 逐字节校验）

## 1. 结论摘要

| 指标 | 结果 |
|---|---|
| 用例 / App / 场景 / 唯一 `(sceneId, mode)` | 38 / 10 / 29 / 37 |
| `v2Covered` / `partial` / `excluded` | **38 / 0 / 0** |
| 三方逐字段一致（Built-in oracle == Rust v2 == Python v2） | **YES（0 差异）** |
| 结果分布 | `draft=29`、`emptyDraft=2`、`noMatch=7` |
| `official-v2.json` 规则数 / 大小 | 38 / 278021 bytes（达标 <300 KiB） |
| 77-C 状态 | 未执行（仍待 V2-5 golden、V2-6 切换、O3/V2-6S、发布与 `--remote` 等门禁） |

> 诚实口径说明：本表 38/38 一致证明官方 v2 包与 Rust v2 / Python v2 模拟器在 77-A 同源 38 个基准合成输入上与真实内置 oracle 逐字段零差异；其中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 为非草稿/错误码路径，正向 OCR 抽取及长尾分支覆盖由 **V2-5（`official-feed-golden-v2.json`）** 承接。

## 2. 相对 77-A v1 审计的订正与口径说明

- **v1Covered 仅子集说明**：77-A v1 审计最终结论为 v1Covered=0、partial=2（alipay/mybank a11y pay_success 仅标准版式子集，在余额归一/元后缀/退款词/仅支付方式/子串匹配 5 类反例上与内置分叉）、zero-coverage excluded=36。
- **27→28 场景计数订正**：r1 方案曾将排除清单唯一场景误写为 27；经核对 expressiveness-cases.json 集合，零覆盖排除唯一场景为 28（合计排除含 2 条部分覆盖为 29）。v1 冻结文件与历史报告按 U9 保持只读不改。
- **4 条 notice `builtinRuleId` 订正**：`alipay.receive -> alipay.notice.receive`、`jd.receive -> jd.notice.receive`、`meituan.receive -> meituan.notice.receive`、`douyin.receive -> douyin.notice.receive`
- **`caseId` vs `ruleId`**：5 条 caseId 与 ruleId 不同：alipay.receive/jd.receive/meituan.receive/douyin.receive（见上）以及 pdd.bill_detail -> pdd.a11y.bill_detail；其余 33 条同名。
- **样本偏差与未决长尾**：
  - wechat.a11y.bill_detail：合成 fixture 含「已退款」，命中退款否定闸门；三端均为 Unknown/draft=null/reason=null（Python outcome=no_match/no_rule_matched）。V2-4B 已将 cases-v2 的 expectedOutcome 从 emptyDraft 修正为 noMatch，expect 保持与 expressiveness_oracle 一致。
  - 6 条 OCR 合成 fixture 在真实内置 oracle 中均返回错误码（wechat.ocr.pay_detail→NoAmount、alipay.ocr.bill_detail→NoTime、其余 4 条→NoRule）；三端错误码一致，正向 OCR 抽取覆盖留待 V2-5 golden。
  - jd.a11y.bill_detail 与 pdd.bill_detail 规则命中并 emit.empty=true，三端均为 BillDetail/draft=null（outcome=emptyDraft）。
  - unionpay.a11y.bill_detail 分支完整性、wechat 账户多轮扫描顺序、通知多关键词商户优先级、dcep/unionpay 分支顺序等长尾分支待 V2-5 全分支 golden 进一步验证。

## 3. 38 行三方 diff 表（Built-in == Rust v2 == Python v2）

| # | caseId | ruleId | mode | app | scene | v2Class | 结果 | 规则命中 | 金额(分) | source / ocrError | 三方一致 | diff |
|---:|---|---|---|---|---|---|---|---|---:|---|---|---|
| 1 | `wechat.a11y.pay_success` | `wechat.a11y.pay_success` | a11y | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.a11y.pay_success` | 2345 | `auto:mm:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 2 | `wechat.notice.pay_success` | `wechat.notice.pay_success` | notice | wechat | `wechat.pay_success` | v2Covered | draft | `wechat.notice.pay_success` | 2345 | `auto:mm:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 3 | `wechat.ocr.pay_detail` | `wechat.ocr.pay_detail` | ocr | wechat | `wechat.pay_success` | v2Covered | noMatch | `-` | - | `NoAmount` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 4 | `wechat.ocr.pay_detail_en` | `wechat.ocr.pay_detail_en` | ocr | wechat | `wechat.pay_success` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 5 | `wechat.a11y.receive` | `wechat.a11y.receive` | a11y | wechat | `wechat.receive` | v2Covered | draft | `wechat.a11y.receive` | 1234 | `auto:mm:收款成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 6 | `wechat.notice.receive` | `wechat.notice.receive` | notice | wechat | `wechat.receive` | v2Covered | draft | `wechat.notice.receive` | 1234 | `auto:mm:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 7 | `wechat.ocr.receive_detail_en` | `wechat.ocr.receive_detail_en` | ocr | wechat | `wechat.receive` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 8 | `wechat.a11y.red_packet_receive` | `wechat.a11y.red_packet_receive` | a11y | wechat | `wechat.red_packet_receive` | v2Covered | draft | `wechat.a11y.red_packet_receive` | 888 | `auto:wechat:redpacket_in` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 9 | `wechat.a11y.red_packet_send` | `wechat.a11y.red_packet_send` | a11y | wechat | `wechat.red_packet_send` | v2Covered | draft | `wechat.a11y.red_packet_send` | 1 | `auto:wechat:redpacket_out` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 10 | `wechat.a11y.transfer` | `wechat.a11y.transfer` | a11y | wechat | `wechat.transfer` | v2Covered | draft | `wechat.a11y.transfer` | 10000 | `auto:mm:转账` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 11 | `wechat.a11y.bill_detail` | `wechat.a11y.bill_detail` | a11y | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 12 | `wechat.ocr.bill_detail` | `wechat.ocr.bill_detail` | ocr | wechat | `wechat.bill_detail` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 13 | `wechat.ocr.merchant_transfer` | `wechat.ocr.merchant_transfer` | ocr | wechat | `wechat.merchant_transfer` | v2Covered | noMatch | `-` | - | `NoRule` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 14 | `alipay.a11y.pay_success` | `alipay.a11y.pay_success` | a11y | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.a11y.pay_success` | 2345 | `auto:AlipayGphone:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 15 | `alipay.notice.pay_success` | `alipay.notice.pay_success` | notice | alipay | `alipay.pay_success` | v2Covered | draft | `alipay.notice.pay_success` | 1200 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 16 | `alipay.a11y.transfer` | `alipay.a11y.transfer` | a11y | alipay | `alipay.transfer` | v2Covered | draft | `alipay.a11y.transfer` | 10000 | `auto:AlipayGphone:转账` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 17 | `alipay.a11y.bill_detail` | `alipay.a11y.bill_detail` | a11y | alipay | `alipay.bill_detail` | v2Covered | draft | `alipay.a11y.bill_detail` | 2345 | `auto:AlipayGphone:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 18 | `alipay.receive` | `alipay.notice.receive` | notice | alipay | `alipay.receive` | v2Covered | draft | `alipay.notice.receive` | 888 | `auto:AlipayGphone:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 19 | `alipay.ocr.bill_detail` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.ocr_detail` | v2Covered | noMatch | `-` | - | `NoTime` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 20 | `jd.a11y.pay_success` | `jd.a11y.pay_success` | a11y | jd | `jd.pay_success` | v2Covered | draft | `jd.a11y.pay_success` | 2345 | `auto:mall:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 21 | `jd.notice.pay_success` | `jd.notice.pay_success` | notice | jd | `jd.pay_success` | v2Covered | draft | `jd.notice.pay_success` | 8800 | `auto:mall:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 22 | `jd.a11y.bill_detail` | `jd.a11y.bill_detail` | a11y | jd | `jd.bill_detail` | v2Covered | emptyDraft | `jd.a11y.bill_detail` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 23 | `jd.receive` | `jd.notice.receive` | notice | jd | `jd.receive` | v2Covered | draft | `jd.notice.receive` | 1200 | `auto:mall:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 24 | `meituan.a11y.bill_detail` | `meituan.a11y.bill_detail` | a11y | meituan | `meituan.bill_detail` | v2Covered | draft | `meituan.a11y.bill_detail` | 2345 | `auto:meituan:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 25 | `meituan.notice.bill_detail` | `meituan.notice.bill_detail` | notice | meituan | `meituan.bill_detail` | v2Covered | draft | `meituan.notice.bill_detail` | 2345 | `auto:meituan:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 26 | `meituan.receive` | `meituan.notice.receive` | notice | meituan | `meituan.receive` | v2Covered | draft | `meituan.notice.receive` | 888 | `auto:meituan:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 27 | `taobao.a11y.pay_success` | `taobao.a11y.pay_success` | a11y | taobao | `taobao.pay_success` | v2Covered | draft | `taobao.a11y.pay_success` | 2345 | `auto:taobao:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 28 | `douyin.a11y.pay_success` | `douyin.a11y.pay_success` | a11y | douyin | `douyin.pay_success` | v2Covered | draft | `douyin.a11y.pay_success` | 6600 | `auto:aweme:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 29 | `douyin.a11y.bill_detail` | `douyin.a11y.bill_detail` | a11y | douyin | `douyin.bill_detail` | v2Covered | draft | `douyin.a11y.bill_detail` | 1234 | `auto:aweme:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 30 | `douyin.receive` | `douyin.notice.receive` | notice | douyin | `douyin.receive` | v2Covered | draft | `douyin.notice.receive` | 500 | `auto:aweme:notification` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 31 | `pdd.bill_detail` | `pdd.a11y.bill_detail` | a11y | pdd | `pdd.bill_detail` | v2Covered | emptyDraft | `pdd.a11y.bill_detail` | - | `-` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 32 | `dcep.a11y.pay_success` | `dcep.a11y.pay_success` | a11y | dcep | `dcep.pay_success` | v2Covered | draft | `dcep.a11y.pay_success` | 1234 | `auto:dcep:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 33 | `dcep.a11y.bill_detail` | `dcep.a11y.bill_detail` | a11y | dcep | `dcep.bill_detail` | v2Covered | draft | `dcep.a11y.bill_detail` | 1234 | `auto:dcep:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 34 | `unionpay.a11y.pay_success` | `unionpay.a11y.pay_success` | a11y | unionpay | `unionpay.pay_success` | v2Covered | draft | `unionpay.a11y.pay_success` | 2345 | `auto:unionpay:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 35 | `unionpay.a11y.bill_detail` | `unionpay.a11y.bill_detail` | a11y | unionpay | `unionpay.bill_detail` | v2Covered | draft | `unionpay.a11y.bill_detail` | 1234 | `auto:unionpay:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 36 | `mybank.a11y.pay_success` | `mybank.a11y.pay_success` | a11y | mybank | `mybank.pay_success` | v2Covered | draft | `mybank.a11y.pay_success` | 2345 | `auto:phone:支付成功` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 37 | `mybank.a11y.transfer` | `mybank.a11y.transfer` | a11y | mybank | `mybank.transfer` | v2Covered | draft | `mybank.a11y.transfer` | 10000 | `auto:phone:转账` | OK | 0 diffs (builtin == rust_v2 == py_v2) |
| 38 | `mybank.a11y.bill_detail` | `mybank.a11y.bill_detail` | a11y | mybank | `mybank.bill_detail` | v2Covered | draft | `mybank.a11y.bill_detail` | 2345 | `auto:phone:账单详情` | OK | 0 diffs (builtin == rust_v2 == py_v2) |

## 4. 隐私扫描结果

- 扫描文件：`rules-source/official-v2.json`、`rules-source/expressiveness-cases-v2.json`
- 命中统计：`abs_windows_path=0, users_home=0, email=0, url=0, phone_like=0, token_like=0, bankcard_like=0`（合成订单号白名单 `2` 处）
- 说明：合成订单号 4200001234567890 来自 v1 既有合成 fixture；无真实账单、截图、邮箱、手机号、令牌或本机绝对路径。

## 5. 复现命令

```bash
python scripts/audit-v2-expressiveness.py --check
python skills/rstar-rule-author/scripts/self_test.py --v2
python scripts/check-rule-v2-parity.py --all
bash scripts/check-rules-feed.sh
```

## 6. 未确认 / 后续门禁（不宣称已完成）

- V2-5: official-feed-golden-v2.json（含正向 OCR 与全分支负例）及 gate.sh 接入
- V2-6: 活跃官方源切 v2、白名单扩 8 条、consent v2 重弹与迁移/归档验证
- V2-6S/O3: 随包官方 v2 种子或过渡版确认与实现
- V2-7: owner 发布 rules-feed/v2 与 rules-feed-v2 并通过 --remote、升级矩阵与回滚演练后删内置
