# 随包官方 v2 种子升级路径矩阵（V2-6S 初始表）

> 范围：`SSRYLJRSS/v2-6s`（基线 `409f8c1b`，含 V2-6）。本表是实施时的初始矩阵，证据区分
> **纯 Dart / Widget 合成验证**（`app/test/`）与尚未执行的 **模拟器 / 真机** 格；未跑格明确标注，
> 不把合成数据结果当作设备实测。种子版本为 `v3`（`schema 2` / `minEngine 2` / 10 App / 29 场景 /
> 38 规则 / 304,862 B）。

> **归档说明（ADR-0114，2027-01-01）**：表 A/B 与 V2-6S/V2-7 各节是 v3/v4 时点（10 App / 29 场景 / 38 规则 / 304,862 B、191 例 golden、38/38 审计、202 simulate）的历史证据，原表保留不改；当前 v5（version 5 / 4 App / 15 场景 / 41 规则 / 186,202 B、86 例 golden、64/64 审计、225 validation + 210 simulate）实测见文末「V5 / ADR-0114」节。

## 表 A：升级前已有状态

不存在组合标 `N/A`：新装与 v1.91 都没有 `rules_update_state.json`，所以初始 `consentDecision`
只能是 `none`；撤回不可能先于首次同意。

| # | 升级前状态 | `rules_update_state.json` | 磁盘官方 wrapper | 首启期望 | 验证类别 |
|---|---|---|---|---|---|
| A1 | 新装 | 无 | 无 | 安装种子 v3；置 `seedBootstrapDone=true`、`installed=true`、`importedVersion=3`、`firstImportPending=false`，追加 `imported` 历史（`sourceHost=""`） | Dart/Widget 已测 |
| A2 | 新装 + 首启同意 | 无 → `agreed` | 无 | 先装种子 v3，再按 gate/due 进入既有网络流程；`acceptConsent(triggerImport:true)` 直接检查（不吃 `autoUpdate`/due/backoff，仍受 gate+同意约束） | Dart/Widget 已测 |
| A3 | 新装 + 首启拒绝 | 无 → `declined` | 无 | 种子 v3 可离线使用并置标记；零 v2 请求、不再自动弹窗 | Dart/Widget 已测 |
| A4 | 新装 + agreed/declined/withdrawn | — | — | `N/A`（无状态文件） | — |
| A5 | v1.91（无占用） | 无 | 无 v2 wrapper；无 `rstar.official` 占用 | 同 A1：首次安装种子 v3 | Dart/Widget 已测（合成升级） |
| A6 | v1.91 / 77-A：v1 官方 URL 占用 `rstar.official` | 无 或旧 state | 有效 `rstar.official`，`sourceUrl` 为 v1 官方 URL 或非白名单 | **P1 冲突**：不覆盖、不删、不置标记，保留旧来源警示；用户删除占用者后下次入口安装种子 | Dart/Widget 已测（合成占用） |
| A7 | v1.91 / 77-A：文件来源占用 `rstar.official` | 无 或旧 state | 有效 `rstar.official`，`sourceKind=file`（或 `sourceUrl` 为空） | 同 A6 冲突 | Dart/Widget 已测 |
| A8 | 77-A：合法 v2 低版（如 v2） | 任意 | 有效、白名单 v2 URL、link | adopt 不覆盖：`installed=true`、`importedVersion=2`、标记 true，保持原版本/启用态；离线保持 v2；在线+同意+due 且远端更高才严格前进 | Dart/Widget 已测 |
| A9 | 77-A：合法 v2 同版（v3） | 任意 | 有效、白名单、link、v3 | adopt 不覆盖；离线保持 v3；在线同版 → `up_to_date` | Dart/Widget 已测 |
| A10 | 77-A：合法 v2 高版（如 v5） | 任意 | 有效、白名单、link、v5 | adopt 不覆盖、不降级；远端候选更低 → `up_to_date` | Dart/Widget 已测 |
| A11 | 77-A：合法 v2 停用 | 任意 | 有效、白名单、link、`enabled=false` | adopt 不重新启用；`runDue` 不自动更新 | Dart/Widget 已测 |
| A12 | 77-A：损坏 wrapper（`fileKey==sha256('rstar.official')`，invalid） | 无标记（false） | 损坏文件 | 视为无有效官方：安装种子 v3（记录损坏快照供失败回滚）；成功后损坏文件被替换 | Dart/Widget 已测（快照/回滚） |
| A13 | 77-A 旧态无标记、`installed=true`，但 wrapper 已缺失 | 有旧 state，无 `seedBootstrapDone` | 无 | 首次运行仍安装一次种子并落标记（旧态无法可靠区分“从未 bootstrap”） | Dart/Widget 已测 |
| A14 | V2-6S 已 bootstrap 后用户删除官方订阅 | 标记 true | 无 | `alreadyDone`：零 list/写/网络，不复活种子 | Dart/Widget 已测 |
| A15 | V2-6S 已 bootstrap 后用户停用官方订阅 | 标记 true | 有效、停用 | `alreadyDone`：保持停用 | Dart/Widget 已测 |
| A16 | V2-6S 已 bootstrap 后用户撤回同意 | 标记 true、withdrawn | 有效（可启用） | `alreadyDone`：保持撤回、零 v2 请求；本地包仍可用 | Dart/Widget 已测 |
| A17 | 清应用数据 / 删状态文件 | 无 | 无（清数据后） | 等同新装，重新安装种子一次 | 逻辑覆盖；模拟器未跑 |
| A18 | 备份恢复出合法官方 wrapper | 可能无标记 | 有效白名单 v2 | 下次 `ensureOfficialSeedInstalled` adopt 并补标记，不覆盖 | 逻辑覆盖（备份恢复本身未在本卡改动） |
| A19 | v2 归档恢复（仅 `OfficialArchiveGateway`） | 标记 true | 恢复为旧 v2 版本、暂挂自动更新 | 种子不覆盖、不重新启用；归档恢复与种子互斥于 `_opBusy` | Widget 已测（归档既有路径） |

## 表 B：本次首启动作与网络

分格轴：`{在线, 离线} × {稍后/拒绝, 同意, 同意后再撤回} × {种子成功, 种子失败}`。另：任意状态但
应用 `NetworkGate` 总开关关闭 → 零 v2 请求（本地种子仍安装）。"请求次数"指 v2 URL 的 4 镜像 GET
（每次检查 1 轮 = 最多 4 个请求；全部失败在 `FakeFetcher.urls` 中计 4 条）。

| # | 网络 | 同意状态 | 种子 | 动作 | wrapper 期望 | marker / installed / importedVersion / firstImportPending | v2 请求次数/轮次 | 38/38 | 验证类别 |
|---|---|---|---|---|---|---|---|---|---|
| B1 | 在线 | 稍后/拒绝 | 成功 | 先本地装种子；不弹/已拒绝后不联网 | 种子 v3 | `true / true / 3 / false` | 0 | 成立（种子） | Dart/Widget 已测 |
| B2 | 在线 | 稍后/拒绝 | 失败 | 种子失败不伪造状态；不联网 | 无（原占用者若存在保留） | `false / false / 0 / false` | 0 | 不成立（无本地包；占用者按原样） | Dart/Widget 已测 |
| B3 | 在线 | 同意 | 成功 | 装种子 v3；若总开关+自动更新开且 due（全局初始为 0）则同次 4 镜像检查；远端 v4→更新，同版→`up_to_date`，不可达→保留 v3+退避；`acceptConsent(triggerImport:true)` 立即检查 | 种子 v3（或远端更新后 vN） | `true / true / 3（或 vN） / false` | 1 轮（4 个）；未到期/自动更新关/退避中 0；新同意触发 1 轮 | 成立（种子）；远端成功按远端 | Dart/Widget 已测 |
| B4 | 在线 | 同意 | 失败 | 种子自身零写入；既有网络路径仍可导入远端 | 无（网络成功→远端 vN；失败→无） | 种子失败时 `false / false / 0 / true`；网络成功按远端 | 总开关/到期/新同意时 1 轮；否则 0 | 仅远端成功时按远端成立 | Dart/Widget 已测 |
| B5 | 在线 | 同意后再撤回 | 成功 | 先装种子 v3；撤回后零请求、不弹窗 | 种子 v3（保留可用） | `true / true / 3 / false` | 0 | 成立（种子） | Dart/Widget 已测 |
| B6 | 在线 | 同意后再撤回 | 失败 | 种子失败无写入；撤回状态保持、零请求 | 无 | `false / false / 0 / false` | 0 | 不成立 | Dart/Widget 已测 |
| B7 | 离线 | 稍后/拒绝 | 成功 | 本地装种子 v3；零请求 | 种子 v3 | `true / true / 3 / false` | 0 | 成立（种子） | Dart/Widget 已测 |
| B8 | 离线 | 稍后/拒绝 | 失败 | 种子失败无写入；零请求 | 无 | `false / false / 0 / false` | 0 | 不成立 | Dart/Widget 已测 |
| B9 | 离线 | 同意 | 成功 | 本地装种子 v3；若 `NetworkGate` 开且 due/退避到点/新 `acceptConsent(triggerImport:true)`，按 4 镜像尝试并失败，保留种子 v3 并记失败/退避；未到期/退避中/自动更新关 → 0 | 种子 v3（保留） | `true / true / 3 / false` | 到期/新同意：1 轮（4 次，全失败）；否则 0 | 成立（种子） | Dart/Widget 已测 |
| B10 | 离线 | 同意 | 失败 | 种子自身无 wrapper/marker/installed/成功历史；到 due/新同意时 4 镜像尝试失败并记退避；未到期 0 | 无 | `false / false / 0 / true`（失败写入不置 installed） | 到期/新同意：1 轮（全失败）；否则 0 | 不成立 | Dart/Widget 已测 |
| B11 | 离线 | 同意后再撤回 | 成功 | 本地装种子 v3；撤回后零请求 | 种子 v3 | `true / true / 3 / false` | 0 | 成立（种子） | Dart/Widget 已测 |
| B12 | 离线 | 同意后再撤回 | 失败 | 种子失败无写入；撤回后零请求 | 无 | `false / false / 0 / false` | 0 | 不成立 | Dart/Widget 已测 |

## 关键期望与证据行（①–⑥）

| # | 期望 | 证据（测试/脚本） | 状态 |
|---|---|---|---|
| ① | 无冲突且种子有效 → 安装 v3；已有合法官方（低/同/高、停用）adopt 不覆盖，离线保原版，只有在线+同意+due 且远端更高才前进 | `official_seed_bootstrap_test.dart`：安装/adopt 各版本与停用、在线 runDue v4/同版；`rules_feed_scheduler_test.dart` 既有多镜像 | PASS（合成） |
| ② | 请求次数分格：离线+未同意/拒绝/撤回或总开关关 → 0；离线+已同意且 gate 开、到 due/退避到点/新同意 → 4 镜像失败并保留本地包、记退避；未到期/退避中 → 0 | `official_seed_bootstrap_test.dart`：`runDue` 离线+已同意到期、拒绝/撤回/总开关/自动更新/退避/近期成功 0 请求、`acceptConsent` 离线 4 镜失败；`network_gate` 既有 | PASS（合成） |
| ③ | 种子成功后立即检查语义：全局时间字段保留、初始全 0 且同意+在线+开关开时 due=0 同次 4 镜像；远端 v4→updated、同版→up_to_date、不可达→保留 v3+退避；`acceptConsent(triggerImport:true)` 立即检查不吃 autoUpdate/due/backoff | `official_seed_bootstrap_test.dart`：种子后 checkOfficial/runDue 在线 v4/同版、acceptConsent 立即检查忽略 autoUpdate/退避 | PASS（合成） |
| ④ | 种子损坏三格分开断言：离线/未同意/拒绝/撤回 → 无 wrapper/marker/installed/成功历史；已同意+在线+due/新同意 → 既有网络可另行导入远端或失败；离线+已同意到 due/新同意 → 尝试失败但种子自身仍零写入 | `official_seed_bootstrap_test.dart`：种子损坏零写入、`checkOfficial` 继续导入远端 v4、`runDue` 离线失败仍保留种子自身无成功记录（另 B 表分格） | PASS（合成） |
| ⑤ | 77-A 旧态无 marker 且 `installed=true` 但 wrapper 缺失 → 首启装种子一次并落标记；仅 V2-6S 之后删除/停用/撤回不复活 | `official_seed_bootstrap_test.dart`：77-A 旧态用例、删除/停用/撤回用例 | PASS（合成） |
| ⑥ | 冲突保留占用者+marker false+警示，删除后下次入口装种子；清数据重装；归档与种子共存；低版离线不升；disabled 不自动更新；回滚两路（快照非空恢复逐字节旧字节且不新增合法官方；快照为空删除/reload 无残留；两路无 marker/成功历史） | `official_seed_bootstrap_test.dart` 冲突/删除重试/回滚两路/save 失败；`auto_subscription_page_test.dart` P1 冲突删除后重装；`auto_rules_page_test.dart` 既有归档用例 | PASS（合成） |

## 回滚矩阵（种子导入/重载/校验/保存失败）

| 失败点 | 导入前快照 | 期望 wrapper | 期望 marker/installed/历史 | 证据 |
|---|---|---|---|---|
| `importOfficialPack` 抛错（Rust 拒绝等） | 空（`officialFileKey` 无文件） | 删除官方订阅并 `reloadOfficialState`；无 `fileKey==officialFileKey` 残留、无合法官方 | 无 marker/installed/成功历史 | `official_seed_bootstrap_test.dart` 已测 |
| `importOfficialPack` 抛错 | 非空（损坏/旧字节） | `writeSubscriptionWrapperBytes` 恢复后逐字节 `== snapshot`；无新增合法官方 | 无 marker/installed/成功历史 | 已测 |
| `reloadOfficialState` 抛错 | 空 | 删除 + reload；无残留 | 无 marker/installed/历史 | 已测 |
| 导入后重列校验不符（fileKey/valid/id/source/version） | 空或非空 | 按对应快照路径回滚 | 无 marker/installed/历史 | 已测（`seed_verify_failed`） |
| `_store.save` 抛错 | 空 | 内存保持旧值；删除并 reload；wrapper 无残留 | 无 marker/installed/历史 | 已测（`save_failed`） |

## 验证状态

| 项 | 结果 | 说明 |
|---|---|---|
| 指定 Dart 测试 7 文件 | PASS | `official_seed_bootstrap_test.dart` + `rules_update_state_test.dart` + `rules_feed_scheduler_test.dart` + `app_shell_test.dart` + `auto_subscription_page_test.dart` + `auto_rules_page_test.dart` + `photo_package_test.dart`（§0.1 冻结文案未改） |
| 全量 `flutter test` | PASS（1948 passed，140s） | 由 `bash scripts/gate.sh` 实跑；未改 Rust/bridge/FRB/`.so` |
| `cargo test -p rstar-bridge` | PASS（575 passed，141.64s） | 未改 Rust/bridge/FRB/`.so` |
| `bash scripts/check-rules-feed.sh` | PASS | 新增 `seed asset whitelist / byte-copy / sha / marker` 段通过；v1/v2 既有断言全保留 |
| `bash scripts/check-docs.sh` | PASS | 文档链接有效 |
| debug APK 种子资产段 | PASS | `flutter build apk --debug --no-pub` 产物 168,789,688 B；`bash scripts/verify_release_apk.sh --seed-assets-only app/build/app/outputs/flutter-apk/app-debug.apk` 输出 `OK: 种子资产段（恰两份、逐字节等于 rules-feed/v2、SHA 匹配）` 与 `种子资产段检查通过` |
| 种子 APK 体积 | 实测 | 解压：`official.json` 304,862 B + `official.sha256` 80 B = 304,942 B；压缩（Defl:N）：36,107 B + 72 B = 36,179 B；差值 268,763 B（debug APK） |
| 正式 release APK（签名/ABI/版本/资产段） | **UNVERIFIED** | 未正式构建/签名 release APK；签名与版本是分发门 |
| 模拟器（api34）清数据/在线/离线/同意/拒绝/撤回/冲突/回滚 | **未跑** | 由协调者实测；合成单测/Widget 已覆盖逻辑，不伪造模拟器/真机结果 |
| 真机实测 | **未跑** | 同上；真实账本/真机不在本卡范围 |
| `check-rules-feed.sh --remote` / 正式发布 v2 feed / 2.0 | **未执行** | 待 owner 授权与发布流程 |
| 完整 `bash scripts/gate.sh`（不跳 native） | **GATE PASS**（698s / 约 11 分 38 秒） | 22 步全 PASS；`cargo 用例数 1333（floor 1225）`；`check-native` 未跳过；结束时自动恢复被镜像改写的 `app/pubspec.lock` |

## V2-7 C 追加（本分支 `SSRYLJRSS/v2-7`；A `c07a80af`、B `62e2421c`）

> 以下只记本树上实测的本地证据；设备/正式发布仍为 UNVERIFIED。V2-6S 初始表与验证状态原样保留为历史。

### 本树实测（在 B 提交的最终树运行，不跳步骤）

| 项 | 结果 | 说明 |
|---|---|---|
| 完整 `bash scripts/gate.sh` | **GATE PASS**（22 步全 PASS，各步用时之和约 630s） | 不设 `GATE_SKIP_ANDROID`，`check-native` 未跳过；结束时自动恢复被镜像重写的 `app/pubspec.lock`；日志 `target/v2-7/logs/b-gate.log`（不提交） |
| `cargo test --workspace` | PASS（1126 用例，floor 1126） | autoparse 122 + 集成 1/1/2/4/5/1、bridge 576、core 28、storage 271 及其余集成用例；floor 由 1225 一次性调为 1126（见 ADR-0101） |
| `flutter test` | PASS（1951 通过） | 较 V2-6S 的 1948 增加空规则/入口用例；`photo_package_test.dart` 未改仍回归 |
| 官方 v2 golden | PASS（191/191） | `official_feed_golden` 2 tests：191 条用例全字段匹配 + `ocrRows` 静态断言 |
| v1 审计 | PASS | `audit-v1 --check`：38 cases（10 apps / 29 scenes / 37 scene+mode），冻结 result 与报告零改动 |
| v2 审计 | PASS（38/38 `v2Covered`，3-way diffs=0） | 纯 v2 runner（`compat_rules: None`、无 builtin），冻结 `rules-source/expressiveness-v2-result.json` 与 `docs/reports/v2-expressiveness-audit.md` 字节不变 |
| v2 parity | PASS | 228 validation / 202 simulate，Rust == Python == expect |
| 规则源边界扫描 | PASS（0 matches） | dry-run 保留 9 文件 0 命中；全根 77 文件 0 命中；`check-rules-feed.sh` 已接入 |
| `check-native.sh` | PASS | 双 ABI 各 4 个 LOAD 段全部 Align `0x4000`；15 个 JNI 名称集合一致；15 个声明签名摘要 `ef127e0deff976ab71e36036601d981c08a1761262410aa2ce6bb211cf7747c1` 未变；Java 209 行上限 |
| 双 ABI 重编 | 完成 | `cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release`；arm64-v8a 5,026,128 B SHA-256 `0c2989baee79db6f8b763a4985153eb19e45319c65c3f527dac0907202b4dbe6`；x86_64 6,188,536 B SHA-256 `ca970bbab0428881031693075a0cba2ebe399f32ed5dc2b8b283fd51de21acaf`；`scripts/native-artifacts.lock` 由 `sha256sum` 生成并 `-c` 通过 |
| `cargo ndk … check -p rstar-bridge` | PASS | arm64-v8a 与 x86_64 双目标 |
| `check-docs.sh` | PASS | 新 ADR 与互引有效 |

### 尚未实测（UNVERIFIED / 未跑）

| 项 | 状态 | 说明 |
|---|---|---|
| api34 模拟器矩阵（清数据新装；离线/在线 × 同意/拒绝/撤回；种子有效/坏 SHA；合法 v2 低/同/高、停用、损坏；官方 id 冲突；删除后冷启不复活；v2 归档恢复/last-good/坏候选回滚；v1 归档拒绝；77-A 旧 marker；无规则 UI；升级/回滚） | **部分 PASS（debug-sim）/其余 UNVERIFIED** | 协调者只实测下方“协调者 api34 实测”列出的重点格；其余（坏 SHA、高低版本、官方 id 冲突、v2 归档恢复/last-good/坏候选、v1 归档拒绝、77-A 旧 marker、离线/在线完整组合）仍 UNVERIFIED，不得把部分实测当全矩阵通过 |
| SQLite 对账（每格 debug 三件套或 `.rstar` 导出） | **部分 PASS（debug-sim）/其余 UNVERIFIED** | 协调者对无规则空态格做 WAL 三件套同快照 tar，`PRAGMA integrity_check=ok`、`details=0`；其余格与真机 `.rstar` 导出未测 |
| 正式签名 release APK（签名/ABI/版本/资产段）与同签覆盖升级/回滚 | **UNVERIFIED** | Owner 2026-12-27 指示测试合并后不发布 Release；未构建/签名 release，未执行同签覆盖升级/回滚 |
| v2 四镜像 + `rules-feed-v2` 五资产发布、`check-rules-feed.sh --remote` | **UNVERIFIED/延后** | Owner 2026-12-27 明确不发布 Release；`rules-feed-v2` GitHub Release 尚未创建、`--remote` 未执行（v2 raw/jsDelivr 已可读取） |
| 真机实测 | **UNVERIFIED** | 真实账本/真机不在本卡范围 |

> 结论（Owner 2026-12-27 决定后）：Owner 已确认 ADR-0101 并授权测试完成后合并 `main`，**不发布 Release**（`rules-feed-v2` 五资产、`--remote`、正式签名 release 与同签升级/回滚延后）。本表只把实际跑过的项记 PASS；`debug-sim` 不能替代正式 release 证据，不宣称 77-C 已发布或 2.0 已发布。

### V2-7 实现复核修复后（最终树复跑）

> 以下为两路复核（opencode2 APPROVE 附 N、codex CHANGE B1/B2）修复后的最终树实测；此前 B/C 树记录保留为历史。

| 项 | 结果 | 说明 |
|---|---|---|
| 详情可达性修复（B1） | 已修 | 详情入口/守卫改按 `scenes.isNotEmpty`（`appHasScenes`）：订阅场景全关（`activeModes=[]`）仍可进入/留在详情并重新开启；`catalogHasActiveRules` 仍按 `activeModes` 控制无规则提示卡；系统无场景行仍跳订阅页；无规则 CTA 按钮命中区在 320×640 下实测可点且不误触应用行 |
| 新增回归 | PASS | Dart +3 widget 用例（场景全关仍可进详情并重开、详情关闭最后一个场景不落空态可重开、无规则 CTA 命中区），`auto_rules_gateway_test` 增 `appHasScenes`/场景全关断言；Rust +1 `notification_gate_reason_wins_without_subscriptions_or_match`（gate 阻断 + 零订阅/零命中仍 `NotificationGate` 且无草稿） |
| `gen-official-feed-golden.sh` 演练 | PASS（零 diff） | 固定归档 `b2586fc9`；`--inputs <git LF 临时副本> --out <工作树外临时文件>` 生成 191 cases / 300,142 B，SHA-256 `13da1ad806929ed9ab5d106c8d1cad813bf0e9661439d6209636fbc2ac879078`，与 `git show HEAD:crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json` 逐字节一致；冻结 golden 未改 |
| 完整 `bash scripts/gate.sh`（最终树，不跳步骤） | **GATE PASS**（22 步全 PASS） | `cargo 用例数 1127（floor 1126）`、`flutter test` 1954、官方 golden 191/191、v1/v2 审计与 228/202 parity 保持、`check-native` 未跳过；文档 `check-docs.sh` 通过 |

### V2-7 协调者 api34 实测（debug APK，`PASS(debug-sim)`；不是正式 release 证据）

- 设备：`emulator-5554`（Android SDK 34，x86_64，640×1136 逻辑屏）；仅 debug APK（D `3e496169` 树构建，`app/build/app/outputs/flutter-apk/app-debug.apk` 168,595,048 B），包 `com.cxincx.rstar_flutter`；只用合成/空数据，不触真机或真实账本。
- 入口与同意：fresh install 启动经货币提示、“联网获取汇率”隐私弹窗（取消）后，出现“官方规则联网说明”同意弹窗，三条范围文案、`/rules-feed/v2/`、10 应用/29 场景/38 规则与“暂不同意/同意并继续”按钮/顺序正确；点“暂不同意”后不发起规则网络更新。
- 拒绝同意仍用种子：`run-as` 读 `files/rules_update_state.json`：`consentDecision=declined`、`official.installed=true`、`seedBootstrapDone=true`、`importedVersion=3`、`lastAttemptMs=0`、`updateHistory[0].result=imported`、`version=3`、`sourceHost=""`；`files/rules/subscriptions/*.json` 有 `rstar.official` v2 包（`enabled=true`）。
- 无规则空态：在 debug 数据中移除规则包（保留 `seedBootstrapDone=true`）重启后，规则页显示“当前没有可用规则，不会自动生成账单”卡与“系统采集开关只控制采集，自定义覆盖不会提供规则；请到订阅页导入规则包或获取官方规则。”说明；各系统行显示“暂无可用规则”；点“打开订阅”真实切到订阅页签（未被下方行遮挡）。无崩溃、无假成功。
- 详情可达性（D 修复后）：官方规则订阅“支付宝（5 个场景）”详情逐个关闭 5 个场景（含最后一场景“账单详情 / 支付成功（截图）”）过程中详情页不落空态；返回列表该行显示“暂无可用规则”后再次点入仍可打开详情并重新开启场景（实测 1/5、5/5 可恢复）。
- SQLite 对账（无规则空态格）：`am force-stop` 后 `run-as` 同一快照 `tar` 取 `ledger.db`/`-wal`/`-shm`（三件套均存在，tar 含主库），解包打开：`PRAGMA integrity_check = ok`，`details = 0`、`accounts = 1`；未产生自动记账草稿。
- 仍未跑/延后：离线/在线 × 同意/拒绝/撤回完整组合、坏 SHA 种子、合法 v2 低/同/高/停用/损坏、官方 id 冲突、删除后冷启不复活、v2 归档恢复/last-good/坏候选回滚、v1 归档拒绝、77-A 旧 marker、`.rstar` 导出、正式签名 release 与同签覆盖升级/回滚、真机；`rules-feed-v2` Release/`--remote` 按 owner 指示暂缓，不执行 `--remote`。

## V5 / ADR-0114 实测（2027-01-01，事项 144；`SSRYLJRSS/rules-v3-plan`）

> 以下只记本树实测的本地证据；`PASS` 均来自实际运行输出（日志在 `target/v3-work/logs/`，不提交）。设备/正式发布仍为 UNVERIFIED。上文 V2-6S/V2-7 各表与 api34 实测保留为历史（v3/v4 时点）。

### 本树实测（提交树，不跳步骤）

| 项 | 结果 | 说明 |
|---|---|---|
| `build-rules-feed.py --feed v2` | PASS | `official.json` **186,202 B**（SHA-256 `58801a10820d3066d0709bca0b542855d073245829066fead81738457d5da412`）、`official.sha256` 80 B、`official.check.json` 36 B（`{"id":"rstar.official","version":5}`）、`CHANGELOG.md` 4,481 B、`README.md` 2,501 B、`release-assets.sha256` 403 B；`rules-feed/v2/**` 与 `app/assets/official-v2/**` 逐字节一致（`cmp` OK） |
| 官方规则源 v5 | PASS | `version: 5` / `schema: 2` / `minEngine: 2`；**4 App / 15 场景 / 41 规则**（支付宝 7、微信 27、京东 4、美团 3）；微信旧版组 `codes.max: 3239`（6 条旧 a11y）+ 无约束组（17 v3 OCR + 2 旧英文 OCR + 2 v3 通知）；`ocr.lines` 带 `sort:"ocrRows"` **65** 处 |
| `validate_rule_pack.py --all-errors --lint --json` | PASS | 输出 `{"ok":true,"warnings":[]}`（0 错 0 告警） |
| `simulate_rule_pack.py --batch <v5-fixtures> --check-expect --summary` | PASS | 45 例（v3 45 条迁移；`alipay_notice_receive_gate_blocked` 改成正例 `alipay.notice.receive_success` / 1234 分收入），`共 45 例，失败 0 组。` |
| `self_test.py --root .` | PASS | 输出 `PASS`（含 `codes.max` 退役组零告警检查） |
| `check-rule-v2-parity.py --all` | PASS | `--validation: PASS (225 cases, Rust == Python == expect)`；`--simulate: PASS (210 simulate cases, Rust == Python == expect)` |
| 官方表达力审计 `audit-v2-expressiveness.py --check` | PASS | 64 cases（4 apps / 15 scenes / 27 scene+mode）、64 `v2Covered`、0 partial、0 excluded、3-way diffs=0；pack=41 rules / 186,202 B / SHA-256 `58801a10…`；`--write` 重生成 `rules-source/expressiveness-v2-result.json` 与 `docs/reports/v2-expressiveness-audit.md` |
| 官方 v2 golden（v5 回归集） | PASS | `official_feed_golden` 2 tests：v5 golden **86/86** 全字段匹配（京东 11 + 美团 9 + `v3.*` 45 + `baseline38.wechat.a11y.*` 6 + `v5_routing.*` 7 + `v5_overrides.*` 8）；`ocrRows` 静态断言 65 处（下限 65） |
| v1 审计与冻结边界 | PASS | `audit-v1 --check` 38 cases 保持；`docs/rules/` 9 个 v1 冻结文件、`rules-feed/v1/**`、`scripts/rule_v1_legacy/` 零改动（`check-rule-skill.sh` 9 项 v1 摘要未变） |
| `check-rule-skill.sh`（先 `git add -A`） | PASS | 冻结基线 20 文件（v1=9、v2=11）一致；规则作者 2.2.1 包 35 文件；`self_test PASS`；SkillHub 合规与过滤布局回归通过；`zero v1 residue`；`check-rule-skill: PASS` |
| `package_skillhub.py --check` / `sync_skill_repos.py --check` | PASS | rule-author 2.2.1（35 files，3,332,524 bytes，`content_sha256 b3f450278968c8a050d7a1a122c606c0b996086864dd3ec29ee412d0e99f12f1`，SHA256SUMS 34 项）；ledger-converter 3.0.1（8 files，`content_sha256 6c3a09d9…`）；两者均 `check: ok` |
| `check-rules-feed.sh` | PASS | v1/v2 本地重建与摘要；v2 断言 `4 apps, 15 scenes, 41 rules, version 5, 186202 bytes (181.8 KiB)`；seed 白名单一致；v2 审计 64/64；rule-source boundary 104 files 0 matches；golden 2 passed；`RULES-FEED CHECK PASS` |
| 双 ABI 重编与 `check-native.sh` | PASS | `cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release`；arm64-v8a `librstar_bridge.so` **5,115,648 B** SHA-256 `c7739cef5a14f068e132558f46fee35811eb3634bbce65f48cf00ba2162d46dc`；x86_64 **6,316,424 B** SHA-256 `f11fee87f159e2c5b9d5342e17695e08f8c2420a0248a064d5371e67bbb5ced3`；`scripts/native-artifacts.lock` 由 `sha256sum` 刷新并 `-c` 通过；`check-native`：4 LOAD 段 Align `0x4000`、15 JNI 名称与声明摘要 `ef127e0deff976ab71e36036601d981c08a1761262410aa2ce6bb211cf7747c1` 未变，通过 |
| `cargo test` 定向回归 | PASS | `rstar-autoparse --lib notification_gate`（2 passed）、`--lib ocr::tests`（29 passed）、`--test official_feed_golden`（2 passed）、`--test expressiveness_oracle`（1 passed）、`--test fixtures`（1 passed）、`rstar-bridge --lib auto::ocr_tests`（42 passed）、`auto::ocr_rb2_tests`（22 passed）、`auto::tests::red_packet*`（8 passed）、`official_v2_compute_sets_snapshot`（1 passed） |
| 完整 `bash scripts/gate.sh`（不跳 native） | **GATE PASS** | 复核修复轮最终树（rebase 到 `origin/main` `566b2a09`，含 ADR-0113）`gate-r5.log` 21 步全 PASS（23:06:19→23:24:33，墙钟 1094s；各步用时之和 1093s）：`cargo fmt --check` 7s、`cargo clippy -D warnings` 1s、`cargo test --workspace` 469s（`cargo 用例数 1196（floor 1160）`）、`check-source` 5s + selftest 31s、`check-write-gates` 1s、`flutter pub get` 5s、`dart format` 8s、`flutter analyze` 38s、`flutter test` 362s（**2175 passed**）、`check-native` 10s（未跳过）、`check-docs` 66s、`check-skill-metadata` 7s、`check-rule-skill` 38s、v1 审计 2s、v2 parity 3s（225 + 210）、v2 audit 8s（64/64）、official v2 golden 1s（2 passed：v5 86 例全匹配 + `ocrRows` 静态断言）、`check-rules-feed` 22s（v1/v2 重建 cmp、86 例重放）、`check-import-skill` 9s；结束时自动恢复被镜像改写的 `app/pubspec.lock`；日志 `target/v3-work/logs/gate-r5.log`（不提交）。同一代码/包树此前 `gate-r3.log` 亦 21 步 GATE PASS（墙钟 1340s：cargo test 622s / 用例 1196、flutter test 389s / 2175 passed）；中间复跑 `gate-r4.log` 20/21 步 PASS，仅 `flutter test` 中未改动的 `wp14_font_scale_migration_test.dart`「跟随系统开关：开启禁用滑块，关闭回到上次固定档」在负载下时序抖动 1 例失败（期望 `fixed_l` 实得 `system`；`target/v3-work/logs/flutter-test-r4b.log` 单文件复跑 20 passed、整包 `flutter test` 复跑 2175 passed）。更早在 `0cbd9708` 基线上（`gate-final.log`、`gate-final3.log`）21 步 GATE PASS（cargo 1196、flutter 2135 passed），中间 `gate-final2.log` 仅未改动的 `cloud_page_rstar_restore_test.dart` 两例既有云恢复用例在负载下时序抖动（单跑 2 passed），均不涉本卡改动 |
| 复核修复轮（oc2-r3） | PASS | rebase 到 `origin/main` `566b2a09`（含 ADR-0113；当时在 `docs/adr/README.md` 保留本卡行与上游 0113 行，本卡 ADR 后于改号轮顺延为 ADR-0114）；`skills/rstar-rule-author/references/{troubleshooting,v2-authoring-guide,v2-fields-quick-reference}.md` 通知闸门文案改为新口径（`NOTIF_DENY_STATUS` 28 词仅「转入」在命中 `NOTIF_RECEIVE_STRONG` 时定向豁免、其余 27 词任何情况绝不豁免、强收款词同时豁免营销词）；`docs/adr/ADR-0114…md` 统一「28 词中仅「转入」在强收款下豁免、其余 27 词绝不豁免」表述；Skill 2.2.1 重打包 35 文件 / 3,332,524 B / `content_sha256 b3f45027…` / SHA256SUMS 34 项一致；validate、simulate、self_test、parity --all（225+210）、check-rule-skill、package_skillhub --check、sync_skill_repos --check、check-rules-feed、check-native、check-docs 复跑全 PASS；完整 `gate.sh` `gate-r5.log` 21 步 **GATE PASS**（cargo 用例 1196、flutter 2175 passed） |
| 改号复核轮（dsh r4） | PASS | rebase 到 `origin/main` `a3024e0f`（含上游 ADR-0112 `.rstar` v5 分域容器/选域恢复 `732207ca`、ADR-0113 与 B1b2 `9a7833af`/`a3024e0f`）；本卡 ADR 顺延改号 **ADR-0114**（`docs/adr/ADR-0114-notice-gate-receive-transfer-in-exemption.md`，仅题头与编号依据行改、正文不变），`docs/adr/README.md` 上游 0113/0112 两行原样保留、本卡行移至其后并改链 0114；`git grep 0112` 逐处把本卡引用改为 0114（CHANGELOG、upgrade-path-matrix、v2-golden-coverage、v2-expressiveness-audit、maintenance/release、docs/rules/v2/README、rules-feed/v2/CHANGELOG、audit-v2-expressiveness.py、build-rules-feed.py、expressiveness-v2-result.json、official_feed_golden.rs 与 official-feed-golden-v5.json），上游 ADR-0112 及其引用零改动；`docs/rules/v2/README.md` 新摘要 `4bee312ccefe77b7c3ae603145426d05d7983925d2f7e687b5593fb80da46b32` 写入 `check-rule-skill.sh` `FROZEN["v2/README.md"]`（冻结基线 20 文件一致）；`build-rules-feed.py --feed v2` 重生成 `rules-feed/v2/**`（`official.json` 不变 186,202 B / SHA-256 `58801a10…`，`CHANGELOG.md` 仍 4,481 B、`release-assets.sha256` 403 B 更新，`app/assets/official-v2/**` 两份资产逐字节一致）；Skill 2.2.1 重打包校验一致（35 文件 / 3,332,524 B / `content_sha256 b3f45027…` / SHA256SUMS 34 项）；关键门禁全 PASS：validate `{"ok":true,"warnings":[]}`、simulate 45 例失败 0 组、self_test PASS、parity --all 225 validation + 210 simulate、check-rule-skill PASS、package_skillhub --check `check: ok`、sync_skill_repos --check `check: ok`、check-docs 通过、check-rules-feed `RULES-FEED CHECK PASS`（4 apps / 15 scenes / 41 rules / version 5 / 186202 B、v2 audit 64/64、golden 2 passed）、check-native 通过（15 符号摘要 `ef127e0d…` 未变） |

### V5 尚未实测（UNVERIFIED / 未跑）

| 项 | 状态 | 说明 |
|---|---|---|
| 真机实测：支付宝「已转入余额」收款、余额宝转入拦截、微信 8.0.81（`versionCode 3240`）路由与 OCR 坐标、微信旧版 a11y | **UNVERIFIED** | 本轮未连真机；旧版 a11y 仅有合成回归（`versionCode <= 3239`） |
| `rules-feed-v2` GitHub Release 首次创建与 `check-rules-feed.sh --remote` | **未执行/待 owner 授权** | 本轮不建 tag/Release、不 push、不执行 `--remote` |
| 正式签名 Release APK 与同签覆盖升级（含新 `.so` 的闸门生效） | **UNVERIFIED/延后** | 需随下一次签名 Release 发版；旧端拉 v5 规则无法解除旧引擎「转入」拦截 |
| 独立 Skill 仓推送（`sync_skill_repos.py --push SSRYLJRSS`） | **未执行/待 owner 授权** | 本轮只做 `--check`；事项 145（2.2.0，已合入 `0cbd9708`）与本卡（2.2.1）合并后由协调者统一推送一次 |
