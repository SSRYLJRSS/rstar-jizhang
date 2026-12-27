# ADR-0020：自动记账确认悬浮窗走原生 View（TYPE_ACCESSIBILITY_OVERLAY）

- 状态：已采纳（WP-23a2）
- 状态注记（2026-12-22，ADR-0094）：保留窗口类型/锁屏/草稿与通知降级语义；原生 View 面板 UI 部分由 ADR-0094 取代。
- 背景：原版在识别到支付后，于支付页上弹出确认面板（用户提供真机截图，并选择「原生悬浮窗」）。
  Flutter 无法把自己的渲染树画到别的 App 上；且面板必须在无障碍服务进程内、无需
  `SYSTEM_ALERT_WINDOW` 权限即可覆盖其它 App。

## 决策

1. **面板由无障碍服务用 `WindowManager` + `TYPE_ACCESSIBILITY_OVERLAY` 绘制**，原生 View（Kotlin），
   不引入任何 Flutter 悬浮窗插件（AGENTS.md『架构边界』禁新增 pub 依赖）。
2. **数据与账务语义全部在 Rust**：面板只调用
   `nativePanelData`（JSON：账本/金额/分类/账户/文案）、`nativeConfirmDraft`（入库）、
   `nativeDiscardDraft`；Java/Kotlin 不查库、不拼分类/账户映射。
3. **落库策略**：默认 `auto_mode = draft`（先进草稿，确认后入账），设置页可切 `save`；
   草稿存 `configs` KV（`auto_draft:<id>`），不新增表（草稿量小）。
4. **入口**：识别到支付 → Rust 存草稿 → JNI 回调 `showPanel` → 主线程弹面板；
   应用侧「预览悬浮窗」经 MethodChannel → 服务静态方法（无需 JNI 类查找）。
5. **失败兜底**：数据为空/服务未连接/面板构建异常 → 不弹面板、不崩溃；草稿仍在草稿箱可手动确认。
6. **锁屏不弹、分屏照常**：弹出前读 `KeyguardManager.isKeyguardLocked()`（无需新权限）；
   锁屏时跳过面板，草稿照常入库并改发「待确认」通知（正文不含金额）。分屏/多窗口
   不做拦截，面板仍用 `TYPE_ACCESSIBILITY_OVERLAY`，加窗异常按第 5 条兜底。

## 影响

- ADR-0078 补记：面板两端（自动草稿与通知常驻栏「+」快速记账）共用备注与照片区
  （内联备注、拍照 + 相册、最多 9 张）；新增透明 `PanelPhotoActivity` 承接取图，
  确认 JNI `nativeConfirmDraft` / `nativeQuickConfirm` 末尾带 `photosJson` staging
  清单；照片暂存 `<filesDir>/panel-photo-stage/`，最终文件与 `details.img_json` 由
  Rust 在确认 JNI 同事务创建；不新增权限/R8/FRB 公开面。
- 新增 `AutoPanel.kt`（原生 UI）与 `XxjzAccessibilityService` 的 JNI 方法；
  `java/` 目录的 ≤200 行约束针对旧 egui 桩，Flutter 模块允许（本 ADR 记录例外）。
- 两套记账 UI（原生面板 / Flutter 记一笔）需同时维护；面板刻意只覆盖高频字段。
- 悬浮窗深色/浅色跟随系统；不改系统亮度、不改支付页。

## 备选

- **Flutter 应用内确认页 + 通知**：实现简单、零原生 UI，但用户明确选择「像原版那样盖在支付页上」。
  保留为「无障碍未开启/服务被杀」时的降级路径（草稿箱）。
- **Flutter 悬浮窗插件**（如 flutter_overlay_window）：违反禁新增 pub 依赖，且渲染隔离、体积大。否决。
