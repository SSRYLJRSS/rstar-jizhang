# ADR-0023：阿里云盘应用凭据内置（终端用户零配置）

- 状态：接受（2026-11-30）
- 相关：ADR-0019 / WP-23c

## 背景

此前云盘页要求用户填写 `client_id` / `client_secret`。用户明确指出：开放平台应用
由 App 开发者统一申请，凭据应随安装包分发；普通用户既没有能力也不应该知道/填写
这些参数，点「连接」后应当直接进入阿里云盘的登录/授权页。

## 决策

1. `cloud/alipan.dart` 内置 `kAlipanBuiltinClientId` / `kAlipanBuiltinClientSecret`
   （开放平台「R星记账」应用），`configs` 中的同名键仅作开发期覆盖，空时回落到内置值。
2. 云盘页移除 `client_id` / `client_secret` 输入框与校验；未连接状态只显示
   「应用凭据已内置…」提示 + 「连接阿里云盘」按钮。
3. 换 token 方式按凭据类型选择：内置 Web 应用（有 `client_secret`）走**机密客户端**
   授权码流程（authorize 不带 `code_challenge`，token 请求带 `client_secret` +
   `redirect_uri=oob`）；仅当 configs 覆盖为「无 secret 的公开客户端」时才启用
   PKCE（每次连接生成新 verifier）。此前对 Web 应用强行带 PKCE，服务端会返回
   `invalid s256 code_verifier (InvalidCode)`（实测）。
4. 每次连接先丢弃上次残留的待交换授权码，避免旧 code 被重复使用；授权完成后由
   WebView 自动回传 code 并换 token，用户不做任何复制粘贴。
5. 凭据只出现在源码与本机 configs：日志只记录长度/模式，禁止写入文档、截图、
   备份或提交信息；换应用时只改这两处常量。

## 影响

- 终端用户体验 = 点连接 → 阿里云盘登录/授权页 → 允许 → 自动返回并显示「已连接」。
- `client_secret` 随 APK 分发，可被反编译提取——这是桌面/移动 OAuth 客户端的固有限制；
  如需吊销，在开放平台重置应用密钥后发版。
- 开发期仍可通过 configs 覆盖凭据做联调（覆盖为空 secret 时自动回落 PKCE），
  不影响内置默认路径。
