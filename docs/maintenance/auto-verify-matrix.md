# 自动记账真机验收矩阵

> 本文写「怎么验、怎么记证据」，不写测试结果。结果按用例逐条记录在 Orca item / PR 评论，
> 不落库、不进仓库。
>
> 发布门的判据仍以 [`release-checklist.md`](release-checklist.md) §4（自动记账与不重复）与
> §5（服务存活）为准；本矩阵只做逐应用、逐交互的归因与证据格式，不复制、不改变那两条。
> 口径冲突时以 `release-checklist.md` 为准。
>
> 前置：只使用合成/测试账本数据；不碰用户现用账本与真实账单。规则与链路依据见
> [`../research/app-autoparser.md`](../research/app-autoparser.md)、
> [`repair-plan-2026-11-30/03-auto-bookkeeping.md`](repair-plan-2026-11-30/03-auto-bookkeeping.md)。

## 0. 环境基线（先做）

环境不满足时，相关格子记「不可测」，**不记「失败」**。先填下表，再开始 §2 的识别矩阵。

| 项 | 取法 | 基线值 | 不满足时 |
|---|---|---|---|
| 机型 / 厂商 | `adb shell getprop ro.product.model`、`ro.product.manufacturer` | 记录 | — |
| ROM / 系统 | `adb shell getprop ro.build.version.release`、`ro.build.version.sdk`；MIUI 加 `ro.miui.ui.version.name` | 记录 | — |
| 安装来源 | `adb shell dumpsys package com.cxincx.rstar_flutter \| grep -E 'versionCode=\|versionName=\|installerPackageName='` | 记录 versionCode/Name；installer 为空即 sideload | — |
| 无障碍被系统识别 | `adb shell settings get secure enabled_accessibility_services` 含伪装类名 `com.google.android.accessibility.selecttospeak.SelectToSpeakService`；`adb shell dumpsys accessibility \| grep -i -A2 selecttospeak` 非 `disabled`/`crashed` | 已开启且运行中 | 记「不可测（无障碍未生效）」 |
| 通知使用权 | `adb shell settings get secure enabled_notification_listeners` 含 `com.cxincx.rstar_flutter/com.cxincx.rstar.RstarNotificationListener` | 已授权 | 通知通道相关格子记「不可测（未授权）」 |
| 通知监听已连接 | 自动记账页状态卡「通知监听」显示已连接；或 `adb shell dumpsys notification \| grep -i rstar` | 已连接 | 同上 |
| 通知权限（Android 13+） | 应用通知总开关开启；`adb shell appops get com.cxincx.rstar_flutter POST_NOTIFICATION` | 允许 | 「已记账/草稿提醒」通知相关格子记「不可测」 |
| MIUI 省电策略 | 系统设置手动确认（`adb shell dumpsys deviceidle whitelist \| grep rstar` 可辅助） | 无限制 | 服务存活相关格子记「不可测」 |
| MIUI 自启动 / 后台弹出界面 | 系统设置手动确认 | 允许 | 同上 |
| Android 13+ 受限设置 | 设置 → 应用 → 特殊权限 → 受限设置，允许本应用 | 允许 | 同上 |

> 无障碍组件登记在伪装类名下，不在应用包名下；只 grep 包名会误判（同 `release-checklist.md` §2）。
> 环境基线结论也按 §5 的证据格式记录（只记结果与键值，不贴真实截图）。

## 1. 支持能力表（按代码事实）

监听范围由 [`crates/rstar-bridge/src/auto.rs`](../../crates/rstar-bridge/src/auto.rs) 的 `AUTO_APPS` 决定，
当前只有支付宝、微信、京东、淘宝/天猫、美团五家。云闪付、数字人民币、网商银行是安全窗口，
`uiautomator dump` 返回 null root，无障碍读不到；抖音是自绘 SurfaceView（节点极少，重启后
可能停在启动页，`uiautomator` 同样 null root）；拼多多支付走微信/支付宝。这五家都不在
`AUTO_APPS`，不监听、不支持；引擎规则保留，重开只需把包名加回 `AUTO_APPS`。
页面族判定见 `crates/rstar-autoparse/src/{alipay,wechat,others}.rs` 的 `classify`。

| 应用 | 包名 / key | 页面族 | 无障碍通道 | 通知通道 | 依据 |
|---|---|---|---|---|---|
| 支付宝 | `com.eg.android.AlipayGphone` / `alipay` | 支付成功 | 支持（含 NFC 碰一碰） | 支持 | `alipay.rs::is_bill_page`（a3）、`is_nfc_page`；`lib.rs::parse_notification` |
| 支付宝 | 同上 | 账单详情 | 支持 | 不支持（通知通道只产支付/收款） | `alipay.rs::is_detail_page`（b2/b4） |
| 支付宝 | 同上 | 收款 | 支持 | 支持（收款到账 → `ReceiveSuccess`） | `is_detail_page`（收款详情+当前状态）；通知 `NOTIF_INCOME` |
| 支付宝 | 同上 | 转账（提现/信用卡还款页） | **不支持**：a4/a6 页刻意不入账；详情页内的转账语义随「账单详情」识别 | 不支持 | `alipay.rs:39-42` 注释 |
| 微信 | `com.tencent.mm` / `wechat` | 支付成功 | 支持 | 支持 | `wechat.rs::is_bill_page`（w5） |
| 微信 | 同上 | 账单详情 | 支持 | 不支持 | `wechat.rs::is_bill_detail`（w9–w13） |
| 微信 | 同上 | 收款 | 支持（收款详情；红包页见下行） | 支持 | `is_receive_page`、`activity_kind`（AA） |
| 微信 | 同上 | 红包 | 支持（收=领取后详情页；发=点开自己发出的红包详情页，不点不记） | 不支持（红包到账无支出词，被营销/来源闸门丢弃） | `wechat.rs::classify_red_packet`（任意 `luckymoney` activity 与通用收入互斥）；旧 w3 已移除 |
| 微信 | 同上 | 转账 | 支持 | 不支持 | `activity_kind`（`Remittance*` → `TransferSuccess`） |
| 京东 | `com.jingdong.app.mall`、`com.jd.waimai`、`com.jd.jrapp` / `jd` | 支付成功 | 支持（仅 mall/waimai） | 支持 | `others.rs::is_jd_pay`（f.F） |
| 京东 | 同上 | 账单详情 | 支持（含 `com.jd.jrapp`） | 不支持 | `others.rs::is_jd_detail`（f.y） |
| 美团 | `com.sankuai.*`、`com.dianping.v1` / `meituan` | 账单详情 | 支持 | 支持 | `classify` 只产 `PageKind::BillDetail`；`parse_meituan` 首段含支付成功文本分支，但不是独立 PaySuccess 页面族 |
| 淘宝 / 天猫 | `com.taobao.taobao`、`com.tmall.wireless` / `taobao` | 支付成功 | 支持（强终态，或确认页+弱终态） | 不支持（无官方标题样本） | `others.rs::is_taobao_pay`（f.J+f.K）；`notification_allowed` 默认 `false` |
| 淘宝 / 天猫 | 同上 | 账单详情 | **不支持**（无规则） | 不支持 | — |
| 抖音 | `com.ss.android.ugc.*` / `douyin`（已下线） | — | **不支持**：自绘 SurfaceView，节点极少，重启后可能停在启动页；`uiautomator` null root | 不支持 | 不在 `AUTO_APPS`；引擎 `is_douyin_pay` / `is_douyin_detail` 保留 |
| 云闪付 | `com.unionpay` / `unionpay`（已下线） | — | **不支持**：安全窗口，无障碍读不到，`uiautomator` null root | 不支持（无官方标题样本） | 不在 `AUTO_APPS`；引擎 `is_unionpay_pay` / `is_unionpay_detail` 保留 |
| 数字人民币 | `cn.gov.pbc.dcep` / `dcep`（已下线） | — | **不支持**：安全窗口，无障碍读不到，`uiautomator` null root | 不支持 | 不在 `AUTO_APPS`；引擎 `is_dcep_pay` / `is_dcep_detail` 保留 |
| 网商银行 | `com.mybank.android.phone` / `mybank`（已下线） | — | **不支持**：安全窗口，无障碍读不到，`uiautomator` null root | 不支持 | 不在 `AUTO_APPS`；引擎 `is_detail_page`（b1）与 `parse_alipay` 保留 |
| 拼多多 | `com.xunmeng.pinduoduo` / `pdd`（已下线） | — | **不支持**：支付走微信/支付宝 | 不支持（`notification_allowed` 显式 `false`） | 不在 `AUTO_APPS`；引擎 `is_pdd_page` 保留；旧 key 保存时静默丢弃 |

> 「通知通道」的覆盖只针对支付成功/收款到账这类高置信通知（`lib.rs::parse_notification`）。
> 账单详情不靠通知识别，因此详情行的通知列一律「不支持」。

## 2. 表 A：识别（应用 × 支持的页面族 × 通道）

每格只允许四值：**通过 / 失败 / 不支持（原因） / 不可测（环境）**。禁止写「基本可用」「大致正常」。
代码已判定不支持的格子直接写死，不再实测；可测格子标「待测」，验收时替换为四值之一。

| # | 应用 | 页面族 | 无障碍 | 通知 | 判定依据 / 备注 |
|---|---|---|---|---|---|
| A1 | 支付宝 | 支付成功 | 待测 | 待测 | `is_bill_page` a3；通知标题含「支付宝/支付成功/付款成功/交易提醒+的支出」 |
| A2 | 支付宝 | 账单详情 | 待测 | 不支持（通知不产详情） | `is_detail_page` b2/b4 |
| A3 | 支付宝 | 收款 | 待测 | 待测 | 收款详情+当前状态；通知「收款到账」 |
| A4 | 支付宝 | 转账（提现/还款页） | 不支持（a4/a6 刻意不入账；详情页内转账随 A2） | 不支持 | `alipay.rs:39-42` |
| A5 | 微信 | 支付成功 | 待测 | 待测 | `is_bill_page` w5；通知标题含「微信支付/微信收款助手/微信支付凭证」 |
| A6 | 微信 | 账单详情 | 待测 | 不支持 | `is_bill_detail` w9–w13 |
| A7 | 微信 | 收款 | 待测 | 待测 | `is_receive_page`；通知「收款到账」 |
| A8 | 微信 | 红包 | 待测 | 不支持（营销/来源闸门） | 收=领取后详情页（`已存入零钱(通)`+独立金额→收入、账户微信零钱(通)、分类红包）；发=点开自己发出的红包详情页（`N个红包共X元`→支出、分类礼金红包、账户回退默认），不点不记；退回/过期页不记也不冲正；任意 `luckymoney` activity（含活动缓存滞后的打开/领取页）与通用收入分支互斥；见 `wechat.rs::classify_red_packet` |
| A9 | 微信 | 转账 | 待测 | 不支持 | `activity_kind`（`Remittance*`） |
| A10 | 京东 | 支付成功 | 待测 | 待测 | `is_jd_pay`（仅 mall/waimai）；通知标题含「京东」 |
| A11 | 京东 | 账单详情 | 待测 | 不支持 | `is_jd_detail`（含 jrapp） |
| A12 | 美团 | 账单详情（含支付成功文本分支） | 待测 | 待测 | `classify` → `BillDetail`；通知标题含「美团/大众点评」 |
| A13 | 淘宝 / 天猫 | 支付成功 | 待测 | 不支持（无官方标题样本） | `is_taobao_pay`；`notification_allowed` 默认 `false` |
| A14 | 淘宝 / 天猫 | 账单详情 | 不支持（无规则） | 不支持 | — |
| A15 | 抖音 | — | 不支持（自绘 SurfaceView，无障碍与 uiautomator 都读不到；已下线） | 不支持 | 不在 `AUTO_APPS` |
| A16 | 云闪付 | — | 不支持（安全窗口，无障碍与 uiautomator 都读不到；已下线） | 不支持 | 不在 `AUTO_APPS` |
| A17 | 数字人民币 | — | 不支持（安全窗口，无障碍与 uiautomator 都读不到；已下线） | 不支持 | 不在 `AUTO_APPS` |
| A18 | 网商银行 | — | 不支持（安全窗口，无障碍与 uiautomator 都读不到；已下线） | 不支持 | 不在 `AUTO_APPS` |
| A19 | 拼多多 | — | 不支持（已取消；支付走微信/支付宝） | 不支持（显式 `false`） | 不在 `AUTO_APPS`；引擎 `is_pdd_page` |

**怎么判（识别）**：同一合成金额、同一页面族，分别在「关闭通知监听」与「关闭无障碍」两种隔离条件下各做一次，
确认命中通道正确；再看明细/草稿笔数与金额是否与合成值一致。诊断看
`v=1|pkg=…|act=…|n=…|root=…|retry=…|result=…|ms=…|kw=…`（`result`：0 未识别、1 入账、2 草稿、3 判重、4 禁用、5 转账跳过，见 ADR-0065）。

## 3. 表 B：悬浮窗交互

面板实现见 `app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/RecordPanelHost.kt`、
`app/android/app/src/main/java/com/cxincx/rstar/RecordPanelState.java` 与 Flutter
`app/lib/src/record/panel/**`（`recordPanelMain`）：`TYPE_ACCESSIBILITY_OVERLAY`，
scrim + 透明 FlutterView + 原生 loading/error 壳，底部锚定面板、独立操作栏
（自动=取消/存草稿/保存，快速=取消/保存），内容超出可用高度时滚动。每行给「期望」与
「怎么判」。

| # | 场景 | 期望 | 怎么判 |
|---|---|---|---|
| B1 | 弹出时机与层级 | 草稿保存后，在支付页之上以 `TYPE_ACCESSIBILITY_OVERLAY` 弹出；loading 壳立即可见，真实面板首帧 raster 完成后才 `interactive`；同一时刻只保留一个面板，新草稿替换旧面板且旧草稿不删 | 支付后先看到 loading 壳再看到面板；连续两笔只看到最新草稿面板，旧草稿仍在草稿箱；logcat 过滤 `RstarAutoDiag` 看会话阶段 |
| B2 | 布局与遮挡 | 面板底部锚定、顶部留安全间距，内容超出可用高度时滚动；金额/商户在面板内复现，关闭后可回支付页操作 | 打开后核对支付页与面板金额/商户（合成数据）一致；滚动到底可见操作栏；关闭后支付页可操作 |
| B3 | 金额默认值与编辑 | 金额默认=识别金额（分→元两位小数），可编辑，光标在末尾；自绘金额键盘不含保存/存草稿/取消键 | 对比面板金额与合成金额；编辑后保存，明细金额=编辑值 |
| B4 | 输入法遮挡 | 聚焦备注/分类名时键盘弹出，输入框与底部操作栏仍可达；复制/粘贴与中文组合可用；第一次 BACK 只收键盘 | 在 API≥30 与 API<30 设备/模拟器各验一次：键盘不盖保存按钮；Gboard 中文组合/粘贴成功；收键盘不关面板 |
| B5 | 非法金额 | 空/0/非数字 → 金额字段行内错误（错误 liveRegion，不弹原生 toast），不提交，面板保留输入 | 清空金额点保存，无新明细、草稿仍在、错误文案可读 |
| B6 | 支出 / 收入 / 转账切换 | 三档切换；切档后不属于新类型的分类选择被清空；转账显示转出/转入两列；缺一端时保存被拒并提示 | 逐档切换看分类/账户区显隐；转账缺一端保存无新明细并显示行内错误 |
| B7 | 分类常用与「全部」 | 当前大类快捷分类（数量由 `commonCategoryCount` 决定）按首页常用规则（组序 + `common_sort`/设置）排序；「全部」打开完整选择器（可搜索）；选择后回填；旧面板独立常用偏好不再使用并在服务连接时清理 | 选一个非快捷分类保存，明细分类正确；重开面板时快捷排序与首页常用设置一致（改首页 `common_sort`/常用数量后可复现） |
| B8 | 账户映射失败时选择 | 识别不到账户时账户 chip 不预选（不落账本第一个账户）；用户必须选；转账两端都选 | 用合成「未知账户」草稿，观察无默认选中；选账户后保存成功，明细账户=所选 |
| B9 | 备注 | 备注默认=识别摘要，可编辑；保存后明细备注=编辑值；存草稿且备注有改动时先确认，取消则保留面板输入 | 编辑备注保存，明细与草稿箱显示一致；改备注点存草稿弹确认，取消后不发送命令 |
| B10 | 保存后明细与余额一致 | 操作栏「保存」=单事务写明细+重算余额+删草稿；明细 +1，账户余额按方向变化；保存中按钮禁用且不能关/返回 | 保存前后记录账户余额与明细笔数（合成数据）；差值=合成金额；草稿箱 −1 |
| B11 | 取消后草稿消失且不入账 | 操作栏「取消」= 删除草稿并关闭；快速面板「取消」只关闭（无草稿）；明细与余额不变 | 点取消后草稿箱无该草稿，明细笔数不变；快速取消不产生草稿 |
| B12 | 头部 ✕ / 遮罩 / 返回只关窗保留草稿 | 自动面板头部 ✕、点遮罩或系统返回只关面板、不删草稿；返回键先收键盘，再关内部 sheet/弹层，根再关面板（**有意 UX 变化**：除操作栏「取消」外不再删草稿） | 点头部 ✕/遮罩/返回后草稿箱仍有该草稿；同页不立即重弹（事件键保留，见 `auto.rs::delete_draft` 注释） |
| B13 | 保存中重复点击与结果未知 | 保存中按钮禁用，每会话只允许一个在途保存；快速保存不自动重试；Rust 侧 `auto_confirmed` 幂等，重复确认只入一笔；结果未知只允许关闭并提示“可能已保存，请先查账，不要重试” | 快速双击保存，明细只 +1；错误壳结果未知态无重试按钮，仅关闭；不产生第二条明细 |
| B14 | 前后台切换 / 旋转 / 深色 | 旋转不重建 engine；配置变化更新外观或 insets；时间滚轮 route 在旋转时取消、面板会话与其他字段保留、时间保持旧值；深浅色/系统字号随系统（或用户设置）生效；切后台再回不丢输入 | 面板打开时旋转、切后台再回；金额/备注/选择保持；打开时间滚轮后旋转，route 关闭且时间未改；切换系统深色/字号后颜色与字号变化 |
| B15 | 服务被杀时通知兜底草稿可见 | 无障碍未运行、无窗口或启动失败/加载取消/错误壳关闭时，自动草稿仍落草稿箱并在关闭后补 `notifyDraftPending` 通知提醒（不含金额）；错误壳明示“草稿仍在草稿箱” | 关闭无障碍服务或 `force-stop` 后仅留通知权限，触发一笔合成通知；收到草稿提醒；打开 App 草稿箱可见 |
| B16 | 锁屏不弹但草稿可见（owner 口径） | 锁屏时不弹悬浮窗；草稿仍入草稿箱，解锁后可见 | 锁屏下触发（或用「预览悬浮窗」），确认无面板；解锁进草稿箱可见该草稿 |
| B17 | 分屏照常弹（owner 口径） | 分屏下支付照常弹面板并保存成功，布局不溢出 | 分屏支付一笔合成金额，面板出现且保存成功；logcat `root=ok` 或 `ok+root`；检查操作栏可达 |

> B16/B17 的「锁屏不弹、分屏照常弹」是 owner 已定口径；本表只验行为，不改实现。
> 新面板的 loading/错误壳、单事务保存、分类预解析竞态与结果未知语义按新流程复验；
> 测试只用合成账本与合成金额。

## 4. 表 C：关键风险场景

| # | 场景 | 期望 | 怎么判 / 已知限制 |
|---|---|---|---|
| C1 | 文本渐进加载 / 来回切换只产生一条草稿 | 同一支付页的多次 `content_changed` 只落一条草稿；来回切换不重复弹 | 观察草稿箱/明细笔数；依据：`event_key` 用 `dedup_identity`（含交易单号）作页面身份，同内容→同键 |
| C2 | 无障碍已记后通知延迟 30–60 秒 | 只保留一条 | 先看是否同订单号：通知 `find_strong_order_id` → `import_row_key`，同号靠唯一索引去重。跨通道抑制键现在是 `auto_xchan:{app}\|{kind}\|{amount}[\|{order_id}]`，TTL 仍 12 秒（`XCHAN_TTL_MS`，`auto.rs`）：单号不同即放行，单号相同或无单号才走窗口互斥。延迟 30–60 秒且无单号时仍可能多一条，如实记为已知限制 |
| C3 | 12 秒内同额、不同单号的两笔 | 两笔都保留 | 同通道：`event_key` 含单号/页面指纹；跨通道：键已并入单号（bd87b49/043f3a2 系列），单号不同即放行。回归测试 `two_same_amount_different_order_ids_across_channels_both_kept`；无单号的同额两笔仍按 12 秒窗口处理 |
| C4 | 分屏 / 横屏 | 面板照常弹、布局不溢出；无障碍多窗口下取活动应用窗口 | 分屏/横屏各支付一笔合成金额；`AccessibilityTree.resolve` 会退回 `getWindows()` 活动应用窗口；看 `root=` 与保存结果 |
| C5 | 窗口保护开启（取不到树） | 只走通知，不产生半截草稿 | 开启窗口保护/敏感页后支付；无障碍无草稿（`parse` 失败 `draft=None`，`DraftBill::validated` 过滤非法值），通知通道记一笔；不得出现缺金额/账户的半截草稿 |
| C6 | 免密小额，成功页停留 <1 秒 | 能记，或明确记为已知漏记 | 支付宝管线有 600ms 首延迟 + 最多 1800ms 重试，期间用缓冲文本兜底（`ALI_FIRST_DELAY_MS`/`ALI_MAX_WAIT_MS`）；页面 <1 秒消失时可能只在缓冲里。多次合成小额统计命中率，漏记如实标注「已知漏记」，不判失败。其它 App 即时 dispatch、300ms 节流（`THROTTLE_MS`） |
| C7 | 冷启动 / 进程重启后重复事件 | 不重复入账 | `event_key` 持久化在 `configs.auto_event:v2:*`，7 天 TTL，`claim_event` 靠唯一约束抢占；`force-stop` 后重放同页/同通知，明细笔数不变。若页面文本动态变化导致指纹漂移，可能重复，属已知限制 |

## 5. 证据格式（隐私红线）

只允许记录：

- 结果：通过 / 失败 / 不支持（原因） / 不可测（环境）；
- 诊断键值：`v=1|pkg=…|act=…|n=…|root=…|retry=…|result=…|ms=…|kw=…`（只取计数、枚举、命中项）；
- 合成金额（必须标注「合成」）；
- 明细 id、草稿 id。

禁止：

- 真实金额、商户名、备注、页面原文、通知原文、真实单号；
- 真机支付页截图；截图只能拍合成草稿或应用内「预览悬浮窗」。

记录模板：

| 用例 | 结果 | 通道 | 诊断键值 | 合成金额 | 明细/草稿 id | 备注（已知限制） |
|---|---|---|---|---|---|---|
| A1 | 待填 | 无障碍 | `v=1\|pkg=com.eg.android.AlipayGphone\|result=1\|root=ok` | 合成 0.01 元 | detail=… | — |

> `kw` 是规则关键词命中（如「支付成功」），不是用户文本；仍只贴命中项，不贴整段页面。
> 截图与日志贴 Orca item / PR 评论，不进仓库（同 `release-checklist.md` §8）。

## 6. 与 release-checklist 的关系

- [`release-checklist.md`](release-checklist.md) §4 是发布门：每笔支付后等超过 12 秒，明细总笔数只 +1、
  草稿箱为 0、应用自己发的「已记账」通知不再触发记录；§5 是服务存活三查。**本矩阵不复制这些判据**，
  只把同一能力拆到逐应用、逐交互、逐风险场景，用于定位「哪一格坏了」。
- 判据口径冲突时以 `release-checklist.md` 为准；本矩阵的「待测」不是发布结论，发布结论以
  `release-checklist.md` 全绿为准。
- 环境、构建、jniLibs、装机与故障排查见 [`pitfalls.md`](pitfalls.md)；悬浮窗与事件身份决策见
  [ADR-0020](../adr/ADR-0020-auto-overlay.md)、[ADR-0029](../adr/ADR-0029-auto-event-identity.md)；
  保活与通知兜底见 [ADR-0057](../adr/ADR-0057-accessibility-keepalive.md)、
  [ADR-0059](../adr/ADR-0059-notification-listener-fallback.md)、
  结果码见 [ADR-0065](../adr/ADR-0065-jni-auto-result-codes.md)。

## 7. 未覆盖项与原因

| 未覆盖 | 原因 |
|---|---|
| 拼多多支付 | 已取消支持，支付走微信/支付宝，由那两家记录 |
| 抖音 | 自绘 SurfaceView，节点极少；重启后可能停在启动页，`uiautomator` null root。按读不到处理，已下线 |
| 云闪付 / 数字人民币 / 网商银行 | 安全窗口，`uiautomator dump` 返回 null root，无障碍读不到；已从 `AUTO_APPS` 下线 |
| 淘宝/天猫账单详情、通知 | 无详情页规则；通知来源闸门不认淘宝/天猫官方标题 |
| 支付宝/微信账单详情走通知 | 通知通道只识别支付成功/收款到账，不解析详情页 |
| 银行 App、短信、OCR | 不在本期监听范围（短信/OCR 为后置项，见 ADR-0059） |
