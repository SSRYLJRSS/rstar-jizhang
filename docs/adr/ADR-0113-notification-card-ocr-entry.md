# ADR-0113：通知卡片截图识别入口与约 60 秒同 id 刷新

- 状态：已批准 / 生效（owner 已批准方案 A 与 `rstar-notification-ocr-demo-02.html`；
  2027-01-01 实施）
- 相关：ADR-0057（无障碍保活）、ADR-0066（常驻通知「+」）、ADR-0069（通知入口拆分与
  卡片状态）、ADR-0079（P3 截图 OCR 磁贴）
- 说明：0112 已由另一条线预留，本决策使用 0113。

## 背景

保活卡片来自无障碍服务前台服务（`ServiceKeepAlive`，通知 id 2，渠道
`auto_keepalive`，`IMPORTANCE_MIN`）。ADR-0069 定下的三热区是左图标打开 App、中间
标题暂停/恢复、右侧「+」快速记账，卡片折叠态固定 36dp。

截图 OCR 此前只有快捷设置磁贴入口（ADR-0079）。owner 要求把 OCR 放进常驻卡片，
直接复用磁贴的透明 `AutoOcrTriggerActivity` 与既有 `AutoOcr` 流程，并采用方案 A
（demo-02）：在「+」左边加独立灰色取景扫描线按钮、标题前显示状态圆点；不可用时只
置灰且点击无动作（不弹 Toast/提示）。同时希望前台服务存活期间约每 60 秒用同一
通知 id 重发一次卡片，尝试刷新系统通知时间戳/排序（Scene / flcash 一类做法）。

## 决策

### 1. 卡片视觉与布局

1. **独立 OCR 按钮**：位于「+」左侧，与「+」共享同一套灰色资源与几何：视图/点击热区
   32×32dp、底色外包 2dp inset 收成 28×28dp 可见块、圆角 8dp、居中 16dp 矢量图标。
   可用态继续用 `quick_add_bg` / `quick_add_plus`（浅 `#E8EAED`/`#5F6368`，深
   `#3C4043`/`#E8EAED`），不引入蓝色或其他彩色强调；不可用态用新增的
   `quick_add_bg_disabled` / `quick_add_plus_disabled` 并要求视图 alpha 0.45，形成
   明显弱于可用态与「+」的视觉层次。
2. **扫描线图标**：新增单色矢量 `res/drawable/ic_notification_ocr.xml`（16dp，
   viewport 24，取景四角 + 中间扫描线，圆头圆角），由 `ImageView` tint 着色，不使用
   emoji 或位图。
3. **状态圆点**：标题前新增 6dp 圆点（`quick_notify_dot`）+ 6dp 间距。运行中绿
   `quick_notify_dot_run`、暂停琥珀 `quick_notify_dot_paused`、自动关闭/同步中灰
   `quick_notify_dot_off`（深浅色分别取自 demo-02 真值，见 `values{,-night}/colors.xml`）。
   圆点只作装饰，不单独绑定点击（`contentDescription=@null`、
   `importantForAccessibility=no`）。
4. **三份布局同步**：
   - MIUI/HyperOS 折叠 `notification_quick_collapsed.xml`：根高仍 36dp；左图标
     28dp、`marginEnd` 22dp；按钮前 OCR 32dp（`marginStart` 6dp）、后「+」32dp
     （`marginStart` 4dp）；根 `paddingStart=2dp`、`paddingEnd=14dp`。
   - AOSP 折叠 `notification_quick_collapsed_aosp.xml`：在系统展开箭头占位下
     `paddingEnd=56dp`、图标 `marginEnd=14dp`，其余双按钮/状态点/尺寸同 MIUI 版，
     避免两按钮被箭头遮挡或从卡片右缘溢出。
   - 展开 `notification_quick_expanded.xml`：顶部 32dp 行同源加入状态点与双按钮，
     `paddingEnd=14dp`、底部 4dp；说明行 `paddingStart=50dp`（加根 2dp 后与标题
     起点 52dp 对齐）。
   卡片宽度仍由 `ServiceKeepAlive` 的 `setViewLayoutWidth`（API 31+、单位 dp）按
   MIUI 整卡宽度 / 非 MIUI 再扣 48dp 内容列计算。320dp 窄屏（`wm size 880x1906`
   @440dpi）实测：MIUI 折叠标题约 134dp，中文「自动记账运行中」完整；AOSP 折叠
   实机扣除 48dp 内容列后标题区约 54dp（与 demo-02「去左列 102dp」再减 48dp 的
   算术一致，demo-02 说明里的 64dp 与实测/算术相差 10dp），双按钮完整可见不裁剪；
   暂停态继续使用短文案「已暂停」/「Paused」（48dp 内完整显示），运行态长标题
   自然省略（英文实测只显示「Auto …」）。若要求 AOSP 320dp 运行态也完整可读，
   需放宽 `paddingEnd=56dp` 或按钮间距，超出 demo-02 定稿尺寸，本次未擅改。

### 2. 点击链路与可用性

1. **同磁贴链路**：可用时给 `quick_notify_ocr` 绑定
   `PendingIntent.getActivity(..., requestCode=6, FLAG_IMMUTABLE | FLAG_UPDATE_CURRENT)`，
   目标为 `AutoOcrTriggerActivity`，携带与磁贴相同的四个 flag：
   `NEW_TASK | NO_HISTORY | EXCLUDE_FROM_RECENTS | NO_ANIMATION`。不新增 OCR 事件
   或流程；透明页 `onCreate` 调 `AutoOcr.request` 后立即 `finish`，面板收起与前台
   确认仍由既有 `OcrShadeGate` / `AutoOcr` 完成。快捷设置磁贴
   `AutoOcrTileService` 保留不改行为。
2. **可用性判定**：`AutoOcr.unavailableReasonRes(svc) != 0` 即不可用（覆盖
   Android < 12、非 arm64、OCR 引擎不可用、无障碍服务未连接、`AutoPrefs.paused`
   暂停）。不可用时不调用 `setOnClickPendingIntent`（RemoteViews 无点击动作，
   点按无反应、不弹 Toast），同时设置禁用底色/图标色/alpha 与无障碍描述
   `ocr_tile_unavailable_cd`（原因复用磁贴状态文案）；可用时描述为
   `ocr_tile_label`（「截图识别」/「Screenshot OCR」）。
3. **刷新联动**：暂停/恢复、入口/镜像变化继续经 `AutoStateBridge.refreshCard` →
   `ServiceKeepAlive.refresh` 重新构建并 `startForeground` 同一 id；引擎首次初始化
   失败时 `AutoOcr.markEngineUnavailable` 置 `sEngineUnavailable` 并在主线程投递
   `AutoStateBridge.refreshCard`，使卡片即时切到置灰态；无障碍服务连接/销毁沿用
   `start`/`stop` 启停卡片。`NotificationCompat.Builder` 增加
   `setOnlyAlertOnce(true)`，内容变化或周期重发都不重复响铃/震动/heads-up，也不新增
   第二条通知。

### 3. 约 60 秒同 id 刷新

1. 仅在前台通知存活期间（`sForegroundStarted` 为真）由主线程 `Handler` 每
   `60_000ms` 触发一次 `refreshForeground`：重新按当前状态/可用性构建同一张通知，用
   `NotificationManager.notify(NOTIFY_ID=2, ...)` 原地重发；不新增通知、不改 id/渠道/
   常驻与 `setOnlyAlertOnce(true)`，不使用 `AlarmManager`、`WakeLock` 或新依赖，也
   不额外创建 HandlerThread。
2. 周期任务只在服务启动前台成功后调度，不因普通状态刷新重置计时；`stop()`（入口
   关闭与 `RstarAccessibilityService.onDestroy` 均调用）会先清 `sForegroundStarted`
   并 `removeCallbacks`，服务销毁后不残留 Handler 回调或 Service 引用。
3. **平台限制实测（api34 AOSP 模拟器，2027-01-01）**：在自建 AOSP api34 x86_64
   模拟器上安装 debug 包并启用无障碍与自动记账，前台服务存活期间对
   `dumpsys notification --noredact` 间隔约 1 分钟采样三次（间隔 65–66s）：
   - 同包仅一条 `id=2` 记录，`flags=0x6a` 不变，状态栏无额外图标；
     `dumpsys activity services` 中服务始终 `isForeground=true foregroundId=2
     types=40000000`，周期 `notify` 未打断前台状态。
   - `mRankingTimeMs`（与 `when` 同步）由 `1798800907195` → `1798800967214` →
     `1798801027226`，`mUpdateTimeMs` 由 `1798800907203` → `1798800967220` →
     `1798801027229`，说明同 id 重发确实刷新了排名/更新时间戳。
   - 但 `mCreationTimeMs=1798800787171`、`mGlobalSortKey=crtcl=0x0002:intrsv=1:
     grnk=0x0003:gsmry=1:nsk:rnk=0x0003` 与通知列表次序（4 条记录中保持末位）
     三次完全不变；渠道 `IMPORTANCE_MIN`、`setShowWhen(false)` 叠加
     `setOnlyAlertOnce(true)` 下未见 heads-up 或重复条目（实验机以 `-no-audio`
     启动，声音/震动未作听感验证，仅据通知 flags、渠道与 dumpsys 状态判断）。
   - **结论：AOSP 实测只刷新时间戳、无排序变化；MIUI/HyperOS 的排序行为需 owner
     真机另验，本决策不宣称「已上移」**。代码保留约 60s 同 id 刷新作为平台无关的
     状态同步与保活动作，不承诺跨 ROM 上移效果。

## 影响

- 只改 Android Java（`ServiceKeepAlive`、`AutoOcr`、`AutoOcrTileService`/
  `AutoOcrTriggerActivity` 注释、`RstarAccessibilityService.onDestroy` 改调
  `ServiceKeepAlive.stop` 取消周期任务）与 `res/layout-*`、`res/drawable/*`、
  `values{,-en}/strings.xml`、`values{,-night}/colors.xml`、相关文档；不改 Rust、
  bridge 签名/DTO/FRB/JNI 符号、schema、Flutter 或依赖。
- `RstarAccessibilityService.java` 行数减少（仍在 209 行上限内）。
- 三份布局的固定占位（MIUI 折叠 152dp、AOSP 折叠 186dp）与旧版不同；AOSP 折叠态
  320dp 标题更窄，暂停短文案保留，完整标题在展开态可见。MIUI/HyperOS 外观与排序
  效果需真机截图与 logcat 复核。
- 通知 `contentTitle`/`contentText` 仍由 `setContentTitle`/`setContentText` 从同一
  状态文案同步，OCR 按钮 `contentDescription` 随可用性更新。

## 备选与否决理由

- 照搬磁贴使用蓝色强调：owner 明确要求与「+」统一灰色系，否决。
- OCR 不可用时点击后弹 Toast 说明原因：owner 已定只置灰、点击无反应，否决。
- 用 `addAction` 或新增通知展开控件：会被 ROM 折叠/截断且破坏 36dp 卡片与三热区
  边界，否决。
- 用 `AlarmManager`/`WorkManager` 定时重发：超出前台服务存活边界、引入新依赖并
  可能后台唤醒，否决。
