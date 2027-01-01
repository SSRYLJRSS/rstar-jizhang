# ADR-0114：通知闸门强收款定向豁免与官方规则 v5（4 App）收敛

- 状态：已批准（2027-01-01 owner 批准）
- 日期：2027-01-01
- 编号依据：本卡原按登记时 `docs/adr/README.md` 最新编号 `ADR-0111`（`ADR-0111-floating-panel-layout-and-ime.md`）顺延取号 `ADR-0112`；合入前复核发现上游 `origin/main` 已分配 `ADR-0112`（`ADR-0112-rstar-v5-container-configs-and-selective-restore.md`）与 `ADR-0113`（`ADR-0113-notification-card-ocr-entry.md`），保留上游两份 ADR 及其索引行不动，本决策按 `docs/adr/ADR-01*` 最大编号顺延为 **ADR-0114**（`ADR-0114-notice-gate-receive-transfer-in-exemption.md`）。
- 关联：[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)、[ADR-0099](ADR-0099-official-rule-mirror-fallback.md)、[ADR-0101](ADR-0101-remove-builtin-rules.md)、[ADR-0102](ADR-0102-rule-pack-v2.md)、[ADR-0103](ADR-0103-rule-pack-v2-runtime-clarifications.md)、[ADR-0104](ADR-0104-rule-pack-v2-golden-alignment.md)、[ADR-0106](ADR-0106-auto-disabled-apps-universal-switch.md)、[ADR-0108](ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)

## 取代/修订与沿用

- **局部修订 [ADR-0102](ADR-0102-rule-pack-v2.md) 与冻结规范 `docs/rules/v2/rule-pack-v2.md`**：仅修订通知不可关闭闸门（§5.2、§7.15）以及官方 v2 规则集统计说明（§8.1、§9.1）；`schema: 2`、`minEngine: 2`、11 原语族、单轨 4 URL、双通道发布、OCR 诊断聚合与 P1 包名护栏（ADR-0108）全部沿用不变。
- **沿用 [ADR-0106](ADR-0106-auto-disabled-apps-universal-switch.md) 与 `catalog.rs`**：`CANONICAL_APPS`（10 canonical App 展示名与场景 l10n 映射）继续保留供社区/第三方规则包复用，仅官方规则包 `rstar.official` v5 收敛至 4 个核心 App。
- **不动历史冻结资产**：`docs/rules/` 下 9 个 v1 冻结文件（含 `docs/rules/README.md`）、`rules-feed/v1/**` 与 `scripts/rule_v1_legacy/` 保持零 diff。

## 背景与实机证据

1. **支付宝实机收款通知被引擎硬闸门误杀**：2027-01-01 真机（支付宝 `12.12.68.8000` / `versionCode 212670`）采得收款到账系统通知原文为：
   - 标题：`你已成功收款0.01元（老顾客消费）`（脱敏 fixture `alipay_notice_receive_gate_blocked.case.json` 为 `你已成功收款12.34元（老顾客消费）`）
   - 正文：`已转入余额 会员海报免费领>>`
   - 现行 `subscription_notification_content_allowed`（`crates/rstar-autoparse/src/lib.rs:743`、`skills/rstar-rule-author/scripts/rule_sim.py:284`）在规则求值前无条件拒绝 `NOTIF_DENY_STATUS` 全部 28 词。由于正文含 `"转入"`，合法收款通知直接返回 `notification_gate`，永远无法进入规则层；同一规则仅在脱敏改写正文为 `"已存入余额 收款到账提醒>>"`（`alipay_notice_receive.case.json`）时才能命中产出 1234 分收入。
2. **官方规则 v4 存在实测失配与维护范围过宽**：现行 `official-v2.json`（v4，10 App / 29 场景 / 38 规则 / 304,862 B）中微信 5 条 OCR 全锁死 `names.prefix: "8.0."` 且缺兜底（4 条 `missing_generic_version` 告警），在 owner v3 的 45 条真机脱敏 fixture 上有 14 条失配；且实测微信 **`8.0.81`（`versionCode 3240`）** 全部交易页无障碍树返回 0 节点（`empty_tree`），旧版无障碍与新版 OCR/通知需按版本切分。owner 明确决策官方源只维护 **支付宝、微信、京东、美团（含大众点评）** 4 个 App，其余 6 App 交由社区第三方包适配，并在本轮同步修复引擎通知闸门（Orca 事项 144 选分支 A）。

## 决策

### 1. 通知闸门强收款定向豁免精确算法

保持 `NOTIF_DENY_STATUS` 全部 **28 词**不变（**不移除 `"转入"`**，避免放行余额宝/余利宝/基金/零钱通等非消费转入通知）；28 词中**仅 `"转入"` 在命中 `NOTIF_RECEIVE_STRONG` 时定向豁免，其余 27 词在任何情况下绝不豁免**；同时不扩大 `NOTIF_DENY_MARKETING`（7 词不变）：

- 新增冻结词表 **`NOTIF_RECEIVE_STRONG`**（3 词）：`["已成功收款", "收款成功", "收款到账"]`。**刻意排除**宽泛词 `"入账"` 与 `"的收入"`，防止理财/基金自动转入附带 `"已入账"` 时误触发豁免。
- 冻结词表 `NOTIF_INCOME` 同步增补 `"已成功收款"` → `["收款到账", "收款成功", "已成功收款", "入账", "的收入"]`（目前无运行期调用点，保持规范与词表对齐）。
- `subscription_notification_content_allowed(joined: &str) -> bool` 精确算法（Rust 与 Python 逐字等价）：
  ```text
  received_strong = NOTIF_RECEIVE_STRONG.any(k => joined.contains(k))
  for k in NOTIF_DENY_STATUS:
      if joined.contains(k):
          if k == "转入" and received_strong:
              continue
          return false
  txn = NOTIF_EXPENSE.any(k => joined.contains(k)) or received_strong
  if (not txn) and NOTIF_DENY_MARKETING.any(k => joined.contains(k)):
      return false
  return true
  ```
- **安全不变式**：
  1. `NOTIF_DENY_STATUS` 全部 **28 词**中，仅 `"转入"` 在命中 `NOTIF_RECEIVE_STRONG` 时可被跳过（定向豁免）；其余 **27 词**（`"退款"`、`"退回"`、`"待支付"`、`"待付款"`、`"未支付"`、`"支付失败"`、`"付款失败"`、`"交易失败"`、`"交易关闭"`、`"订单已关闭"`、`"已取消"`、`"验证码"`、`"物流"`、`"派送"`、`"签收"`、`"发货"`、`"账单提醒"`、`"还款"`、`"提现"`、`"转出"`、`"取出"`、`"充值"`、`"提额"`、`"额度"`、`"报告"`、`"收益"`、`"先用后付"`）**在任何情况下绝不豁免**（即使同时命中强收款词也照常拒绝）。
  2. 强收款词与 `NOTIF_EXPENSE` 对称豁免 `NOTIF_DENY_MARKETING`，避免真实收款通知末尾附带 `"点击领消费券/红包"` 广告尾巴被营销闸门误杀；纯营销通知仍由 `NOTIF_DENY_MARKETING` 硬拦。

### 2. 双端实现与共享测试向量（202 → 210 条）

- **Rust 端**：更新 `crates/rstar-autoparse/src/lib.rs`（L743 `subscription_notification_content_allowed`、L767 常量旁新增 `NOTIF_RECEIVE_STRONG`，同步重构 L988–1018 `notification_gate_keywords_match_v2_kernel` 单测以校验 `NOTIF_RECEIVE_STRONG` 与新判定逻辑，杜绝单测内联旧逻辑分叉）及 `crates/rstar-autoparse/src/v2/kernels.rs`（L61 `NOTIF_INCOME` 增词并导出 `NOTIF_RECEIVE_STRONG`）。
- **Python 端**：更新 `skills/rstar-rule-author/scripts/rule_sim.py`（L250 `NOTIF_INCOME`、新增 `NOTIF_RECEIVE_STRONG`、L284 `subscription_notification_content_allowed`）及 `skills/rstar-rule-author/scripts/rule_common.py`（L779–780 `BUILTIN_SPEC_SHA256["rule-pack-v2.md"]`）。
- **共享模拟向量**：在 `docs/rules/v2/test-vectors/simulate-cases.json` 追加 **8 条向量**（总计 **202 → 210 条**），经 `scripts/check-rule-v2-parity.py --all` 严格验证 `expect == Rust == Python`：
  - **放行 3 条**：① 实机支付宝收款 `["你已成功收款12.34元（老顾客消费）","已转入余额 会员海报免费领>>"]`；② 强收款词与 `NOTIF_DENY_MARKETING` 同现 `["你已成功收款5.00元","已转入余额 点击领消费券"]`；③ 收款到账含转入 `["微信支付","收款到账¥6.78，已转入零钱"]`。
  - **拦截 5 条（`notification_gate`）**：④ 余额宝转入；⑤ 理财/基金自动转入且含 `"已入账"`（验证 `"入账"` 不豁免）；⑥ 微信零钱通转入；⑦ 微信零钱提现；⑧ 退款含强收款词与 `"转入"`（验证 `"退款"` 等其余 27 词即便命中强收款词也绝不豁免）。
- **v3 fixture 衔接**：不改 v3 `alipay.notice.receive_success` 的 `when`；`alipay_notice_receive_gate_blocked` 在新闸门下由 `no_match` 变为 `matched`（45 例中仅此 1 例变更、既有 notice 向量 0 回归），转为正例并与 `simulate-cases.json` 去重。

### 3. 冻结规范解冻与校验和刷新范围

本 ADR 获 owner 批准后，仅解冻以下 v2 文件并在同卡刷新摘要（`skills/rstar-rule-author/scripts/rule_common.py` 的 `BUILTIN_SPEC_SHA256["rule-pack-v2.md"]` 与 `scripts/check-rule-skill.sh` 的 5 项 v2 `FROZEN` 摘要同步更新）：

- `docs/rules/v2/rule-pack-v2.md`：**§5.2**（L252 `notice` 闸门表行）、**§7.15**（L681–686 通知闸门冻结词表与定向豁免规则）、**§8.1**（L694 官方中文 OCR 条数统计口径）、**§9.1**（L834 官方 v2 覆盖 4 App 说明）；保持 LF 并重算 `docs/rules/v2/rule-pack-v2.sha256`。
- `docs/rules/v2/README.md`（L13 `202 → 210`、L26 `38/38` 历史进度标注）与 `docs/rules/v2/test-vectors/README.md`（L8/L42 `202 → 210`）。
- `scripts/check-rule-skill.sh`（L69–91 `FROZEN` 清单中 5 项 v2 摘要：`v2/README.md` L80、`v2/rule-pack-v2.md` L81、`v2/rule-pack-v2.sha256` L82、`v2/test-vectors/README.md` L86、`v2/test-vectors/simulate-cases.json` L88）。**9 项 v1 冻结摘要保持零改动。**

### 4. 官方规则 v5（4 App）收敛与微信版本组拆分

- **官方包结构**：`rules-source/official-v2.json` 升至 `version: 5`，收敛为 **4 App / 15 场景 / 41 规则**（18 条旧规则 + 23 条 v3 规则，全部复用 `catalog.rs` 规范 sceneId，删除网商银行/淘宝/拼多多/数字人民币/云闪付/抖音及 14 张无用 `defs.tables` + 2 项无用 `defs.values`，修复京东/美团 4 条通知失真 `examples`）：
  - `apps[0]` 支付宝（4 场景：`alipay.{pay_success,transfer,bill_detail,receive}`；7 规则：旧 3 a11y 无版本限制 + v3 2 OCR + v3 2 通知）；
  - `apps[1]` 微信（6 场景：`wechat.{pay_success,receive,red_packet_receive,red_packet_send,transfer,bill_detail}`；27 规则）；
  - `apps[2]` 京东（3 场景 / 4 规则）；`apps[3]` 美团与大众点评（2 场景 / 3 规则）。
  - 紧凑体积实测 **186,202 B（181.8 KiB / 约 186 KB，以 `scripts/build-rules-feed.py --feed v2` 产物为准，种子/feed/审计/golden 断言统一取该实测值）**，远低于 300 KiB 软目标与 1 MiB 硬上限；`ocr.lines` 带 `sort:"ocrRows"` 共 **65 处**（满足 `>=64`）。
- **`validate --lint` 口径**：仅含 `codes.max` 的旧版本退役组（整个版本对象只有 `codes.max`、无其他约束）视为有意不设泛化组的版本上限组，不再报 `missing_generic_version`（`rule_validate.py`、`references/troubleshooting.md` 同步说明）；其余缺泛化组的形态仍报警。
- **微信版本组拆分决策与风险**：
  - 依据 Android `versionCode` 单调递增与真机实测 `8.0.81 = versionCode 3240`（无障碍 0 节点），设 **旧版组 `{"codes":{"max":3239}}`** 承载 6 条旧 a11y（保 `wechat.a11y.red_packet_{receive,send}` 原 ID 满足 `sourcePolicy` 白名单），精确表达 `< 8.0.81`（不伪造 8.0.80 实测证据）；设 **新版/通用组（省略 `version` → `none` 组）** 承载 17 条 v3 OCR + 2 条旧英文 OCR（去 `"8.0."` 锁）+ 2 条 v3 通知，消除 4 条 `missing_generic_version` 告警。
  - **已识别风险与兜底**：① **缺版本证据设备（`versionCode == null`）**：`matches_version` 对 `codes` 约束缺证据时返回 `false`，自动落入 `none` 组（仅 OCR+通知，6 条旧 a11y 不触发），对新版安全、老机若探测失败则降级为 OCR+通知，用户可在 UI 手选旧版组或开启“忽略版本”；② **国产定制/特殊渠道版号**：若 `versionCode` 与官方 64 位序列不可比，同样靠 UI 手选版本组或忽略版本兜底；③ **手选旧版组边界**：手动选中 `codes.max: 3239` 组时非 OCR 模式不回退 `none` 组（不跑通知），自动模式不受影响；④ **弃用场景旧 `overrides`**：`alipay.ocr_detail`/`wechat.merchant_transfer` 等旧 sceneId 在用户 `auto_overrides.ini` 中成为 stale 项且不自动迁移，安全忽略不阻断并在变更说明提醒用户复核。

### 5. 历史 golden 归档、v5 回归集与审计切换

- 历史 `crates/rstar-autoparse/tests/fixtures/official-feed-golden-v2.json`（191 例，含已删 6 App 36 例与缺 `versionCode` 的 `wechat_lt` 11 例）标为 **v4 内置等价历史归档**，不再用 v5 规则重放旧内置期望。
- 历史文件归档到 `crates/rstar-autoparse/tests/fixtures/archive/official-feed-golden-v2.json`（另归档 `official-v2-v4-oracle.json` 与 `expressiveness-cases-v2-v4.json` 供冻结的 v1 表达力审计继续读取）。
- `crates/rstar-autoparse/tests/official_feed_golden.rs` 切换为 v5 回归集 `crates/rstar-autoparse/tests/fixtures/official-feed-golden-v5.json`（86 例：京东 11 + 美团 9 + v3 45 例[含实机支付宝 `"已转入余额"` 正例] + 微信 `<3240`/`>=3240`/无版本证据路由 7 例与旧 `overrides` stale/禁用用例 8 例，旧版 a11y 用例显式传 `versionCode <= 3239`），`ocrRows` 静态断言下限设为 `>= 65`（实测 65）。
- `rules-source/expressiveness-cases-v2.json` 重建为 64 例（19 条保留 v1 基线用例 + 45 条 v3 迁移用例，覆盖全部 41 条规则），`scripts/audit-v2-expressiveness.py` 断言 4 App / 15 场景 / 41 规则 / 64 例 / 27 场景+模式 / 版本 5 / 186,202 B，`--check` 为 64/64 `v2Covered`、3-way diffs=0；`scripts/check-rules-feed.sh`（删 `apps[1]==mybank`）、`official_seed_bootstrap.dart`、`l10n.dart`（L6392–6393/L12033–12034 `rulesOfficialScopeNote`）及对应测试同步更新为 `version=5 / 4 App / 15 场景 / 41 规则` 与 `--feed v2` 实测字节数（实测 186,202 B / 181.8 KiB）；`scripts/test-floor.txt` 保持 `>= 1160` 不下调。

### 6. 双 ABI `.so` 重编与原生锁刷新

- `rstar-bridge` 依赖 `rstar-autoparse`，修改通知闸门后必须显式导出本机 `ANDROID_HOME`（默认 `$LOCALAPPDATA/Android/Sdk`）与 `NDK_HOME`（`<SDK>/ndk/28.2.13676358`），执行 `cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release`，同步两份 `app/android/app/src/main/jniLibs/*/librstar_bridge.so` 并以 `sha256sum` 刷新 `scripts/native-artifacts.lock`，最后通过 `bash scripts/check-native.sh` 与完整 `bash scripts/gate.sh`。
- 本次**不修改** `crates/rstar-bridge/src/api.rs`、FRB DTO 或 `auto_jni.rs` 15 个 JNI 导出符号，不运行 `flutter_rust_bridge_codegen`。

### 7. 与事项 145 的版本协调与独立 Skill 仓推送

- **严格串行版本顺序**：事项 145（改 `SKILL.source.md`/`references/`）先合入 `main` 并把规则作者 Skill 升至 **`2.2.0`**；本事项（144）随后 rebase `main` 再顺延升至 **`2.2.1`**，禁止并发改版本或同号重发。
- 144 同步全部 5 处版本/校验点：`skills/rstar-rule-author/VERSION`、`scripts/skill-distribution.json`（`version`/`file`）、`app/lib/src/skill_links.dart`（L34）、`app/test/skill_links_test.dart`（L286）、`scripts/check-rule-skill.sh`（5 项 v2 FROZEN 及包内 frontmatter/`SHA256SUMS`/一致性校验；`scripts/skill-capabilities.json` 不含版本号，不动）。
- **独立仓单次推送**：待 145 与 144 均合入 `main` 后，由协调者经 owner 授权统一执行一次 `python scripts/sync_skill_repos.py --push SSRYLJRSS`。

### 8. 两条独立发布路径（批准实施并全门禁通过后再授权执行）

1. **路径一 · 官方订阅源双通道发布（`release.md` §8）**：① 推送 `main`（含 `rules-source/official-v2.json`、`rules-feed/v2/**`、`app/assets/official-v2/**`）；② 仓库当前尚无 `rules-feed-v2` Release，须**首次创建**固定 tag `rules-feed-v2` 的 GitHub Release（`--latest=false`，不覆盖 App `releases/latest`）并上传 5 个逐字节一致资产（`official.json`/`.sha256`/`.check.json`/`CHANGELOG.md`/`README.md`，不上传 `release-assets.sha256`）；③ 运行 `bash scripts/check-rules-feed.sh --remote` 核验 4 镜像 + 5 资产全部 HTTP 200 且逐字节一致。
2. **路径二 · Android Release APK 发版（`release.md` §1–4，独立路径）**：因通知闸门变更在 Rust/`.so` 层，**旧版已装 App 仅拉取 v5 规则无法解除旧引擎 `"转入"` 拦截**，需随下一次签名 Release APK（经 `verify_release_apk.sh` 验签、ABI、versionName/tag 与种子资产段校验）装机生效。

## 影响（迁移、兼容、测试）

- **兼容性**：规则包契约仍为 `schema: 2` / `minEngine: 2`，无数据库 schema 升级，无备份/CSV/JNI/FRB 破坏性变更。旧端升级新 APK 前拉取 v5 规则可立即享受其余 40 条规则更新，仅支付宝 `"已转入余额"` 收款通知需升级含新 `.so` 的 APK 后放行。
- **验证门禁**：`cargo test --workspace`、`python scripts/check-rule-v2-parity.py --all`（225 validation + 210 simulate）、官方表达力审计（64 例）、v5 golden（86 例）、`bash scripts/check-native.sh`、`bash scripts/check-rule-skill.sh`（worktree 需先 `git add -A`）、`python scripts/package_skillhub.py --check`、`python scripts/sync_skill_repos.py --check`、`bash scripts/check-rules-feed.sh`、`bash scripts/gate.sh` 全绿；合入后补真机实测支付宝收款/余额宝转入与微信 8.0.81 路由。

## 不做与不兼容范围

- **不做**：不升级 `schema` 或 `minEngine`；不改 `docs/rules/` 9 个 v1 冻结文件（含 `docs/rules/README.md`）、`rules-feed/v1/**` 与 `scripts/rule_v1_legacy/`；不为被删的 6 个 App（网商银行/淘宝/拼多多/数币/云闪付/抖音）继续在官方源维护规则；不删除 `catalog.rs` 的 `CANONICAL_APPS` 或 l10n 展示键；不改 FRB/JNI 签名；不在本轮对京东/美团做无真机样本的核心逻辑盲改。
- **不兼容说明**：已安装旧版 APK 的用户无法仅通过热更规则源解除旧引擎的 `"转入"` 闸门；依赖原官方包内被删 6 App 的用户需改用社区/第三方 v2 规则包；针对已弃用 sceneId（如 `alipay.ocr_detail`、`wechat.merchant_transfer`）的旧场景级关闭开关不会自动迁移至新归并场景。

## 备选与否决理由

- **直接从 `NOTIF_DENY_STATUS` 移除 `"转入"`**：会放行余额宝/余利宝/基金/零钱通等非消费划转通知，造成大量误记账；否决。
- **把宽泛词 `"入账"`/`"的收入"` 加入豁免集**：银行理财/基金自动转入常含 `"转入…已入账"`，容易穿透闸门；否决，限定为 3 个强收款词 `NOTIF_RECEIVE_STRONG`。
- **仅靠规则层绕过、延后修引擎（原分支 B）**：实机支付宝收款通知无法在当前版本可用，owner 在事项 144 明确否决并拍板本轮同步修引擎。
- **用 `names.prefix: "8.0."` / `"8.1."` 拆分微信版本**：无法覆盖 `7.x`、会把已失效的 `8.0.81` 误划入旧版组、且升级 `8.2.x` 即失效；否决，改用 `codes.max: 3239` + 无约束 `none` 组。

## 回滚

- 规则源问题：发布更高 `version`（v6）的修复包并双通道重发布；客户端保留 last-good 且可从 v2 归档恢复。
- 引擎闸门问题：按标准 ADR 流程回退 `lib.rs`/`kernels.rs`/`rule_sim.py` 与规范修订、重编双 ABI `.so` 并发布更高 `versionCode`/`versionName` 的热修 APK（不降级覆盖已发版本）。
