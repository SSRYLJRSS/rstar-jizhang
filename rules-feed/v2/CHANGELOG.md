# Official Rules Feed Changelog

## 4 — 2026-12-29
- 2.0 收尾配套刷新版（schema 2，minEngine 2，version 4）：规则条数与内容与 v3 完全一致，仍为 10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1，仅刷新版本号。
- 经全部本地门禁与覆盖审计：`bash scripts/check-rules-feed.sh`、`bash scripts/gate.sh` 全绿，38/38 基准表达力三方审计与 191/191 合成黄金回放保持通过（用例均为合成数据，覆盖面有限，不代表所有真实页面）。
- 体积与形状：规则包 304,862 bytes（< 300 KiB），`official.check.json` 仅含 `{id, version: 4}`。
- 边界不变：schema 2 / minEngine 2 与 v1 冻结文件不动；四镜像链顺序固定（jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy），应用仅发 GET 并固定 User-Agent 与 Accept；未创建 GitHub Release。

## 3 — 2026-12-26
- 规则修复版（schema 2，minEngine 2，version 3）：仍为 10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1；对应 V2-5 修复清单的 37 项差异落地规则侧改动，涵盖微信账单详情与退款闸门、OCR 失败页探针/几何排序/尾随箭头与金额误入商户过滤、京东/美团/抖音/云闪付/数字人民币/支付宝长尾等，并对全部 OCR `select(source:"ocr.lines")` 显式启用 `sort:"ocrRows"`。
- 回归证据：38/38 基准表达力三方审计（Built-in oracle == Rust v2 == Python v2 模拟器，`v2Covered=38`、`partial=0`、`excluded=0`、三方零差异）；191/191 合成黄金全分支回放（`official-feed-golden-v2.json`，基线 `b2586fc9`，Rust v2 引擎逐字段匹配内置期望）。两类用例均为合成数据，覆盖面有限，不代表所有真实页面。
- 体积与形状：规则包 304,862 bytes（< 300 KiB），38 条规则逐条编译实测 selectors ≤ 64 / steps ≤ 192 / branch ≤ 16；`official.check.json` 仅含 `{id, version: 3}`。
- 边界不变：schema 2 / minEngine 2 与 v1 冻结文件不动；客户端活跃 URL 仍指向 v1，未切默认、未删内置、未发布 Release；四镜像链顺序固定，应用仅发 GET 并固定 User-Agent 与 Accept。

## 2 — 2026-12-26
- 首版 v2 官方规则包 `rstar.official`（schema 2，minEngine 2，version 2）：10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1。
- 经 `scripts/audit-v2-expressiveness.py` 三方审计：在 77-A 同源 38 条合成基准用例上 Built-in oracle == Rust v2 == Python v2 模拟器逐字段零差异（`v2Covered=38`、`partial=0`、`excluded=0`；`draft=29`、`emptyDraft=2`、`noMatch=7`）。
- 其中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 在基准合成输入下为非草稿/错误码路径；正向 OCR 抽取及长尾分支回归留待 V2-5（`official-feed-golden-v2.json`）。
- 客户端活跃 URL 仍指向 v1，切换与 consent v2 留待 V2-6；本版本不发布 Release、不执行 77-C 内置删除。
- 四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。
