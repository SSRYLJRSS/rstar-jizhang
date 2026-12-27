---
name: rstar-rule-author
description: "按冻结的 rule-pack-v1 / v2 规范编写、校验、模拟并本地打包 R星记账规则包（规则包 v1（schema:1）与 v2（schema:2）严格 JSON 校验与 --lint；a11y/notice/ocr 合成 fixture 模拟（含 v2 standaloneAmount、冻结内核与 OCR 诊断）；v1/v2 共享向量自测与本地确定性 ZIP 打包）。仅使用测试设备与合成数据，不接触真实账单、截图或令牌；离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。Use when authoring or updating a rule pack (v1 or v2), checking strict JSON validation errors, simulating a11y/notice/OCR rules with synthetic fixtures, or troubleshooting rule imports and updates."
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；规则取证另需测试 Android 设备/模拟器与 adb（adb 命令仅由用户在终端执行，Skill 脚本不调用）。"
---

# Rstar 规则包作者（v1 / v2）

本 Skill 指导你从零制作、校验、模拟并本地打包 R星记账规则包 v1（`schema: 1`）或 v2（`schema: 2`）。
规范语义只以仓库冻结正文 [rule-pack-v1.md](../../docs/rules/rule-pack-v1.md) 与
[rule-pack-v2.md](../../docs/rules/v2/rule-pack-v2.md) 为准（校验和见各自同目录的 `.sha256`）；
本文件只负责工作流与导航，不复制规范性正文、示例或测试向量。v2 的详细用法见
[references/v2-authoring-guide.md](references/v2-authoring-guide.md) 与
[references/v2-fields-quick-reference.md](references/v2-fields-quick-reference.md)。

## 0. 第一次使用：先跑合成示例（文字步骤，无截图）

完整从零教程（三套 shell 单行命令、合成 AVD 构建/安装/导出、collector、规则证据绑定、回放与清理）见
[references/onboarding.md](references/onboarding.md)；错误码与恢复见
[references/troubleshooting.md](references/troubleshooting.md)。首启不依赖 Bash，不含截图（截图等界面定稿后另做）；安装包顶层另有 `QUICKSTART.md`（本页不链接源树不存在的文件）。只在测试设备/模拟器上用合成数据与纯合成测试 App，不接触真实账单、截图、订单号或令牌。

1. **检查 Python 并先跑现有模板（无需手机）**：需要 Python 3.8+；没有时先向用户说明并取得明确请求再安装，Skill 不联网、不安装、不 pip。在解压后的 Skill 根目录执行（仓库根运行时脚本路径换成 `skills/rstar-rule-author/scripts/...` 且同样 `--root .`）：

   ```powershell
   py -3 --version
   py -3 scripts\validate_rule_pack.py templates\minimal.json --lint
   py -3 scripts\self_test.py --root .
   ```

   ```bat
   py -3 --version
   py -3 scripts\validate_rule_pack.py templates\minimal.json --lint
   py -3 scripts\self_test.py --root .
   ```

   ```sh
   python3 --version
   python3 scripts/validate_rule_pack.py templates/minimal.json --lint
   python3 scripts/self_test.py --root .
   ```

   成功判据：`--lint` 退出 `0` 且精确输出 `{"ok":true,"warnings":[]}`（纯语法/静态 lint，与表格严格 context 无关，不加 `mode`/`deliverable`，不是最终规则交付）；`self_test.py --root .` 退出 `0` 且输出规范 SHA 与 `validation: 130 cases`、`simulate: 55 cases`、`override: 21 cases (envelope only)`、`examples: 2`（共五行，没有 `PASS` 行，也没有 `{"ok":true}`；后续增向量以脚本实际输出更新教程）。

   v2 快速冒烟（同样无需手机；`--schema 2` 是显式契约，不把 v2 当 v1 校验）：

   ```sh
   python3 scripts/validate_rule_pack.py templates/v2-minimal.json --schema 2 --json
   python3 scripts/validate_rule_pack.py templates/v2-full-featured.json --schema 2 --json
   python3 scripts/simulate_rule_pack.py --pack templates/v2-full-featured.json --fixture fixtures/v2/full-standalone-amount.case.json --json
   python3 scripts/self_test.py --root . --v2
   ```

   Windows 用 `py -3 scripts\...` 与反斜杠路径。v2 校验成功输出 `{"ok":true}`；`self_test.py --root .`
   默认也会静默运行 v2 规范/228 条校验向量/202 条模拟向量、两个 v2 示例、两个 v2 模板和两个 v2
   fixture，但为保持旧教程逐字节输出，只在加 `--v2` 时附加打印 `rule-pack-v2.md sha256:`、
   `v2-validation: 228 cases`、`v2-simulate: 202 cases` 三行。

2. **固定合成 AVD 构建、安装与打开**：`emulator`/`adb`/AVD 属于用户环境，安装软件或创建 AVD 前先说明并取得明确请求；Skill 不自动安装、不调用 adb。按 [fixtures/android-rstar-skill-lab/README.md](fixtures/android-rstar-skill-lab/README.md) 离线构建 APK（`py -3 fixtures\android-rstar-skill-lab\build_apk.py --out work\android-rstar-skill-lab-debug.apk`），终端 A 启动已有 AVD `emulator -avd RstarSkillLab -no-snapshot -no-boot-anim`，终端 B `adb wait-for-device` → `adb install -r work\android-rstar-skill-lab-debug.apk` → 打开 `com.rstar.skillfixture/.PaySuccessActivity`；完整三套 shell 单行命令见 onboarding 第 1 步。只用固定合成包 `com.rstar.skillfixture` 与三个场景 `pay_success`/`notice_success`/`ocr_demo`。

3. **导出原始字节并运行 collector**：文本 dump 在设备端重定向后 `adb pull`（不让 PowerShell/CMD 本机重定向改写编码/换行），截图用 `screencap -p /sdcard/...` 后 pull；随后对三个场景各运行一次 `scripts/collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\<name>.json --fixtures-dir work\receipts\fixtures --scenario <pay_success|notice_success|ocr_demo>`（macOS/Linux 用 `python3 scripts/collect_evidence.py` 与 `/` 路径）。成功退出 `0` 并生成最小 `rstar-evidence.v1.json`、派生正/负 fixture 与带 `evidence_sha256`/`scenarios_sha256` 的 `<scenario>.expectations.json`。模型不得手写 evidence/fixture/expectations 作为交付；仅手工 fixture 只作语法演示。

4. **写规则与证据绑定**：复制 canonical 规则 `fixtures/android-rstar-skill-lab/rules/lab-pack.json` 为 `work\rule\pack.json` 作起点（`templates\minimal.json` 只作语法示例，不用于设备回放）；逐字段见 [references/authoring-tutorial.md](references/authoring-tutorial.md)。模型只提议规则意图/解释；规则 id 与匹配期望由只读清单 [fixtures/android-rstar-skill-lab/scenarios.v1.json](fixtures/android-rstar-skill-lab/scenarios.v1.json) 固定（三场景 + 47 分支 = 50 项回放），未知标签/版本/字段先问用户或回看合成证据，不猜。

5. **严格校验与证据回放**：`validate_rule_pack.py work\rule\pack.json --lint` 仍只做语法静态校验（精确输出 `{"ok":true,"warnings":[]}`，不是最终规则交付）。最终回放命令（三套 shell 见 onboarding 第 4 步）为 `scripts/verify_rule_evidence.py --pack work\rule\pack.json --evidence work\receipts\evidence --fixtures work\receipts\fixtures --receipt-dir work\receipts`；它不接受 `--expectations`，自动读取 collector 生成的 `<scenario>.expectations.json` 并核对哈希与只读清单期望。成功退出 `0` 且 stdout 单行 JSON 含 `"ok":true,"verdict":"ok","scenarios":3,"branches":50`，receipt `work/receipts/rule-evidence.v1.json` 的 `verdict:"ok"`；手写/篡改 expectations、哈希/期望不符、fixture 非由 evidence 派生、缺任一矩阵分支均非 0 失败。

6. **清理原始物、保留最小合成证据与维护边界**：采集后立即删除设备 `/sdcard/package.txt`、`window.xml`、`ocr.png`、`notices.txt` 与本地 `work\raw-evidence/`，再 `adb emu kill`；保留 `work/receipts/evidence/`（含 `*.expectations.json`）与 `work/receipts/fixtures/` 的最小合成证据（默认 30 天，可手动删），交付验收要求原始临时物已清理且保留证据可重放。打包测试 ZIP 属于仓库根维护步骤（`python3 scripts/package_rule_skill.py`）；Windows 门禁 `bash scripts/check-rule-skill.sh` 需 Git Bash，首启不需要；今天只构建测试 ZIP 自用，不做 Release/tag/上传/公开发布（须 owner 后续明确请求）。

## 何时使用

- 需要为某个应用编写 / 修改 R星记账规则包 v1（`a11y`、`notice`、`ocr` 三种模式）。
- 需要编写 / 修改规则包 v2（`schema: 2`、`minEngine: 2`）：变量步骤、`defs`、命名冻结内核、
  `standaloneAmount`、`branch`、`stop` 三态或页级空草稿；先看 [v2 编写指南](references/v2-authoring-guide.md)。
- 规则导入 / 校验 / 模拟失败，需要定位严格 JSON、字段顺序、模板、版本组或币种问题。
- 需要把规则打包成可导入的 JSON，或用本地测试设备采集合成证据。
- 只处理合规数据：**只用测试设备与合成数据**，不接触真实账单、真实截图、真实订单号或账号。
  取证完成后按清单清理 `/sdcard/window.xml` 与本地临时文件。

## 仓库内文件导航

- 冻结规范：[rule-pack-v1.md](../../docs/rules/rule-pack-v1.md)（唯一语义依据，本 Skill 不改规范字节）。
- 冻结规范 v2：[rule-pack-v2.md](../../docs/rules/v2/rule-pack-v2.md)（v2 唯一语义依据，含 ADR-0103 的
  `standaloneAmount`、`a11y.extraActivities` 与 OCR 诊断契约，以及 ADR-0104 的单一后置闸门、OCR 版本前探针、变量 `anchor.at`、`intCmp` 同型与几何统一）。
- v2 教程与速查：[v2-authoring-guide.md](references/v2-authoring-guide.md)、
  [v2-fields-quick-reference.md](references/v2-fields-quick-reference.md)（只做导航，不是规范替代）。
- 合成示例：[examples/minimal.json](../../docs/rules/examples/minimal.json)、
  [examples/multi-version.json](../../docs/rules/examples/multi-version.json)（只读参考，不要提交自己的真实数据）。
- v2 合成示例：[v2/examples/minimal.json](../../docs/rules/v2/examples/minimal.json)、
  [v2/examples/full-features.json](../../docs/rules/v2/examples/full-features.json)。
- 共享向量：[validation-cases.json](../../docs/rules/test-vectors/validation-cases.json)、
  [simulate-cases.json](../../docs/rules/test-vectors/simulate-cases.json)、
  [override-cases.json](../../docs/rules/test-vectors/override-cases.json)。
- v2 共享向量：[v2/validation-cases.json](../../docs/rules/v2/test-vectors/validation-cases.json)、
  [v2/simulate-cases.json](../../docs/rules/v2/test-vectors/simulate-cases.json)（228 条校验 / 202 条模拟）。
- 教程：[references/authoring-tutorial.md](references/authoring-tutorial.md)（6 步详细做法与 Windows 命令）。
- 首次使用完整文字教程：[references/onboarding.md](references/onboarding.md)（Python 自检、合成 AVD、collector、规则证据回放、清理与维护步骤）。
- 证据采集：[references/evidence-collection.md](references/evidence-collection.md)（合成测试 App、collector、证据回放与清理/保留二分）。
- 合成测试夹具：[fixtures/android-rstar-skill-lab/README.md](fixtures/android-rstar-skill-lab/README.md)（纯合成 Android App、只读场景清单 `scenarios.v1.json`、canonical 规则 `rules/lab-pack.json`）。
- 发布与更新：[references/publishing-and-updates.md](references/publishing-and-updates.md)（版本前进、更新协议、隐私）。
- 排障：[references/troubleshooting.md](references/troubleshooting.md)（错误码、退出码、OCR 8/10、lint）。
- 模板：[templates/minimal.json](templates/minimal.json)、[templates/multi-version.json](templates/multi-version.json)、
  [templates/v2-minimal.json](templates/v2-minimal.json)、
  [templates/v2-full-featured.json](templates/v2-full-featured.json)。
- v2 合成 fixture：[fixtures/v2/minimal-a11y.case.json](fixtures/v2/minimal-a11y.case.json)、
  [fixtures/v2/full-standalone-amount.case.json](fixtures/v2/full-standalone-amount.case.json)
  （只使用合成值，`expect` 由 `self_test.py` 严格核对）。
- 工具（仓库内唯一实现，打包时逐字节复制同一份）：
  - [scripts/validate_rule_pack.py](scripts/validate_rule_pack.py)
  - [scripts/simulate_rule_pack.py](scripts/simulate_rule_pack.py)
  - [scripts/collect_evidence.py](scripts/collect_evidence.py)（只读本地导出，派生 evidence/fixture/expectations）
  - [scripts/verify_rule_evidence.py](scripts/verify_rule_evidence.py)（自动读 expectations、核对哈希并回放矩阵）
  - [scripts/self_test.py](scripts/self_test.py)
  - `scripts/rule_common.py`、`scripts/rule_validate.py`、`scripts/rule_sim.py`、`scripts/evidence_lab.py`（共享实现，随包分发）。

打包后的 Skill 目录在包内用 `references/rule-pack-v1.md`、`examples/`、`test-vectors/` 的同名
本地相对链接；不要手工复制规范 / 示例 / 向量副本到 `skills/rstar-rule-author/`。

## 能力与边界

以下支持来源、能力与限制由仓库 `scripts/skill-capabilities.json`（capability manifest）生成；修改来源或边界须同步该清单并通过门禁。

- 支持来源：测试 Android 设备/模拟器 + 合成数据（用户终端只读导出 a11y/notice/OCR 证据；Skill 脚本不调用 adb）。
- 能力：规则包 v1（schema:1）与 v2（schema:2）严格 JSON 校验与 --lint；a11y/notice/ocr 合成 fixture 模拟（含 v2 standaloneAmount、冻结内核与 OCR 诊断）；v1/v2 共享向量自测与本地确定性 ZIP 打包。
- 限制：只用测试设备与合成数据，不接触真实账单、截图、令牌或真实订单号；零依赖、零联网、不自动安装软件或调用 adb；v2 只接受冻结字段与内核，不得编造未列字段；不承诺旧格式兼容；对外发布须仓库 owner 明确请求。

## v2（schema:2）概览

v2 与 v1 并行；不要把 v1 的字段/模板塞进 `schema: 2`，也不要把 v2 字段塞进 `schema: 1`。
开始写 v2 前先读 [references/v2-authoring-guide.md](references/v2-authoring-guide.md)，字段与操作名查
[references/v2-fields-quick-reference.md](references/v2-fields-quick-reference.md)，任何歧义回冻结规范。

- **入口**：顶层 `schema: 2` 且 `minEngine: 2`；`minEngine` 缺省/小于 2 报 `min_engine_required`。
  `apps[].packageNames` 只能使用规范 §9.1 的 canonical 包名/前缀。
- **结构**：规则用 `steps[]` 串起 11 原语族（`select`、`transform`、`extract`、`map`、`direction`、
  `time`、`ocr`、`validate`、`emit`、`defs` 复用、`when`）与有界 `branch`；每个对象都有闭合键集。
- **类型**：变量由 `as` 绑定，支持 `string`/`int`/`amountCents`（整数分）/`bool`/`array<T>`/`record`/
  `missing`；金额输出只用 `amountCents` 占位符，`emit.empty: true` 时禁止 `amount`。
- **冻结内核**：`builtinMoney`、`notificationAmount`、`categoryFor`、`ocrSignedAmount`、
  `standaloneAmount` 等只能按规范 §6.4 的 `extract` 各 `kind` 参数表/§7 调用，不能自己拼正则或改写公式。
- **OCR 独立金额行**：`extract.kind: "standaloneAmount"` 只允许 `mode: "ocr"`，`params` 只用
  `excludePairs` 与 `contextAnchors`，`onMultiple` 省略或 `"reject"`；输出 `{cents, sign}`。
- **闸门与 `stop`**：空文本、自家 UI、忽略/退款、通知内容、OCR 列表/币种/时间等不可关闭闸门由引擎
  先执行；`validate.onFail: "stop"` 只终止同一事件后续候选，别把 `emit.empty` 当 `stop`。
- **模板与自测**：复制 `templates/v2-minimal.json` 或 `templates/v2-full-featured.json`，用
  `validate_rule_pack.py ... --schema 2` 静态校验、`simulate_rule_pack.py` 合成模拟，再运行
  `self_test.py --root .`（默认静默校验 v2，`--v2` 打印摘要）。
- **反例（禁止）**：未冻结的 `regex`/`parse`/`loop`/`priority` 字段或操作；v1 式规则级 `extract`
  对象；混用 v1 的 `activityIds` 与 v2 的 `source`；a11y 规则写 `standaloneAmount`；给
  `classifyCurrency` 猜一个非 ISO 默认值；`empty: true` 仍写 `amount`。遇到未列字段就停下，不要编造。

## 6 步工作流

### 1. 调研与证据采集

先确认目标应用、页面形态、版本证据与采集方式（`a11y` / `notice` / `ocr`）。只在**测试设备**上用
**合成数据**操作测试应用或纯合成夹具 `fixtures/android-rstar-skill-lab/`（三场景 `pay_success` /
`notice_success` / `ocr_demo`，离线构建说明见夹具 README），按
[evidence-collection.md](references/evidence-collection.md) 导出并用 `scripts/collect_evidence.py` 生成最小
evidence/fixture/expectations：UI 文本顺序、`activity`、`versionName` / `versionCode`（`dumpsys package`）、
通知标题/正文、OCR 行文本与坐标。取证后立刻删除 `/sdcard/` 原始 dump/截图与本地 `work/raw-evidence/` 临时物；
最小合成 evidence/fixture/expectations 保留在 `work/receipts/` 供回放（默认 30 天，可手动删）。不要把真实商户、
订单号、截图或令牌写入规则、示例、向量或提交。

### 2. 写规则

复制 [templates/minimal.json](templates/minimal.json) 或
[templates/multi-version.json](templates/multi-version.json) 为起点，按合成应用改成自己的包（设备证据回放以
`fixtures/android-rstar-skill-lab/rules/lab-pack.json` 为 canonical 起点，见 onboarding）：

- 顶层字段固定顺序与约束、字段表、字符串 trim/长度、未知字段拒绝见
  [rule-pack-v1.md](../../docs/rules/rule-pack-v1.md) §3；先声明本 App 的 `scenes`，规则的
  `scene` 只能引用同一 App 已声明的 scene。
- `when` 只做匹配（`activityIds`、`excludeActivityIds`、`all`、`any`、`none`、`pageKind`）；
  `pageKind` 只覆盖输出页面类型，不过滤。`emit.type` 是字面量 `expense|income|transfer`，不能写模板。
- `extract` 字段名固定为 `amount/merchant/orderId/time/account/accountTo/note`；`emit` 模板只能使用
  已声明变量或 `now`，占位符内不能有空白，`{var?}` 表示可选，`{now?}` 非法，空模板非法。
- 金额、时间、订单号、模板回退与 label/pair 语义见规范 §4；数值与日期全部用合成值。
- 多版本：同一份规范化 `version` 约束归为一组；自动选择按 `names.any` → `names.prefix`（长者优先）
  → 版本码条件 → 通用组；手动选择组会跳过版本校验且不回退自动组；未知版本只匹配通用组。详见
  [authoring-tutorial.md](references/authoring-tutorial.md) 与规范 §5。
- 严格 JSON 提醒：深度上限 32 层容器、字符串 UTF-8 ≤4096 字节、数组/对象 ≤2000 项、数字不支持指数
  与前导零、重复键与孤立代理非法、字段/对象前后空白规则各有差异（见规范 §2、§3）。不要写注释、
  单引号、无引号键或尾逗号。

### 3. 校验

在解压后的 Skill 根或仓库根运行（Python 3.8+ 标准库，零第三方）：

```sh
python3 scripts/validate_rule_pack.py path/to/pack.json --lint
```

Windows 用 `py -3 scripts\validate_rule_pack.py path\to\pack.json --lint`；仓库根运行把 `scripts/` 换成 `skills/rstar-rule-author/scripts/`。退出码：`0` 合法（`--lint` 精确输出 `{"ok":true,"warnings":[]}`），
`1` 内容非法（`--json` 输出 `{ok:false,errors:[{code,path,detail}]}`），`2` 用法/路径/IO 错。
按首错字段路径修正；不要为了让检查通过删功能或放宽规范。错误码含义与首错顺序见
[troubleshooting.md](references/troubleshooting.md)。

### 4. 模拟

准备一个 simulate case 形状的 fixture 文件（`fixture` 对象 + 可选 `overrides`；`expect` 会被忽略），
运行：

```sh
python3 scripts/simulate_rule_pack.py --pack path/to/pack.json --fixture path/to/case.json --json
```

Windows 用 `py -3 scripts\simulate_rule_pack.py --pack path\to\pack.json --fixture path\to\case.json --json`。

`--pack` 按 `importedAtMs=0` 包装为单元素 packs；`--fixture` 读取其中的 `fixture` 与 `overrides`；
`--overrides` 提供时整体替代 fixture 的 `overrides`。退出码同 validate：`0` 包括合法无命中
（`draft:null` 且给出 `reason`），`1` 内容非法（pack >1 MiB、坏 UTF-8、坏 fixture/overrides JSON 等），
`2` 参数/IO/目录/fixture 或 overrides >2 MiB。`--json` 输出固定键序紧凑 JSON；错误不打印绝对路径或原文。
fixture 只模拟订阅规则，不含内置规则；`a11y`/`notice` 看 `texts`，`ocr` 看 `lines` 并按 `(top,left)` 稳定排序。
OCR 币种非法或与账本主币不一致时分别得到 `ocr_invalid_currency` 与 `ocr_currency_mismatch`（对应运行时
结果码 8 与 10 的区别，见 [troubleshooting.md](references/troubleshooting.md)）。

证据回放（不接受命令行 expectations 路径；自动读取 `--evidence` 下 collector 生成的
`<scenario>.expectations.json`，校验 evidence/scenarios 哈希并与只读清单逐项比对，复用 `rule_sim.py` 函数回放
全部场景与矩阵分支）：

```sh
python3 scripts/verify_rule_evidence.py --pack work/rule/pack.json --evidence work/receipts/evidence --fixtures work/receipts/fixtures --receipt-dir work/receipts
```

Windows 用 `py -3 scripts\verify_rule_evidence.py --pack work\rule\pack.json --evidence work\receipts\evidence --fixtures work\receipts\fixtures --receipt-dir work\receipts`。

退出 0 时 stdout 为单行 JSON 含 `"ok":true,"verdict":"ok","scenarios":3,"branches":50`，receipt `work/receipts/rule-evidence.v1.json` 的
`verdict` 为 `"ok"`；手写/篡改 expectations、哈希或期望不符、fixture 非由 evidence 派生均非 0 失败。
`validate_rule_pack.py --lint` 仍只是纯语法静态 lint（退出 0 输出精确 `{"ok":true,"warnings":[]}`），不是证据回放或最终交付。

### 5. 打包与安装

仓库内打包（零依赖、不联网）：

```sh
python scripts/package_rule_skill.py
# 默认按 VERSION 输出 dist/rstar-rule-author-skill-<version>.zip
# 也可用 --out 指定输出路径
```

打包器在临时目录构造顶层 `rstar-rule-author/`，逐字节复制冻结规范 md 与 sha 文件到 `references/`，
复制 `examples/`、`test-vectors/`、`scripts/`、`templates/`、`fixtures/`（含合成 Android 测试 App、清单与 canonical 规则）、`references/`（含 `onboarding.md`、`troubleshooting.md`）、仓库源 Skill 说明（打包为包内 `SKILL.md`）、`VERSION`、
`LICENSE`、`README.md`、`QUICKSTART.md`（快速上手页，链接改写为包内路径或仓库地址），
生成 `references/SOURCES.md` 与 `SHA256SUMS`，并校验规范 md 的 SHA-256 与 sha 文件一致。`dist/` 不提交。
发布包版本来自 `VERSION`（SemVer）；SkillHub 变体由 `scripts/package_skillhub.py` 生成，不把平台
frontmatter 字段写回本文件。Q4：今天可构建测试 ZIP 自用并跑门禁/解压自检，不做 Release、tag、上传或公开发布；Windows 维护者门禁 `bash scripts/check-rule-skill.sh` 需 Git Bash，首启不需要。

安装：把 zip 解压出的 `rstar-rule-author/` 目录整体复制到你的 agent harness 的 skills 目录即可使用。
也可以直接运行自测（仓库根用 `python skills/rstar-rule-author/scripts/self_test.py --root .`，解压包用下例；退出 0 输出规范 SHA 与 `validation: 130 cases`、`simulate: 55 cases`、`override: 21 cases (envelope only)`、`examples: 2` 五行，没有 `PASS` 行）：

```sh
python3 scripts/self_test.py --root .
```

`self_test.py` 支持仓库根与 Skill 根双探测；校验规范 sha、三个向量信封/下限/必需 id、全部 validation 与
simulate 用例、examples、证据 self-test 与 AST 纯度；override 只校验信封/必需 id/下限/形状（语义由 Rust/Dart 测试消费）。对外分发 zip
（GitHub Release 等）前必须先获得仓库 owner 的明确请求。

### 6. 发布、更新与故障排查

- 发布新版本：提高包内 `version`（`0..4294967295`），保持 `id` 不变；更新流程要求 `id` 相同且
  `version` 严格前进，失败保留旧包旧锚点。`updateUrl` 仅作来源元数据；`checkUpdateUrl` 只允许相对当前
  基准解析后仍是同 host 的 `https`，否则跳过检查回退全量。详见
  [publishing-and-updates.md](references/publishing-and-updates.md) 与规范 §6。
- 隐私：v4 明文备份包含规则覆盖、订阅以及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；
  备份不携带 token，但仍需向用户明确提醒。日志/错误只保留脱敏 URL、稳定错误码、字段路径与简短 detail。
- 故障排查：按 [troubleshooting.md](references/troubleshooting.md) 对照退出码、稳定错误码、首错字段路径、
  lint 警告与 OCR 8/10 区别；预发布旧格式包需按冻结规范重新导出，不提供旧格式兼容迁移。
- 清理：测试设备取证产生的 `/sdcard/window.xml`、截图、本地 `work/raw-evidence/` 临时物用完即删；仅保留
  `work/receipts/evidence/` 与 `work/receipts/fixtures/` 中最小合成 evidence/fixture/expectations（默认 30 天，
  可手动删）；不提交任何真实账单、真实截图、真实商户/订单号、个人路径或令牌。

## 快速检查清单

- [ ] 只用测试设备 + 合成数据，原始临时物已清理，最小合成 evidence/fixture/expectations 保留可重放。
- [ ] `validate_rule_pack.py --lint` 退出 0，输出 `{"ok":true,"warnings":[]}`。
- [ ] `simulate_rule_pack.py` 对命中/未命中/禁用/币种等关键分支均符合预期。
- [ ] `verify_rule_evidence.py` 退出 0，receipt `verdict:"ok"`，矩阵分支齐备。
- [ ] `self_test.py --root .` 通过，规范 md 字节未改动。
- [ ] 包内 `version` 已前进、`id` 不变；URL/备份隐私提醒已写进发布说明。
