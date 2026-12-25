# Rstar 官方规则 Feed v1

本目录由 `scripts/build-rules-feed.py` 从 `rules-source/official-v1.json` 确定性生成；**禁止手改**。

## 文件

- `official.json`：官方规则包（`id: rstar.official`，schema 1 / minEngine 1），严格 JSON，≤ 1 MiB。
- `official.sha256`：`<sha256>  official.json` 人工/CI 校验和（**不是签名**）。
- `official.check.json`：仅含 `id` 与 `version` 的检查摘要（≤ 64 KiB）。
- `CHANGELOG.md` / `README.md`：发布说明与本文件。
- `release-assets.sha256`：上述 5 个 Release 资产（同名逐字节一致）的本地校验清单。

## 拉取链（固定顺序）

1. https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json
2. https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json
3. https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json
4. https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json

App 每次按顺序逐一尝试全部地址（首条成功不提前停止，以发现缓存旧版本/同版本分叉），逐条做严格 v1 校验与 SHA-256 校验，取最高合法版本；同版本不同 SHA-256 判 `official_mirror_inconsistent`；全部合法候选都低于本地版本时按成功 `up_to_date` 处理并保留 last-good，不降级。失败保留本地 last-good 并按退避重试；镜像可能缓存约 12h，不承诺即时生效。

## 请求与隐私

- 仅 `GET` HTTPS；应用显式请求头仅 `User-Agent: Rstar-Android (SSRYLJRSS/rstar-jizhang)` 与 `Accept: application/json`（不带 App 版本、设备/安装 ID、账户、Cookie、Authorization、Referer 或条件请求头）。
- 第三方 CDN/代理可见 IP 地址、请求时间与该固定 UA；规则检查不会读取账单、账户或截图，也不会把这些内容发送给上述服务。
- 自动检查约每 24 小时一次（前台启动/恢复触发 + 手动检查）；用户可关闭自动更新、关闭联网总开关或撤回规则联网同意。
- `official.sha256` 仅校验和不是签名；目标为发布版不保留整版内置规则作为兜底（当前 77-C 待 owner 确认后执行；排除清单与第三类去向以审计结果/owner 确认为准）。
- 同一批 5 个文件同时发布到默认分支 `rules-feed/v1/**` 与 `rules-feed-v1` Release 资产，内容逐字节一致。
