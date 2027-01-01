# 规则作者 Skill 维护者手册

本页只给维护 Skill 的人看：打包、门禁、SkillHub 兼容检查、独立 GitHub 仓库同步与
`scripts/rule_v1_legacy/` 的定位。面向规则作者的六步主流程（加载回报与用户自准备 → 问目标 App、场景与
方式 → 常驻采集与样本确认 → 编写与批量校验 → 用户自测与清理 → 询问交付形式）在
[`skills/rstar-rule-author/SKILL.source.md`](../../skills/rstar-rule-author/SKILL.source.md)，
不要把维护步骤写回 Skill 正文。版本、发布与回滚口径见 [`release.md`](release.md)，环境、构建与
装机排障见 [`pitfalls.md`](pitfalls.md)。

## 1. 版本与目录

- `skills/rstar-rule-author/VERSION` 是版本唯一源（当前 `2.2.0`，单行 + LF，SemVer
  `MAJOR.MINOR.PATCH`）。升版本时同步 `scripts/skill-distribution.json` 的 `version`/`file`、
  `scripts/skill-capabilities.json` 与 `app/lib/src/skill_links.dart` 的展示版本（测试校验两者一致）。
- Skill 2.0 只支持规则包 schema 2（`rule-pack-v2`）：包内不携带 v1 规范、模板、向量或取证脚本。
  `references/` 只保留 5 篇纯 v2 文档，`templates/` 只保留 4 个 v2 模板；`fixtures/v2/*.case.json` 的
  `template` 字段必须指向现存 v2 模板。
- `SKILL.source.md` 是仓库源，打包与独立仓库根一律写为 `SKILL.md`；不要把平台 frontmatter 写回源文件。
  正文须 ≤220 行且不得出现 SemVer 字面量（`package_skillhub.py` 硬限 ≤500 行、≤32 KiB、无 SemVer）。
- 规则作者主流程走用户真实手机与真实 App：通过 R星 App 开发者通道的常驻回环服务本机只读采集（通道只监听
  本机回环、不联网、不落盘，不收集不上传、不改手机或账本）。正文与引导句不含任何 adb 字样；只有用户把
  R星「开发者选项」页显示的连接命令贴给 Agent 或明确同意后，才按页面实际端口（默认 `18765`，占用时顺延
  `18766..18796`）执行那一次本机只读 `adb forward`，同会话不重复问，其余 adb 命令一律禁止。采完清理原始
  临时物与通道缓存并移除 `adb forward`，规则/fixture 脱敏不含个人隐私；`references/device-sampling-optional.md`
  保留原文件名，内容是 R星开发者通道 + 同意后一次性只读转发的采集速查。Skill 脚本本身不调用 adb。
- 快速上手唯一源是 [`docs/skills/quick-start.md`](../skills/quick-start.md)；`package_rule_skill.py` 与
  `package_skillhub.py` 都会把它复制成包内 `QUICKSTART.md` 并改写相对链接。

## 2. 打包

```sh
python scripts/package_rule_skill.py                # dist/rstar-rule-author-skill-2.2.0.zip
python scripts/package_rule_skill.py --out <zip>    # 指定产物位置
```

- 顶层目录固定 `rstar-rule-author/`；确定性 ZIP 条目按路径排序并使用固定时间戳与权限，两次构建必须逐字节一致。
- 逐字节复制 `docs/rules/v2/rule-pack-v2.md` 与 `rule-pack-v2.sha256` 到包内 `v2/`；打包前按原始 LF 字节校验
  sha256，不做 CRLF 规范化。`references/SOURCES.md` 记录来源，`SHA256SUMS` 覆盖包内除自身外全部文件。
- `dist/` 已被忽略，不得提交；对外分发须 owner 明确请求，不建 tag/Release。临时产物放到工作树外或 `dist/`。
- 解压后复核：在包根运行 `sha256sum -c SHA256SUMS` 与 `python scripts/self_test.py --root .`，必须输出 `PASS`。

## 3. 门禁

```sh
bash scripts/check-rule-skill.sh
```

- 已接入 `scripts/gate.sh`，自动探测可用的 `python3` / `python` / `py -3`（要求 Python ≥3.8）。
- 先断言 `docs/rules/**` 冻结基线（20 项：v1 9 项 + v2 11 项）未被改动；门禁只校验基线，不改冻结文件。
- 校验 `skills/**/*.md` 相对链接、两次打包字节一致、ZIP 布局与文件集、包内 `SHA256SUMS` 与链接、
  `v2/rule-pack-v2.md` / `.sha256` 与 `docs/rules/v2/` 逐字节一致，以及 CRLF、多文件、篡改等负例。
- 校验 4 个 v2 模板与打包后 fixture 模拟；仓库根与包内 `self_test.py` 都必须恰好输出 `PASS`，
  `--v2` 仅作为静默 no-op 别名保留兼容，全量纯 v2 向量不跳过。
- 断言包内零 v1 残留（旧规范、模板、向量、取证脚本、v1 编译函数与 `--schema`），并校验
  `SKILL.source.md` ≤220 行、主流程命令与防跑偏关键字。
- 最后调用 `package_skillhub.py --check` 校验元数据、能力清单与体量预算。

## 4. SkillHub 兼容检查（不是发布渠道）

```sh
python scripts/package_skillhub.py --check
python scripts/package_skillhub.py --skill rule-author --out <dir> --zip <zip>
```

- owner 已停用 SkillHub：不再上传、绑定、回链或将其作为发布步骤；`--check` 只作为仓库兼容检查与
  `sync_skill_repos.py` 的共享合规校验。
- 变体只在生成副本根 `SKILL.md` 注入 `slug`/`version`/`displayName` 等 frontmatter，不写回源
  `SKILL.source.md`；`--check` 在系统临时目录构建并调用唯一共享检查器 `validate_skillhub_tree`
  （禁用扩展名、junk、符号链接/越界路径、严格 UTF-8、无 NUL/零字节、≤200 文件、≤10 MiB 等）。

## 5. 独立 GitHub 仓库同步

```sh
python scripts/sync_skill_repos.py --check
python scripts/sync_skill_repos.py --stage-dir <仓库外目录>
python scripts/sync_skill_repos.py --push <owner>        # 仅 owner 明确授权后
```

- 独立仓库为 `SSRYLJRSS/rstar-rule-author` 与 `SSRYLJRSS/rstar-ledger-converter`，仓库根直接放
  `SKILL.md`、`VERSION`、`README.md`、`QUICKSTART.md`、`LICENSE`、`SHA256SUMS`、`references/`、`scripts/` 等。
- `--check` 在临时目录构建并校验两个 staging 后清理，不触碰 Git；`--stage-dir` 保留 staging，拒绝写入主仓内部。
- `--push` 要求目标仓库干净、当前在 `main` 且与 `origin/main` 一致，只做普通 push、不做 force，不读取或打印 token。
  推送独立仓库前必须获得 owner 授权；不推 `main`、不建 tag/Release。

## 6. `scripts/rule_v1_legacy/` 的定位

- 这是仓库内离线保留的 v1 校验/模拟实现（`rule_common.py`、`rule_validate.py`、`rule_sim.py`），供
  [`scripts/validate_rule_pack_v1.py`](../../scripts/validate_rule_pack_v1.py) 与
  [`scripts/audit-v1-expressiveness.py`](../../scripts/audit-v1-expressiveness.py) 承接冻结的 v1 feed
  与审计证据；这些冻结产物保持零 diff。
- 不复制进 Skill 包，也不被 Skill 2.0 工具导入；Skill 工具、模板、文档不得再出现 v1 分支，
  `check-rule-skill.sh` 的零 v1 残留断言会拦截回流。不要删除或改写 `scripts/rule_v1_legacy/` 与冻结 v1 产物。

## 7. 改动清单

改 Skill 后至少跑：

```sh
python scripts/package_skillhub.py --check
python scripts/sync_skill_repos.py --check
bash scripts/check-rule-skill.sh
bash scripts/check-docs.sh
bash scripts/gate.sh
```

并按需更新 `scripts/skill-distribution.json`、`scripts/skill-capabilities.json`、`docs/README.md` 与
`app/lib/src/skill_links.dart` 及测试中的版本号；不要手改 `docs/rules/**` 冻结文件。
