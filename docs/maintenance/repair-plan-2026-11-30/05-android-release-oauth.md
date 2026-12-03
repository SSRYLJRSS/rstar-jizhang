# 修复包 05：Android 发布与 OAuth 安全

> 执行卡：RP-41、RP-42。
> 本包不修改账目业务语义，可优先止血。

---

## RP-41：release ABI、签名与版本门禁（A4/A5，P0）

### 目标

每个打入 APK 的 ABI 都有匹配的 Flutter/Rust 原生库；release 不再使用 debug 签名；版本号可递增且构建缺参数时明确失败。

### 先写构建检查

1. 解包 release APK，列出 `lib/<abi>/`。
2. 当前只允许 `arm64-v8a`、`x86_64`，每个目录必须同时存在 `libflutter.so` 与 `librstar_bridge.so`。
3. 若出现 `armeabi-v7a` 或其他 ABI，构建检查失败，不允许只删报错日志。
4. release 签名不得等于 debug 签名；用 apksigner 打印证书摘要对比。
5. versionCode 必须大于上一发布版，versionName 与发布参数一致。
6. 在 arm64 真机启动并打开首页；如保留 x86_64，在模拟器完成同样验证。

### 推荐修改

- 在 `app/android/app/build.gradle.kts` 的 `ndk.abiFilters` 中只保留 Rust 实际构建的两种 ABI；若产品必须支持 v7a，则反向选择“新增 Rust v7a 构建”并另开任务，不得只改 Gradle。
- release signing 从 `local.properties` / CI 注入 storeFile、keyAlias、storePassword、keyPassword。缺少 release 签名参数时 `throw GradleException`，不要回落 debug。
- debug 可以继续使用 debug signing，两个 buildType 分开。
- versionCode/versionName 通过 CI 的 `--build-number` / `--build-name` 或受控 Gradle properties 注入；禁止密码和 keystore 入库。
- 本地非发布构建可保留显式 development 配置，但最终 release 门禁不能默认 versionCode=1。

### 允许修改

- `app/android/app/build.gradle.kts`
- `app/android/local.properties.example`（只放键名，不放秘密）
- 发布文档/CI 模板（如仓库已有）
- 构建验证脚本仅放在项目既有工具链位置，不引新语言/依赖

### 禁止事项 / 停止条件

- 禁止把 release 密码写进 Gradle、文档、命令记录或 Git。
- 禁止为了出包而删除 `librstar_bridge.so` 检查。
- 禁止声称 x86_64 已验证但未实际启动。
- 若维护者要求 v7a，当前卡停止并转为“新增第三套 Rust ABI”任务。

### 完成标准

APK 内容检查、签名检查、版本检查、arm64 真机启动全部留证据；release 无 debug 证书；全新安装与覆盖升级各测一次。

---

## RP-42：OAuth 回调防注入、日志脱敏与 singleTask 可靠性（N10，P0）

### 已确认问题

1. `AlipanAuthActivity` 用 `Log.i` 记录完整跳转 URL；若 URL 带 `code`，授权码会进入系统日志。
2. JS 兜底日志还输出返回值前缀，可能包含页面敏感信息。
3. `handleUri` 不校验 scheme/host/path，任何带 `code` 或 `error` 的 URI 都可结束授权。
4. authorize 请求没有 state，回调与本次授权会话没有绑定，也没有防重放。
5. Activity 是 `singleTask`，但只处理 `onCreate`，已存在实例收到 deep link 时没有 `onNewIntent` 处理。

### 先写失败测试

| 场景 | 期望 |
|---|---|
| `https://untrusted.example/?code=attacker` | 不接受、不结束授权 |
| 正确 callback 但 state 错误/为空（深链流程） | 拒绝 |
| 正确 code + state 重放第二次 | 拒绝或幂等返回原结果，不换两次 token |
| 授权 URL / callback URL 进入日志 | 日志中不得出现 code、token、secret、verifier |
| Activity 已在后台/栈顶，二次 deep link | `onNewIntent` 能处理且只处理一次 |
| 正常 OAuth 页面内多次跳转 | 不误拦截无 code 的普通页面 |
| OOB 结果页只显示 code | 仅在官方认可的当前会话与主机约束下接受 |

### 修复要求

#### A. 立即日志止血

- 不记录完整 URL；如诊断确需保留，只记录固定事件名与经过严格白名单的 host/path，不记录 query/fragment。
- 删除 JS 原始返回内容日志，只保留是否识别成功与长度。
- 全局检查 `code/token/secret/verifier` 日志；测试使用假的敏感串并断言日志不含它。

#### B. 会话绑定

- 每次授权生成独立、加密随机的 `state`，随 authorize 发送并只保存为一次性会话数据。
- 深链回调必须校验 scheme、必要 host/path 与 state，成功后立刻失效，禁止重放。
- 内置机密客户端流程即使没有 PKCE，也必须有 state；公开客户端继续 PKCE + state。
- OOB 结果页若官方不返回 state，不得简单跳过安全校验：必须证明“当前活跃 WebView + 官方结果主机 + 本次未消费会话”的绑定，并把该例外写入 ADR；无法满足就停止自动提取，改为安全的人工流程。
- 不把内置 client secret 当移动应用机密。ADR-0023 已承认可提取，本卡不声称通过混淆/挪位置解决。

#### C. Android 生命周期

- 实现 `onNewIntent`，更新 intent 并走同一套校验/消费逻辑。
- native→Dart 的回调载荷增加 state/会话 id；Dart `exchangeCode` 前再次校验一次性会话。
- Activity 销毁、超时、用户取消、进程冷启动都要有明确清理路径；过期会话不能接受。
- 保持 Manifest exported 仅在 deep link 必需范围内，不额外扩大 exported 组件。

### 允许修改

- `app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/AlipanAuthActivity.kt`
- `MainActivity.kt` 的授权回调载荷
- `app/lib/src/platform/channel.dart`
- `app/lib/src/cloud/alipan.dart` 的授权会话部分
- `AndroidManifest.xml` 仅在校验方式确需调整时
- 对应单元/仪器测试与 ADR 增补

### 锁定文件

上述 OAuth 文件。RP-13 可随后复用网络层，但不得并行重写授权流程。

### 禁止事项 / 停止条件

- 禁止只把 `Log.i` 改成 `Log.d` 就算脱敏。
- 禁止接受任意 host 的 code 以“兼容更多回跳”。
- 禁止在文档/测试快照写真实授权码、token 或内置密钥。
- 不清楚官方 OOB state 行为时先查证/实测，不得猜测回调契约。
- 若开放平台不支持 state，必须停下提交替代绑定方案，不得静默移除校验。

### 完成标准

伪造/重放/错误 state 均拒绝；日志脱敏测试通过；冷启动、热启动、singleTask 回调成功；真实授权→上传→断开→重连全流程通过。
