---
name: rstar-rule-author
description: "按冻结的 rule-pack-v1 规范编写、校验、模拟并本地打包 R星记账规则包（规则结构严格 JSON 校验与 --lint；a11y/notice/ocr 合成 fixture 模拟；本地确定性 ZIP 打包）。仅使用测试设备与合成数据，不接触真实账单、截图或令牌；离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。Use when authoring or updating a rule pack, checking strict JSON validation errors, simulating a11y/notice/OCR rules with synthetic fixtures, or troubleshooting rule imports and updates."
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；规则取证另需测试 Android 设备/模拟器与 adb（adb 命令仅由用户在终端执行，Skill 脚本不调用）。"
---

# Rstar 规则包作者（v1）

本 Skill 指导你从零制作、校验、模拟并本地打包 R星记账规则包 v1。规范语义只以仓库冻结正文
[rule-pack-v1.md](../../docs/rules/rule-pack-v1.md) 为准（校验和见同目录
`rule-pack-v1.sha256`）；本文件只负责工作流与导航，不复制规范性正文、示例或测试向量。

## 何时使用

- 需要为某个应用编写 / 修改 R星记账规则包 v1（`a11y`、`notice`、`ocr` 三种模式）。
- 规则导入 / 校验 / 模拟失败，需要定位严格 JSON、字段顺序、模板、版本组或币种问题。
- 需要把规则打包成可导入的 JSON，或用本地测试设备采集合成证据。
- 只处理合规数据：**只用测试设备与合成数据**，不接触真实账单、真实截图、真实订单号或账号。
  取证完成后按清单清理 `/sdcard/window.xml` 与本地临时文件。

## 仓库内文件导航

- 冻结规范：[rule-pack-v1.md](../../docs/rules/rule-pack-v1.md)（唯一语义依据，本 Skill 不改规范字节）。
- 合成示例：[examples/minimal.json](../../docs/rules/examples/minimal.json)、
  [examples/multi-version.json](../../docs/rules/examples/multi-version.json)（只读参考，不要提交自己的真实数据）。
- 共享向量：[validation-cases.json](../../docs/rules/test-vectors/validation-cases.json)、
  [simulate-cases.json](../../docs/rules/test-vectors/simulate-cases.json)、
  [override-cases.json](../../docs/rules/test-vectors/override-cases.json)。
- 教程：[references/authoring-tutorial.md](references/authoring-tutorial.md)（6 步详细做法与 Windows 命令）。
- 证据采集：[references/evidence-collection.md](references/evidence-collection.md)（合成测试 App、collector、证据回放与清理/保留二分）。
- 合成测试夹具：[fixtures/android-rstar-skill-lab/README.md](fixtures/android-rstar-skill-lab/README.md)（纯合成 Android App、只读场景清单 `scenarios.v1.json`、canonical 规则 `rules/lab-pack.json`）。
- 发布与更新：[references/publishing-and-updates.md](references/publishing-and-updates.md)（版本前进、更新协议、隐私）。
- 排障：[references/troubleshooting.md](references/troubleshooting.md)（错误码、退出码、OCR 8/10、lint）。
- 模板：[templates/minimal.json](templates/minimal.json)、[templates/multi-version.json](templates/multi-version.json)。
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
- 能力：规则结构严格 JSON 校验与 --lint；a11y/notice/ocr 合成 fixture 模拟；本地确定性 ZIP 打包。
- 限制：只用测试设备与合成数据，不接触真实账单、截图、令牌或真实订单号；零依赖、零联网、不自动安装软件或调用 adb；不承诺旧格式兼容；对外发布须仓库 owner 明确请求。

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
[templates/multi-version.json](templates/multi-version.json) 为起点，按合成应用改成自己的包：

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

在仓库根或解压后的 Skill 根运行（Python 3.8+ 标准库，零第三方）：

```sh
python skills/rstar-rule-author/scripts/validate_rule_pack.py path/to/pack.json --lint
```

Windows 若 `python` 不可用可试 `py -3`。退出码：`0` 合法（`--lint` 输出 `{ok:true,warnings}`），
`1` 内容非法（`--json` 输出 `{ok:false,errors:[{code,path,detail}]}`），`2` 用法/路径/IO 错。
按首错字段路径修正；不要为了让检查通过删功能或放宽规范。错误码含义与首错顺序见
[troubleshooting.md](references/troubleshooting.md)。

### 4. 模拟

准备一个 simulate case 形状的 fixture 文件（`fixture` 对象 + 可选 `overrides`；`expect` 会被忽略），
运行：

```sh
python skills/rstar-rule-author/scripts/simulate_rule_pack.py \
  --pack path/to/pack.json --fixture path/to/case.json --json
```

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
python scripts/verify_rule_evidence.py --pack work/rule/pack.json --evidence work/receipts/evidence --fixtures work/receipts/fixtures --receipt-dir work/receipts
```

退出 0 时 stdout 为 `{"ok":true,"verdict":"ok",...}`，receipt `work/receipts/rule-evidence.v1.json` 的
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
复制 `examples/`、`test-vectors/`、`scripts/`、`templates/`、`references/`、`SKILL.md`、`VERSION`、
`LICENSE`、`README.md`、`QUICKSTART.md`（快速上手页，链接改写为包内路径或仓库地址），
生成 `references/SOURCES.md` 与 `SHA256SUMS`，并校验规范 md 的 SHA-256 与 sha 文件一致。`dist/` 不提交。
发布包版本来自 `VERSION`（SemVer）；SkillHub 变体由 `scripts/package_skillhub.py` 生成，不把平台
frontmatter 字段写回本文件。

安装：把 zip 解压出的 `rstar-rule-author/` 目录整体复制到你的 agent harness 的 skills 目录即可使用。
也可以直接运行仓库内自测：

```sh
python skills/rstar-rule-author/scripts/self_test.py --root .
python skills/rstar-rule-author/scripts/self_test.py --root <解压目录>/rstar-rule-author
```

`self_test.py` 支持仓库根与 Skill 根双探测；校验规范 sha、三个向量信封/下限/必需 id、全部 validation 与
simulate 用例、examples；override 只校验信封/必需 id/下限/形状（语义由 Rust/Dart 测试消费）。对外分发 zip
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
