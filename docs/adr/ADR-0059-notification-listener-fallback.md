# ADR-0059：通知监听兜底（C4）

- 状态：已实施（2026-12-07 用户确认 C1–C4；2026-12-09 加固：白名单先行、正文合并、稳定身份、
  有界重绑；2026-12-10 云闪付/数字人民币/网商银行/抖音因真机读不到下线、拼多多取消支持）
- 相关：`rstar-autoparse`、`rstar-bridge`、`AndroidManifest.xml`
- 实施：`RstarNotificationListener`、`parse_notification`、JNI
  `nativeOnNotification`

## 背景

无障碍读不到时（微信混淆、支付宝敏感视图/窗口保护、服务被杀），支付成功通知
仍是最稳的信号：不依赖屏幕节点，微信/支付宝都会发“支付成功/收款到账”通知。
现有代码完全没有利用。

## 决策

1. 新增 `RstarNotificationListener extends NotificationListenerService`，声明
   `BIND_NOTIFICATION_LISTENER_SERVICE`；用户在系统“通知使用权限”里授权。
2. 只处理白名单包（与 `AUTO_APPS` 同源）；只读通知标题与正文
   （`EXTRA_TITLE` + `EXTRA_TEXT`/`EXTRA_BIG_TEXT`/`EXTRA_SUB_TEXT`/`EXTRA_TEXT_LINES`
   合并、按行去重），不读 `RemoteViews`/图片；聊天类通知由来源闸门丢弃。
3. Rust 新增 `parse_notification(package, texts, now_ms)`：
   - 方向：`收款/到账/入账` → Income；`支付成功/付款成功/支出/消费/扣款` → Expense；
     退款/待支付/失败/营销/聊天一律忽略（2026-12-09 产品决定）。
   - 金额：复用 `find_amount` 的货币/小数分层；裸整数必须有“金额/元”标签；
   - 商户：`商户/收款方/付款给/对方` 后的短文本；否则用通知标题；
   - 分类：走 `mapping::category_for`；`DraftBill::validated()` 过滤非法值。
4. JNI `nativeOnNotification(pkg, key, title, body, nowMs, hour)`：与 `nativeOnEvent`
   共用 `store_draft`/`event_key`；通知身份用 `StatusBarNotification.getKey()` +
   金额，key 为空时才退回「标题 + 金额」（正文会随更新变化，不能进身份）。
   同一条通知更新正文不会改变身份；正文在 Rust 侧按行拆成独立文本段，避免整段
   拼接让金额/账户识别失效。`nowMs` 是通知的 postTime，只作为交易发生时间；
   入库/跨通道窗口用处理时刻，否则重放旧通知会把任意间隔算成 12 秒内。
5. 默认开启，但**不申请短信权限**；通知权限被用户关闭时静默跳过，不反复弹窗。
6. 隐私：不落盘原文，不写日志原文；只记录“识别/未识别”和金额是否命中。
7. 连接时重放当前 active 通知，避免授权/重连前已经挂出的支付通知被漏掉：
   绝对陈年上限 10 分钟；连接重放再收紧到 2 分钟——支付通知很快被清掉，放太宽会在
   无障碍已经记账、监听刚重连时把同一笔再记一次。重放与实时回调共用同一身份，
   不重复入账。
8. 断线做有界退避重绑（最多 3 次），失败后交给系统，避免 bind→disconnect 循环。
9. 草稿模式下的通知草稿：无障碍未运行或悬浮窗创建失败时，改用系统通知提醒
   （不显示金额），不让草稿静默不可见。

## 影响

- 当前监听名单：支付宝、微信、京东、美团、淘宝/天猫；通知来源闸门只认
  支付宝/微信/京东/美团的官方标题，淘宝/天猫仅靠无障碍页面。抖音（自绘 SurfaceView）、
  云闪付/数字人民币/网商银行（安全窗口，无障碍与 `uiautomator` 都读不到）、
  拼多多（支付走微信/支付宝）已从监听名单下线（引擎规则仍保留，重开只需加回
  `AUTO_APPS`）。
- 通知文案因版本/渠道而异，规则需要 fixture；识别失败只跳过，不产生错误草稿。
- 用户必须在系统设置授权；SOP 增加一步 `cmd notification allow_listener` 或手动授权。

## 备选与否决理由

- 短信解析：需要 `RECEIVE_SMS`，政策敏感；作为 C5 后置。
- OCR：需要截图 + ML Kit 新依赖，重且慢；作为 C6 后置。
- 只靠无障碍：已被证明在部分页面不可用；否决。
