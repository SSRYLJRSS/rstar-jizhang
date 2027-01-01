# ADR-0019：备份 / 恢复 / 阿里云盘同步的架构选择

- 状态：已采纳（WP-23b / WP-23c）
- 背景：需要设备端「数据备份与恢复」「账单导入导出」「阿里云盘备份」。
  约束：AGENTS.md『架构边界』禁止引入任何 Rust 网络框架，也禁止新增 pub 依赖（fl_chart 为唯一例外）；
  `target/` 与交叉编译必须保持稳定。
- 修订注记（2027-01-01，B1b2）：D3 的 SAF 另存在 Dart 侧区分 `saved/cancelled/failed`
  三态并共享临时文件清理；D4/D5 的阿里云盘 token 优先存 Keystore `alipan_token` 槽，
  旧 SQLite 键按两阶段（写槽→读回一致→清旧键）迁移，写槽失败回退旧单键包、
  槽失效/不可用不迁移；旧 `.db` 缺 meta 时在恢复准备阶段一次性回填写入
  `R星记账备份/meta/<base>.meta.json`（已有 meta 不覆盖，失败回退缺 meta 警告）；
  备份/上传/写盘前按 `storageFreeBytes` 预检。原 D5 明文凭据由 [ADR-0070](ADR-0070-backup-password-keystore.md)
  多槽 Keystore 与上述回退兼容取代；不改包名、JNI 与 Rust 公共边界。
- 修订注记（2027-01-01，B1b2 复核修复）：云端恢复空间预检移入恢复 `try`，
  空间不足/查询失败走统一失败提示并清理临时副本；token 迁移与读写串行化并在
  写槽前复查槽状态，槽命中时幂等清理残留旧键；槽瞬时不可用或槽有值但读回瞬时
  失败向上抛可重试错误，不写 `needs_reauth`、不清密文，旧键有可用 token 时
  只读回退；写槽失败先成功写旧单键包再清可用槽，读回不一致先回退写新 token
  再清槽。仅注入 `debugConfigs` 时默认内存槽；断开清槽失败抛可重试错误保留
  旧键与槽；删除无 UI 引用的加密包提示。旧 `.db` 无 meta 空间预检保守按远端
  照片总量求和为已知取舍（不拆两步查询）。
- 修订注记（2027-01-01，B1b2 复核二次修复）：写槽失败/读回不一致回退旧单键包
  前先写持久代次标记（`alipan_last_token_legacy_marker`），槽必须写回并读回一致
  才清旧键与标记；读路径见标记优先旧包并回试迁移、不清与槽不一致的旧键，损坏槽
  有旧键时回退修复。退出登录先写 `logging_out` 墓碑并清旧 token 键验证为空，
  再清槽；清槽失败回滚并抛错保留登录态，中途失败墓碑阻止旧键迁移。
- 修订注记（2027-01-01，B1b2 复核三次修复）：token 包增加槽与旧单键包共用的
  单调纪元 `epoch_ms`，写槽同带该纪元；读路径仅旧包纪元严格大于槽纪元（或槽
  损坏/为空）才允许覆盖槽，槽纪元 >= 旧包时槽优先且旧键/标记仅 best-effort
  清理、不回滚；无纪元旧数据按 0 保留 marker 兼容判据；清旧键失败不恢复旧
  marker，回退包 bundle 写失败仍 best-effort 恢复 `markerBefore` 以保住
  `logging_out` 墓碑与无纪元兼容（纪元比较保护更高纪元槽）。

## 决策

### D1 备份格式 = 单个 SQLite 一致性快照 + JSON 清单

- 用 `VACUUM INTO` 生成 `xxjz-YYYYMMDD-HHmmss.db`（一致性、无 WAL 残留、体积紧凑）。
- 同名 `.json` 清单：`schema_version / created_ms / detail_count / amount_sum_cents / app_version`。
- 理由：可被任何 SQLite 工具打开、恢复即覆盖主库、无需 zip/压缩依赖；CSV 只作交换格式。

### D2 备份目录 = 应用外置私有目录

- `<external-files>/备份/`（`getExternalStorageDirectory()`），Android 10+ 免存储权限。
- 用户可通过文件管理器/数据线取走；不申请 `MANAGE_EXTERNAL_STORAGE`（过重且需审核）。
- 恢复前自动写 `xxjz-before-restore-<ts>.db` 安全副本。

### D3 设备端文件选择/保存 = 自写 MethodChannel（SAF）

- `ACTION_OPEN_DOCUMENT` / `ACTION_CREATE_DOCUMENT` 在 `MainActivity.kt` 实现，
  Dart 只拿路径（PICK 时复制到 cache，SAVE 时由 Kotlin 流式写入目标 URI）。
- 理由：避免新增 `file_picker` / `share_plus` 等 pub 依赖；代码量 < 150 行，行为可控。

### D4 阿里云盘客户端放在 Dart 侧，用 `dart:io HttpClient`

- 授权：**应用内 WebView 打开开放平台 `oauth/authorize`**（`redirect_uri=oob` + PKCE S256），
  用户在网页登录/授权后，`AlipanAuthActivity` 从跳转 URL（`?code=…`）或结果页文本自动提取
  `code`，经 MethodChannel 回传并换取 token——**不需要用户复制授权码，也不依赖浏览器回跳**。
- 不发送 `bundle_id` / `source`：Web 类型应用会被平台拒绝（`invalid bundleId`）；如后续注册
  移动应用（bundleId + 签名），可再启用 `ypauth<client_id>` 深链（manifest 已预留 scheme 占位符）。
- `client_secret` 若用户填写则随 token/refresh 请求发送（Web 应用通常需要）。
- 业务接口 `/adrive/v1.0/openFile/*` 与原版一致。
- **不引入 Rust HTTP/TLS 依赖**：`dart:io` 随 SDK 提供，HTTPS 原生可用，支持流式上传下载与超时。
- Rust 侧只负责本地快照/恢复（WP-23b），职责清晰；网络错误在 Dart 层转中文提示。

### D5 凭据存储 = `configs` 表（明文）

- `client_id` / 可选 `client_secret` / access_token / refresh_token / 过期时间 / drive_id / folder_id。
- 已知限制：明文存 SQLite；与「全本地、无账号体系」一致，且原版同样存 SharedPreferences。
  设置页明示「仅保存在本机」。后续若要加固，可换 Android Keystore（需 ADR 增补）。
- 不内置任何 client_secret；用户在设置里填自己的开放平台应用 client_id（PKCE 无需 secret）。
  > 2026-12-04 由 [ADR-0055](ADR-0055-builtin-alipan-credentials.md) 修订：发布包内置
  > 开发者应用凭据（构建期 `local.properties` → resValue），终端用户无需填写。

### D6 自动备份时机 = App 启动 / 回前台检查

- 无 WorkManager（需新依赖）；启动与 `resumed` 时比较 `backup_last_ms` 与间隔，到期即静默备份，
  成功后（若开启）上传云盘并按保留份数清理。
- 云盘上传为「备份成功后的异步步骤」，失败不回滚本地备份。

### D7 新增权限

- `AndroidManifest.xml` 增加 `android.permission.INTERNET`（仅云盘用，断网全功能可用不变）。
- 通知权限不申请（API 33+ 自动记账通知静默，沿用 WP-09 留档）。

## 影响

- 新增 Rust 模块 `xxjz-storage/src/backup.rs`；bridge 增加备份/CSV 函数（~10 个）。
- `MainActivity.kt` 从 5 行扩到 ~150 行（平台通道），不影响 Flutter 插件注册。
- 恢复会重建 `CONN`，恢复后 Dart 需重新拉取所有页面数据（`reload`）。

## 备选

- **Rust + ureq/rustls 做云盘**：违反「禁网络框架」，且 app 体积/交叉编译风险上升。否决。
- **WebDAV 代替阿里云盘**：原版也支持，但用户明确要阿里云盘；且 WebDAV 同样需要网络栈。暂缓（P2）。
- **zip 打包全库 + 附件**：当前无附件存储（图片 P2），单文件足够。否决。
