# R 星记账 v5.2 UI 迁移工程包

> 状态：可执行指导书（2026-12-01 事实修订版）；不是 “真实 App 已完成迁移” 的证明。
> 初版编写：2026-11-30；独立审查后修订：2026-12-01。
> 修订依据：[11-review-findings.md](11-review-findings.md)。该文件保留历史审查内容，不再作为接口事实来源。
> 核验代码基线：
>
> `1e3d6646c8c9e301e4a00598daeb3282cc826801`
>
> （
>
> `docs(rules): 严格同步程序开发AGENTS.md约束`
>
> ）。
> 目标：把用户已逐页验收的 v5.2 Demo 视觉与交互，分阶段移植到现有 Flutter + Rust + Android 原生工程，同时保持账务正确性、公共边界、历史数据与已落地修复不变。

## 1. 先读什么

执行者不得只打开 Demo 就开始改页面。按以下顺序阅读：



1. 根目录 `AGENTS.md`。

2. 本目录 [00-execution-contract.md](00-execution-contract.md)：授权范围、冲突优先级、禁止事项、停止条件。

3. [09-current-gap-register.md](09-current-gap-register.md)：当前代码已有能力与本次真实差距。

4. [01-target-design.md](01-target-design.md)：唯一目标视觉与组件合同。

5. [02-page-specs.md](02-page-specs.md)：逐页面、弹层和原生悬浮窗规格。

6. [03-data-contracts.md](03-data-contracts.md)：账期、聚合、钻取、偏好、保存与状态保留。

7. [04-work-packages.md](04-work-packages.md)：UI-00～UI-13 执行卡。

8. [05-test-acceptance.md](05-test-acceptance.md)：每层测试和发布门。

9. [06-delivery-rollback.md](06-delivery-rollback.md)：证据、交付和回滚格式。

10. 实施期间把状态写入 [10-progress.md](10-progress.md)。

用户直接把 [07-prompts.md](07-prompts.md) 的提示词发给执行 AI。官方依据及适用边界见 [08-official-references.md](08-official-references.md)。

## 2. 输入资产



以下行内路径统一以 `rust-rewrite/` 为基准；Markdown 链接自身仍按所在文档目录解析。

| 资产            | 路径                                                  | 用途                   |
| ------------- | --------------------------------------------------- | -------------------- |
| v5.2 高保真 Demo | `../ui-reference/rstar-demo.html`             | 视觉、布局、交互的验收参照；不是数据来源 |
| 最终设计方案        | `../ui-reference/redesign-final-plan.md`      | 设计决策背景               |
| 全项目 UI 提示与规范  | `../ui-reference/ui-implementation-prompt.md` | 次级页面补充说明             |
| 浏览器验收记录       | `../ui-reference/demo-validation.md` 第 13 节   | 已验证的 Demo 行为和验证边界    |
| 最终截图          | `../ui-reference/validation/v5_*.png`         | 对照图；旧版悬浮窗截图不是目标      |
| 原版行为证据        | `docs/ui-spec/`、`build-cache/orig-ui/`              | 信息架构、真实能力与原版选择器行为    |
| 当前 UI 迁移 ADR  | `docs/adr/ADR-0037-ui-v5-visual-migration.md`       | 对旧视觉方案的明确替代关系        |

不要修改 Demo 来 “适配” 真实代码中的错误。发现 Demo 与真实数据合同冲突时，按 `00-execution-contract.md` 的优先级处理并记录。

## 3. 当前基线：必须保留，不得重做

在核验基线中，以下工作已经有已接受 ADR 或落地提交：



* ADR-0028：统一 `saveDetailFull` 保存链路；新增、编辑、再记和自动草稿不得分叉。

* ADR-0020/0021/0024：原生无障碍 overlay、捕获过滤、分类选择与草稿语义。

* ADR-0027：真实本地账单月 `[startMs, endMs)`；月初起点 1～31，并 clamp 到目标月最后一天。

* ADR-0029：自动事件身份与幂等；自动草稿不得绕过统一入账事务。

* ADR-0035：分页全量笔数/合计、稳定排序与成员分摊一致性。全量搜索结果为 `SearchPageDto.totalCount/totalAmountCents`，不是独立 totals API。

* ADR-0034：总预算 / 分类预算和图表钻取。

* ADR-0036：release 假入口门控；占位页不得被当成已实装功能。

* 当前 `DetailDto` 已包含 `groupId/categoryId/accountId/shopId/tagIds/memberIds/detailType/amountCents/timeMs/includeInBudget` 等字段，足以支撑首版六维构成，不需要为此改数据库或 FRB。

`docs/maintenance/repair-plan-2026-11-30/` 是用户已有的只读审计 / 修复计划目录。当前基线已包含对应 RP 提交，不得把计划中的 “未修复” 描述当成当前代码事实，也不得重新实施、改写或删除该目录。

## 4. 执行顺序



| 顺序 | 卡片    | 交付内容                   | 前置                |
| -- | ----- | ---------------------- | ----------------- |
| 1  | UI-00 | 基线、现有失败、页面 / 接口快照      | 无                 |
| 2  | UI-01 | token、主题、卡片、圆标、文本 / 图标 | UI-00             |
| 3  | UI-02 | 通用 Sheet、双列选择器、状态组件    | UI-01             |
| 4  | UI-03 | 外壳、首页账名下拉、抽屉去重、账本入口    | UI-01             |
| 5  | UI-04 | 记一笔和分类选择               | UI-02、UI-03       |
| 6  | UI-05 | 明细、搜索、筛选、批量态           | UI-02、UI-03       |
| 7  | UI-06 | 账户与资产报表                | UI-01             |
| 8  | UI-07 | 设置、自定义报表与真实偏好          | UI-01             |
| 9  | UI-08 | 月 / 年报表、六维构成、趋势和钻取     | UI-02、UI-05、UI-07 |
| 10 | UI-09 | 预算、周期、报销               | UI-01、UI-03       |
| 11 | UI-10 | 回收站、备份、导入导出、云盘、关于等次级页  | UI-01             |
| 12 | UI-11 | 自动记账 Flutter 设置页       | UI-01             |
| 13 | UI-12 | Android 原生悬浮窗与完整分类选择器  | UI-11；需真机         |
| 14 | UI-13 | 全量回归、release、证据和交付     | 所有已完成卡片           |

允许并行阅读，不允许两个执行者同时改同一文件。每张卡完成后必须独立通过本卡验收；不得用 “最后再统一修” 跳过中间门。

## 5. 默认技术决策



* 保留 `material_ui` 当前入口、`MaterialApp`、三 Tab 外壳、现有 StatefulWidget / 路由和 RustLib 调用。

* 不新增状态管理、图标库、图表库、测试框架或 UI 包；`fl_chart` 已存在，继续使用。

* 不改 Rust、SQL、schema、bridge DTO、JNI 签名、备份格式和 CSV 列。

* 六维构成首版在 Dart 展示层使用 `dayGroupsWindow` 返回的完整窗口记录聚合；成员 / 标签采用多归属口径，不能伪造成金额分摊。

* 年度报表使用自然年 `[当年 1 月 1 日, 次年 1 月 1 日)` 与 12 个自然月；月度报表继续使用真实账单月。详见数据合同。

* 自定义报表使用现有 `getConfig/setConfig` 保存纯展示偏好，不新增表。

* 首页最近记录保持当前固定 3 个日分组；搜索页全量结果使用 `SearchPageDto.totalCount/totalAmountCents`，不伪造成收入/支出/结余三分量。

* 应收应付、帮助、首页显示及设置内其他未实装项只保留占位与 release 门控，不在 UI 迁移中实现功能。

* 成员真实分摊模型为 `MemberShareDto`；当前 Flutter 成员选择器为单选，多人历史分摊改金额遵守 ADR-0035，不自动均摊/清空/缩放。

* 原生悬浮窗继续是 Android `TYPE_ACCESSIBILITY_OVERLAY`，不是 Flutter 页面；只改 View 呈现和输入状态，不迁移业务规则到 Kotlin。

## 6. 完成定义

只有同时满足以下条件，才能声称 “UI 迁移完成”：



1. 页面地图内每个入口均有迁移结果或明确保留原因；没有 release 假入口。

2. v5.2 的浅色、深色、320/393 宽度、长文本、空 / 加载 / 失败 / 禁用状态通过验收。

3. 首页、明细、报表、预算在同账期下金额一致；新增、编辑、软删、恢复后同步。

4. 月 / 年、六维构成、趋势、每日支出和钻取均按数据合同核对，无伪造历史或总计。

5. 记一笔、再记、自动草稿继续走统一保存，不重复、不丢字段。

6. Android 悬浮窗完成真机权限、IME、返回键、服务销毁、重复保存和点击穿透验证。

7. `flutter analyze`、`flutter test` 通过；如实际改到 Rust/Kotlin/ 打包，再执行对应测试和构建门。

8. 所有未执行项在交付报告中明确写 “未验证”，不能用 Demo 截图替代。

## 7. 本指导书不授权的事项



* 不授权重搭 App、换框架、换状态管理、升级依赖或重新设计已确认的视觉路线。

* 不授权修改公共数据边界；确需时停止相关卡片，先提交 ADR 给用户确认。

* 不授权真实账本上传、真实支付截图外发、真实 token / 授权码写入文档。

* 不授权 push、发布、删除历史、覆盖他人未提交改动或执行 `git reset --hard` / `git clean`。

* 不授权把 “代码已写” 表述成 “真机已通过”。