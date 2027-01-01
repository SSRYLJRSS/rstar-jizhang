# ADR-0070：备份密码持久化（Android Keystore + 自动备份加密）

- 状态：已批准（实现已落地；真机 Keystore 失效路径待授权验收）
- 相关：ADR-0019（备份/云盘架构）、ADR-0040（`.rstar` WinZip AES-256）、
  ADR-0050（可选加密 / v2 明文）、ADR-0068（云照片同步）
- 实施：`app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/BackupPasswordStore.kt`、
  `app/lib/src/platform/channel.dart`、`app/lib/src/cloud/backup_password_store.dart`、
  `app/lib/src/backup_service.dart`、备份/云盘页面；不改 bridge/FRB/DTO
- 修订注记（2027-01-01，B1b2）：`SecureSecretStore` 扩展为多槽
  （`backup_password` / `alipan_token` / `webdav_cred`），各槽独立 prefs 与
  Keystore alias；仅密钥缺失/AEAD 校验失败/永久失效清该槽并返回
  `keystore_invalid`，瞬时异常保留密文返回 `unavailable`，未知槽返回
  `unknown_slot`；旧 `BackupPasswordStore` 委托 `backup_password` 槽兼容旧通道。
  阿里云盘 token 两阶段迁移与写槽失败回退旧键、断开仅清 `alipan_token` 槽；
  无密码时统一上传管线按明文 `.rstar` 上传而非跳过，旧「包含加密备份包」开关与
  旧分池提示不再有 UI 入口但保留配置键与参数兼容；备份/上传/写盘前增加空间预检。
  真机 Keystore 各槽隔离与失效路径仍待授权验收。
- 修订注记（2027-01-01，B1b2 复核修复）：Dart 侧槽瞬时 `unavailable` / 有值但
  读取瞬时失败一律按可重试错误，不视作未登录、不写 `needs_reauth`、不清槽密文；
  写槽失败或读回不一致先落旧单键包保护新 token，且仅在槽子系统可用时清旧槽。
  原生显式 `clear`（用户退出或确认失效）即使删除 alias 失败仍清 prefs，保留
  “明确清除不因瞬时异常留下可读密文”的语义；Dart 退出路径仅在 `clear` 成功时
  清旧键，失败抛可重试错误允许重试。
- 修订注记（2027-01-01，B1b2 复核二次修复）：旧单键包回退前先持久化代次
  标记（`alipan_last_token_legacy_marker`，随 `alipan_last_*` 前缀备份排除），
  仅在槽写回且读回与旧包一致后才清旧键与标记；读路径遇较新标记优先旧包并
  回试覆写槽，槽值与旧包不一致时不先删旧键，槽包损坏有旧键时回退修复；
  清槽辅助检查 `clear` 返回 bool，失败保留旧包与标记。断开先写退出中墓碑并
  清空/验证旧 token 键后才清槽，清槽失败回滚旧键与标记保留登录态；中途失败
  墓碑阻止旧键迁移回槽。
- 修订注记（2027-01-01，B1b2 复核三次修复）：槽与旧单键 token 包共用单调纪元
  `epoch_ms`（毫秒时间戳，同毫秒递增），写槽也携带；读路径只在旧包纪元严格
  大于槽纪元或槽损坏/为空时覆盖槽，槽纪元 >= 旧包时槽优先、旧键与标记仅
  best-effort 清理且不回滚旧 marker；无纪元旧数据按 0 兼容旧 marker 判据；
  清槽辅助仍检查 `clear` bool；清旧键失败不恢复旧 marker，回退包 bundle 写
  失败则 best-effort 恢复 `markerBefore` 保住墓碑与无纪元兼容。

## 背景

owner 在 2026-12-12 明确：

1. 备份密码要**存在手机里、可查看**（不是每次备份都重输，也不是只存在页面会话里）；
2. **自动备份也要加密**（后台无法弹窗，因此必须能取到已保存的密码）；
3. 不能新增依赖（AGENTS 禁止新的 pub/Rust 依赖；Android 侧也不引入
   `androidx.security:security-crypto`）；
4. 必须在 UI 明示：清除应用数据/卸载前先抄下密码，忘记无法找回；旧的无密码包仍可恢复。

此前只支持手动「立即备份」时输入密码，密码不保存；自动备份固定 v2 明文包。
「包含加密备份包」因此在常规路径没有加密包可传。

## 决策

### 1. 存储

- 用框架 `AndroidKeyStore` 生成**不可导出**的 AES-256-GCM 密钥：
  - `KeyGenParameterSpec.Builder(alias, PURPOSE_ENCRYPT | PURPOSE_DECRYPT)`
  - `.setBlockModes(BLOCK_MODE_GCM)`
  - `.setEncryptionPaddings(ENCRYPTION_PADDING_NONE)`
  - `.setKeySize(256)`
  - `.setRandomizedEncryptionRequired(true)`
  - `.setUserAuthenticationRequired(false)`（后台自动备份必须能解密；不要求生物识别）
- 密码用该密钥加密后，把 **ciphertext + IV**（Base64）写入
  `SharedPreferences("rstar_backup_password")`；键 `ciphertext` / `iv` / `version`。
- **不写** `configs`/SQLite/云端；不随 `.db`/`.rstar` 导出。
- 清除密码：删除 prefs 条目并删除 Keystore 别名。
- 密钥失效（`KeyPermanentlyInvalidatedException`/缺失）：清 prefs、返回明确错误；
  UI 提示重新设置，自动备份暂停，**不降级明文**。
- 系统自动备份可能把密文带到新机而 Keystore 密钥不会过去：解密失败按「密码不可用」
  处理，不生成明文替代品。

### 2. 交互

- 备份页「备份密码」行：设置 / 查看（显示明文 + 复制）/ 清除。
- 首次设置必须勾选「我已抄下密码；忘记无法找回；清除应用数据或卸载前必须先抄下」，
  未勾选不能保存。
- 查看不设生物识别门（owner 要求可查看；认证会破坏后台自动备份）。
- 清除确认：「清除后自动备份回到未加密包；已生成的加密备份仍需要原密码」。
- 修改密码只影响之后生成的包；旧包仍用旧密码。

### 3. 自动备份与云上传

- `maybeAutoBackup`：有密码 → 取密码 → `createRstarNow(password:)` 生成 v1 AES-256 `.rstar`
  （格式不变）；无密码 → 现有 v2 明文。
- 取不到密码/Keystore 失效 → 不生成明文、不静默成功；写 `backup_last_error` 并跳过本轮。
- 「包含加密备份包」只上传 `encrypted == true` 的 `.rstar`；无密码时跳过并在 UI 明示。
- 云上传/恢复的容器格式、后端接口、目录布局不变。

### 4. 恢复兼容

- v1 加密包、v2 明文包、旧 `.db` 的恢复路径不变；是否弹密码仍由包自身决定。
- 换机后 Keystore 密钥不存在：用户必须手动输入密码；UI 明示「密码只保存在原手机」。
- 忘记密码：无法找回；不提供后门、不内置默认口令、不派生。

## 影响

- 新增原生 `BackupPasswordStore` 与四个 MethodChannel 方法
  （`backupPasswordStatus` / `setBackupPassword` / `getBackupPassword` / `clearBackupPassword`），
  Dart 侧 `BackupPasswordStore` 包装（测试可注入 fake）。
- **不改** bridge 签名/DTO、schema、CSV、`.rstar` 格式、包名、JNI 符号；不需要 FRB/jniLibs 重生成。
- 有密码时自动备份产物从明文变为加密；「包含加密备份包」不再空操作。
- 文案新增硬提示；测试覆盖设置/查看/清除/失效、自动加密、清除回明文、换机手动密码。
- 安全边界：密码可被拿到解锁手机的人查看；这是 owner 的明确取舍，不宣称防取证。
  密码不写日志/异常；只在查看弹窗与自动备份调用瞬间存在于内存。

## 备选与否决理由

- `androidx.security:security-crypto`：新增依赖，违反 AGENTS，否决。
- 密码明文存 `configs`：随备份导出、无设备绑定，否决。
- 仅页面会话密码：owner 已否决；自动备份无法加密，「包含加密包」空操作。
- 内置/固定/派生口令：等于假加密，违反 ADR-0040，否决。
- 要求生物识别才能查看/解密：后台自动备份无法运行，owner 也未要求，否决。

## 待办（真机验收，未在本轮核到）

- 真机验证 Keystore 失效路径（换锁屏/恢复出厂/系统升级）与提示。
- 检查系统自动备份是否带走 `rstar_backup_password` prefs（未逐机型验证）。
- 确认 `7z`/系统工具能验证自动生成的加密包为 AES-256。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（无已存口令云上传须一次性明文确认并持久化 `cloud_plain_upload_ack`；口令读取失败直接失败、不降明文；云端新包 `external_sync` 配对见 ADR-0112）。
