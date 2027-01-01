# 发布、更新与隐私

本页说明规则包 schema 2 的版本与更新协议、隐私要求；规范正文见
[rule-pack-v2.md](../../../docs/rules/v2/rule-pack-v2.md)。Skill 自身的打包与分发属于维护者流程，见
[docs/maintenance/rule-skill-dev.md](https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/maintenance/rule-skill-dev.md)。

## 规则包身份与版本

- 规则包 `id` 是公共身份（`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`），更新过程中必须保持不变；订阅 wrapper 的
  文件名使用 `sha256(utf8(id))`，`id` 变化等同于另一个规则包。
- 包内 `version` 是非负 32 位整数（0..4294967295）。发布新内容时提高 `version`（例如 1 → 2 → 3），不要
  复用已发布的版本号；更新要求**新 `version` 严格大于本地 `version`**，否则报 `version_not_advanced`。
- 规则包只支持当前冻结的 schema 2。旧版 `schema: 1` 导入会报 `unsupported_schema`，不提供兼容迁移；
  旧 wrapper 原文件只读保留、不进入有效规则目录，同 `id` 重导合法 v2 包会原子替换。

## 更新地址与检查协议

- 链接订阅的更新基准永远是本地 wrapper 的 `sourceUrl`（不会把包内 `updateUrl` 落盘为基准）。
- 文件订阅首次导入时，由用户确认包内 `updateUrl` 并把 `updateBaseUrl` 固化到本地；之后的检查与全量
  拉取只使用该锚点。
- `updateUrl` / `checkUpdateUrl` / `supportUri` 只做字符串长度 1..2048、控制字符与首尾 ASCII 空白检查；
  协议/host 语义在更新流程判定。
- `checkUpdateUrl` 只允许相对当前基准解析后仍是**同 host 的 `https`** 地址（缺省端口/443 归一）；绝对 URL、
  协议相对 `//host`、跨 host 或异协议都视为无效（内部稳定码 `invalid_update_url`，不发起请求），跳过检查
  直接回退全量检查。没有可用更新地址时 UI 不显示“检查更新”，不写占位或假按钮。
- 检查响应 ≤64 KiB，按严格 UTF-8/严格 JSON 解析；顶层必须是对象且**恰有两个键**：`id`（字符串 1..128、
  非空、无控制字符）与 `version`（非负 i64 整数）。重复键、指数、未知键、缺键/多键、超限或任何不合法都
  视为无效响应（返回 null，上层回退全量检查）。
- 判定流程：
  1. 检查响应合法且 `id` 与本地一致、`version <= 本地 version` → 显示“已是最新”。
  2. `version > 本地 version` → 全量拉取，按冻结规范完整校验。
  3. 全量校验要求 `id == 本地 id`（否则 `id_mismatch` 不写入）且 `version` 严格大于本地（否则
     `version_not_advanced`）；失败保留旧包与旧锚点，只有全量失败才向用户报错。
  4. 重复导入同一 `id` 时也要求新 `version` 严格大于本地版本；用户取消不改任何文件；不按 URL 去重。
- 更新落盘：保留 wrapper 的 `enabled` / `displayName` / `sourceUrl` / `sourceKind` / `importedAtMs` /
  `sourceFileName`；按来源维护 `updateBaseUrl`；原子替换 `pack` / `version` / `updatedAtMs` / `packSha256`
  并刷新缓存/快照；已有覆盖保留（消失的 scene 成为 orphan）。不自动后台重试或轮询。

## 隐私与备份提醒

- 日志、错误与界面文案只显示脱敏 URL（scheme + host + path，隐藏 query/fragment，疑似 token 段打码），
  不写完整 URL、token 或页面原文；验证器/工具错误只包含稳定错误码、字段路径和简短 detail。
- 明文备份包含规则覆盖、订阅以及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；备份
  不携带 token，但必须向用户明确隐私提醒。自动本地备份在无口令时跳过本轮，不生成明文备份。
- 手选版本组 `[version:<app_key>]` 段：旧版本读取器会告警忽略，旧版写方重建时可能丢弃该段；升级前建议
  备份覆盖文件。`.rstar` v3/v4 原样拷贝覆盖文件，旧备份无该段等同自动选择。
- 规则包与 fixture 脱敏、不含个人隐私，域名用 `*.example.invalid`；真机采集走 R星 App 开发者通道本机
  进行，仅在用户明确同意后执行一次本机只读 adb 端口转发、只在本机处理，不上传不收集，不要把真实账单、
  截图、订单号、商户、账户、令牌或本机绝对路径写进规则、文档、提交或对话。

## 自己导入、文件分享与订阅源分享

- **自己导入**：打开 R星记账 → 自动记账 → 规则管理 → 规则订阅 → `+` → **从本地文件导入**，选择
  生成的 `pack.v2.json`。
- **发文件分享**：把 `pack.v2.json` 直接发给别人，对方同样用「从本地文件导入」；分享前确认文件中
  只有脱敏后的规则与示例，不含个人隐私。
- **订阅源分享**：把 JSON 上传到公开 HTTPS 直链（如 GitHub Raw 或静态托管），对方选「**从链接导入**」
  填 `https://...` 订阅源地址；后续更新保持 `id` 不变并递增 `version`。

## 发布说明（面向普通用户的可读要点）

- “规则包采用更严格的 v2 格式校验：旧版规则包请按当前规范重新导出后再导入，旧格式不会被迁移。”
- “更新规则包时请保持规则包 id 不变并提高版本号；更新失败会保留原规则包。”
- “开启忽略版本时会暂时不考虑规则中的版本限制；未知应用版本只匹配不带版本限制的通用规则。”
- “使用明文备份时请注意：备份文件里包含规则、订阅和更新地址，任何拿到文件的人都能读到；请妥善保管。”
- “规则作者请在本机通过 R星 App 开发者通道采集自己手机上的真实 App（仅在用户明确同意后执行一次本机只读
  adb 端口转发；本机处理、不收集不上传），采完删除 work/raw/ 原始临时文件；分享规则前确认文件已脱敏、
  不含个人隐私。”
