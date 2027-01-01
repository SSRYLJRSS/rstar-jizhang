# v2 全分支等价黄金覆盖与差异报告（V2-5 / 77-C0）

> **归档说明（ADR-0114，2027-01-01）**：本文是 V2-5 时点（官方包 v4、191 例、304,862 B、10 App / 29 场景 / 38 规则）的历史证据，文中 191/191、304,862 B、38 规则、202 向量等数字均不再代表当前状态。原 `crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json` 已归档到 `crates/rstar-autoparse/tests/fixtures/archive/official-feed-golden-v2.json`（300,142 B、SHA-256 `13da1ad8…`），当前回归集为 v5 的 `crates/rstar-autoparse/tests/fixtures/official-feed-golden-v5.json`（86 例：京东 11 + 美团 9 + v3 45 + 微信版本路由 7 + stale/禁用 8；官方包 v5 / 4 App / 15 场景 / 41 规则 / 186,202 B）；当前表达力审计 64/64 `v2Covered`、parity 225 validation + 210 simulate（见 `docs/reports/v2-expressiveness-audit.md`）。下文命令与哈希按历史归档理解，`official_feed_golden` 现在只重放 v5 回归集。

> **V2-5F2 更新（修复后）**：37 项差异已修复并落地到规则包 v3；黄金回放 191/191 PASS，已接入 `scripts/gate.sh` 与 `scripts/check-rules-feed.sh`，最终哈希、独立复跑与边界见 §7。以下 §1–§6 保留修复前基线记录，不代表当前状态。
>
> **历史基线状态（修复前；当前状态以顶部 V2-5F2 更新与 §7 为准）**：37 项差异已在 V2-5F1/F2 修复并落地到规则包 v3；黄金回放 191/191 PASS，已接入 `scripts/gate.sh` 与 `scripts/check-rules-feed.sh`。

## 1. 黄金来源、基线与哈希

| 项 | 值 |
|---|---|
| 基线提交（V2-2 之前 main / V2-1D） | `b2586fc979f2064d8a98f64e4406276d53d9bc6a` |
| 当前分支基线 | `3fdb7e95`（`SSRYLJRSS/v2-5`，含 V2-2 I0–I9、V2-4A/B、V2-3） |
| 合成输入语料 | `crates/rstar-autoparse/tests/fixtures/official-feed-golden-inputs-v2.json`（SHA-256: `63f12fed12310b07161cb0d6ac8cb8557ef0af1a340330f878ebf748f07865fc`） |
| 冻结黄金产物（待修规则/引擎后冻结提交） | `crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json`（300142 bytes，SHA-256: `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`） |
| 生成器脚本 | `scripts/gen-official-feed-golden.sh`（`git archive` 隔离临时目录 + `--offline` 构建运行基线内置入口） |
| 重放测试 | `crates/rstar-autoparse/tests/official_feed_golden.rs`（仅调公共 API，不调用内置解析） |
| 幂等性校验 | 连续两次生成逐字节 `cmp -s` → `IDEMPOTENT_OK` |
| 基线诊断说明 | `b2586fc9` 的 `parse_ocr_with_overrides` 已返回真实 `OcrParsed.{rule_id,min_conf_permille,notes}`；`ocr::parse_ocr_candidates_with_diag` 为 V2-2 I4 新增，在 `official_feed_golden.rs` 重放 v2 时同步比对 `OcrEvalDiag` |
| 第二人复跑记录 | codex 与 opencode2 两路只读独立复跑 `gen-official-feed-golden.sh`，均输出 191 用例 / 300,142 B / SHA-256 `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`，与冻结黄金逐字节一致；F2 两路复核均 APPROVE（2026-12-26） |

### 复现命令

```bash
bash scripts/gen-official-feed-golden.sh
bash scripts/gen-official-feed-golden.sh --out /tmp/golden-rerun.json && cmp -s crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json /tmp/golden-rerun.json
cargo test -p rstar-autoparse --test official_feed_golden
```

## 2. 用例统计（总计 191 条：通过 154 / 差异 37）

### 按模式

| 模式 | 总数 | 通过 | 差异 |
|---|---:|---:|---:|
| `a11y` | 114 | 88 | 26 |
| `notice` | 31 | 30 | 1 |
| `ocr` | 46 | 36 | 10 |

### 按类别

| 类别 | 总数 | 通过 | 差异 |
|---|---:|---:|---:|
| `a11y_longtail` | 39 | 24 | 15 |
| `a11y_negative` | 11 | 8 | 3 |
| `amount_edge` | 4 | 2 | 2 |
| `baseline38` | 38 | 38 | 0 |
| `fixture21` | 21 | 19 | 2 |
| `notice_negative` | 5 | 5 | 0 |
| `notice_positive` | 11 | 10 | 1 |
| `ocr_negative` | 16 | 15 | 1 |
| `ocr_positive` | 22 | 13 | 9 |
| `order_id` | 1 | 1 | 0 |
| `override_disable` | 7 | 7 | 0 |
| `red_packet` | 9 | 9 | 0 |
| `time_edge` | 7 | 3 | 4 |

### 按 App

`alipay`=42, `dcep`=6, `douyin`=8, `jd`=11, `meituan`=9, `mybank`=3, `other`=2, `pdd`=5, `taobao`=3, `unionpay`=11, `wechat`=91

## 3. 38 行场景 → 黄金用例矩阵

| # | caseId | v2 ruleId | mode | app | scene | 基准用例 | 同场景扩展（差异数） |
|---:|---|---|---|---|---|---|---|
| 1 | `wechat.a11y.pay_success` | `wechat.a11y.pay_success` | a11y | wechat | `wechat.pay_success` | `baseline38.wechat.a11y.pay_success` (PASS) | +8 (2 差异) |
| 2 | `wechat.notice.pay_success` | `wechat.notice.pay_success` | notice | wechat | `wechat.pay_success` | `baseline38.wechat.notice.pay_success` (PASS) | +1 (0 差异) |
| 3 | `wechat.ocr.pay_detail` | `wechat.ocr.pay_detail` | ocr | wechat | `wechat.pay_success` | `baseline38.wechat.ocr.pay_detail` (PASS) | +28 (6 差异) |
| 4 | `wechat.ocr.pay_detail_en` | `wechat.ocr.pay_detail_en` | ocr | wechat | `wechat.pay_success` | `baseline38.wechat.ocr.pay_detail_en` (PASS) | +28 (6 差异) |
| 5 | `wechat.a11y.receive` | `wechat.a11y.receive` | a11y | wechat | `wechat.receive` | `baseline38.wechat.a11y.receive` (PASS) | +2 (2 差异) |
| 6 | `wechat.notice.receive` | `wechat.notice.receive` | notice | wechat | `wechat.receive` | `baseline38.wechat.notice.receive` (PASS) | +1 (0 差异) |
| 7 | `wechat.ocr.receive_detail_en` | `wechat.ocr.receive_detail_en` | ocr | wechat | `wechat.receive` | `baseline38.wechat.ocr.receive_detail_en` (PASS) | +1 (0 差异) |
| 8 | `wechat.a11y.red_packet_receive` | `wechat.a11y.red_packet_receive` | a11y | wechat | `wechat.red_packet_receive` | `baseline38.wechat.a11y.red_packet_receive` (PASS) | +2 (0 差异) |
| 9 | `wechat.a11y.red_packet_send` | `wechat.a11y.red_packet_send` | a11y | wechat | `wechat.red_packet_send` | `baseline38.wechat.a11y.red_packet_send` (PASS) | +1 (0 差异) |
| 10 | `wechat.a11y.transfer` | `wechat.a11y.transfer` | a11y | wechat | `wechat.transfer` | `baseline38.wechat.a11y.transfer` (PASS) | +2 (0 差异) |
| 11 | `wechat.a11y.bill_detail` | `wechat.a11y.bill_detail` | a11y | wechat | `wechat.bill_detail` | `baseline38.wechat.a11y.bill_detail` (PASS) | +5 (5 差异) |
| 12 | `wechat.ocr.bill_detail` | `wechat.ocr.bill_detail` | ocr | wechat | `wechat.bill_detail` | `baseline38.wechat.ocr.bill_detail` (PASS) | +3 (1 差异) |
| 13 | `wechat.ocr.merchant_transfer` | `wechat.ocr.merchant_transfer` | ocr | wechat | `wechat.merchant_transfer` | `baseline38.wechat.ocr.merchant_transfer` (PASS) | +2 (2 差异) |
| 14 | `alipay.a11y.pay_success` | `alipay.a11y.pay_success` | a11y | alipay | `alipay.pay_success` | `baseline38.alipay.a11y.pay_success` (PASS) | +8 (2 差异) |
| 15 | `alipay.notice.pay_success` | `alipay.notice.pay_success` | notice | alipay | `alipay.pay_success` | `baseline38.alipay.notice.pay_success` (PASS) | +6 (1 差异) |
| 16 | `alipay.a11y.transfer` | `alipay.a11y.transfer` | a11y | alipay | `alipay.transfer` | `baseline38.alipay.a11y.transfer` (PASS) | +0 (0 差异) |
| 17 | `alipay.a11y.bill_detail` | `alipay.a11y.bill_detail` | a11y | alipay | `alipay.bill_detail` | `baseline38.alipay.a11y.bill_detail` (PASS) | +9 (1 差异) |
| 18 | `alipay.receive` | `alipay.notice.receive` | notice | alipay | `alipay.receive` | `baseline38.alipay.receive` (PASS) | +1 (0 差异) |
| 19 | `alipay.ocr.bill_detail` | `alipay.ocr.bill_detail` | ocr | alipay | `alipay.ocr_detail` | `baseline38.alipay.ocr.bill_detail` (PASS) | +2 (1 差异) |
| 20 | `jd.a11y.pay_success` | `jd.a11y.pay_success` | a11y | jd | `jd.pay_success` | `baseline38.jd.a11y.pay_success` (PASS) | +1 (0 差异) |
| 21 | `jd.notice.pay_success` | `jd.notice.pay_success` | notice | jd | `jd.pay_success` | `baseline38.jd.notice.pay_success` (PASS) | +1 (0 差异) |
| 22 | `jd.a11y.bill_detail` | `jd.a11y.bill_detail` | a11y | jd | `jd.bill_detail` | `baseline38.jd.a11y.bill_detail` (PASS) | +2 (2 差异) |
| 23 | `jd.receive` | `jd.notice.receive` | notice | jd | `jd.receive` | `baseline38.jd.receive` (PASS) | +0 (0 差异) |
| 24 | `meituan.a11y.bill_detail` | `meituan.a11y.bill_detail` | a11y | meituan | `meituan.bill_detail` | `baseline38.meituan.a11y.bill_detail` (PASS) | +2 (2 差异) |
| 25 | `meituan.notice.bill_detail` | `meituan.notice.bill_detail` | notice | meituan | `meituan.bill_detail` | `baseline38.meituan.notice.bill_detail` (PASS) | +1 (0 差异) |
| 26 | `meituan.receive` | `meituan.notice.receive` | notice | meituan | `meituan.receive` | `baseline38.meituan.receive` (PASS) | +0 (0 差异) |
| 27 | `taobao.a11y.pay_success` | `taobao.a11y.pay_success` | a11y | taobao | `taobao.pay_success` | `baseline38.taobao.a11y.pay_success` (PASS) | +1 (0 差异) |
| 28 | `douyin.a11y.pay_success` | `douyin.a11y.pay_success` | a11y | douyin | `douyin.pay_success` | `baseline38.douyin.a11y.pay_success` (PASS) | +0 (0 差异) |
| 29 | `douyin.a11y.bill_detail` | `douyin.a11y.bill_detail` | a11y | douyin | `douyin.bill_detail` | `baseline38.douyin.a11y.bill_detail` (PASS) | +1 (1 差异) |
| 30 | `douyin.receive` | `douyin.notice.receive` | notice | douyin | `douyin.receive` | `baseline38.douyin.receive` (PASS) | +1 (0 差异) |
| 31 | `pdd.bill_detail` | `pdd.a11y.bill_detail` | a11y | pdd | `pdd.bill_detail` | `baseline38.pdd.bill_detail` (PASS) | +4 (0 差异) |
| 32 | `dcep.a11y.pay_success` | `dcep.a11y.pay_success` | a11y | dcep | `dcep.pay_success` | `baseline38.dcep.a11y.pay_success` (PASS) | +2 (2 差异) |
| 33 | `dcep.a11y.bill_detail` | `dcep.a11y.bill_detail` | a11y | dcep | `dcep.bill_detail` | `baseline38.dcep.a11y.bill_detail` (PASS) | +1 (0 差异) |
| 34 | `unionpay.a11y.pay_success` | `unionpay.a11y.pay_success` | a11y | unionpay | `unionpay.pay_success` | `baseline38.unionpay.a11y.pay_success` (PASS) | +1 (1 差异) |
| 35 | `unionpay.a11y.bill_detail` | `unionpay.a11y.bill_detail` | a11y | unionpay | `unionpay.bill_detail` | `baseline38.unionpay.a11y.bill_detail` (PASS) | +8 (4 差异) |
| 36 | `mybank.a11y.pay_success` | `mybank.a11y.pay_success` | a11y | mybank | `mybank.pay_success` | `baseline38.mybank.a11y.pay_success` (PASS) | +0 (0 差异) |
| 37 | `mybank.a11y.transfer` | `mybank.a11y.transfer` | a11y | mybank | `mybank.transfer` | `baseline38.mybank.a11y.transfer` (PASS) | +0 (0 差异) |
| 38 | `mybank.a11y.bill_detail` | `mybank.a11y.bill_detail` | a11y | mybank | `mybank.bill_detail` | `baseline38.mybank.a11y.bill_detail` (PASS) | +0 (0 差异) |

## 4. 负例与长尾覆盖清单

- **既有 21 个 `.fixture` 迁移输入**（`fixture21.*`，原文件字节未改）：19/21 通过；差异为 `fixture21.douyin_yuefu_repay`（误记支出 108.00）与 `fixture21.meituan_repay`（无草稿但 `page/sceneId` 不同）。
- **OCR 正向与诊断（F6）**：`ocr_pos.*`（22 条，覆盖全部 6 条 OCR 规则、独立金额、置信度 599/600 边界、缺失版本 `versionUnknown`、币种模板/USD/未知 ISO 忽略、几何乱序）。
- **OCR 负例（F6）**：`ocr_neg.*`（16 条：空文本、不支持包、无状态锚点、版本不匹配、中英文列表页、多金额、失败页、无金额、无时间、缺年份、中英文裸 `$`、币种冲突、方向歧义/冲突）。
- **时间与过旧闸门（U7）**：`time_edge.*`（7 条：支付宝/微信/京东/收款详情 >30min、近期、未来时间不过旧、无时间回退 `now_ms`）。
- **金额/空/自身 UI/退款守卫**：`amount_edge.*`（4 条：0 元、`¥0.00` 不挡小数、大额逗号、超限）、`a11y_neg.*`（11 条：自身 UI、未知包、空文本、提现/钱包/过渡页/密码框、全额/部分退款、申请退款按钮不误拦）。
- **红包与来源去重**：`red_packet.*`（9 条：零钱通优先、群发总额、冲突标记、过期、多金额、缺合并句、0 元、准备页、旧 activity 仍产 `auto:wechat:redpacket_in`）。
- **微信账户扫描/详情长尾**：`wechat_lt.*`（11 条：逗号合并、内联空格/冒号、`更改` 回退、反向锚点、转账账户、AA 群收款、负支出+商品分类、正收入+合并付款方、提现、时段餐饮分类）。
- **通知正向/商户优先级/负例**：`notice_pos.*`（11 条，含多关键词商户优先级、跳过商户优惠、碰一碰交易提醒、跳过优惠取实付、5 App 含商户关键词）与 `notice_neg.*`（5 条：退款/营销/还款/群聊/先用后付）。
- **云闪付/数币/拼多多/京东/美团/抖音/淘宝长尾**：`unionpay_lt.*`（9 条）、`dcep_lt.*`（4 条）、`pdd_lt.*`（4 条）、`jd_lt.*`（2 条）、`meituan_lt.*`（2 条）、`douyin_lt.*`（1 条）、`taobao_lt.*`（1 条）。
- **订单号与覆盖/禁用**：`order_id.alipay_bill_detail_order`、`alipay_lt.extra_ali_activity_{enabled,absent}`、`override.*`（a11y/notice/ocr 的 `SceneDisabled`/`ModeDisabled` 共 5 条）。

## 5. 暴露的 37 项真实差异（阻塞，不得掩盖或篡改期望）

分类汇总：
- **A 类（高危误记 / 漏记 / 错误码偏移，5 条）**：`fixture21.douyin_yuefu_repay`、`notice_pos.alipay_merchant_skips_discount`、`ocr_neg.failed_page`、`ocr_pos.wechat_bill_detail_missing_title_standalone`、`wechat_lt.receive_group_collect`
- **B 类（v2 引擎缺陷，1 条）**：`ocr_pos.shuffled_rows_geometry_sort`（`v2/time.rs` 未先按 OCR 几何阅读序排列）
- **C 类（OCR 正向清洗/合并/单号/过滤，7 条）**：尾随箭头剥离、`merchant · remark` 合并、跨行单号拼接、金额误入商户
- **D 类（a11y 长尾分支缺口，14 条）**：`dcep` 2、`douyin` 1、`jd` 1、`meituan` 2、`unionpay` 4、`wechat` 4
- **E 类（无草稿/过旧的 `page`/`sceneId`/hints 契约差异，10 条）**：7 条 `Unknown/""` vs 原页型+`sceneId`；3 条阶段 2 过旧详情保留标题作 `merchant` hint

| 编号 | caseId | ruleId | 分类 | 全字段 diff（expect=b2586fc9 内置 vs actual=official-v2） | 根因与修法建议 |
|---|---|---|---|---|---|
| A1 | `fixture21.douyin_yuefu_repay` | `douyin.a11y.bill_detail` | 规则缺陷（高危误记） | `merchant: None vs Some('抖音月付'); draft: null vs expense 10800 (auto:aweme:账单详情)` | `douyin.a11y.bill_detail` 的 `when` 未排除「还款详情」+「抖音月付」内部划转，导致还款页误记支出 108.00 元。建议补还款排除守卫（或 branch emit empty）。 |
| A2 | `notice_pos.alipay_merchant_skips_discount` | `alipay.notice.pay_success` | 规则缺陷（商户误抽） | `merchant: None vs Some('优惠 5.00元，实付 23.45元'); draft.note: '支付宝' vs '优惠 5.00元，实付 23.45元'` | 通知规则用 `contains('商户')` 误命中「商户优惠 5.00元」，未按内置逻辑跳过优惠文案。建议收紧商户锚点或剔除「商户优惠」。 |
| A3 | `ocr_neg.failed_page` | `wechat.ocr.pay_detail` | 规则/语义缺陷（错误码偏移） | `ocrError: 'FailedPage' vs 'NoRule'` | 6 条 OCR 规则把否定词放在 `when.none` 中，导致含「支付失败」的页面返回 `when=false -> NoRule` 而非 `FailedPage`。建议把失败词改为命中后 `validate` 报错 `FailedPage` 或在引擎层前移。 |
| A4 | `ocr_pos.wechat_bill_detail_missing_title_standalone` | `wechat.ocr.bill_detail` | 规则缺陷（漏记） | `ocrResult: Ok vs Err('NoRule')` | `wechat.ocr.bill_detail` 的 `when` 强要求包含「账单详情」，未覆盖缺标题 + ≥3 详情锚点的兜底分支（`ocr_tests.rs:wechat_missing_title_detail_variants_positive`）。 |
| A5 | `wechat_lt.receive_group_collect` | `wechat.a11y.receive` | 规则缺陷（漏记） | `page: 'ReceiveSuccess' vs 'Unknown'; sceneId: 'wechat.receive' vs ''; merchant/draft 丢失` | `wechat.a11y.receive` 的 `when` 未覆盖「发起的群收款 + 已收」AA 群收款分支。 |
| B1 | `ocr_pos.shuffled_rows_geometry_sort` | `wechat.ocr.pay_detail` | 引擎缺陷（OCR 几何排序） | `ocrResult: Ok vs Err('NoTime')` | 输入仅将 `wechat_pay_detail_same_line` 行数组反转（模拟 ncnn 非阅读序输出）；`v2/time.rs::find_builtin_page_time_with_lines` 直接按原始 `ocr.lines` 顺序遍历 `skip(i+1)`，未先按几何阅读序排序（且 `extract_labeled_texts` 未解包 `OrderedLines`）。需引擎修复（`v2/time.rs` 或 `v2/eval.rs`）。 |
| C1 | `ocr_pos.alipay_bill_detail_standalone` | `alipay.ocr.bill_detail` | 规则缺陷（清洗） | `accountName: Some('账户余额') vs Some('账户余额 >')` | OCR 账户提取未剥离尾随箭头 `>`/`→`。 |
| C2 | `ocr_pos.wechat_merchant_transfer_plus` | `wechat.ocr.merchant_transfer` | 规则缺陷（清洗/合并/单号） | `merchant: '合成公司' vs '合成公司 >'; orderId: '202611221322280000123456' vs '2026112213222800'; note: '合成公司 · 合成转账备注' vs '合成公司 >'` | 缺尾随箭头剥离、`merchant · remark` 合并及跨行单号拼接。 |
| C3 | `ocr_pos.wechat_merchant_transfer_unsigned` | `wechat.ocr.merchant_transfer` | 规则缺陷（清洗/合并/单号） | `merchant: '合成公司' vs '合成公司 >'; orderId: '202611221322280000123456' vs '2026112213222800'; note: '合成公司 · 合成转账备注' vs '合成公司 >'` | 同 C2（无符号金额变体）。 |
| C4 | `ocr_pos.wechat_pay_detail_amount_as_merchant_ignored` | `wechat.ocr.pay_detail` | 规则缺陷（商户过滤） | `merchant: None vs Some('-0.01'); draft.note: '' vs '-0.01'` | 商户标签下一行为金额 `-0.01` 时未被过滤，误入 merchant/note。 |
| C5 | `ocr_pos.wechat_pay_detail_inline_arrows` | `wechat.ocr.pay_detail` | 规则缺陷（清洗/合并） | `merchant: '合成商户' vs '合成商户 >'; note: '合成商户 · 合成备注' vs '合成商户 >'` | 缺尾随箭头剥离与 `merchant · remark` 合并。 |
| C6 | `ocr_pos.wechat_pay_detail_merchant_priority` | `wechat.ocr.pay_detail` | 规则缺陷（清洗/合并） | `merchant: '合成商户' vs '合成商户 >'; note: '合成商户 · 合成备注' vs '合成商户 >'` | 缺尾随箭头剥离与 `merchant · remark` 合并。 |
| C7 | `ocr_pos.wechat_pay_detail_secondary_product_remark` | `wechat.ocr.pay_detail` | 规则缺陷（清洗/合并） | `merchant: '合成商品' vs '合成商品 >'; note: '合成商品 · 合成备注' vs '合成商品 >'` | 缺尾随箭头剥离与 `merchant · remark` 合并。 |
| D1 | `dcep_lt.pay_charge_wallet` | `dcep.a11y.pay_success` | 规则缺陷（pageKind/source） | `page: 'PaySuccess' vs 'TransferSuccess'; draft.source: 'auto:dcep:支付成功' vs 'auto:dcep:转账'` | 内置 `dcep.rs` 在 `is_dcep_pay` 中对「充钱包」统一返回 `page=PaySuccess`（来源 `auto:dcep:支付成功`），v2 规则输出 `pageKind=TransferSuccess`（需核对是规则对齐内置还是记录刻意修正）。 |
| D2 | `dcep_lt.pay_save_bank` | `dcep.a11y.pay_success` | 规则缺陷（pageKind/source） | `page: 'PaySuccess' vs 'TransferSuccess'; draft.source: 'auto:dcep:支付成功' vs 'auto:dcep:转账'` | 同 D1（「存银行」分支）。 |
| D3 | `douyin_lt.detail_withdraw` | `douyin.a11y.bill_detail` | 规则缺陷（账户） | `accountName: Some('抖音') vs None` | 抖音零钱提现到银行卡分支未回填默认账户 `抖音`。 |
| D4 | `jd_lt.detail_expense` | `jd.a11y.bill_detail` | 规则缺陷（商户） | `merchant/note: Some('测试商店') vs Some('账单详情')` | 京东账单详情取首个文本未跳过标题「账单详情」。 |
| D5 | `meituan_lt.detail_income` | `meituan.a11y.bill_detail` | 规则缺陷（商户/备注） | `merchant/note: Some('入账金额') vs Some('美团订单')` | 美团账单详情仅 1 步，未完整移植 `others.rs::parse_meituan` 的详情 remark 提取逻辑。 |
| D6 | `meituan_lt.pay_inline_amount` | `meituan.a11y.bill_detail` | 规则缺陷（账户） | `accountName: Some('零钱包') vs Some('交易成功¥45.00')` | 美团内联金额页账户提取误抓「交易成功¥45.00」。 |
| D7 | `unionpay_lt.detail_mixed_node_fields` | `unionpay.a11y.bill_detail` | 规则缺陷（混排切分） | `accountName: None vs '招行储蓄卡 商户名称 咖啡工坊 分类 餐饮 附言 下午茶'; categoryName: None vs '饮料'; merchant/note: None/'' vs '咖啡工坊 分类 餐饮 附言 下午茶'` | V2-4A §5.1 点名的 `unionpay.a11y.bill_detail` 混排节点切分与字段顺序未完整复刻（已 64/64 选择器）。 |
| D8 | `unionpay_lt.detail_same_party_transfer` | `unionpay.a11y.bill_detail` | 规则缺陷（多字段/方向） | `account/targetAccount 丢失; category: None vs '账户互转'; merchant/note: '张三' vs '云闪付转账'; draft.kind: 'expense' vs 'transfer'` | V2-4A §5.1 点名的「付款卡/收款卡」及同方转账判定与内置不同。 |
| D9 | `unionpay_lt.detail_transit_route` | `unionpay.a11y.bill_detail` | 规则缺陷（字段缺失） | `accountName: '招行(1234)' vs None; categoryName: '地铁' vs None; merchant: '地铁' vs None; note: '地铁2号线' vs ''` | V2-4A §5.1 点名的「乘车线路」「付款卡」分支未移植。 |
| D10 | `unionpay_lt.pay_with_remark` | `unionpay.a11y.pay_success` | 规则缺陷（备注/分类） | `categoryName: '购物其它' vs None; merchant/note: '测试便利店' vs None/''` | 云闪付支付成功页未提取商户前驱备注及相应分类。 |
| D11 | `wechat_lt.account_comma_merged` | `wechat.a11y.pay_success` | 规则缺陷（账户扫描） | `accountName: Some('零钱') vs Some('，零钱已选择')` | V2-4A §5.3 点名的逗号合并「付款方式，零钱已选择」未剥离前缀逗号与尾部「已选择」。 |
| D12 | `wechat_lt.account_reverse_anchor` | `wechat.a11y.pay_success` | 规则缺陷（账户扫描） | `accountName: '零钱+' vs '付款'; merchant/note: None/'' vs '零钱+'` | V2-4A §5.3 点名的反向锚点「零钱+ / 优先使用此支付方式付款」未取关键词上方节点。 |
| D13 | `wechat_lt.detail_negative_expense` | `wechat.a11y.bill_detail` | 规则缺陷（分类来源） | `categoryName: Some('打车') vs None` | 微信账单详情未用「商品」字段（滴滴出行）计算分类，导致缺失 `打车`。 |
| D14 | `wechat_lt.detail_positive_income` | `wechat.a11y.bill_detail` | 规则缺陷（合并节点） | `merchant/note: Some('张三') vs Some('测试商品')` | 微信账单详情未解析合并节点「付款方 张三」提取对方名。 |
| E1 | `a11y_neg.wechat_detail_full_refund` | `wechat.a11y.bill_detail` | 契约/闸门差异（无草稿元数据） | `page: 'BillDetail' vs 'Unknown'; sceneId: 'wechat.bill_detail' vs ''; accountName: Some('零钱') vs None` | 内置先识别页型并保留 `accountName='零钱'` 后因退款清草稿；v2 规则 `when` 排除退款导致返回 `Unknown/''/None`。 |
| E2 | `a11y_neg.wechat_detail_partial_refund_guard` | `wechat.a11y.bill_detail` | 契约/闸门差异（无草稿元数据） | `page: 'BillDetail' vs 'Unknown'; sceneId: 'wechat.bill_detail' vs ''; accountName: Some('零钱') vs None` | 同 E1（部分退款文本「已退款 ¥5.00」触发退款否定闸门）。 |
| E3 | `amount_edge.alipay_over_limit` | `alipay.a11y.pay_success` | 契约/闸门差异（无草稿元数据） | `page: 'PaySuccess' vs 'Unknown'; sceneId: 'alipay.pay_success' vs ''; accountName: Some('支付宝') vs None` | 超限金额无草稿时内置仍返回 `PaySuccess` + `accountName='支付宝'`，v2 返回 `Unknown/''/None`。 |
| E4 | `amount_edge.alipay_zero` | `alipay.a11y.pay_success` | 契约/闸门差异（无草稿元数据） | `page: 'PaySuccess' vs 'Unknown'; sceneId: 'alipay.pay_success' vs ''` | 0 元无草稿时内置仍返回 `PaySuccess` + `sceneId`，v2 返回 `Unknown/''`。 |
| E5 | `fixture21.meituan_repay` | `meituan.a11y.bill_detail` | 契约/闸门差异（无草稿元数据） | `page: 'BillDetail' vs 'Unknown'; sceneId: 'meituan.bill_detail' vs ''` | 两者均不产草稿（正确）；内置保留 `BillDetail/meituan.bill_detail`，v2 `when=false` 返回 `Unknown/''`。 |
| E6 | `unionpay_lt.detail_no_time` | `unionpay.a11y.bill_detail` | 契约/闸门差异（无草稿元数据） | `page: 'BillDetail' vs 'Unknown'; sceneId: 'unionpay.bill_detail' vs ''` | 两者均不产草稿（正确）；内置保留 `BillDetail/unionpay.bill_detail`，v2 返回 `Unknown/''`。 |
| E7 | `time_edge.wechat_receive_detail_stale` | `wechat.a11y.receive` | 契约/闸门差异（过旧元数据） | `page: 'ReceiveSuccess' vs 'Unknown'; sceneId: 'wechat.receive' vs ''` | 两者均因过旧不产草稿（正确）；内置保留 `ReceiveSuccess/wechat.receive`，v2 返回 `Unknown/''`。 |
| E8 | `time_edge.alipay_stale_detail` | `alipay.a11y.bill_detail` | 契约/闸门差异（过旧 hints） | `merchant: None vs Some('账单详情')` | 两者均返回 `BillDetail/draft=null`（正确）；v2 阶段 2 清草稿时保留了规则提取的 `merchant='账单详情'`，内置清除了除 `accountName` 外的 4 个 hint。 |
| E9 | `time_edge.jd_stale_detail` | `jd.a11y.bill_detail` | 契约/闸门差异（过旧 hints） | `merchant: None vs Some('账单详情')` | 同 E8（`jd.a11y.bill_detail` 同样把标题「账单详情」当成了 merchant hint）。 |
| E10 | `time_edge.wechat_stale_detail` | `wechat.a11y.bill_detail` | 契约/闸门差异（过旧 hints） | `merchant: None vs Some('微信支付账单')` | 同 E8（`wechat.a11y.bill_detail` 把标题「微信支付账单」当成了 merchant hint）。 |

## 6. 已知局限与未覆盖项

- **未纳入本批的更细长尾**：`unionpay.a11y.bill_detail` 25 字段全排列、`dcep` 全部 15 分支、`alipay`/`mybank` `fix_merchant`（滴滴骑行-单车）、`versionGroups` 跨包手动切换、多包并发 `stop` 竞态（后者在 `v2_runtime_gates.rs` 与 `source_priority_cases.rs` 覆盖）。
- **门禁未接入原因**：因存在 37/191 真实差异，按任务要求未改 `scripts/gate.sh`、`scripts/check-rules-feed.sh`、`docs/history/CHANGELOG.md`，也未提交或推送。
- **基线既有环境发现**：本 Windows 工作树检出的 `docs/reports/v2-expressiveness-audit.md` 为 CRLF（99/99 行），导致 `python scripts/audit-v2-expressiveness.py --check` 按原始字节对比报不匹配（与 V2-5 无关，未动该文件）。

## 7. V2-5F2 修复后验收（191/191）

### 7.1 最终冻结输入与产物

| 项 | 最终值 |
|---|---|
| 黄金输入语料 `official-feed-golden-inputs-v2.json` | 214,120 bytes，SHA-256 `63f12fed12310b07161cb0d6ac8cb8557ef0af1a340330f878ebf748f07865fc`（与修复前逐字节一致） |
| 冻结黄金 `official-feed-golden-v2.json` | 300,142 bytes，SHA-256 `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`（与修复前逐字节一致） |
| 黄金生成器 `scripts/gen-official-feed-golden.sh` | 17,872 bytes，SHA-256 `480340fed79eeac8c5e3b89a0df9d7a682db307500b56268a4e9e16735b3ab55`（未改） |
| 生成基线提交 | `b2586fc979f2064d8a98f64e4406276d53d9bc6a`（脚本锁定并校验存在） |
| 规则包 `rules-source/official-v2.json` | version 3，10 应用 / 29 场景 / 38 规则，304,862 bytes（< 300 KiB），SHA-256 `d226a6c6fb3c3b2ef9ed020564f044b8a87f8c397e3a92f16a1340af228036b1` |
| 生成器复跑（作者） | `bash scripts/gen-official-feed-golden.sh --out <TMPDIR>/g1.json` 与 `g2.json` 两次均输出 SHA-256 `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`，`cmp` 幂等且与冻结黄金逐字节一致（`IDEMPOTENT_OK`、`MATCHES_FROZEN`）；临时目录已清理 |
| 第二人复核 | codex + opencode2 两路只读独立复跑，生成 SHA-256 同为 `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`；两路复核结论均为 APPROVE（无阻塞，2026-12-26） |

### 7.2 回放与静态断言结果

- `cargo test -p rstar-autoparse --test official_feed_golden`：2 个测试均 PASS。
  - `official_feed_golden_v2_matches_all_cases`：**191/191** 用例逐字段匹配内置黄金期望（`a11y` 114、`notice` 31、`ocr` 46）。
  - `official_v2_ocr_lines_selects_use_ocr_rows_sort`：递归遍历全部 `mode=="ocr"` 规则的 `steps` 与 `branch.then/else`，所有 `select(source:"ocr.lines")` 均含 `sort:"ocrRows"`；实际命中 **65** 处（≥ 64，较修复前 64 处未减少，其中 `wechat.ocr.merchant_transfer` 新增 1 处订单号取值节点选择）。
- 逐条编译实测（`compile_v2_pack`）：38 规则全部满足 `selectors ≤ 64` / `steps ≤ 192` / `branch ≤ 16`；观测最大值分别为 `selectors=64`（`wechat.a11y.receive`）、`steps=108`（`unionpay.a11y.bill_detail`）、`branch=15`（`dcep.a11y.bill_detail`）。
- `python scripts/audit-v2-expressiveness.py --check`：38 cases（10 apps / 29 scenes / 37 scene+mode），**38 v2Covered**、0 partial、0 excluded、3-way diffs=0；pack=38 rules / 304,862 bytes / SHA-256 `d226a6c6...`。
- `python scripts/check-rule-v2-parity.py --all`：validation PASS（228 cases，Rust == Python == expect）；simulate PASS（202 cases，Rust == Python == expect）。

### 7.3 门禁接入与边界

- `scripts/gate.sh` 新增 v2 门禁步骤：`check-rule-v2-parity.py --all`、`audit-v2-expressiveness.py --check`、`cargo test -p rstar-autoparse --test official_feed_golden`；既有步骤与失败汇总风格不变。
- `scripts/check-rules-feed.sh` 在既有 v1/v2 断言与 `audit-v2-expressiveness.py --check` 之后新增 `cargo test -p rstar-autoparse --test official_feed_golden --quiet` 黄金钩子；FROZEN/摘要/远端检查未放宽。
- `rules-source/expressiveness-cases-v2.json` 与 9 个 v1 冻结文件、`rules-feed/v1/**` 零改动；`rules-source/official-v2.json` 版本从 2 升至 3，`rules-feed/v2/official.check.json` 仅 `{id, version: 3}`。
- **覆盖局限保留**：38 条表达力基准与 191 条黄金均为合成数据，覆盖面有限（未覆盖真机全量页面、非常规文案与全部字段排列），不等同于对所有真实账单的保证；客户端活跃 URL 仍指向 v1，未切默认订阅、未删内置、未发布 Release。
