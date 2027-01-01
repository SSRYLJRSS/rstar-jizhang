# ADR-0082：自动记账规则目录、用户覆盖、订阅运行时与 `.rstar` 规则备份（v3/v4）

- 状态：**已接受**（2026-12-17 owner 确认公共边界；D0 文档草案已归档）
- 编号说明：ADR-0080 由 Stage 3 预留、ADR-0081 已由 SCOPE59 使用；本决策使用 **0082**。
- 相关：ADR-0040（`.rstar` 容器，本 ADR 扩展其版本与条目）、ADR-0042（整组恢复与照片代，本 ADR 升恢复日志并纳入规则）、ADR-0050（可选加密，本 ADR 新增 v3 加密/v4 明文）、ADR-0058（`auto_rules.ini` 高级覆盖层，保持其行为且不纳入备份）、ADR-0059（通知监听兜底）、ADR-0065（JNI 自动记账结果码）、ADR-0069（通知栏总开关/暂停）、ADR-0070（备份密码与自动备份）、ADR-0079（P3 截图 OCR，仅正文引用，不修改其文件）。
- 依据：`AUTORULE-UI-plan-r9.md`（两路复查 PASS；owner 2026-12-17 对 Q1–Q4 的拍板与全部 r8/r9 裁定）。
- 范围：规则目录与显式场景、用户覆盖文件、v1 订阅存储与运行时、动态采集白名单、规则管理前端所需公共契约、`.rstar` v3/v4 规则备份与恢复语义。
- 约束：金额 `i64` 分、时间 `i64` UTC 毫秒；不引入新 Rust/pub 依赖（无 serde/regex/JSON5；严格 JSON 与 v1 子集求值器零依赖自研）；不换框架、不改包名/DB schema/CSV 列/既有 JNI 签名、不手改生成物。
- 修订注记（2026-12-18，owner 已批准公共边界）：v1 规则包校验/运行时语义、严格 JSON 共享层与错误映射（含移除 GKD 探针与 `gkd_unsupported`）、版本信息贯通与多版本组、`auto_overrides.ini` 的 `[version:<app_key>]` 段、作者 Skill/工具/共享向量等由 [ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md) 修订；本文件既有决策正文保持原文。
- 修订注记（2027-01-01，owner 已批准备份升级方案）：备份容量上限、流式写包、`manifest.json` 后置与 `configs` 排除清单由 [ADR-0110](ADR-0110-backup-streaming-limits-and-exclusions.md) 修订（`MAX_PHOTOS=20_000`、`MAX_PACKAGE_ENTRIES=20_200`、单图 64 MiB、DB 512 MiB、manifest 8 MiB、规则域 16 MiB，取消 `MAX_TOTAL_BYTES=1 GiB` 硬上限）；v3/v4 规则容器与规则域上限保持有效，本地 `.rstar` 另含成员头像而共享云端 `photos/` v1 不变。

## 背景

1. 三种自动采集入口已存在（无障碍事件、通知监听、截图 OCR），但规则仍是 Rust 硬编码页面谓词 + `files/rules/auto_rules.ini` 高级覆盖（ADR-0058），仓库没有规则目录 API、用户覆盖文件、订阅存储/抓取、已装应用列表或规则管理 UI。
2. 现状无法支撑规则管理前端：场景不能从 `ParseOutcome.page` 事后反推（红包/转账/转账详情等折叠为同一 `PageKind`）；`auto_rules.ini` 任一坏行会导致整体回退内置；OCR 入口目前不加载任何规则覆盖；`Channel::as_str()` 的通知值 `"notify"` 已用于跨通道去重键，不能直接改值。
3. 现状包名/白名单分散在 `auto.rs` 与 Java `OcrForegroundResolver`，规则支持但未被采集的应用（pdd/dcep/unionpay/douyin/mybank）与当前活跃采集应用混为一谈，需要把「规则事实」和「是否正在采集」分离。
4. `.rstar` v1/v2 只含账本与照片，恢复完全不触碰 `files/rules/`：同机恢复规则仍在，换机/清数据后订阅与覆盖丢失。Q4-B 要求规则与覆盖随备份走，同时必须处理整组一致性、回滚、明文隐私与旧版 App 兼容。
5. owner 2026-12-17 已拍板 Q1=B（两个页签一次交付）、Q2=A（不做优先顺序控件与自动 OCR 兜底）、Q3=A（只读桌面有入口应用、不申请 `QUERY_ALL_PACKAGES`）、Q4=B（规则与覆盖进 `.rstar` 备份）。本 ADR 将上述结论与方案 r9 冻结契约落盘；**读过方案不等于批准公共边界**（AGENTS.md）。

## 决策

### 1. 范围、不做项与 owner 拍板结果

**本次交付（同批，Q1=B）**：自动记账页状态区整合 + 规则入口；规则管理页「应用」「订阅」两个页签同版本完整上线（应用在左默认、订阅在右）；用户覆盖文件与场景开关/允许方式/忽略版本；已装应用可见检测；订阅文件/HTTPS 链接导入、存储、更新、启停、删除；三路订阅规则运行时；动态采集白名单；`.rstar` v3/v4 规则备份恢复。内部可按模块拆卡并行，但不得单独发布单页签或半套订阅；release 不出现占位页、假按钮或只 toast 的入口。

**owner 拍板（已定，不再列选项）**：

- **Q1=B**：两个页签一次交付。范围与后果：工期与风险显著大于单页签，但不存在只发布「应用」页签的中间版本。
- **Q2=A**：每个场景只让用户勾选允许方式（无障碍/通知监听/截图 OCR，默认全选）；**不做优先顺序控件、不做上移/下移、不做自动 OCR 兜底**；页面只说明日常以无障碍/通知为主、OCR 由手动磁贴触发。
- **Q3=A**：已装检测只使用 `AndroidManifest.xml` `<queries>` 的 MAIN/LAUNCHER 声明；**不申请 `QUERY_ALL_PACKAGES`**、不新增包可见性权限；非桌面入口/子包可能检测不到，UI 固定提示「未检测到安装可能未授权可见」，不误报为未安装。
- **Q4=B**：`.rstar` 升为 v3（加密）/v4（明文），纳入受管规则文件；旧 v1/v2 可读且恢复保留本机规则；旧版 App 遇 v3/v4 在解包/提交前安全拒绝。

**明确不做（本批）**：优先方式/自动 OCR 兜底；GKD JSON5 订阅解析；托管白名单；订阅后台自动轮询/自动重试；规则求值 DSL 全特性（未实现特性以 `unsupported_rule_feature` 拒绝整包）；`auto_rules.ini` 随备份迁移；系统云备份携带规则；跨进程订阅实时性（现有服务与 Flutter 同进程）。

### 2. 单一事实源与文件布局

| 内容 | 位置 | 唯一事实源 | 说明 |
|---|---|---|---|
| 规则/包名事实全表 + 场景目录 | Rust `rstar-autoparse::catalog`（编译进 `.so`） | 是 | canonical 全表只列规则支持的应用/包/前缀与场景，不含「是否正在采集」语义 |
| 活跃采集集合 | `catalog::ACTIVE_WATCHED_APPS`（现有 `AUTO_APPS` 5 组）+ `catalog::BUILTIN_OCR_PACKAGES` | 是 | `watched` 只由活跃集合计算；`auto.rs::app_key_for_pkg` 与动态白名单复用；不采集 pdd/dcep/unionpay/douyin/mybank |
| 内置解析规则（含 6 条 OCR） | Rust 常量（`lib.rs`/`wechat.rs`/`alipay.rs`/`others.rs`/`ocr.rs`） | 是 | 可导出为 v1 形状 JSON 仅用于结构锁定/契约样例 |
| 内置高级覆盖 `auto_rules.ini` | 内部或外部 `rules/auto_rules.ini`（ADR-0058 语义不变；外部目录只认它） | 是 | 与用户覆盖分开解析/缓存；**不纳入 `.rstar` 备份，恢复不触碰** |
| 用户覆盖 | **仅内部** `filesDir/rules/auto_overrides.ini` | 是 | Dart 写文件，Rust 解释并返回生效值；外部目录无覆盖文件 |
| 订阅包 + 订阅元数据 | 内部 `filesDir/rules/subscriptions/<sha256(utf8(id))>.json` 单文件包装 | 是 | 不双写 index/meta；列表扫描目录读取 |
| 生效视图（目录/覆盖/订阅合并） | Rust 计算经 FRB `rule_catalog` 返回 | 是 | Dart 不自行合并默认值、不解析覆盖文件做真值 |
| 动态白名单快照 | 内部 `filesDir/rules/watched_snapshot.txt`（版本化纯文本，Rust 唯一写方） | 派生缓存 | Java `WatchedPackages` 只读；随 `rules/` 排除出系统备份；删除/损坏可重建 |
| 自动记账应用开关/暂停等 | 既有 `configs`/`auto_prefs.xml` | 是 | 不改；应用关闭与场景覆盖独立 |

用户可见文案集中：Rust 侧 `crates/rstar-core/src/i18n.rs`、Flutter 侧 `app/lib/src/l10n.dart`、Android 侧 `res/values{,-en}/strings.xml`。Rust 目录/导出不写硬编码中文，场景名用 `name_key`，中文名只在 l10n。

### 3. 规则目录（`rstar-autoparse::catalog`）与显式场景

#### 3.1 canonical 事实与活跃采集分离

> 修订注记（ADR-0106）：本节的 `set_auto_settings_on`/`set_auto_app_enabled_on` 5 项过滤与 `AutoConfig::app_disabled` 5 项禁用约定已被 [ADR-0106](ADR-0106-auto-disabled-apps-universal-switch.md) 部分取代（含 `set_auto_settings_on` 不再按活跃 5 项过滤/拒绝非活跃 canonical key）；`auto_apps()` 5 项、`ACTIVE_WATCHED_APPS` 5 项、`catalog::watched_app_key_for_pkg` 与 10 个 canonical 事实保持不变。`auto.rs::app_key_for_pkg` 现为本地遍历 `AUTO_APPS` 5 项循环（非委托 `watched_app_key_for_pkg`）。

新建 `crates/rstar-autoparse/src/catalog.rs`（纯数据、零 IO、零用户文案）：

- `CANONICAL_APPS: &[AppSpec]`：只描述规则/包名事实。`AppSpec { key, packages, probe_packages, override_keys }`；`PackageSpec::{Exact, Prefix}`（前缀以 `.` 结尾）。全表含规则支持的 10 个应用：`alipay`、`wechat`、`jd`、`taobao`、`meituan` + `pdd`、`dcep`、`unionpay`、`douyin`、`mybank`。`AppSpec` 不带 `watched` 字段。
  - 包表：alipay `com.eg.android.AlipayGphone`；wechat `com.tencent.mm`；jd `com.jingdong.app.mall`/`com.jd.jrapp`/`com.jd.waimai`；taobao `com.taobao.taobao`/`com.tmall.wireless`；meituan 运行时前缀 `com.sankuai.` + 精确 `com.dianping.v1`，probe 4 包（`com.sankuai.meituan`、`com.sankuai.meituan.takeoutnew`、`com.dianping.v1`、`com.sankuai.youxuan`），`override_keys = ["com.sankuai.", "com.dianping.v1"]`；douyin 前缀 `com.ss.android.ugc`；pdd `com.xunmeng.pinduoduo`；dcep `cn.gov.pbc.dcep`；unionpay `com.unionpay`；mybank `com.mybank.android.phone`（引擎复用支付宝分支）。
- 活跃采集集合照搬现状、不从全表推导：
  - `ACTIVE_WATCHED_APPS` = `alipay`、`wechat`、`jd`、`taobao`、`meituan` 5 组（与既有 `AUTO_APPS` 逐项相等）；`catalog::active_watched_packages()` 展开为包/前缀列表。
  - `BUILTIN_OCR_PACKAGES = &["com.tencent.mm", "com.eg.android.AlipayGphone"]`（与既有 OCR 前台白名单一致，由测试锁定）。
- 两套查询函数语义不得混用：
  - 全量（规则事实）`catalog::app_key_for_pkg(pkg) -> Option<&'static str>`：查 `CANONICAL_APPS`（精确优先、前缀最长匹配），10 个应用均可返回 `Some`；供场景映射、订阅归属、覆盖展示、诊断等使用。
  - 活跃（watched）`catalog::watched_app_key_for_pkg(pkg) -> Option<&'static str>` / `catalog::is_watched_pkg(pkg) -> bool`：只查 `ACTIVE_WATCHED_APPS`；pdd/dcep/unionpay/douyin/mybank 一律 `None/false`。
- bridge `auto.rs`：`AUTO_APPS` 保持现有 5 项（内容/类型不变）；`auto.rs::app_key_for_pkg` 保持既有语义，**只委托 `catalog::watched_app_key_for_pkg`**；`nativeIsWatchedPackage`、`auto_apps`/`set_auto_settings`/`set_auto_app_enabled` 继续只认 5 个活跃应用。不得把活跃判断委托给 canonical 全表。
- 方式命名：`RuleMode { A11y, Notice, Ocr }`，`as_str()` 返回 `"a11y"|"notice"|"ocr"`；`Channel::as_str()` 保持既有 `"a11y"|"notify"|"ocr"`（跨通道去重键不迁移），以 `From<Channel> for RuleMode` 显式映射 `Notification -> Notice`。

#### 3.2 显式场景（`SceneId`）与目录

- `ParseOutcome` 新增稳定字段 `scene_id: SceneId`（`SceneId::Unknown` 表示无场景/忽略页），`OcrParsed` 增 `scene_id`；解析分支直接产出或由规则常量声明，**不由 `PageKind` 反推**。**不得**从 activity 类名/通知标题猜中文名。
- `SCENES: &[SceneSpec]`：`SceneSpec { id, app_key, name_key, modes, rules }`；`RuleMeta { rule_id, mode, version, source_rule_index }`；`name_key` 是 l10n 键（如 `autoSceneWechatPaySuccess`），Rust 不写中文文案。scene_id 规则：`<canonical_app_key>.<scene>`，字符集 `[A-Za-z0-9_.:-]`、长度 ≤128，内置与订阅共享同一命名空间。
- 内置场景映射冻结如下（「活跃采集」列由活跃集合计算，非 canonical 属性）。

**微信 `wechat`（`com.tencent.mm`，活跃采集=true；a11y/notice/ocr）**

| scene_id | 中文名（l10n 语义） | a11y 分支 | notice | ocr 规则 |
|---|---|---|---|---|
| `wechat.pay_success` | 支付成功 | 普通 `is_bill_page`，排除红包/群收款/转账/零钱 | 支出方向（微信支付/凭证标题） | `wechat.ocr.pay_detail`、`wechat.ocr.pay_detail_en` |
| `wechat.receive` | 收款到账 | `is_receive_page`、`PaylistAAUI`、群收款标题 | 收入方向（微信收款助手/支付凭证） | `wechat.ocr.receive_detail_en` |
| `wechat.red_packet_receive` | 收红包 | `classify_red_packet` Receive | — | — |
| `wechat.red_packet_send` | 发红包 | `classify_red_packet` Send（不再折叠为 PaySuccess） | — | — |
| `wechat.transfer` | 转账与提现 | `activity_kind` Remittance*/WalletBalanceResultUI/WalletLqtSaveFetchFinishUI、`is_lqt_save_*`、`is_cash_out_page` | — | — |
| `wechat.bill_detail` | 账单详情 | `is_bill_detail` | — | `wechat.ocr.bill_detail` |
| `wechat.merchant_transfer` | 商家转账 | —（仅截图） | — | `wechat.ocr.merchant_transfer` |

微信非场景：聊天/LauncherUI/WebView 无单号的「支付成功」文本不产出草稿 → `SceneId::Unknown`。

**支付宝 `alipay`（`com.eg.android.AlipayGphone`，活跃采集=true；a11y/notice/ocr）**

| scene_id | 中文名 | a11y 分支 | notice | ocr 规则 |
|---|---|---|---|---|
| `alipay.pay_success` | 支付成功 | `is_nfc_page`、`is_bill_page` 默认 | 支出（支付成功/付款成功/交易提醒·的支出/支付宝+方向） | — |
| `alipay.transfer` | 转账与提现 | `is_bill_page` 且命中还款信用卡/还款金额，或提现成功/转出中 | — | — |
| `alipay.bill_detail` | 账单详情 | `is_detail_page` | — | — |
| `alipay.receive` | 收款到账 | — | 收入（交易提醒·的收入/支付宝+收款词） | — |
| `alipay.ocr_detail` | 账单详情 / 支付成功（截图） | —（仅截图；规则本身同时认「账单详情」与「支付成功」） | — | `alipay.ocr.bill_detail` |

**其他 canonical 应用（按真实分支；方式能力如实标注）**

| app key | 包（canonical） | 活跃采集 | 场景表（scene_id：方式） |
|---|---|---|---|
| `jd` | `com.jingdong.app.mall`、`com.jd.jrapp`、`com.jd.waimai` | true | `jd.pay_success`：a11y + notice(支出)，无 OCR；`jd.bill_detail`：a11y；`jd.receive`：notice(收入) |
| `meituan` | 前缀 `com.sankuai.`、精确 `com.dianping.v1`；probe 4 包 | true | `meituan.bill_detail`：a11y（含支付成功/详情；`com.sankuai.youxuan` 同样走 a11y）+ notice(支出，仅 `com.sankuai.meituan`/`com.sankuai.meituan.takeoutnew`/`com.dianping.v1` 可命中；**`com.sankuai.youxuan` 不支持 notice，通知被既有闸门拒绝**)、无 OCR；`meituan.receive`：notice(收入，同样不含 youxuan) |
| `taobao` | `com.taobao.taobao`、`com.tmall.wireless` | true | `taobao.pay_success`：a11y；**无 notice**（既有 `notification_allowed` 不认淘宝）；无 OCR |
| `douyin` | 前缀 `com.ss.android.ugc` | false | `douyin.pay_success`、`douyin.bill_detail`：a11y；`douyin.receive`：notice(收入；闸门接受抖音标题) |
| `pdd` | `com.xunmeng.pinduoduo` | false | `pdd.bill_detail`：a11y；notice 明确 false |
| `dcep` | `cn.gov.pbc.dcep` | false | `dcep.pay_success`、`dcep.bill_detail`：a11y |
| `unionpay` | `com.unionpay` | false | `unionpay.pay_success`、`unionpay.bill_detail`：a11y |
| `mybank` | `com.mybank.android.phone` | false | `mybank.pay_success`、`mybank.transfer`、`mybank.bill_detail`：a11y；无 notice/OCR |

- 通知映射：`parse_notification` 按 `package + direction`（现有模板闸门）产出上表场景；不改变通知词表/拒绝词，只把选中的 scene 写入 `ParseOutcome.scene_id`；`texts` 空/方向不识别/拒词命中 → `Unknown`。
- 版本约束：内置 a11y/notice 无版本校验；OCR 沿用 6 条规则（5 条微信 `version_prefix: Some("8.0.")` + 1 条支付宝无约束）。`ignore_version` 对 OCR 生效：跳过前缀检查且不置 `version_unknown`；空版本本就跳过版本前缀检查，`version_unknown` 只在目标版本为空且未忽略版本时由 OCR 置位。`RuleAppDto.has_version_constraints` 仅当任一候选规则 `kind != "none"` 时为 true（当前内置仅微信）；详情页仅在 true 时渲染忽略版本卡，副标题如实写「规则适配 <约束>，当前 <版本>」（约束摘要 `8.0.` 显示为 `8.0.*`；版本未知写「当前版本未知」，不得写「未知版本也尝试识别」）。
- 目录完整性测试：每个 `SceneSpec.name_key` 非空唯一；`modes` 非空；`rules[]` 存在；全部分支可命中且不落两个 scene；非活跃包也在目录并断言 `auto::app_key_for_pkg` None、`nativeIsWatchedPackage` false、`auto_apps_on` 仍为 5；`com.sankuai.youxuan` a11y 命中 `meituan.bill_detail`、notice 被闸门拒绝。

#### 3.3 引擎消费、结果码与诊断

- 纯引擎接口（旧签名保持）：
  - `rstar-autoparse::overrides::Overrides`：纯数据无 IO；提供 `ignore_version(pkg) -> bool`、`scene_enabled(pkg, scene_id) -> bool`、`mode_enabled(pkg, scene_id, RuleMode) -> bool`（按运行时 `pkg`，不先归 canonical key）。
  - a11y：`RuleCandidates<'a> { builtin: Option<&'a Ruleset>, subscriptions: &'a [V1RulePack] }`；`parse_candidates_with_overrides(input: PageInput<'_>, candidates: &RuleCandidates<'_>, overrides: &Overrides) -> ParseOutcome`。`RuleCandidates.builtin` 只承载 a11y 内置 `Ruleset`。`parse_with_overrides` 保留为 `RuleCandidates { builtin: Some(rules), subscriptions: &[] }` 薄封装；`parse_with_rules(input, &rules)` 保持签名等价空覆盖，旧测试原样通过；`parse(input)` 用 `Ruleset::builtin()`。
  - 通知：`parse_notification_candidates_with_overrides(package: &str, texts: &[String], now_ms: TimestampMs, hour: u32, candidates: &RuleCandidates<'_>, overrides: &Overrides) -> ParseOutcome`（内置通知词表/`notification_allowed` 闸门仍由函数内部提供，`builtin` 传 `None`）；`parse_notification_with_overrides(...)` 为 `subscriptions=&[]` 薄封装；`parse_notification(package, texts, now_ms, hour)` 保持旧签名。
  - OCR：`OcrCandidates<'a> { builtin: &'static [OcrRule], subscriptions: &'a [V1RulePack] }`（`OcrCandidates::builtin_only()` 取 `&OCR_RULES`）；`parse_ocr_candidates_with_overrides(input: &OcrInput<'_>, candidates: &OcrCandidates<'_>, overrides: &Overrides) -> OcrOutcome`；`parse_ocr_with_overrides(input, &overrides)` 为 `builtin = &OCR_RULES, subscriptions = &[]` 薄封装；`parse_ocr(input)` 保持旧签名与行为。
  - `Ruleset` **不新增字段**，字段布局与既有测试字面量保持不变；订阅数据只经 `V1RulePack` 传递（定义在 `crates/rstar-autoparse/src/v1rules.rs`）。
  - `ParseOutcome` 新字段 `scene_id: SceneId`、`blocked: Option<RuleBlock>`（`SceneDisabled`/`ModeDisabled`），阻断时清空 `draft` 但保留 `scene_id` 供诊断；同步所有构造点与旧测试字面量。
  - OCR 新错误变体 `OcrParseError::SceneDisabled | ModeDisabled`：`name()` 返回稳定 snake_case `"scene_disabled"` / `"mode_disabled"`，`parse_error_code` 映射到 `OCR_NOT_RECOGNIZED`，不新增 OCR 码；`Display`/Debug 只输出该名字；包不受支持仍是 `UnsupportedPackage`；忽略版本后无规则命中仍按现有 `NoRule`/`FailedPage`。
- 优先级：用户覆盖 > 订阅 > 内置；多订阅按 `importedAtMs` 升序（相等按 `pack.id` 字典序升序）；同一订阅按声明顺序；同包/同方式多条规则按上述顺序依次尝试，命中即止（阻断判定一致）。
- JNI 入口接线（冻结）：
  - `nativeOnEvent`：`load_rules` 后独立 `load_overrides(&dir)`；调 `parse_candidates_with_overrides(input, &RuleCandidates { builtin: Some(&rules), subscriptions: &packs }, &overrides)`；`outcome.blocked` 时写节流诊断（每 `(channel,pkg,scene,reason)` 60 秒最多一行）`auto_block channel=a11y pkg=… scene=… reason=scene_disabled|mode_disabled result=4`，返回既有 **`RESULT_DISABLED(4)`**（不返回 0，避免 `AutoEventPipeline` 对支付宝做无效缓冲重试）；其余未识别/缺草稿仍返回 0。
  - `nativeOnNotification`：**先取 `service_files_dir`，再加载覆盖，再解析**；目录缺失/不可用 → 写脱敏诊断 `auto_notice stage=files_dir pkg=<pkg> result=0 reason=StorageError` 并直接返回 `RESULT_NOT_RECOGNIZED(0)`（不加载覆盖、不解析、不写库）；目录可用后独立 `load_overrides(&dir)`，调 `parse_notification_candidates_with_overrides(pkg, &texts, now_ms, hour, &RuleCandidates { builtin: None, subscriptions: &packs }, &overrides)`；阻断返回 `RESULT_DISABLED(4)` + 节流诊断 `channel=notice`；其余返回码与既有 `finish_store` 行为不变。
  - `nativeOnOcr`：**先取 `service_files_dir`，再加载覆盖，再解析**（优先级明确变化并接受）：目录失败一律写 `auto_ocr stage=files_dir pkg=<pkg> lines=<n> result=8 reason=StorageError` 并返回 `OCR_STORAGE_ERROR(8)`，即使页面无文字/不支持包也不再先返回 0/7/5；目录可用后从内部 `dir/rules/auto_overrides.ini` 加载覆盖，调 `parse_ocr_candidates_with_overrides(input, &OcrCandidates { builtin: &OCR_RULES, subscriptions: &packs }, &overrides)`；`Err(SceneDisabled|ModeDisabled)` 写脱敏诊断 `auto_ocr stage=parse pkg=<pkg> lines=<n> result=0 reason=scene_disabled|mode_disabled`（取 `error.name()`，无页面原文/订阅名），返回 `OCR_NOT_RECOGNIZED(0)`；成功路径 `store_ocr` 仍返回既有码 0–10。
  - 诊断只写稳定枚举/计数/包名短词/规则 id（经既有 `jni_diag_token` 净化）；不写页面原文、通知标题/正文、订阅名、完整 URL/token、路径。
  - `nativeRulesInfo` 保留 `extra={} categories={}`，末尾追加 `overrides={ok|warn|missing} scenes_off={n} modes_off={n}`（仅计数/状态）。
- 结果码契约：`auto_result.rs` 0–5 与 `ocr_result.rs` 0–10 数值一个不改、不新增；a11y/notice 场景/方式关闭用既有 `RESULT_DISABLED(4)`（语义「禁用」，可同步 `AutoResult.java` 注释为「总开关关闭/应用被禁用/场景或方式被用户关闭」）；OCR 阻断用既有 `OCR_NOT_RECOGNIZED(0)` + reason 枚举。应用级开关/总开关/暂停的既有门保持不变且更早返回；场景/方式关闭发生在解析层并阻止产出草稿。

### 4. 用户覆盖文件 `auto_overrides.ini`

- **路径**：固定内部 `filesDir/rules/auto_overrides.ini`（Rust `service_files_dir` = `getFilesDir()`；Dart `getApplicationSupportDirectory()` 即 Android filesDir）。外部目录不参与覆盖（外部只管 `auto_rules.ini`，保持 ADR-0058 语义），避免外部同名文件遮蔽内部覆盖。
- **格式（schema 1，UTF-8，`#` 整行注释）**：

```ini
[meta]
schema = 1

[app:com.tencent.mm]
ignore_version = 1

[scene:com.tencent.mm:wechat.pay_success]
enabled = 0
modes_off = notice, ocr

[scene:com.sankuai.:meituan.bill_detail]
enabled = 1
modes_off = a11y
```

- **键规则（唯一一套写法）**：只有 `[app:<pkg_spec>]`（键仅 `ignore_version = 0|1`）、`[scene:<pkg_spec>:<scene_id>]`（键 `enabled = 0|1`、`modes_off = a11y, notice, ocr`）与 `[meta]`（键仅 `schema`）。不支持 `[apps.*]`/`[scenes.*]` 等第二套写法或第二套查找优先级。
  - `<pkg_spec>` 是精确包名（**保留原大小写**）或规范前缀 spec（以 `.` 结尾，如 `com.sankuai.`），字符集 `[A-Za-z0-9_.-]+`；不做大小写折叠。`<scene_id>` 用目录稳定 id（大小写敏感，`[A-Za-z0-9_.:-]`，≤128）。
  - 只有段关键字（`app`/`scene`/`meta`）与键名（`schema`/`enabled`/`modes_off`/`ignore_version`）按 ASCII 小写比较；`<pkg_spec>`/`<scene_id>` 与值中的包名/scene id 原样保留；mode token trim+小写，只接受 `a11y`/`notice`/`ocr`。
  - 查询**完全按运行时包名 + scene_id 进行，不经过 canonical app_key 表**（不查 `alipay` 之类 key，不设 canonical key 段）。
  - **引擎查询顺序（唯一算法）**：① 先精确包名段：用运行时 `pkg` 原样查 `[app:<pkg>]` / `[scene:<pkg>:<scene_id>]`，命中即用；② 无精确段则查覆盖它的最长前缀段：在所有以 `.` 结尾且为 `pkg` 前缀的 `<pkg_spec>` 段中取最长者（前缀嵌套结果唯一）；③ 都没有用默认值（`enabled=1`、`modes_off=[]`、`ignore_version=false`）。例：`com.eg.android.AlipayGphone` 精确命中大写段；`com.sankuai.meituan.takeoutnew` 走 `[scene:com.sankuai.:…]`；同时存在精确段与更短前缀段时精确段优先。
  - 值：布尔只认 `0`/`1`；`modes_off` 为逗号分隔禁用列表（缺省空 = 全部声明方式允许）。用禁用列表而非启用快照：未来新增模式默认允许，已关闭的旧模式保持关闭。
  - 多包/前缀族写键：Dart 只按 `RuleAppDto.override_keys` 写段（微信/支付宝各 1 段；JD 3 个精确包；美团 `[app:com.sankuai.]` + `[app:com.dianping.v1]`；淘宝 2 个精确包；订阅应用写 `packageNames` 的精确包或前缀 spec）。应用级切换对全部 `override_keys` 写同一值；场景/方式切换对全部 key 写同一值；应用卡按「全部 key 生效才为 true」显示。`ignore_version` 混合手改时 app 级为 false 并带 `mixed_app_override` warning。
- **warning 与错误隔离口径（写死）**：
  - 任何不是 `meta`/`app:`/`scene:` 的段头（含旧 `[apps.*]`/`[scenes.*]`、未来新增但当前不认识的段类型）→ 忽略该段并记起始行 `(line, error_code=unknown_section)` warning。
  - 合法段内未知 key、坏值（非 `0`/`1`、未知 mode token、非法 `<pkg_spec>`/`<scene_id>`）→ 只忽略该行并记 `(line, error_code)` warning。
  - 语法合法且目标当前不在 catalog 的段（合法 `[app:<pkg_spec>]`/`[scene:<pkg_spec>:<scene_id>]`，含停用/删除订阅或未来沿用的合法目标）→ **静默 orphan 忽略，不记 warning**。
  - 重复段（同一规范化段头）→ 后段覆盖前段并记 `duplicate_section` warning；同段同名键重复 → 后值为准并记 `duplicate_key` warning（保证每 `<pkg_spec>` 至多一个生效段、最长前缀唯一）。
  - `[meta] schema` 非 1 → 整文件覆盖读取失败，回退默认（`overrides.loaded=false`）并记一行 warning；文件不存在/不可读 → 空覆盖（默认全开/忽略版本关、`loaded=false`）；坏行/坏段逐行隔离，**绝不**影响 `auto_rules.ini`/`Ruleset`，也不触发内置规则回退。
- **大小上限**：`auto_overrides.ini` ≤ **256 KiB**（UTF-8 字节）；Dart 写前预计超限则拒绝写入并保留旧文件、l10n 提示；Rust 读取与 `.rstar` 备份/恢复使用同一上限，超限按损坏/拒绝处理。
- **独立解析器与缓存**：新建 `crates/rstar-bridge/src/overrides.rs`（独立于 `rules.rs` 的 `parse_rules`）；`RULES` 与 `OVERRIDES` 两个缓存各自 path+mtime+len 指纹，覆盖缓存不读外部目录。`OverridesStatusDto { loaded, warning }` 的 warning 只含行号+错误码，不含原文。
- **Dart 写入与 orphan 保留**：`auto_rules_overrides_file.dart` 生成规范化 schema 1 文件，同目录临时文件 + `rename` 原子替换，失败保留旧文件；只写非默认值（`ignore_version=1`、`enabled=0`、非空 `modes_off`），其余省略；**原样保留所有不由当前 DTO 管理的合法 orphan 段与注释**（删除/停用订阅只删自身文件，不清 overrides；orphan 段保留，重新导入同名 scene 自动恢复）；对未知段类型/坏 key/坏行丢弃并在下次读回 `overrides.warning` 提示。写后调 `invalidate_rule_caches()` + `rule_catalog()` 读回；Dart 不解析覆盖文件推导生效值。
- **生效计算**：`enabled = 覆盖值(若存在) else true`；`mode.enabled = 声明该方式 && mode ∉ modes_off`（不可对未声明方式开）；`ignore_version` 按运行时包查询，只影响规则版本校验；关闭不删除规则，只阻止产出草稿。三路入口都从内部目录加载 `(Ruleset, Overrides)`。

### 5. 订阅存储、v1 格式与运行时

#### 5.1 严格 JSON、GKD 探针与 v1 扩展

- 零依赖 `rstar-autoparse::v1json`（严格 JSON 词法/语法）：拒绝注释、单引号、尾逗号、无引号键、NaN/Infinity、重复键；限制 ≤1 MiB、嵌套深度 ≤32、字符串/数组长度上限、数字仅整数/有限小数且版本号用整数解析；严格 UTF-8 由 Dart 读取/文件层保证。不引 serde/第三方库。
- 文件/链接导入探针顺序：
  1. **魔数**：前 1 MiB 读前检查 `file.length() <= 1 MiB`（读之前，超限 `file_too_large` 不读）；gzip `1F 8B` / zip `PK\x03\x04` → `zip_unsupported`。
  2. **有界预扫描（不构造完整对象、不 eval）**：单遍状态机**同时跳过双引号与单引号字符串及其转义**（反斜杠转义下一字符，含 `\\`、`\"`、`\'`、`\uXXXX`；换行未闭合按当前状态结束字符串/交严格解码判 `invalid_json`），只在字符串外识别：① GKD 结构特征（仅对象 key：出现 `globalGroups`，或同时出现 `groups` 与（`matches` 或 `action`），且字符串外顶层对象没有 `"schema"` 键）→ 先判 `gkd_unsupported`；② 否则 JSON5 语法特征（`//`/`/*` 注释、单引号字符串/键、无引号对象键、尾逗号）→ `json5_unsupported`；③ 其它进入严格解码。
  3. **严格解码**：`jsonDecode`（`dart:convert`），`FormatException` → `invalid_json`；顶层重复 key 用同一有界扫描器检测 → `invalid_json`。合法 HTTPS/`/*…*/` 字符串字段原样保留、不误判。
  4. 回归测试必须覆盖真实 `refs/subscription-template/dist/gkd.json5` 及注释/尾逗号变体 → `gkd_unsupported`；非 GKD JSON5（含单引号字符串内含 `globalGroups` 或 `groups`+`matches` 字样）→ `json5_unsupported`；纯坏 JSON → `invalid_json`；gzip/zip 魔数 → `zip_unsupported`。
- **v1 扩展场景元数据（冻结）**：顶层 `{schema:1, id, name, version, minEngine, updateUrl?, checkUpdateUrl?, author?, supportUri?, apps[]}`；`apps[]` 元素 `{packageNames[], name?, modes?, scenes[], rules[]}`；**`apps[].scenes[]` 元素 `{id, name?, nameEn?, aliases?}`**：
  - `id`：scene_id，字符集 `[A-Za-z0-9_.:-]`、≤128、同一订阅全局唯一；
  - `name`/`nameEn`：可选，≤100 字符、trim 首尾空白并去控制字符、不注入 HTML；
  - `aliases`：可选字符串数组，≤10 项、每项 ≤50 字符，与 `name` 同样 trim/去控制字符/按 Unicode code points 截断、空项丢弃；仅用于搜索/技术详情，不用于主显示。
  - **每条 `Rule` 必须有显式 `scene` 字段**（字符串），指向同一 App 的 `scenes[].id` 或内置既有 scene_id；缺失或指向未声明场景 → `invalid_scene`（不再用 `rule.id` 末段猜测）。未被任何规则引用的 scene id：字段校验通过后**忽略**（不进入 DTO/不展示/不建覆盖键/不报错）。`Rule.scene` 指向内置 scene_id 时并入内置场景（显示名取内置 l10n，不覆盖内置名）。
  - 规则结构 `Rule{id, name?, mode, scene, version, when, extract, emit, examples?}`；`id` 在同 App/包内唯一、字符集/长度受限；多规则同 scene 允许不同 rule id 且 mode/version 分别声明。`modes ⊆ {a11y, notice, ocr}`。`examples` 可选。
- **校验器（Dart 与 Rust 同规则双保险，Rust 加载不信任磁盘文件）**：`schema==1`；`id` 字符集 `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`；`name` 非空 ≤200；`version` 整数 ≥0；`minEngine` 整数且 `<= ENGINE_V1`（过高 `min_engine_too_new`）；`apps` 非空；`packageNames` 合法精确包名或前缀 spec；`apps[].scenes[]` 字段校验；App 内 `rules[].id` 唯一；`rule.scene` 必须解析；未实现特性（如 `names.regex`）返回 `unsupported_rule_feature` 并拒绝整包（不静默忽略）；`too_many_rules` 等长度上限见 §5.2。
- **`updateUrl`/`checkUpdateUrl` 校验口径**：导入/加载校验器只检查字段类型、字符串长度（≤2048）、无控制字符等基础项；**不因 `checkUpdateUrl` 为绝对 URL、协议相对 `//host` 或跨 host，也不因链接订阅包内 `updateUrl` 与 `sourceUrl` 异 host 或被省略而拒绝整包**；这些问题只在更新地址解析时判 `invalid_update_url`（仅内部诊断/测试稳定码，不直接显示给用户），链接/文件 check 无效则跳过检查回退全量，链接包内 `updateUrl` 异 host 则忽略并信息告警。仅文件订阅更新写盘时新包 `updateUrl` 非完整 `https://` 按 §5.4 拒绝写入。

#### 5.2 `V1RulePack` 与内置 v1 导出

新建 `crates/rstar-autoparse/src/v1rules.rs`（零依赖纯数据+求值器；`v1json` 产出 AST，`v1rules` 校验/编译并按候选求值）：

```rust
pub struct V1RulePack {
    pub schema: u32,            // == 1
    pub id: String,
    pub name: String,
    pub version: u32,
    pub min_engine: u32,
    pub apps: Vec<V1AppRule>,
}
pub struct V1AppRule {
    pub package_names: Vec<String>, // 精确包名或规范前缀 spec（以 '.' 结尾）
    pub name: Option<String>,
    pub scenes: Vec<V1Scene>,       // 仅保留被至少一条 rule 引用的 scene
    pub rules: Vec<V1Rule>,
}
pub struct V1Scene { pub id: String, pub name: Option<String>, pub name_en: Option<String>, pub aliases: Vec<String> }
pub struct V1Rule {
    pub id: String,
    pub name: Option<String>,
    pub mode: RuleMode,         // A11y | Notice | Ocr
    pub scene: String,          // scene_id
    pub version: V1VersionConstraint,
    pub when: V1When,
    pub extract: V1Extract,
    pub emit: V1Emit,
}
```

- 元数据归属：包顶层 `updateUrl`/`checkUpdateUrl`/`author`/`supportUri` **不放进 `V1RulePack`**（只做运行时求值/匹配）；原样保留在 wrapper 的 `pack` 原始 v1 JSON 中，由 Dart 在导入校验、来源展示与更新流程读取，更新写盘随 `pack` 一并保留；Rust 运行时忽略它们。
- `V1VersionConstraint`/`V1When`/`V1Extract`/`V1Emit` 为同模块编译后的纯数据枚举/结构体（`codes.min/max/any`、`excludeCodes`、`names.any/prefix`、文本全含/任一/排除、OCR pair 标签几何/阈值、字段绑定、expense/income/transfer 与金额/商户/订单号/账户/分类映射等）。
- 内置导出：`catalog::export_builtin_v1_json(name: &str, scene_texts: &[BuiltinSceneText<'_>]) -> String`，`BuiltinSceneText<'a> { scene_id, name, name_en, aliases }`；**包名与所有场景名由调用方传入，Rust 零硬编码中文/用户文案**（未提供某 scene 文本时以 `scene_id` 充当 `name`/`nameEn` 且 `aliases=[]`）。输出严格 v1 形状 `{schema:1, id:"rstar.builtin", name, version, minEngine, apps:[{packageNames,name,modes,scenes:[{id,name,nameEn,aliases}],rules:[{id,name,mode,scene,when,extract,emit}]}]}`；每条 rule 必带 `scene`，`apps[].scenes[]` 覆盖该 app 全部内置场景，OCR 6 条由 `OCR_RULES` 真实转换；a11y/notice 规则用 `when.engine="builtin"` + scene id 占位。**导出产物只是内置结构样例/接口契约，不是可消费订阅包**（订阅运行时不解析该产物）。测试锁定字段集合与 6 条 OCR id、用合成 ASCII 场景文本，不锁中文字面量。

#### 5.3 订阅 wrapper 存储（单一事实源）

- 目录 `filesDir/rules/subscriptions/`；单订阅单文件 `<sha256(utf8(id)).hex>.json`；严格 JSON、UTF-8，字段：

```json
{
  "storageVersion": 1,
  "enabled": true,
  "importedAtMs": 1760000000000,
  "updatedAtMs": 1760000000000,
  "sourceKind": "file",
  "sourceUrl": null,
  "sourceFileName": "rules.json",
  "updateBaseUrl": "https://example.com/rules.json",
  "displayName": "我的微信规则",
  "pack": {"schema": 1, "id": "example.pack", "name": "示例规则", "version": 1, "minEngine": 1, "updateUrl": "https://example.com/rules.json", "checkUpdateUrl": "https://example.com/check.json", "author": "Example Author", "supportUri": "https://example.com/support", "apps": []},
  "packSha256": "<hex>"
}
```

  示例仅示字段形状，实际必须是严格 JSON（无注释/尾逗号），`storageVersion=1`，`pack` 为完整校验通过的 v1 对象。`sourceKind ∈ "link"|"file"`；`sourceUrl` 仅 `link` 为非空完整 HTTPS URL（仅本机），`file` 为 `null`；`sourceFileName` 仅 `file` 为 basename（≤100、不含目录），`link` 为 `null`，更新时保留；`updateBaseUrl` 仅 `file` 在首次 host 确认后为完整 HTTPS 锚点 URL，首次确认前/`link` 为 `null`；`displayName` 可选（导入名称/改名后存在，≤40 Unicode code points，更新保留）；`packSha256` 为校验通过的 `pack` 原文 sha256。`pack` 必须原样保留可选顶层 `updateUrl`/`checkUpdateUrl`/`author`/`supportUri`，不得按白名单重写丢字段。
- **无 index/meta 第二份**：列表扫描目录读取每个 wrapper；只把匹配 `^[0-9a-f]{64}\.json$` 的普通文件当订阅；`watched_snapshot.txt`/临时/未知文件忽略且不删除。原子更新（写 `<hash>.json.tmp` → rename），写前校验/写后读回；任何字段冲突以该 wrapper 为准。
- **hash 冲突兜底**：写入前目标文件已存在且其 `pack.id` ≠ 新 `id`（或内容 sha 不符预期）→ `storage_conflict` 不覆盖；列表里损坏/非法订阅文件不删除，单独显示「文件损坏」可删除/重导。
- **排序**：按 `importedAtMs` 升序；相等按 `pack.id` 字典序升序；不做拖拽重排。
- **重复 id**：导入/链接时已存在同 `id` → 弹确认「已存在同一订阅（当前版本 N），是否用新文件更新？」；确认后要求新 `version` 严格大于本地版本（否则 `version_not_advanced`，不写入）；取消不改。不按 URL 去重。
- **重命名**：只写 wrapper `displayName`（≤40 code points，trim 非空），不改 `pack`/`version`；显示取 `displayName ?? pack.name`。
- **删除**：只删该订阅文件与内存/派生缓存；**不清 `auto_overrides.ini`**（orphan 段保留，重新导入同名 scene 自动恢复）；刷新 Rust 规则/白名单并升版快照。
- **限额（存储/导入/备份/恢复共用口径）**：订阅总数（含停用）≤ **64**；单 wrapper ≤ **2 MiB**（导入原始 pack 仍 ≤1 MiB；wrapper 序列化转义后允许到 2 MiB）；`auto_overrides.ini` ≤ **256 KiB**；受管规则总字节（override + 全部 wrapper）≤ **16 MiB**。超限时导入/更新写盘前拒绝（`too_many_subscriptions`/`rules_storage_limit`/`file_too_large`），保留旧状态；备份/恢复同口径（§7.3）。
- **网络与隐私**：仅 `dart:io HttpClient`（不用网络框架）；用户触发才请求；超时连接 10s、整体 20s；重定向 ≤3 次且逐跳校验仍为 `https:`；响应 ≤1 MiB（先看 `content-length` 再流式计数）；`Content-Type` 不严格校验；`Content-Encoding` 接受 identity/gzip（HttpClient autoUncompress；未知报错）；严格 UTF-8（`allowMalformed:false`）；不把完整 URL/token 写日志/错误/文案；卡片只显示 host 与脱敏 URL（scheme+host+path，query/fragment 以 `…` 隐藏，path 中 ≥16 位高熵/疑似签名 token 长段打码，仅可复制脱敏 URL）；不向第三方上报订阅内容。
- **隐私与来源展示**：`supportUri` 若包内存在，仅 `https://` 可点，其它仅显示文本、截断不解析；文件来源显示「本地文件（<basename>）」，不显示真实路径；不自动打开链接。

#### 5.4 导入与更新流程

- **文件导入**：`PlatformChannel.pickFile()` 已复制到 cache（≤512 MB，原文件不动）；读前检查 `File.length() <= 1 MiB`；流式读取并严格 UTF-8 解码（去 BOM，失败 `invalid_utf8`）；清理该次 cache 副本；走 §5.1 校验；通过后弹**导入确认 sheet**：名称可编辑（默认包内 `name`，≤40 字符，留空回退包内名）+ 只读摘要（版本、应用数/规则数、原文件名 basename、来源「文件导入」）+ [取消][导入]；确认写 wrapper（`sourceKind="file"`、`sourceUrl=null`、`sourceFileName=<basename 截断>`、`updateBaseUrl=null`，`displayName` 仅非空且异于默认时存）；取消清理 cache 副本、无副作用。
- **链接导入**：sheet 含名称（可选，≤40 code points）+ 订阅链接（必填，仅 `https://`；trim；拒绝 `http://`/`file://`/`content://`/无 scheme/空白控制字符/>2048）；用户点「导入」才发起请求（不后台预取）；校验通过后新 `id` 直接写 wrapper（`sourceKind="link"`、`sourceUrl` 存完整 URL 仅本机、`sourceFileName=null`、`updateBaseUrl=null`）；同 `id` 走重复 id 确认与版本前进要求。仅 HTTPS（Android 默认禁明文）。
- **导入成功统一动作**：关闭 sheet/收起键盘 → **自动切回「应用」页签（index 0）** → 刷新规则目录、已装列表与场景数据 → SnackBar 提示「已导入」。失败留 sheet 内；取消不切页、不写文件。
- **更新基准按来源固定切分**：
  - **链接订阅 `sourceKind=link`**：更新基准**永远是本地 wrapper 的 `sourceUrl`**（唯一事实源，不落盘包内 `updateUrl` 为基准）。包内 `updateUrl` 仅信息/校验：绝不因其为绝对 URL 或异 host 而拒绝更新；若存在且 host 与 `sourceUrl` 不同，忽略并记信息级 warning `updateUrl_host_ignored`（不含 URL），继续用 `sourceUrl`。`checkUpdateUrl`（若有）相对 `sourceUrl` 解析，结果必须 `https://` 且 host 与 `sourceUrl` 相同（端口缺省/443 归一）；绝对 URL、`//host/...` 或 host 不同 → 视为无效（内部 `invalid_update_url`，不请求），不影响更新，跳过检查直接回退全量。
  - **文件订阅 `sourceKind=file`**：更新基准 = wrapper 锚点 `updateBaseUrl`。首次（锚点为 null）：现有包内 `updateUrl` 必须为完整 `https://`；先弹确认显示目标 host 与「该订阅由文件导入，更新地址来自规则包，是否继续？」，确认后写入 `updateBaseUrl` 锚点并发请求；取消不发请求不写锚点；包内无 `updateUrl` → 菜单不出现「检查更新」。已有锚点：检查/全量只用 `updateBaseUrl`；`checkUpdateUrl` 相对锚点解析且须 `https://` 且同 host，绝对/`//host`/异 host → `invalid_update_url` 跳过检查回退全量。**更新包内 `updateUrl` 换 host 必须重新确认**：新包 `updateUrl` 为完整 `https://` 但 host 与现有锚点不同 → 写盘前重新确认；确认则作为新锚点写入并落新包；取消保留旧订阅与旧锚点、不写新包；新包 `updateUrl` 存在但非法（非 `https://`/非完整 URL）→ 新包校验失败 `invalid_update_url` 不写入；同 host 路径变化更新后同步锚点（无需再确认）；新包无 `updateUrl` 保留旧锚点。
  - 无可用更新地址时溢出菜单不出现「检查更新」（不置灰、不写占位）；外部替换 wrapper 使无锚点且 `updateUrl` 缺失/非法 → 菜单隐藏并显示「订阅包更新地址无效，可重新导入」；已有锚点时菜单仍按锚点可用。
  - **检查更新**：GET 检查地址（同 §5.3 网络限制）；失败/超时/非 2xx/非法/顶层 id 不一致/字段缺失 → 记录原因并回退全量；成功且 id 一致且 `version <= 本地` → 「已是最新」结束；`version > 本地` → 全量。
  - **全量拉取**：链接 GET `sourceUrl`，文件 GET 锚点 `updateBaseUrl`；按 §5.1 校验；要求 `id == 本地 id`（否则 `id_mismatch` 不写入）；`version` 严格大于本地（否则 `version_not_advanced`）；失败保留旧包旧锚点。只有全量失败才向用户报错。
  - **落盘**：保留既有 `enabled`/`displayName`/`sourceUrl`/`sourceKind`/`importedAtMs`/`sourceFileName`；`updateBaseUrl` 按上述；更新 `pack`/`version`/`updatedAtMs`/`packSha256`，原子替换；刷新 Rust 缓存与快照；已有覆盖保留（消失的 scene 变合法 orphan）。不自动后台重试/轮询。

#### 5.5 场景显示名与别名

- 内置场景显示名：`SceneSpec.name_key` → Dart `auto_scene_names.dart` 映射 `RstarStrings`/l10n（zh/en 双份）；Rust 不放中文。
- 订阅场景：`apps[].scenes[]` 的 `name`/`nameEn`/`aliases` 写入 `RuleSceneDto`（数据不是代码文案，纯文本展示，不解析 HTML）。
- **显示名回退链（按当前 locale，写死）**：内置场景（`name_key` 非空且命中 l10n）→ 当前 locale 对应 l10n 名（同一 scene_id 合并内置时以 l10n 为准）；否则订阅场景：当前语言中文（`zh*`）→ `name`（trim/去控制字符后非空）→ `nameEn` → `scene_id`；非中文 locale → `nameEn` → `name` → `scene_id`；每级为空/全控制字符跳下一级，最终回退 `scene_id` 原文。不从 activity/通知标题猜中文名，不把 `rule.name` 当场景名。`aliases` 仅搜索/技术详情；`scene_id` 是不翻译的稳定键。

#### 5.6 FRB DTO 与新 API（公共边界）

```rust
pub enum RuleModeDto { A11y, Notice, Ocr }
pub struct RuleVersionDto {
    pub rule_id: String,
    pub mode: RuleModeDto,
    pub kind: String,        // "prefix" | "none" | "codes" | "names" | ...
    pub prefix: Option<String>,
    pub summary_key: String, // 供 UI 选 l10n 模板，不拼中文
    pub summary_arg: Option<String>,
}
pub struct RuleModeStateDto { pub mode: RuleModeDto, pub enabled: bool }
pub struct RuleSceneDto {
    pub id: String,
    pub name_key: Option<String>,   // 内置场景 -> l10n key；订阅场景 None
    pub name: Option<String>,       // 订阅 v1 apps[].scenes[].name（仅展示）
    pub name_en: Option<String>,    // 订阅 v1 apps[].scenes[].nameEn
    pub aliases: Vec<String>,       // 订阅 v1 apps[].scenes[].aliases（搜索/技术详情）
    pub enabled: bool,              // 生效值
    pub modes: Vec<RuleModeStateDto>, // 仅声明的方式
    pub versions: Vec<RuleVersionDto>, // 所有候选规则逐条列出（无约束 kind="none"）
    pub source: String,             // "builtin" | "subscription:<public id>"
}
pub struct RuleAppDto {
    pub key: String,                // canonical key 或订阅应用稳定 key "sub:<pack_id>:<app_index>"
    pub packages: Vec<String>,      // 运行匹配模式（前缀以 '.' 结尾），仅展示/诊断
    pub probe_packages: Vec<String>,
    pub override_keys: Vec<String>, // 覆盖写入键：精确包名或前缀 spec
    pub watched: bool,              // 只表示 a11y watch 集合成员；不是 UI 可见性
    pub visible_in_app_tab: bool,   // 冻结可见性（见下）
    pub active_modes: Vec<RuleModeDto>, // 信息字段：当前生效模式并集，可为空；不用于 UI 可见性过滤
    pub has_version_constraints: bool, // 任一候选规则 kind != "none"；决定详情页是否渲染忽略版本卡
    pub ignore_version: bool,       // 生效值：override_keys 全部解析为 true 才为 true
    pub builtin: bool,
    pub subscription_id: Option<String>,
    pub display_name: Option<String>, // 订阅包内名称；内置 None -> Dart l10n
    pub scenes: Vec<RuleSceneDto>,
}
pub struct OverridesStatusDto { pub loaded: bool, pub warning: Option<String> } // warning 仅行号+错误码
pub struct RuleCatalogDto { pub schema_version: u32, pub apps: Vec<RuleAppDto>, pub overrides: OverridesStatusDto }
```

- 新 FRB API：`rule_catalog() -> RuleCatalogDto`（读取目录+覆盖+订阅计算生效值；无订阅时仅内置）；`invalidate_rule_caches()`（Dart 写完覆盖文件后调用，清规则/覆盖/快照派生缓存；**同一函数内统一重算 `watch`/`notice`/`ocr` 三类集合**，按内容变化必要时升版并原子写快照，再调 `rule_catalog()` 读回）；`reload_subscriptions() -> Result<SubscriptionsReloadDto, String>`（重扫订阅 wrapper、重校验 v1、按启用状态重算三类集合、按 §6 内容变化才升版/重写快照；渲染错误仅稳定错误码+文件内序号/行号，不含 URL/路径/正文）。不新增 SQL；Dart 不直接读写 Rust 内部对象。

```rust
pub struct SubscriptionsReloadDto {
    pub snapshot_version: u64,
    pub pack_count: u32,
    pub watch: Vec<String>,   // 运行匹配模式（前缀以 '.' 结尾）
    pub notice: Vec<String>,
    pub ocr: Vec<String>,
    pub warnings: Vec<String>, // 仅稳定错误码+文件内序号/行号，不含 URL/路径/正文
}
pub fn reload_subscriptions() -> Result<SubscriptionsReloadDto, String>;
```

- **`RuleAppDto.visible_in_app_tab` 冻结定义**：属于**内置活跃应用**（`ACTIVE_WATCHED_APPS` 5 个：alipay/wechat/jd/taobao/meituan；非活跃 canonical pdd/dcep/unionpay/douyin/mybank 为 false）**或**属于**已启用且校验通过的订阅**的 `pack.apps[]` 中声明**至少 1 条规则**的 AppRule（`rules[]` 非空）；**不看 `active_modes`/`watch`/`notice`/`ocr` 是否为空**。停用/删除/损坏订阅后为 false，应用页签行消失（不灰显残留）。仅 notice、仅 ocr、以及所有场景/方式被覆盖关闭（`active_modes=[]`）的启用订阅应用都可见、可进详情配置或重新开启。
- **`active_modes`**：仅信息字段 = 当前生效模式并集（`watch(a11y)/notice/ocr`，可为空）；无订阅时初始值：alipay/wechat `[A11y, Notice, Ocr]`、jd `[A11y, Notice]`、taobao `[A11y]`、meituan `[A11y, Notice]`、非活跃 canonical `[]`。**`watched`** 只表示 a11y `watch` 集合成员（存在生效 a11y 规则/内置活跃），不用于可见性过滤。
- 订阅应用 key：**一个订阅 `AppRule` 一个 key**，`key = "sub:<pack_id>:<app_index>"`（`app_index` 为 `pack.apps[]` 0-based 下标，同一订阅内稳定，与 `matchInstalledApps` 候选 key 逐字一致），不按包拆行；跨订阅同包各自独立 key/展示。
- 应用页签只展示 `visible_in_app_tab=true` 的应用；`rule_catalog` 的 app 级 `ignore_version` 仅在 `override_keys` 全部解析为 true 时为 true；无覆盖时所有场景 `enabled=true`、所有声明方式 `enabled=true`、`ignore_version=false`（升级默认与旧行为一致）。

#### 5.7 已装应用匹配（Q3=A）与排序

- 包名为主：`matchInstalledApps(List<Map> apps, bool forceRefresh)`（原生 `PlatformChannel` 新方法），`apps: [{key, name, probePackages}]`（`name` 由 Dart 按当前 locale l10n 生成，原生不写文案）；返回 `{order:[key...], apps:[{key, installed, versionName?, versionCode?}]}` 或 `{error: "installed_apps_failed"}`。`versionName/versionCode` 取首个已安装 probe 包的 `PackageInfo`。
- 候选 = **所有 `visible_in_app_tab=true` 的应用**（内置活跃 5 个 + 已启用订阅中声明 ≥1 条规则的 AppRule，**与 `active_modes`/`watch`/`notice`/`ocr` 是否为空无关**）；一个 AppRule 无论多少 `packageNames` 只生成一个候选/一行应用；`probePackages` 取该 AppRule 全部精确 `packageNames` 去重（前缀 spec 无法直接探测，跳过；只有前缀包时显示未检测）；候选总数 ≤50（按 app key 去重后计数，超出按 key 字典序取前 50 并记 warning，不静默截断）。
- 原生实现：后台线程 `packageManager.getPackageInfo(pkg, 0)`（可见包查询，不可见/未装抛 `NameNotFoundException` → 视为未检测，不崩）；结果经 `runOnUiThread` 回主线程；排序用 `Collator.getInstance(Locale.getDefault())`（每次调用新建 collator），已装组与未检测组用同一 Collator 按 `name` 排序，Collator 相等以 `key` 作确定性 tie-break（Dart 只做最终稳定保序）；缓存 TTL 30 秒，key 为请求候选集合签名，`onResume`/下拉刷新/重新进入传 `forceRefresh=true`，`onDestroy` 清缓存与回调，同帧重复调用合并；异常返回错误码，Dart 显示「无法检测安装状态，请重试」横幅、列表仍按未检测分组（不伪造已安装）。
- `AndroidManifest.xml` `<queries>` **仅**追加 `<intent><action android:name="android.intent.action.MAIN"/><category android:name="android.intent.category.LAUNCHER"/></intent>`；**不申请 `QUERY_ALL_PACKAGES`、不新增包可见性权限**。未检测组固定提示「未检测到安装可能未授权可见」；未检测应用仍可进入详情查看/编辑（覆盖按 `override_keys` 逐包保存，安装后立即生效）。包名大小写敏感比较（与覆盖文件一致）。

### 6. 动态采集白名单冻结协议

> 本节为 Rust/Java/恢复/回滚共用的唯一协议；其他章节引用本节。

#### 6.1 三类集合（Rust `rstar-bridge::subscription` 中 `WatchedState` 唯一计算）

值均为精确包名或规范前缀 spec，保持大小写；三集独立计算、互不自动扩张；不把 canonical 全表（pdd/dcep/unionpay/douyin/mybank）默认算进任何集合；`active_modes`/`visible_in_app_tab` 是独立信息字段，不影响三集定义。

- `watch` = 内置活跃包（`catalog::active_watched_packages()`，即 `AUTO_APPS` 5 组展开）∪ 启用订阅中包含**至少一条生效 a11y 规则**的包（该规则所在 scene `enabled` 且 `a11y` 未被 `modes_off`；仅有 notice/ocr 规则的订阅包不进 `watch`；a11y 规则版本不满足时仍按包放行、解析层判 `version_mismatch`）。
- `notice` = 内置通知可放行包（微信、支付宝、JD 3 包、美团 3 包 `com.sankuai.meituan`/`com.sankuai.meituan.takeoutnew`/`com.dianping.v1`；**不含淘宝与 `com.sankuai.youxuan`**）∪ 启用订阅中包含**至少一条生效 notice 规则**的包（对应 scene `enabled` 且 `notice` 未被 `modes_off`）。
- `ocr` = `catalog::BUILTIN_OCR_PACKAGES`（微信、支付宝）∪ 启用订阅中包含至少一条生效 ocr 规则的包（scene `enabled` 且 `ocr` 未被 `modes_off`）。
- 只有 notice 规则的订阅包不进 `watch`/`ocr`；只有 ocr 规则的不进 `watch`/`notice`；只有 a11y 规则的不进 `notice`/`ocr`。

#### 6.2 版本化快照文件（唯一对 Java 的接口）

Rust 原子写 `filesDir/rules/watched_snapshot.txt`（同目录临时文件 + fsync + rename + 父目录 fsync；纯 UTF-8 文本，非 JSON/非订阅包）：

```text
schema=1
version=7
watch=com.tencent.mm
watch=com.sankuai.
notice=com.tencent.mm
ocr=com.tencent.mm
```

- 行格式固定：必含一行 `schema=1`；一行 `version=<u64 十进制>`；`watch=`/`notice=`/`ocr=` 每行一个值（原样保留大小写/末尾 `.` 前缀 spec；不允许空值/控制字符/换行；同一集合多行去重）。未知行忽略；坏行/缺 `schema=1`/坏 version/缺 version → 整个快照视为损坏按失败回退，不部分信任。
- `version` 为递增 u64：正常刷新（订阅/覆盖变更）读取旧快照 version，**仅当三类集合内容变化**才 +1 并原子落盘，内容不变不重写、不改内存 version；**恢复/回滚后的强制重建**即使内容相同也令 `version = last_valid_version + 1`（`last_valid_version` = 失效前最近一次成功写盘的有效 version，失效置位不清零；不得把高位置 1 的失效/`invalid_seq` 值作输入；无旧有效 version 取 1）。写盘成功后才同时更新 Rust 内存 `version` 与 `last_valid_version`；失败保持旧/失效态一致，保证 Java 不会读到「新版本号+旧文件」。
- **Rust 唯一写方**；Java 绝不解析订阅 JSON/覆盖 INI，只按行解析该快照四种行（未知行忽略，坏行忽略整文件并按失败处理）。

#### 6.3 刷新时机

1. Dart 订阅导入/启用/停用/删除/更新后调 FRB `reload_subscriptions()` → Rust 重扫订阅与覆盖、重算三类集合、必要时升版写快照。
2. Dart 写覆盖文件后调 `invalidate_rule_caches()` → Rust 清规则/覆盖缓存并在**同一函数内统一重算 `watch`/`notice`/`ocr` 三类集合**、按内容变化必要时升版写快照；**覆盖导致的 `watch` 变化同样必须升版写盘**（如仅 a11y 订阅应用关闭/开启 scene 或 a11y 方式）。正常刷新入口见到 `rescue_blocked || .rollback-incomplete` 标记时均拒绝扫描残 live 重建、保持失效、不清标记。
3. JNI `nativeRefreshWatched(String filesDir) -> jlong`：Rust 从 `filesDir` 重扫订阅/覆盖、重算并写快照，返回当前 version（u64 以 jlong 返回；符号带 `Java_com_cxincx_` 前缀，属 Class C，等待 owner 确认）。**用非阻塞 `recovery_gate::try_read()` 探测**：无法取得读门（写门活动/进入窗口，WouldBlock/失败）→ 不扫描、不写盘、不阻塞/不重入，直接返回当前高位置 1 失效 version；取得读门后先检查 `rescue_blocked || .rollback-incomplete` 标记：任为真 → 不扫描残 live、不写快照、将 `WatchedState` 置失效（若尚未失效）并返回失效 version；两者皆假 → 正常重扫重算并写快照：内容变化按内容变化升版/重写；若当前处于失效态则即使内容相同也按强制重建取 `last_valid_version + 1` 写盘并置有效；正常有效且内容不变不重写（成功写盘后才更新内存 version 与 `last_valid_version`），随后释放读门并返回当前 version。Java 在服务/监听/OCR 入口调用它。
4. JNI `nativeWatchedVersion() -> jlong`：返回 Rust 当前 version（未初始化返回 0；失效态/存在 `.rollback-incomplete` 标记/`recovery_gate::is_active()` 期间返回高位置 1 的失效 version；正常有效 version 最高位为 0）。
5. 进程/服务重启或冷启动：Java `WatchedPackages.ensureLoaded(context)` 调 `nativeRefreshWatched(filesDir)` 后读快照（正常内容一致 version 不变；恢复/回滚强制重建时升版；服务/进程重启读到同一集合）；存在待救援标记/失效态时 `nativeRefreshWatched` 拒绝扫描残 live，Java 逐集合回退内置。`open_db` 启动重建只由本次 `rules_swap=1` 规则提交/完整回滚（且无待救援标记）或正常刷新路径触发；`rules_swap=0` legacy 不因原本缺失/任何原因创建或重写快照；普通启动缺快照不主动补建。

#### 6.4 失效 version、待救援标记与 Java 强制丢弃

- 恢复期间 bridge 置失效时 `nativeWatchedVersion()` 返回 `0x8000_0000_0000_0000 | invalid_seq`（最高位 1；正常有效 version 最高位 0 且从 1 起；`last_valid_version` 保留不受失效影响，重建取 `last_valid_version + 1`）；失效时删除/改名旧 `watched_snapshot.txt`。
- 存在 `rules/.rollback-incomplete` 待救援标记（§7.5）或进程内 `rescue_blocked=true` 时 `WatchedState.rescue_blocked=true`、必须保持失效；`nativeRefreshWatched`/`nativeIsWatchedPackage`/`nativeWatchedVersion`/下次 `open_db`/`reload_subscriptions`/`invalidate_rule_caches` 一律按 `rescue_blocked || 磁盘标记路径存在` 判断并拒绝扫描残 live 规则重建快照。`rescue_blocked` 在 `RollbackIncomplete` 返回或标记写失败时**立即在内存置位**（不等磁盘标记成功）；磁盘标记状态在 `open_db`/恢复提交/`nativeRefreshWatched` 检查时同步到 `rescue_blocked`（只置位，不因读不到/损坏而清除）；仅成功 `Committed` 且磁盘标记已删除后复位。
- Java 读到最高位 1 的 version、或 `nativeWatchedVersion()==0` 且快照缺失/损坏、或版本不一致/不可读时，**必须丢弃内存缓存**（清空 `watchSet/noticeSet/ocrSet` 与缓存 version），执行一次 `nativeRefreshWatched(filesDir)` 后重读快照；仍失败则不缓存坏内容，本次按逐集合内置回退查询，下次守卫/刷新继续重试。任何旧缓存集合不得在失效后继续放行新规则包。`rules_swap=0`（v1/v2 `KeepLocalLegacy`）不触发失效/重建/标记操作，快照字节与 version 不变。

#### 6.5 Java `WatchedPackages` 与守卫接线

- Java `WatchedPackages`（只读快照，单一协议）：持有 `{version, watchSet, noticeSet, ocrSet}` 内存快照与上次读取时间；提供：
  - `ensureLoaded(Context)`：调用 `nativeRefreshWatched(filesDir)` 后读快照并缓存（若返回失效高位 version/快照缺失/存在待救援标记，按上款强制丢弃+重读/回退内置，不缓存失效值或残 live 集合）；
  - `isWatched(pkg)` / `isNoticeWatched(pkg)` / `isOcrSupported(pkg)`：先调 `nativeWatchedVersion()` 与缓存 version 比较；相同且缓存有效则纯内存查表；不同（含失效高位/0/上次读失败/快照缺失或损坏）则丢弃缓存 → `nativeRefreshWatched` 一次 → 重读，仍不一致或读失败则逐集合内置回退；匹配规则与 Rust 一致：先精确包名，再无最长前缀 spec（如 `com.sankuai.`）。
- 当前 `AndroidManifest.xml` 未声明 `android:process`，服务与 Flutter 同进程，Dart 的 `reload_subscriptions()`/覆盖写立即升版，下一次守卫调用即重读快照、立即撤销；若未来拆分进程，需按快照 mtime+version 触发 `nativeRefreshWatched`（本批不承诺跨进程实时性）。
- 各守卫点接线：
  - 服务连接时由 `AutoEventPipeline` 构造函数（或等价辅助类）调用 `WatchedPackages.ensureLoaded(service)`，不改 `RstarAccessibilityService` 行数；`RstarAccessibilityService.java` 的 `!nativeIsWatchedPackage(pkg)` 原位替换为 `!WatchedPackages.isWatched(pkg)`（单行替换，行数不增，≤209 行上限）。
  - `RstarNotificationListener.onListenerConnected` **先调 `WatchedPackages.ensureLoaded(this)`，再调 `replayActive()`**（顺序写死）；`NotificationPayload` 预读过滤由 `nativeIsWatchedPackage` 改为 `WatchedPackages.isNoticeWatched(pkg)`（只对 `notice` 集合包读取标题/正文；仅有 a11y/ocr 规则的订阅包不读通知内容）；`RstarNotificationListener` 二次守卫必须改为 `WatchedPackages.isNoticeWatched(pkg)`，不得保留只看 `watch` 的旧守卫或再调 `nativeIsWatchedPackage`；Rust `nativeOnNotification` 的 `notification_allowed` 对内置包保留原闸门、对订阅包按生效 notice 规则求值再拒绝/入草稿。
  - `OcrForegroundResolver` 的 `SUPPORTED_PACKAGES` 改为 `WatchedPackages.isOcrSupported(pkg)`（快照不可用/损坏时回退内置 OCR 两包）；`AutoOcr`/`AutoOcrTileService` 入口先 `WatchedPackages.ensureLoaded(context)`；`AutoOcr.versionNameOf` 对不可见包仍返回空（版本未知路径）。
  - `nativeIsWatchedPackage` JNI 保留作快照不可用回退与兼容测试：若 Rust `WatchedState` 已初始化且有效、无待救援标记，查询 `WatchedState.watch`（与快照同源，精确→最长前缀）；未初始化/不可用/失效高位/存在标记/加载失败时**不扫描残 live 规则**，直接回退内置活跃集合。
- **逐集合失败回退（写死）**：`isWatched` → 内置活跃包（`AUTO_APPS` 5 组展开）；`isNoticeWatched` → 内置通知可放行包（微信、支付宝、JD 3 包、美团 3 包，**不含淘宝与 youxuan**）；`isOcrSupported` → 内置 OCR 两包（微信、支付宝）；任何集合失败时只放行各自内置集合，绝不放行订阅包。

#### 6.6 恢复/回滚联动

`commit_rstar_restore`（v3/v4 `Replace`）在 `recovery_gate` 写锁内先清规则/覆盖/订阅缓存并使 `WatchedState` 失效（高位置 1），删除/改名旧快照，再取 storage `rules_outcome`：仅 `Committed`/`NotChanged`/`RolledBack`（且无既有待救援标记）才在同一写门内内部无门重载并**强制重写** `last_valid_version + 1` 升版快照，写盘成功后才置有效；`RollbackIncomplete`（及任何无法确认 live 完整性的错误）绝不重载/写快照/置有效，保持失效高位、确保旧快照不存在/改名并持久化 `.rollback-incomplete` 标记，拒绝残 live 扫描重建（Java 逐集合回退内置），返回严重错误；重载失败保持失效、删除/改名残留快照，不残留旧订阅白名单。`rules_swap=0`（`NotApplicable`，v1/v2/配对）跳过失效、标记与快照重写（字节和 version 原样不变）；`open_db` 只对本次 `rules_swap=1` 规则回滚/提交重建。具体无门/防死锁约束见 §7.5。

### 7. `.rstar` 备份 v3/v4 与规则恢复（Q4-B）

#### 7.1 纳入/排除清单与受管集合

- **纳入（白名单，仅这些）**：
  1. `files/rules/auto_overrides.ini`：存在且为普通文件时纳入，条目名固定 `rules/auto_overrides.ini`；不存在则 manifest 标 `rule_override_present=0`，恢复按「备份无覆盖项」整体替换（删除本机覆盖文件）。
  2. `files/rules/subscriptions/` 下文件名匹配 `^[0-9a-f]{64}\.json$` 的普通文件：全部纳入（含 `enabled=false`），条目名 `rules/subscriptions/<64位小写hex>.json`；只保留原始 wrapper 字节，不重写 JSON、不改 `enabled`/`displayName`/`sourceUrl`/`updateBaseUrl`。备份不解析包内容、不执行/不校验规则求值。
- **明确排除**：
  - `files/rules/auto_rules.ini`：**不纳入、恢复时也不删除/不覆盖**（ADR-0058 PC 侧高级覆盖；可能按设备/账本 ID 编写，外部目录另有候选；本机文件在恢复前后保持原样，帮助文案注明）。
  - `files/rules/watched_snapshot.txt`：派生缓存，不备份、不从备份读取；恢复时删除/重建，绝不信任包内旧快照。
  - `files/rules/.restore-*`、`files/rules/.rollback-incomplete`、临时文件、未知文件名、日志/备份 staging、其他 rules 子文件：不纳入、不从包读取；恢复/回滚不改写 `.rollback-incomplete`（仅 §7.5 `Committed`/修复提交可清除）。
  - `files/rules/` 之外任何文件（含外部 `auto_rules.ini`、DB `configs` 等）：不纳入；DB 仍按既有规则清洗 `alipan_*` 凭据。
- **受管集合语义（冻结）**：受管文件仅为 `files/rules/auto_overrides.ini`（若为普通文件）与 `files/rules/subscriptions/` 下匹配 `^[0-9a-f]{64}\.json$` 的普通文件。`subscriptions/` 下未知/临时/非匹配文件（如 `unknown.tmp`、失败导入残留、日志）**永远原位保留**，不进入备份、不被恢复/回滚/安全副本移动或删除；**不整体移动/删除/替换 `subscriptions/` 目录**。`auto_rules.ini` 不受影响；`watched_snapshot.txt` 仅作为派生缓存按 §7.5/§6 在恢复/回滚时删除重建；`.restore-new-*`/`.restore-rollback-*` 仅由恢复协议按白名单创建/清理。
- **备份读取安全**：以 `symlink_metadata` 检查，仅普通文件；匹配白名单的文件若为符号链接/特殊文件或超限/不可读 → 备份失败并给稳定错误码（不静默跳过可能带走不完整规则）；非匹配名字忽略。每个受管文件只打开读取一次，以同一份字节计算大小/哈希并原样写给 `write_package`（manifest 与 ZIP 条目来自同一缓冲；读取前后检查普通文件与长度，变更/短读即失败），不生成清单与条目不一致的半包。
- **系统备份（Android）边界**：`res/xml/backup_rules.xml` 与 `res/xml/data_extraction_rules.xml` 均追加 `<exclude domain="file" path="rules/" />`（同时保留 `auto_prefs.xml` 排除，并排除 `ledger.db`/伴生文件、`rstar-photos/`、`quarantine/`；manifest 设 `android:allowBackup="false"`），系统云备份/设备迁移不携带规则/订阅 URL、账本库与私有照片；只有用户显式创建/上传的 `.rstar` v3/v4 携带规则。

#### 7.2 包格式与版本（v3 加密 / v4 明文）

- 新增版本：`PACKAGE_VERSION_RULES=3`（AES-256，全部条目加密，manifest 无 `encryption` 键，同 v1 语义）与 `PACKAGE_VERSION_RULES_PLAIN=4`（明文，manifest 必填 `encryption=none`，同 v2 语义）。写包按 password：`Some` → v3，`None` → v4；仍分别执行口令 ≥8 字符与 `alipan_` 清洗/`integrity_check`/`VACUUM`。**不再生成 v1/v2 新包**；v1/v2 只读兼容。
- 版本边界（旧版 App 遇 v3/v4 的真实拒绝路径）：`parse_manifest` 只接受 1/2/3/4；3/4 必须满足新键规则；1/2 出现新键或任何 `rules/` 条目一律拒绝。基线旧版 App（只认 1/2）会在解包/提票/提交前安全拒绝且零写入（不写库/照片/规则），实际拒绝路径可能是：① 先因 `zip.len() > MAX_PHOTOS + 2` 报条目数超限；② 读 manifest 遇未知键（如 `rule_override_present`）报 manifest 未知键（最常见）；③ 仅当未触发前两者才在版本分支报版本不支持。**不承诺旧版输出某条精确的「不支持的备份格式版本」文案**；旧版拒绝测试只断言按基线 1/2 校验/解析逻辑必拒绝、提取/暂存/提交前零写入。新 App 升级提示继续说明旧版无法打开新包，并同步 v3/v4 事实；新版不生成旧格式供降级。
- **manifest 写入/解析修正**：
  - `manifest_to_text` 写 `encryption=none` 的条件改为**仅 v2/v4**（`version == 2 || version == 4`）；v1/v3 不得写该键（修复基线 `>= PACKAGE_VERSION_PLAIN` 在 v3 时误写）；测试 v1/v2/v3/v4 写读往返断言。
  - 重复标量键：**新 v3/v4 解析器**维护标量 seen 集合，对 `version/encryption/created_ms/db_entry/db_size/db_sha256/photo_count/rule_override_present/rule_override_size/rule_override_sha256/rule_subscription_count` 重复出现即拒绝；未知键/缺键/`rule_subscription` 重复条目/计数不符拒绝。**v1/v2 保持基线兼容**：重复标量键沿用「后者覆盖前者」宽松行为（仅照片逻辑 key 重复检查）；两种策略均写测试。
  - manifest 为逐行 `key=value`，无 `#` 行内/独立注释（`#` 非法）。字面示例（两段独立，不能拼接）：
    - `rule_override_present=0`、`rule_subscription_count=0`，无 override size/sha、无 `rule_subscription` 行：

```text
rstar-backup
version=3
created_ms=1760000000000
db_entry=db.sqlite
db_size=4096
db_sha256=0000000000000000000000000000000000000000000000000000000000000000
photo_count=0
rule_override_present=0
rule_subscription_count=0
```

    - `rule_override_present=1`、`rule_subscription_count=1`，带对应 size/sha 与订阅行：

```text
rstar-backup
version=3
created_ms=1760000000000
db_entry=db.sqlite
db_size=4096
db_sha256=1111111111111111111111111111111111111111111111111111111111111111
photo_count=1
photo=photos/00000001.bin	512	2222222222222222222222222222222222222222222222222222222222222222	3333333333333333333333333333333333333333333333333333333333333333
rule_override_present=1
rule_override_size=128
rule_override_sha256=4444444444444444444444444444444444444444444444444444444444444444
rule_subscription_count=1
rule_subscription=rules/subscriptions/5555555555555555555555555555555555555555555555555555555555555555.json	256	6666666666666666666666666666666666666666666666666666666666666666
```

    v4 将 `version` 行改为 `version=4` 并在其后写 `encryption=none`；v3 不得出现该键。`rule_override_size`/`rule_override_sha256` 仅 `rule_override_present=1` 时必填，present=0 时禁止出现；`rule_subscription=<entry>\t<size>\t<sha256>` 恰 `rule_subscription_count` 行，`entry` 必须为 `rules/subscriptions/<64hex>.json` 且唯一；`rule_subscription_count` ∈ 0..64；`rule_override_present` 必填。
- ZIP 条目：`manifest.txt`、`db.sqlite`、`photos/NNNNNNNN.bin` 原有不变；v3/v4 追加 `rules/auto_overrides.ini`（仅 present=1）与每条 `rule_subscription` 对应的 `rules/subscriptions/<64hex>.json`。v3 全部条目（含规则）AES-256；v4 全部明文 deflate；不允许混态。`verify_package` 维护期望集合：manifest 中规则条目必须存在且哈希/大小/加密模式一致；ZIP 中任何不在期望集合的条目（含未知 `rules/...`、重复条目、v1/v2 的 rules 条目）拒绝；ZIP 条目数上限改为 `MAX_PHOTOS + 2 + 1 + MAX_RULE_SUBSCRIPTIONS`。
- v3/v4 必须总含 `rule_override_present` 与 `rule_subscription_count`；没有任何规则时写 `0`/`0`（表示备份时点规则目录为空，恢复时整体替换为空）。

#### 7.3 指纹、校验、限额与安全

- 校验：manifest 与 ZIP 均 SHA-256 + 字节数；DB 既有 `integrity_check`/`VACUUM` 清洗不变；规则条目在 `inspect_bundle` 解到暂存 `staging/rules/` 前逐项验证大小/哈希/加密模式，并在提交后读回新写入文件再比字节数/SHA-256（不一致整组回滚）；`RestorePreview` 带源包 digest/`created_ms`/规则摘要，票据 30 分钟失效、一次性。
- **目标规则指纹仅在 `rules_swap=1`（v3/v4 `Replace`）时计算/校验**：预检保存目标规则指纹（`override` 存在性+字节；按文件名排序的受管订阅文件 `name+size+hash` 的 SHA-256；不含 `watched_snapshot.txt`/`auto_rules.ini`）；提交前重算，若与预检不一致返回 `rules_target_changed`「预检后目标已变化，请重新预检并确认」，不覆盖新写入。`rules_swap=0`（旧 v1/v2 `KeepLocalLegacy` 与配对 `commit_ledger_restore`）**不计算、不校验规则指纹**，不因本机规则变化、被改或存在符号链接而拒绝（只换账本+照片）。
- 限额（存储/导入/备份/恢复共用口径）：

| 项 | 上限 | 说明 |
|---|---|---|
| `MAX_RULE_OVERRIDE_BYTES` | 256 KiB | `auto_overrides.ini` |
| `MAX_RULE_SUB_BYTES` | 2 MiB / 订阅文件 | wrapper 文件（导入的原始 pack 仍 ≤1 MiB；wrapper JSON 序列化/转义后允许到 2 MiB） |
| `MAX_RULE_SUBSCRIPTIONS` | 64 个 | enabled + disabled 总数 |
| `MAX_RULES_TOTAL_BYTES` | 16 MiB | override + 全部订阅文件字节和 |
| `MAX_TOTAL_BYTES` | 1 GiB（既有） | DB + 照片 + 规则合计；manifest 1 MiB、DB 512 MiB、单图 64 MiB、照片 ≤1000 不变 |

  超限时：备份创建失败并给稳定码（不生成超限包）；恢复预检拒绝（不落地）；导入/更新写盘前拒绝新订阅（`too_many_subscriptions`/`rules_storage_limit`，保留旧状态）。检查在分配/解压前按 manifest 声明 + ZIP 实际流式读取双执行，防压缩炸弹。
- 备份一致性：`create_rstar_backup` 持 `recovery_gate::try_read()` 整段（§7.5），规则受管文件逐个一次打开读取同一份字节，manifest/ZIP 由同一字节生成；DB/照片/规则彼此无事务绑定，只保证单包自洽。
- 安全：备份/恢复路径**不执行规则、不解析/求值 v1 JSON、不联网、不访问 `sourceUrl`/`updateUrl`、不启动 Intent/脚本**；只有提交后的正常加载器才按既有流程解析订阅/覆盖（容错见 §7.4），并对每个恢复 wrapper 做字段类型/长度/控制字符/声明基础校验（不因恢复自动发起 HTTP/更新检查；非法则标记损坏/禁用更新；`supportUri` 仅 `https://` 可点击；规则求值只在真实采集事件到达时发生，不在恢复/重载期间执行）。规则条目名只能来自常量/白名单（`rules/auto_overrides.ini`、`rules/subscriptions/[0-9a-f]{64}\.json`），逐段拒绝绝对路径、`..`、`\`、控制字符、空段；解包只写私有暂存固定相对路径，不跟随符号链接；恢复写入用同目录临时文件+`rename`，每步拒绝已有符号链接/非普通文件。错误信息只含条目名/校验类别，不含订阅内容/口令/URL/路径。
- 明文 v4 隐私警示：v4 未加密，包内规则/订阅 wrapper 含 `sourceUrl`、`updateBaseUrl`、`displayName` 等（可能带签名查询串）；手动「不加密」确认文案必须写明规则与订阅也会明文包含、任何拿到文件的人可读。**自动本地备份无已存口令时不生成 v4**（跳过并写本地状态/页面提示，§7.6）；自动云上传只挑 `encrypted == true` 的包（新版即 v3），不会自动上传 v4。

#### 7.4 恢复语义（唯一：v3/v4 整组整体替换；旧备份保留本机规则）

**唯一语义**：`.rstar` v3/v4 恢复 = 把备份时点的账本、照片、规则覆盖与订阅**作为一个整体替换**本机对应状态，不做合并、不保留本机同 id 订阅/覆盖（与现有账本/照片整组替换一致）。规则只处理受管集合；`auto_rules.ini` 永不删除/覆盖。旧 v1/v2 没有规则快照，保留本机是唯一不丢用户设置且不臆造空状态的做法。

| 情况 | 结果 |
|---|---|
| 备份有 override / 无 override | 有则写入备份字节；无（`present=0`）则**删除本机** `auto_overrides.ini` |
| 本机有而备份没有的订阅 | 仅删除本机**受管**订阅文件（匹配 `<64hex>.json`）并写入备份受管集合（可为空）；不删未知/临时文件，`subscriptions/` 内非受管文件原位保留 |
| 同名订阅 id 冲突（同 id 不同版本/来源） | 以备份 wrapper 字节为准整体覆盖，不弹合并/逐项确认 |
| 备份中停用的订阅（`enabled=false`） | 原样恢复为停用（wrapper 字节不变），列表显示已停用，不参与引擎/白名单；恢复后可手动启用 |
| 备份中启用 / 本机停用 | 以备份为准恢复为启用并立即参与规则与白名单 |
| 本机 `subscriptions/unknown.tmp` 等非受管文件 | 永远原位保留（备份不含、恢复/回滚不删不改）；仅派生 `watched_snapshot.txt` 按协议删除重建 |
| 覆盖文件字节完整但语义损坏（坏行/坏段/坏值） | 恢复照常成功（哈希已校验）；提交后正常解析器逐行隔离坏项并给 warning；`[meta] schema` 非 1 → 整文件按默认覆盖并 warning；不执行任何规则 |
| 覆盖文件校验失败（哈希/大小/解包失败） | 预检或提交前拒绝整包，不改任何数据（不是「恢复空覆盖」） |
| 备份内订阅 wrapper 语义损坏/不可解析/字段越界 | 恢复照常写入（字节与清单一致）；提交后加载器做基础校验，不联网/不发起更新检查：非法则标记「文件损坏」/禁用更新（可删除/重导），引擎忽略，`supportUri` 仅 https 可点；不执行/不求值 |
| orphan 覆盖段 | 随备份字节原样恢复；正常加载静默忽略；重新导入同名 scene 后再生效 |
| `auto_rules.ini`、`watched_snapshot.txt` | `auto_rules.ini` 本机保留不动；`watched_snapshot.txt` 不读取，v3/v4 恢复提交时删除并按恢复后规则重算原子重写（强制升版）；旧版 v1/v2 跳过、快照不变 |
| 旧版 v1/v2 备份（无 rules 段） | **保留本机规则/订阅/覆盖/`auto_rules.ini`/快照不变**，只替换账本+照片；`rules_in_backup=false`、`rules_restore_mode=KeepLocalLegacy`，预览/确认明确写「旧版备份不含规则，本机规则设置保持不变」 |
| v3/v4 备份但 `override_present=0` 且订阅 0 个 | 视为备份时点规则为空：删除本机 override 与全部受管订阅文件（`auto_rules.ini` 与未知/临时文件不动） |

#### 7.5 事务、安全副本、回滚、outcome 判别与启动收敛

- **接口、调用链与可判别 `rules_outcome`**：
  - `inspect_bundle`/`commit_restore` 增 `rules_root: Option<&Path>`；`recover_pending_restore(db_path, photo_root, rules_root: Option<&Path>, reopen)` 同步增参；`api.rs::open_db` 调用时传 `Some(Path::new(&dir).join("rules"))`（`dir` 即 `filesDir`，与 `photo_root = dir/rstar-photos` 同源；路径不存在视为空规则目录，清理 no-op）。`commit_ledger_restore`（配对云恢复）**自建 `rules_swap=0` 票据并传 `None`**，不触碰任何规则文件/快照/缓存/待救援标记；不为配对路径造不可达的外部票据校验分支。storage 保留内部不变量：`rules_swap=1` 而 `rules_root=None` 时拒绝（测试只验证不变量）；`.rstar` 桥层始终传 `Some(filesDir/rules)`。旧版 v1/v2 票据 `rules_swap=0`、`rules_phase=none`：不建 `.restore-new`/`.restore-rollback`、不做规则交换、不删/不改 `watched_snapshot.txt`。
  - storage 返回可判别 outcome（桥层按 `rules_outcome` 分支，而非只看 `Result` 是否为 `Err`）：

```rust
pub enum RulesRestoreOutcome {
    NotApplicable,      // rules_swap=0（legacy v1/v2 / 配对）：不适用规则结果
    Committed,          // rules_swap=1：新受管组完整安装且 journal=committed
    NotChanged,         // rules_swap=1：live 规则未被触碰前失败（预检/目标变化/准备或 DB 前阶段失败）
    RolledBack,         // rules_swap=1：live 可能被触碰，但已按 meta 完整回滚并校验到旧受管组
    RollbackIncomplete, // rules_swap=1：live 状态未知/回滚中途失败/meta 或副本校验失败/无法确认完整组
}
pub struct RestoreAttempt {
    pub result: Result<RestoreOutcome, StorageError>,
    pub rules_outcome: RulesRestoreOutcome,
}
```

  - `commit_restore` 返回 `RestoreAttempt`（FRB 签名不变）：成功时 `rules_outcome` 为 `NotApplicable`（rules_swap=0）或 `Committed`（rules_swap=1）；失败时 `rules_swap=0` 恒 `NotApplicable`，`rules_swap=1` 按阶段为 `NotChanged`（尚未触碰任何 live 受管规则文件且可证明未进入安装步骤）/`RolledBack`（已完整恢复并校验旧组）/`RollbackIncomplete`（其余所有无法确认 live 完整性的错误；保守归类，不得把未知状态报成 `RolledBack`/`NotChanged`）。`result` 保留原始 `StorageError` 供桥层返回用户/日志。日志/诊断/测试序列化统一用小写串 `not_applicable | committed | not_changed | rolled_back | rollback_incomplete`，一一对应五个变体。
  - **回滚不完整待救援标记 `.rollback-incomplete`**：只要本次规则结果可能为 `RollbackIncomplete`（回滚中途删除/复制/fsync 失败、meta/副本缺失或哈希不符且无法证明 live 未进入安装、启动收敛回滚失败、任何无法确认 live 为完整旧/新组的错误），storage **在返回严重错误前**原子写 `files/rules/.rollback-incomplete`（严格文本 `schema=1`、`opid=<opid>`、`created_ms=<ms>`、`reason=rollback_incomplete`；临时文件+fsync+rename+父目录 fsync；写标记失败也返回严重错误且不得降级为成功/可重建；**同一时刻必须在进程内设置 `rescue_blocked=true` 内存位（不依赖磁盘标记写成功）**，并保留未提交 journal v2 与 rollback 现场不清理以便重启重试/救援）。所有扫描/重建/查询路径（`nativeRefreshWatched`/`nativeIsWatchedPackage`/`nativeWatchedVersion`/`open_db` 重建判断/`reload_subscriptions`/`invalidate_rule_caches`/`recover_pending_restore`）一律检查 `rescue_blocked || 磁盘 .rollback-incomplete 路径存在`，任一为真即拒绝扫描残 live、保持失效高位、不写快照。`rescue_blocked` 只能在成功 `Committed` 且标记已删除后复位为 false，或进程重启后由磁盘标记/journal 恢复语义重新同步（标记缺失但 journal 仍未提交且含 `rules_phase=old_snapshot_ready|installing_new` 时，启动收敛重试回滚，失败则重写标记并再次置 `rescue_blocked`）。该标记不进备份、不从备份读取，不属受管集合。
  - **清除条件写死**：只有 (a) 一次成功的 `rules_swap=1` `.rstar` v3/v4 恢复提交得到 `Committed`（journal committed 落盘后原子删除标记；删除失败则保持标记/失效态并返回严重错误，不置有效），或 (b) 用户以备份或安全副本为材料走同一正常 `.rstar` v3/v4 恢复（`rules_swap=1`）成功提交 `Committed`（同一清除动作）才清除；`nativeRefreshWatched`/`nativeIsWatchedPackage`/`open_db`/`recover_pending_restore`/`reload_subscriptions`/`invalidate_rule_caches` 只读识别该标记、**绝不清除**；仅人工替换文件不自动清标记，仍拒绝扫描残 live 重建，直到完成一次成功 `rules_swap=1` 提交。`RollbackIncomplete` 后保留安全副本与 rollback 现场供救援，不报成功、不删安全副本。标记存在性判定以路径存在为准（即使内容损坏、空文件、符号链接或不可读也保守视为待救援、不跟随且不清除；仅上述 `Committed`/修复提交可在校验后删除该路径项本身）。
- **受管集合操作**：规则交换/回滚/安全副本只按受管文件集合操作（`auto_overrides.ini` + 匹配 `^[0-9a-f]{64}\.json$` 的普通文件）；未知/临时/非匹配文件永远原位保留，绝不整体移动/删除/替换 `subscriptions/` 目录；`auto_rules.ini` 不碰；`watched_snapshot.txt` 仅作为派生缓存在规则交换/回滚时删除重建；`.rollback-incomplete` 不由受管集合操作删除。任何受管路径为符号链接/非普通文件 → 提交前拒绝，不跟随；删除仅 `remove_file` 该路径项本身。
- **journal v2 与显式阶段（不靠目录存在推断）**：`JOURNAL_VERSION=2`；既有字段 `op_id/phase/rollback/new_gen/old_gen/safety` 外增加：
  - `rules_swap=0|1`（旧 v1/v2/配对=0；v3/v4 `Replace`=1）；
  - `rules_phase=none|old_snapshot_ready|installing_new|committed`（`rules_swap=0` 恒 `none`；`rules_swap=1` 依次推进）；
  - `rules_rollback=<.restore-rollback-<opid> 名>`（仅 `rules_swap=1`；白名单校验：无 `/`、`\`、`..`，严格匹配 `.restore-rollback-[A-Za-z0-9._-]+`）。
  日志写入沿用同目录临时文件+fsync+rename+父目录 fsync；**每次 `rules_phase` 推进必须在修改 live 规则前写入并 fsync 成功**；根 `phase=committed` 仅当 `rules_swap=0` 或 `rules_phase=committed` 才合法（同一日志写落盘）；读取兼容 v1（无新字段视 `rules_swap=0/rules_phase=none`）；v2 字段组合非法/重复/缺失/rollback 名非法一律按恢复日志损坏返回错误，不猜测回滚（并按 `rules_swap=1` 归 `RollbackIncomplete`/写标记，除非能证明 live 未动）。
- **提交顺序（v3/v4；同文件系统 `filesDir`，失败整组回滚）**：
  1. **准备 live 外材料（不动 live 规则）**：① 按票据写新暂存 `rules/.restore-new-<opid>/`（present=1 才含 `auto_overrides.ini`，每个备份订阅 `<64hex>.json`；文件/目录 fsync）；② **总是**创建 `rules/.restore-rollback-<opid>/`（即使旧受管集合为空），写 `meta.json`（严格 JSON：`schema=1`、`opid`、`created_ms`、`old_override_present: bool`、`old_override_size: u64`/`old_override_sha256: 64hex`（仅 present=true 必填，present=false 禁止出现）、`old_subscription_ids`（按字典序排序的 64hex 数组）、`old_subscription_files: [{name:"<64hex>.json", size:u64, sha256:64hex}]`（按 name 字典序且与 `old_subscription_ids` 一一对应；空集合为空数组）；不含业务正文/URL）并**复制**（非移动）旧 `auto_overrides.ini`（若存在）与每个旧受管订阅文件到该目录（保持原文件名/字节；空集合写空清单）；每文件 fsync、meta fsync、目录及 `rules/` 父目录 fsync；每个写入副本的大小/SHA-256 必须与 `meta.json` 逐项相等（写前/写后校验，失败即中止）；③ 创建库/旧照片代安全副本（沿用现有）与规则安全副本 `rstar-restore-safety/rstar-before-restore-<ms>-rules`（内容=旧受管文件副本+meta，fsync；**唯一后缀**：已存在时依次尝试 `...-rules-1`、`...-rules-2`…，以独占 `create_dir` 循环取名，防同毫秒/重试碰撞，与 `create_safety_copy` 策略一致）；④ DB/照片新代暂存沿用现有。任何复制/fsync 失败立即中止（`rules_outcome=NotChanged`，live 零改动），清理或留待启动收敛清理暂存。
  2. **写 journal v2（持久化阶段）**：`phase=prepared`、`rules_swap=1`、`rules_phase=old_snapshot_ready`、`rules_rollback=.restore-rollback-<opid>`，fsync。**到这一步为止 live 规则从未被触碰。**
  3. **DB 交换**（沿用现有 rollback 保留、重开复验/写回本机云凭据）→ 写 `phase=db_swapped`（保持 `rules_phase=old_snapshot_ready`）并 fsync。此阶段失败回滚库/照片后规则 live 未触碰，`rules_outcome=NotChanged`。
  4. **照片切换** `CURRENT`（沿用现有）。
  5. **推进安装阶段**：在修改任何 live 受管规则前，写 journal `phase=db_swapped`、`rules_phase=installing_new` 并 fsync。
  6. **安装新规则（live）**：按受管集合删除当前 live 受管文件（override 若存在；全部匹配 `<64hex>.json` 的订阅；不删未知/临时文件）；把 `.restore-new-<opid>` 的新受管文件逐文件同目录临时写+fsync+rename+父目录 fsync 到 `files/rules/`（present=0 则不安装 override；0 订阅则仅删受管文件，`subscriptions/` 目录及未知文件保留）；删除 `watched_snapshot.txt`；读回每个新写入文件校验字节数/SHA-256 与票据一致；失败进入第 8 步整组回滚。
  7. **提交与清理**：库/照片/规则全部就位且校验通过后，以同一次日志写落 `phase=committed`、`rules_phase=committed` 并 fsync；清除 `.rollback-incomplete`（若存在；原子删除+父目录 fsync；失败按 `RollbackIncomplete` 严重错误处理、保持标记与失效、不置有效）；清理 `.restore-new-*`、`.restore-rollback-*`、库 rollback/旧照片代/旧日志（沿用现有）；返回 `rules_outcome=Committed`，由桥层做缓存失效+重建（见下）。
  8. **失败/启动回滚**：
     - 无 journal，或 `rules_swap=0`，或 `rules_phase=none`：live 受管规则从未被恢复协议修改 → **保持原样**（`rules_outcome` 为 `NotApplicable` 或按阶段 `NotChanged`；live 无法确认是否曾改动时归 `RollbackIncomplete`）；只清理孤立 `.restore-new-*`/`.restore-rollback-*` 临时目录（见启动收敛）。
     - 未提交且 `rules_phase=old_snapshot_ready|installing_new`：**以 rollback 目录的 `meta.json` 为唯一真相**回滚。**先完整校验再删 live**：校验 `meta.json` 严格 schema/字段、`old_subscription_ids` 与 `old_subscription_files[].name` 一一对应按序、每个 rollback 副本为真实普通文件且 `size`+`SHA-256` 与 meta 完全一致、override 存在性/大小/SHA-256 与 meta 一致；任一缺失/不符/损坏：不得删除 live；若可证明尚未进入安装步骤（journal 仍停在 `old_snapshot_ready` 且无安装记录）则规则组按 `NotChanged` 处理并保留现场清理暂存，否则返回 `RollbackIncomplete`+写 `.rollback-incomplete` 标记+严重错误「回滚不完整，请使用安全副本救援并停止写入」。校验通过后才删除 live 当前受管文件（只删受管路径项，不碰未知/临时/`auto_rules.ini`），再按 meta 从未改动的 rollback 副本复制恢复旧受管文件（`old_override_present=false` 不写 override；`old_subscription_ids=[]` 删光受管订阅；每文件临时+fsync+rename、目录 fsync，并读回校验 size/SHA-256）；随后删除/改名 `watched_snapshot.txt`。删除/复制/fsync/校验任一步失败 → 立即停止，写 `.rollback-incomplete` 标记，返回 `rules_outcome=RollbackIncomplete`+严重错误，保留安全副本与 rollback 现场；只有全部步骤完成并校验一致才返回 `rules_outcome=RolledBack`。不依赖 live 中是否已部分删除/移动；重复执行幂等（rollback/meta 只读；标记存在时不以残 live 覆盖）。
     - 回滚与库/照片整组回滚同一流程；回滚不完整使用严重错误且不报成功、不删安全副本。
- **启动收敛（`open_db` 之前）**：`recover_pending_restore(db_path, photo_root, rules_root, reopen)`：
  - **journal 不存在**：`rules_root=Some` 时仍按白名单扫描 `rules/` 顶层清理孤立临时目录：仅当 `symlink_metadata` 为真实目录且名字严格匹配 `^\.restore-new-[A-Za-z0-9._-]+$` / `^\.restore-rollback-[A-Za-z0-9._-]+$` 才删除；符号链接/普通文件/特殊文件/带路径分隔/非法名/不可读条目一律**跳过并记日志告警，不返回错误、不阻断 `open_db`**，绝不跟随，绝不触碰 `auto_rules.ini`、live 受管文件、未知文件、`.rollback-incomplete` 与 `watched_snapshot.txt`；`rules_root=None` 或目录不存在时 no-op。
  - **待救援标记优先**：`rules_root=Some` 且存在 `.rollback-incomplete`：不扫描残 live 规则、不重建规则缓存/快照、不清除标记；可继续与残 live 规则无关的库/照片收敛与合法孤立 `.restore-*` 清理；**将 `WatchedState` 置为失效（若尚未失效，高位置 1 `invalid_seq` 递增），删除/改名旧 `watched_snapshot.txt`（仍存在约定名则删除，失败则 rename 为 `.watched_snapshot.stale-<opid>`；桥层 `open_db` 建立连接后、服务启动前执行，不重入恢复门）**；记录待救援状态并返回（桥层不内部重载/不写快照）。
  - **journal 存在（无待救援标记）**：沿用既有 v1/DB/照片收敛；v2 按 `rules_swap/rules_phase`：`phase=committed` 且（`rules_swap=0` 或 `rules_phase=committed`）→ 保留新规则，清理 rollback/暂存/旧代/日志；未提交且 `rules_phase=old_snapshot_ready|installing_new` → 执行上述第 8 步规则回滚（校验失败/中途失败写 `.rollback-incomplete` 标记、保持/置 `WatchedState` 失效、删除/改名旧快照、不重建）+ 库/照片回滚；未提交且 `rules_swap=0`/`rules_phase=none` → 保持 live 规则与快照不变，只做库/照片收敛。`rules_root=None` 而 journal 声明 `rules_swap=1` → 返回错误不触碰规则。
  - **启动重建范围**：`open_db` 只在本次收敛确实执行了 `rules_swap=1` 规则提交/完整回滚（且无 `.rollback-incomplete` 标记）后才内部无门重建快照并升版；`rules_swap=0` legacy 不因原本缺失/任何原因创建或重写快照；普通启动若未发生上述规则恢复且无正常刷新调用，不主动补建缺失快照（正常刷新由 `reload_subscriptions()`/`invalidate_rule_caches()`/`nativeRefreshWatched` 按 §6 触发）。若 `recover_pending_restore` 归 `RollbackIncomplete` 或见标记：桥层不得调用内部重载重建，保持 `WatchedState` 失效、旧快照不存在/改名并直接返回严重错误。
- **备份创建整段持门**：`create_rstar_backup` 入口即取 `recovery_gate::try_read()` 并**持有到读取 DB 快照、照片、受管规则以及 `write_package` 成功或失败返回**；期间用内部不取门的连接 helper（如 `with_conn_locked`/直接持 `CONN`；`checkpoint`/清洗也在该 helper 内），不得再嵌套获取第二把读门；恢复中 `try_read` 直接拒绝「恢复进行中」，备份持读门期间 `commit_rstar_restore`/`restore_backup` 的 `enter()` 失败「已有恢复在进行」。`.db` `create_backup` 同样从读库到快照写入完成全程持读门（内部 helper 不取门）；`restore_backup` 恢复期间创建被拒；补并发测试。
- **恢复/回滚后的缓存与快照失效/重建/outcome 分支**（全部在 `recovery_gate` 写锁内、释放前完成；内部无门函数**不得**再取 `recovery_gate`/调公开 `with_conn`/FRB/JNI 入口，避免重入死锁）：
  - `commit_rstar_restore` 取 `enter("rstar_restore")` 写门后，先从 storage 票据只读查询 `rules_swap`（内部查询函数；无效/过期票据按 storage 错误返回，不改状态）。
  - **`rules_swap=1`（v3/v4）**：**提交前**在写门内清 `RULES`/`OVERRIDES`/订阅派生缓存，将 `WatchedState` 置失效（`valid=false`、清空集合，`invalid_seq` 递增；保留 `last_valid_version` 不清零；`nativeWatchedVersion()` 返回 `0x8000_0000_0000_0000 | invalid_seq`，最高位置 1，与任何旧有效 version 及此前失效值不同）；**同时删除旧 `watched_snapshot.txt`（删除失败则 rename 为 `.watched_snapshot.stale-<opid>` 移出约定文件名；均失败仍保持失效高位，Java 因高位不信任缓存，直到后续成功重建/清理）**。随后调用 storage `commit_restore` 得到 `RestoreAttempt`，按 `rules_outcome` 分支：
    - `Committed`：live 新组确定完整；storage 已清除 `.rollback-incomplete`。在同一写门内调用内部无门重载 `reload_subscriptions_locked(rules_dir)`：清缓存 → 重读当前 live 规则/wrapper（§7.4 基础校验，不联网/不求值）→ 重算 `watch/notice/ocr` → **强制写** `watched_snapshot.txt`（临时+fsync+rename+父目录 fsync；version 取 `last_valid_version + 1`，即使内容相同也递增；无旧有效 version 取 1）→ 写盘成功后才更新内存集合/`valid=true`/`version`/`last_valid_version`；重载/写盘失败保持失效、删除/改名残留快照，返回错误（不把失效态当有效成功）。
    - `NotChanged` / `RolledBack`：live 确定位于完整旧组。**若写门前已存在 `.rollback-incomplete` 标记**（历史回滚不完整未修复）则不得扫描重建，保持失效/无快照并返回原错误与待救援提示；否则同一写门内执行与 `Committed` 相同的内部无门重载+强制写快照（version=`last_valid_version+1`）+ 成功后置有效；重载/写盘失败保持失效、删除/改名残留快照；最后仍返回 storage 原始错误（恢复未成功，错误不得被吞）。
    - `RollbackIncomplete`（以及任何无法确认 live 完整性的错误）：**绝不**调用 `reload_subscriptions_locked`、绝不写快照、绝不置 `valid=true`；保持 `WatchedState` 失效（高位置 1），确保旧快照已删除/改名，确保 `.rollback-incomplete` 标记已持久化（storage 负责写入；若 storage 错误路径未写成功，桥层在写门内防御性补写同 opid 标记；无论补写成败都立即置进程内 `rescue_blocked=true`，仍不得重建）；释放门后直接返回严重错误（保留安全副本提示），不做后续规则重载；Java 读到高位/缺失快照强制丢弃缓存并逐集合回退内置。
    - `rule_reload` 类失败不得把 `valid` 置真；所有 `Committed/NotChanged/RolledBack` 重建分支的版本计算单独取 `last_valid_version + 1`，绝不把高位置 1 的失效 version/`invalid_seq` 作为最大值输入。
  - **`rules_swap=0`（旧 v1/v2 `KeepLocalLegacy` / `NotApplicable`）**：**不失效、不删、不重写快照、不清/不写 `.rollback-incomplete` 标记**，跳过规则重建；快照字节与 version 保持不变（含原本缺失时不主动创建）；storage 原结果/错误照常返回。
  - **JNI 刷新与版本**：`nativeRefreshWatched(filesDir)` 用非阻塞 `recovery_gate::try_read()` 探测，`WouldBlock`/失败 → 不扫描、不写盘、不阻塞/不重入，返回当前失效 version（高位置 1）；成功取得读门后在读门保护下检查 `rescue_blocked || 磁盘 .rollback-incomplete 标记存在`：任为真 → 不扫描残 live、不写快照、确保失效态并返回失效 version；两者皆假 → 按 §6 正常重算并写快照：内容变化升版/重写；当前失效则即使内容相同也取 `last_valid_version + 1` 写盘并置有效；正常有效且内容不变不重写（成功写盘后才更新内存 version 与 `last_valid_version`），随后释放读门。`nativeWatchedVersion()` 在 `recovery_gate::is_active()`/失效态/`rescue_blocked`/标记存在时返回失效高位 version；正常有效 version 最高位为 0。`nativeIsWatchedPackage` 在 `rescue_blocked`/标记/失效/状态不可用时回退内置活跃集合，不扫描残 live 规则。`reload_subscriptions()`/`invalidate_rule_caches()` 等正常写快照入口见到 `rescue_blocked || .rollback-incomplete` 标记同样拒绝扫描残 live 重建（保持失效/返回待救援错误），不得清 `rescue_blocked`/标记；公开函数不参与恢复临界区、不重入写门。
  - Java `WatchedPackages` 兜底：`nativeWatchedVersion()` 高位置 1 或快照缺失/不可读或版本不等时，强制丢弃内存缓存并调用 `nativeRefreshWatched` 重试一次；成功用新版本/集合，失败按逐集合内置回退且不把失效版本当有效缓存；下次守卫继续重试。

#### 7.6 API / DTO / FRB / Dart 备份页与文案

- storage 内部：`backup_package.rs` 增加 `PACKAGE_VERSION_RULES=3`/`PACKAGE_VERSION_RULES_PLAIN=4`、限额常量（256 KiB/2 MiB/64/16 MiB）、`RuleInput`/`RuleSubscriptionInput`（或 `RuleBundle`）；`manifest_to_text` 仅 v2/v4 写 `encryption=none`；`parse_manifest` 对 v3/v4 拒绝重复标量键、v1/v2 兼容；`verify_package` 期望集合与条目上限更新；`extract_rules`/`inspect` 解规则到暂存；`write_package` 增规则入参（旧调用改传空，测试更新）。`restore_bundle.rs`：`RuleRestoreMode`（`Replace`/`KeepLocalLegacy`）、`RestorePreview`/`RestoreOutcome` 规则字段、`RulesRestoreOutcome`/`RestoreAttempt`、`inspect_bundle`/`commit_restore`/`recover_pending_restore` 增 `rules_root`、受管集合 helper、`meta.json`（含每文件 size+SHA-256 与回滚前完整校验）/旧快照副本、安全副本唯一后缀 helper、journal v2（`rules_swap/rules_phase/rules_rollback`）与 v1 兼容、完整阶段协议/回滚、`.rollback-incomplete` 标记原子读写与仅 `Committed`/修复提交清除、启动孤立目录清理（非法条目跳过+告警）、规则写后读回校验、目标规则指纹仅 `rules_swap=1`。若把唯一后缀/目录 fsync helper 提取到 `crates/rstar-storage/src/backup.rs` 则列入实施 allowed_paths（否则留在 `restore_bundle.rs`）。
- bridge（`api.rs`）：`open_db` 的 `recover_pending_restore` 传 `Some(dir/rules)`，仅在本次 `rules_swap=1` 规则提交/完整回滚且无 `.rollback-incomplete` 标记时内部无门重载重建；见标记/`RollbackIncomplete` 拒绝扫描残 live 重建、保持失效；`create_rstar_backup` 整段持 `recovery_gate::try_read()`（内部无门连接 helper）按白名单读取并传给 `write_package`；`create_backup` 同样整段持读门；`inspect_rstar_backup` 传 `rules_root`；`commit_rstar_restore` 在写门内先查 `rules_swap` →（`rules_swap=1`）清缓存/失效/删改名旧快照 → storage `commit_restore` 得 `RulesRestoreOutcome` → 仅 `Committed`/`NotChanged`/`RolledBack`（且无既有待救援标记）内部无门重载并强制写 `last_valid_version+1` 快照、写成功才置有效 → 释放门，`RollbackIncomplete` 绝不重载/写快照并保证 `.rollback-incomplete` 标记与失效态；`commit_ledger_restore` 生成自身 `rules_swap=0` 票据并传 `None`，不碰规则/标记（outcome `NotApplicable`）。`nativeRefreshWatched`/`nativeWatchedVersion`/`nativeIsWatchedPackage`（`subscription.rs`/`auto_jni.rs`）按非阻塞 `try_read` 探测、标记拒绝重建与高位失效回退。FRB 签名不变。DTO：
  - `RstarBackupDto` 增 `format_version: u32`、`rule_override_included: bool`、`rule_subscription_count: i64`；
  - `RstarRestorePreviewDto` 增 `format_version: u32`、`rules_in_backup: bool`、`rule_override_present: bool`、`rule_subscription_count: i64`、`rules_restore_mode: RstarRulesRestoreMode`（枚举 `Replace` / `KeepLocalLegacy`）；
  - 校验/拒绝错误用稳定英文错误码经 `BridgeError.message` 返回，Dart 映射 l10n（未识别回退原文），精确键：

| 错误码 | l10n 键 | zh | en |
|---|---|---|---|
| `rules_backup_too_large` | `backupRulesErrorTooLarge` | 备份中的规则或订阅超过大小上限 | Rules or subscriptions in this backup exceed the size limit |
| `rules_backup_too_many` | `backupRulesErrorTooMany` | 备份中的订阅数量超过上限 | This backup contains too many subscriptions |
| `rules_backup_entry_invalid` | `backupRulesErrorEntryInvalid` | 备份中的规则条目不合法 | This backup contains an invalid rule entry |
| `rules_backup_corrupt` | `backupRulesErrorCorrupt` | 备份中的规则或订阅数据已损坏 | Rules or subscriptions in this backup are corrupted |
| `rules_target_changed` | `backupRulesErrorTargetChanged` | 预检后本机规则已变化，请重新预检 | Local rules changed after preview. Please preview again. |

    `l10n_test.dart` 覆盖上述键 zh/en 同键、非空、无 `{}`/占位/未翻译。
  - FRB 重新生成（`frb_generated.rs`/`api.dart` 等生成物），`.so` 按 pitfalls 刷新，不手改。
- Dart `backup_page.dart`：
  - `_commitRstarFromPath` 预览增加规则行：`rstarPreviewRules` 为无占位静态标签，覆盖项有/无与订阅数由 Dart 用静态键 `rstarPreviewOverridePresent`/`rstarPreviewOverrideAbsent`、`rstarPreviewSubscriptionCount`、`rstarPreviewReplaceNote` 与数字/标点拼接；旧版显示静态整句 `rstarPreviewRulesLegacy`。按 `rules_restore_mode` 选 `rstarRestoreConfirmWithRules` / `rstarRestoreConfirmLegacy`；**`rules_in_backup=true` 时无论 `targetExists` 真假（含 false）都显示 `rstarRestoreConfirmWithRules` 规则后果确认**；v1/v2 走 `rstarRestoreConfirmLegacy`。
  - **云端 `.rstar` 只保留一次规则感知确认**：`_restoreCloud` 对 `.rstar` 不再弹通用 `backupRestoreConfirm`（该预弹窗仅保留给 `.db`），直接下载到临时文件后走 `_commitRstarFromPath` 的预览/确认（取消、失败、关闭都在 finally 清理临时副本）。
  - 成功后刷新规则缓存（调 `reloadSubscriptions`/规则页提供方失效；bridge 已重建但幂等）。
- Dart `backup_service.dart`（允许行为改动，API 形状不变）：
  - `createRstarNow` 自动携带规则；`uploadLatest` 仍只自动上传 `encrypted == true`（新版即 v3）。
  - **`maybeAutoBackup` 无已存口令时不生成 v4 明文包**：检测保存口令状态 `status.has==false`（无已存口令/不可用）时**跳过本轮**，不调用 `createRstarNow(password:null)`、不写/不覆盖 `.rstar`、不推进成功时间 `kBackupLastMsKey`；将 `kBackupLastErrorKey` 持久化写入（SharedPreferences 本地状态）为 l10n `backupAutoNeedsPasswordForRules`（「自动备份需要设置备份口令（否则规则与订阅不会随备份保存）」/ "Automatic backup needs a backup password (otherwise rules and subscriptions will not be saved in the backup)."）并在备份页显示可查状态；有已存口令走 `createRstarNow(password)` 生成 v3。
  - 手动「立即备份」无口令路径保留现有 `_confirmPlain` 确认框，但 `backupPlainWarning` 更新为明确列出规则覆盖、订阅及其 `sourceUrl`/`updateBaseUrl` 等来源/更新 URL 也会明文包含，任何拿到文件的人可读；确认后才生成 v4。
  - 同步 `backup_service.dart`/调用方注释与帮助文档中「v1 加密 / v2 明文」旧描述为 v3 加密/v4 明文与自动备份口令门；`backupUpgradeNotice` 说明旧版无法打开新包、规则随 v3/v4 恢复语义。
  - `_commitDbFromPath`/`restoreBackup` 与配对云恢复不改规则。
- `l10n.dart` 新增/更新 zh/en 静态键（所有值不含 `{}`/`%`/`$`/命名占位符；动态数字/标点只由 Dart 拼接）：
  - 预览键（冻结）：`rstarPreviewRules` zh「规则与订阅」/ en "Rules and subscriptions"；`rstarPreviewOverridePresent` zh「覆盖项：有」/ en "Override: included"；`rstarPreviewOverrideAbsent` zh「覆盖项：无」/ en "Override: none"；`rstarPreviewSubscriptionCount` zh「订阅数」/ en "Subscriptions"；`rstarPreviewReplaceNote` zh「（将整体替换本机规则设置）」/ en " (replaces local rule settings)"；`rstarPreviewRulesLegacy` zh「规则与订阅：此旧版备份不含规则与订阅（恢复时保留本机规则设置）」/ en "Rules and subscriptions: this older backup does not include them (local rule settings stay unchanged)"。
  - 确认/错误/自动备份键：`rstarRestoreConfirmWithRules`、`rstarRestoreConfirmLegacy`、`backupRulesErrorTooLarge`、`backupRulesErrorTooMany`、`backupRulesErrorEntryInvalid`、`backupRulesErrorCorrupt`、`backupRulesErrorTargetChanged`、`backupAutoNeedsPasswordForRules`、`backupPlainWarning`（增补规则/订阅/URL 明文警示）。
  - 确认文案冻结（zh/en 完整展示后果）：
    - v3/v4 `rstarRestoreConfirmWithRules` zh：「整库与规则替换：规则与订阅也会一起恢复——当前账本、照片、规则覆盖与订阅设置都会被此备份整体替换（不会合并）。本机有而备份没有的订阅会被移除；备份中停用的订阅恢复后仍停用；高级 auto_rules.ini 不受影响。恢复前会创建安全副本。确定继续？」；en：「Full restore: rules and subscriptions are also restored. Current books, photos, rule overrides, and subscriptions will all be replaced by this backup (no merge). Subscriptions missing from the backup are removed; subscriptions disabled in the backup stay disabled. The advanced auto_rules.ini is left untouched. A safety copy is created first. Continue?」
    - v1/v2 `rstarRestoreConfirmLegacy` zh：「整库替换：当前账本与照片会被此备份替换；此旧版备份不含规则与订阅，本机规则设置保持不变。恢复前会创建安全副本。确定继续？」；en：「Full restore: current books and photos will be replaced by this backup. This older backup does not include rules or subscriptions; your local rule settings stay unchanged. A safety copy is created first. Continue?」
    - 预览行拼接：zh `${rstarPreviewRules}：${present ? rstarPreviewOverridePresent : rstarPreviewOverrideAbsent} · ${rstarPreviewSubscriptionCount} $count${rstarPreviewReplaceNote}`；en `${rstarPreviewRules}: ${present ? rstarPreviewOverridePresent : rstarPreviewOverrideAbsent} · ${rstarPreviewSubscriptionCount}: $count${rstarPreviewReplaceNote}`；旧版单独显示静态 `rstarPreviewRulesLegacy` 整句。测试按 count 0/1/N × present true/false 断言拼接结果且各键值无占位。
    - 明文手动确认 `backupPlainWarning`：「未加密包会包含规则覆盖与订阅（订阅来源 URL/更新地址等为明文），任何拿到文件的人可读取；自动备份无口令时不会生成该包」。
- **全路径行为矩阵**：

| 路径 | 入口 | 是否携带/恢复规则 |
|---|---|---|
| 本地手动「立即备份」有口令 | `createRstarNow(password)`→`createRstarBackup`→`write_package` | 生成 v3，含规则（AES） |
| 本地手动「立即备份」无口令（确认框含明文警示） | 同上 `password=null` | 生成 v4，含规则（明文；确认后才写） |
| 自动本地备份有已存口令 | `maybeAutoBackup`→`createRstarNow(password)` | 生成 v3，含规则（AES） |
| 自动本地备份无已存口令 | `maybeAutoBackup` 跳过本轮，写 `kBackupLastErrorKey`=「自动备份需要设置备份口令（否则规则与订阅不会随备份保存）」，不推进成功时间 | 不写 `.rstar`、不生成含规则明文 v4；备份页显示提示；口令保存后下一轮恢复 v3 |
| 本地/文件选择 `.rstar` 恢复（v3/v4） | `_commitRstarFromPath`→`inspect_rstar_backup`/`commit_rstar_restore` | 整体替换受管规则并重载生效；未知/临时文件原位保留 |
| 本地/文件 `.rstar` 恢复（v1/v2） | 同上 | 仅账本+照片；本机规则与快照不变（`KeepLocalLegacy`） |
| v3/v4 恢复遇回滚不完整 | storage `rules_outcome=rollback_incomplete` → 桥层不重载、保持 `WatchedState` 失效、删除/改名旧快照并写 `rules/.rollback-incomplete` | 不扫描残 live 规则重建；Java 强制丢弃缓存并逐集合回退内置，直到成功 `rules_swap=1` 恢复/经备份或安全副本修复提交 `Committed` 后清除标记 |
| 云端 `.rstar` 上传 | `uploadLatest` 只选 `encrypted == true` 的最新 `.rstar` | 上传加密包（新版即 v3），规则加密随包；不自动传 v4 |
| 云端 `.rstar` 恢复 | `_restoreCloud` 下载临时文件→`_commitRstarFromPath`（只一次规则感知预览/确认，无通用预弹窗） | 与本地 `.rstar` 同一入口，v3/v4 恢复规则；v1/v2 保留本机；取消/失败清临时副本 |
| 本地/云端/文件 `.db` 快照恢复 | `_commitDbFromPath`→`restoreBackup`（`create_backup`/`restore_backup`） | 不含规则；本机规则不动（`.db` 格式不变） |
| 配对云恢复（DB+meta+照片） | `cloud_restore.dart`→`commit_ledger_restore` | 自建 `rules_swap=0` 票据、传 `rules_root=None`；不含规则、不改本机规则 |
| 系统 Android 自动备份/设备迁移 | 两 XML 排除 `rules/` | 不携带规则/订阅 |
| 跨设备迁移 | 仅 v3/v4 `.rstar` 或手动重新导入 | v3/v4 恢复后启用订阅由重载立即生效 |

### 8. 公共边界、兼容性与稳定错误码

#### 8.1 公共边界清单（ADR 通过且 owner 明确确认后才实现）

- **bridge 签名 / DTO / FRB**：§5.6 的 `RuleModeDto`、`RuleVersionDto`、`RuleModeStateDto`、`RuleSceneDto`、`RuleAppDto`、`OverridesStatusDto`、`RuleCatalogDto`、`SubscriptionsReloadDto`；`rule_catalog()`、`invalidate_rule_caches()`、`reload_subscriptions()`；§7.6 的 `RstarBackupDto`/`RstarRestorePreviewDto` 新字段、`RstarRulesRestoreMode`；`parse_candidates_with_overrides`、`parse_notification_candidates_with_overrides`、`parse_ocr_candidates_with_overrides`、`OcrCandidates`、`RuleCandidates`、`V1RulePack` 与 `RulesRestoreOutcome`/`RestoreAttempt` 语义；FRB 生成物（`frb_generated.*`、`app/lib/src/rust/api.dart`）只能由 codegen 重生成。
- **JNI**：新增符号 `nativeRefreshWatched(String filesDir) -> jlong` 与 `nativeWatchedVersion() -> jlong`（符号带 `Java_com_cxincx_` 前缀，属 Class C，需 owner 明确确认）；`nativeIsWatchedPackage` 保留兼容语义与回退；三路采集既有符号名/签名不改。
- **存储/格式**：`auto_overrides.ini` schema 1 与 256 KiB 上限；`subscriptions/<sha256(id)>.json` wrapper v1（`storageVersion=1`）与 64/2 MiB/16 MiB 限额；`watched_snapshot.txt` schema=1 行协议；v1 规则包扩展 `apps[].scenes[]` + `Rule.scene`；`.rstar` v3/v4 容器/manifest 新键/条目白名单/限额/恢复语义/journal v2。
- **不改**：包名、DB schema、CSV 列、既有 JNI 签名、`auto_result.rs`/`ocr_result.rs` 码值、`Channel::as_str()` 既有值、`Ruleset` 字段布局、`auto_rules.ini` 既有语义。不新增 Rust/pub 依赖、不新增 Android 权限（`QUERY_ALL_PACKAGES` 明确不申请）。
- 实施前必须先落 ADR（本文件）并经 owner 明确确认；读过方案不等于批准。

#### 8.2 稳定错误码与诊断

- 订阅导入/更新/存储（Dart 即时 UI + Rust 加载同规则；稳定英文码经 `SubscriptionsReloadDto.warnings`/FRB 错误返回，Dart 映射 l10n）：
  - 文件/网络：`file_too_large`、`too_many_subscriptions`、`rules_storage_limit`、`network_error`、`timeout`、`invalid_utf8`。
  - 格式：`invalid_json`、`json5_unsupported`、`gkd_unsupported`、`zip_unsupported`、`unsupported_schema`、`min_engine_too_new`、`unsupported_rule_feature`、`invalid_scene`、`too_many_rules`。
  - 会话/存储：`duplicate_subscription_id`、`version_not_advanced`、`id_mismatch`、`storage_conflict`、`storage_error`；`invalid_update_url` 仅内部诊断/测试稳定码，不直接显示给用户。
  - 诊断/warning 码（不含原文/URL）：`unknown_section`、`duplicate_section`、`duplicate_key`、`mixed_app_override`、`updateUrl_host_ignored`、`overrides.warning` 只含行号+错误码。
- 备份/恢复（§7.6 表）：`rules_backup_too_large`、`rules_backup_too_many`、`rules_backup_entry_invalid`、`rules_backup_corrupt`、`rules_target_changed`；`RulesRestoreOutcome` 序列化串 `not_applicable | committed | not_changed | rolled_back | rollback_incomplete`。
- 诊断 reason 枚举：`version_mismatch`、`no_rule_matched`、`rejected_by_invariant`、`ignore_page`、`ocr_low_confidence`、`ocr_no_text`、`dedup_merged`、`scene_disabled`、`mode_disabled`、`unsupported_rule_feature`、`injection_rejected`；只写稳定枚举/计数/包名短词/规则 id，不写页面原文、通知标题/正文、订阅名、完整 URL/token、路径。
- 结果码：a11y/notice 0–5 与 OCR 0–10 数值不变、不新增；a11y/notice 阻断 `RESULT_DISABLED(4)`，OCR 阻断 `OCR_NOT_RECOGNIZED(0)` + `scene_disabled`/`mode_disabled`；OCR `filesDir` 缺失优先返回 `OCR_STORAGE_ERROR(8)`（环境异常路径的优先级变化，正常流程结果码不变）。

#### 8.3 对既有 ADR 的修订关系

- **ADR-0040**（`.rstar` 容器）：容器条目/版本/限额由本 ADR 扩展为 v3/v4（新增规则条目、规则限额、v3/v4 manifest 新键与严格重复键策略）；v1/v2 原文与既有语义继续有效。
- **ADR-0050**（可选加密）：v1 加密/v2 明文语义保留；新增 v3 加密/v4 明文；`manifest_to_text` 仅 v2/v4 写 `encryption=none`；自动上传只选加密包（v3），自动本地备份无已存口令跳过而非生成 v4。
- **ADR-0042**（整组恢复与照片代）：恢复日志升 v2（`rules_swap`/`rules_phase`/`rules_rollback`），规则纳入同一恢复组与回滚/启动收敛协议；库/照片既有语义不变；新增 `RulesRestoreOutcome`/`RestoreAttempt` 与 `.rollback-incomplete` 待救援标记。
- **ADR-0058**（`auto_rules.ini` 高级覆盖层）：`auto_rules.ini` 行为不变，但**不纳入 `.rstar` 备份且恢复不触碰**；本 ADR 新增的用户覆盖 `auto_overrides.ini` 只做开关/版本忽略数据，与 `auto_rules.ini` 独立解析/缓存/目录；页面谓词仍不下放。
- **ADR-0079**（P3 截图 OCR）：仅正文引用其 OCR 边界/规则常量导出遵循现状，不修改 ADR-0079 文件、不改变其码值/schema/备份格式边界；`auto_overrides.ini` 对 OCR 场景/方式生效与 `scene_disabled`/`mode_disabled` 诊断是本 ADR 的扩展。
- ADR-0040/0042/0050/0058 文件头部各加一行指向本 ADR 的修订说明，不改旧决策正文与已批准状态。

## 影响（迁移、兼容、测试）

- **迁移/默认兼容**：无 `auto_overrides.ini` 时全场景 `enabled=true`、声明方式全开、`ignore_version=false`（与旧行为等价）；升级默认不写文件。旧 `[apps.*]`/`[scenes.*]` 段记 warning 忽略；合法 orphan 静默保留。无订阅时只返回内置目录。`rules_swap=0`（旧 v1/v2 / 配对 / `.db`）保持本机规则、`watched_snapshot.txt` 字节与 version 不变、不建缺失快照、不动 `.rollback-incomplete`。
- **兼容**：旧版 App 遇 v3/v4 按基线真实路径（条目数上限/未知 manifest 键/版本分支）安全拒绝且零写入，不承诺精确文案；新版读旧 v1/v2 并保留本机规则。旧 `parse_ocr`/`parse_with_rules`/`parse_notification`/`parse` 签名与行为保留，旧测试断言不删；`Ruleset` 布局不变；`auto_rules.ini` 与外部目录语义保持 ADR-0058。
- **安全/隐私**：规则/订阅视为不可信输入（大小、深度、字符串/规则数上限、不 HTML/正则注入、路径穿越/符号链接拒绝）；备份/恢复不执行规则、不联网、不求值；v4 明文警示与自动备份口令门；系统备份排除 `rules/`；日志/错误不含原文/完整 URL/token。
- **测试（实施卡须覆盖，全部合成数据）**：
  - 目录/场景/引擎：每 app/每分支/通知方向/模板/未知包/忽略页；红包收/发、转账、商家转账、收款、账单详情；youxuan 仅 a11y、通知被拒；非活跃 canonical 场景可查但 `auto::app_key_for_pkg` None、`nativeIsWatchedPackage` false、`auto_apps_on` 5、`set_auto_settings` 拒绝；`Ruleset`/`ParseOutcome`/`OcrInput` 构造点更新。
  - 覆盖文件：大小写保留、多包/前缀族写键与查询顺序（精确→最长前缀）、重复段/键/未知段 warning、合法 orphan 静默、坏行隔离不影响 `auto_rules.ini`/`Ruleset`、写→失效→读回、原子替换/失败回滚、orphan 保留与重导恢复、256 KiB 拒绝、`nativeRulesInfo` 新格式。
  - 结果码/诊断：`filesDir` 缺失优先 `OCR_STORAGE_ERROR(8)`；`scene_disabled`/`mode_disabled` snake_case 与 `OCR_NOT_RECOGNIZED(0)`；a11y/notice 阻断 `RESULT_DISABLED(4)` 不触发支付宝重试；`nativeOnNotification` 缺目录返回 0 不解析/不落库；诊断脱敏/节流；`ignore_version` 绕过前缀且不置 `version_unknown`。
  - v1/严格 JSON/运行时：`export_builtin_v1_json` 字段集合（`rule.scene`、`apps[].scenes[]` 覆盖全部内置场景、6 条 OCR id、无硬编码中文）；严格 JSON 拒绝注释/单引号/尾逗号/无引号键/NaN/重复键/超深/超长；GKD 字符串感知探针真实文件及变体、非 GKD JSON5、合法 HTTPS 字符串、压缩魔数；v1 校验（schema/id/version/minEngine/scenes/rule.scene/重复 id/不支持特性/`invalid_scene`/未引用 scene 忽略）；三模式 candidates 命中/版本/优先级/空订阅薄封装等价与旧测试。
  - 订阅/更新/存储：文件与链接导入（名称/README 摘要/取消无副作用/导入后切回应用页签）、来源 host/脱敏 URL/`supportUri` 仅 https、改名/删除/重复 id 版本前进、单文件原子写/损坏隔离/排序/`storage_conflict`、限额（第 65 个/2 MiB/16 MiB 拒绝且旧状态不变）、按来源的更新地址/锚点/host 换确认/检查失败回退全量/网络边界（超时/3 跳/降级/超大/坏 UTF-8/压缩）、日志脱敏。
  - 已装/白名单/可见性：`platform_channel_test`（顺序/版本/错误码/forceRefresh/去重/未知 key）；候选仅 `visible_in_app_tab=true`、一 AppRule 一 key `sub:<pack_id>:<app_index>`、≤50、`<queries>` MAIN/LAUNCHER 且无 `QUERY_ALL_PACKAGES`；三集合纯函数（互不扩张/覆盖关闭/停用删除/损坏跳过/快照版本仅内容变化递增/原子写失败保留旧快照）；覆盖写闭环（watch 增删同函数升版）；`last_valid_version+1` 强制重建；失效高位/0/缺失/损坏强制丢弃缓存与逐集合回退；`ensureLoaded` 早于 `replayActive`；`RstarNotificationListener` 二次守卫 `isNoticeWatched`；`RstarAccessibilityService` ≤209 行；零生效/仅 notice/仅 ocr 订阅应用可见可探测，停用/删除消失。
  - `.rstar`：§7.3/§7.4/§7.5 全部格式/manifest/旧版拒绝无写入/受管集合/未知文件保留/限额/穿越/符号链接/安全/往返/语义/替换/生效/旧备份不变；journal v2 与故障矩阵（空/仅 override/仅订阅/半移动/提交前后/孤立目录/非法 `.restore-*` 跳过告警/重启）；meta 每文件 size+SHA-256 与回滚前校验；`RulesRestoreOutcome` 五态；`RollbackIncomplete` 保持失效/删改名快照/写 `.rollback-incomplete`/拒绝重建/Java 回退/仅 `Committed`/修复提交清除；标记写失败立即 `rescue_blocked`；目标指纹仅 `rules_swap=1`；规则安全副本唯一后缀；备份/`.db` 备份整段持门与 `recovery_gate` 线程局部测试口径；云端单次确认；自动备份无口令跳过；`.db`/配对/系统备份边界；l10n 精确键/无占位/预览拼接；`backup_service.dart` 注释与帮助同步。
  - 门禁：实施前记录基线 `bash scripts/gate.sh` 既有失败；实施后全绿、`scripts/test-floor.txt` 只升不降、无新 `amount_cents=`、无浮点存钱、非测试无 `unwrap/expect`、CJK 仅 i18n/l10n/原生 strings、公开 Rust 项 doc comment；生成物不手改；Android 目标编译/release 装机/真机走查（只读/合成数据）按方案 §7.5。

## 备选与否决理由

- **只做单页签、订阅分期交付**：否决。owner 拍板 Q1=B；单页签会留下半套订阅/假入口或占位页，违反 release 入口红线，且动态白名单与备份语义会被拆分得不一致。
- **提供优先方式/上移下移/自动 OCR 兜底控件**：否决。owner 拍板 Q2=A；没有多通道 provenance 与自动触发引擎效果，控件只会是假开关；自动 OCR 涉及权限/耗电/隐私/误识别，另立卡评估。
- **申请 `QUERY_ALL_PACKAGES` 或枚举全部已装应用**：否决。owner 拍板 Q3=A；隐私敏感且无必要，用 `<queries>` MAIN/LAUNCHER + 如实未检测提示即可；HyperOS 等不可见情况如实记录。
- **`.rstar` 继续不含规则 / 规则恢复改为合并**：否决。owner 拍板 Q4=B；不含规则导致换机丢订阅与覆盖；合并会在同 id/同名场景/重命名场景上产生不可复现冲突，且与账本/照片整组替换不一致；v3/v4 整组整体替换 + 明确确认文案是唯一可解释语义。旧 v1/v2 保留本机避免臆造空规则状态。
- **自动备份无口令时生成明文 v4 / 自动上传 v4**：否决。无确认的静默明文会把订阅 URL 等隐私带出；改为跳过并提示设口令；自动云上传只选加密 v3。
- **引 serde/regex/JSON5/网络框架或新 pub 依赖**：否决。项目约束明确不引新依赖；严格 JSON 解析器与 v1 子集求值器零依赖自研，网络沿用 `dart:io HttpClient`。
- **动态白名单由 Java 解析订阅/覆盖或各集合混用一个包列表**：否决。单一事实源在 Rust；Java 只读版本化快照并按集合回退，避免双份解析与过度授权（仅 a11y 规则不读通知内容、仅 notice/ocr 不进 watch）。
- **journal v2 靠目录存在/移动旧文件推断回滚**：否决。崩溃窗口不可判别；冻结为「完整复制旧受管快照+meta（含每文件 size+SHA-256）+fsync → journal v2 显式 `rules_phase` → 才动 live」，回滚先完整校验再删 live，失败归 `RollbackIncomplete` 并写待救援标记，拒绝用残 live 重建。

## 风险、未决与未验证项

- 一次交付范围与工期风险高（Q1=B）；内部按 M1–M6 拆卡并行，但合并验收只认整项；不得删功能/降级代码过门禁。
- Java 209 行红线：`RstarAccessibilityService.java` 只能单行守卫替换，其余进辅助类/`AutoEventPipeline`；新增 JNI 符号（Class C）与快照协议需 owner 确认。
- 备份恢复语义/回滚不完整/标记写失败/重启收敛依赖故障注入测试；真机断电/磁盘满下的 journal v2 可恢复性、系统备份 `bmgr` 行为、`OcrForegroundResolver` 动态集合性能、HyperOS 等非桌面入口包可见性、跨进程快照实时性（当前未声明 `android:process`，同进程）属未验证项，须在实施后的设备走查实测并回填。
- 未实现 v1 特性（如 `names.regex`）会以 `unsupported_rule_feature` 拒绝；订阅视为不可信输入，长度/深度/规则数/数量/总字节上限须严格双校验防压缩炸弹与 DoS。
- 脱敏 URL 对极短/不规则签名 token 可能残留，日志/错误仍绝不写完整 URL；覆盖 orphan 段长期可能增长但受 256 KiB 上限约束，超限拒绝写入而非静默截断。
- 待 owner 明确确认本 ADR 公共边界（FRB DTO/签名、JNI 新符号、备份 v3/v4/manifest/journal v2、限额）后才开始 M1 代码；D0 阶段不改代码、生成物、版本、签名或依赖。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（v5 规则路径/限额沿用，空集/回滚不完整保持；新增清除条件：v5 所选含 rules 的成功提交后校验并原子删除 `.rollback-incomplete`，失败保留标记并阻断/`rescue_blocked`、不置有效/不 reload；rules-only 与 `settings+rules` 使用 journal v3 无换库规则日志（`mode=rules_only`），不是零日志）。
