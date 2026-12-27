# ADR-0105：SkillHub GitHub 导入合规——纯文本 Skill 源与确定性物化

- 状态：已接受（owner 2026-12-27 事项 78 明确批准 `e2955`「批准按此修」；方案 r3；B 线复审 PASS）
- 背景：SkillHub 从 GitHub 导入 Skill 时拒绝或跳过二进制/禁用扩展名文件，并限制候选目录文件数与体积；主仓 `skills/rstar-*` 里的 `SKILL.md` 又被扫描为额外候选，导致候选不止两个独立仓库，且转换 Skill 的 9 个合成二进制示例与规则作者的合成测试 keystore 使独立仓库无法通过纯文本合规检查。同时旧约定（`release.md` §5.11 要求这些二进制必须留在仓库，旧 ADR 记录仓库源文件为 `SKILL.md`）与修复目标冲突。运行时是否曾因 eW 文件被拒或上游临时错误而失败尚未实测，本 ADR 只记录已批准的修复口径。
- 范围：主仓两个 Skill 源、三个打包器、SkillHub 共享合规检查器、独立仓库同步脚本与门禁/文档；不改冻结的 `docs/import/**` 规范正文与 `docs/rules/**` 其余冻结文件，不改 App/Rust 业务代码，不升 Skill 版本，不建 tag/Release，不接触 SkillHub 账号或凭据。

## 决策

### 1. 主仓源文件改名，包与独立仓库根仍为 `SKILL.md`

- `skills/rstar-rule-author/SKILL.md` → `skills/rstar-rule-author/SKILL.source.md`；`skills/rstar-ledger-converter/SKILL.md` → `skills/rstar-ledger-converter/SKILL.source.md`。主仓不再存在名为 `SKILL.md` 的文件，SkillHub 候选扫描只剩两个独立仓库。
- 所有发布包（`package_rule_skill.py`、`package_import_skill.py`、`package_skillhub.py`）读取 `SKILL.source.md` 并写成包根 `SKILL.md`；包内与独立仓库禁止出现 `SKILL.source.md` 文件名或指向它的链接。
- 源内 Markdown 链接指向 `SKILL.source.md` 时，打包时统一改写为包内 `SKILL.md` 的相对链接；`docs/skills/quick-start.md` 的仓库内链接改为 `SKILL.source.md`，打包到 `QUICKSTART.md` 时映射回包内 `SKILL.md` 或另一仓库的公开 `SKILL.md` 链接。`scripts/skill-distribution.json` 的 `entry` 仍为 `SKILL.md`。

### 2. 10 个二进制夹具改为文本内嵌与确定性物化

- 转换 Skill 删除 9 个 tracked 二进制示例（`examples/sample-ledger.xlsx`、`examples/sample-ledger-v2.xlsx`、`examples/legacy-fixtures/rstar-legacy-6sheet.xlsx`、`examples/legacy-fixtures/rstar-legacy-6sheet-refund.xlsx`、`examples/photo-package-sample.zip`、`examples/photo-package-export-sample.zip`、`examples/photos-sample/receipt-{1.png,2.jpg,3.webp}`），把原始字节的精确 base64、大小与 SHA-256 内嵌到 `skills/rstar-ledger-converter/scripts/materialize_examples.py`。该脚本为标准库实现，`--out DIR` 必填，指向 examples 根目录；解压后首次使用先运行 `python3 scripts/materialize_examples.py --out examples`，随后冻结教程里的 `examples/...` 命令原样可执行。
- `--out` 与源 `examples/` 为同一目录时文本复制是 no-op，只解码 9 个二进制并校验 SHA-256；指向其他目录时复制全部文本示例并解码二进制；连续执行两次幂等，目标已存在不同字节时拒绝覆盖。仓库与打包器不提交生成二进制，生成路径加入 `.gitignore`，打包器显式拒绝仓库中出现的生成二进制。
- 规则作者 Skill 删除 `fixtures/android-rstar-skill-lab/lab-debug.keystore`，把原始字节 base64、大小与 SHA-256 内嵌到 `fixtures/android-rstar-skill-lab/build_apk.py`；构建时只解码到现有临时 stage 目录并随构建清理，签名口令/别名与签名行为不变。`self_test.py` 校验解码字节 SHA-256 并拒绝损坏常量。
- 冻结的 `docs/import/**` 原文不改；其具体 `examples/...` 命令在解压包物化后必须可执行。`self_test.py` 在受控临时目录物化示例，`scripts=14` 的精确输出同步为 `scripts=15`（含教程/文档）。
- 门禁和检查脚本（`gate.sh`、`check-import-skill.sh`、`check-rule-skill.sh`、打包器/同步自检）都只在受控临时目录物化，不向仓库根 `work/` 或 `skills/*/examples` 写生成物。

### 3. 冻结 `docs/rules/README.md` 的 owner 批准例外

- 仅按 owner 批准修改 `docs/rules/README.md` 的一行仓库 Skill 导航链接：`../../skills/rstar-rule-author/SKILL.md` → `../../skills/rstar-rule-author/SKILL.source.md`，并在 `scripts/check-rule-skill.sh` 的 `FROZEN` 摘要表中同步这一条 SHA-256；其余 18 条固定摘要与 `docs/rules/**` 其余文件保持原样。

### 4. 唯一共享的 SkillHub 合规检查器

- `scripts/package_skillhub.py` 提供唯一共享实现 `validate_skillhub_tree`：拒绝 42 个 SkillHub 禁用扩展名（含 `.DS_Store`，大小写不敏感）与 `.keystore`，拒绝 `_meta.json`/`Thumbs.db`/`._*`/`.DS_Store`/`__MACOSX` 等 junk 名（大小写不敏感），保留现有同步脚本的 `.git`/`.env`/`.env.*`/`.npmrc`/`.netrc` 禁止项，拒绝符号链接/junction/reparse point、含 `..` 或反斜杠的路径、非法 UTF-8、NUL 字节、任意零字节文件（含空 `SKILL.md`），限制 ≤200 文件与 ≤10,485,760 字节，要求根 `SKILL.md` 非空且不存在 `SKILL.source.md`，并校验 frontmatter 的 `name`/`slug`/`description`/`version`/`displayName` 等字段与格式。错误信息包含具体路径/扩展名/计数。
- 该检查器接入 `build_skillhub` 产物、`package_skillhub.py --check`（在系统临时目录构建两个变体并检查，不写仓库 `dist/`）、`sync_skill_repos.py --check`、`--stage-dir` 与 `--push` 提交前校验；`copy_tree_files` 复制源树时跳过 `.pyc`/`__pycache__`，检查器与同步复制对产物/ staging 中出现这些内容一律拒绝。
- 检查器负例自检覆盖所有禁用扩展名及大小写、`.keystore`、junk 名、非法 UTF-8、NUL、0 字节、200/201 文件、10 MiB 边界、缺失/空根 `SKILL.md`、`SKILL.source.md` 残留与路径/链接问题；合法中文 UTF-8 + base64 文本包通过。

### 5. CI base-gate 一次性迁移例外

- `.github/workflows/gate.yml` 在取 base 的 `scripts/gate.sh` 时只对本次迁移保留一个严格例外：仅当 `github.event_name == 'push'` 且 `github.ref == 'refs/heads/main'`、`BASE_SHA` 恰为迁移前旧 main `675f17a620dd166952aa33da7f1f057fad9e15d5`、`HEAD` 同时新增两份 `skills/*/SKILL.source.md` 与 `skills/rstar-ledger-converter/scripts/materialize_examples.py`、且 `git diff --name-only "$BASE_SHA" HEAD` 含 9 个转换二进制与 keystore 共 10 个删除路径时，才退回复用当前 `scripts/gate.sh` 并打印迁移说明；其余（含所有无关旧 base PR）继续使用 base 的 `gate.sh`。合入后 main 已有新布局，后续 push/PR 自动回归 base gate。

### 6. 版本与发布

- 转换 Skill 保持 `1.5.0`、规则作者 Skill 保持 `1.1.0`，本次不升版本、不建 tag/Release、不声称已发布。SkillHub 侧由 owner 上传/导入时按页面表单核对版本（默认可能显示 1.0.0）并观察是否仍有跳过文件告警；本 ADR 不把运行时根因写成已证实结论。

## 影响（迁移、兼容、测试）

- **被取代的旧约定**：`docs/maintenance/release.md` §5.11 关于「9 个二进制示例与 keystore 必须保留在仓库」的约定由本 ADR 取代并更新为文本物化口径；ADR-0084、ADR-0095、ADR-0097 中仓库 Skill 源文件为 `SKILL.md`、包内示例为二进制副本的结构性描述由本 ADR 取代，规范正文与业务契约其余内容不变。`docs/maintenance/pitfalls.md`、`docs/skills/quick-start.md`、`docs/history/CHANGELOG.md` 同步新约定。
- **兼容**：Skill 功能、脚本命令、冻结规范正文与 `examples/...` 路径不变；解压包首用多一步物化且幂等。未物化时文档明确先运行物化脚本，不出现死链或假称二进制在包内。
- **测试**：各检查脚本新增物化、SHA-256、同目录幂等、不同目录复制、冲突拒绝、keystore base64 解码/损坏负例、包内纯文本合规与禁止文件负例；冻结 `docs/import/**` 8 文件摘要与 `docs/rules/**` 19 条摘要中仅 README 一条按批准变化。

## 备选与否决理由

- **保留二进制只改独立仓库**：主仓仍会多出两个 `SKILL.md` 候选，且独立仓库继续携带 eW 扩展名/keystore，不合规；否决。
- **手工上传去二进制 ZIP**：无法保留冻结教程命令，且每次更新都要手工裁剪，易漂移；否决。
- **改写冻结 `docs/import/**` 规范正文去掉示例命令**：违反冻结约束，且会让已发布规范失配；否决。
- **只靠 CI 旧 base gate 或放宽所有旧 base 回退**：会掩盖真实回归；仅保留严格一次性迁移例外；其余否决。
