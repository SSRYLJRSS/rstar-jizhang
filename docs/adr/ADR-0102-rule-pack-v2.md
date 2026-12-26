# ADR-0102：规则包 v2（rule-pack-v2）与官方 v2 单轨源

- 状态：**已接受（Accepted，2026-12-25）**。owner 已批准 r2 O1–O7 方向及 r3 精简定调（未发版功能不做兼容/迁移/双轨；仅保留已发布 v1.91 公开版升级兼容），并已明确 P1（不做专门迁移，保留官方 ID 冲突防护）与 P2（首次启动提示后弹一次 v2 同意说明，`kRulesFeedConsentVersion` 从 1 起）。
- 日期：2026-12-25
- 基线：`origin/main` `103d40c5`（含 77-A `5636d577`、77-B `09617905`、B1–B8/NB1–5 修复与 V2-S 最难题分支验证结论）
- 关联：[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则目录/订阅/覆盖）、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)（v1 冻结/版本组/格式错误）、[ADR-0099](ADR-0099-official-rule-mirror-fallback.md)（镜像链/同意/自动更新）、[ADR-0100](ADR-0100-rule-source-priority-overlay.md)（来源优先覆盖层与归档恢复）；77-C 预留 ADR-0101；规范正文见 [`docs/rules/v2/rule-pack-v2.md`](../rules/v2/rule-pack-v2.md)。

## 背景

1. 77-A 对内置规则（10 App / 29 场景 / 38 规则：23 a11y / 9 notice / 6 OCR）的表达能力审计显示，v1 规则包仅能表达其中 2 条（`alipay.a11y.pay_success`、`mybank.a11y.pay_success` 的标准组合子集），其余 36 条（跨 28 个场景）超出 v1 能力边界。v2 的目标是提供确定性、无脚本、无正则的规则包格式 `rule-pack-v2`，以便在 V2-4 以真实内置为 oracle 重跑 38/38 审计与等价验证（**本 ADR 定稿时尚未执行 v2 审计，不声称 38/38 已完成实测等价**）。
2. v1 规则包规范及其 9 个冻结文件（`docs/rules/README.md`、`docs/rules/rule-pack-v1.md`、`rule-pack-v1.sha256`、`CHANGELOG.md`、`examples/*`、`test-vectors/*`）与 Skill v1 冻结拷贝属于 v1.91 已发布契约，由 `scripts/check-rule-skill.sh` 固定摘要保护，必须逐字节保持不变。
3. 77-A 与 77-B 尚未作为公开版本发布给终端用户；真正已发布的旧版本只有 **v1.91 公开版**（无官方订阅、无 `rules_update_state.json`、无规则联网同意、无 v1 官方归档）。owner 2026-12-25 定调（r3）：未发版功能不做兼容、迁移或双轨维护，直接收敛为单轨 v2。
4. V2-S 对 3 个最难分支（微信英文 OCR `wechat.ocr.pay_detail_en`、云闪付 25 字段混排详情 `unionpay.a11y.bill_detail`、拼多多后写覆盖/多账户 + 微信通知金额 + `stop` 顺序）完成原型验证，结论为 **ADJUST（采纳方案 A）**：无正则/脚本/未冻结隐式常量需求，需冻结命名内核公式、补充索引扫描/整数比较/节点数组切片/页级 `emit` 语义，并把每规则上限从 `steps ≤ 64`/`selectors ≤ 32` 调整为 `steps ≤ 192`/`selectors ≤ 64`（不改 1 MiB / 200 规则等公共上限）。

## 决策

### 1. 协议版本、旧客户端拒码与稳定错误码

1. 新增 `schema: 2`、`minEngine: 2` 的 `rule-pack-v2`。v1（`schema: 1`）的 9 个冻结文件、向量、示例、Skill v1 冻结拷贝与 `v1rules.rs` v1 分支语义逐字节冻结，不原地改写。
2. **旧客户端拒码（不改 v1 首错顺序）**：旧 Rust（`v1rules.rs::compile_pack`）与旧 Dart（`auto_subscription_parser.dart::_validateV1`）都先做未知键扫描再读 `schema`（v1 顶层不含 `defs`，规则不含 `steps`）：
   - 旧客户端读真实 official-v2（含 `defs`/`steps`）→ `unsupported_rule_feature`（首个未知键路径），仍 fail-closed。
   - 旧客户端读仅含 v1 顶层键的 `schema: 2` 探针壳 → `unsupported_schema`（字段 `schema`）。
3. **新引擎分派**：`schema == 1` 走 v1 原路径；`schema == 2` 且 `minEngine == 2` 走 v2；`schema == 2` 且 `minEngine` 缺省或 `< 2` → 新增稳定静态码 **`min_engine_required`**；`minEngine > 2` → 既有 `min_engine_too_new`；`schema` 为 `0`/`3` 等不支持值 → 既有 `unsupported_schema`。
4. **未知字段/未知 op 严格拒绝**：所有对象先按输入文档顺序扫描未知键，命中即报 `unsupported_rule_feature`；未知 `op`/枚举/类型/必填/模板静态错报 `invalid_json`；`rule.scene` 缺失/非法/未声明/跨 App 报 `invalid_scene`；App > 50 或总规则 > 200 报 `too_many_rules`。
5. **稳定错误码**：复用 v1 全部 10 个静态校验码，**仅新增 `min_engine_required`**。运行期内部原因码仅用于诊断与模拟器，不改变/不新增既有 OCR 结果码（0–5 / 0–10）。
6. **Dart 边界**：V2-1D 在 `auto_subscription_parser.dart` 增加 schema2 最小封套解析（严格 JSON/大小/顶层字段/id/version/schema/minEngine 及 apps/scenes/rules 元数据），**不复制完整 v2 静态校验表**；语义编译以 Rust `compile_pack` 为权威；写盘前必须 Rust 校验成功，拒绝不半存；`min_engine_required` 加入 Dart 错误映射与调度非重试集合。

### 2. 类型系统、模板文法与冻结金额/分类核

1. **类型集合**：`string`、`int`（checked `i64`）、`amountCents`（checked `i64` 分；符号只作方向，入库取绝对值）、`bool`、`array<T>`、`record{...}`、`missing`；禁浮点存钱。每个 op 输入/输出类型在规范正文逐项冻结。
2. **类型与来源输入**：`emit.amount` 只接受 `amountCents` 类型变量（禁止把已为分的值二次交 `parse`/`builtinMoney`，杜绝 100 倍错账）。模板 `{var}` 必需、缺失失败；`{var?}` 缺失展开为空串；支持 `{var.field}` 与 `{var[i].field}`（完整文法、下标类型与越界语义见规范正文）；`amountCents` 序列化为固定两位小数 `X.XX`（保留负号），`int` 为十进制。每个 `source` 的运行值类型（含 `notice.texts: array<string>` 与 `notice.title`/`notice.body: string|missing`）与每个 `op` 的输入/输出类型表均在规范正文逐项冻结。
3. **命名冻结内核（双端向量锁定，规则不可改语义）**：
   - `bareCents`：整节点 `^\d+\.\d{2}$`、无符号、严格正数（微信红包独立金额）。
   - `dotTwo`：自身先 `trim` 并剥离可选前导符号（`-`/`−`/`－` 或 `+`/`＋`），校验无符号主体恰两位小数尾后调用 `toCents`（受 `999,999,900` 分上限约束）。
   - `builtinMoney`：`alipay.rs::find_amount` + `common.rs::is_amount_text`/`parse_amount`（标签优先→符号/小数→裸整数；年份/单号邻行排除；0 元延后；四舍五入；绝对值上限 `999,999,900` 分）。
   - `notificationAmount`：通知独立分层金额核（标签优先→仅 `¥`/`￥` 符号且前后段无跳过词→小数兜底；无标点段内跳过词会否决该段金额；V2-S 实证不可混用 `builtinMoney`）。
   - `extractNumber`（`others::extract_number`：首个小数否则整数，无符号、无上限）与 `toCents`（`others::to_cents`/`is_amount_text`）分别命名。
   - `ocrSignedAmount`：OCR 独立符号/逗号/舍入核，无 `999,999,900` 上限。
   - `groupTotal`：`record{count:int, amountCents:amountCents}`（`N个…共X元`），供 `validate allSame` 等校验。
   - `ocrOrderId`：OCR `normalize_order_value`（全角归一、去空白与 `-`、纯 ASCII 数字且长度 ≥ 8），与 v1 `sanitize_v1_order_id`（`[A-Za-z0-9._:-]{1,128}`）分离。
   - `merchantGuess`：前 8 节点、跳过方式标签及值/金额/噪声词/已识别账户名、长度 ≤ 20 标量。
   - `packetSender`：去尾 `"的红包"` 且非空。
   - `unionpaySplitNode`：顺序敏感的 25 字段词表、`replace(f, " " + f)` 切分、`skipNext`、段分支优先级与跨段状态 `{kind,account,account2,remark,shop,amount,found}`；金额须为独立段。
   - `pddSplitPay`：基于 `labelIndex` 检查 2 行 `名称：¥金额`，`multi=true` 时仅放弃赋值账户，**不得清空既有账户、不得阻断草稿、不得写成 `validate stop`**。
   - `categoryFor`：优先消费 `defs.tables` 保留键中的顺序敏感分类表，未声明时使用规范附录冻结的默认表（含 `category-expense-default.md` 147 条全量顺序表）与餐时分派（`4..=9` 早餐、`10..=14` 午餐、`15..=20` 晚餐、其余 夜宵）。
4. **账户归一发生点**：golden 以 `ParseOutcome` 全字段比较，规则须复刻内置归一发生点——支付宝/网商在规则 `map` 内归一（如 `余额`/`账户余额` → `支付宝`）；微信通用规则保留 `find_account` 原值（`零钱`/`零钱通`，归一在 bridge `auto.rs::canonical_account_name`）；微信红包直接输出长名（`微信零钱`/`微信零钱通`）；拼多多收尾 `多多钱包余额` → `多多钱包`。
5. **`emit.type` / `pageKind` / `hour`**：`emit.type` 保持字面量（`expense|income|transfer`），多方向用 `branch` 分路 `emit`；`pageKind` 缺省由 `type` 派生；`byHour` 时间源冻结为事件 `PageInput.hour`（v2 不重算）。

### 3. 11 原语族、V2-S 扫描顺序语义与页级 `emit`

1. 11 原语族：`when`、`select`、`transform`、`extract`、`map`、`direction`、`time`、`ocr`、`validate`、`emit`、`defs`；`steps` 支持有界 `branch`（无循环/递归/脚本/正则）。
2. **采纳 V2-S 方案 A（规则化，不增 App 专用整页内核）**：
   - `select` 新增 `afterIndex`（从某整数索引变量之后开始扫描）与 `matchedIndex`（输出命中节点/行的 0-based 索引，类型 `int`）；`when` 支持两个 `value:<int>`（或整数常量）的整数比较（`intCmp`，`eq/ne/lt/le/gt/ge`）。
   - 支持同名 `as` 后写覆盖，闭合云闪付混排节点与拼多多 `充值金额`/`提现金额` 后写覆盖的扫描序语义。
   - `transform`/节点选择支持节点数组切片 `sliceFromNode`（按标题优先级、`minIndex=1`、无标题回退全量）及 `afterAnyKey`。
   - `emit` 支持页级空草稿语义 `emit.empty: true`（`Matched` 且 `draft: null`，保留已产出的 `page`/`scene_id` 与 hints，并短路后续候选）；静态上 `empty: true` **严禁**同时出现 `emit.amount`（出现即 `invalid_json`）。对齐云闪付/拼多多无金额或门控失败时的 `ParseOutcome`。
3. **不采用方案 B**（整页内核 `unionpayDetail`/`pddDetail`）与方案 C（截断 64 步放弃长尾等价）。

### 4. 求值模型、`stop` 三态与不可关闭引擎闸门

1. 显式三态：`EvalOutcome = Continue | Matched(V1EvalResult) | Stop(reason)`。v1 规则保持 `Option` 适配（`Some`=Matched、`None`=Continue、无 Stop），v1 语义不变。
2. 候选顺序直接复用 77-B `source_priority::ordered_packs`（首选 pack → `(importedAtMs, pack.id)`）→ builtin 兜底（77-C 后为 `NoRule`）；三模式一致。
3. `Stop` 作用域：**仅终止其后候选**（含 builtin 兜底，不产出草稿），**不做全包预扫描**；首个 `Stop` 终止；同一候选内 `Matched` 优先；跨事件不泄漏；builtin 拒绝（`None`/`unknown()`）= `Continue`。
4. 覆盖/禁用先于规则与 `Stop`：被场景/方式禁用的规则不参与 `Stop`；命中后被覆盖阻断保持“不切换来源”（`apply_override_block`），不视为 `Stop`。第三方允许 `stop`，仅作用于其后候选。
5. **v2 引擎不可关闭闸门（先于规则与 `validate stop`）**：
   - a11y：空/全 ASCII 空白、自家 UI、忽略页、`pageKind == BillDetail`/含 `收款详情` 详情路径的**退款强标记闸门**（同源 `common::is_refund_marker`）与**详情过旧闸门**（`common::page_time_ms` + `DETAIL_STALE_MS = 1_800_000`；无时间不过旧、未来时间不过旧）。
   - notice：空/全空白、`subscription_notification_content_allowed` 内容闸门与 `NOTIF_DENY_STATUS`。
   - OCR：全行空（`NoText`）、不支持包（`UnsupportedPackage`）、列表页（`ListPage`）、币种保守判定。
   - v1 保持现状不改。

### 5. 来源派生与 `emit.sourcePolicy`

1. 取消自由字面量 `emit.source`，改为受限枚举 `emit.sourcePolicy`（缺省 `"default"`）：
   - 非 `rstar.official` 包只允许 `"default"`，来源恒为 `auto:sub:<packId>:<ruleId>`；写入其它值静态报 `invalid_json`（字段 `emit.sourcePolicy`），第三方无法伪造 `auto:` 前缀。
   - `rstar.official` 包 `"default"` 按固定派生表输出：a11y `auto:{short_pkg(package)}:{pageKind 中文名}`；notice `auto:{short_pkg(package)}:notification`；OCR `auto:{ruleIdApp}:{ruleId 剩余段以 _ 连接}`。
   - `"redPacketIn"` / `"redPacketOut"` 分别派生 `auto:wechat:redpacket_in` / `auto:wechat:redpacket_out`，静态校验精确谓词为：`pack.id == "rstar.official"` 且 `rule.mode == "a11y"` 且 `app.packageNames == ["com.tencent.mm"]`，且分别为 `rule.scene == "wechat.red_packet_receive"` & `rule.id == "wechat.a11y.red_packet_receive"`（`redPacketIn`）或 `rule.scene == "wechat.red_packet_send"` & `rule.id == "wechat.a11y.red_packet_send"`（`redPacketOut`）；其它任一包/规则使用均报 `invalid_json`（字段 `emit.sourcePolicy`）。
2. bridge `auto.rs::is_red_packet_source`（前缀 `auto:wechat:redpacket`）不改；安全性由仅官方包可使用红包策略保证。

### 6. OCR 保守语义与诊断

1. **逐规则 `currency.template`**（无全局默认 CNY）：官方 v2 的 4 条中文规则设 `"CNY"`，2 条英文规则（`wechat.ocr.pay_detail_en`、`wechat.ocr.receive_detail_en`）设 `null`（`None`）；无显式币种且模板为 `null` → `CurrencyAmbiguous`。
2. **符号与 ISO 扫描与内置一致**：`scan_symbols` 处理 `$`（须 `US$`/`HK$`/`NT$`/`AU$`/`CA$`/`SG$`/`A$`/`C$`/`S$` 前缀映射，裸 `$` 歧义）、`€ £ 円 ₩ ฿ ₹ ₽ ₺`，**不包含 `¥`/`￥`**（中文规则依赖 `template="CNY"`）；`scan_iso_tokens` 只收集白名单内 ISO（另 `RMB`→`CNY`、`RM`→`MYR`），**未知三字母 ISO 忽略**；多显式币种/歧义词/未知模板 → `CurrencyAmbiguous`；**不引入 `currency_invalid` 运行原因**；账本侧 `BookCurrencyInvalid(8)`/`CurrencyMismatch(10)` 沿用既有码。
3. **失败/否定顺序**：`all_text` 与 `status_any` 先于 `none_text`（仅失败/待处理状态且无成功锚点时为 `NoRule` 而非 `FailedPage`）；英文正/负锚点使用整行 `NEGATION_TOKENS`（19 词）守卫。
4. **诊断接线**：v2 OCR 求值输出真实 `low_confidence`（参与行最低置信度 `< 600`）、`min_conf_permille`（`0..=1000`）、`rule_id`；`low_confidence` 仅写诊断不拒绝；不改 `OcrParsed` 公共结构。
5. **时间**：OCR 时间必需（缺失/非法 → `NoTime`），不做 30 分钟过旧。

### 7. r3 单轨官方 v2 源、同意、种子、回滚与系统集合

1. **单轨官方 v2 feed（删 v1 官方源与 8 URL 白名单）**：
   - 只维护 `rules-source/official-v2.json`（`id: "rstar.official"`、`version: 2` 起、`schema: 2`、`minEngine: 2`、10 App / 29 场景 / 38 规则）与 `rules-feed/v2/**`（6 文件：同 4 镜像 host `/rules-feed/v2/` 前缀，Release tag `rules-feed-v2` 5 资产 + `release-assets.sha256`）。
   - `OFFICIAL_FEED_URLS`、`KNOWN_OFFICIAL_SOURCE_URLS`、`kOfficialFeedUrls`、`kKnownOfficialSourceUrls` 四个常量**统一为同一组 4 条 v2 URL**（jsDelivr → jsdmirror → GitHub raw canonical → gh-proxy），由 `check-rules-feed.sh` 断言非空且逐项相等；无 v1 官方 feed、无 8 URL 白名单。
   - `official.check.json` 仅含 `{"id":"rstar.official","version":2}\n`；`official.json` 的 `checkUpdateUrl` 为相对 `"official.check.json"`。
   - 77-A 未发版的 `official-v1.json`、`rules-feed/v1/**`、v1 审计双轨由 V2-4 一次性删改收敛为单轨 v2（用真实内置 oracle 实跑 38/38）。
2. **同意版本从 1 起（无 1→2 重弹，owner P2=A）**：
   - `kRulesFeedConsentVersion` 保持 **`1`**（v2 是首个随公开版本发布的官方规则订阅）。
   - 2.0 首次启动在启动提示后弹一次 v2 同意说明（`consentVersion == 0 < 1 && consentDecision != 'withdrawn'`），列出 4 条 v2 URL、`/rules-feed/v2/` 路径、10 App / 29 场景 / 38 规则范围与本地数据处理边界；未同意/拒绝/撤回不向 v2 URL 发请求，本地已有 v2 包（含随包种子）可离线使用。
3. **无迁移 API / 无 v1 归档条款（owner r3 定调 + P1=A）**：
   - 删除 `migrate_official_subscription_source`（含 `api.rs`/`api_impl/rules.rs`/Dart UI/models/l10n/测试）与 `official_source_migration_not_allowed`；相关 FRB 与双 ABI `.so` 变更在 **V2-6** 一次完成。
   - 保留 `official_id_source_conflict`（防第三方/本地文件占用 `rstar.official`）与 `duplicate_subscription_id`（删 v1↔v2 同源特例）。按 **P1=A**：若 v1.91 老用户已有占用 `rstar.official` 的非官方订阅，不静默覆盖，规则页提示删除后由种子/官方更新重新安装。
   - 删除所有 v1 归档条款（“仅 2/38”强警示、禁止恢复 v1 选项等）；**仅保留 v2 三版本归档**（`OFFICIAL_ARCHIVE_MAX = 3`、`subscriptions/archive/<sha256(pack_id)>/<version>.json`、归档恢复仅接受 `schema == 2` 且 `minEngine == 2` 的包，非 `schema == 2` 归档包括 `schema == 1` 一律按 `unsupported_schema` 拒绝、恢复默认暂挂自动更新、`result="restored"`）。
   - **行为回滚（O4）** = 发布更高版本 v2 修复包，或经 v2 归档恢复上一 v2 版本。
4. **O3① 随包官方 v2 种子（V2-6S 必做）**：
   - APK 随包携带 `rules-feed/v2/official.json` 的同字节副本 + `.sha256`（本 V2-0 卡只定规范，不写种子资产）；首次启动/升级且无有效官方订阅时校验 SHA 后本地安装为官方订阅（`sourceKind=link`、`sourceUrl`=v2 canonical，不联网）；已装更高版本不覆盖；**仅执行一次并落标记**，用户主动删除/停用后下次启动不重新装回。
   - 保证 `v1.91 公开版` 与 `新装` 在在线/离线/同意/拒绝/撤回下均为 38/38。
5. **O4 发布硬门禁（V2-7 开始前必须满足）**：
   - 以下条件均为 V2-7（77-C / ADR-0101）的阻塞前置（截至本 ADR 定稿均尚未执行）：owner 将 `rules-feed/v2/**` 发布至 4 镜像与 Release `rules-feed-v2`（5 资产 + manifest）；owner 授权下 `bash scripts/check-rules-feed.sh --remote` 通过；V2-4 真实内置 oracle 审计 38/38 与 V2-5 golden（38 场景正例 + 负例）、分支覆盖矩阵与独立复核通过；`v1.91→2.0` 与 `新装→2.0` 升级矩阵及 v2 归档回滚演练通过。未满足前不得删内置。
6. **O5 系统集合（如实写 10 App）**：
   - 不改 `compute_sets` 动态增补机制；官方 v2（10 App / 29 场景 / 38 规则）安装后，`watch` 由 5 App 增补为 10 App（增 `pdd`/`dcep`/`unionpay`/`douyin`/`mybank`），`notice` 增 `douyin`（`com.ss.android.ugc.`），`OCR` 不变（仅 `wechat`/`alipay`）。UI、同意说明与发布说明如实写 10 App，并加安装前后快照断言。
   - v2/schema2 静态校验要求 `packageNames` 属 `CANONICAL_APPS`（包名或前缀）；v1 保持既有 `is_valid_pkg_spec`，不新增限制。
7. **O6 两项旧 `auto_rules.ini` 覆盖（唯一已发布用户配置）**：
   - `extra_ali_activities`：由 bridge 合入 `PageInput`，v2 alipay/mybank 规则可读取；`category_overrides`：v2 草稿输出后按 `note` 关键词覆盖分类（用户覆盖优先于规则 `categoryHint`）。v1 行为不变；77-C 保留 `Ruleset` 解析与类型。

### 8. 上限、预算与确定性

1. **继承 v1 公共上限**：包 ≤ 1 MiB（1,048,576 字节）、App ≤ 50、总规则 ≤ 200、场景 ≤ 100/App、对象/数组 ≤ 2000、解码字符串 ≤ 4096 UTF-8 字节、容器深度 ≤ 32、数字 token ≤ 64 字节（无浮点/指数/重复键/控制字符/孤立代理）。
2. **v2 静态与运行上限（含 V2-S 调整）**：
   - `defs.tables/values/selectors/templates` 每类 ≤ 200、合计 ≤ 400；表项 ≤ 256；`defs` DAG 深度 ≤ 8、无环。
   - **`steps` ≤ 192（含 `branch` 展开，由 r2 64 上调）**；`branch` 深度 ≤ 4、总节点 ≤ 16（含分支内步骤数仍计入 192）。
   - **选择器 ≤ 64 / 规则（由 r2 32 上调）**；`all` 结果 ≤ 256；`occurrence` 1..64。
   - `transform` ≤ 16 操作/步、`replace` 对 ≤ 32；标量中间/输出 ≤ 4096 Unicode 标量。
   - a11y 节点 ≤ 1024；OCR 行 ≤ 256；通知 ≤ 128 KiB。
   - 运行预算：**10,000 / 规则、100,000 / 包 / 事件、500,000 / 每事件所有包**；超限 fail-closed（`budget_exceeded`），不截断、不 panic。
3. **确定性**：无浮点、无随机、无正则/回溯、无 locale/时区环境读取、无系统时钟（仅事件 `nowMs`/`utcOffsetMs`/`hour`）；全部整数运算 checked；无 NFC/NFKC，仅 ASCII 大小写。

### 9. v1 冻结与文档/门禁所有权

1. `docs/rules/` 下 9 个 v1 冻结文件（含 `docs/rules/README.md`）字节不动；v2 规范与骨架放在 `docs/rules/v2/**`，总目录入口追加于 `docs/README.md`。
2. `scripts/check-rule-skill.sh` 的 `FROZEN` 清单**只追加** `docs/rules/v2/**` 文件摘要，保留 9 个 v1 条目与校验逻辑不变。

## 对 ADR-0100 的衔接修订

> 本节记录 r3 定调与 v2 协议对 ADR-0100（未发版 77-B）的口径修订；ADR-0100 正文与代码清理在 V2-6 一次性落地：
1. 官方源白名单：由 4 条 v1 URL 替换为 **4 条 v2 URL**（`OFFICIAL_FEED_URLS` == `KNOWN_OFFICIAL_SOURCE_URLS` == Dart 常量）；不扩 8 条。
2. 官方来源迁移：删除 `migrate_official_subscription_source` 与 `official_source_migration_not_allowed`；仅保留 `official_id_source_conflict` 与无 v1↔v2 特例的 `duplicate_subscription_id`。
3. 官方归档恢复：“严格 v1 解析”修订为“仅接受 `schema == 2` 且 `minEngine == 2` 的严格解析（任何非 `schema == 2` 归档包括 `schema == 1` 一律按 `unsupported_schema` 拒绝）”；仅保留 v2 三版本归档语义，删除任何 v1 归档与 v1/v2 共存表述。
4. 来源优先级与 `stop`：沿用 `source_priority::ordered_packs` 与“禁用不切换来源”。

## 影响（模块影响面）

- **本卡（V2-0）**：纯文档与 `check-rule-skill.sh` 冻结清单追加，不改任何生产代码、不写 `rules-feed/v2` 或 `official-v2.json`、不改 v1 冻结文件。
- **不改的公共边界**（后续 V2-1～V2-7）：不改 DB schema、wrapper 格式、备份格式、CSV 列、包名、JNI 符号、既有 OCR 结果码、`OcrParsed` 公共结构，也不新增 v2 专用 bridge API/DTO。
- **会改的源码与生成物**：
  - `rstar-autoparse`（V2-1/V2-2）：新增 `v2schema.rs`/`v2compile.rs`/`src/v2/**`，`v1rules.rs` schema 分派，暴露只读核/闸门/诊断。
  - `rstar-bridge` 与双 ABI `librstar_bridge.so`（V2-2 承接 `auto_rules.ini`、V2-6 改 URL 常量并按 r3 删除未发版迁移 API、V2-7 删内置目录来源）：每次重生成后更新 `scripts/native-artifacts.lock` 并通过 `check-native.sh` 与 Android 目标编译。**注意：V2-6 删除未发版 `migrate_official_subscription_source` 时会按 r3 授权重生成 FRB 生成物（`api.dart`/`frb_generated.*`）一次；V2-2/V2-7 不改签名则不动 FRB。**
  - Dart（V2-1D/V2-3/V2-6/V2-6S）：最小 v2 封套与错误映射、Skill 1.1.0 版本同步、4 条 v2 URL 与 consent 1 文案/B5–B8 修复、随包种子 bootstrap。
  - Python/Skill（V2-1/V2-2/V2-3）：校验器/模拟器 v2、Skill 1.1.0 打包与 v1 冻结拷贝保留。
  - 管线（V2-4/V2-5）：单轨 v2 `official-v2.json`、`rules-feed/v2/**`、真实内置 oracle 审计与 `official_feed_golden.rs`。
- **仅保留的旧版本兼容对象**：`v1.91 公开版`（SQLite/配置/`auto_rules.ini`/第三方 v1 规则包），通过 V2-6S 种子与 V2-7 升级矩阵验证。

## 备选与否决理由

- **V2-S 方案 B（整页内核 `unionpayDetail`/`pddDetail`）**：偏离“避免 App 专用整页原语”原则，且双端维护成本更高；选方案 A（规则化 + 索引扫描语义 + `unionpaySplitNode`/`pddSplitPay`/`notificationAmount` 小核）。
- **V2-S 方案 C（保持 64 步上限放弃长尾分支）**：丢失云闪付/拼多多顺序覆盖语义，与 77-C 全量等价前提冲突。
- **保留 v1 官方 feed / 8 条白名单 / consent 1→2 重弹 / 迁移 API / v1 归档条款（r2）**：77-A/77-B 从未公开发版，无承接对象，增加漂移与维护成本；按 owner r3 定调全部删除。
- **允许自由字面量 `emit.source`**：36 条内置来源不等价且第三方可伪造 `auto:wechat:redpacket*`；改为 `emit.sourcePolicy` 枚举 + 引擎派生。
- **OCR 全局默认 CNY / 未知 ISO 报 `currency_invalid`**：与内置 `classify_currency_internal`/`scan_iso_tokens` 不一致；改为逐规则 `template` + 保守歧义 + 忽略未知 ISO。
- **改 v1 首错顺序以让真实 v2 包报 `unsupported_schema`**：破坏 v1 冻结语义；真实 v2 包在旧客户端报 `unsupported_rule_feature` 仍 fail-closed。
- **Dart 复制完整 v2 静态校验表**：三端漂移且维护成本高；改为最小封套 + Rust 语义权威。
- **跳过 v2 feed 发布直接执行 77-C / 悄悄保留整版内置兜底**：违反 owner Q77-2 A 与 O4 发布硬门禁；以 O3① 随包种子与 O4 硬门禁替代。

## 回滚

- **规范阶段（V2-0）**：纯文档与冻结清单追加，`git revert` 即回滚，不影响运行时。
- **发布后行为回滚（O4）**：发布更高版本 v2 修复包，或使用 v2 三版本归档（`restore_official_subscription_archive`）恢复上一 v2 版本（默认暂挂自动更新，可手动重开）。77-C 前还可直接回退 APK；77-C 后仅按 v2 修复包/v2 归档或上一含内置 APK 回滚（无 v1 归档回滚路径）。

## 实现记录（V2-6S）

> 本小节只记录已批准 O3①（随包官方 v2 种子）的落地事实，不回改上文批准正文、条款编号或既有结论。

- **种子资产**：`app/assets/official-v2/official.json` 与 `official.sha256` 为 `rules-feed/v2/` 对应文件的逐字节副本，由 `app/pubspec.yaml` 逐条声明；`.gitattributes` 用精确行 `app/assets/official-v2/** -text` 逐字节保护。APK 内位置为 `assets/flutter_assets/assets/official-v2/official.{json,sha256}`，不打包 `rules-feed/**` 原目录或其它规则 JSON。
- **本地安装边界**：`OfficialSeedBootstrap` 校验 `.sha256`（恰 64 hex + `official.json`、允许 LF/CRLF）、原始字节 SHA-256、`parseSubscriptionPack` 封套与交付常量（`schema==2`、`minEngine==2`、`id==rstar.official`、`version==3`、10 App / 29 场景 / 38 规则、`checkUpdateUrl=="official.check.json"`）后才允许 import。安装不检查 `NetworkGate` 与同意状态（`consentVersion` 仍为 1），也不新增上传字段。
- **身份与一次性边界**：磁盘 valid `rstar.official` wrapper 为第一事实源；合法官方来源（`sourceKind=='link'` 且命中 4 条 v2 URL 任一）只 adopt 并同步 `installed/importedVersion/firstImportPending`，不覆盖、不改版本、不重新启用、不写历史/`lastSuccessMs`。非官方来源占用官方 id 保持 P1 冲突（不覆盖、不删、不置标记）。`OfficialPackState` 增 `seedBootstrapDone`（schemaVersion 仍 1，旧 JSON 缺省 `false`）；仅成功安装种子、发现合法官方或官方网络写入成功时置 `true`，此后删除/停用/撤回不复活；清应用数据/删状态文件等同新装。
- **77-A 旧态语义**：旧 `rules_update_state.json` 无 `seedBootstrapDone` 按 `false` 处理；若旧态 `installed=true` 但磁盘 wrapper 已缺失，首次运行仍安装一次种子并落标记（旧态无法可靠区分“从未 bootstrap”）。该边界写入 `docs/maintenance/pitfalls.md` 与 `docs/reports/upgrade-path-matrix.md`。
- **回滚与并发**：导入前记录官方 wrapper 文件键（`sha256('rstar.official')`）现存字节（含损坏文件），导入/重载/校验/状态保存任一步失败时：快照非空恢复逐字节旧快照且不新增合法官方，快照为空删除并 reload；两路均不写 marker/成功状态。提交在状态队列内基于最新 `_state` 合并并先落盘后发布，保留并发同意/撤回/开关写入。种子与 v2 归档恢复（仅 `OfficialArchiveGateway`）互不覆盖。
