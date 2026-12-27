# 发布、更新与分发

本页说明规则包 v1 的版本与更新协议、隐私要求，以及 Skill 打包 / 分发注意事项。规范正文见
[rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md) §6 与附录 A；工具用法见
[authoring-tutorial.md](authoring-tutorial.md)。

## 规则包身份与版本

- 规则包 `id` 是公共身份（`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`），更新过程中必须保持不变；订阅 wrapper 的
  文件名使用 `sha256(utf8(id))`，`id` 变化等同于另一个规则包。
- 包内 `version` 是非负 32 位整数（0..4294967295）。发布新内容时提高 `version`（例如 1 → 2 → 3），不要
  复用已发布的版本号；更新要求**新 `version` 严格大于本地 `version`**，否则报 `version_not_advanced`。
- 预发布旧格式包不兼容：此前与当前冻结规范不一致的 v1 包（旧字段、宽松 JSON5、未声明内置 scene 等）
  需按冻结规范重新导出后再导入；正式版未发布过旧格式规则包，不提供旧格式兼容迁移。旧 wrapper 原文件
  只读保留、不进入有效规则目录，同 `id` 重导合法包会原子替换。

## 更新地址与检查协议

- 链接订阅的更新基准永远是本地 wrapper 的 `sourceUrl`（不会把包内 `updateUrl` 落盘为基准）。
- 文件订阅首次导入时，由用户确认包内 `updateUrl` 并把 `updateBaseUrl` 固化到本地；之后的检查与全量
  拉取只使用该锚点。
- `updateUrl` / `checkUpdateUrl` / `supportUri` 只做字符串长度 1..2048、控制字符与首尾 ASCII 空白检查；
  协议/host 语义在更新流程判定。
- `checkUpdateUrl` 只允许相对当前基准解析后仍是**同 host 的 `https`** 地址（缺省端口/443 归一）；绝对 URL、
  协议相对 `//host`、跨 host 或异协议都视为无效（内部稳定码 `invalid_update_url`，不发起请求），跳过检查
  直接回退全量检查。没有可用更新地址时 UI 不显示“检查更新”，不写占位或假按钮。
- 检查响应 ≤64 KiB，按严格 UTF-8（允许单个开头 BOM）/字符串感知 JSON5 探针/严格 JSON 解析；顶层必须是
  对象且**恰有两个键**：`id`（字符串 1..128、非空、无控制字符）与 `version`（非负 i64 整数）。重复键、
  指数、未知键、缺键/多键、超限或任何不合法都视为无效响应（返回 null，上层回退全量检查）。
- 判定流程：
  1. 检查响应合法且 `id` 与本地一致、`version <= 本地 version` → 显示“已是最新”。
  2. `version > 本地 version` → 全量拉取，按规范 §2/§3 完整校验。
  3. 全量校验要求 `id == 本地 id`（否则 `id_mismatch` 不写入）且 `version` 严格大于本地（否则
     `version_not_advanced`）；失败保留旧包与旧锚点，只有全量失败才向用户报错。
  4. 重复导入同一 `id` 时也要求新 `version` 严格大于本地版本；用户取消不改任何文件；不按 URL 去重。
- 更新落盘：保留 wrapper 的 `enabled` / `displayName` / `sourceUrl` / `sourceKind` / `importedAtMs` /
  `sourceFileName`；按来源维护 `updateBaseUrl`；原子替换 `pack` / `version` / `updatedAtMs` / `packSha256`
  并刷新缓存/快照；已有覆盖保留（消失的 scene 成为 orphan）。不自动后台重试或轮询。

## 隐私与备份提醒

- 日志、错误与界面文案只显示脱敏 URL（scheme + host + path，隐藏 query/fragment，疑似 token 段打码），
  不写完整 URL、token 或页面原文；验证器/工具错误只包含稳定错误码、字段路径和简短 detail。
- v4 明文备份包含规则覆盖、订阅以及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；备份
  不携带 token，但必须向用户明确隐私提醒。自动本地备份在无口令时跳过本轮，不生成明文 v4。
- 手选版本组 `[version:<app_key>]` 段：旧版本读取器会告警忽略，旧版写方重建时可能丢弃该段（降级旧版后
  手选可能丢失并回到自动选择）；升级前建议备份覆盖文件。`.rstar` v3/v4 原样拷贝覆盖文件，旧备份无该段
  等同自动选择。
- 规则包与 fixture 只使用合成数据与 `*.example.invalid` 域名；不要把真实账单、截图、订单号、商户、账户、
  令牌或本机绝对路径写进规则、文档、提交或对话。

## Skill 打包与分发

- 仓库源：`skills/rstar-rule-author/`（源 Skill 说明、`VERSION`、`references/`、`templates/`、`scripts/`）；
  规范、示例与测试向量的唯一源在 `docs/rules/`，仓库 Skill 源中不提交它们的副本。
- 打包（仓库根执行，零依赖、不联网）：

  ```sh
  python scripts/package_rule_skill.py
  # 默认按 VERSION 输出 dist/rstar-rule-author-skill-<version>.zip；可用 --out 指定
  ```

  产物顶层固定 `rstar-rule-author/`；`references/rule-pack-v1.md` 与 `.sha256` 逐字节复制且无头注；
  `examples/`、`test-vectors/`、`scripts/`、`templates/`、`references/`（含教程、`SOURCES.md`）、`SKILL.md`
  （由仓库源 Skill 说明输出；仅把 `../../docs/rules/` 链接改为包内本地相对链接）、`VERSION`、`LICENSE`、`README.md`、`QUICKSTART.md`
  （快速上手页）、`SHA256SUMS` 一并入包。打包前会校验
  规范 md 的 SHA-256 与 sha 文件一致；`dist/` 已在忽略列表，不提交 zip。
- 安装：解压 zip，把 `rstar-rule-author/` 目录整体复制到 agent harness 的 skills 目录即可；也可直接运行
  解压目录内 `scripts/self_test.py --root <解压目录>/rstar-rule-author` 复核。
- 仓库门禁：`bash scripts/check-rule-skill.sh` 会静态检查 `skills/**/*.md` 相对链接、打包到临时目录并解压，
  断言确定性、zip 顶层、规范 md 与 sha 文件字节一致（`cmp`）、`SHA256SUMS` 全部匹配、包内 md 链接存在、
  `LICENSE`/`QUICKSTART.md` 与仓库一致，并运行解压包内自测与 SkillHub 变体校验；`bash scripts/gate.sh`
  已包含该步骤。
- 对外分发（GitHub Release 资产、博客附件、群文件等）必须先获得仓库 owner 的明确请求；默认只在仓库内
  与本地验证，不自动发布、不推送 zip 到第三方服务。

## 发布说明（面向普通用户的可读要点）

- “规则包 v1 采用更严格的格式校验：如果之前从开发/测试版本导出过规则包，请按最新规范重新导出后再导入；
  旧格式不是正式发布格式，不会被迁移。”
- “更新规则包时请保持规则包 id 不变并提高版本号；更新失败会保留原规则包。”
- “开启忽略版本时会暂时不考虑规则中的版本限制；手动选择版本规则组会始终使用该组规则。未知应用版本只
  匹配通用规则。”
- “使用明文备份（v4）时请注意：备份文件里包含规则、订阅和更新地址，任何拿到文件的人都能读到；请妥善
  保管备份文件，不要分享给他人。”
- “测试规则作者请只使用测试设备和合成数据，并在取证后删除临时文件。”
