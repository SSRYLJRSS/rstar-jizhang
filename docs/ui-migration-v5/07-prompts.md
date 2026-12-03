# 07 · 用户可直接发送给执行 AI 的提示词

## 1. 推荐使用方式

最稳妥的方式是：把完整 `rust-rewrite` 工程交给有文件和终端能力的执行 AI，先发送“总提示词”，再按 UI-00～UI-13 每次执行一张卡。

如果执行 AI 看不到本地文件，仅粘贴提示词不够；必须同时提供仓库和本迁移包。不要只给它一张 Demo 截图。

---

## 2. 总提示词（先发送这一段）

```text
你要在现有项目 F:\vibecode\jizhang\rust-rewrite 中执行一次全项目 UI 迁移。不是新写 App，也不是只改 Demo。
如果当前环境没有这个路径，先向我确认真实项目根目录；不得在其他位置新建同名工程。

开工前必须完整读取：
1. AGENTS.md
2. docs/ui-migration-v5/README.md
3. docs/ui-migration-v5/00-execution-contract.md
4. docs/ui-migration-v5/09-current-gap-register.md
5. docs/ui-migration-v5/01-target-design.md
6. docs/ui-migration-v5/02-page-specs.md
7. docs/ui-migration-v5/03-data-contracts.md
8. docs/adr/ADR-0037-ui-v5-visual-migration.md

目标视觉以 docs/ui-migration-v5 和仓库相邻目录 ../ui-reference/rstar-demo.html 的 v5.2 为准；真实业务、数据、路由和公共边界以当前代码与已接受 ADR 为准。不要重新讨论视觉方向。

硬性限制：
- 保留 Flutter + Rust + 本地 SQLite + Android 原生悬浮窗架构。
- 保留 material_ui 当前入口、现有路由、三 Tab IndexedStack、统一 saveDetailFull。
- 不新增或升级依赖，不换状态管理、图标库或图表库。
- 不改 Rust、SQL、schema、FRB DTO/生成绑定、JNI、备份格式或 CSV 列。
- 不修改 docs/maintenance/repair-plan-2026-11-30，不重做已经落地的 RP 修复。
- 不覆盖现有未提交修改，不用 git reset --hard / git clean，不 push。
- 不用假数据、假历史、假权限或 toast 冒充完成。
- 接口与组件名先核对 03 的速查表和当前代码；不存在就停止，不自造 searchDetailTotals、AppBottomSheet 等名字。
- 首页最近记录保持固定 3 个日分组；搜索页保持 SearchPageDto 全量笔数 + 单合计；应收应付/帮助/首页显示等占位页不实现新功能。
- 多人历史分摊改金额必须保留 Rust Invalid 与输入，当前单选成员器不得被冒充多人编辑器。

先只做 UI-00，不要立即改产品代码。按 docs/ui-migration-v5/04-work-packages.md 和 05-test-acceptance.md 执行，并把结果写入 docs/ui-migration-v5/10-progress.md。

如果 HEAD 不是指导书核验的 1e3d6646c8c9e301e4a00598daeb3282cc826801，先重新核对代码差距，不要机械套用旧描述。遇到公共接口、依赖、账务语义或他人改动冲突，停止相关部分并请示，不自行绕过。

完成后汇报：基线、现有失败、拟改文件、风险、UI-00 验证结果。等待我发送下一张执行卡。
```

---

## 3. 单卡执行提示词（每轮替换编号）

```text
继续执行 docs/ui-migration-v5/04-work-packages.md 中的 UI-【填写编号】，本轮只做这一张卡。

先重新读取：
- 根 AGENTS.md
- docs/ui-migration-v5/00-execution-contract.md
- 本卡涉及的所有真实文件、调用方、DTO 和测试
- docs/ui-migration-v5/02-page-specs.md、03-data-contracts.md、05-test-acceptance.md 中与本卡有关的章节

严格遵守本卡“允许文件”和 Done。先复现，再最小修改；不要重构整个页面，不要为了通过测试削弱业务校验。

完成后必须：
1. 格式化本卡 Dart 文件并运行 flutter analyze。
2. 运行本卡测试和受影响的共享测试，再按卡片要求运行 flutter test。
3. 从真实入口验证页面，保存 393 浅色、320 深色及本卡指定状态截图。
4. 检查 git diff，不得出现公共接口、生成绑定、依赖或无关文件。
5. 更新 docs/ui-migration-v5/10-progress.md。
6. 汇报改动文件、真实测试结果、截图、未验证项和回滚点。

如果无法满足 Done，就把本卡标为阻塞或待验收，不得写成已完成。完成后停下，等待下一张卡。
```

---

## 4. 报表专项提示词（UI-08 建议直接发这段）

```text
本轮只执行 UI-08：真实 Flutter 报表的月/年、六维构成、趋势、偏好和钻取。

除通用合同外，严格照 docs/ui-migration-v5/03-data-contracts.md：
- 月模式用 CalendarWindows.billingMonthAt；年模式用 CalendarWindows.civilYear。
- 月趋势 6/12 个账单月；年趋势是当年 12 个自然月，且与年度总窗口一致。
- 年模式不显示月预算和每日支出，不把月预算乘 12。
- 六维使用 dayGroupsWindow 的完整窗口记录与 DetailDto 字段，不使用前 200/300 条分页结果。
- 标签和成员是多归属完整金额，不按人数/标签数平分；空值进入独立桶。
- 排行/占比共享同一 buckets，Top 5 + 其他，百分比合计 100。
- 钻取沿用当前 `/list` 入口，携带 bookId、显式 startMs/endMs、detailType 和维度 id；ListPage 必须在完整窗口上本地过滤。0 不能冒充空值筛选，SearchFilterDto 没有独立收支类型字段，不要塞入不存在的 type。
- 加 generation 防止旧请求覆盖新期间，趋势请求有界并发。

先写窗口和聚合纯 Dart 测试，再改 UI。不得新增 Rust 聚合接口或改 DTO。若认为必须改公共接口，停止并提交理由、性能证据和 ADR 草案。

顶栏左右各 48dp、中间 Expanded，日期真正居中，报表顶栏无齿轮；设置入口只保留“侧栏 → 设置 → 自定义报表”。

验收必须包含跨账单月、跨年、多标签、多成员、无商家、负结余、快速切换、全部钻取和 320/393 浅深截图。
```

---

## 5. 原生悬浮窗专项提示词（UI-12 建议直接发这段）

```text
本轮只执行 UI-12：Android AutoPanel.kt 的视觉和分类交互，不改自动捕获与 Rust 业务。

先读 ADR-0020、ADR-0021、ADR-0024、ADR-0029 和当前 AutoPanel.kt。保留 TYPE_ACCESSIBILITY_OVERLAY、categoryId、nativePanelData/nativeConfirmDraft/nativeDiscardDraft 和 panel_json。取消走 discard，存草稿直接 dismiss，保存走 confirm；不要自造 catId、keepDraft 或修改 RstarAccessibilityService.java。0030～0033 不是悬浮窗依据。

目标：
- 内容水平 16dp，金额有浅色表面和内部留白，不贴边。
- 一级大类横向切换；当前组快捷小类四列，默认最多 12 个，沿用常用排序。
- “全部”进入左侧大类、右侧小类、双列独立滚动的完整选择器。
- 搜索跨所有大类，结果显示“大类 / 小类”。
- 进入、返回和选择后保留金额、类型、账户、目标账户、备注、分类和草稿 id。
- 转账不显示分类，两个账户同排；中部滚动，底部按钮固定，320dp 不换行。
- 保存防双击，失败不关窗，服务销毁不残留窗口。

Kotlin 只渲染和收集输入，不查库、不算余额、不实现判重/幂等。只消费现有 panel_json.labels；需要新文案 key 时停止请示，不硬编码中文或擅改 Rust。没有真机结果时只能写“代码和编译已验证，真机未验证”，不能用 Demo 截图签收。

完成后提供 Kotlin/debug 构建结果和真机权限、IME、返回键、字体缩放、深色、100+ 分类、保存失败、重复点击、点击穿透、服务重启的逐项证据。
```

---

## 6. 允许连续执行全部卡片的提示词

只有希望执行 AI 一次推进到底时才发；仍要求每卡过门，不是跳过汇报。

```text
按 docs/ui-migration-v5/README.md 的顺序连续执行 UI-00～UI-13。每完成一张卡立即运行该卡验收并更新 10-progress.md，再进入下一卡；不得把全部修改堆到最后一次测试。

本授权仅覆盖 UI 呈现、现有接口调用和对应测试，不覆盖公共接口、schema、依赖、Rust 业务、JNI、备份/CSV 或发布。遇到停止条件时暂停相关卡，继续其他不受影响卡之前先说明文件隔离是否安全。

每张卡必须保留真实测试和截图证据。UI-12 没有真机不得标完成；最终只能是“部分完成”直到该项有证据。不要 commit 或 push，除非我另行明确要求。
```

---

## 7. 中断后续做提示词

```text
继续上次 UI 迁移。不要凭聊天记忆直接改文件。

先读 docs/ui-migration-v5/10-progress.md、git status、当前 diff 和正在执行卡的允许文件，核对磁盘实际状态。找出最后一个证据完整的卡片，从未完成项继续；不要重做已完成卡，不要覆盖已有修改。

先汇报：当前基线、正在执行的卡、已验证项、剩余项、是否发现与进度文档不一致。确认后继续一张卡。
```

---

## 8. 独立审查提示词（实现后发给另一个 AI）

```text
请只读审查这次 v5.2 UI 迁移，不要立即修改代码。

依据根 AGENTS.md、docs/ui-migration-v5/00～06、ADR-0037 和当前 diff，重点找：
1. 公共接口、schema、依赖或生成绑定是否被擅改。
2. 是否绕过 saveDetailFull、分页全量合计、账单月或自动幂等。
3. 年度是否与 12 个自然月点对账，月度是否仍用 CalendarWindows.billingMonthAt。
4. 标签/成员是否被错误平分，空值桶是否被丢弃或用 0 假筛选。
5. 多人历史分摊是否被静默清空/均摊/缩放；当前单选成员器是否被冒充多人编辑器。
6. 搜索页是否伪造收入/支出分项；全量结果是否真实来自 SearchPageDto.totalCount/totalAmountCents。
7. 应收应付、帮助、首页显示和设置内其他占位项是否被越权实现；release 门控是否保留。
8. 是否仍有 release 假入口、工程话术、假历史或假权限。
9. 账户 12dp、报表居中、320/393、深浅色、48dp 触控是否真有证据。
10. AutoPanel 是否完整保留输入、保存语义和窗口生命周期。
11. 测试是否真实执行，未验证项是否被隐瞒。

按严重度报告具体文件、复现方式和证据；不要只给抽象建议。没有证据的推断标为待确认。
```

---

## 9. 最终验收提示词

```text
现在执行 UI-13 最终验收，不再扩展新功能。

按 docs/ui-migration-v5/05-test-acceptance.md 的发布门逐项核验，按 06-delivery-rollback.md 输出最终交付。检查完整 diff、所有路由、统一保存、金额一致、月/年报表、六维钻取、偏好持久化、自动设置和 Android 真机证据。

任何未运行项写“未验证”，任何失败项保持任务未完成。不要把浏览器 Demo 的通过记录复制成 Flutter/Rust/Android 结果。
```
