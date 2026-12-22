# ADR-0093：自动记账悬浮窗与草稿编辑 Flutter 时间选择器（73B/73C）

- 状态：已批准（owner 2026-12-21 批准 73-1 / 73-3 C 级公共边界；已实施）；部分被 ADR-0094 取代（自动/快速面板时间传输与 `DateTimeOverlayHost`/`date_time_overlay` 由 ADR-0094 取代，共享滚轮/时间契约/73B 回归保留）
- 状态注记（2026-12-22，ADR-0094）：保留共享 `showDateTimeWheelPicker` 与时间/写入语义；自动面板时间 overlay 传输由 ADR-0094 取代。
- 相关：ADR-0020（自动记账悬浮窗）、ADR-0066（快速记账）、ADR-0078（备注/照片）、
  ADR-0083（单币种账本方向）
- 实施：`DateTimeOverlayHost.kt`、`DateTimeOverlayState.java`、`PanelTime.java`、
  `AutoPanel.kt`、`AutoPanelTheme.kt`、`RstarAccessibilityService.java`、
  `QuickEntry.java`、`date_time_overlay.dart`、`date_time_wheel_picker.dart`、
  `api.rs`、`api_impl/auto.rs`、`auto_bookkeeping_page.dart`、
  `auto_bookkeeping_gateway.dart`、`auto.rs`、`auto_jni.rs`、`api_impl/detail.rs`、
  `i18n.rs` 及 FRB 生成物

## 背景

自动记账悬浮窗此前只能在原生 Kotlin 面板中展示时间，无法复用 Flutter 记账页的
日期时间滚轮。73B 需要在既有 `TYPE_ACCESSIBILITY_OVERLAY` 窗口内嵌入一个透明
Flutter 视图承载同一 `showDateTimeWheelPicker`，同时不新增窗口、Activity、权限、
依赖、Android 资源文案或 FRB 公开生成物，并保证系统 BACK、遮罩、旋转与宿主清理
都不会绕开唯一退场控制器或误关底层页面。

## 决策

1. **窗口与渲染层**：`AutoPanel.show()` 在既有窗口参数上声明
   `FLAG_HARDWARE_ACCELERATED`，`DateTimeOverlayHost` 检测 `root.isHardwareAccelerated`
   并在 `AutoPanel.root` 内按「原生面板 → 唯一原生 32% scrim → 透明
   `FlutterTextureView(setOpaque(false))` 的 `FlutterView` → 不绘制颜色的加载触摸
   拦截层」叠放；不新增窗口或 Activity，不撤原生 scrim，Dart 侧不画满屏遮罩，barrier
   透明但保留触摸拦截。硬件加速不可用或 engine/首帧/关闭失败时按 73-6 失败收口：
   清理视图、保留面板与 `occurredMs`、提示专用 `autoPanelTimeUnavailable`。
2. **惰性 engine 与状态机**：`DateTimeOverlayHost` 只执行 Android 副作用；会话状态
   （`nextSessionId`、`activeSessionId`、`dartStarted`/`dartReady`、`openSent`/
   `pendingOpen`、phase、引擎健康、一次性 cleanup token）全部委托纯 Java
   `DateTimeOverlayState`。`FlutterEngine(applicationContext, null, false)` 首次点
   时间行时创建，先安装 `MethodChannel("rstar/date_time_overlay")` 再显式执行一次
   零参入口 `dateTimeOverlayMain`；健康引擎跨会话复用，`dartStarted && !dartReady`
   的坏引擎在下次 open 前销毁重建。启动超时 5s 只覆盖到 `interactive`，关闭超时 3s
   只从 `closing` 起算。
3. **通道生命周期**：Dart 启动每 engine 只发一次 `overlayReady`；宿主发
   `open {sessionId, initialMs, lang, swapAmountColors, dark, insetsDp}`，Dart 回
   `interactive`/`shown`/`closing`/`picked`/`cancelled`（全部带 `sessionId`）；宿主
   发 `back {sessionId}` 与 `abort {sessionId}`。Dart 维护 currentSessionId、phase、
   generation/pendingToken、hasRoute 与 activeExitController，post-frame、route
   Future 和回调写状态前校验 session/阶段/token；宿主直接清理仅在 `openSent==true`
   时先发 `abort` 再移除视图，冷启动未发 `open` 不调通道。`CLOSING` 中
   `dispatchBack` 立即消费且不转发 Dart。
4. **唯一退场门**：overlay 在推 route 前创建 `DateTimeWheelExitController(sessionId: id)`
   并作为必填参数传入共享 `showDateTimeWheelPicker`；route 层以 PopEntry 拦截首次
   BACK，显式接管透明 barrier 点击，首次不直接 pop，统一调用
   `controller.requestExit(reason)`。`bindRoute`/`markReady` 之前只排队唯一待办，
   就绪后校验准确 route `isCurrent`；controller 的 `closingSent`/`popInFlight`
   one-shot 门保证 `onClosing` 恰一次先于唯一一次 `maybePop()`，反向动画期间本
   route 保持 current，重复遮罩/BACK/旋转/确认不增加信号或 pop；确认结果只在
   controller 接受后提交，`_startExit` 在 `onClosing` 后、`maybePop` 前复查未失效与
   `isCurrent`。`_handleRoutePopped` 仅作为外部强制 pop 的降级补记。旋转取消只适
   用于 `launching`/`interactive` 且打开时记录的 size/方向真实变化；`closing`/`idle`
   忽略。
5. **时间与 JNI 契约**：`AutoPanel` 打开时取一次 `now` 的分钟整点 `panelOpenMs`，
   草稿已有 `time_ms>0` 逐毫秒保留原值，`time_ms<=0` 与快速面板以 `panelOpenMs`
   为初值；滚轮确认产生的新值归零到分钟整点，未打开/取消/遮罩/返回保留原秒/毫秒。
   JNI `nativeConfirmDraft(..., long occurredAtMs)` 将 `<=0` 映射为 Rust `None`，
   `confirm_draft_on_at` 对 `Some(ms)` 只校验 `ms>0`，`None` 保留草稿原值或回退
   正数 `now_ms`，幂等不改时间，claim/`last_update_ms` 用 `now_ms`。JNI
   `nativeQuickConfirm(..., long occurredAtMs, String localDate)` 在 `occurredAtMs<=0`
   时返回 `PARAM`，Rust `quick_entry_on_at` 严格校验 `local_date` 为有效
   `YYYY-MM-DD`，明细 `time_ms=occurred_at_ms`、`last_update_ms=now_ms`，通过
   `insert_manual_on_at` 显式分离发生时间与审计时间；`local_date` 由 Android 用
   `PanelTime.localDate` 从同一 `occurredMs` 与保存时区快照生成。旧
   `confirm_draft_on`/`quick_entry_on`/`insert_manual_on` 保留为包装。
6. **文案与诊断**：`i18n.rs` 仅新增 `auto_panel_time`（时间/Time）与
   `auto_panel_time_unavailable`（时间选择器暂时不可用，请重试 / Time picker
   unavailable; try again）；`panel_json`/`quick_panel_json` 增 `labels.time`、
   `labels.autoPanelTimeUnavailable` 与顶层 `lang`。诊断记录硬件加速、phase、
   session、openSent/dartReady、insets、超时与清理原因，不含账单数据。
7. **应用内草稿编辑与 `auto_confirm_draft` FRB 契约（73C）**：
   `auto_confirm_draft` 公开签名新增 `occurred_at_ms: i64`（Dart
   `occurredAtMs`），位置在 `remark` 与 `now_ms` 之间。bridge 层在
   `occurred_at_ms > 0` 时调用 `confirm_draft_on_at(..., Some(ms), ...)`；
   `occurred_at_ms <= 0` 时传 `None`（保留草稿原 `time_ms > 0`，否则由 Rust
   回退正数 `now_ms`），不在 bridge 层产生 `Some(0)`/负数。`_AutoDraftEditSheet`
   增加时间行，用本地 `DateTimeWheelExitController(sessionId: 0)` 调用同一
   `showDateTimeWheelPicker`；仅滚轮确认返回的新值按
   `DateTime(y,m,d,h,min)` 归零到分钟并写回 `AutoDraftEditedValues.timeMs`；
   未打开/未修改/取消/遮罩/返回保留草稿原毫秒；普通草稿确认传原
   `draft.timeMs`，普通「存草稿」不写回新时间。
8. **排版留白**：共享滚轮的常规竖屏按 8/13/21dp 黄金分割阶梯（相邻比约 1.618）
   安排标题、日期组、时间组、预览与按钮之间的留白；矮屏/横屏保留紧凑间距，
   优先守住无预览、每轮 1 行与 90% 高度预算。

## 影响

- **已接受后果**：用户经滚轮确认新时间后（悬浮窗或应用内草稿编辑），
  `details.time_ms` 写到所选分钟的整点毫秒，历史账单原有的秒/毫秒清零，精度到
  分钟；未修改、取消、遮罩、系统返回或普通存草稿保留原毫秒。Rust/JNI 合同本身
  只要求 `ms>0`，不把 `%60000==0` 作为拒绝条件；`occurredAtMs<=0` 映射为
  `None`，不会把 0/负数写成发生时间。
- **公共边界**：73B 新增两个 JNI 参数与 Rust `_at` 内部入口；73C 新增公开 FRB
  `auto_confirm_draft` 的 `occurredAtMs` 参数并重新生成 Rust/Dart 绑定。不改
  `AndroidManifest.xml`、`res`、Gradle、依赖或权限。Rust 改动后必须重编双 ABI
  `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`。
- **测试**：`PanelTimeTest`/`DateTimeOverlayStateTest` 手动 `javac/java` 覆盖严格
  日期、语言归一、DST 固定时区已知 epoch、状态机与 `openSent` 限定 abort；
  `date_time_overlay_test.dart` 覆盖通道/generation/abort/旋转/pop 门；
  `auto.rs` 覆盖 `_at` 时间合同、FX local_date、旧包装与 JSON 增量；`api.rs`
  覆盖 `auto_confirm_draft` 的分钟值与未修改原毫秒透传；草稿编辑页测试覆盖同一
  滚轮、本地 controller、取消/遮罩/返回保留原值及确认新值归零到分钟。

## 备选与否决理由

- **透明 Activity / 原生兜底滚轮**：不采用；前者违背不新增 Activity 与既有悬浮窗
  形态，后者会维护两套日期时间 UI 且未获 73-6 批准。
- **Dart barrier 使用半透明遮罩或撤换原生 scrim**：不采用；会与原生 32% scrim
  叠加变暗或产生交接帧，改为唯一原生 scrim 全程保留、Dart barrier 透明拦截。
- **首次遮罩/BACK 直接 `Navigator.maybePop` 再事后补记**：不采用；会绕开 controller
  的 one-shot 门并在反向动画中误 pop 底层路由，改为 route 层 will-pop 门统一交由
  `DateTimeWheelExitController.requestExit`。
