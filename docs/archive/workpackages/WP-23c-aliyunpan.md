# WP-23c 阿里云盘备份（P1，设备端）

## 前置

- WP-23b 的本地备份（云盘只负责把备份文件传上去 / 拉下来，不重写备份逻辑）。
- **原版 App 就是阿里云盘开放平台客户端**（`reference/jadx/com/alicloud/databox/opensdk/`、
  `setting/backup/BackupLoginActivity.java`），以下协议逐条对照原版实现，不靠猜测：
  - 授权：应用内 WebView 打开
    `https://openapi.alipan.com/oauth/authorize?client_id=…&scope=…&redirect_uri=oob`
    `&response_type=code&code_challenge=…&code_challenge_method=S256`（PKCE，verifier = 30 字节 hex）；
    用户在网页登录/授权后，`AlipanAuthActivity` 从跳转 URL 的 `code` 参数（或结果页文本）自动提取并回传。
    **不发送 `bundle_id`/`source`**（Web 应用会报 `invalid bundleId`）。
  - 换 token：`POST /oauth/access_token` `{client_id, grant_type:"authorization_code", code, code_verifier}`
  - 刷新：`POST /oauth/access_token` `{client_id, grant_type:"refresh_token", refresh_token}`
  - 业务接口：`/adrive/v1.0/openFile/list|create|getUploadUrl|complete|getDownloadUrl|delete|get_by_path`、
    `/adrive/v1.0/user/getDriveInfo`；头 `Authorization: Bearer <token>`、`Content-Type: application/json`
- **不需要用户复制授权码**：登录/授权全程在应用内 WebView，完成后自动提取 code 并回到云盘页。
  manifest 仍保留 `ypauth<client_id>` scheme 占位符（`android/local.properties` 的
  `alipan.auth.scheme`），供将来注册移动应用/一键授权时启用。

## 交付

### 1. 网络实现位置（ADR-0019）

**Dart 侧 `dart:io HttpClient`**（SDK 内置，零新增 pub 依赖、零 Rust 网络依赖）。
`app/lib/src/cloud/alipan.dart`：

```dart
class AlipanClient {
  AlipanClient({required this.clientId, this.clientSecret});
  Future<void> beginAuth();                                  // 申请 redirectUri 并打开（App/浏览器）
  Future<void> exchangeCode(String code);                     // 写 configs
  Future<void> ensureToken();                                 // 过期自动 refresh（并保存轮换后的 refresh_token）
  Future<String> driveId();
  Future<String> ensureFolder(String name);                   // root 下 get_by_path → 不存在则 create
  Future<AlipanUploadResult> uploadFile(String localPath, {required String parentId});
  Future<List<AlipanRemoteFile>> listFiles({required String parentId});
  Future<String> downloadToTmp(String fileId, String tmpPath);
  Future<void> deleteFile(String fileId);
}
```

- 凭据与 token 存 `configs`：`alipan_client_id`、`alipan_client_secret`（可空）、
  `alipan_access_token`、`alipan_refresh_token`、`alipan_expires_ms`、`alipan_drive_id`、`alipan_folder_id`。
- 所有 HTTP 请求 15s 超时；非 2xx 解析 `{code,message}` 抛 `AlipanException`（中文可读提示）。
- 单文件上传（备份库通常 < 20MB）：`create`（`part_info_list:[{part_number:1}]`, size）
  → `PUT upload_url`（二进制 body）→ `complete`。
- **安全**：`client_secret` 与 token 明文存 SQLite，属已知限制（原版同样存 SharedPreferences），
  在 ADR-0019 记录；设置页明示「仅保存在本机」。

### 2. UI `app/lib/src/pages/cloud_backup_page.dart`（备份页内的云盘卡，或独立页）

1. 未配置：说明「需要阿里云盘开放平台应用（client_id）」+ 输入框（client_id / client_secret 可选）
   + 「连接阿里云盘」→ 已装 App 则跳 App 一键授权，否则打开浏览器登录；授权完成自动回跳换 token。
2. 已连接：账号状态（drive_id 尾号）、剩余空间（`getDriveInfo`，失败不阻塞）、
   「立即上传当前备份」、自动上传开关（`alipan_auto`）、保留份数（3/5/10）、
   云端备份列表（名称/大小/时间）+ 行操作「恢复」（下载→本地恢复）/「删除」。
3. 上传成功/失败提示；失败保留本地文件并提示原因（限额/鉴权/网络）。

### 3. 自动上传

- 备份成功后：若 `alipan_auto=1` 且已连接 → 异步上传最新备份；成功后按保留份数删旧（按名称时间排序）。
- 手动「立即备份」也走同一路径（备份 → 可选上传）。
- 不做后台定时任务（无 WorkManager）；时机 = App 启动/回前台时的自动备份（WP-23b）顺带触发。

## 验收

1. `flutter analyze` 0；Rust 侧零改动（不新增依赖）。
2. 凭据缺失时全链路给出可读错误，不崩溃。
3. 用用户提供的 client_id 实测：授权 → 换取 token → 刷新 → 列出/创建「小星记账/备份」目录
   → 上传一个备份 → 云端列表可见 → 下载恢复 → 明细数与金额一致。
4. token 过期（改 `alipan_expires_ms` 为过去）→ 自动刷新成功并落库新 refresh_token。
5. 断网/错误 client_id：页面提示，不产生崩溃日志。

## 依赖用户提供

- `client_id`（必需；同时决定回调 scheme `ypauth<client_id>`，写入
  `android/local.properties` 的 `alipan.auth.scheme` 后重新打包）；
- `client_secret`（仅当开放平台应用类型需要；PKCE 通常不需要）；
- 开放平台已勾选 scope `user:base, file:all:read, file:all:write`；
- 若应用绑定了包名/签名：需要知道绑定的包名（我们为 `com.cxincx.xxjz_flutter`）。
