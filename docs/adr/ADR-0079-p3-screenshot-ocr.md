# ADR-0079：P3 截图 OCR（自动记账无障碍截屏识别）

- 状态：已批准（2026-12-16 owner 明确批准按方案 v6 实施，含放开币种主币限制、不接
  Shizuku、接受 `paddleocr4android`/模型封装库许可风险并在本 ADR 与 `NOTICE` 如实
  标注；Phase 1 先落盘本 ADR 与 Rust 核心，Android Java/Gradle/UI 由 Phase 2 接线）
- 状态注记（2026-12-22，ADR-0094）：保留 OCR/结果码逻辑；`AutoPanel` 确认失败 toast/`ocr_confirm_*` 旧 UI 部分由 ADR-0094 取代（文案迁 Dart `l10n.dart`）。
- 状态注记（2027-01-01，[ADR-0113](ADR-0113-notification-card-ocr-entry.md)）：OCR 触发入口不再只有快捷设置磁贴；常驻通知卡片新增「截图识别」按钮，与磁贴共用透明 `AutoOcrTriggerActivity` 和同一 `AutoOcr` 流程。磁贴保留不改，下文「唯一入口」仅指 ADR-0079 时点，现行入口关系见 ADR-0113。
- 相关：ADR-0056（无障碍服务伪装）、ADR-0058（自动记账 INI 规则覆盖层）、
  ADR-0065（JNI 自动记账结果码）、ADR-0066（快速记账/JNI 契约，本 ADR 例外修订
  `nativeConfirmDraft` 返回类型）、ADR-0077（多币种账本与旧非 RMB 审计门）、
  ADR-0078（面板备注与照片）
- 依据：`plan-p3-ocr` v6、U5 上游许可与来源核查报告（2026-12-16）、
  历史自动记账调研资料与 bench 实测（内部调研文档已清理）

## 背景

现有自动记账只有无障碍节点事件与通知监听两条通道，支付/账单详情页需要节点可读。
P3 增加第三条通道：用户通过快捷设置磁贴触发无障碍服务截屏，交给本地 OCR 引擎识别，
再由 Rust 纯函数规则解析为草稿/明细。约束：

- 不引入网络、不上传截图/账单文本；截图只在内存中处理，不落盘（无调试样张开关）。
- 不接 Shizuku、不申请无线调试/ADB；唯一入口是用户手动添加的快捷设置磁贴。
- 复用现有草稿/明细/去重/跨通道/C6 多币种写入门与身份快照；不改数据库 schema、
  FRB/DTO、`AutoDraft` 编码、panel JSON、CSV、备份格式或包名。
- 规则继续零新依赖：P3 用与 v1 JSON 同形的 Rust 常量规则表，P1 再外部化。

## 决策

### 1. 引擎、依赖与模型资产

1. OCR 引擎采用 `com.github.equationl.paddleocr4android:ncnnandroidppocr:v1.3.0`
   （JitPack，精确版本；引入新 AAR 与 JitPack 仓库，`allprojects.repositories` 用
   content filter 把 group 限定为 `com.github.equationl.paddleocr4android`）。
   模型采用 PP-OCRv5 mobile ncnn 四文件，放在 Android `assets/` 根目录，供
   `initModelFromAssert(assets, ModelType.Mobile, ImageSize.Size720, Device.CPU)` 读取。
   AAR 传输依赖为 kotlin-stdlib-jdk8 1.7.10、androidx.core:core-ktx 1.10.1、
   kotlinx-coroutines-core 1.7.1（Apache-2.0）；AAR `proguard.txt` 为空。
2. **ABI 方案 A（仅 arm64）**：release 构建在 `packaging.jniLibs.excludes` 排除
   `lib/x86_64/libppocrv5ncnn.so`，只保留 arm64 的 `libppocrv5ncnn.so`（12,567,960 B
   stored）与四模型资产（压缩约 8.38 MB）。bench 同配置实测 APK 增量约 **+20.9 MiB**、
   Native Heap 约 **+109 MiB**（R星自身 release 增量在 Phase 2 实测）。若 owner 后续
   需要模拟器验证 OCR，另评估 debug-only x86_64 保留或方案 B（双 ABI 约 +38–40 MiB）。
3. **校验和（2026-12-16 U5 本地 `sha256sum`，固定写入本 ADR 与 `NOTICE`）**：
   - AAR `ncnnandroidppocr-v1.3.0.aar`：
     `53086a6f47fc9ac920477a6e14d7e1f4c47989cccf671b2922795cf66f74e3f4`
   - POM `ncnnandroidppocr-v1.3.0.pom`：
     `e05f00438cdae2e00790bb208b45813403427810e4a9b92103d91fd1e9b1b506`
   - `PP_OCRv5_mobile_det.ncnn.bin`：
     `857a96bc963725105b78a178dfcc3c0c3db1a7b9eef32244367b2cb105ccf60b`
   - `PP_OCRv5_mobile_det.ncnn.param`：
     `8871b9fc9fb75b9915f2eeeaca20817438b29e64a5b9b8ae70ff5d952bb7c16f`
   - `PP_OCRv5_mobile_rec.ncnn.bin`：
     `49d9907a55ba20fa6637f9f788f66ab00793bc8ce57a733a09dbe86b9a2e3db0`
   - `PP_OCRv5_mobile_rec.ncnn.param`：
     `6a8b74a9506edd3fcc04e83dadc1d193a982a7c564e45dc7951ae2f03f7042b9`
4. **许可/来源与残余风险（U5 已核，owner 知情并接受；不宣称已获再分发许可）**：
   - 底层上游许可可再分发：ncnn 20260113-android-vulkan 为 BSD-3-Clause
     （Tencent）、PaddleOCR/PP-OCRv5 为 Apache-2.0（PaddlePaddle Authors，
     HuggingFace 模型卡标 apache-2.0）、opencv-mobile 2.4.13.7 为 BSD-3-Clause、
     Kotlin/AndroidX/Coroutines 依赖为 Apache-2.0。
   - **上游未声明许可证**：`equationl/paddleocr4android` 与模型转换来源仓
     `equationl/ncnn-android-ppocrv5` 均无 LICENSE/NOTICE（GitHub API `license: null`），
     AAR/POM 内也无 LICENSE/NOTICE。该封装代码/二进制与模型转换副本的法律授权
     状态不明，Apache/BSD 只覆盖其依赖的底层组件，不自动覆盖封装层；`NOTICE`
     如实写「上游未声明许可」，不编造许可证。
   - **模型同一性未完全证实**：四模型取自既有本地副本（AutoAccounting/ocr-bench
     副本哈希一致并与资料库已知值一致），det/rec bin 大小与上游转换仓一致，但 param
     字节数与上游当前 master 不同，bin 上游哈希因传输超时未核；来源推断为 PaddleOCR
     官方 Apache-2.0 模型的 ncnn 转换，逐字节同一性保留为未核项。
   - 参考仓 AutoAccounting 为 GPL-3.0：本项目**只取其模型数据文件**，不复制其
     Kotlin/Java 源码、构建脚本或配置，避免 GPL copyleft 混入。
   - JitPack 可达性：本地 Gradle 缓存已有该坐标产物（AAR/POM/module 哈希见上），
     离线/CI 构建使用缓存；CI 当前不构建 Android，门禁不依赖拉取 JitPack。
   - 模型二进制约 10.6 MB 进仓库资产由 owner 在批准本 ADR 时知情。
   - PP-OCRv5 mobile rec 支持简体中文、繁体中文、拼音、英文、日文为上游模型卡口径，
     **未真机验证**；不据此宣称支持英文账单已验收。

### 2. 触发、截屏能力与最低版本

1. **最低 Android 12 / API 31+**：收起通知栏使用
   `GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE`（API 31+）；API 30 及以下磁贴置
   `STATE_UNAVAILABLE` 并提示不支持，不做 MediaProjection；`minSdk=24` 不变。
2. 唯一入口为 `AutoOcrTileService`（快捷设置磁贴 `TileService`）；不新增 App 内
   按钮/悬浮球/外部 intent，**不接 Shizuku**（无 Shizuku SDK/权限/无线调试/ADB）。
   点击磁贴不再直接调用 `AutoOcr.request`，而是 `startActivityAndCollapse`
   （API 34+ 用 `PendingIntent` 重载，API<34 用旧 `Intent` 重载）拉起 `exported=false`
   的透明无界面 `AutoOcrTriggerActivity`（`Theme.Translucent.NoTitleBar`、
   `noHistory`/`excludeFromRecents`/无动画，不改权限/包名/MainActivity）；
   Activity.onCreate 触发 `AutoOcr.request(applicationContext)` 后立即 finish，
   `AutoOcr` 在 fresh OCR 任务开头等待 350ms 让系统把窗口状态/焦点还给底层应用，
   再进入前台确认；等待期间仍持有单飞 `ACTIVE_SEQ/BUSY`，看门狗仍在发起截屏后才计时，
   该稳定期不改变失败/超时释放路径。API<31 仍由 `AutoOcr.request` 前置门控提示。
3. **能力扩张**：`res/xml/auto_service_config.xml` 增加
   `android:canTakeScreenshot="true"`，并订阅 `typeWindowsChanged`（与既有
   `typeWindowContentChanged`/`typeWindowStateChanged` 一起）用于多源前台确认的
   应用窗口状态证据。这是对 ADR-0056 伪装无障碍服务的能力扩张，用户需知情：系统
   无障碍页可能展示截屏能力；覆盖安装/重开无障碍后授权可能需重新启用（见
   `docs/maintenance/pitfalls.md` 装机说明）。缺少截屏属性会导致 `takeScreenshot`
   以 `ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS` 失败。
4. 截屏前门控：服务已连接/未暂停/未锁屏/单飞忙碌与限频/自动收起快捷设置面板并确认
   前台白名单包（`com.tencent.mm`、`com.eg.android.AlipayGphone`）；无法确认不盲截。
   磁贴入口本身在快捷设置/控制中心内，点击时面板必然展开：`AutoOcr` 通过纯逻辑
   `OcrShadeGate` 按单调时间在主线程多次请求
   `GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE`，等待至多 3s；状态机只发出收起请求，
   绝不发送系统返回动作，避免把已收起的前台支付/账单页面误退；检测到非白名单应用窗口
   立即返回不支持。前台确认由纯逻辑
   `OcrForegroundResolver` 按多源优先级判定：活动 `TYPE_APPLICATION` 窗口根包名 →
   无活动 `TYPE_SYSTEM` 浮层并等待收起稳定后的 `getRootInActiveWindow()` 包名 →
   受支持应用 `TYPE_WINDOW_STATE_CHANGED`/`TYPE_WINDOWS_CHANGED` 事件包名或服务连接
   bootstrap（长期可信 10 分钟，不再 30s 无条件过期；同页停留超过 30s 仍可重复点击）。
   仅白名单包可信；系统装饰（包名大小写不敏感包含 `systemui` 或
   `inputmethod`，覆盖 AOSP 与各 OEM SystemUI/输入法）及自身（服务包名/透明触发页）
   事件/根不更新也不清除可信应用证据，透明触发页结束返回底层应用时的
   `WINDOW_STATE_CHANGED` 会被记录；其它普通应用的 `TYPE_WINDOW_STATE_CHANGED`
   使旧证据失效；服务重连**不清** `recentTrustedPkg/recentTrustedAtMs/source`，只重置
   last*/bootstrap 诊断字段并继续尝试 bootstrap，保留的 TTL 仍按原时间戳计算（不刷新）；
   锁屏或活动 `TYPE_SYSTEM` 浮层阻塞时返回 pending，过期或取不到包名仍报
   `ForegroundUnknown`，绝不抓错应用或猜包名盲截。服务连接时用当时可用的窗口/活动根
   做白名单 bootstrap（受同一长期可信时长/失效规则约束；取不到时 `boot_pkg=none`，
   不凭空信任）。弱信号要求面板收起过渡完成，且每次确认前复核 keyguard（resolver 亦带
   keyguard fail-closed 门）；确认成功记录
   `ocr stage=foreground reason=Ok` 与来源。窗口扫描结束统一 recycle
   `AccessibilityWindowInfo`/根节点；`ocr_foreground_unknown` 文案不再要求用户手动
   收起通知栏。截屏只用内存软件位图，HardwareBuffer 在 finally 关闭、Bitmap 用完
   recycle；不缓存、不落盘。

### 3. JNI 契约与结果码

1. **新 JNI 符号** `Java_com_cxincx_rstar_AutoOcr_nativeOnOcr`（static native，Rust
   第一参 `JClass`，`svc: JObject` 为服务实例）。Java 参数为并行数组：
   `(RstarAccessibilityService svc, String pkg, String versionName, long nowMs, int hour,
   String[] texts, int[] left, int[] top, int[] right, int[] bottom,
   int[] confPermille, int imageWidth, int imageHeight)`；置信度千分位整数 0–1000，
   避免 Rust 浮点。JString 为 null 按空串、`hour` clamp 0–23、数组 null/越界/异常
   安全返回内部错误码，不 panic。
2. **专用 `OcrResultCode`（0–10）**。旧 `AutoResult` 0–5 保持原值不动，
   `nativeOnOcr` 不从 `finish_store` 返回的旧 `AutoResult` 取码，独立显式映射：

   | 值 | 名称 | Rust 来源 |
   |---|---|---|
   | 0 | `OCR_NOT_RECOGNIZED` | `OcrParseError::{UnsupportedPackage, NoRule, VersionMismatch, ListPage, MultipleAmounts, FailedPage, NoAmount, NoTime}`，及防御性 `StoreResult::SkippedTransfer` |
   | 1 | `OCR_DRAFTED` | `StoreResult::Drafted`（草稿模式或低置信度强制草稿） |
   | 2 | `OCR_STORED` | `StoreResult::Stored` |
   | 3 | `OCR_DUPLICATE` | `StoreResult::{Duplicate, CrossChannelDuplicate}` |
   | 4 | `OCR_DISABLED` | `StoreResult::Disabled`（总开关/应用禁用/C6 旧非 RMB 待审计门） |
   | 5 | `OCR_CURRENCY_AMBIGUOUS` | `OcrParseError::CurrencyAmbiguous` |
   | 6 | `OCR_DIRECTION_AMBIGUOUS` | `OcrParseError::DirectionAmbiguous` |
   | 7 | `OCR_NO_TEXT` | `OcrParseError::NoText`（空数组只由 Rust 判定，Java 不本地短路） |
   | 8 | `OCR_STORAGE_ERROR` | `OcrStoreError::Storage` 或 JNI IO/DB/filesDir 失败 |
   | 9 | `OCR_INTERNAL_ERROR` | 内部/JNI 参数异常兜底 |
   | 10 | `OCR_CURRENCY_MISMATCH` | `OcrStoreError::CurrencyMismatch` |

   优先级固定为「解析终态失败码 → 存储错误（币种/IO）→ `StoreResult` 映射码」。
   `OcrStoreError::{CurrencyMismatch→10, Storage→8}`；`StoreResult` 六个变体逐一显式
   映射（`Stored→2`、`Drafted→1`、`Duplicate|CrossChannelDuplicate→3`、`Disabled→4`、
   `SkippedTransfer→0`）。`OcrParseNotes` 的 `version_unknown`/`low_confidence` 是非
   终态诊断，只进诊断/强制草稿，不参与终态码；`OcrDiag` 不提供码映射、Display/Debug
   只输出枚举名。Java 常量类名 `OcrResultCode`（避开 AAR bean `OcrResult` 同名）。
3. **`nativeConfirmDraft` 返回类型变更（既有 JNI 公共契约例外修订）**：
   `RstarAccessibilityService.nativeConfirmDraft(...)` 的 Java 返回类型由
   `boolean` 改为 `int`，JNI 符号名不变但描述符 `(...)Z → (...)I`。Rust 返回
   `ConfirmDraftCode`：0 成功 / 1 通用失败 / 2 账本或币种不一致
   （`BookCurrencyMismatch`）/ 3 草稿币种信息不可用（`CurrencyUnavailable`）。
   旧 `service_db_path`/`files_dir`/恢复门等事务前早返回从旧 `return 0` 全部改为返回
   非 0（1）；成功返回 0。`ConfirmError<ConfirmDraftError>` 穷尽映射保留照片失败→1、
   `Core(LegacyAuditPending/Storage/etc.)→1`、`Core(BookCurrencyMismatch)→2`、
   `Core(CurrencyUnavailable)→3`。该变更同步修订 ADR-0066 决策 9 的「一行不动」表述：
   参数列表、面板数据、存草稿/取消语义仍不变，仅返回类型与失败分支按本 ADR 例外处理。
   两 ABI `.so` 全量重编并刷新 `scripts/native-artifacts.lock`；回滚恢复 boolean。
4. 内部错误串 `FX_ERR:legacy_audit_pending`、`FX_ERR:ocr_draft_book_currency_mismatch`、
   `FX_ERR:ocr_draft_currency_unavailable` 仅供映射/诊断，不直接展示给用户。
   `AutoPanel` 确认失败按码显示专属 Toast（直接 `getString(R.string.ocr_confirm_*)`）
   并保留面板/草稿；Flutter 草稿箱 `auto_confirm_draft` 经 `api.rs` 映射 `BridgeError`
   （FRB 函数签名/DTO 不变），失败沿用通用本地化 `autoActionFailed`、不露原始
   `FX_ERR:`、草稿保留。Rust `i18n.rs` 新增同名同义键
   `ocr_confirm_book_currency_mismatch`/`ocr_confirm_currency_unavailable` 作文案表与
   测试对照。Android 额外保留 `R.string.ocr_confirm_failed`（zh「保存失败，请重试」/
   en「Save failed; try again」）仅作 `labels.saveFailed` 为空时的通用兜底（避免弹空
   Toast）；该键只存在于 Android 资源，与 Rust/Flutter 不双写，不参与结果码映射，
   已在此登记保留理由。
   Android 侧操作备注：`AutoOcrTileService.updateTile` 的 `Tile.setSubtitle` 仅
   API 29+ 调用（minSdk 24 直接调用会 `NoSuchMethodError`）；看门狗在自动收起面板并
   确认前台、发起截屏后才开始计 5s，且 `nativeOnOcr` 调用前再次核对 `ACTIVE_SEQ`，
   超时/作废请求不得写库或弹面板；前台失败、截屏失败、看门狗超时等所有路径均用
   CAS 将 `ACTIVE_SEQ` 归零并释放 `BUSY`，避免重复点击卡死且后续触发可重新进入前台
   确认；收起状态机在纯逻辑 `OcrShadeGate`，多源前台判定
   与最近事件证据在纯逻辑 `OcrForegroundResolver`（均无 Android 依赖，可 JVM 单测）；
   `RstarAccessibilityService.onAccessibilityEvent` 在原有过滤前仅把状态事件交给
   `AutoOcr.noteForegroundAccessibilityEvent` 记录包名/时间，不读取页面文本；
   `RstarAccessibilityService.onServiceConnected` 调用
   `AutoOcr.onForegroundServiceConnected` 清诊断并尝试白名单 bootstrap（保留可信证据）；
   OCR 请求开始先清旧横幅与旧草稿面板，结果反馈用无障碍服务 `TYPE_ACCESSIBILITY_OVERLAY`
   小横幅约 2.5s 自动消失（`OcrFeedback`，只在服务未连接/加窗失败时退回 Toast；文案仅
   取现有结果资源键，不含金额/商户/单号），截屏前再阻塞确认旧横幅已移除，服务销毁时移除；
   `AccessibilityWindowInfo` 与根节点统一回收；前台失败诊断追加
   `fg_src/keyguard/app_win/any_active/no_active_streak/sys_seen/root_ok/root_fg/root_pkg/
   ev_pkg/ev_age_ms/last_ev_pkg/last_ev_age_ms/sup_first_pkg/sup_first_age_ms/
   sup_last_pkg/sup_last_age_ms/boot_pkg/boot_age_ms` 及 `win_detail`（每窗口
   `t/a/f/r/p/tl`：类型、活动、焦点、根是否存在/包名/标题长度；标题正文可能含页面文字
   只记长度），均为整数/枚举/包名，不含正文；OCR 诊断补
   `bmp_w/bmp_h/rotation/dark_permille/bbox_min*/max*` 数值字段，非 0 结果
   `reason` 使用 `OcrResultCode` 枚举名；`auto_ocr stage=parse` 失败行追加
   `OcrLineDiag` 脱敏字段（`has_pay_success/has_any_success/has_bill_detail/
   has_amount_label/has_order_label/has_time/has_status/has_merchant/has_payee_label/
   has_remark_label/has_pay_method/has_transfer_title/has_date_line/has_failure/
   has_list/amount_lines`），只输出布尔与计数，不打印 OCR 原文。

### 4. 解析管线、规则与币种（Phase 1 核心）

1. **纯函数模块** `crates/rstar-autoparse/src/ocr.rs`：零新依赖、无 IO、无正则、
   整数几何与置信度千分位。类型包含 `OcrLine`、`OcrInput`、`OcrParseError`、
   `OcrParseNotes`、`OcrDiag`、`OcrRule`、`DirectionRule`、`CurrencyRule`、
   `OcrOutcome`/`OcrParsed`、`OcrStoreError`。ncnn 输出顺序不保证阅读序：
   `sort_lines_reading_order` 按视觉行聚类（垂直重叠容差）、行内按 x 排序；配对仅
   `SameLine|NextLine`（无 `any`），`none_text` 为逐词数组（无 `|` 合并串/无 regex）；
   行聚类同时用于同屏签名。
2. **六条内置常量规则**（字段形状与 v1 JSON 对齐，便于 P1 导出）：
   - 中文 4 条：`wechat.ocr.pay_detail`（`version_prefix: Some("8.0.")`）、
     `wechat.ocr.merchant_transfer`、`wechat.ocr.bill_detail`、
     `alipay.ocr.bill_detail`；模板币种 `Some("CNY")`。
     `wechat.ocr.pay_detail` 命中只要求 `支付成功`（真实支付成功页不一定有
     `支付金额` 标签）：旧页有 `支付金额` 配对仍走配对；新页无标签时由下面的无标签
     独立金额兜底 + 详情上下文确认，仍拒绝列表/失败页、多个候选金额、无详情上下文；
     商户字段按优先级支持 `商户全称/商户名称/商户/付款商家/收款方` 与次选
     `商品说明/商品名称/商品`，备注支持 `付款备注/备注/交易说明/说明`，账户支持
     `支付方式/付款方式`，时间支持 `支付时间/交易时间/付款时间/创建时间/下单时间`，
     单号支持 `交易单号/交易订单号/商户单号/订单编号`；金额型文本不当作商户/备注值。
     `DraftBill.note` 合并 merchant 与 remark（两者不同时用 ` · ` 连接，相同值不重复；
     仅有备注时 merchant 回退取备注，去向与 outcome.merchant 语义保持）。
     `wechat.ocr.merchant_transfer` 针对微信「商家转账」入账页：顶部标题
     `商家转账` + 详情锚点（`付款商家/转账时间/付款单号/收款方式/付款备注` 至少 2 个
     且含核心锚点）fail-closed 命中，配对 `付款商家→Merchant`、`收款方式→Account`、
     `转账时间→Time`、`付款单号→OrderId`（长单号跨行拼接/规范化）、
     `付款备注→Remark`，页型 `TransferSuccess`、固定 `emit income`；显式 `+` 或无符号
     页面按收入入账（`商家转账` 作为该规则收入方向锚点，无符号→Income；显式负号与固定
     emit 冲突→`DirectionAmbiguous`），普通支付页方向规则不受影响；列表/失败词
     （含 `转账失败/已退回`）与版本前缀仍约束。
     `wechat.ocr.bill_detail` 仍优先由 `账单详情` 命中；标题缺失时可用缺标题兜底：
     详情锚点（含 `当前状态/商户全称/商户名称/付款商家/支付方式/付款方式/收款方式/
     支付时间/交易时间/付款时间/转账时间/交易单号/交易订单号/商户单号/付款单号/订单编号`）
     至少命中 3 个且必须包含时间或单号锚点；另允许 fail-closed 弱兜底「成功方向锚点 +
     商户/商品/备注锚点 + 时间/单号锚点」，金额仍由唯一候选与详情上下文约束，同时仍受
     `none_text` 列表/失败词、`is_list_page`、金额唯一性、时间/方向锚点与版本前缀约束，
     无锚点/锚点不足不猜（规则顺序保持 pay_detail、merchant_transfer 优先，缺标题但带
     `支付成功` 状态仍归 pay_detail）。
     `alipay.ocr.bill_detail` 的商户/账户配对支持 `商户名称/收款方/商品说明` 与
     `付款方式`；配对值去除尾部 UI 箭头（`>`/`›`/`→`），避免 `账户余额 >` 带噪声。
   - 英文 2 条（合成测试、U7 真机待验，不宣称真实英文页面已验收）：
     `wechat.ocr.pay_detail_en`（`Amount` + `statusAny={Payment Successful,
     Payment Completed}`，固定 `emit expense`）与
     `wechat.ocr.receive_detail_en`（`Amount` + `statusAny={Payment Received,
     Payment Received Successfully}`，固定 `emit income`）；`version_prefix:
     Some("8.0.")`、模板币种 `None`（页面显式币种决定）。
   - 英文 `statusAny`/方向锚点按整词词边界匹配并带否定/失败上下文保护
     （`Not`/`Unpaid`/`Unreceived`/`Failed`/`Pending`/`Waiting`/`Cancelled`/
     `Refunded` 等所在行不算命中；`Unpaid`/`Not Received` 不命中）；方向锚点仅全短语
     支出 `Payment Successful`/`Payment Completed`、收入 `Payment Received`/
     `Payment Received Successfully`，不使用裸 `Paid`/`Received`，也不用
     `Payee`/`Merchant`/`收款方` 等对手方标签。中文方向锚点：支出
     `支付成功/付款成功/扣款成功/消费成功/已支付/交易成功/付款完成`，收入 `收款成功/
     收款到账/已到账/已收款/已存入零钱`。`交易成功` 是通用结算成功词（微信/支付宝及
     收入页均可能出现），无符号时让位于明确收入锚点；中文规则显式正负号直接定方向
     （负号→Expense、正号→Income），英文模板仍保留符号与相反锚点冲突→`DirectionAmbiguous`。
   - **常量规则临时切片 vs v1 JSON**：P3 不引入 JSON 规则包/新依赖，常量表即规则；
     P1 立即做常量表→v1 JSON 导出/回放对照（导出映射：`version_prefix`→
     `version.names.prefix`；`status_any`/`direction`/`page_kind`/`currency.template`
     作为 v1 扩展字段或由导出器生成组合 `when`/emit/currency 约束，在 P1 schema 定稿
     时锁定）。
3. **页面时间**：中文模板复用 `common::page_time_ms`（标签
   `支付时间/交易时间/付款时间/创建时间/下单时间/转账时间` + 完整年份格式，兼容
   `YYYY年M月D日 HH:MM:SS`）；英文模板解析
   `Payment Time/Transaction Time/Created Time` + 完整年份数字格式（含全角数字归一），
   并要求同时含日期与 `时:分`（秒可选）；仅日期/缺分钟不按 `00:00` 兜底而是 `NoTime`。
   其他标签（如 `成交时间`）、相对时间或未知格式 → `NoTime` 不产草稿。
4. **币种无关分类器 `classify_currency(lines, rule.currency)`**：输出规范化大写
   ISO-4217 代码。中文外币词/`元` 仅在金额行同视觉行/相邻行或币种标签上下文匹配
   （排除商户/备注/广告/普通 pair 值行，先于 `元` 识别，含「元」的外币词不被吞）；
   英文拉丁币种词、ISO 三字母活跃白名单（去掉重复 PKR 与已退出的 HRK；按前后非 ASCII
   字母的三字母词边界扫描，允许紧邻数字如 `USD12.34`/`12USD`；`RMB` 同边界归 CNY）、
   符号
   （`US$/HK$/NT$/AU$/A$/CA$/C$/SG$/S$/€/£/円/₩/฿/₹/₽/₺/RM`）按独立 token/词边界
   识别，非币种三字母（`VAT/TAX/NET/FEE/TIP`）不识别；裸 `$` 永远返回
   `CurrencyAmbiguous`，不按 USD 猜、不由模板兜底；`¥/￥/元` 只是模板背书符号，
   不是 CNY 默认。收集页面显式标记：≥2 个不同币种冲突 → `CurrencyAmbiguous`；
   恰有 1 个显式币种则显式优先于规则模板；无显式且无裸 `$` 时且规则模板
   `Some(C)` 才使用 `C`；规则模板 `None` 且无显式 → `CurrencyAmbiguous`。
   不指向唯一 ISO 的词（`外币/比索/里亚尔` 等）在金额/币种上下文出现即歧义。
5. **`¥1500` 残余**：仅 `¥` 且 OCR 漏掉 `円/JPY/日元` 时，中文模板按模板 CNY 接受；
   JPY 页面会按 CNY 解析（外币账本码 10 拒绝，CNY 账本可能误收）。这是固有歧义
   的可接受残余，写入 U7 验收：样本须区分带 `円/JPY/日元` 与仅 `¥` 者，仅 `¥` 的
   JPY 页不算成功案例。页面广告/备注中的 `USD`/`€` 可能触发保守码 5/10（拒而不误记），
   同样记录 U7 残余。中文外币词依赖金额/币种上下文；当 OCR 漏掉商户标签使含外币词的
   商户名单行成行时，可能落入上下文字段触发保守码 5/10 或未进入上下文而漏识别，
   列入 U7 真机样本残余。
6. **强单号**：`ocr_order_id` 只取强标签（中文
   `交易单号/交易订单号/交易号/商户单号/订单编号/付款单号`；英文
   `Transaction No./Transaction No/Transaction ID/Order Number`）的配对值；去空白/
   全角空格/连字符/断行拼接后要求纯 ASCII 数字且长度 ≥8；不回退全页任意 6+ 位数字；
   写入 `details.import_row_key = "{app_key}:{order}"`，与 CSV 行键同格式。
7. **低置信度**：参与状态词/字段标签/字段值/时间/单号/方向锚点的命中行最小
   `conf_permille < require_confidence_permille`（默认 600）→ `notes.low_confidence=true`，
   bridge `force_draft=true` 强制草稿（即使 `auto_mode=save`），返回码仍按
   `StoreResult::Drafted→1`，不是 0。规则声明 `version_prefix` 且 `version_name` 为空时
   跳过版本校验并记 `notes.version_unknown=true`；非空不匹配 → `VersionMismatch`。
8. **无标签独立金额兜底**：当规则金额配对解析不到候选时，扫描未配对/未被非币种字段
   占用的行，仅接受整行形如「可选正负号 + 可选 `¥/￥` 等货币符号 + 数字（合法千分位）
   + 恰好两位小数 + 可选 `元`」的文本；符号/货币符可在数字前互换顺序。日期时间、纯数字
   订单号、商品说明等含其他字符的行不会命中；`商品说明` 可作商户/备注候选且其值行不参与
   金额扫描。唯一候选且页面存在详情上下文锚点（`账单详情/商家转账/支付时间/交易时间/
   付款时间/下单时间/转账时间/付款方式/支付方式/收款方式/商品说明/当前状态/商户名称/
   商户全称/付款商家/收款方/转账金额/交易单号/交易订单号/商户单号/付款单号/订单编号/
   付款备注`）才接受，否则 `NoAmount`；多个独立候选直接 `MultipleAmounts`。方向按上面的
   显式符号/状态锚点规则；独立金额行参与低置信度统计。诊断仍只输出枚举/计数，不打印
   OCR 原文。

### 5. 入库、去重、跨通道与 C6 币种一致性（Phase 1 核心）

1. **C6 基线与整合顺序**：本 ADR 基于 C6 统一写门已整合到 C5/最新 main 的基线
   （`auto.rs` 写门 `books.currency_id != seed::RMB_ID && books.currency_audit == 1`
   只读；`set_currency_snapshot(id, 100_000_000, "", "identity", false)`；C5 Dart
   币种显示/输入与 `legacyAuditReadOnly` 已含）。并行分支若早于 C6 合并，必须保持
   相同写门语义，不得恢复旧 `currency != RMB_ID` 硬编码闸门；合并冲突同批同步 FRB
   生成物、双 ABI `.so` 与 `scripts/native-artifacts.lock`。
2. **事件身份与页面时间解耦**：OCR 持久事件键使用触发扫描时刻
   `event_identity = "ocr:{scan_ms}"`（`StoreOptions.event_identity`），
   `DraftBill.occurred_at` 仍是页面交易时间（落 `details.time_ms`）；不再让空
   `page_fp` 退回 `occurred_at` 作为 OCR 身份。`Channel::Ocr`（`as_str = "ocr"`）。
3. **同屏多槽去重 `OCR_PAGE_STATE`**：进程级 `Mutex`，按 `(package, signature)` 保存
   最多 32 槽、TTL 5 分钟；签名直接对全部归一化内容行（按阅读序排序）拼接后做
   FNV 哈希，**不调用** `common::dedup_identity`（其 20 字符截断会丢弃长商户/时间/单号
   行）；归一化只排除位于最顶栏、同行无标签的纯时钟行
   `HH:mm`/`H:mm`/`--:--`，保留交易时间标签及完整值、金额、单号、长商户名。
   `parse_ocr` 成功后、写库前检查；命中未过期返回 `StoreResult::Duplicate`
   （诊断 reason=`SamePage`），不写草稿；仅在真正创建（`Drafted`/`Stored`）后记录槽位；
   取消草稿后超过 TTL 重扫可再次建草稿（有单号时仍由订单/草稿/明细检查判重）。
4. **跨通道合并修正（B3）**：`cross_channel_check` 返回
   `CrossChannelHit { key, keep_marker }`；仅命中带具体订单号的 `base|{order}` 时
   `keep_marker=true`（保留标记，后续第三通道同订单继续抑制）；命中无单号 legacy
   `base`（含带单号事件查到旧无后缀键）时 `keep_marker=false`（照旧消费删除，避免
   吞掉随后真实第二笔）。跨通道日志删除金额（只留应用/计数）。
5. **C6 写门与币种一致性（parse-first 顺序）**：
   - `parse_ocr` 严格在先；解析失败直接返回解析终态码（裸 `$`/冲突→5、空 OCR→7、
     无规则/无金额/无时间/列表/多金额/失败页/版本不匹配→0、方向不明→6），不进入
     存储事务、不查 C6 门。
   - 解析成功且币种确定后，`store_ocr(parsed_currency)` 在 `BEGIN IMMEDIATE` 事务内
     **先执行 C6 写门**（总开关/应用禁用/目标账本不存在/旧非 RMB `audit=1` →
     `StoreResult::Disabled` 码 4，不进入币种比较，不绕过写保护）。旧非 RMB `audit=1`
     + 可解析且币种确定页 → 码 4（非码 10）；同一账本 + 裸 `$` 页 → 解析阶段码 5
     （非码 4），均无写入。
   - 门禁通过后同一事务内读取目标账本主币币种（`books.currency_id` 关联
     `currencies.code`，统一 helper 做 trim+大写+非空+内置 ISO 活跃白名单+行存在校验）：
     查询缺失/空/非法/查询失败 → `OcrStoreError::Storage`（码 8，诊断
     `book_currency_invalid`，不默认 CNY、不 panic、无写入）；合法但不等于解析币种 →
     `OcrStoreError::CurrencyMismatch`（码 10，无草稿/明细写入）；相等 → 按 C6 Stage 1
     账本主币 identity 快照写入（任意币种，不做汇率换算）。不新增独立 RMB/CNY 闸门。
   - 跨币种自动换算、面板/规则选币留 ADR-0077 Stage 2；P3 只做「同币种一致入账、
     异币种拒绝」，`OcrParsed.currency`/规则模板字段为 Stage 2 预留数据位。
6. **row_key 写前检查（OCR）**：同一事务内若 `row_key` 非空且目标账本存在
   `book_id = cfg.book_id AND deleted = 0` 的同 `import_row_key` 明细，或存在
   `auto_draft_row:*` 活动草稿同 row_key → 返回 `StoreResult::Duplicate`（诊断 reason=
   `DuplicateOrder`），不建草稿/明细；软删明细不拦，其它账本同 row_key 不拦。保存模式
   仍保留唯一索引冲突兜底；`from_src=AUTO`，不污染快速入口（`MANUAL`）。
7. **脱敏诊断（B5）**：OCR 写入分支不调用旧的带 `cat=`/`acct=` 原名的诊断行，改用
   `write_diag_line_redacted`：`auto_ocr book=<id> cat_match=<one:ID|ambiguous|none|
   error> amatch=<ID|default:ID|none|error> src=<规则 source>`，无 `cat=`/`acct=` 值、
   无金额/商户/单号/原文。OCR 相关诊断/logcat 字段限白名单：`stage/pkg/version/lines/
   conf_min_permille/rule/result/reason/ms/bbox_clamped/init_ms/capture_ms/ocr_ms/
   total_ms/points_bounds/bmp_w/bmp_h/rotation/dark_permille/bbox_minx/bbox_miny/
   bbox_maxx/bbox_maxy/waited_ms/dismiss_try/dismiss_ok/sys_active/
   win_count/sys_seen/no_active_streak/fg_src/keyguard/app_win/any_active/root_ok/root_fg/
   root_pkg/ev_pkg/ev_age_ms/last_ev_pkg/last_ev_age_ms/sup_first_pkg/sup_first_age_ms/
   sup_last_pkg/sup_last_age_ms/boot_pkg/boot_age_ms/win_detail`（后几项为 U3/黑图与前台
   收起/多源确认诊断，均为整数/枚举/包名/窗口结构摘要，不含文本正文/金额/商户/单号；
   `win_detail` 的标题只输出长度不输出正文）；`result` 非 0 时 `reason` 写
   `OcrResultCode` 枚举名而非 `Ok`。诊断
   不复述侧键值；`OcrDiag` Display/Debug 只输出枚举名。`DraftBill.note`/
   `details.remark` 属账本数据而非诊断，会发生成 `.rstar` 备份，与「不落截图」区分。
8. **RB2 草稿币种/账本侧键与确认校验**：不改 `AutoDraft` 10 段/panel JSON/FRB/schema。
   - OCR 存草稿（含低置信度 `force_draft`）在**同一 IMMEDIATE 事务**内由
     `save_draft_with_row` 分配最终 id 后先清除该 id 残留
     `ocr_draft_currency:{id}`/`ocr_draft_book:{id}`（所有通道，防 id 复用误配），
     再由 OCR 路径写 `ocr_draft_currency:{id}`（规范大写 ISO）与
     `ocr_draft_book:{id}`（同一事务读取的 `cfg.book_id` 十进制）。任一步失败整事务
     回滚、不建草稿（码 8）。旧通道不写侧键但同样执行残留清理。
   - `confirm_draft_on` 删除事务外 `auto_config`/C6/`confirmed_detail` 早退，把 cfg/C6/
     侧键校验/幂等/写入/清理全部放进同一 `BEGIN IMMEDIATE` 事务，顺序固定：
     ① 读一次 `auto_config` + C6 旧非 RMB 门（命中 `LegacyAuditPending`→码 1，保留
     草稿/侧键，不进入币种校验）；目标账本行不存在（`QueryReturnedNoRows`）统一按
     `CurrencyUnavailable`→码 3 处理（含无侧键旧非 OCR 草稿；此前该类旧草稿为
     `Storage::Invalid`→码 1，属记录在案的行为变更）；② 读两个侧键：双缺 = 旧非 OCR
     草稿走原逻辑；任一
     缺失/非法/币种非规范大写或不在 ISO 白名单/`book_id` 非十进制或越界/目标账本币种
     查询失败或空或非法 → `CurrencyUnavailable`→码 3（fail-closed，不默认 CNY）；
     合法则严格比较 `cfg.book_id == 侧键 book_id` 且目标账本主币（归一化）= 侧键币种，
     不一致（含同币种不同账本）→ `BookCurrencyMismatch`→码 2；失败均保留草稿/侧键、
     不写明细；③ 幂等 `confirmed_detail` 命中紧随侧键校验，命中时校验/清理侧键并删除
     草稿（照片/备注合并仍按原逻辑），不跳过侧键校验；④ 抢占 claim/校验账户/写明细/
     写照片/清理草稿与侧键；抢占 claim 冲突回滚后的 tx2 在同一 IMMEDIATE 事务内重新
     读取 `auto_config` 并重跑 ①/②（C6+侧键）后再合并照片/清理草稿，关闭回滚到重开
     事务间的目标账本/侧键 TOCTOU 窗口；事务失败草稿与侧键一起保留。
   - `ConfirmDraftError { LegacyAuditPending, BookCurrencyMismatch, CurrencyUnavailable,
     Storage(StorageError) }`；照片 staging 失败经
     `ConfirmError<ConfirmDraftError>` 保留码并只清理本次新建照片文件，草稿/侧键保留。
   - 清理边界：`delete_draft`（取消/丢弃）、`prune_drafts`（含
     `prune_auto_events` 间接调用）、确认成功/幂等命中统一删除两侧键；`prune_drafts`
     只在不存在活动草稿 `auto_draft:{id}` 时删除侧键（不能只看 `auto_draft_row:{id}`；
     无单号 OCR 草稿没有 row 键但仍有草稿键，侧键必须保留），并扫
     `ocr_draft_currency:*`/`ocr_draft_book:*` 中对应 `auto_draft:{id}` 不存在的孤儿键；
     损坏草稿键先删该键本身，只有规范形式 `auto_draft:{id}` 才连带清理该 id 的
     row/侧键（非规范残留如 `auto_draft:0012`/`auto_draft:+12` 不得借解析 id 误删
     规范草稿）；不存在按时间 TTL 自动过期删除草稿的路径。

### 6. 隐私与不落盘

1. P3 默认不提供任何截图落盘/调试样张开关，不引用 `BuildConfig.DEBUG`、不改
   `buildFeatures`；截图与 OCR 位图全程内存处理（HardwareBuffer finally 关闭、
   Bitmap 用完 recycle），识别结束不保留。
2. release 当前未开启 R8（`build.gradle.kts` 无 `isMinifyEnabled`，仅保留
   `proguard-rules.pro` 待启用配置）；不把「编译期不存在」当安全论据。未来另卡若需
   调试样张，必须使用 `ApplicationInfo.FLAG_DEBUGGABLE` 运行时闸门 + 独立
   `ocr_debug_prefs.xml`（加备份排除）+ `noBackupFilesDir()/ocr-debug/`（避开
   cache/FileProvider）+ 每次识别后清理。
3. 不新增 `INTERNET`/`NETWORK` 权限、不上传；`<queries>` 仅增加两个受支持包用于
   版本查询可见性；草稿侧键只存规范 ISO 与 book_id（无 PII/金额/商户/单号），诊断
   不复述侧键值；测试样本全部合成。
4. `OCR_DRAFTED`（码 1）Java 行为：结果用 `TYPE_ACCESSIBILITY_OVERLAY` 小横幅约 2.5s
   展示「已存为草稿，请到草稿箱查看」（无障碍服务不可用/加窗失败才退回 Toast），
   `showPanel` 成功时面板仍弹出；其余结果码与前置/前台/截屏失败同样走横幅，不显示
   金额/商户/单号；不新增通知/权限，不使用 heads-up 通知覆盖页面。

### 7. 文件与测试边界（Phase 1）

1. 新增/修改：`crates/rstar-autoparse/src/ocr.rs`（新）与 `lib.rs` 导出；
   `crates/rstar-bridge/src/auto.rs`、`auto_jni.rs`、`api.rs`、`panel_photo.rs`、
   `ocr_result.rs`（新）、`lib.rs`；`crates/rstar-core/src/i18n.rs` 确认失败文案键；
   `docs/adr/ADR-0079`、ADR-0066 同步、ADR 索引、`NOTICE`；双 ABI
   `jniLibs/{arm64-v8a,x86_64}/librstar_bridge.so` 与 `scripts/native-artifacts.lock`。
2. Phase 1 **不改**：Android Java/Kotlin 类、Gradle/Manifest/strings/xml、Flutter/Dart；
   也不改 schema、迁移、`AutoDraft` 10 段、panel JSON 键、备份格式、CSV、包名、
   FRB/DTO 签名。Phase 2 负责 `android:canTakeScreenshot`、JitPack/AAR/模型 assets、
   `AutoOcr`/`AutoOcrTileService`/`OcrResultCode`/`ConfirmDraftCode`、`AutoPanel`
   int 判定与本 ADR 中列出的 Android 侧接线。
3. 测试（合成数据）：`rstar-autoparse` 的 `ocr` 测试覆盖六条规则正反例、几何乱序/
   `SameLine|NextLine`、列表页/多可计账金额/优惠原价干扰、逐词 `none`、无标签裸数字、
   缺时间/不支持标签/相对时间/英文时间、新中文时间标签（付款/下单/创建）、版本匹配/
   未知/不匹配、低置信度、强单号空格/连字符/断行/短号拒绝与付款单号跨行拼接、币种
   分类器全部正反例（含 `US$/HK$/JPY/¥` 模板背书、裸 `$`、中文外币词、冲突、非币种
   三字母、商户外币不劫持、备注 `元` 不背书、`¥1500` 残余、`RM` 子串边界、ISO 三字母
   紧邻数字边界（`USD12.34`/`12USD`）、英文时间必须日期+时:分（仅日期拒绝）、THB
   符号、英文双模板/`statusAny`/整词否定方向锚点）；以及账单详情独立 `-0.01`/符号/
   千分位/`商品说明`/日期时间/付款方式、`交易成功` 方向、微信收入不反转、仅日期/订单号/
   商品说明/无上下文锚点/多候选反例与独立行低置信度、微信支付成功旧/新页（无
   `支付金额` 标签独立金额正例、无金额/无上下文/多候选/失败页/列表页/英文不走此规则
   反例）、微信商户/备注同/下一行/内联/箭头/仅次选标签/同值合并/金额不当商户/无标签
   不影响、微信「商家转账」页正例（±符号方向、年份中文时间、备注合并、跨行付款单号、
   箭头）与缺详情/失败页/列表页/缺时间/负号/多金额/版本反例、微信缺标题详情页强/弱
   兜底正反例（详情锚点+独立金额、成功+商户+时间/单号弱兜底；仅商户+金额/锚点不足/
   缺交易锚点/无金额/多候选/失败页/列表页/无方向/版本不匹配反例）、`OcrLineDiag`
   脱敏布尔/计数（含 any_success/payee/remark/transfer/date_line）不含原文。
   Android JVM 测试覆盖 `OcrShadeGate` 只请求收起且任何时刻都不产生返回键动作、
   `OcrForegroundResolver`
   的 31s/5min 长期事件与 bootstrap 确认、10 分钟边界、服务重连保留可信证据且不刷新
   TTL、透明触发页自身事件不覆盖、切其它 app 清除、systemui/输入法/自身不清除、
   锁屏与系统浮层 pending。
   `rstar-bridge` 的 `auto` 测试覆盖：`OCR_PAGE_STATE` 同屏/跨分钟/取消后 TTL/A→B→A/
   长行签名/同商户同额不同交易时间、跨通道 `CrossChannelHit` 三通道与 legacy base、
   跨通道同额不同单号日志构造函数无金额、row_key/软删/跨账本/活动草稿、`force_draft`、
   结果码独立映射（`old_and_ocr_result_codes_not_swapped`、`ocr_result_codes_are_stable`
   0–10 等）、parse-first 与 C6 顺序、币种匹配/不匹配码 10/歧义码 5/账本币种
   fail-closed、C6 identity 快照、脱敏诊断无合成敏感 token、RB2 全部侧键/同事务/
   确认事务/幂等/清理/孤儿/无单号 prune/id 复用/非规范损坏键不误删规范草稿/
   目标账本缺失码 3（含旧草稿语义）/抢占冲突 tx2 重校验/旧草稿不变/`api.rs` 映射/
   照片错误穿透、`ConfirmDraftCode` 常量和文案键稳定。

## 影响（迁移、兼容、测试）

- **无 DB schema 迁移、无 FRB/DTO 改动、无 `AutoDraft` 段数变化**：OCR 只写既有
  `configs` 草稿/事件键与 `ocr_draft_currency/book` 侧键及 `details` 既有字段；旧 APK
  可读。旧非 OCR 草稿无侧键，确认行为不变。
- **JNI 公共边界**：新增一个导出符号；`nativeConfirmDraft` 描述符 `(...)Z→(...)I`
  （Phase 2 同步 Java 声明与 `AutoPanel` 调用；Phase 1 两 ABI `.so` 已重编并通过
  `llvm-nm` 核对新旧符号）。
- **既有行为修正**：跨通道命中有订单键时保留标记（同订单第 3 通道 12 秒内仍被
  抑制，属预期修正）；无单号 legacy base 仍消费删除。目标账本行不存在统一映射
  `CurrencyUnavailable`→`ConfirmDraftCode` 3（旧非 OCR 草稿此前为通用失败码 1）：
  均不写入且保留草稿，面板统一提示草稿币种/账本信息不可用。
- **回滚**：revert 本卡提交重建 APK（移除依赖/仓库/模型资产/Java 类/新 JNI 符号/
  `Channel::Ocr`，`nativeConfirmDraft` 返回类型恢复 boolean/`AutoPanel` 恢复失败分支）；
  重编两 ABI `.so` 并刷新 lock。已生成普通草稿/明细不受损；残留 `ocr_draft_*` 侧键在
  旧 APK 无键可读且无害。
- **未核/U7 残余**：真实微信 8.0.81/支付宝页面（含英文模板、英文方向锚点、时间标签
  格式、币种符号、`¥1500` 仅 `¥` 页、广告币种标记、商户外币词、代码 5/10、RB2 切
  账本确认被拒）由 Phase 2/现场验收按 U7 记录；API 31–34 若只有单台 Android 17
  设备则按 U8 预先登记未实测；模型/封装库上游许可与逐字节同一性仍为 U5 残余，
  owner 已知情接受。

## 备选与否决理由

- **不接 Shizuku**：owner 明确 P3 不依赖 Shizuku/无线调试/ADB，仅用户手动授权无障碍
  + 磁贴；减少权限面与分发复杂度。
- **不落截图/不做调试样张**：避免真实账单截图进入任何存储/导出面；确需调试另卡按
  §6 规范处理。
- **不引入 JSON 规则包/新 Rust 依赖**：P3 先以 v1 同形常量表落地，P1 导出对照；
  避免为规则格式引入 serde/新依赖与双份解析逻辑。
- **不默认 CNY/不做 1:1 汇率换算**：币种分类器与模板背书规则确保裸 `$`、外币词、
  冲突均保守拒绝；账本主币不一致返回码 10，同币种按 C6 主币 identity 快照写入，
  不静默换算。
- **不用布尔 `nativeConfirmDraft` 承载多种失败**：0/1/2/3 结果码让面板区分账本/币种
  不一致与币种信息不可用并保留草稿，避免用户误以为保存成功或只看到通用错误。
- **不用 `OcrDiag` 承担结果码映射**：终态解析错误、存储错误与 `StoreResult` 分层
  显式穷尽映射，非终态 notes 只做诊断，避免新增诊断名时悄悄改变用户行为码。
