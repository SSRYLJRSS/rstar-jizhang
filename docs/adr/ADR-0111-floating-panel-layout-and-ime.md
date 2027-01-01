# ADR-0111：悬浮记账面板 3/5 高度滚动布局、系统数字键盘与两按钮收口

- 状态：已接受（Accepted，owner 2027-01-01 已确认方向；本 ADR 于第 0 批落盘，代码实施按第 1/2a/2b/3 批推进）
- owner 确认记录：owner 已审阅悬浮面板重做 demo（3/5 整屏高度、无自绘键盘改系统数字键盘、自动/快速统一两按钮、主色沿用 App 现有主题蓝）并在聊天明确批复按 demo 方向落地；ADR 落盘属第 0 批，开工前 owner 已确认方向。
- 日期：2027-01-01
- 编号依据：核对 `origin/main:docs/adr/README.md`，最新已分配编号为 `ADR-0110`（`ADR-0110-backup-streaming-limits-and-exclusions.md`），故本决策顺延编号为 **ADR-0111**。
- 相关：[ADR-0037](ADR-0037-ui-v5-visual-migration.md)（v5.2 视觉与令牌）、[ADR-0078](ADR-0078-panel-note-photo.md)（面板备注与照片）、[ADR-0083](ADR-0083-single-currency-ledger-display.md)（单币种纯数字展示）、[ADR-0094](ADR-0094-unify-record-panel-ui.md)（悬浮面板统一为 Flutter）

## 取代/修订与沿用

- **取代/修订 [ADR-0094](ADR-0094-unify-record-panel-ui.md) 决策 2（面板操作栏）**：自动与快速模式统一渲染两按钮底栏（「取消」「保存」），移除面板内独立「存草稿」按钮；保留 `RecordPanelState` 与 `rstar/record_panel` 协议中的 `saveDraftClose` 兼容路径（面板 UI 不再暴露入口）；保留自动「取消」=`discardAndClose`（删草稿）、`✕`/遮罩/BACK=`dismiss`（保留草稿）。
- **取代/修订 [ADR-0094](ADR-0094-unify-record-panel-ui.md) 决策 6（金额输入方式）**：取消悬浮面板自绘数字键盘（`RecordKeypad`）与计算器入口，改用共享 `RecordAmountBlock` 内联 `TextField` 调起 Android 系统数字/小数键盘；**决策 6 中的 SPIKE-1 单路 IME/insets 不双扣约束、无自动聚焦、BACK 先收键盘再关弹层/面板、时间滚轮复用与旋转规则继续沿用**。
- **实作对齐 [ADR-0094](ADR-0094-unify-record-panel-ui.md) 既有决策 1（不构成修订/取代）**：ADR-0094 决策 1 原文已规定不继承 `ADJUST_RESIZE`、统一使用 `SOFT_INPUT_ADJUST_NOTHING`；本批次仅修正 `RecordPanelHost.kt` 在 API < 30 遗留的 `ADJUST_RESIZE` 实作偏差使其回归决策 1，并保留单窗口 `TYPE_ACCESSIBILITY_OVERLAY`、专用复用 `FlutterEngine`、首帧顺序与加载/错误壳。
- **实施落盘记录（第 0 批已完成）**：已随本 ADR 在 `docs/adr/ADR-0094-unify-record-panel-ui.md` 顶部注记及**决策 2、6** 处标注「被 ADR-0111 取代/修订」（注：决策 6 的 SPIKE-1 单路 insets 约束沿用；决策 1 属实作对齐，不标取代/修订），并同步更新 `docs/adr/README.md` 与 `docs/maintenance/pitfalls.md` §10。

## 背景

ADR-0094 将悬浮记账面板迁为 Flutter 后，面板默认采用 `kRecordPanelTopGap = 24dp` 撑满约 92% 屏高，底部叠加 244dp 自绘键盘（右列仅 1 颗退格键、留出 68×180dp 空白洞）与 72dp 独立操作栏，挤压上方表单导致时间行被截断、备注/照片藏在屏外，且自动模式三按钮拥挤。为对齐 owner 目标布局，需在严守 ADR-0094 单窗口/引擎/状态机/零公共契约变更的前提下，重做面板比例、交互与共享组件复用。

## 决策

1. **整屏 3/5 高度与固定头尾+中间滚动骨架**：
   - 面板目标高度固定按**整屏逻辑总高 `fullDisplayH` × 60%** 计算并钳制：`target = (fullDisplayH * 0.60).clamp(460.0, 560.0)`；`fullDisplayH` 由 `RecordPanelHost` 在 `open` 与 `appearanceChanged` 通道消息中下发只读 `displayHeightDp`（API ≥ 30 取 `currentWindowMetrics.bounds.height() / density`，API < 30 取 `Display.getRealMetrics` 整屏高 / `density`，不随 IME/状态栏/导航栏变化；Dart 测试无宿主字段时回落 `MediaQuery.sizeOf(context).height`）。
   - 外层布局链固定为 `Padding(bottom: effectiveInset)` → `SafeArea(top: true, bottom: false)` → `LayoutBuilder`；可用上限 `cap = max(0.0, constraints.maxHeight - kRecordPanelTopGap)`（唯一顶部留白常量 `kRecordPanelTopGap = Tokens.s24 = 24dp`），最终高度 **`panelH = min(target, cap)`**；宽屏/平板限宽 `480dp` 居中。
   - 骨架采用底部锚定 + `28dp` 顶圆角 + `32×4dp` 浅灰拖动手柄（`Tokens.sheetHandleWidth/Height`）+ 固定顶栏 + 中间 `Expanded(SingleChildScrollView)`（金额框 → 类型分段 → 分类组横排与当前组 4 列网格 → 账户横排 chips/转账双端 → 内联备注/时间与照片区）+ 固定底栏。极矮/横屏/IME 降级按 5 档阶梯（`footerH ≈ 60dp`）：`full`（竖屏且宽 ≥320 且 `panelH ≥ 320`）→ `compact`（`cap ≥ footerH+96dp`，即 ≥156dp；保留固定底栏+滚动内容）→ `imeMinimal`（`footerH+48dp ≤ cap < footerH+96dp`，即 108–155dp；隐藏头尾，显示 48dp 聚焦输入条含完成按钮 + 极简内容）→ `imeInputOnly` 仅聚焦输入条（`32dp ≤ cap < 108dp`；贴键盘上沿，无头尾）→ `cap < 32dp` 时停止抬升（面板留原位被键盘遮挡，靠 IME action/BACK 收键盘后恢复）。

2. **取消自绘金额键盘，改用系统数字键盘与固定 2 位小数**：
   - 快速与自动模式均不再挂载 `RecordKeypad` 与 `_openCalculator`；金额输入复用 `RecordAmountBlock` 内联 `TextField`（`TextInputType.numberWithOptions(decimal: true, signed: false)`，`textInputAction: done`），打开面板时不自动聚焦、不弹 IME，点按金额框再聚焦调起系统数字键盘。
   - **固定 2 位小数限制**：遵循「零 Rust/payload/JNI/FRB 改动」，面板与现有 `auto.rs:712`/`AmountInput()` 一致，固定按 2 位小数解析与展示（不提供 0 位小数币种禁点分支）；自动模式初始预填以 `formatCents(cents, decimals: 2)` 展示 2 位小数（如 `36.00`）。
   - 金额唯一数据源仍为 `RecordPanelController._amountInput`（`i64` 分、禁浮点），新增 `setAmountText` / `setAmountFromCents` / `clearAmount` 经 `tryParseAmountText` 解析；输入中不改写 `TextEditingController.text` 避免光标跳动，失焦/提交时规范化显示；最终业务校验仍独占在 Rust。

3. **全 API `SOFT_INPUT_ADJUST_NOTHING` 与 IME 抬升单路防双扣**：
   - `RecordPanelHost.kt` 窗口 `softInputMode` 全 API 统一设为 `SOFT_INPUT_ADJUST_NOTHING`（API ≥ 30 走 `FlutterView` metrics 单路，宿主不挂额外 insets listener；API < 30 窗口不缩小，宿主继续通过 `computeImeBottomPx` 下发 `insets{sessionId, imeBottomPx}`）；Dart 侧 `effectiveInset = max(viewInsets.bottom, hostImeBottomPx / dpr)` 保持唯一单路，杜绝双扣。
   - IME 弹出时整张面板随 `Padding(bottom: effectiveInset)` 上移，固定底栏停靠在系统键盘正上方，`cap` 自动防止撞顶状态栏，并通过 `Scrollable.ensureVisible` 保证聚焦字段可见；点开任何二级选择器（全部分类/账户/时间）前先 `unfocus` 收键盘；BACK 保持先收 IME → 关内部弹层 → 根层 `dismiss`。

4. **统一两按钮底栏与取消/草稿语义**：
   - 自动与快速模式底栏统一为全宽两按钮「取消」「保存」，移除「存草稿」按钮。
   - 取消与关闭语义严格沿用既有通道命令与 `RecordPanelState` 状态机（Dart 绝不直调 JNI）：快速「取消」=`dismiss`；自动「取消」=`discardAndClose`（宿主执行 best-effort `nativeDiscardDraft` 后关闭）；自动与快速「保存」=`save`（事务内入账并消费草稿，不重复建稿）；右上 `✕` / 遮罩 / 键盘收起后的系统 BACK = `dismiss`（关闭面板并保留原自动草稿在草稿箱，不丢识别结果、不新建重复草稿）。
   - `saveDraftClose` 命令在 `RecordPanelGateway`、`RecordPanelController`、`RecordPanelState` 及 l10n 键 `recordPanelSaveDraftConfirm` 保留作协议 v1 兼容（面板 UI 不暴露入口，明示为兼容死路径），避免无必要破坏既有协议与 Java 状态机测试。

5. **共享组件隔离与既有配色复用**：
   - 全部新增样式走共享组件可选参数，默认值 100% 保持现行外观（不改动 `CreatePage`、`auto_bookkeeping_page` 与 `key_pad.dart`）；面板主色与选中柔底直接读 `Theme.of(context).colorScheme.primary` 与 `primary.withValues(alpha: Tokens.alphaMedium)`（默认种子 `Tokens.seed = 0xFF2C7AD9` 经 `ColorScheme.fromSeed` 生成浅色主色 `#3F5F90`，实际值以 `theme_contrast_test` 锁定值为准），不改 App 主题定义。

## 影响

- **正向**：消除 92% 满屏压迫与键盘空洞；全 API IME/高度基准统一无双扣；自动/快速操作心智统一；共享组件与首页零分裂；零 Rust/JNI/FRB/SQLite/权限/依赖新增。
- **有意取舍**：移除面板计算器入口 `_openCalculator`；内联备注替代 `RemarkSheet` 放弃最近备注候选 chips；面板暂维持固定 2 位小数（与现网一致）。
- **测试与文档**：需同步更新 `RecordPanelHost.kt`、`RecordPanelController`、`RecordPanelPage` 及全套面板 widget/单测（`record_panel_flow_test`、`record_panel_layout_a11y_test`、`record_panel_session_test`、`record_panel_controller_test`、`record_components_test`、`panel_harness`、`theme_contrast_test`）、`CreatePage`/`auto_bookkeeping_page` 回归与 `docs/maintenance/pitfalls.md §10`。

## 备选与否决理由

- **在 `nativePanelData` 新增 `currencyDecimals` 以支持 0 位币种禁点**：触及 Rust payload/schema/宿主白名单，违背“先减法、零公共边界改动”原则；否决，维持固定 2 位小数。
- **保留 API < 30 `SOFT_INPUT_ADJUST_RESIZE` 并在 Dart 侧按版本分支扣减**：窗口缩容导致 `MediaQuery.size.height` 失真且各 ROM 对 `vframe` 与 `viewInsets` 行为不一，极易双扣；否决，统一 `SOFT_INPUT_ADJUST_NOTHING` + `displayHeightDp`。
- **删除 `saveDraftClose` 协议与 Java 状态机分支**：无收益却触碰协议 v1 与既有 Java 状态机测试；否决，保留兼容但移除 UI 入口。
- **将自动模式「存草稿」移至顶栏右上**：增加顶栏噪音且与非破坏关闭（`✕`/遮罩/BACK 保留草稿）语义重叠；owner 已定稿统一两按钮，否决。
