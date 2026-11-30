# WP-23a2 自动记账悬浮窗 + 草稿确认流（P0，用户拍板）

## 背景

用户提供原版真机截图：识别到支付后，原版在支付页上弹出一个**悬浮确认面板**（账本、支出/收入/转账/借贷、
金额、分类快捷格、付款账户、备注、属性 chips、取消/存入草稿/保存），并明确选择：
- 形态 = **原生悬浮窗盖在支付页上**；
- 落库 = **默认进草稿待确认**（可在设置里改回「识别即入库」）。

## 交付（本包）

### 1. 草稿存储（不建表，走 `configs` KV）

- key：`auto_draft:<id>`（id = 创建毫秒，冲突 +1），value = 10 段 `\u{1f}` 分隔：
  `id|kind|amount|time|created|pkg|accountName|targetName|categoryName|note`；
- 字段写入前净化控制符；`ConfigRepo::list_prefix("auto_draft:")` 遍历；
- 新增配置键 `auto_mode`：`"save"` = 识别即入库；空/其它 = 草稿待确认（默认）。

### 2. Rust（`xxjz-bridge`）

- `auto::AutoDraft` + `save_draft/list_drafts/get_draft/delete_draft`；
- `auto::store_once`：门控后若为草稿模式 → 存草稿并返回 `StoreResult::Drafted { draft_id }`；
- `auto::confirm_draft_on`：面板/草稿箱确认 → 分类按 id 或名称回查、账户按选择/草稿/默认兜底、
  转账校验同账户、入库 + 余额重算 + 删草稿 + 通知文案；
- `auto::panel_json`：悬浮窗数据（账本名、金额、四档分类、账户、文案），Java 只渲染；
- bridge：`auto_settings` 增 `draft_mode`、`set_auto_settings` 增 `draft_mode`，
  新增 `auto_drafts / auto_confirm_draft / auto_discard_draft / auto_preview_panel`。

### 3. 原生层

- `XxjzAccessibilityService`（Java）：新增 `showPanel(long)` / `showPanelForDraft(long)`（静态）/
  `dismissPanel()`、服务实例持有、`onServiceConnected/onDestroy`；JNI 新增
  `nativePanelData/nativeConfirmDraft/nativeDiscardDraft`；
- `AutoPanel.kt`（新增，约 380 行）：`TYPE_ACCESSIBILITY_OVERLAY` 全屏遮罩 + 底部面板；
  金额可编辑、三档页签（支出/收入/转账）、分类 12 格、账户 chips、转账目标、备注、
  取消/存入草稿/保存；深色模式跟随系统；保存失败 Toast；
- `MainActivity` 平台通道新增 `showPreviewPanel(draftId)`（验收/调试入口）。

### 4. Flutter

- 自动记账页：新增「先存草稿，确认后入账」开关、草稿箱卡片（保存/删除）、
  「预览悬浮窗」按钮（需无障碍已开启）。

## 已知限制（留档）

- 借贷档：悬浮窗只做支出/收入/转账三档（借贷方向依赖二级分类名，面板暂不暴露）；
- 属性 chips（标签/成员/商家/报销/退款）未进悬浮窗，确认后可在明细页继续编辑；
- 悬浮窗为原生 View，与 Flutter 记一笔页是两套 UI（有意：跨 App 无法渲染 Flutter）；
- 草稿存在 `configs` KV（量小）；若未来草稿量大再迁表（需 ADR）。

## 验收

1. Rust 单测：草稿编码往返、草稿模式不落库、确认后入库+余额、取消删除（全绿）。
2. Android 目标 `cargo ndk clippy -D warnings` 通过；`flutter analyze` 0。
3. 装机：设置页打开总开关与无障碍 → 「预览悬浮窗」→ 面板弹出（深/浅色）→ 改金额/分类/账户
   → 保存 → 明细页出现该笔、草稿箱清空；取消 → 草稿删除、明细无新增。
4. 真机真实支付（用户复测）：微信/支付宝各一笔 → 面板金额/分类/账户正确。
