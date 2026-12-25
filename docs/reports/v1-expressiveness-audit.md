# v1 规则包表达能力审计（Item 77-A）

- 审计日期：2026-12-25
- 基线：`crates/rstar-autoparse/src/{catalog.rs,lib.rs,wechat.rs,alipay.rs,others.rs,ocr.rs}` 的内置规则与合成 fixtures
- 输入：`rules-source/expressiveness-cases.json`（10 App / 29 场景 / 38 条内置规则条目的合成样本与内置期望）
- 官方源：`rules-source/official-v1.json`（`id: rstar.official`，首版）
- 机器可读确认载体：`rules-source/expressiveness-audit-result.json`
- 审计脚本：`scripts/audit-v1-expressiveness.py`（纯标准库；复用 `skills/rstar-rule-author/scripts/` 的 `rule_validate.py` / `rule_sim.py` 做严格校验与 v1 模拟）

> 只有 `rules-source/official-v1.json` 是规则源；`rules-feed/v1/**` 由 `scripts/build-rules-feed.py` 确定性生成。本次审计不执行 77-C 内置删除。

## 1. 结论摘要

| 分类 | 数量（场景/方式/规则条目） | 去向 |
|---|---:|---|
| v1 承接清单（组合可行） | 2 / 38（`alipay.a11y.pay_success`、`mybank.a11y.pay_success`，各由 6 条 a11y 规则组合） | 写入官方包首版 `v1Covered[]`；`rules-source/official-v1.json` 仅覆盖这些项 |
| 排除 / 最小引擎承接清单（无法表达） | 36 / 38，覆盖 10 App / 27 场景 / 36 条规则条目 | `excludedOrMinimalEngine[]` 单列原因、影响与 v1 差距 |
| 第三类去向（A1/A2/A3） | 1 项，`third-77-A-001` | **pending_owner_confirmation（等待 owner 确认）**；确认前 77-C 暂停，不自动降级为保留整版内置兜底 |

- **Q77-2 记录**：owner 于 2026-12-21 已选 **A（按审计结果删内置、发布版不保留整版内置兜底）**；本次审计出现大量**无法表达**项，按已拍板规则停下，把三类清单与 A1/A2/A3 代价交 owner 再确认。
- `v1Covered` 的“组合可行”仅承接标准版式的 a11y 支付成功页（`支付成功 + 完成 + 方式字段 + ¥/￥ 金额标签 + 方式标签下一行账户`）。残余风险已在结果文件与本报告第 4 节显式记录，供 77-C0 固化 golden 向量范围；不覆盖的细节不得宣称等价。
- 校验结果：v1 校验器对本审计模拟的覆盖用例全部通过；`scripts/audit-v1-expressiveness.py --check` 通过，结果文件由脚本确定性生成并逐字节校验。

## 2. 审计方法与判定口径

1. 对 10 个 App 的 **29 个内置场景 / 38 条规则条目**（按 `catalog.rs` 的 `SCENES` + `RuleMeta`，含同一场景多规则/多模式）各构造至少一条合成夹具（`expressiveness-cases.json`），携带内置实现的期望草稿/拒绝结果与载荷引用。
2. 逐条对照内置实现依赖的条件与提取（`alipay.rs`、`wechat.rs`、`others.rs`、`ocr.rs`、`lib.rs`），列出所用 v1 原语（`when` 仅 `activityIds/excludeActivityIds/all/any/none/pageKind`；`extract` 仅 `label/lineAfter.label/notice.title/notice.text/now` 的声明式取值；`parse_v1_amount` 限制；`emit` 模板回退）。
3. 三类判定：
   - **可直接表达**：现有 v1 原语直接覆盖（本审计无纯直接项）。
   - **组合可行**：需多条规则 / `when` 组合 / 顺序或拆场景表达，记录组合方式与风险，并入 `v1Covered`。
   - **无法表达**：现有 v1 无对应原语或语义不等价，并入 `excludedOrMinimalEngine` 与第三类清单。
4. 审计脚本实走校验/求值：对 `official-v1.json` 做严格 JSON + `compile_pack` + lint（零 warning）；对 `covered` 用例用 v1 模拟器执行并逐字段比对内置期望；对 `excluded` 用例断言官方包不会误命中；同时校验官方包覆盖恰好等于 `v1Covered`，并检查结果文件、用例与报告的一致性。

### 2.1 贯穿全审计的 v1 原语缺口

- **没有节点数量/首节点/固定偏移条件**：无法表达 `texts.len() < 3`、`texts.len() >= 3`、`texts.len() < 4`、`texts[0] == 钱包`、首节点金额形态、`i+2`/`i+3`/`i-1`/`i-2` 动态位置取值。
- **没有子串/正则/前后缀提取与清洗**：金额、备注、商户、账户只能整节点 label 取值；无法剥离 `元` 后缀、`¥/￥-+,` 替换、`点→.`、去 `-`/空格、`strip_prefix/suffix`、`split('，')`、`replace('已选择','')`、去 `的红包` 后缀、合并句 `N个红包共X元` 解析。
- **没有通知正文内金额/商户截取**：`notice.text` 只能整段做 decimal，无法从“支付成功 ￥23.45，付款方式：零钱”这类混排正文里截取数字或按营销/日期上下文跳过。
- **没有 activity 子串族/前缀**：`when.activityIds` 只精确匹配，无法表达 `activity.startsWith("…luckymoney.")`、`contains("ChattingUI"/"WebView"/"Remittance")`、`com.ss.android.ugc` 前缀包（包名前缀可在 App spec 表达，但 activity 不行）。
- **没有字段映射/归一/方向扫描**：无法表达 `余额→支付宝`、`零钱通→微信零钱通`、`find_account` 的优先级与“更改”回退、`detail_kind` 跳过收款方/付款方标签后的方向关键词扫描、分类关键词表与 `merchant_guess` 的邻行/噪声词规则。
- **没有时间/过旧抑制**：v1 只有 `epochMs` 解析固定 UTC+8 格式，无法表达 `page_time_ms` 解析本地时间并做 30 分钟 `DETAIL_STALE_MS` 详情过旧抑制。
- **没有 OCR 版式/位置/置信度/多行清洗原语**：`ocr.rs` 的 `OCR_RULES` 依赖版式关键词组合、坐标/顺序与多字段清洗，v1 只按稳定排序后的文本做 label/pair。

## 3. 10 App / 29 场景逐条对照（V1 原语差距）

### 3.1 微信（wechat）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `wechat.pay_success` a11y（`wechat.a11y.pay_success`） | `is_bill_page` 要求 `支付成功+完成/返回商家`，排除含“状态/单号/浮窗/查看账单详情/订单支付成功通知”，并用 `looks_like_chat_activity` 的 activity **子串**（ChattingUI/LauncherUI/WebView）决定是否必须订单号；金额 `find_amount`、账户 `find_account`、商户 `merchant_guess`。v1 无 activity 子串/负向节点排除与清洗。 | 无法表达 |
| `wechat.pay_success` notice（`wechat.notice.pay_success`） | `parse_notification_builtin`：标题必须含微信支付/微信收款助手/微信支付凭证，正文内 `notification_amount` 提取金额（营销/日期跳过），账户关键词映射（零钱通→微信零钱通等），商户 `notification_merchant`。v1 无法从混排 `notice.text` 截金额，无关键词映射。 | 无法表达 |
| `wechat.pay_success` ocr（`wechat.ocr.pay_detail`、`wechat.ocr.pay_detail_en`） | 版本前缀 `8.0.` 可由 `version.names.prefix` 表达，但 `ocr.rs:OCR_RULES` 的版式关键词/位置组合、置信度与清洗无法表达。 | 无法表达 |
| `wechat.receive` a11y（`wechat.a11y.receive`） | `is_receive_page` 需 `have_all(收款详情)`、`has_prefix(texts,"群收款")` 首节点前缀排除、到账/已收钱组合；金额 `find_amount`、账户 `find_account`、商户 `merchant_guess`。v1 无首节点前缀排除与分层金额。 | 无法表达 |
| `wechat.receive` notice（`wechat.notice.receive`） | 通知标题闸门 + 正文金额子串提取 + 关键词映射，v1 不等价。 | 无法表达 |
| `wechat.receive` ocr（`wechat.ocr.receive_detail_en`） | 英文收款 OCR 版式/位置与清洗，v1 无 OCR 版式原语。 | 无法表达 |
| `wechat.red_packet_receive` a11y（`wechat.a11y.red_packet_receive`） | `is_lucky_money_activity`（activity 前缀）+ `已存入零钱(通)` + 独立小数节点**恰好一个**计数 + `packet_sender` 去“的红包”后缀；冲突/过期/多金额拒绝。v1 无 activity 前缀/节点计数/后缀剥离。 | 无法表达 |
| `wechat.red_packet_send` a11y（`wechat.a11y.red_packet_send`） | `group_total` 解析“N个红包共X元”（计数数字校验、千分位、尾部容忍、多句一致），v1 无正则/前缀+连续数字提取。 | 无法表达 |
| `wechat.transfer` a11y（`wechat.a11y.transfer`） | `activity_kind` 精确名单+Remittance 子串族+终态集合，零钱提现/零钱通组合；金额 `find_amount`，备注“转账给…”。 | 无法表达 |
| `wechat.bill_detail` a11y（`wechat.a11y.bill_detail`） | `is_bill_detail` 含 `texts.len()<4`、`支付金额/退款金额`整节点排除、多组“单号+时间/状态”分支；方向 `detail_kind` 跳过收款方/付款方标签值；详情 30 分钟 `DETAIL_STALE_MS` 过旧抑制；退款忽略。 | 无法表达 |
| `wechat.bill_detail` ocr（`wechat.ocr.bill_detail`） | OCR 账单详情版式/位置/方向与清洗，v1 不等价。 | 无法表达 |
| `wechat.merchant_transfer` ocr（`wechat.ocr.merchant_transfer`） | 商家转账 OCR 版式关键词、位置、账户/商户清洗，v1 无位置/清洗原语。 | 无法表达 |

### 3.2 支付宝（alipay）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `alipay.pay_success` a11y（`alipay.a11y.pay_success`） | `alipay::find_amount`：标签优先级（实付/付款金额/支付金额/订单金额/实付金额）→ `¥/￥` 前缀+去千分位+去`元` → 小数点（可带`元`）→ 裸整数（年份/长度/订单提示邻近排除/支付上下文/标签）；`find_account` 优先级与内联“支付方式，xxx/已选择/更改”；`normalize_account`（余额→支付宝）；`merchant_guess` 与分类关键词。**本项按组合可行承接标准 a11y 版式**：6 条规则覆盖 `¥/￥ × 交易方式/付款方式/支付方式`，`when.all` 要求支付成功+完成+对应方式字段+货币符号文本，`extract` label 取货币符号余串金额与方式下一行账户，`emit expense/accountFrom`。残余风险：元后缀、标签优先级/年份排除、余额归一/内联方式变体与 `extra_ali_activities` 未覆盖，需在 77-C0 固化范围。 | 组合可行（v1Covered） |
| `alipay.pay_success` notice（`alipay.notice.pay_success`） | 通知标题“支付宝/交易提醒/支付成功”与正文方向词闸门；`notification_amount` 从“你已成功付款 12.00元”截金额；`notification_account` 固定支付宝。v1 不能从整段 `notice.text` 截数字。 | 无法表达 |
| `alipay.transfer` a11y（`alipay.a11y.transfer`） | `is_bill_page` 成功页 + `还款信用卡+还款金额` 或 `提现成功/转出中，提现申请已提交` 切场景；金额 `find_amount`、账户归一、`merchant_guess`、备注前缀“转账给”。 | 无法表达 |
| `alipay.bill_detail` a11y（`alipay.a11y.bill_detail`） | `is_detail_page` 多组页面族（b1–b4）；`detail_kind_from_amount` 金额符号优先，否则 `detail_kind` 跳过 party labels/values 后扫描转账/收入关键词；`labeled_party`/`labeled_value` 提商户；`page_time_ms` + 30 分钟过旧抑制；退款过滤。 | 无法表达 |
| `alipay.receive` notice（`alipay.receive`） | 通知正文金额子串提取 + 标题/方向闸门 + 固定账户映射。 | 无法表达 |
| `alipay.ocr_detail` ocr（`alipay.ocr.bill_detail`） | 支付宝 OCR 账单详情版式/位置/金额方向与时间提取，v1 无 OCR 位置/版式原语。 | 无法表达 |

### 3.3 京东（jd）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `jd.pay_success` a11y（`jd.a11y.pay_success`） | `is_jd_pay`：`texts.len()<3` 闸门、整节点“查看订单”且不含“订单编号”、activity 精确名单或付款/支付/下单成功子串；`parse_jd_pay` 固定下标/邻行切片与多分支顺序，金额/商户/时间提取。 | 无法表达 |
| `jd.pay_success` notice（`jd.notice.pay_success`） | 通知标题含“京东”+正文金额子串提取（`实付 88.00元`）+固定账户映射。 | 无法表达 |
| `jd.bill_detail` a11y（`jd.a11y.bill_detail`） | `is_jd_detail` 多组组合 + “不存在整节点”排除（订单详情/实付款/应付款）+ 创建时间/订单编号；`parse_jd_detail` 位置截取、白条/还款内部划转抑制。 | 无法表达 |
| `jd.receive` notice（`jd.receive`） | 通知正文金额子串提取与来源闸门。 | 无法表达 |

### 3.4 美团（meituan）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `meituan.bill_detail` a11y（`meituan.a11y.bill_detail`） | `is_meituan_page`：`texts.len()<3`、`texts[0]=="美团钱包"`/含“钱包小秘书”排除、`账单详情/交易详情`、`交易类型+单号+时间`、支付/交易成功但排除订单跟踪/消费详情/还款详情、还款成功；`parse_meituan` 取上一节点/上上节点金额与备注、月付还款/先用后付分支。 | 无法表达 |
| `meituan.bill_detail` notice（`meituan.notice.bill_detail`） | 标题含美团/大众点评 + 正文金额子串提取 + 否定状态词。 | 无法表达 |
| `meituan.receive` notice（`meituan.receive`） | 通知正文金额子串提取与标题闸门。 | 无法表达 |

### 3.5 淘宝/天猫（taobao）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `taobao.pay_success` a11y（`taobao.a11y.pay_success`） | `is_taobao_pay_strong`：`支付成功+查看订单/返回首页`，或首节点金额形态（含`.`或`¥`）+支付宝账号/云闪付+付款成功/正在付款...；`parse_taobao_body` 读取 `合计:`/`需付款` 下一节点预存金额并区分天猫/淘宝账户清洗。v1 无首节点判断与下一节点预存金额/清洗原语。 | 无法表达 |

### 3.6 抖音（douyin）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `douyin.pay_success` a11y（`douyin.a11y.pay_success`） | `is_douyin_pay`：`texts.len()>=3`+含`¥`+支付/购买成功整节点+完成/返回商户/返回；`parse_douyin_pay` 与 `douyin_clean_account` 的去前缀/`￥`截断/去“抖音支付”清洗。 | 无法表达 |
| `douyin.bill_detail` a11y（`douyin.a11y.bill_detail`） | `is_douyin_detail` 多族条件（消费/赔付/账单详情、还款/商品退款月付、`has_prefix("对账单有疑问")`、整节点“申请电子交易凭证”、充值详情不含“收益兑换”）；`parse_douyin_detail` 位置提取与噪声词表。 | 无法表达 |
| `douyin.receive` notice（`douyin.receive`） | 标题含抖音+正文金额子串提取。 | 无法表达 |

### 3.7 拼多多（pdd）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `pdd.bill_detail` a11y（`pdd.a11y.bill_detail`） | `is_pdd_page` 多标题；`parse_pdd` 遍历节点、按小数点后恰两位 `dot_tail_len` 找金额、replace `+ - ,`、上一节点 remark、余额充提/多账户分摊（split『：』/换行）、商品详情拼接。 | 无法表达 |

### 3.8 数字人民币（dcep）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `dcep.pay_success` a11y（`dcep.a11y.pay_success`） | `others::is_dcep_pay`：`texts.len()<3` 长度闸门、整节点“对此订单有疑问”否定、成功词集合（转钱/存银行/充钱包成功）；`parse_dcep` 取成功词后固定 `i+2` 金额与 `i+3` 备注/账户。v1 无数量闸门与固定偏移。 | 无法表达 |
| `dcep.bill_detail` a11y（`dcep.a11y.bill_detail`） | `parse_dcep` 详情：`startsWith(支出/收入)` + `endsWith(元)`、`replace('点','.')`+去空格、`extract_number` 子串、前节点商户、`dcep_clean_wallet` 去连字符/空格、退款去向/转钱附言等分支。 | 无法表达 |

### 3.9 云闪付（unionpay）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `unionpay.pay_success` a11y（`unionpay.a11y.pay_success`） | `is_unionpay_pay`：activity 精确两项或 `支付成功+付款方式` 或 `订单信息+付款方式+含¥`；`parse_unionpay_pay` 金额节点 `replace('¥','')` 后整串校验，账户需拼接最多两节点（`]`结尾）并位置跳跃，备注取前节点/订单信息下一节点。v1 无替换/拼接/位置跳跃。 | 无法表达 |
| `unionpay.bill_detail` a11y（`unionpay.a11y.bill_detail`） | `is_unionpay_detail` 多组标签/包含词；`parse_unionpay_detail` 从标题节点截取子数组、`replace` 链清洗金额、标题 `i+2` 取金额、字段拼接/交换/`unionpay_split_node` 混排拆分。 | 无法表达 |

### 3.10 网商银行（mybank）

| 场景 / 方式（规则） | 内置依赖条件与 v1 差距 | 判定 |
|---|---|---|
| `mybank.pay_success` a11y（`mybank.a11y.pay_success`） | 与 `alipay.pay_success` a11y 共用 `alipay` 规则；**组合可行**：6 条规则覆盖 `¥/￥ × 交易方式/付款方式/支付方式` 标准版式，`when.all` + label 金额/方式下一行账户 + `emit expense/accountFrom`。残余风险同支付宝项（元后缀/标签优先级/年份排除/余额归一/内联方式变体未覆盖）。 | 组合可行（v1Covered） |
| `mybank.transfer` a11y（`mybank.a11y.transfer`） | 复用 `alipay::is_bill_page` 成功页+提现/还款关键词切换、`find_amount`、`normalize_account`、`merchant_guess` 与“转账给”备注拼接。 | 无法表达 |
| `mybank.bill_detail` a11y（`mybank.a11y.bill_detail`） | 复用 `alipay::is_detail_page`（含“网商银行·账单详情”）与详情方向 `detail_kind`/`labeled_party`/`page_time_ms` 过旧抑制/退款过滤。 | 无法表达 |

## 4. v1 承接场景清单（v1Covered）

官方包 `rules-source/official-v1.json` 仅声明以下两项（不能多写 excluded 的 scene/mode 规则）：

1. **`alipay.pay_success` / a11y / `com.eg.android.AlipayGphone`**
   - 官方规则：`alipay.a11y.pay_success.{yen,yuan}.{trade_method,pay_method,pay_channel}`（6 条）。
   - 组合方式：`when.all` 固定 `支付成功` + `完成` + `¥/￥` + 对应方式字段，`when.none` 排除 `提现成功/转出中，提现申请已提交/还款信用卡/还款金额` 转账分支；`extract.amount` 以 `label=¥/￥, take=sameLine, type=decimal` 取余串，`extract.account` 以 `label=方式字段, take=nextLine, type=string, optional=true`；`emit.type=expense`、`emit.amount={amount}`、`emit.accountFrom={account?}`；`pageKind` 默认推导 `PaySuccess`。
   - 残余风险：不覆盖 `find_amount` 的 `元` 后缀、优先级标签层、年份/订单提示邻近排除、`normalize_account`（余额→支付宝）、内联“支付方式，xxx/已选择/更改”、`merchant_guess` 与分类关键词、自定义 `extra_ali_activities`。77-C0 等价向量只固化本清单声明范围内的合成行为，不宣称全量等价。
2. **`mybank.pay_success` / a11y / `com.mybank.android.phone`**
   - 官方规则：`mybank.a11y.pay_success.{yen,yuan}.{trade_method,pay_method,pay_channel}`（6 条）；组合方式与风险同上。

> 解释：v1 无 `texts.len()`、首节点、固定偏移、子串/正则提取、替换/清洗、activity 子串族、通知正文截取、OCR 版式/位置、映射归一与过旧时间抑制等原语；把 36 条排除项硬塞进声明式规则会制造“看似覆盖”的误记风险，故只把标准版式组合写入 `v1Covered` 并显式标注残余风险。

## 5. 排除 / 最小引擎承接清单（excludedOrMinimalEngine）

共 **36 条**（10 App / 27 场景 / 36 条规则条目），逐项见 `rules-source/expressiveness-audit-result.json` 的 `excludedOrMinimalEngine[]`，其中每条含 `id/appKey/sceneId/mode/builtinRuleId/reasons/v1Gaps/builtinRefs/decisionId=third-77-A-001`。受影响 App/场景/方式摘要：

- **wechat**：`wechat.pay_success`（a11y/notice/ocr×2）、`wechat.receive`（a11y/notice/ocr）、`wechat.red_packet_receive`（a11y）、`wechat.red_packet_send`（a11y）、`wechat.transfer`（a11y）、`wechat.bill_detail`（a11y/ocr）、`wechat.merchant_transfer`（ocr）。
- **alipay**：`alipay.pay_success`（notice）、`alipay.transfer`（a11y）、`alipay.bill_detail`（a11y）、`alipay.receive`（notice）、`alipay.ocr_detail`（ocr）。
- **jd**：`jd.pay_success`（a11y/notice）、`jd.bill_detail`（a11y）、`jd.receive`（notice）。
- **meituan**：`meituan.bill_detail`（a11y/notice）、`meituan.receive`（notice）。
- **taobao**：`taobao.pay_success`（a11y）。
- **douyin**：`douyin.pay_success`（a11y）、`douyin.bill_detail`（a11y）、`douyin.receive`（notice）。
- **pdd**：`pdd.bill_detail`（a11y）。
- **dcep**：`dcep.pay_success`（a11y）、`dcep.bill_detail`（a11y）。
- **unionpay**：`unionpay.pay_success`（a11y）、`unionpay.bill_detail`（a11y）。
- **mybank**：`mybank.transfer`（a11y）、`mybank.bill_detail`（a11y）。

## 6. 第三类去向：A1 / A2 / A3 代价与建议（pending_owner_confirmation）

`thirdCategoryDecisions[0]` 当前状态：**`pending_owner_confirmation`**（`id=third-77-A-001`，`affectedCaseIds` 为 36 条排除项）。在 owner 选定去向并把确认结果写回 `expressiveness-audit-result.json`（更新 `confirmedBy`/`confirmedAt`/选定去向）之前，**77-C 不得删除/关闭内置规则**；不得自动降级为“保留整版内置兜底”。

| 选项 | 代价 | 影响 |
|---|---|---|
| **A1** 升级规则包版本并新增 v1 无法表达的声明式原语（先 ADR/冻结规范变更，升级后重跑审计/77-C0） | 需新 ADR + rule-pack-v2 规范/三端实现/校验器/模拟器/共享向量与 Skill 副本同步；至少新增节点数量/首节点/下标偏移、前后缀与子串数字提取、字符替换/split/清洗、activity 子串族、OCR 版式位置/置信度、通知正文子串金额/商户提取与输出映射。 | 77-C0 与 77-C 延后到 v2 规范与重跑审计完成；旧订阅包与已装官方包需兼容迁移；当期成本最高。 |
| **A2** 保留最小系统规则引擎仅承接排除清单（不是整版内置兜底） | Rust 侧仅为 excluded 清单保留命令式判定/提取代码（可再按 App/场景裁剪）、另立 ADR 写清保留边界与退出条件；同时维护 v1 官方包与最小引擎两套规则/goldens，长期双轨成本最高。 | 77-C 不能删除 excluded 相关 Rust 规则、catalog 元数据与 fixtures，只删除 v1Covered 对应内置分支；离线首启仍有 excluded 场景的最小引擎兜底，与 Q77-2 A 的“不保留内置兜底”目标偏离，需 owner 明确接受。 |
| **A3** 缩小官方包首发覆盖并在 UI/发布说明写明不自动记账的 App/场景与影响 | 首版官方包只覆盖 `v1Covered`（alipay/mybank a11y pay_success 标准版式）；excluded 的 27 场景在 77-C 删除内置后不自动记账，需在订阅页/发布说明/离线首启明确告知影响与手动记账指引，用户覆盖感下降但实现成本最低、忠实 v1 冻结与 Q77-2 A。 | 77-C 按审计结论删除全部内置规则实现（不再保留整版内置），并明确哪些 App/场景不自动记账；与 Q77-2 A 最一致，**建议 A3**，须 owner 确认。 |

## 7. Q77-2 owner 确认记录与复现命令

- `confirmedBy`: `owner Q77-2=A (2026-12-21); A1/A2/A3 third-category pending owner confirmation`
- `confirmedAt`: `2026-12-21`（Q77-2 A）；审计完成日 `auditCompletedAt`: `2026-12-25`；第三类 A1/A2/A3 尚未确认（`status: pending_owner_confirmation`）。
- 复现/门禁：

```bash
python scripts/audit-v1-expressiveness.py --check
python scripts/audit-v1-expressiveness.py --write   # 仅在有意更新审计结果时运行
python skills/rstar-rule-author/scripts/validate_rule_pack.py rules-source/official-v1.json --lint --json
```

- 发布前置边界：官方包首版不宣称覆盖 excluded 场景；不宣称已删除内置；不宣称资产已发布或国内所有网络可达。国内可达性与 Release 资产同步需发布后按 `scripts/check-rules-feed.sh --remote` 由 owner 授权实测。
