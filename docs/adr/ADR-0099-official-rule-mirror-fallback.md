# ADR-0099：官方规则多镜像链、版本化联网同意与托管订阅更新（77-A）

- 状态：已接受（owner 2026-12-21 已拍板 Q77-1 官方源/镜像链与 Q77-2 按审计删除内置；77-A 已实施；77-C 需等待审计第三类确认）
- 相关：[ADR-0091](ADR-0091-network-gate-network-control.md)（统一联网总开关）、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则目录/订阅）、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)（v1 冻结契约）、[v1 表达能力审计](../reports/v1-expressiveness-audit.md)

## 背景

Rust 内置规则分散在 `rstar-autoparse`，App 没有托管官方规则源、默认导入、规则专用联网同意与自动更新调度。owner 原话要求「默认导入并开启自动更新」且「官方规则应来自托管订阅，不再以老方式内嵌 Rust 硬编码规则」，并已拍板 Q77-1（GitHub 源站 + jsDelivr/国内镜像回退）与 Q77-2（按审计结果删内置、发布版不保留整版内置兜底）。77-A 先落地单一规则源、生成与门禁流水线、表达能力审计，以及 Dart 侧同意/调度/官方订阅卡；不改 Rust/bridge 契约，不提前执行 77-C。

## 决策

### 1. 官方源站、双通道发布与四地址白名单链

- 规则源：仓库 `SSRYLJRSS/rstar-jizhang` 默认分支 `main` 的 `rules-feed/v1/**`；同一组文件同时作为固定 Release tag `rules-feed-v1` 的资产发布（官方资产含 `official.json`、`official.sha256`、`official.check.json`、`CHANGELOG.md`、`README.md`，另有本地归档清单 `release-assets.sha256`）。两条通道逐字节一致，本地门禁校验 `release-assets.sha256`。
- App 按固定顺序只请求 4 条白名单 URL：
  1. jsDelivr：`https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json`
  2. jsdmirror：`https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json`
  3. canonical `officialUrl`（GitHub raw）：`https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json`
  4. gh-proxy：`https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json`
- 不选 npm/npmmirror、Gitee raw、Cloudflare R2 或 owner 自有域名。Dart 常量 `officialUrl`、`kOfficialFeedUrls`、`kKnownOfficialSourceUrls` 与后续 Rust 常量必须逐项一致，由 `check-rules-feed.sh` 断言，且扫描禁止未选镜像常量的字面量进入代码/源/脚本。
- 官方订阅身份：`packId == "rstar.official"` 且 `sourceKind == "link"`、`normalize(sourceUrl)` 精确属于 4 条白名单之一（scheme/host 小写、去默认 443，保留精确 path/query，不猜别名）。首次导入固定写 canonical `officialUrl` 为 `sourceUrl`（即使响应来自镜像）。

### 2. 拉取、校验、回退与版本语义

- 抓取仍受既有 HTTPS、逐跳重定向 ≤3、连接 10s/整体 20s、响应 ≤1 MiB 限制；4 条按顺序全部尝试，逐条严格 v1 校验且 `pack.id == "rstar.official"`、`version > 0`、`minEngine` 可接受。
- `packSha256` 采用与 Rust wrapper 一致的规范化 JSON SHA-256 口径（`canonicalPackJson` 保持解析字段顺序、无空白、匹配 Rust 转义）。同版本不同 `packSha256` → `official_mirror_inconsistent` 失败，不写盘。
- 候选按版本分组校验一致性后取最高合法版本；`sourceHost` 只记最终采纳最高版本的实际命中镜像 host（同版本同 hash 多镜像取白名单顺序最先者），`visitedHosts` 独立记录本次按尝试顺序访问过的 host 字符串数组，不混入版本/对象。
- 本地已有官方订阅：
  - 同版本同 hash → 成功 `up_to_date`；所有合法候选均低于本地版本也判成功 `up_to_date`（不改本地包/`updatedAtMs`、清 `failureCount`/`nextRetryMs`/`lastErrorCode`、`lastSuccessMs = now`，历史记 `up_to_date` 且不记错误；UI 显示非错误提示「镜像尚未同步到当前版本」；不使用 `official_mirror_stale` 错误码），不降级。
  - 同版本不同本地 `packSha256` → `official_mirror_inconsistent` 失败。
  - 候选更高版本 → 严格前进替换（`updateRuleSubscription`），失败保留 last-good。
  - 已有同官方 id + 白名单来源（4 条任一）→ 跳过首次导入、保留 `enabled` 等 wrapper 字段；状态缺失/损坏时自愈补写 `installed/importedVersion/history`。
  - 同官方 id 但非官方来源/非 link 来源 → `official_id_source_conflict` 失败，不覆盖，UI 提示先迁移或删除旧订阅。
- 全部失败/超时/4xx/5xx/非法 JSON/超限/校验失败/镜像不一致均不替换包、不删订阅、不改覆盖、不追加成功历史；记录 `lastAttemptMs`、`failureCount`、`nextRetryMs`、`lastErrorCode` 与失败历史（`sourceHost=""`、`visitedHosts` 仍记录）。退避 `1h → 4h → 12h → 24h` 封顶；`min_engine_too_new`/`unsupported_schema` 不自动重试（`nextRetryMs=0`），手动检查仍可尝试。
- 每次更新尝试追加 `official.updateHistory`（最多 20 条，最旧裁剪）；`version`、`sourceHost`、`visitedHosts`、`errorCode` 分字段。

### 3. 请求方法与隐私边界（仅 GET + 固定 UA/Accept）

- 规则抓取只发 `GET`；应用显式设置的请求头只有固定 `User-Agent: Rstar-Android (SSRYLJRSS/rstar-jizhang)` 与 `Accept: application/json`。不带 App 版本、设备/安装 ID、账户、Cookie、Authorization、Referer、条件头或任何自定义标识头；HTTP 栈自动传输头不得含上述内容。
- 第三方服务可见 IP 地址、请求时间与这个固定 App 标识；镜像为第三方传输（非签名、可能观察、可能滞后；jsDelivr 分支缓存最长约 12h，`max-age=604800, s-maxage=43200`，不承诺即时）。官方检查约每 24 小时一次（前台启动/恢复触发，也可手动检查）；同一时刻只有一个调度循环，单次恢复最多顺序处理 3 个到期订阅、相邻间隔 ≥3s。
- 规则检查不读取账单、账户、截图或设备 ID，也不发送这些内容；规则包与更新状态保存在 App 私有目录。
- 界面按「日常语言摘要 + 可展开『查看来源与隐私细节』」分层，不隐藏镜像：主文案写清 4 个下载服务、约 24h 检查、第三方可见 IP/请求时间/固定标识、不读取不上传、离线可用、三种停止方式；host/顺序、缓存约 12h、GET/请求头、`sourceHost`/`visitedHosts` 与稳定错误码只放可展开细节/诊断信息。

### 4. 版本化同意、拒绝、撤回与三种停止语义

- 规则联网同意独立于汇率/节假日/Release 更新同意，版本 `kRulesFeedConsentVersion = 1`；说明内容/URL/镜像链/范围变化时递增。同意同时覆盖官方源自动导入/更新与已添加第三方 HTTPS 订阅的自动更新（S1）；不自动授权任何未添加的第三方 host，第三方订阅项和全局开关均可关。
- 同意前零网络：未同意不实例化请求、不请求、不写尝试/失败状态。启动/恢复在启动提示之后检查：首次或 `consentVersion < 当前` 时展示一次同版本弹窗；同意先原子落盘 `consentDecision="agreed"`、`consentVersion`、`consentGeneration+1`、`consentWithdrawnAtMs=0` 与首次待导入标记，再自动拉取导入官方订阅（失败保持 `firstImportPending=true` 并按退避在后续启动/恢复重试，不重复弹同意）。拒绝写 `declined` + 当前 `consentVersion`（代次不变），本版本不自动再弹，官方卡保留手动入口。
- 三种停止语义明确区分：
  1. 关闭自动更新只停止定时检查；同意有效且总开关开启时手动检查仍可联网。
  2. 关闭全局「联网控制」（`NetworkGate`）暂停全部联网，不撤回同意、不改代次，可再打开；总开关关闭时不自动弹同意、不发起首次导入/自动重试/手动检查/第三方更新、不写尝试/失败/退避，重开不立刻补跑，只等下一次自然时机（启动/恢复/到期/手动）。
  3. 撤回规则联网同意写 `consentDecision="withdrawn"`、`consentWithdrawnAtMs=now`、`consentGeneration+1`，停止一切规则联网（自动/手动/已同意第三方自动更新），保留 last-good 规则/订阅/覆盖/历史可离线使用；手动按钮禁用并说明原因，不再发起新请求。在途请求在每个 `await` 后复检 `NetworkGate`、同意决定与代次，撤回/翻转时丢弃响应、恢复请求前 wrapper、并零状态/历史/退避/包写入。界面显示「已撤回同意，规则不联网更新」「撤回后不再发起新请求；已发出的响应不会被采用」与「重新同意并开启」，旁注重新同意只恢复规则联网同意，不自动打开总开关或自动更新开关。
- 组合状态主文案优先级：全局总开关关闭 > 撤回同意；同时存在时主状态仍显示联网暂停说明 + 「去联网控制」入口，并辅以撤回说明与重新同意按钮。

### 5. 设备本机状态文件与原子写

- 路径：`<application support dir>/rules_update_state.json`；设备本机文件，不进 SQLite/configs、不进 `.rstar` 备份/恢复、不上传云、不随设备迁移。
- schemaVersion 1 字段：`consentVersion`、`consentDecision`（`none|agreed|declined|withdrawn`）、`consentDecidedAtMs`、`consentWithdrawnAtMs`、`consentGeneration`、`autoUpdate`、全局 `lastAttemptMs/lastSuccessMs/failureCount/nextRetryMs/lastErrorCode`、`official`（`installed/firstImportPending/importedVersion/lastSuccessMs/updateHistory`）与每订阅 `subscriptions[pack_id]`（`autoUpdate/lastAttemptMs/lastSuccessMs/failureCount/nextRetryMs/lastErrorCode`）。
- 原子写：临时文件 + rename，替换旧文件失败恢复旧文件；读取失败/JSON 损坏/未知 schemaVersion 时尽力改名 `.corrupt`，回落安全默认（`consentDecision="none"`、`consentGeneration=0`、`consentWithdrawnAtMs=0`、`autoUpdate=true`、每订阅默认 true）并显示非阻断提示。
- 旧数据迁移：`schemaVersion` 缺失/0 补默认并写回 schema 1；schema 1 缺 `consentGeneration` 补 0 后写回。`agreed`/`withdrawn` 每次递增代次，`declined` 不递增。

### 6. 调度与 UI

- 纯函数负责 FNV-1a 错峰（`fnv1a32(packId) % 60min`）、`nextDueMs`、退避与可重试判定；正常周期 `lastSuccessMs + 24h + stagger`，首次官方导入待安装优先按退避重试，时钟回拨按 now 重新起算。全局与每订阅自动更新同时生效；手动检查绕过到期/退避但起点仍受总开关与同意代次守卫。
- 官方卡显示当前版本、最近成功时间、本地化日常短句失败说明 + 重试/检查更新按钮、撤回/重新同意、全局及官方订阅自动更新开关、更新记录与折叠的来源/隐私细节/诊断；收到 `up_to_date` 且候选旧于本地时显示非错误提示「镜像尚未同步到当前版本」。稳定错误码、host、内部 ID 不直接进主文案。失败不弹全局 toast。本地订阅文件导入、本地规则管理、复制链接在总开关关闭时保持可用。
- 资产未发布时不得展示假按钮/占位；发布后官方卡按状态与 `rules_update_state.json` 安全运行，不显示内置兜底提示（Q77-2 A）。

### 7. 单一规则源、生成与门禁

- `rules-source/official-v1.json` 是唯一官方规则源；`rules-feed/v1/**` 由 `scripts/build-rules-feed.py` 确定性生成（禁止手改），`scripts/check-rules-feed.sh` 校验重构字节一致、`sha256sum`、`validate_rule_pack.py --lint --json` 零告警、Skill 自测、非 `v1export`、APK 不打包规则 JSON/feed、URL/UA/Accept 常量一致、未选镜像拒绝、Release 资产清单哈希、审计覆盖匹配；`--remote` 仅在发布后经 owner 授权执行 GET-only 校验 4 镜像与 Release 资产一致。`scripts/audit-v1-expressiveness.py --check` 与 `check-rules-feed.sh` 已接入 `scripts/gate.sh`。
- 77-A 官方包只覆盖审计 `v1Covered`（当前为 a11y 支付成功两项）；`rules-source/expressiveness-audit-result.json` 记录 Q77-2 确认与 36 项无法表达第三类 `pending_owner_confirmation`（A1 升级规则包/A2 最小系统引擎/A3 缩小官方覆盖）。在 owner 对 A1/A2/A3 再确认前不得执行 77-C 删除内置，也不得自动降级为保留整版内置兜底。

## 影响（迁移、兼容、测试）

- 不改 Rust/bridge API/DTO/schema/FRB/`.so`/`pubspec.lock`，不新增依赖；Dart 仅在既有订阅网关上加 `OfficialRulesGateway` 适配接口（真实网关同时实现两者）。
- 新增状态文件为设备本机，不参与 `.rstar` 备份/迁移；旧安装首次启动会看到一次版本化同意说明，拒绝后仅保留手动入口。
- 合成 Dart 回归覆盖常量/URL/请求头、同意状态与迁移/损坏、镜像链各种失败回退/最高版本/分叉/旧版 `up_to_date`/幂等自愈/冲突、在途撤回与总开关翻转回滚、第三方更新、退避/错峰/上限/开关、官方卡/弹窗分层/组合态/真实联网控制导航/无假按钮；脚本与审计纳入门禁。

## 备选与否决理由

- **仅单一 raw URL / 不做镜像**：国内可达性差且 owner 已选四链；全失败无回退会放大单点故障。
- **镜像只成功一条即采用、不对比同版本 SHA**：不同镜像可能滞后或分叉，会接受不一致包；采用「全部遍历、按版本分组校验、取最高合法版本」。
- **只在 npm/Gitee 等发布**：owner 明确不选 npm/npmmirror、Gitee raw、R2 或自有域名；GitHub + 白名单镜像已拍板。
- **把 host/缓存等技术参数塞进主文案或隐藏镜像**：与 owner 的透明披露与日常语言分层要求冲突；采用摘要 + 可展开细节。
- **把撤回同意等同于关闭自动更新/总开关，或删除已下载规则**：会混淆用户意图或破坏离线 last-good；明确三种停止语义并保留 last-good。
- **审计出现无法表达就自动保留整版内置**：owner 已拍板 Q77-2 A 并禁止自动降级；必须停下交 owner 对 A1/A2/A3 确认。

## 修订注记（事项 140 · owner 选 A）

- 取消独立的「规则联网同意」首次弹窗及 `acceptConsent`/`declineConsent`/`withdrawConsent` 门禁逻辑（含 `app_shell.dart` 的弹窗分支、订阅详情页的共享联网设置区与订阅空态设置链、`rules_feed_scheduler.dart` 的全局自动更新开关写入口）；界面不再提供同意/拒绝/撤回入口。
- 联网只由联网总开关（`NetworkGate`）与每个订阅的「自动更新这个订阅」开关控制：`runDue` 的自动更新条件收口为 `NetworkGate.enabled && sub.autoUpdate`（不再检查全局 `initial.autoUpdate` 与 `consentDecision`）。每订阅 `autoUpdate` 默认 `true`，表示允许联网且每 24 小时自动检查一次；关闭联网总开关时仍零请求、零状态写入，在途请求按既有守卫回滚。
- `rules_update_state.json` 中旧字段 `consentVersion`、`consentDecision`、`consentDecidedAtMs`、`consentWithdrawnAtMs`、`consentGeneration` 与全局 `autoUpdate` 保留读取/回写以兼容旧文件，但不再参与任何联网门禁或调度判断；旧状态 `autoUpdate:false` 或 `consentDecision:"withdrawn"` 不再卡死自动更新。每订阅状态缺失时仍默认 `autoUpdate=true`。
- 原「规则联网与全局更新」相关的同意/撤回/全局开关文案 key 同步退场；来源范围、镜像链、请求头、缓存与诊断信息收进订阅详情「来源与记录」的可展开折叠项，只读展示。
