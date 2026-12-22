# ADR-0078：原生快速记账/自动记账面板增加备注与照片（方案 A）

- 状态：已批准（owner 2026-12-15 明确批准公共边界与产品决策；已实施）
- 状态注记（2026-12-22，ADR-0094）：保留照片 staging/Rust 落盘与备注/照片业务语义；原生 `AutoPanel`/`PanelPhotoSourceSheet`/`PanelConfirmDialog` UI 与原生编辑部分由 ADR-0094 取代。
- 相关：ADR-0020（自动记账悬浮窗）、ADR-0066（通知常驻栏「+」快速记账）、
  ADR-0050（`.rstar` 照片代）、ADR-0068（云照片增量备份）
- 实施：`rstar-storage::photo_sync::ensure_current_photos_dir`、
  `rstar-bridge::panel_photo`、`auto::{confirm_draft_on, quick_entry_on}`、
  `auto_jni` 两个确认导出、`PanelPhotoActivity/Store/SourceSheet/ConfirmDialog`、
  `AutoPanel`、`QuickEntry`、`RstarAccessibilityService`、
  `app_shell.dart` 照片代缓存刷新

## 背景

快速面板与自动草稿面板此前缺少备注（快速面板改版后移除）与照片入口，
与 Flutter 记账页的「备注行 + 照片行」体验不一致。owner 要求两端面板都提供
备注与照片（拍照 + 相册，最多 9 张），同时不离开支付页、不引入新依赖或新权限。

## 决策

1. **两端共用同一套备注/照片区**：`AutoPanel` 对快速/草稿两端都渲染内联
   `EditText` 备注（`maxLines=3`）与「照片行（计数 + 添加按钮）+ 横向缩略图条」；
   支出/收入/转账三档都显示；最多 9 张（Kotlin `PanelPhotoStore.MAX_PANEL_PHOTOS`
   与 Rust `panel_photo::MAX_PANEL_PHOTOS` 双端一致）。快速面板恢复备注，
   **撤销 ADR-0066 改版记录第 5 条**。
2. **公共边界（owner 已批准）**：
   - 两个确认 JNI 末尾增加 `String photosJson`，符号名不变：
     `QuickEntry.nativeQuickConfirm(dbPath, bookId, kind, amountCents, categoryId,
     accountId, targetAccountId, remark, photosJson)` 与
     `RstarAccessibilityService.nativeConfirmDraft(draftId, kind, amountCents,
     categoryId, accountId, targetAccountId, remark, photosJson)`（Java 声明与
     JNI 导出参数一一对应；`photosJson` 是 staging 清单，无照片传空串，JNI
     `null` 按空串处理）。
   - 新增透明 `com.cxincx.rstar.PanelPhotoActivity`（Manifest 完全限定名、
     `exported=false`、`excludeFromRecents=true`、`taskAffinity=""`、透明主题）
     与 `<queries>` 的 `android.media.action.IMAGE_CAPTURE`；**不新增权限**
     （不声明 `CAMERA`/`READ_MEDIA_IMAGES`/`READ_EXTERNAL_STORAGE`），复用现有
     FileProvider 的 cache 路径；不使用 `resolveActivity` 判定相机可用性。
3. **选图只暂存 staging**：系统相机/相册结果由 `PanelPhotoActivity` 取得，Kotlin
   在后台线程按宽度 ≤2048 等比压缩为 JPEG 85、用平台 `android.media.ExifInterface`
   读取方向并旋转像素（输出剥离 EXIF/GPS；透明 PNG 平坦白底，与记账页 PNG 分支
   的已知差异记录于此），只写入
   `<filesDir>/panel-photo-stage/<panelToken>/<seq>.jpg`（manifest ≤9 条）。
   Kotlin 不写 `rstar-photos` 最终目录、不维护/创建 `CURRENT`。
4. **Rust 集中落盘与确认同事务**：新增
   `photo_sync::ensure_current_photos_dir(photo_root, now_ms)` 集中处理严格
   `gen-<millis>` 代名（仅 ASCII 字母数字/`-`/`_`、≤128、无 `.`、不接受
   `book_*`），`CURRENT` 缺失时在进程内发布锁保护下用 `create_dir` 独占建代目录，
   再把代名写入同目录临时文件并 `sync_all` 后 `rename` 覆盖发布 `CURRENT`
   （Android SELinux 拒绝应用对 app_data_file 建硬链接，故不用 hard_link；rename
   是原子替换，读者只会看到完整旧代名/新代名或不存在，不会看到空/半截内容；
   并发输家只清理自己未发布目录并回读赢家）。空且超过残留阈值的 `CURRENT`
   （旧版本或崩溃残留）清理后重建；非空非法 `CURRENT` 不覆盖、不迁移旧代
   （Dart 历史宽容代名保留只读兼容，记录为兼容边界）。
   确认 JNI 先取 `recovery_gate::try_read()` 再取 `panel_photo::PANEL_PHOTO_LOCK`，
   解析 staging 清单 → 回收孤儿 → 按确定性最终 key
   `book_<bookId>/panel_<token>_<seq>.jpg`（不含时间戳）落盘 → 同一事务插明细/
   合并并写 `img_json`。幂等/重复订单合并时空 `photos`（`""`/`{"s":[]}`）等同
   `None`，仍按规则合并备注。
5. **幂等与重复订单合并**：同一 stage 重试/并发确认得到同一 key；目标已存在且
   内容一致则复用（不覆盖、不计入失败清理列表），内容不一致报 Invalid 不覆盖。
   既有明细（已确认幂等分支或同订单号冲突分支）在带照片时同事务合并：
   `img_json` 按确定性 key 精确去重追加、旧 key 保留（允许多于 9 张旧图，仅受
   20,000 字节 JSON 上限约束）；备注空不覆盖、旧值已包含新值不重复、否则以
   `；` 追加，合并后超过 20,000 字符回滚整个事务。本次提交清单与最终 key 校验
   始终 ≤9 张且仅接受当前账本 `panel_<32hex>_<seq>.jpg`。
6. **失败清理与错误码**：Rust 只在确认返回 `Err` 时清理本次新建最终文件（复用
   既有文件不删）；快速非法照片/备注复用 `ERR_PARAM(7)`，恢复/IO/存储失败复用
   `ERR_STORAGE(6)`，不新增跨语言结果码；草稿确认失败返回 `false` 保留草稿、输入
   与 stage 可重试。
7. **崩溃孤儿回收**：materialize 写最终文件后、事务提交前进程被杀可能留下未被引用
   `panel_*` 文件；`panel_photo::reclaim_orphan_panel_photos`（及持锁版
   `reclaim_locked`）只处理当前严格合法代下严格命名 `panel_<32hex>_<seq>.jpg` 的
   普通文件，并顺带按同一 mtime 阈值清理 `write_final_atomic` 崩溃残留的
   `.panel_*.tmp`（备份 `collect_photo_files` 也不把该类临时文件当照片打包）；引用
   集合取自全部 `details.img_json`（含 `deleted=1` 软删行），仅删除未被引用且
   mtime 距当前 ≥10 分钟的孤儿；非 `panel_` 文件、其它代、符号链接、非普通文件、
   非法 `CURRENT` 一律不动。best-effort 入口（打开面板 `nativePanelData`、备份
   导出前）用 `try_lock`，面板锁忙时跳过不阻塞调用方，确认路径持锁调用
   `reclaim_locked`。**不声称崩溃瞬间严格零孤儿**：<10 分钟的残余窗口由下次
   面板打开/确认/备份导出时回收，纳入验收口径。
8. **Kotlin 生命周期与收尾顺序**：照片来源/存草稿确认均在同一悬浮窗覆盖层；打开
   来源层前先 `hideIme()`，返回键顺序为 `hideIme → 确认层 → 来源层 → 完整分类
   选择器 → saving 忽略 → dismiss`。每次取图用唯一 request token + 结果总线归属
   校验，旧面板/新面板不串扰。`dismiss()` 固定收尾：标记 dismissed → 注销待取图
   回调 → 关浮层/输入法/撤窗 → `mediaIo.shutdown()`（任务在结束点自清 `.tmp`/
   stage）→ 把唯一收尾任务排入 `io`（排在保存 JNI 任务后，先等 mediaIo 终止再删
   session 目录；超时未终止时先删一次并起 daemon 晚到线程在其终止后再删，进程
   退出则由下次打开面板的过期清理兜底）→ `io.shutdown()`；**Kotlin 永不删除
   `rstar-photos` 最终文件**。保存中遮罩/返回/✕/取消忽略，按钮禁用、输入不可
   编辑；`photoBusy`/待取图期间保存/存草稿禁用并提示 `photoBusy`。
9. **「存草稿」语义（owner 决策）**：不保留面板里刚填的备注/照片（只在正式入账/
   保存时持久化）。无照片且备注未改走旧行为（toast + 关闭）；否则弹出同悬浮窗
   确认层告知「备注与照片不会随草稿保存，仍要存入草稿吗？」，取消留在面板，确认
   后 toast + 关闭并清理 staging，不写库、不改草稿。
10. **Flutter 缓存刷新**：`app_shell.dart` 启动 `_startupTasks` 与 `resumed` 调用
    `refreshPhotoPathCacheFromPlatform()`，让 Rust 在原生保存时创建/切换的照片代
    在回到 App 后立即解析；Dart `currentPhotoGeneration()` 现有创建逻辑保留。
11. **i18n 与无障碍**：新增面板照片/存草稿文案集中在 `rstar-core/src/i18n.rs`
    中英同步，随两个 `panel_json` labels 下发（含 `remarkHint`）；Kotlin 不硬编码
    中文；新增 vector 图标与 48dp 触控热区，按钮/来源行/删除按钮带
    `contentDescription`。
12. **不改项**：schema（v11 已为当前）、CSV/备份容器格式、包名、FRB 公开
    API/DTO/`api.dart`、草稿 `AutoDraft` 10 段编码与草稿 `panel_json` 无 `bookId`
    现状、`AutoPanelCategoryPicker`、金额口径、release R8 现状均不变；不新增
    pub/Rust 依赖。

## 影响（迁移、兼容、测试）

- **JNI 签名变更**：Java 两个确认方法的参数列表必须与 Rust 导出同步，双 ABI
  `librstar_bridge.so` 同批重编并刷新 `scripts/native-artifacts.lock`；未同步会
  参数失配崩溃。
- **照片代兼容边界**：新面板路径只产生严格 `gen-<millis>`；历史上 Dart 允许的
  `book_*`/含 `.` 代名遇到时返回「照片代名非法」并保留旧 `CURRENT` 不迁移（该
  类旧库本来也会被备份 `current_photos` 拒绝），另卡迁移。
- **云同步/自动备份延迟**：原生保存不立即触发 `BackupService.maybeCloudUpload`
  或 `PhotoSyncService.onBookkeepingSaved()`，最迟在下次 App 启动/回前台
  `onStartup/onAppResume` 或下一次 Flutter 保存后补扫；本地数据不丢。
- **EXIF/压缩差异**：面板统一输出 JPEG 85 且 alpha 平坦白底；`image_picker` 对带
  alpha 源图可能输出 PNG，不承诺逐字节一致，只保证宽度语义、方向、可显示、可备份。
- **孤儿回收残余窗口**：进程硬杀在 materialize 与 commit 之间时可能短暂存在未引用
  最终文件；由面板打开/确认/备份前按 10 分钟阈值回收，极端情况下首次备份可能包含
  刚写入 <10 分钟的未引用 `panel_*` 文件，不声称即时零差异。
- **测试**：storage `photo_sync`（严格代名、复用、非法保留、同毫秒并发独占建目录、
  `CURRENT` 原子发布并发读者只见完整值、旧空 `CURRENT` 回收与新鲜空值拒绝）；
  bridge `panel_photo`（清单/最终 key 校验、确定性落盘复用/冲突、孤儿回收含软删
  引用与 `.panel_*.tmp`、非普通文件/符号链接保留、锁忙跳过、重试清理）；
  `auto`（快速/草稿带备注照片、错误码无副作用、幂等/重复订单合并与回滚、空照片
  合并备注、labels 中英、草稿无 `bookId`）；`api` 备份收集跳过 `.panel_*.tmp`；
  Flutter `photo_store_test`（含平台刷新启动/resume 切代 bump）；
  设备矩阵见 `docs/ui-migration-v5/05-test-acceptance.md`。

## 备选与否决理由

- **方案 B（保存后跳 Flutter 记账页补图）**：ADR-0066 已否决 `startActivity` 冷启动
  Flutter 页体验差且离开支付页，未采用。
- **方案 C（嵌半屏 Flutter/悬浮窗插件）**：无新依赖不可行，ADR-0020 否决。
- **选图直接写 `rstar-photos` 最终目录**：选图到保存之间若发生 `.rstar` 恢复切代会
  产生旧代断链或孤儿；采用 staging + 确认 JNI 内落盘，消除窗口。
- **保存后二次调用 `set_detail_photos` 补图**：两个事务、失败留半成品；改为确认 JNI
  同事务写 `img_json`。
- **新增 quick 结果码区分照片错误**：改跨语言数值契约成本高；复用现有
  `ERR_PARAM`/`ERR_STORAGE` 并在 Kotlin 侧用 labels 提示选图处理错误。
- **草稿面板 `panel_json` 增加 `bookId`**：照片归属账本由 Rust 从
  `auto_config.book_id` 集中解析，避免改变 `AutoPanelCategoryPicker` 与既有
  `book_id=0` 行为（另卡处理），不扩大改动面。
