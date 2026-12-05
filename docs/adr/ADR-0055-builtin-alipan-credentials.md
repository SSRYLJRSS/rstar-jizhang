# ADR-0055：内置阿里云盘应用凭据

- 状态：已批准（2026-12-04）
- 相关：ADR-0019
- 实施：`app/android/app/build.gradle.kts`、`MainActivity.kt`、
  `platform/channel.dart`、`cloud/alipan.dart`

## 背景

ADR-0019 D5 原决定「不内置 client_secret，用户填自己的开放平台 client_id」。
但产品要求云备份开箱即用：普通用户不应理解开放平台、申请应用或粘贴凭据。
因此需要把开发者应用身份随 APK 一起分发，同时保证仓库不出现真实 secret。

## 决策

1. **构建期注入**：Gradle 从 `app/android/local.properties`（已 gitignore）或
   同名环境变量读取 `alipan.client.id` / `alipan.client.secret`，写入
   `resValue("string", …)`；CI 仍可用
   `--dart-define=ALIPAN_CLIENT_ID/SECRET` 覆盖。
2. **运行期读取**：`MainActivity` 的 `alipanCredentials` 通道返回两项 resValue；
   `Alipan.clientId/clientSecret` 的优先级为
   `configs` 开发覆盖 → dart-define → resValue。两项都为空时
   `configured()` 为 false，云盘页明确提示未配置，不展示假连接入口。
3. **仓库纪律**：真实凭据不进入源码、文档、测试或提交；轮换只需改
   `local.properties` 并重新打包。
4. **风险接受**：内置 secret 可从 APK 提取，但它是「应用身份」而非用户凭据；
   OAuth 的 access/refresh token 仍按 ADR-0019 D5 只存本机 configs。
   开放平台若判定泄漏，应在控制台轮换后重新发版。

## 影响

- 换开放平台账号只改 `local.properties`，无需改代码。
- 不新增数据库表/字段；备份包不含凭据。
- 缺失凭据的构建仍可安装、可本地记账，只是云盘页提示未配置。

## 备选与否决理由

- 「让用户自己申请 client_id」：违背开箱即用，否决。
- 「服务端代理 OAuth」：需要常驻后端与额外成本，本版本不引入，否决。
