# 文档导航

> 原则：**每个事实只有一个出处**。写文档前先找现有位置，不要复制粘贴出第二份真相。

| 位置 | 内容 | 什么时候读 |
|---|---|---|
| [`../AGENTS.md`](../AGENTS.md) | 维护约定、红线、必跑检查、编码规范、架构地图 | **每次开工前** |
| [`maintenance/pitfalls.md`](maintenance/pitfalls.md) | 环境、构建、jniLibs 同步、装机 adb、故障速查 | 构建/装机/排障时 |
| [`maintenance/release.md`](maintenance/release.md) | 版本双改、构建、验签、上传与回滚 | 发布时 |
| [`maintenance/release-checklist.md`](maintenance/release-checklist.md) | 真机覆盖安装、授权、自动记账、对账与备份恢复 | 发布前自测 |
| [`maintenance/rule-skill-dev.md`](maintenance/rule-skill-dev.md) | 规则作者 Skill 的维护者流程：打包、门禁、SkillHub 兼容检查、独立仓库同步与 `scripts/rule_v1_legacy/` 定位 | 维护规则作者 Skill 或改打包/门禁时 |
| [`maintenance/`](maintenance/) | 构建、发版、踩坑与 allowlist 等维护文档 | 按文件名取用 |
| [`adr/`](adr/) | 架构决策记录 + 索引 | 想改结构/依赖/schema 时 |
| [`rules/`](rules/) | 规则包 v1 冻结规范、校验和、合成示例与作者校验/模拟工具入口 | 编写、校验或模拟规则包时 |
| [`rules/v2/`](rules/v2/) | 规则包 v2 冻结规范（`rule-pack-v2`）、校验和、合成示例与测试向量骨架（ADR-0102） | 实现、校验或编写 v2 规则包时 |
| [`reports/v1-expressiveness-audit.md`](reports/v1-expressiveness-audit.md) | 规则包 v1 表达能力审计依据 | 核对规则表达边界与官方包覆盖时 |
| [`reports/v2-expressiveness-audit.md`](reports/v2-expressiveness-audit.md) | 规则包 v2 表达能力审计（38 条合成基准）与覆盖边界；V2-4B 历史三方口径，V2-7 起现行审计为冻结期望 vs Rust v2/Python v2（ADR-0101） | 核对 v2 规则包表达边界与官方覆盖时 |
| [`reports/v2-golden-coverage.md`](reports/v2-golden-coverage.md) | 规则包 v2 全分支黄金覆盖（191 条合成场景）与差异/修复记录 | 核对 v2 官方规则包与 v1 内置行为对齐时 |
| [`reports/upgrade-path-matrix.md`](reports/upgrade-path-matrix.md) | 随包官方 v2 种子升级路径矩阵（表 A 升级前状态 / 表 B 首启动作与网络）、V2-6S 验证状态与 V2-7 C 追加（删内置后的升级/回滚、本树实测与 UNVERIFIED） | 核对 V2-6S/V2-7 首次启动、升级、离线、同意、冲突、回滚时 |
| [`import/`](import/) | 统一标准账单包 `ledger-package-v1`、标准单表 `standard-ledger-v1/v2`、带图片账单包 `photo-package-v1/v2` 与账户初始化包 `rstar-account-init-v1` 规范、校验和与示例约定 | 导入/导出统一标准账单包、标准账单、图文包或账户初始化包，或编写校验工具时 |
| [`skills/quick-start.md`](skills/quick-start.md) | 两个 AI 助手 Skill（规则作者 / 账单转换）的快速上手：助手类型、加载方式、首条提示词、合成示例试用与隐私边界 | 第一次使用 Skill 时 |
| [`history/CHANGELOG.md`](history/CHANGELOG.md) | 开发期完整记录（只追加） | 查"当时为什么这么改" |

历史文档里的 `AGENTS §N` 是各历史版本残留，不保证对应现行章节，按主题名理解；现行约束以根目录 [`AGENTS.md`](../AGENTS.md) 为准。

## 本目录的维护规则

- 新增/移动文档后**更新本页表格**。
- 过期内容移入 `history/` 或直接删除（历史留在 git），不要留在主路径制造干扰。
- 截图含用户真实账单：只留本地（不入库），**不进 docs/**。
