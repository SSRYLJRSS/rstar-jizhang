# V2-S：rule-pack-v2 最难题分支 spike 报告（2026-12-25）

> 结论：**ADJUST**。B1（微信英文 OCR）在现有 §4 原语 + P8 冻结公式内以 9 步复刻 17/17 全字段；B2（云闪付详情）与 B3（拼多多后写覆盖 / 通知金额 / stop 顺序）在补齐已命名内核的精确语义、静态上限和扫描顺序语义后可复刻，但当前草案的 `steps ≤64`、`selectors ≤32` 与“声明序步骤”不足以覆盖完整分支。没有分支需要正则/脚本/未冻结隐式常量，不触发 STOP。

## 0. 范围、隔离与证据位置

- 基线：`09617905`（77-B），分支 `SSRYLJRSS/v2-s-spike`。
- 唯一仓库改动：本报告。原型、harness、合成输入 JSON 全部在仓库外临时目录
  `<scratch>/v2-s-spike/`，未提交。
- 合成数据：全部为自造字符串（商户 `Synthetic Cafe`、`合成商户`、`合成储蓄卡` 等），不含真实账单/截图/原库；未联网、未装真机/模拟器。
- 内置期望：临时 Rust harness 直接调用 `rstar_autoparse::parse` / `ocr::parse_ocr` / `parse_notification`（路径 `crates/rstar-autoparse`），输出 `OcrParsed`/`ParseOutcome` 全字段与 `OcrParseError` 枚举名。
- v2 原型：Python 最小步骤解释器，只实现本 3 分支用到的原语和冻结内核移植；全部规则手写在 `rules_v2.json`。原型不是生产代码，不实现 11 族全量、UI、Dart、bridge。
- 逐字段口径：`ParseOutcome` 全字段（`page`、`draft{kind,amount,occurred_at,note,source}`、`account_name`、`target_account_name`、`category_name`、`merchant`、`scene_id`、`order_id`、`blocked`）+ OCR 的 `OcrParsed`（`currency`、`notes{version_unknown,low_confidence}`、`rule_id`、`min_conf_permille`、`scene_id`）；拒绝时比较 `OcrParseError` 名称。`parse_other` 的内部字段 `preferential_cents`/`handling_fee_cents` 不在 `ParseOutcome` 内，见 §5.15。
- 未跑 `bash scripts/gate.sh`（纯文档卡，按任务要求）；提交前已通过 `scripts/check-docs.sh` 与 JSON 自检。

## 1. 结论速览

| 分支 | 合成用例/diff | 原语步骤（限 64） | 选择器（限 32） | `replace` 对数（限 32） | defs 表项 | 实测工作单位（限 10k/规则） | 所需新增/调整内核 | 预计整条规则工时 |
|---|---:|---:|---:|---:|---:|---:|---|---:|
| **B1** `wechat.ocr.pay_detail_en` | 17/17 一致 | **9**（顶层；pair 展开 11） | 11 | 0 | 88（含共享词表；3 个 selector def） | 最大 44 | 无新增；冻结 P8 公式（见 §2.5） | 0.8–1.2 人日 |
| **B2** `unionpay.a11y.bill_detail` | 16 例，15 一致；`B2_q` 因扫描顺序不一致（1 已知 gap） | **133**（顶层 57 + branch 展开） | **41** | 0（混排节点在 `unionpaySplitNode` 内 25 对） | 0（内联；共享后可压缩） | 最大 177（保守估 ~2.1k） | 冻结 `unionpaySplitNode`；并需“扫描顺序/索引比较”语义或 `unionpayDetail` 内核；提高 steps/selectors 上限 | 2.5–3.5 人日（有内核后 1.0–1.5） |
| **B3 拼多多** `pdd.a11y.bill_detail` | 13 例，12 一致；`B3_pdd_goods_before_recharge` 因扫描顺序不一致（1 已知 gap） | **78**（顶层 6 + branch 展开） | 13 | 0 | 0 | 最大 89（保守估 ~0.94k） | 冻结 `pddSplitPay`；并需扫描顺序语义或 `pddDetail` 内核；提高 steps 上限 | 1.5–2.5 人日 |
| **B3 微信通知** | 10/10 一致 | **17**（顶层 11 + branch 展开） | 4 | 0 | 31 | 最大 24 | `notificationAmount`（或扩展 `builtinMoney` 参数） | 0.5–0.8 人日 |
| **B3 `stop` 三态 + 顺序** | 11/11 场景符合 §2.2；Rust `ordered_packs`/v1 候选对照一致 | 规则级 1 个 `validate onFail:stop` | — | — | — | — | 无需新内核；需冻结与 `ordered_packs`/覆盖阻断的交互 | 0.2–0.3 人日 |

预算对照：10k/规则、100k/包/事件、500k/每事件所有包。三支最大实测单位均 <200；按 `steps × 最大载荷节点数` 的保守上界（B2 133×15≈2.0k、PDD 78×12≈0.94k、B1 11×9≈0.1k）也远低于 10k/规则。**预算不是瓶颈；静态 steps/selectors 上限和扫描顺序语义才是。**

## 2. B1 微信英文 OCR `wechat.ocr.pay_detail_en`（`currency: None`）

### 2.1 合成输入

全部 17 个用例在 `inputs/all.json` 的 `ocr` 数组（每个用例含 `lines[{text,left,top,right,bottom,conf_permille}]`、`package=com.tencent.mm`、`version=8.0.50`、`now_ms=1797395756000`、`utc_offset_ms=28800000`、`hour=12`）。三个必测版式内联（same-row，label 左下、value 在 `left=480`）：

```text
① 英文成功页 + ¥12.34
  Payment Successful (80,100) | Amount (80,160) ¥12.34 (480,160)
  Merchant (80,220) Synthetic Cafe (480,220)
  Payment Time (80,280) 2026-12-16 12:34:56 (480,280)
  Transaction No. (80,340) 4200000000000001 (480,340)
② 同上，Amount 值 $12.34
③ 同上，Amount 值 USD 12.34；变体加 Payment Failed / Payment Pending 行；
   另有 nextLineBelow（label/value 分两行）、inline "Amount: USD 12.34"、
   "Payment Successful - not final"、XYZ 12.34、US$12.34、US$ 12.34、
   缺失时间、缺失状态、版本 7.0.1、时间 value conf=550 等。
```

### 2.2 内置期望（全字段摘要）

| 用例 | 结果 | 关键字段 |
|---|---|---|
| `B1_a_yen_same_row` | **ERR `CurrencyAmbiguous`** | `¥` 不在 `scan_symbols`；`template=None` 不回退 CNY |
| `B1_b_dollar_same_row` | **ERR `CurrencyAmbiguous`** | 裸 `$` → `bare_dollar` |
| `B1_c1_usd_success` | ok | `page=PaySuccess`；`draft{kind=expense, amount=1234, occurred_at=1797395696000, note="Synthetic Cafe", source="auto:wechat:ocr_pay_detail_en"}`；`account_name=null`；`target_account_name=null`；`category_name=null`；`merchant="Synthetic Cafe"`；`scene_id="wechat.pay_success"`；`order_id="4200000000000001"`；`blocked=null`；`currency="USD"`；`low_confidence=false`；`min_conf_permille=980`；`version_unknown=false`；`rule_id="wechat.ocr.pay_detail_en"` |
| `B1_c2_usd_low_conf` | ok | 同上；`low_confidence=true`、`min_conf_permille=550`（参与行最低置信度，仅诊断不拒绝） |
| `B1_c3_usd_payment_failed` | **ERR `FailedPage`** | 成功状态命中 + 页面另含 `Payment Failed` → `none_text` 命中 |
| `B1_c4_usd_pending` | **ERR `FailedPage`** | 成功状态命中 + 另含 `Payment Pending`（`Pending`） |
| `B1_c5_usd_failed_status_only` | **ERR `NoRule`** | 仅 `Payment Failed`（`status_any` 不成立 → 先 continue，不查 `none_text`） |
| `B1_c5b_usd_pending_status_only` | **ERR `NoRule`** | 仅 `Payment Pending` |
| `B1_c6_usd_no_time` | **ERR `NoTime`** | 缺 `Payment Time` |
| `B1_c7_usd_no_status` | **ERR `NoRule`** | 无成功/否定状态 |
| `B1_c8_version_mismatch` | **ERR `VersionMismatch`** | `7.0.1` 不满足 `8.0.` |
| `B1_d_usd_next_line` | ok | 同 `c1`（nextLineBelow 取 `Amount`/`Payment Time`/`Transaction No.`） |
| `B1_e_inline` | ok | 同 `c1`，`order_id=null`（无订单行） |
| `B1_f_negation_same_line` | **ERR `NoRule`** | `Payment Successful - not final` 整行含 `not` → 守卫判负 |
| `B1_g_unknown_iso` | **ERR `CurrencyAmbiguous`** | `XYZ` 不在 ISO 白名单 → 忽略 → 无显式币种 |
| `B1_h_us_dollar` | ok | `US$12.34` → `currency="USD"`，`order_id=null` |
| `B1_i_us_dollar_space` | ok | `US$ 12.34` → USD；无 Merchant 时 `merchant=null`、`draft.note=""` |

### 2.3 v2 规则草案（步骤）

```text
when: version prefix "8.0."（空版本放行+version_unknown）
      AND ocr.lines token "Amount"（大小写不敏感，无否定守卫）
      AND any(ocr.lines tokenGuarded "Payment Successful" | "Payment Completed")
      AND none(ocr.lines token "Pending"|"Payment Failed"|"Refunded"|"Transactions"|"Filter")
steps (9):
 1 select   amountRaw  = pair labelValue "Amount" (ci, inline→sameRowRight→nextLineBelow, first)
 2 extract  amount     = ocrSignedAmount(amountRaw) → {cents, sign}
 3 select   merchant   = pair labelValue "Merchant" (Merchant/Remark 值为独立金额时丢弃)
 4 time     time       = englishOcrTime（labels: Payment Time, Transaction Time, Created Time）
 5 select   orderId    = ocrOrderId（EN_ORDER_LABELS，去空白/`-` 后纯数字≥8）
 6 direction kind      = ocrDirection（EN 强支出/收入锚点 + sign 冲突规则）
 7 ocr      currency   = classify currency, template=null
 8 validate kind == expense
 9 emit     expense / PaySuccess / amount {amount.cents} / merchant {merchant?} / note {merchant?}
            / time {time} / orderId {orderId?}
```

defs：`negationTokens=19`、`enTimeLabels=3`、`enOrderLabels=4`、`nonCurrencyLabels=47`、`currencyLabels=5`、`latinCurrencyWords=7`，外加 3 个 selector def（共 88 项；都建议放进官方共享 defs，单条规则不重复占额）。

### 2.4 指标与 diff

- 原语步骤 **9**（pair 还原为 `select label + select offset` 时 11）；选择器 11（含 `when` 内 6 个）；`transform.replace` 0 对；defs 表项 88；实测最大 44 单位，保守 ≤0.2k（预算 10k/规则）。
- **diff：17/17 全字段一致**（含 `OcrParsed` 诊断、4 个 `CurrencyAmbiguous`、1 个 `FailedPage`、2 个 `NoRule`、1 个 `NoTime`、1 个 `VersionMismatch`）。

### 2.5 所需冻结公式 / 未定义边界（B1）

1. **`¥/￥` 不计入币种符号扫描**：内置 `scan_symbols` 只处理 `$ € £ 円 ₩ ฿ ₹ ₽ ₺`；`¥/￥` 仅靠规则 `template`（中文 4 条 CNY）。因此英文 `template=None` + `¥12.34` → `CurrencyAmbiguous`（不是 CNY）。r1 P8 的“¥/￥→CNY”文案与内置冲突，**V2-0 必须按内置冻结，或显式做行为变更（那就不等价）**。
2. `none_text` 只在 `status_any` 命中后评估：仅 `Payment Failed`/`Payment Pending` + `Amount` → `NoRule` 而非 `FailedPage`。
3. 英文守卫是**整行 token**：同一行出现任意 `NEGATION_TOKENS`（not/no/failed/pending/...）即让正向锚点失效；`none_text` 用无守卫 token 子序列匹配。
4. 未知三字母 ISO 忽略；`US$/HK$/NT$/AU$/CA$/SG$` 前缀映射；`$` 无上下文为歧义；`RM`→MYR；拉丁词 `us dollar`/`euro`/…；中文词仅在 currency context 行扫描。
5. OCR `orderId` 是 `normalize_order_value`（去空白与 `-`，纯 ASCII 数字且 ≥8 位），**不是** v1 `sanitize_v1_order_id`；P4 草案应拆 `ocrOrderId` 或加 `normalize` 参数。
6. 诊断 `min_conf_permille` 的参与行 = `all_text` 行 + `status` 行 + 全部 rule pairs 的 label/value 行 + 独立金额行 + 时间行 + 方向行 + 订单行；`low_confidence = min_conf < 600` 仅 note；`clamp(0,1000)`。
7. `note = merge_merchant_remark_note(merchant, remark)`（不同非空时 `A · B`）；英文规则无 Remark/Account pair → `note=merchant`、`account_name=null`。
8. 英文时间：必须含日期与 `HH:MM`（秒可选），分隔符 `-` 或 `/` 前后一致，全角数字归一，仅允许尾随空白，年份 1900..=2100；缺失/非法 → `NoTime`（OCR 不做 30 分钟过旧）。
9. 源派生：`rule_source("wechat.ocr.pay_detail_en") = "auto:wechat:ocr_pay_detail_en"`（按 `.` 拆，首段为 app，其余 `_` 连接）。
10. `emit` 的 `merchant` 空时 `note` 可为 `""`（`DraftBill.validated` 接受）；`{var?}` 缺失→空串/None 语义需冻结。

## 3. B2 云闪付详情 `unionpay.a11y.bill_detail`

### 3.1 合成输入

全部 16 个用例在 `inputs/all.json` 的 `a11y`（`package=com.unionpay`、`activity` 非支付页、`now_ms=event+60s`、`utc_offset_ms=+8h`、`hour=12`）。三个必测版式内联：

```text
① 非首标题切片 + i+2 金额 + 还款 + 优惠
  ["云闪付", "账单详情", "还款", "-¥1,234.56", "优惠信息", "优惠金额", "¥12.00",
   "交易时间", "2026-12-16 12:34:56"]
② 15 字段混排节点（需含 交易+状态+时间）
  ["云闪付", "账单详情", "2026-12-16 12:34:56",
   "交易类型消费 订单状态支付成功 订单金额 ¥88.80 优惠抵扣 ¥0.00 付款卡号6222****1234
    交易时间 2026-12-16 12:34:56 商户名称合成商户 交易流水号SN1234567890"]
③ 付款方=收款方 → transfer
  ["云闪付", "账单详情", "合成商户", "-¥66.00", "收款方", "张三", "付款方", "张三",
   "付款卡", "合成储蓄卡", "交易时间", "2026-12-16 12:34:56"]
另有：交易类别=入账 swap（B2_d）、信用卡还款+优惠（B2_e）、信用卡卡号=信用卡还款（B2_f）、
切片优先级（B2_g）、过期 31min（B2_h）、交易关闭 gate（B2_i）、有页无金额（B2_j）、
无详情锚点（B2_k）、金额覆盖 l/m/n/q/r。
```

### 3.2 内置期望（关键用例全字段）

| 用例 | 全字段摘要 |
|---|---|
| `B2_a_title_repay_discount` | `page=BillDetail`；`draft{kind=transfer, amount=123456, occurred_at=1797395696000, note="还款", source="auto:unionpay:账单详情"}`；`account_name=null`；`target_account_name=null`；`category_name="信用还款"`；`merchant="还款"`；`scene_id="unionpay.bill_detail"`；`order_id=null`；`blocked=null` |
| `B2_b_mixed_node` | `BillDetail`；`draft{expense, 8880, occurred_at=1797395756000（混合节点内时间不参与 page_time，回退 now）, note="合成商户", source="auto:unionpay:账单详情"}`；`account_name="6222****1234"`；`category_name=null`；`merchant="合成商户"` |
| `B2_c_payer_equals_payee` | `BillDetail`；`transfer 6600`；`account_name="合成储蓄卡"`；`category_name="账户互转"`；`merchant="云闪付转账"`；`note="云闪付转账"`（付款方=收款方覆盖了前半段备注） |
| `B2_d_direction_swap` | `transfer 20000`；`account_name="合成储蓄卡B"`、`target_account_name="合成储蓄卡A"`（交易类别=入账交换）；`note/merchant="收到转账"`；`category="账户互转"` |
| `B2_e_credit_repay` | `transfer 100000`；`account="合成储蓄卡"`、`target="合成信用卡"`；`note="合成信用卡还款"`；`merchant="信用卡还款"`（shop≠remark）；`category="信用还款"` |
| `B2_f_credit_card_repay_value` | `transfer 30000`；`account/target=null`；`note=merchant="信用卡还款"`；`category="信用还款"` |
| `B2_g_slice_priority` | `expense 7700`；`note=merchant="合成商户"`；`category=null`（index 0 的“交易详情”被跳过，选后续“账单详情”切片） |
| `B2_h_stale` | `BillDetail`；`draft=null` 及其余字段 null/`scene_id="unionpay.bill_detail"`（31 分钟过旧，引擎闸门） |
| `B2_i_failed_gate` | `Unknown`、`scene_id=""`（`交易关闭` 在 classify 先拒） |
| `B2_j_no_amount` | `BillDetail`；`draft=null`；`scene_id="unionpay.bill_detail"`；hints 全 null（**page-only 产出**） |
| `B2_k_unmatched` | `Unknown`、`scene_id=""` |
| `B2_l_amount_override` | `income 20000`；`note=merchant="支出金额"`（标题 i+2 恰为 `100.00`，remark 取 i+1=`支出金额`；随后 `收入金额` 覆盖金额与方向） |
| `B2_m/n` | 均 `expense 10000`、`note=""`、`merchant=null`（标签金额优先于裸 `¥`） |
| `B2_q_mixed_before_yen` | `expense 8880`（混排节点在前先置 found=true，后续 `-¥77.00` 被跳过） |
| `B2_r_yen_before_mixed` | `expense 7700`（裸 `¥` 在前，混排节点被 !found 跳过） |

### 3.3 v2 规则草案（步骤列表，顶层 57 / 展开 133）

```text
when: contains "时间" AND any(is_unionpay_detail 的 5 组锚点)
      AND none(PAY_FAILED_WORDS) AND none(REFUND_WORDS)
      AND none(支付页条件：支付成功+付款方式 | 订单信息+付款方式+¥)   # 真包中由更早的 pay 规则承担
steps (顶层分组；总数 133 含 branch 展开):
 A. 切片（6）：选非首标题（优先级 云闪付交易详情 > 账单详情 > 交易详情，minIndex=1）
    → allTexts → sub=sliceFrom(startNode, fallback allTexts) → t0/t1/t2
 B. 标题分支（约 28）：t2 去 ¥-+, → titleAmount；当 t0∈{账单详情,云闪付交易详情} 且 t2 含 "." 且
    titleAmount 有效：amount=titleAmount；t1 前缀 还款/转账/收到转账→transfer+remark=t1；
    t1==转给本人→transfer+remark="云闪付转账"；否则 t2 以 '+' 开头→income 否则 expense，remark=t1
 C. 标签金额（8）：支出金额/订单金额/实付金额（元）去尾"元"→toCents（覆盖 amount，不改 kind）；
    收入金额/实收金额（元）→toCents + kind=income
 D. 转出成功（5）：prev 含 ¥ → extract_number→toCents 覆盖 amount；shop="云闪付转账"
 E. 兜底裸 ¥（仅 amount missing，约 14）：首个含 ¥ 且非混排节点 → 去 ¥-+, → toCents；
    以 '+'→income；以 +/- 开头且 prev 非标题→remark=prev
 F. 字段扫描（约 45，每字段 1-4 步）：商户名称→remark；乘车线路/信息→remark+shop 地铁/公交；
    卡号（去尾号 + i+2 含 **** 拼接）→account；对方卡号→account2+transfer；
    收款方→paidPeer（kind=expense 时拼 remark）；付款方==paidPeer 且非 transfer→transfer+
    remark/shop="云闪付转账"；付款卡*/付款方式/退款方式/来自于→account；
    信用卡号/收款方式/收款卡→account2（account 缺失置 ""）；分类→拼 remark；
    附言≠无→（remark=="微信零钱提现"→account="微信钱包"）+拼 remark；
    交易类型→shop+（remark 缺失填）+含"信用卡还款"→transfer；
    信用卡卡号→（remark 缺失填）+=="信用卡还款"→transfer；
    收款人/收款卡号→account2（account 缺失置 ""）；交易类别=="入账"→swap(account,account2)
 G. 混排节点（2）：select 首个 交易+状态+时间 节点 → kernel unionpaySplitNode
 H. 收尾（7）：shop 缺省=remark；note=remark.or(shop)；merchant=shop.or(remark)；
    validate required amount；categoryFor(note, kind, hour)；按 kind 发射
emit: type=byKind / pageKind=BillDetail / amount {amount} / accountFrom {account?} /
      accountTo {account2?} / merchant {merchant?} / note {note?} / categoryHint {category?}
```

### 3.4 指标与 diff

- 顶层 57 步 → **展开 133 步（限 64，超限）**；**选择器 41（限 32，超限）**；规则内 `transform.replace` 0 对（混排节点 25 对在 `unionpaySplitNode` 内核内，≤32）；defs 0（原型内联）。
- 工作单位：最大 177（保守估 ~2.1k），远低于 10k/规则；100k/包按 38 条规则×2k 上界约 76k，仍低于 100k，但余量不多（实际多数规则远小于 B2）。
- **diff**：16 例中 15 例全字段一致（含全部 §6.2 必测版式：非首切片/i+2、25 字段混排、入账 swap、付款方=收款方 transfer、信用卡还款、手续费分支）。**`B2_q_mixed_before_yen` 不一致**：内置 `amount=8880`，声明序 v2 规则 `amount=7700`（见 §5.10 扫描顺序）。

### 3.5 所需新增/调整冻结内核（B2）

**（1）`unionpaySplitNode`（ADR §3 已命名，需冻结精确语义）**

```text
输入: node:string, state{kind:expense|income|transfer, account?, account2?, remark?, shop?,
                        amount?:amountCents, found:bool}
输出: 更新后的 state

1. FIELDS（顺序敏感，25 个）=
   [交易类型, 商户名称, 乘车线路, 订单时间, 扣款时间, 交易时间, 付款卡号, 支付方式, 付款卡,
    收款卡, 信用卡卡号, 订单金额, 订单编号, 订单状态, 商户订单号, 优惠抵扣, 银行名称,
    交易流水号, 付款凭证号, 手机号码, 面值, 用户号, 转入卡号, 转出金额, 收款方附言]
2. s = node；按 FIELDS 顺序逐项 s = s.replace(f, " " + f)（纯字面全量替换）。
   注意顺序副作用：先替换「付款卡号」再替换「付款卡」会得到 "  付款卡号"（双空格）。
3. parts = s.split(' ')（保留空段）；skipNext=false。
4. 对每个 (idx, part) 按下列首匹配分支执行：
   skipNext→skipNext=false; continue
   contains 商户名称 → remark = strip("商户名称")
   contains 乘车线路 → remark = strip("乘车线路"); shop = "公交"
   contains 订单时间|扣款时间|交易时间 且 idx+1<len → skipNext=true
   contains 付款卡号 → account = strip("付款卡号")
   contains 支付方式 → account = strip("支付方式")
   contains 付款卡   → account = strip("付款卡")
   contains 收款卡 且 kind==income → account = strip("收款卡")
   contains 交易类型 → v=strip; remark 为 None 时 remark=v; v=="信用卡还款" 时 kind=transfer
   contains 信用卡卡号 → account2=strip; account 为 None 时 account=""
   否则若 !found 且 part 含 '¥' → s2=去 ¥-+, → toCents；成功则 amount=c, found=true,
        part 以 '+' 开头时 kind=income
```

关键边界：amount 必须在独立段（`订单金额 ¥88.80` 可以；`订单金额¥88.80` 会因整段含中文导致 `toCents` 失败，`found` 保持 false——本 spike 初版 `B2_b` 已实测）。**结论**：`transform.replace` 25 对 + `split` 只能完成切分；由于 `skipNext`、逐段分支优先级与跨段状态（`found/kind/account/account2/remark/shop`）缺一不可，`split` 之后仍需折叠逻辑，**`unionpaySplitNode` 必须保留为冻结内核**（25 对 ≤32，但光是 replace+split 不够）。

**（2）整页扫描顺序（新增语义或 `unionpayDetail` 内核）**

B2 的金额/备注/账户写入依赖“节点文档顺序 + 首次置 found + 无条件覆盖”的混合语义（`B2_l/m/n/q/r` 实测）。当前 P2 `select` 只能按谓词取首个/末个，没有 `afterIndex`、也不返回索引供 `when` 比较整数，因此 `B2_q` 无法用声明序步骤复刻。二选一：

- **建议 A**：P2 `select` 增加 `afterIndex`（从某变量索引之后扫描）与 `matchedIndex` 输出；`when` 支持两个 `value:<int>` 的比较（`lt/le/gt/ge`）；规则按索引顺序写入同名 `as`。这样 `unionpayDetail`、`pddDetail` 都能规则化，无需 App 专用整页内核。
- **建议 B**：冻结 `unionpayDetail(texts, pageTime)` 内核（`parse_unionpay_detail` 的 25 分支直译）；P2 仅保留字段级选择。违背 §4.5“不鼓励 App 专用原语”的方向，但比 A 省 V2-4 规则工时、增 V2-2 内核工时。

**（3）数组切片与 page-only 产出**：`sliceFromNode`（从非首标题节点切到末尾，按标题优先级选择）需进入 P2/P3；`B2_j`/`B3_pdd_gate_fail` 需要 `emit` 支持“匹配成功但无 draft 的 page/scene 产出”（见 §5.9）。

## 4. B3 拼多多后写覆盖 / 多账户 + 通知正文金额 + stop 顺序

### 4.1 合成输入

PDD（`package=com.xunmeng.pinduoduo`、`package` 13 例）与通知（`package=com.tencent.mm`、10 例）在 `inputs/all.json`；必测版式内联：

```text
PDD ① 充值成功 + 充值金额后写覆盖
  ["充值成功", "支付时间", "2026-12-16 12:34:56", "单号", "251216-1234567890",
   "支付方式", "多多支付", "10.00", "充值金额", "¥20.00", "充值方式", "微信支付"]
PDD ② 多账户两行（只放弃账户、不阻断）
  ["账单详情", "支付时间", ..., "单号", ..., "合成商户", "12.00",
   "支付方式", "零钱：¥5.00", "银行卡：¥7.00"]
   （另有单节点换行两行、先有账户再加多账户保留旧账户、单行"微信支付：¥12.00"等）
通知 ③ 混排金额 + 否定
  ["微信支付", "你已成功付款 12.00 元，付款方式：零钱"]        → ok
  ["微信支付", "支付成功 ¥23.45，订单号 4200001234567890，优惠 5.00 元"] → 2345
  ["微信支付", "支付成功 12.00 元 订单号 202612161234567890 优惠 3.00 元"] → Unknown（整段含优惠）
  ["微信支付", "支付失败 12.00 元"] / ["微信支付", "支付成功 12.00 元，交易关闭"] → Unknown
stop 场景：见 §4.4（S1–S11）。
```

### 4.2 内置期望（关键）

| 用例 | 全字段摘要 |
|---|---|
| `B3_pdd_recharge_override` | `BillDetail`；`transfer 2000`；`account="微信支付"`、`target="多多钱包"`；`note=merchant="拼多多余额充值"`；`category="账户互转"`；`occurred_at=1797395696000`；`source="auto:pinduoduo:账单详情"`（10.00→20.00、多多支付→微信支付、备注被充值分支覆盖） |
| `B3_pdd_withdraw` | `transfer 500`；`account="多多钱包"`、`target="合成银行卡"`；`note="拼多多余额提现"`；`category="账户互转"` |
| `B3_pdd_balance_withdraw` / `recharge` | 800 / 900；靠上一节点 `余额提现`/`余额充值` 得 transfer；recharge 保留后写 `支付方式=合成钱包` |
| `B3_pdd_multi_newline` | `expense 1200`；`account=null`（多账户放弃，但 **draft 仍产出**）；`note=merchant="合成商户-合成商品"` |
| `B3_pdd_multi_two_nodes_keeps_prior` | `expense 1200`；`account="合成钱包"`（多账户不清空先前账户） |
| `B3_pdd_single_colon_pay` | `account="微信支付：¥12.00"`（单行 `名称：¥金额` 不是 multi，整段保留为账户） |
| `B3_pdd_product_orig` | `expense 3000`；`note="合成商户-合成商品A-合成商品B"`（商品/关联商品追加以 `-`；原金额仅内部 preferential） |
| `B3_pdd_refund_to` | **`Unknown`**（`退款至` 命中 `REFUND_WORDS`，classify 先拒；parse_pdd 的退款分支经 `parse` 不可达） |
| `B3_pdd_zero_amount` | `BillDetail`；`draft=null`；`target="多多钱包"`、`category="账户互转"`、`merchant="拼多多余额充值"`（金额 0 → 无 draft 但保留 hints） |
| `B3_pdd_gate_fail` | `BillDetail`；`draft=null`；`scene_id="pdd.bill_detail"`；hints 全 null |
| `B3_pdd_goods_before_recharge` | `transfer 2000`；`note=merchant="拼多多余额充值"`（商品在前被后写覆盖） |
| `B3_pdd_recharge_then_goods` | `note=merchant="拼多多余额充值-合成商品"`（商品在后追加） |
| `B3_n_pay_basic` | `PaySuccess`；`expense 1200`；`account="微信零钱"`；`note="微信支付"`；`merchant=null`；`source="auto:mm:notification"`；`scene="wechat.pay_success"` |
| `B3_n_pay_currency_noise` | `expense 2345`（¥ 优先于后面“优惠 5.00”） |
| `B3_n_mixed_dates_no_punct` | **`Unknown`**（无标点时段 `segment_after` 含“优惠”，12.00 与 3.00 都被跳过） |
| `B3_n_failed` / `closed` / `marketing` / `wrong_title` / `zero` | **`Unknown`**（否定/营销/标题/0 元闸门） |
| `B3_n_receive` | `ReceiveSuccess`；`income 5000`；`note="微信收款助手"`；`category="营业收入"`；`scene="wechat.receive"` |
| `B3_n_label_amount` | `expense 3000`（标签优先“付款金额 ¥30.00”） |

### 4.3 v2 规则草案（步骤）

**PDD（顶层 6 / 展开 78 步）**

```text
when: exactAny 账单详情|充值成功|提现发起成功（退款/失败词由引擎/外层 when none 拦）
steps:
 A. 门控（1 个 branch）：any(contains 时间 AND contains 单号 | exactAny 提现金额/充值金额)
    → 不满足则跳过解析 → validate required amount 失败（page-only 产出，对应 gate_fail）
 B. 金额节点：select first where 节点尾恰 2 位小数（dot_tail_len==3 且 toCents(去+-,) 有效）
    → extract pddAmountNode → prev 分支（余额提现/余额充值/否则 remark=prev；'+'→income+account=多多钱包）
 C. 充值金额 / 提现金额：labelNext → 去 ¥ → toCents → 覆盖 amount/kind/account/account2/remark
 D. 支付方式 / 充值方式 / 退款至：select label index → kernel pddSplitPay → multi=false 才赋 account；
    退款至拼 remark 前缀（经 parse 不可达，保留语义）
 E. 提现至→account2；商品详情/关联商品/退款商品→remark 追加（-）；原金额→内部 preferential
 F. 收尾：account=="多多钱包余额"→"多多钱包"；shop=remark；validate required amount；
    categoryFor(remark, kind, hour)；emit
```

**微信通知（顶层 11 / 展开 17 步）**

```text
when: title containsAny 微信支付|微信收款助手|微信支付凭证
      AND joined containsAny (NOTIF_EXPENSE ∪ NOTIF_INCOME)
      （引擎闸门先跑：NOTIF_DENY_STATUS / 营销词无支出 / subscription_notification_content_allowed）
steps:
 1 kernel notificationAmount（见 §4.5）
 2 branch joined 含支出词→expense；否则含收入词→income；否则不产出
 3 select title / body(join) → map noticeAccounts（contains 首匹配：零钱通→微信零钱通、零钱→微信零钱…）
 4 merchant：select 含商户键的文本 → afterAnyKey + trim → 校验长度≤30/无跳过前缀/非 ¥ 开头/非金额
 5 note = merchant or title
 6 validate required amount；categoryFor(note, kind, hour)
emit: type=byKind（真包拆 pay/receive 两条规则共享 defs；scene 随方向为 wechat.pay_success / wechat.receive）
```

### 4.4 `stop` 三态与顺序（11/11 场景通过）

原型按 r2 §2.2 / draft ADR §4 实现：`ordered_packs`（首选 pack 提前，否则保持 `(importedAtMs, id)`）；按包内规则顺序；`when` 假→Continue；`validate onFail:"stop"`→Stop（不产出草稿）；`Matched` 立即返回；禁用/覆盖规则不参与 Stop；命中后被场景/方式禁用阻断保持“不切换来源”；不做全包预扫描；Stop 只影响同一事件后续候选；builtin 拒绝=Continue。

| 场景 | 结果 | 说明 |
|---|---|---|
| S1 auto-order 首包匹配 | `pack.b` 200 | 与 Rust `ordered_packs`/`first_pack_wins` 一致 |
| S2 preferred 首包匹配 | `pack.a` 100 | 与 Rust `preferred_wins` 一致 |
| S3 首包未命中→下一包 | `pack.b` 200 | Continue 语义 |
| S4 前包 Stop 阻断后包 Match | `stopped`，无 draft | 后包未评估；Stop 不产出草稿 |
| S5 前包 Match 短路后包 Stop | `pack.a` 100 | Matched 优先，后包 Stop 未评估 |
| S6 被禁用 Stop 规则 | `pack.b` 200 | 禁用规则不参与 Stop |
| S7 `when` 假 Stop 规则 | `pack.b` 200 | 未命中规则不参与 Stop |
| S8 命中后 scene disabled | `blocked="scene_disabled"`，无 draft | 不切换到后包（与 Rust `scene_disabled_blocks_no_switch` 一致） |
| S9 下一事件 | `pack.b` 200 | Stop 不跨事件泄漏 |
| S10 多 Stop | 第一个 Stop 终止 | 首个 Stop 生效 |
| S11 reject=Continue | `pack.b` 200 | 拒绝不阻断后续候选 |

Rust 内置对照（`stop_harness`，真实 `ordered_packs`/`parse_candidates_with_overrides`）：`order_auto=[pack.b,pack.a]`、`order_preferred_a=[pack.a,pack.b]`、`first_pack_wins=200`、`preferred_wins=100`、`no_match_then_next=200`、`scene_disabled_blocks_no_switch=blocked scene_disabled`、`mode_disabled_blocks_no_switch=blocked mode_disabled`。

### 4.5 指标与 diff

- PDD：顶层 6 / **展开 78 步（限 64，超限）**；选择器 13；replace 0；defs 0；实测最大 89 单位（保守 ~0.94k）。
- 通知：顶层 11 / 展开 17 步；选择器 4；replace 0；defs 31（accounts 15 + merchant keys 7 + skip prefixes 9）；实测最大 24 单位。
- **diff**：PDD 13 例中 12 例全字段一致，`B3_pdd_goods_before_recharge` 不一致（内置 `拼多多余额充值`，声明序 v2 `拼多多余额充值-合成商品`）；通知 10/10 一致；stop 11/11 场景通过。

### 4.6 所需新增/调整冻结内核（B3）

**（1）`pddSplitPay`（ADR §3 已命名，需冻结精确语义）**

```text
输入: texts[], labelIndex（指向 支付方式|充值方式|退款至 节点）
输出: record{multi:bool, account:string|missing}

1. 若 texts[i+1] 缺失 → {multi:false, account:missing}
2. s = texts[i+1]
   若 s 含 '：':
     rows = 若 s 含 '\n' 则 s.split('\n')
            否则若 texts[i+2] 存在且含 '：' 则 [s, texts[i+2]]
            否则 []
     ok = rows.len()==2 且每行 split('：') 后第 2 段存在、以 '¥' 开头、且
          is_amount_text(extract_number(该段)) 为真
     若 ok → 返回 {multi:true, account:missing}
3. 否则返回 {multi:false, account:s}（单行"名称：¥金额"原样保留为 account）
调用方语义（必须写入规范）：multi 时仅不赋值 account；不得清空既有 account；不得 validate/reject/stop。
```

**（2）`notificationAmount`（新增命名内核，或扩展 `builtinMoney` 参数）**

与 `alipay::find_amount`/`builtinMoney` 不是同一算法：

```text
1) 标签优先：labels=[实付, 付款金额, 支付金额, 订单金额, 实付金额]（顺序）
   a. 每个 text 中找 label，取其后 leading_amount（跳过 :： 空白 ¥￥，取 [0-9,.]+、去逗号、须
      is_amount_text）→ parse_amount.abs()>0
   b. 全角/空白 trim 后整节点 == label → 取下一节点 leading_amount
2) 货币符号：仅 ¥、￥（不含 $）逐个出现位置：
   segment_before（自上个 ，,。;；\n|、 起）不含跳过词 [优惠,立减,满减,抵扣,券,红包,积分,额度,原价]
   且 number_at 有效且 segment_after 不含跳过词 → abs(parse_amount)>0
3) 小数兜底：numeric_candidates 中包含 '.' 且 is_amount_text；前后 segment 无跳过词；
   前一字符非 ASCII 字母；后一字符不是 年/月/日/版/%；segment_before 不含 日期/时间/版本
4) 都无 → missing（amount=0 同样不产出）
```

**（3）扫描顺序语义 / `pddDetail` 内核**：同 §3.5(2)。PDD 的 `充值金额`/`提现金额` 是可覆盖 amount/kind/account/account2/remark 的“后写”，`商品详情` 追加 remark；声明序步骤在 `B3_pdd_goods_before_recharge` 失败。建议 A（`select.afterIndex` + index 输出 + 整数比较）可同时修 B2/B3；建议 B 冻结 `pddDetail(texts)`。

**（4）`categoryFor`**：ADR 已列；本原型直接读取 `crates/rstar-autoparse/src/mapping.rs` 的 TABLE（顺序敏感 + 餐时 + 公交/超市特例）与 transfer/income/borrow 逻辑，47 个用例内与内置一致。

## 5. 发现的未定义语义 / 边界（供 V2-0 吸收）

1. **OCR 币种符号集**：`¥/￥` 不参与扫描（§2.5(1)）；`$` 需前缀（US$/HK$/NT$/AU$/CA$/SG$）否则歧义；`RM`→MYR；未知三字母 ISO 忽略；多显式币种/歧义词→`CurrencyAmbiguous`；无 `currency_invalid`。
2. **OCR 失败/否定顺序**：`all_text` 与 `status_any` 先于 `none_text`；仅失败/待处理状态→`NoRule`（不是 `FailedPage`）；成功状态 + 任意否定行→`FailedPage`；正/负锚点都走整行 token 守卫（`not` 在锚点行也判负）。
3. **OCR 时间/订单/诊断**：英文时间要求日期+时分（秒可选）；订单号是“去空白/`-` 纯数字≥8”而非 v1 orderId 清洗；`min_conf_permille` 参与行集合需冻结（§2.5(6)）；`low_confidence` 仅 note；`version_unknown` 空版本放行。
4. **OCR `note`/账户**：`merge_merchant_remark_note` 用 ` · ` 连接；英文规则无 Account/Remark pair → `account_name=null`；`merchant` 为空时 `draft.note=""` 合法。
5. **`emit` 的 matched-but-no-draft（page-only）语义**：内置 `parse_other`/`build_outcome` 在金额缺失/为 0 时仍返回 `page`/`scene_id`（有时含 hints，如 `B3_pdd_zero_amount` 的 `target="多多钱包"`、`category="账户互转"`、`merchant="拼多多余额充值"`；`B2_j`/`B3_pdd_gate_fail` 仅 page+scene）。现 P10“金额空/非法/≤0→整规则不产出”若落到 Unknown 会与内置不一致；建议冻结 `emit.empty`（Matched with `draft:null`，保留 hints，短路后续候选）。
6. **数组切片**：P3 `slice` 目前只定义标量下标；需冻结节点数组切片（`sliceFromNode`：标题优先级、`minIndex=1`、无标题则全量）。
7. **同名 `as` 后写覆盖**：B3 的“充值金额/提现金额重写金额/方向/账户/备注”要求允许后续步骤覆盖同名变量；规范需明确覆盖规则与空值（`None`/`""`）语义。
8. **空值路径**：`account=Some("")` 在 `parse_other` 中 `filter(!empty)` 成 `null`（`target` 同理）；`note` 允许 `""`；`{x}` 必填 vs `{x?}` 缺失/空串的模板行为需冻结（建议空串视为缺失于 emit/validate，但 `map onMissing:"keep"` 可保留）。
9. **扫描顺序 vs 声明顺序**：内置是单趟文档序状态机（后写/追加、先 writer 胜、skip 节点）；v2 声明序步骤无法表达任意字段顺序（`B2_q`、`B3_pdd_goods_before_recharge` 实证）。需 `select.afterIndex`+索引比较，或整页内核。
10. **UnionPay 金额优先级**：标题 i+2、标签金额、转出成功是“无条件后写覆盖”（后者覆盖前者）；裸 `¥` 只是 `!found` 兜底；混排节点在 `!found` 时设金额，且 amount 段必须与字段词分离。`交易类别=入账` 是在扫描时点 swap，后续再写 account 会覆盖。
11. **UnionPay 标题/切片**：按 `云闪付交易详情 > 账单详情 > 交易详情` 的键序找首个 `ix > 0`（index 0 的同名节点被跳过，但会找下一个键）；`交易详情` 节点本身不走标题 i+2 分支（只有 `账单详情`/`云闪付交易详情` 走）；混合节点内时间不被 `page_time_ms` 识别（`B2_b` 回退 now）。
12. **UnionPay 不可达分支**：`退款方式` 属 `REFUND_WORDS`，`parse` 的 classify 先拒→`Unknown`；`退款至`（PDD）同理。若 V2 把退款做成规则内 `when none` 或保留引擎退款闸门，必须保持同序，否则这些分支变可达 → 行为漂移。
13. **通知算法独立于 builtinMoney**：分段跳过词 + 仅 ¥/￥ + 标签优先 + 小数兜底，`B3_n_mixed_dates_no_punct` 证明无标点时“优惠”会整段否决金额；需 `notificationAmount` 或参数化 `builtinMoney`。
14. **通知标题/引擎闸门/场景/来源**：标题白名单（微信支付/微信收款助手/微信支付凭证）与 `NOTIF_DENY_STATUS` 引擎闸门先于候选；支出优先于收入（`NOTIF_EXPENSE` 先判）；`source="auto:mm:notification"`（`short_pkg` 取包名最后一段 `mm`）；scene 随方向（expense→`wechat.pay_success`，income→`wechat.receive`）→ 真包用两条 notice 规则共享 defs。
15. **内部字段未入 `ParseOutcome`**：UnionPay `preferential_cents`/`handling_fee_cents`（`优惠>0 && transfer → handling_fee=-preferential`）与 PDD `preferential_cents`（`原金额-实付`）目前不输出到 `ParseOutcome`；本 spike 的逐字段 diff 不包含它们。若 V2 需要保留，需在 schema/emit 明确（否则等价口径只到 `ParseOutcome`）。
16. **`pddSplitPay` 细节**：单行 `名称：¥金额` 不是多账户（原样作 account）；3 行/含非 ¥ 值→不 multi；multi 仅放弃赋值、不清既有 account、不阻断草稿（`B3_pdd_multi_*`）。
17. **PDD 不可达/后写**：`退款至` 分支经 `parse` 不可达（见 12）；`多多钱包余额`→`多多钱包` 是收尾归一；`shop=remark`；`原金额` 仅在 found 且 kind==Expense 时计算（不取正）。
18. **`stop` 与 v1 兼容**：v1 规则 `None`=Continue；`stop` 只终止其后候选（含 builtin 兜底），不预扫描；禁用/`when` 假规则不参与 Stop；命中后覆盖阻断不切换来源且不算 Stop；Stop 不产出草稿；首个 Stop 终止；跨事件不泄漏；第三方 Stop 先于官方可按来源顺序发生（按 §2.2，需 V2-0 明示）。
19. **OCR `source`/a11y `source` 派生**：OCR `auto:wechat:ocr_pay_detail_en`；a11y `auto:{short_pkg}:{pageKind 中文名}`（`账单详情`）；notice `auto:mm:notification`；第三方 `auto:sub:<packId>:<ruleId>`——都需在 `emit.sourcePolicy` 冻结表里写死，不能在模板里拼接。
20. **诊断/拒绝码**：OCR 只暴露既有 `OcrParseError` 名称（`NoRule`/`NoTime`/`FailedPage`/`CurrencyAmbiguous`/`VersionMismatch` 等）；a11y `Blocked` 只有 `scene_disabled`/`mode_disabled`；内部原因码（`validation_failed` 等）不得泄漏到公共结果码。

## 6. 总结论：ADJUST

**判定依据（r2 §6.4）**：3 个分支中 B1 完全在现有限制内；B2 与 B3 需要确认/新增命名内核语义、调整静态上限或增加“索引/扫描顺序”能力——属于“≤2 个分支需要新增/调整命名内核或调上限”的 **ADJUST**；没有任何分支需要正则/脚本/未冻结隐式常量（`CurrencyAmbiguous`、`min_conf` 等均为可冻结的确定性公式），不满足 STOP。

### 6.1 替代方案

1. **方案 A（推荐，规则化）**：
   - 冻结 `unionpaySplitNode` / `pddSplitPay` / `notificationAmount`（或 `builtinMoney` notice 参数）与 `categoryFor` 的精确公式；
   - P2 `select` 增加 `afterIndex` + `matchedIndex` 输出，`when` 支持整数比较；P3 `slice` 支持节点数组切片与 `afterAnyKey`；`emit` 增加 page-only（`draft:null`）语义；P8 冻结 OCR 符号集/诊断/orderId 口径；
   - 上限调整：`steps 64→192`、`selectors 32→64`（仍不动 1 MiB/200 规则等公共上限）。
2. **方案 B（内核化，省规则工时）**：在方案 A 之上冻结整页内核 `unionpayDetail` 与 `pddDetail`（直译 `parse_unionpay_detail`/`parse_pdd`），规则只做 when/emit 与少量选择器；B2/B3 规则可降到 ~20 步内，但 V2-2 内核实现与双端 parity 增加，且偏离 §4.5 的“避免 App 专用原语”方向，需 owner 拍板。
3. **方案 C（不推荐）**：保持 64 步上限、只覆盖现有真机见过的子分支；会丢失 `B2_l/m/n/q/r`、`B3_pdd_goods_before_recharge` 等长尾等价性，与 77-C “全场景等价”前提冲突。

### 6.2 对 V2-0 / V2-2 / V2-4 工时的影响（按方案 A）

| 卡 | 原估 | 调整 | 依据 |
|---|---:|---:|---|
| V2-0 | 3–4 人日 | **3.5–4.5**（+0.5） | 冻结 4 个内核公式、OCR 符号/诊断/orderId、page-only emit、扫描顺序 select 语义、上限参数与向量 |
| V2-2 | 12–18 人日 | **15–23**（+3–5） | `unionpaySplitNode`/`pddSplitPay`/`notificationAmount` 双端实现 + 索引选择器 + page-only emit + OCR 诊断参与行公式 |
| V2-4 | 9–14 人日 | **12–19**（+3–5） | 三支规则撰写+测试实测约 5.5–8.3 人日；其余 35 条规则按平均 0.2–0.3 人日/条约 7–10.5 人日 |
| **合计** | 60–92 | **+6.5–10.5** | 可被 §5.4 “未含风险准备 +5–10（OCR/云闪付/京东长尾实测返工）”吸收；若选方案 B，V2-2 再 +2–3、V2-4 −2–3（净变化相近） |

## 7. 未完成 / 超期与自检

- **未超期**：本 spike 实际为单会话（scratch 15:07 创建，约 1 小时内完成 harness、56 个合成用例、11 个 stop 场景、原型与报告）；未达到 2–3 人日硬截止。未做的是范围外的长尾，不是超期。
- **未完成/未验证**：
  - 仅 3 个分支的合成输入；未覆盖其余 35 条规则、其余 OCR 中文规则（`wechat.ocr.pay_detail`/`merchant_transfer`/`bill_detail`/`alipay.ocr.bill_detail`）、红包、月付、美团/京东/抖音等。
  - B2 的 `优惠信息`/`handling_fee` 与 PDD `原金额`/`preferential` 只验证状态读取，未纳入 `ParseOutcome` 逐字段 diff（它们不在 `ParseOutcome` 中）。
  - B2/B3 的“逐分支忠实版”规则使用了原型为表达方便新增的 selector 形式（`pair:labelNext`、`scenario_priority`、`fallbackVar`、`afterAnyKey`、`valueEqualsRef`）；这些是 spike 提案，**尚未冻结**，V2-0 需决定吸收或改写为基本原语。
  - B3 的 `stop` 三态是原型模拟（无 v2 引擎），Rust 侧只对 v1 `ordered_packs`/覆盖阻断/first-match 做了对照；未跑真机。
  - 未跑 `bash scripts/gate.sh`（纯文档卡，按要求）；已用 Git Bash 跑 `scripts/check-docs.sh`（通过）并完成 `python -m json.tool` 自检（见下）。
- **自检命令（scratch 内）**：
  - `python -m json.tool inputs/all.json`、`python -m json.tool reports/builtin_expected.json`、`python -m json.tool rules_v2.json`、`python -m json.tool reports/proto_results.json`、`python -m json.tool reports/stop_results.json` 均通过。
  - 复现：`cd <scratch>/v2-s-spike` → `python gen_inputs.py` → `cd builtin_harness && cargo run --quiet -- ../inputs/all.json > ../reports/builtin_expected.json` → `cargo run --quiet --bin stop_harness > ../reports/stop_builtin.txt` → `cd .. && python make_rules.py && python proto_eval.py && python stop_eval.py`。内置 oracle 全量重跑 <1s；原型 56 用例 ~0.4s。
  - `C:/Program Files/Git/bin/bash.exe scripts/check-docs.sh` → `check-docs: 通过`；默认 `bash` 指向无可用发行版的 WSL，未用于本次结果。

## 8. 关联文档

- 方案：仓库外草案 `plan-rule-pack-v2-r2.md` §2.2/§2.3/§4.2/§5.4/§6（只读参考）
- ADR 草案：仓库外草案 `draft-ADR-0102-rule-pack-v2-r2.md` §3/§4/§6（只读参考）
- 既有来源优先契约：[ADR-0100](../adr/ADR-0100-rule-source-priority-overlay.md)
- 环境与构建注意：[pitfalls](../maintenance/pitfalls.md)
- 文档总目录：[docs/README.md](../README.md)
