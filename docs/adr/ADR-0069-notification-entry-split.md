# ADR-0069：通知栏记账入口拆分与常驻卡片状态

- 状态：已批准（2026-12-12 owner 明确「关总开关 = 卡片消失」、图标 28dp）
- 相关：ADR-0057（无障碍保活）、ADR-0059（通知监听兜底）、
  ADR-0065（JNI 结果码）、ADR-0066（常驻通知「+」）
- 实施：`AutoPrefs` / `AutoStateBridge`、`ServiceKeepAlive`、`QuickEntryReceiver`、
  `AutoEventPipeline`、`RstarNotificationListener`、`MainActivity.kt` 平台通道、
  自动记账设置页

## 背景

保活卡片（id=2，渠道 `auto_keepalive`）此前只表示「无障碍服务已被系统绑定」，
与 Rust 的 `configs.auto_bookkeeping` 无关；「+」快速记账同样不受自动记账开关
影响。用户无法在不关闭自动记账的情况下单独收起卡片，也无法临时暂停新识别；
Android 13+ 默认入口为开时又不会触发通知权限申请，容易出现「开关都开着却没有
卡片」的静默状态。

owner 2026-12-12 定下语义：通知栏入口与自动记账拆成两个开关；关入口时卡片真正
消失；不做「暂停 N 分钟」，暂停一直保持到手动恢复；图标 28dp。

## 决策

1. **两个开关**：设置页顶部为「通知栏总开关」（`auto_prefs.entry_enabled`，
   缺失按 **开**）与「自动记账」（Rust `configs.auto_bookkeeping`，原值不变）。
   老用户升级后两个事实各自保持原状，卡片与「+」不因迁移消失。
2. **关入口 = 卡片消失**：对服务调用
   `stopForeground(STOP_FOREGROUND_REMOVE)`，不再 `startForeground`，但**不**
   `stopSelf()`：无障碍仍需被系统绑定，自动记账（若开着）继续工作。重新打开时
   只对已连接的服务实例 `startForeground`；服务未连接只保存开关，等系统重绑。
3. **单一事实源**：自动记账是否生效只由 Rust `store_once` 的 `cfg.enabled`
   决定。`auto_prefs.auto_enabled` 是三态显示镜像（`-1` 未知 / `0` 关 / `1` 开），
   永不参与门控；App 启动、回前台、设置页加载/保存、备份恢复返回时从
   `autoSettings` 同步。镜像未知时卡片用中性标题，不谎称「运行中」。
4. **卡片五态**：`HIDDEN / SYNCING / AUTO_OFF / RUNNING / PAUSED`。自动关时清
   `paused` 且不提供暂停点击；自动关→开（含恢复后）统一清 `paused`。未知时
   中间标题不提供暂停。
5. **三个独立热区**：左侧图标（28dp）打开 App；中间标题暂停/恢复（仅
   `RUNNING`/`PAUSED` 有 PendingIntent）；右侧「+」仍开快速面板。去掉整卡
   `contentIntent`，空白与说明行不响应。`setContentTitle/Text` 与 RemoteViews
   同步，`contentDescription` 跟随当前动作；接收器在暂停/恢复后 Toast。
6. **暂停只挡新识别**：暂停偏好持久化（App/服务/手机重启后保持）。无障碍入口
   在 `AutoEventPipeline.dispatch` 用本地哨兵 `DISPATCH_PAUSED` 早退（**不**返回
   `NOT_RECOGNIZED`，避免支付宝缓冲重试），并清空在途 pending；通知监听入口同样
   早退。暂停不影响「+」手工记账、草稿确认、删除、账本切换与备份。设置页状态行
   常驻「已暂停 + 恢复」，卡片不可见时仍有恢复入口。
7. **快捷设置磁贴已取消（2026-12-12 owner 决定）**：初版曾加一个 `TileService`
   作为入口/开关。复查确认 `TileService` 只在通知栏下拉时被系统临时绑定，点一次
   即结束，**不能保活**；它实际只是「通知栏总开关」的重复入口，点亮磁贴等于把
   卡片开回来，与「关卡片省资源」的初衷自相矛盾。磁贴实现类、Manifest 声明、
   图标与文案全部删除。关闭总开关时改为提示用户把本应用加入系统的省电/后台
   白名单（设置 → 应用 → R星记账 → 省电策略/自启动），这是唯一的保活建议，
   也不承诺系统绝不回收。
8. **通知权限首次使用就申请**：入口默认开也申请；`auto_prefs.notif_asked` 只防
   重复弹。页面显示权限/渠道状态并可跳系统通知设置；被拒时明说「没有通知权限，
   卡片不会出现」，不静默。
9. **外观**：图标 28dp、`marginEnd` 22dp，加号视图与点击热区 32dp、底色 2dp
   inset 后可见块 28dp 与图标等宽；固定占位
   `2+28+22+8+32+22 = 114dp` 与改前相同，标题起点与「+」位置不动；320dp 屏
   展开态标题可用宽度按 174dp 判断，暂停态用「已暂停·点此恢复」。AOSP SystemUI
   会把自定义内容放进标准通知的内容列（左侧约 48dp），`setViewLayoutWidth`
   需相应减 48dp，否则右侧「+」被裁掉；MIUI/HyperOS 不保留该列，维持整卡宽度。
   **折叠态额外差异**：AOSP 把 `IMPORTANCE_MIN` 通知收进「静音」区，折叠行右侧
   叠的是系统展开箭头，会盖住第三列「+」；非 MIUI 改用独立的
   `notification_quick_collapsed_aosp.xml`（末端多 48dp 内边距）把加号左移，
   MIUI/HyperOS 仍用 `notification_quick_collapsed.xml`、加号贴右，两套折叠布局
   由 `ServiceKeepAlive.isMiui()` 选择。320dp 屏扣除 AOSP 内容列与末端让位后，
   折叠标题约 **78dp**（展开态约 126dp）：暂停文案降级为「已暂停」/「Paused」
   保证完整显示，运行态长标题在该极窄宽度下会用省略号；完整句子放在展开态说明
   行，`contentTitle` 仍用完整标题供 TalkBack 与 `dumpsys` 判定。
10. **系统备份排除 `auto_prefs`**：入口/暂停/镜像是设备本地通知状态，被自动
    备份带到新设备会出现「新设备默认暂停/入口关闭」；API 30 及以下用
    `fullBackupContent`，API 31+ 用 `data_extraction_rules`。账本库
    `files/ledger.db`（及 SQLite 伴生文件，含云盘 OAuth 凭据与私密明细）、
    `files/rstar-photos/`、`files/quarantine/` 同样不随系统云备份/换机迁移：
    manifest 设 `android:allowBackup="false"` 关掉自动备份，并在两套规则文件里
    显式排除作为兜底（隐藏回滚/救援文件名不固定，由关闭自动备份兜住）。
11. **单点写入**：平台通道、接收器都只调用 `AutoStateBridge`；写偏好后由它刷新
    id=2 卡片。`RstarAccessibilityService` 只把 `sInstance` 改为包内可见，行数仍为 209。

## 影响

- Manifest 新增备份规则（磁贴服务已取消，见改版记录）；不改包名、schema、
  bridge 签名、JNI 符号、Rust 代码或依赖。
- 关闭入口后服务降级为普通绑定服务，系统回收风险上升；这是 owner 选择的代价。
  页面在手动关闭时提示把本应用加入系统省电/后台白名单，但不承诺系统绝不回收。
- AOSP 折叠态的「+」位置与 MIUI 不同（左移 48dp 避让系统展开箭头）；MIUI/HyperOS
  路径不变（原折叠布局、加号贴右），两套外观都需按各自真机截图验收。
- 暂停语义是「一直暂停到手动恢复」；已有草稿确认仍按 AUTO 入库，设置页与 ADR
  明说，避免用户误解为全部停止。
- 自动态镜像仍可能短暂不同步（启动前/恢复中）；未知态只显示中性文案，不影响
  Rust 门控。

## 备选与否决理由

- 关入口保留卡片、只隐藏「+」：与 owner「关总开关 = 卡片消失」冲突，否决。
- 暂停 30 分钟后自动恢复：owner 明确选择手动恢复，否决。
- 整卡 `contentIntent` + 独立暂停按钮：需要额外控件或长按，挤占 36dp 卡片，
  且不符合 owner 划定的三热区，否决。
- 保留磁贴作为「打开 App」入口或改成开关：`TileService` 不能保活，保留只会让
  用户误以为有第二个保活手段；改开关又与总开关重复。整类删除，否决保留。
- 把入口/暂停写进 `.rstar` 备份：需要动 DTO/FRB/JNI，且设备本地状态跨设备无意义，
  一并排除系统自动备份即可，否决。

## 改版记录（owner 反馈）

1. **2026-12-12 取消快捷设置磁贴**：owner 追问后确认 `TileService` 不能保活——
   它只在通知栏下拉时被系统临时绑定，点击回调结束即释放；磁贴实际只是「通知栏
   总开关」的快捷方式，点亮它等于把卡片开回来，与「关卡片」自相矛盾。据此整类
   删除：`RstarQuickTileService`、Manifest 的 `BIND_QUICK_SETTINGS_TILE` 服务声明、
   磁贴图标 `ic_tile_rstar`、`tile_*` 文案、`requestAddTile` 平台通道与 Dart 侧
   入口一并移除；`auto_prefs` 没有磁贴专用键。关闭通知栏总开关改为弹窗提示把
   本应用加入系统省电/后台白名单（中英文 l10n），只在手动关闭时弹出，升级默认开
   与状态同步不弹。三热区、五态卡片、暂停语义与 Rust 门控真值不变。
