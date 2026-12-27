# ADR-0025：阿里云盘 OAuth 回调绑定与日志脱敏

- 状态：接受（2026-11-30）
- 相关：ADR-0019 D4/D7、ADR-0023、RP-42

## 背景

旧实现存在四个安全缺陷：

1. `AlipanAuthActivity` 用 `Log.i` 记录完整 WebView URL，可能把 `code` 写进系统日志；
   JS 兜底还打印返回值前缀。
2. `handleUri` 不校验 scheme/host/path，任意带 `code`/`error` 的 URI 都能结束授权。
3. authorize 请求没有 `state`，回调与授权会话没有绑定，可被伪造或重放。
4. Activity 为 `singleTask`，却只处理 `onCreate`，热启动深链丢失。

## 决策

1. **一次性 state**：`AlipanClient.beginAuth()` 每次生成 24 字节加密随机 `state`
   （hex），随 authorize 发送并只保存一次；`exchangeCode` 校验后立即清除。
   state 不匹配、为空或已使用一律拒绝。
2. **回调校验**：
   - deep link（`ACTION_VIEW`）：scheme 必须等于 manifest 使用的
     `ypauth<client_id>`（通过 `resValue` 注入 `R.string.alipan_auth_scheme`），
     且 `state` 必须匹配；否则丢弃。
   - WebView 内跳转：只信任 `alipan.com` / `alipan.com.cn` 及其子域；若页面带
     `state` 同样必须匹配。
3. **OOB 例外（设计门结论）**：阿里云盘官方 `redirect_uri=oob` 结果页不一定回传
   `state`。该路径的绑定条件是：① 当前 WebView 页面主机仍属于官方域；
   ② Activity 由本次 `startAlipanAuth` 启动且 `expected_state` 未消费；
   ③ 同一 Activity 实例只允许完成一次授权。无法满足时停止自动提取、不做猜测。
4. **生命周期**：实现 `onNewIntent`，复用同一校验/消费逻辑；`expected_state`
   同时写入 `SharedPreferences`，供进程冷启动后的深链校验。Activity 销毁、
   超时或用户取消后，过期会话的 state 不再被接受。
5. **日志脱敏**：只记录固定事件名、布尔结果与 code 长度；不记录 URL、query、
   fragment、code、token、secret、verifier。JS 日志只保留“是否识别成功 + 长度”。
6. **载荷**：native→Dart 回调携带 `state`；Dart 在 `exchangeCode` 前再次校验，
   不依赖单一层。

## 影响

- 正常授权流程对用户无感；异常/伪造回调不会结束授权或换取 token。
- 页面若迁移到非 `alipan.com` 域名，需要同步更新 `isTrustedHost` 白名单。
- 内置 `client_secret` 仍可被提取（ADR-0023 已承认），本 ADR 不声称通过混淆解决。
