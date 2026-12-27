# ADR-0066：通知常驻栏「+」快速记账（C 级）

- 状态：已批准（2026-12-10 owner 明确批准 C 级新增 JNI、无草稿快速面板、
  自定义 RemoteViews 布局）
- 状态注记（2026-12-22，ADR-0094）：保留 quick 通知/入口/无草稿 quick/结果码/JNI；`AutoPanel` quick 原生 UI 部分由 ADR-0094 取代。
- 相关：ADR-0020（自动记账悬浮窗）、ADR-0057（无障碍保活）、ADR-0065（JNI 结果码）、ADR-0078（面板备注/照片）、ADR-0079（P3 截图 OCR；例外修订 `nativeConfirmDraft` 返回类型）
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
   targetAccountId, remark, photosJson)`，与自动记账的 `nativeConfirmDraft` 完全分离；
   `photosJson` 为照片 staging 清单（ADR-0078，无照片传空串）。
2. **账本与来源**：写入**当前活动账本**（`current_book_id`，不是 `auto_config.book_id`），
   `from_src = MANUAL`。入库前重新核对面板回传的 `bookId` 仍是当前账本；不一致返回
   `BOOK` 错误码并提示重开。参照 `api.rs::insert_manual_on` 的公共手工入库路径
   （同一事务内重算余额），但**不复用** `confirm_draft_on`（AUTO 语义）。
3. **字段**：金额必填（>0）；支出/收入/转账；分类可选（常用 + 完整选择器）；账户可选，
   未选时用「记账默认项」账户，未配置则用账本首个账户；备注可选（内联 `EditText`，
   ADR-0078 恢复提供）；照片可选，最多 9 张，支持拍照 + 相册，与自动草稿面板共用
   同一套（ADR-0078）；时间 = 现在。
   仍不做位置/标签/成员/报销/币种/退款/日期。非人民币账本沿用只读止血，拒绝写入。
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
7. **通知外观**：`NotificationCompat.Builder` + 折叠/展开两套 RemoteViews
   （`res/layout/notification_quick_*.xml`）。不使用 `DecoratedCustomViewStyle`：
   MIUI 的装饰模板会在自定义内容外再叠一段图标行，卡片明显高于相邻系统通知；
   应用图标因此画在自定义布局里（同一 `mipmap/ic_launcher` 资源）。折叠态固定
   36dp 单行（上下 2dp 内边距，图标 **28dp**、`marginEnd` 22dp、加号视图与点击热区
   32dp，底色 2dp inset 后可见块 28dp 与图标等宽），标题单行 16sp；固定占位
   `2+28+22+8+32+22 = 114dp`，标题起点与「+」位置不变。
   API 31+ 用 `setViewLayoutWidth(..., TypedValue.COMPLEX_UNIT_DIP)` 把根布局
   撑到卡片宽度，避免 MIUI 以 AT_MOST 测量时内容居中、右侧留空。文字色/按钮
   底色用显式颜色资源适配深浅色（主题属性在 RemoteViews 里会解析成禁用灰），
   尺寸用 sp/dp 跟随字体缩放，`start/end` 与水平 `LinearLayout` 自动处理 RTL；
   加号 `contentDescription` 写「快速记账」。点击分区（左图标打开 App、中间标题
   暂停/恢复、右侧加号快速记账）由 ADR-0069 定义。保留 id=2、渠道
   `auto_keepalive`、`IMPORTANCE_MIN`、`setOngoing(true)`；小图标用品牌批次统一
   的 `R.drawable.ic_stat_rstar`（与其余自动记账通知一致）。
8. **安全边界**：`QuickEntryReceiver` 在 manifest 中 `exported=false` 且无
   intent-filter，只接受应用自己 `PendingIntent.getBroadcast` 的显式广播；加号**不**
   `startActivity`，全部工作在广播的 `goAsync()` 后台线程/面板 io 线程完成。
   `rstar_storage::open` 统一设 `busy_timeout=5000`，广播主线程不碰 SQLite。
9. **自动记账路径不变**：`AutoPanel` 的 quick 分支只依据 `"quick": true` 生效，
   自动草稿的数据、保存（`nativeConfirmDraft`）、存草稿/取消语义一行不动。
   （例外修订：ADR-0079 将 `nativeConfirmDraft` 的 JNI 返回类型由 `boolean` 改为
   `int`（描述符 `(...)Z → (...)I`，0 成功/1 通用失败/2 账本或币种不一致/3 草稿币种
   信息不可用），参数列表、面板 JSON、草稿与保存语义不变；本行「一行不动」按
   ADR-0079 例外理解，详情与回滚见 ADR-0079。）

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

## 改版记录（owner 反馈）

初版上线后 owner 反馈三处外观/交互偏差，按「更接近小星记账」的视觉调整：

1. **通知不再显示提示文案**：去掉「点 + 快速记一笔」（`quick_entry_hint` 一并删除，
   中英同步）。常驻通知只保留标题「自动记账运行中」与展开态的用途说明，正文不再
   重复教用户点哪里。
2. **加号靠最右**：折叠/展开两态都把加号放到行末、可见块距卡片右缘约 16dp、
   垂直居中，标题区占满剩余宽度。
3. **加号改为灰色小圆角按钮**：视图与点击热区 32×32dp、圆角 8dp，居中一个
   16dp 加号；浅色 `#E8EAED` 底 + `#5F6368` 图标，深色 `#3C4043` 底 + `#E8EAED`
   图标（`values-night/colors.xml`）。用 shape + vector 实现，不用文字或 emoji
   冒充。（2026-12-13 起底色外包 2dp inset，可见块 28dp，见第 6 条；视图与热区
   仍 32dp。）
4. **卡片高度/图标按小星记账参考图收窄**：参考图里小星常驻卡片 166px、同屏普通
   两行通知 204px（比例 0.814），图标约 67px（24dp），文字起点与系统通知对齐。
   据此折叠态根布局固定 36dp、上下各 2dp 内边距，卡片实测 153px vs 系统 188px
   （比例 0.814）；左侧 padding 2dp 把图标推到参考位置，图标与标题之间的
   marginEnd 相应加大，文字起点保持与系统通知一致（217 vs 214px）。
   后续 ADR-0069 按 owner 决定把图标放大到 28dp、`marginEnd` 收到 22dp，固定
   占位 114dp 不变。不再使用 `DecoratedCustomViewStyle`（原因见决策 7）。
5. **快速面板去掉备注**：只保留金额、支出/收入/转账、分类、账户这些高频字段；
   保存时 remark 固定传空串。自动记账面板的备注字段不受影响。（2026-12-15 已由
   ADR-0078 撤销：owner 要求快速面板恢复备注，并新增照片。）
6. **左右可见块等大（2026-12-13 owner 反馈）**：左侧自适应图标视图 28dp、可见
   内容约 28dp，而加号底色原为 32dp 可见块。加号视图与点击热区保持 32×32dp，
   `bg_notification_quick_add.xml` 的 shape 外包 2dp `<inset>`，可见块收为
   28×28dp，与左侧图标等宽；`marginStart` 8dp、`paddingEnd`（22 / 70）、固定占位
   114dp、标题起点与「+」布局位置均不变。`ServiceKeepAlive` 的宽度计算不涉及
   底色，无需改动。

行为契约不变：PendingIntent 显式广播、`QuickEntryReceiver`、`exported=false`、
通知 id/渠道/`ongoing`、MANUAL 入库与失败结果码均与初版一致。
