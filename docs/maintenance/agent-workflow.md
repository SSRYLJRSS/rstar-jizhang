# 代理分工与交接

适用于任何在 `rust-rewrite/` 里执行改动的 agent（Orca worker、其它 CLI 代理一样）。`AGENTS.md` 是这个项目的工程约束（不能越什么线）；本文件写工作方式（怎么领、怎么派、怎么交、怎么验）。两者冲突时以 `AGENTS.md` 为准。

## 领卡

- 卡来自维护者指派、PR 评论或 `docs/backlog/`。`docs/core-port-v2/`、`docs/ui-migration-v5/`、`docs/maintenance/repair-plan-2026-11-30/` 是历史记录，不再领卡。
- 一次只做一张卡。旧 GOALS、审计、工作包、测试数量都不是当前通过证明。
- 先只读摸底（`git log -S <符号>` + 相关 ADR + 调用链），再动手；不用 grep 片段做全仓改动。已有修复先复验，不重复开发。
- 用户只要方案或评审时，只改他被授权的文档。

## 工作区与并发

- 一个工作区同时只有一个写 agent；bridge/FRB/迁移/二进制改动串行。
- 不覆盖他人未提交的改动。冲突出现在自己没碰过的文件里 → 停下报告，不要猜着改。

## git 纪律

- 只 stage 自己改的文件，用显式路径。禁 `git add -A`、`git add .`、`git stash`、`git reset --hard`、`git clean -fd`、`git commit --no-verify`。
- 提交 `type(scope): summary`；PR 要窄（非机械改动 ≤400 行，含测试与文档），超了拆。
- 提交、推送、对外分发需明确请求。

## 角色

| 角色 | 做什么 | 不做什么 |
|---|---|---|
| 实现者 | 在**一个**工作区里改代码、跑 `scripts/gate.sh`、开 PR、修到 checks 绿 | 不合并、不给自己验收、不改 gate 脚本让自己过 |
| 评审者 | 独立上下文 + 独立 worktree（`git worktree add --detach <path> <sha>`），复跑 gate，逐条找反例 | 不改 tracked 文件、不提交、不推送、不"顺手修一下" |
| 验收人（owner） | 定范围、批准 Class C、按合并 | — |

## 实现者：派活规格（复制后填空）

```
仓库 F:/vibecode/jizhang/rust-rewrite，分支/工作区：<x>。只做这件事：<一句话>。
allowed_paths：<glob 列表>；越界先停下问，不顺手重构、不格式化无关文件。
先复现（能写失败测试就先写），再改；改完跑 `bash scripts/gate.sh`。
你负责到你开的 PR checks 全绿、review 意见答完；合并由 owner 按。
```

## 评审者：派活规格

```
在你的 detach worktree 里工作。不改 tracked 文件、不提交、不推送；结束时 git status --porcelain 必须为空，
作为只读证据写进报告。
范围：<PR 或 diff>。先自己复跑 gate 并记录真实输出，再逐条找反例：算错账、丢数据、并发/幂等、
边界（月/时区/软删）、生成物与契约漂移、注释与实现不符。每条给出 文件:行 + 为什么错 + 最小复现或验证命令。
只认你跑出来的输出和 CI run（headSha 与 PR head 一致），不认实现者自述。没有发现问题也要写你验证了什么。
```

## 交接格式（≤30 行）

1. 卡号/目标一句话
2. 根因或改动要点（一句话）
3. 改动文件（相对路径）
4. gate 实跑：命令、通过/失败数、忽略项
5. 未验证项与下一门
6. 超范围观察（没有就写"无"）

不写"编译通过"当证据，不复述过程，不贴整段 diff。

## 完成纪律

- 不拿跳过项、debug 页面、旧数字或截图冒充通过；既有失败注明来自基线还是本卡，未跑写原因。
- 截图与日志贴 Orca item 或 PR 评论，不进仓库（`docs/evidence/` 是历史存档）。

## 升级为 Class C 的信号

改动碰到 bridge 签名/DTO、schema、CSV 列、备份格式、包名、JNI 符号，或需要新依赖：停下，写 ADR 草案，等 owner 明确同意。读过计划不等于批准。
