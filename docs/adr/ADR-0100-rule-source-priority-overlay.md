# ADR-0100：规则来源优先覆盖层、多来源选择和官方订阅迁移/归档恢复（77-B）

- 状态：已接受（覆盖层方案二，不改冻结 v1 规范语义；77-B 已实施）
- 相关：[ADR-0099](ADR-0099-official-rule-mirror-fallback.md)（官方规则多镜像链/同意/自动更新）、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则目录/订阅/覆盖）、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)（v1 冻结契约）、[ADR-0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md)（稳定错误码前缀）

## 背景

同一 App 可能同时被多个订阅规则包覆盖，用户需要明确选择优先来源，但不能靠改写冻结的 v1 规则包或修改 v1 求值语义实现。同时官方规则从旧的单一来源迁移到四条白名单镜像链后，旧安装可能仍持有非白名单来源或旧 URL；官方订阅更新后也需要能回退到历史版本，且不能破坏现有覆盖与版本组偏好。77-B 在 77-A（官方源/镜像链/同意/自动更新）之上补多来源两层选择、来源偏好持久化、理解规则重复导入边界，以及官方来源迁移与历史版本归档恢复。

## 决策

### 1. 两层选择：版本组（既有）+ 来源优先（新增）

- **版本组层**保持既有 `auto_overrides.ini` 文件与语义不变（`version_group` 仍由现有覆盖文件管理，来源偏好不写入该文件）。
- **来源层**是设备本地偏好 `<rules_dir>/source_priority.json`，格式固定为 `{"schema":1,"preferred":{"<pkg_key>":"<pack_id>"}}`：`pkg_key` 为运行时包名或 `.` 结尾前缀 spec（`[A-Za-z0-9_.-]{1,128}`，禁止以 `.` 开头与 `..`，大小写敏感），`pack_id` 沿用冻结 v1 顶层 id 约束（1..64，首字符字母数字，其余可含 `.`/`_`/`-`）。
- `source_priority.json` 单文件上限 64 KiB。读取时缺失返回空偏好且无 warning；未知字段忽略且下次写入不保留（无运行语义）；损坏/超限/schema 不符/非法 key 或 pack id 时整体忽略（回落自动顺序）并返回非阻断稳定 warning 码：`source_priority_too_large`、`source_priority_invalid_json`、`source_priority_unsupported_schema`、`source_priority_invalid_key`、`source_priority_invalid_pack_id`、`source_priority_storage_error`。
- 写入使用同目录临时文件 + 原子替换（替换失败恢复旧文件），读回校验一致后返回；`preferred` 按 key 字典序规范化输出。`set_rule_source_preference(pkg_key, pack_id)` 只改单个 key；`pack_id=None` 清除该 key 并恢复自动顺序。
- **不进入备份**：来源偏好不进入 SQLite/configs、不进入 `.rstar` 备份/恢复，也不进入订阅 wrapper；换机或恢复备份后按自动顺序尝试。UI 在来源卡/订阅页明确提示这一后果。

### 2. 运行时候选排序与禁用语义

- 纯函数 `rstar_autoparse::source_priority` 负责校验、查找与重排：运行时包名先精确匹配 key，再无则取最长 `.` 结尾前缀 key（大小写敏感）；无匹配返回 `None`。
- 排序辅助把首选订阅包移到候选首位（仅当该 pack 存在且其 `apps[].packageNames` 覆盖当前运行时包名），其余候选保持既有 `(importedAtMs, pack.id)` 自动顺序。首选包不存在/未启用/不覆盖该包名/未命中时自然回退后续候选，不报错。
- 首选来源命中后按 v1 正常求值；若场景或方式被用户禁用（`overrides.scenes`），求值层按既有规则阻断/不产出，**不切换**到下一个来源。首选无匹配或版本约束不匹配时自然落到后续来源。
- 候选顺序只影响尝试次序，不改变既有 v1 校验/求值语义与冻结向量结果。`auto_jni.rs` 三个运行时入口（无障碍页面、通知监听、OCR）读取偏好并传入首选 pack id；`lib.rs`/`ocr.rs` 用排序后的候选循环。
- Rust/Bridge 暴露：`get_rule_source_preferences() -> RuleSourcePreferenceDto { preferred: Vec<RuleSourcePreferenceItemDto { pkg_key, pack_id }>, warnings: Vec<String> }`、`set_rule_source_preference(pkg_key, pack_id: Option<String>) -> RuleSourcePreferenceDto`。

### 3. 多来源 UI 与冲突提示（Dart）

- 规则详情页在忽略版本卡之后、版本组卡之前显示「规则来源」卡：列出覆盖该 App 的订阅候选（显示名、作者、版本、启用/停用/无效、当前已安装版本是否适用）以及「自动（按订阅顺序）」选项；来源卡标题/副标题说明「优先来源只影响尝试顺序，不改变版本组选择」。
- 有效来源偏好通过 `RuleSourcePreferenceGateway` 独立适配接口读写（`BridgeAutoRulesGateway` 实现），避免破坏既有 `AutoRulesGateway` 测试替身；来源选择失败弹本地化提示并保留原选择；读取失败显示非阻断 warning 文案并按自动顺序展示。
- 当前已安装版本有 ≥2 个可用候选时显示冲突提示（`autoRulesSourceConflict`）；首选来源失效/不适用时显示已自动回退说明；内部 `pack id` 只在可展开的「查看来源内部标识」详情显示，主界面不暴露。

### 4. 规则重复导入（duplicate）边界与官方身份

- 官方身份定义：`packId == "rstar.official"` 且 `sourceKind == "link"` 且规范化 `sourceUrl` 精确属于 Rust 内置四条白名单（与 Dart 常量逐项一致，由 `scripts/check-rules-feed.sh` 断言；均视为同一官方源）：
  1. `https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json`
  2. `https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json`
  3. `https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json`
  4. `https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json`
- 同 id 重复处理：
  - `file → file` 同 id 视为同一文件更新：必须确认 `force_update=true` 且新版本严格大于旧版本；低版本/同版本返回 `version_not_advanced`。
  - 第三方订阅跨来源（file/link 互跨，或 link→link 规范化 URL 不同）返回 `duplicate_subscription_id`，拒绝覆盖。
  - 官方 id + 白名单 link 来源（四条任一）视为同一官方源，允许确认后按官方规则更新/幂等处理。
  - 官方 id 但来源为 file 或非白名单 link 返回 `official_id_source_conflict`；已有官方 id 却被非官方来源占用时同样返回该码。
- Dart 导入预检在任何网络/写盘之前拦截：文件/非白名单链接使用官方 id 显示 `autoSubOfficialConflict`；第三方跨来源显示 `autoSubDuplicateCrossSource`；官方 id + 白名单链接同源则走既有重复更新确认并强制更新。

### 5. 官方来源迁移

- 新增 Bridge API `migrate_official_subscription_source(pack_id, new_source_url) -> RuleSubscriptionDto`；白名单为 Rust 内置常量，**不接受调用方传入白名单列表**。
- 仅允许 `pack_id == "rstar.official"`、现有 wrapper 为官方白名单 link 订阅、新 URL 规范化后属于四条白名单（规范化规则：scheme/host 小写、去默认 443，保留精确 path/query，不做别名猜测）；跨白名单外或非官方 id 返回 `official_source_migration_not_allowed`，找不到订阅返回 `not_found`。
- 迁移只更新 wrapper 的 `sourceUrl`（保存规范化 URL），保留启用、显示名、导入/更新时间、包内容与覆盖/版本偏好；写锁内原子替换并读回校验。成功后清规则/覆盖缓存并刷新 watched，由 Dart 刷新条目并重新检查官方源。
- UI：官方卡在现有来源为官方白名单但规范化 URL 不等于 canonical `officialUrl` 时显示迁移提示与「切换来源」动作；确认后调用迁移、重新拉取条目并触发官方检查；迁移被拒显示本地化短句且不改旧 URL。若旧来源已不在白名单（例如历史第三方 URL 占用了官方 id），只显示失效提示与无迁移入口，不提供假按钮。

### 6. 官方订阅归档与恢复

- 官方订阅每次被替换/更新前（导入覆盖、`update_pack`、归档恢复自身）保存当前有效官方包的 canonical pack JSON 到 `subscriptions/archive/<sha256(pack_id)>/<version>.json`；仅官方白名单订阅参与归档，第三方不参与。归档写入失败不阻断当前订阅操作。
- 每个 pack 最多保留 3 个归档版本：优先保留当前版本，其余按版本号降序保留最新 3 份并清理更旧文件；归档文件不参与订阅扫描与规则生效，损坏条目在列表中跳过且不删除。
- 新增 Bridge API：
  - `list_official_subscription_archives(pack_id) -> Vec<RuleSubscriptionArchiveDto { version, pack_name, pack_sha256, app_count, rule_count }>`：仅官方 id，按版本降序，校验归档内 `id`/`version` 与文件名一致、限额内。
  - `restore_official_subscription_archive(pack_id, version) -> RuleSubscriptionDto`：仅官方当前订阅；校验归档存在、非符号链接、大小 ≤ 1 MiB、严格 v1 解析且 id/version 匹配；允许降级（不要求版本前进）；保留 wrapper 元数据（启用/显示名/来源/时间）与覆盖/版本偏好；恢复前先归档当前版本并保留目标版本；写锁内原子替换并读回校验。错误码：`official_archive_not_allowed`、`archive_not_found`、`archive_corrupt`、`not_found`、`storage_error`/`storage_conflict`。
- Dart `OfficialArchiveGateway` 独立接口由 `BridgeAutoSubscriptionGateway` 实现：恢复成功后更新 `rules_update_state.json`：官方 `installed=true`、`firstImportPending=false`、`importedVersion=restored.version`，将 `subscriptions["rstar.official"].autoUpdate` 设为 `false`（默认暂挂自动更新，避免下一次检查立刻升回最新版），并追加历史 `result="restored"`（记录恢复版本）；页面调用 `scheduler.reloadFromDisk()` 刷新生效规则。
- 归档 UI 位于官方卡：可展开历史版本区显示版本、名称、应用数/规则数；恢复动作先弹确认框说明当前版本→目标版本、默认暂停官方自动更新与下次开启后才会回到远端最新版。恢复后显示已恢复版本与暂挂提示；用户可通过既有官方订阅自动更新开关重新开启（无需删除/重建订阅）。归档损坏/找不到/被拒显示本地化短句且状态不变。

### 7. 错误码与 l10n

- 新稳定错误码（经既有 `RULE_ERR:` 前缀透传）：`official_source_migration_not_allowed`、`official_id_source_conflict`、`official_archive_not_allowed`、`archive_not_found`、`archive_corrupt`；复用的重复错误码：`duplicate_subscription_id`、`version_not_advanced`。
- Dart 在 `auto_subscription_models.dart` 映射为本地化日常短句（中英成对）：`autoSubErrorOfficialMigrationNotAllowed`、`autoSubErrorOfficialIdConflict`、`autoSubErrorOfficialArchiveNotAllowed`、`autoSubErrorArchiveNotFound`、`autoSubErrorArchiveCorrupt`、`autoSubDuplicateCrossSource`、`autoSubOfficialConflict`；稳定码/内部 id 只进入展开诊断，不显示在主要提示。

## 影响（迁移、兼容、测试）

- **不修改冻结 v1**：`docs/rules/rule-pack-v1.md`、`rule-pack-v1.sha256`、`test-vectors/*.json`、`examples/**`、Skill 冻结副本字节不变；新增测试向量独立放在 `crates/rstar-autoparse/tests/fixtures/source-priority-cases.json`，不混入冻结套件。`docs/rules/README.md` 因 `check-rule-skill.sh` 对 `docs/rules/**` 整体冻结哈希，本卡未改其字节（覆盖层链接以本 ADR 与规范目录索引为准）。
- **不改 schema / 备份格式 / 依赖**：无 schema 迁移、无 `pubspec.lock` 变化、无新 Rust/pub 依赖；来源偏好为设备本机文件，不参与 `.rstar` 备份；归档只在 App 私有规则目录内，不参与订阅生效扫描。
- **公共边界**：Bridge 新增 5 个 API 与 3 个 DTO（`RuleSourcePreferenceItemDto`/`RuleSourcePreferenceDto`/`RuleSubscriptionArchiveDto`），仅经既有 FRB 生成器重生成绑定，并重编双 ABI `librstar_bridge.so` 与刷新 `scripts/native-artifacts.lock`；既有 `import_rule_subscription` 签名不变，仅收紧 duplicate/official 判定并新增归档写入。
- **兼容/迁移**：旧安装已有的官方白名单订阅继续视为同源；非白名单旧来源不自动改 URL，由用户确认迁移或删除；旧版本偏好/覆盖文件不动。
- **测试**：
  - Rust 单元/集成：`crates/rstar-autoparse/src/source_priority.rs`、`crates/rstar-autoparse/tests/source_priority_cases.rs`（精确/最长前缀、a11y/notice/OCR 候选排序、首选无匹配/版本不匹配回退、禁用不切换）；`crates/rstar-bridge/src/source_priority.rs`（原子写/清理 key/损坏/超限/非法 key/pack id warning）；`crates/rstar-bridge/src/subscription.rs`（四条白名单常量与官方身份、迁移白名单内/外、归档上限 3/损坏/恢复降级/保留元数据、duplicate file→file/跨来源/官方例外/低版本拒绝）。
  - Dart：`app/test/auto_rules_gateway_test.dart`（偏好转发/错误透传、迁移/归档/恢复状态更新）；`app/test/auto_rules_page_test.dart`（多来源列表/冲突提示/详情内部标识/选中写偏好/自动清除/失效回退/损坏告警/写失败保持原选择/导入重复跨来源与官方冲突/白名单同源放行）；`app/test/auto_subscription_page_test.dart`（迁移确认/取消/成功重拉官方链/拒绝不动旧 URL/非白名单旧来源只提示不迁移；归档恢复确认/默认暂挂/历史记录/重新开启/损坏拒绝）。
  - 门禁：`scripts/check-rules-feed.sh` 强制断言 Rust `OFFICIAL_FEED_URLS`/`KNOWN_OFFICIAL_SOURCE_URLS` 与 Dart `kOfficialFeedUrls`/`kKnownOfficialSourceUrls`/`officialUrl` 逐项一致；完整 `bash scripts/gate.sh` 通过。

## 备选与否决理由

- **改冻结 v1 规则包/求值器支持多来源优先级**：会破坏冻结契约与已有向量；选择设备本地覆盖层 + 纯排序辅助，v1 语义不动。
- **把来源偏好写进订阅 wrapper 或 `.rstar` 备份**：会把设备/用户偏好与包内容耦合，且恢复备份可能悄悄改变规则来源；保持本机文件并明确提示不进备份。
- **首选来源命中后无匹配/被禁用就自动切下一个来源**：会让用户的禁用决定失效或造成来源不可预测；只重排候选顺序，禁用由求值层阻断，不切换。
- **允许任意 URL 迁移官方订阅**：会绕过官方白名单链与镜像身份约束；迁移只接受 Rust 内置四条白名单，且不接受调用方传入列表。
- **恢复旧版后保持自动更新开启**：下一次检查会立刻升回最新版，使恢复形同虚设；默认暂挂官方自动更新并提示，用户可显式重新开启。
- **归档无限保留或仅保留当前版本**：无限保留占空间，无归档不能回退；保留最近 3 个有效版本，优先保留当前版本与目标恢复版本。

## 回滚

- 来源偏好：删除 `<rules_dir>/source_priority.json` 即可回到全自动顺序；移除 UI/读取入口不影响已有订阅与覆盖。
- 官方迁移/归档：仅新增 Bridge API 与私有归档目录；回滚代码后旧订阅仍可读取，归档目录可安全清理，不影响 v1 规则包、覆盖或备份格式。
- 若需整体回退 77-B，保留 77-A 的 `rules_update_state.json` 与官方卡；Dart 旧版本不读取来源偏好/归档，按既有订阅列表与自动顺序运行。

## 2026-12-26 注：V2-6 r3 替代口径

按 [ADR-0102](ADR-0102-rule-pack-v2.md) 的 r3 单轨定调，官方源改为同序 4 条 `rules-feed/v2/` URL；删除 `migrate_official_subscription_source` 与 `official_source_migration_not_allowed`，仅保留占用官方 ID 的冲突防护和删除后重装提示；官方归档仅接受并恢复 `schema == 2`、`minEngine == 2` 的包，`schema == 1` 与错误 `minEngine` 按 `unsupported_schema` 拒绝且不落归档。上文相关历史实现与迁移表述由本节替代，其余来源优先级、覆盖层和归档元数据保留口径不变。
