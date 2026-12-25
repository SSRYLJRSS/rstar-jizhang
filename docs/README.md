# 文档导航

> 原则：**每个事实只有一个出处**。写文档前先找现有位置，不要复制粘贴出第二份真相。

| 位置 | 内容 | 什么时候读 |
|---|---|---|
| [`../AGENTS.md`](../AGENTS.md) | 维护约定、红线、必跑检查、编码规范、架构地图 | **每次开工前** |
| [`../GOALS.md`](../GOALS.md) | 产品目标、当前状态、已知限制、路线图 | 判断"该不该做/做到哪" |
| [`maintenance/pitfalls.md`](maintenance/pitfalls.md) | 环境、构建、jniLibs 同步、装机 adb、故障速查 | 构建/装机/排障时 |
| [`maintenance/agent-workflow.md`](maintenance/agent-workflow.md) | 代理分工、派活与交接格式 | 派活或评审时 |
| [`maintenance/release.md`](maintenance/release.md) | 版本双改、构建、验签、上传与回滚 | 发布时 |
| [`maintenance/release-checklist.md`](maintenance/release-checklist.md) | 真机覆盖安装、授权、自动记账、对账与备份恢复 | 发布前自测 |
| [`maintenance/auto-verify-matrix.md`](maintenance/auto-verify-matrix.md) | 自动记账逐应用、逐交互的真机验收矩阵与证据格式 | 真机验收自动记账时 |
| [`core-port-v2/README.md`](core-port-v2/README.md) | 小星 v4.0.8 → R星核心移植最终版：范围、依赖、决策门和分卡 | **派移植任务从这里进；每次只读一张卡** |
| [`maintenance/repair-plan-2026-11-30/00-master.md`](maintenance/repair-plan-2026-11-30/00-master.md) | RP 缺陷血缘与验收；先核当前代码 | 修复或复验既有缺陷时 |
| [`ui-migration-v5/README.md`](ui-migration-v5/README.md) | v5.2 视觉与页面验收 | 改 Flutter 页面时按卡取用 |
| [`maintenance/`](maintenance/) | 审计报告等一次性维护记录 | 按文件名取用 |
| [`adr/`](adr/) | 架构决策记录 + 索引（含已批准生效的 ADR-0086～0089 体检重构决策） | 想改结构/依赖/schema 时 |
| [`rules/`](rules/) | 规则包 v1 冻结规范、校验和、合成示例与作者校验/模拟工具入口 | 编写、校验或模拟规则包时 |
| [`rules/v2/`](rules/v2/) | 规则包 v2 冻结规范（`rule-pack-v2`）、校验和、合成示例与测试向量骨架（ADR-0102） | 实现、校验或编写 v2 规则包时 |
| [`import/`](import/) | 18 列标准单表 `standard-ledger-v1` 与带图片账单包 `photo-package-v1`（导入+导出）冻结规范、校验和与合成示例约定 | 导入/导出标准账单或图文包、编写校验工具时 |
| [`skills/quick-start.md`](skills/quick-start.md) | 两个 AI 助手 Skill（规则作者 / 账单转换）的快速上手：助手类型、加载方式、首条提示词、合成示例试用与隐私边界 | 第一次使用 Skill 时 |
| [`ui-spec/`](ui-spec/) | 页面结构、设计语言、逐页规格、差距表 | 改 UI 前 |
| [`research/`](research/) | 原 App 的功能/数据模型/自动记账规则调研 | 需要"原版怎么做"时 |
| [`backlog/`](backlog/) | 未完成的事项与新工作包 | 领任务时 |
| [`archive/workpackages/`](archive/workpackages/) | 已完成工作包原文 | 考古/查实现依据 |
| [`history/CHANGELOG.md`](history/CHANGELOG.md) | 开发期完整记录（只追加） | 查"当时为什么这么改" |
| [`evidence/`](evidence/) | 装机截图证据（历史） | 对照视觉回归时 |

历史文档与归档工作包里的 `AGENTS §N` 是各历史版本残留，不保证对应现行章节，按主题名理解；现行约束以根目录 [`AGENTS.md`](../AGENTS.md) 为准。

## 本目录的维护规则

- 新增/移动文档后**更新本页表格**。
- 过期内容移入 `archive/` 或 `history/`，不要留在主路径制造干扰。
- 截图含用户真实账单：只放 `build-cache/orig-ui/`（gitignore），**不进 docs/**。
