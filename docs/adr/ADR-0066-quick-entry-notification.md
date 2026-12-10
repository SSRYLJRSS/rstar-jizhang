# ADR-0066：通知常驻栏「+」快速记账（C 级）

- 状态：已批准（2026-12-10 owner 明确批准 C 级新增 JNI、无草稿快速面板、
  自定义 RemoteViews 布局）
- 相关：ADR-0020（自动记账悬浮窗）、ADR-0057（无障碍保活）、ADR-0065（JNI 结果码）
- 实施：`ServiceKeepAlive`（通知自定义布局）、`QuickEntry` / `QuickEntryReceiver`
  （新类）、`RstarAccessibilityService.showPanelForDraft(0)`、`AutoPanel`（quick 分支）、
  Rust `auto.rs::quick_entry_on` / `auto_jni.rs::nativeQuickConfirm`

## 背景

保活通知（`auto_keepalive`，`IMPORTANCE_MIN`，id=2）只做常驻，用户想手工记一笔仍需
打开应用。owner 要求在该通知右侧提供一个小加号，直接进入轻量记账面板。

已否决两种更省事的做法（owner 已确认）：

- `addAction` 文字按钮：在部分 ROM / 折叠态里被截断或折叠进菜单，不是「右侧小加号」，
  无法满足外观要求。
- 复用自动记账草稿：会产生草稿箱垃圾、需要草稿确认幂等键、失败时还要发「待确认」
  通知；快速记账是一次明确的手工写入，不应与自动识别共享草稿生命周期。

## 决策

1. **无草稿**：不创建、不进入草稿箱。JNI 只新增 1 个
   `QuickEntry.nativeQuickConfirm(dbPath, bookId, kind, cents, categoryId, accountId,
   targetAccountId, remark)`，与自动记账的 `nativeConfirmDraft` 完全分离。
2. **账本与来源**：写入**当前活动账本**（`current_book_id`，不是 `auto_config.book_id`），
   `from_src = MANUAL`。入库前重新核对面板回传的 `bookId` 仍是当前账本；不一致返回
   `BOOK` 错误码并提示重开。参照 `api.rs::insert_manual_on` 的公共手工入库路径
   （同一事务内重算余额），但**不复用** `confirm_draft_on`（AUTO 语义）。
3. **字段**：金额必填（>0）；支出/收入/转账；分类可选（常用 + 完整选择器）；账户可选，
   未选时用「记账默认项」账户，未配置则用账本首个账户；备注可选；时间 = 现在。
   不做照片/位置/标签/成员/报销/币种/退款/日期。非人民币账本沿用只读止血，拒绝写入。
4. **不做通知、不做幂等**：成功不弹「已记账」通知，不写 `auto_confirmed:*` /
   `auto_claim:*`。代价是重复点按会各记一笔——这是手工记账的既有语义，明示记录于此。
5. **锁屏不弹**：沿用 ADR-0020 D6。`QuickEntry.request` 先查 `KeyguardManager`；
   面板层 `AutoPanel.show` 与服务的 null 分支也各兜一次（锁屏竞态）。
6. **失败/降级路径**（任何一步都不写库）：
   - 服务未连接，或 `showPanelForDraft(0)` 返回 false：只记 `DiagLog`，**不**发
     「待确认」通知（quick 没有草稿可提醒）。
   - 面板数据为空 / 锁屏 / 悬浮窗添加失败：`AutoPanel.show` 返回 null，服务侧以
     `draftId == 0` 判断 quick，跳过 `notifyDraftPending`。
   - 保存失败：面板保留输入，按 Rust 结果码显示原因（`quick_err_*` 文案）。
   - 已有 quick 面板：再次点击直接 `dismissPanel()` 后重开，不叠加窗口。
7. **通知外观**：`NotificationCompat.Builder` + `DecoratedCustomViewStyle`，折叠/展开
   两套 RemoteViews（`res/layout/notification_quick_*.xml`）。文字色/背景用系统主题
   属性以适配深浅色，尺寸用 sp/dp 跟随字体缩放，`start/end` 与水平 `LinearLayout`
   自动处理 RTL；加号 `contentDescription` 写「快速记账」。保留 id=2、渠道
   `auto_keepalive`、`IMPORTANCE_MIN`、`setOngoing(true)`；小图标用品牌批次统一的
   `R.drawable.ic_stat_rstar`（与其余自动记账通知一致）。
8. **安全边界**：`QuickEntryReceiver` 在 manifest 中 `exported=false` 且无
   intent-filter，只接受应用自己 `PendingIntent.getBroadcast` 的显式广播；加号**不**
   `startActivity`，全部工作在广播的 `goAsync()` 后台线程/面板 io 线程完成。
   `rstar_storage::open` 统一设 `busy_timeout=5000`，广播主线程不碰 SQLite。
9. **自动记账路径不变**：`AutoPanel` 的 quick 分支只依据 `"quick": true` 生效，
   自动草稿的数据、保存（`nativeConfirmDraft`）、存草稿/取消语义一行不动。

## 影响

- 结果码是新的跨语言契约（`auto::quick_result` ↔ `QuickEntry`）：0 成功、1 金额、
  2 账本、3 引用归属、4 分类类型、5 转账、6 存储、7 参数。改值前先改本 ADR。
- `api.rs` 只把 `current_book_id` / `ensure_detail_refs_in_book` / `insert_manual_on`
  放宽为 `pub(crate)`，不改签名、不新增 Flutter 公开 API，无需 FRB codegen。
- 原生门禁：无障碍服务文件行数上限 209 不变（quick 逻辑放在新类，服务只多一个
  `draftId != 0` 条件，行数净零）。
- Rust 单测覆盖：MANUAL 来源、当前账本、跨账本引用拒绝、分类类型一致、转账两端、
  金额>0、无草稿/无幂等键；面板 JSON quick 分支不带草稿并且带当前账本 id。

## 备选与否决理由

- `addAction` 文字按钮：外观不满足 owner 要求（被折叠/截断），否决。
- 先建草稿再确认：与草稿箱、幂等键、待确认通知耦合，且用户没有「待确认」语义需求，
  否决。
- 加号直接 `startActivity` 打开 Flutter 记账页：需要应用冷启动并等待引擎首帧，
  快速记账失去意义；且通知点击默认就是打开应用，加号与主体点击重复，否决。
- 新增公开 Rust API 给 Flutter：本轮不需要 Dart 侧参与，公开面扩张会触发 FRB
  generated 门禁，否决。
