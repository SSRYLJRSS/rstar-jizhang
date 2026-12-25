# v1 规则包表达能力审计（Item 77-A，经真实内置 oracle 修订）

- 审计日期：2026-12-25
- 真实内置基线：`crates/rstar-autoparse/tests/expressiveness_oracle.rs` 直接调用 `rstar_autoparse::{parse, parse_notification, ocr::parse_ocr}`，并校验全部 38 条 `builtinRuleId` 均存在于 `catalog::SCENES`
- 输入：`rules-source/expressiveness-cases.json`（10 App / 29 场景 / 37 个唯一 `(sceneId, mode)` / 38 条内置规则条目）
- 官方源：`rules-source/official-v1.json`（`id: rstar.official`，schema 1 / minEngine 1）
- 机器可读确认载体：`rules-source/expressiveness-audit-result.json`
- 审计脚本：`scripts/audit-v1-expressiveness.py`（调用真实 Rust oracle test，并复用 `skills/rstar-rule-author/scripts/` 的严格 v1 校验与模拟器）

> 只有 `rules-source/official-v1.json` 是规则源；`rules-feed/v1/**` 由 `scripts/build-rules-feed.py` 确定性生成。本次审计不执行 77-C 内置删除。

## 1. 结论摘要

| 分类 | 精确统计 | 去向 |
|---|---|---|
| 全字段等价 `v1Covered` | `v1Covered=0` | 空列表：v1 无满足真实内置全字段等价的内置规则条目 |
| 标准版式部分覆盖（非等价） | `partial=2`（`alipay.a11y.pay_success`、`mybank.a11y.pay_success`，对应 `official-v1.json` 12 条规则） | 已从等价 `v1Covered` 移出，记入 `partialCoverage[]` 与 `excludedOrMinimalEngine[]`；仅因 v1 规范禁止空 `apps` 且用于 feed 通道验证而保留，**不得作为 77-C0 等价依据** |
| 零覆盖排除（无法表达） | `case=36`、`App=10`、`unique scene=28`、`unique scene+mode=35`（`wechat.pay_success`+`ocr` 含 2 条规则） | `excludedOrMinimalEngine[]`（`partialOfficialV1: false`） |
| 合计非等价排除清单（含部分覆盖） | `case=38`、`App=10`、`unique scene=29`、`unique scene+mode=37` | `thirdCategoryDecisions[0]`（`third-77-A-001`） |
| 第三类去向（A1/A2/A3） | 1 项，`third-77-A-001` | **`pending_owner_confirmation`**（等待 owner 确认；确认前 77-C 暂停） |

- **Q77-2 记录**：owner 于 2026-12-21 已选 **A（按审计结果删内置、发布版不保留整版内置兜底）**；经真实内置逐字段核验后，v1 无法等价承接任一内置规则条目，按已拍板规则停下交 owner 决定 A1/A2/A3。

## 2. 审计方法与真实内置验证

1. `crates/rstar-autoparse/tests/expressiveness_oracle.rs` 以 `v1json::parse_raw` 解析 `rules-source/expressiveness-cases.json`，按三路真实入口运行：`a11y` → `parse()`、`notice` → `parse_notification()`、`ocr` → `parse_ocr()`。
2. 逐字段比对 `sceneId`、`page`、`draft`（`kind/amountCents/occurredAtMs/note/merchant/accountName/targetAccountName/categoryName/orderId/currency`）与 `reason`；同时校验每条 `builtinRuleId` 在 `catalog::SCENES` 中真实存在且 `sceneId`/`mode` 一致（已修正 `alipay.notice.receive`、`jd.notice.receive`、`meituan.notice.receive`、`douyin.notice.receive` 4 处错名）。
3. `scripts/audit-v1-expressiveness.py` 实际执行该 Rust oracle test（失败或输出不符直接非零退出），随后校验 `official-v1.json` 严格 lint 零 warning、零覆盖排除项零误命中、以及 2 条部分覆盖项在标准示例命中且在 5 类反例上与真实内置确有分叉。
4. 结果文件计数与本报告计数由脚本强制校验一致。

## 3. 原 2 项 `v1Covered` 移出证据（5 类已验证反例）

对 `alipay.a11y.pay_success` 与 `mybank.a11y.pay_success`（均由 `expressiveness_oracle.rs::partial_v1_counterexamples_confirm_builtin_divergence` 与 Python 脚本双重回归验证）：

| 反例输入（核心节点） | 真实内置 `rstar-autoparse` | `official-v1.json` 模拟器 | 结论 |
|---|---|---|---|
| `["支付成功","¥23.45","交易方式","余额","完成"]` | 2345，账户 `支付宝`（`normalize_account` 归一） | 2345，账户 `余额` | 账户不等价 |
| `["支付成功","¥23.45元","交易方式","支付宝余额","完成"]` | 2345（剥离 `元` 后缀） | `draft=null`（decimal 不接受 `元`） | 漏记 |
| 上述标准页追加 `退款金额` 或 `处理中` | `draft=null`（失败/退款拦截） | 仍产出 2345 草稿 | 误记 |
| `["支付成功","¥23.45","支付方式","支付宝余额","完成"]` | `draft=null`（`is_bill_page` 拒绝仅 `支付方式`） | 仍产出 2345 草稿 | 误记 |
| `["订单支付成功通知","¥23.45","交易方式","支付宝余额","完成"]` | `draft=null`（精确 `has_all` 不匹配） | 仍产出 2345 草稿（`when.all` 子串） | 误记 |

因此两项均从等价 `v1Covered` 移出，改为 `partialCoverage`（部分覆盖）。

## 4. 贯穿全审计的 v1 原语缺口

- **节点数量/首节点/偏移**：无 `texts.len()`、首节点判断、`i+2`/`i-1` 动态偏移。
- **精确节点 vs 子串、清洗与提取**：无整节点精确匹配、`元` 后缀剥离、`¥/￥-+,` 替换、`点→.`、`split`/`strip_prefix/suffix`、合并句解析。
- **通知正文截取与映射**：`notice.text` 无法从混排正文截取金额/商户，无关键词账户映射。
- **activity 子串族与时间抑制**：无 `startsWith`/`contains` activity 条件，无本地时间解析及 30 分钟 `DETAIL_STALE_MS` 抑制。
- **OCR 版式与置信度**：无版式关键词组合、坐标/顺序与行置信度阈值条件。

## 5. 10 App / 29 场景 / 38 条内置规则清单

### 5.1 wechat
- `wechat.pay_success`：`wechat.a11y.pay_success`（无法表达）、`wechat.notice.pay_success`（无法表达）、`wechat.ocr.pay_detail`（无法表达，真实内置返回 `NoAmount`）、`wechat.ocr.pay_detail_en`（无法表达，真实内置返回 `NoRule`）。
- `wechat.receive`：`wechat.a11y.receive`（无法表达）、`wechat.notice.receive`（无法表达）、`wechat.ocr.receive_detail_en`（无法表达，真实内置返回 `NoRule`）。
- `wechat.red_packet_receive`：`wechat.a11y.red_packet_receive`（无法表达）。
- `wechat.red_packet_send`：`wechat.a11y.red_packet_send`（无法表达）。
- `wechat.transfer`：`wechat.a11y.transfer`（无法表达）。
- `wechat.bill_detail`：`wechat.a11y.bill_detail`（无法表达，真实内置返回 `Unknown`）、`wechat.ocr.bill_detail`（无法表达，真实内置返回 `NoRule`）。
- `wechat.merchant_transfer`：`wechat.ocr.merchant_transfer`（无法表达，真实内置返回 `NoRule`）。

### 5.2 alipay
- `alipay.pay_success`：`alipay.a11y.pay_success`（**部分覆盖**，非等价）、`alipay.notice.pay_success`（无法表达）。
- `alipay.transfer`：`alipay.a11y.transfer`（无法表达）。
- `alipay.bill_detail`：`alipay.a11y.bill_detail`（无法表达）。
- `alipay.receive`：`alipay.notice.receive`（无法表达）。
- `alipay.ocr_detail`：`alipay.ocr.bill_detail`（无法表达，真实内置返回 `NoTime`）。

### 5.3 jd
- `jd.pay_success`：`jd.a11y.pay_success`（无法表达）、`jd.notice.pay_success`（无法表达）。
- `jd.bill_detail`：`jd.a11y.bill_detail`（无法表达）。
- `jd.receive`：`jd.notice.receive`（无法表达）。

### 5.4 meituan
- `meituan.bill_detail`：`meituan.a11y.bill_detail`（无法表达）、`meituan.notice.bill_detail`（无法表达）。
- `meituan.receive`：`meituan.notice.receive`（无法表达）。

### 5.5 taobao
- `taobao.pay_success`：`taobao.a11y.pay_success`（无法表达）。

### 5.6 douyin
- `douyin.pay_success`：`douyin.a11y.pay_success`（无法表达）。
- `douyin.bill_detail`：`douyin.a11y.bill_detail`（无法表达）。
- `douyin.receive`：`douyin.notice.receive`（无法表达）。

### 5.7 pdd
- `pdd.bill_detail`：`pdd.a11y.bill_detail`（无法表达，真实内置 `page=BillDetail`、`draft=null`）。

### 5.8 dcep
- `dcep.pay_success`：`dcep.a11y.pay_success`（无法表达）。
- `dcep.bill_detail`：`dcep.a11y.bill_detail`（无法表达，真实内置按详情时间解析 `occurredAtMs=1798192800000`）。

### 5.9 unionpay
- `unionpay.pay_success`：`unionpay.a11y.pay_success`（无法表达）。
- `unionpay.bill_detail`：`unionpay.a11y.bill_detail`（无法表达）。

### 5.10 mybank
- `mybank.pay_success`：`mybank.a11y.pay_success`（**部分覆盖**，非等价）。
- `mybank.transfer`：`mybank.a11y.transfer`（无法表达）。
- `mybank.bill_detail`：`mybank.a11y.bill_detail`（无法表达）。

## 6. 第三类去向：A1 / A2 / A3（`pending_owner_confirmation`）

范围统计（由 `cases` 集合确定性计算并由脚本强校验）：
- 全部未等价项：case=38 / App=10 / unique scene=29 / unique scene+mode=37
- 其中零覆盖项：case=36 / App=10 / unique scene=28 / unique scene+mode=35
- 其中标准版式部分覆盖项：partial=2（`alipay.a11y.pay_success`、`mybank.a11y.pay_success`）
- 等价项：v1Covered=0

| 选项 | 代价 | 影响 |
|---|---|---|
| **A1** 升级规则包版本（rule-pack-v2）并新增所需声明式原语 | 新 ADR + 规范/三端实现/校验器/模拟器/向量与 Skill 副本同步，覆盖全部 case=38 / App=10 / unique scene=29 / unique scene+mode=37 | 77-C0/77-C 延后到 v2 规范完成；可实现 38/38 等价承接 |
| **A2** 保留最小系统规则引擎承接排除清单 | Rust 侧维护未等价项命令式代码（含 36 零覆盖 + 2 部分覆盖不等价分支）并另立 ADR | 长期双轨成本最高，偏离 Q77-2 A |
| **A3** 缩小官方包首发覆盖并告知影响 | v1 下无等价项（v1Covered=0），零覆盖 case=36 / unique scene=28 / unique scene+mode=35 删除内置后不自动记账，2 条部分覆盖项亦需告知限制 | 实现成本最低但自动记账覆盖大幅下降，须 owner 确认 |

## 7. 复现命令

```bash
cargo test -p rstar-autoparse --test expressiveness_oracle
python scripts/audit-v1-expressiveness.py --check
python scripts/audit-v1-expressiveness.py --write   # 仅在有意更新审计结果时运行
python skills/rstar-rule-author/scripts/validate_rule_pack.py rules-source/official-v1.json --lint --json
```
