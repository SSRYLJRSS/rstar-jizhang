# Official Rules Feed Changelog

## 2 — 2026-12-26
- 首版 v2 官方规则包 `rstar.official`（schema 2，minEngine 2，version 2）：10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1。
- 经 `scripts/audit-v2-expressiveness.py` 三方审计：在 77-A 同源 38 条合成基准用例上 Built-in oracle == Rust v2 == Python v2 模拟器逐字段零差异（`v2Covered=38`、`partial=0`、`excluded=0`；`draft=29`、`emptyDraft=2`、`noMatch=7`）。
- 其中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 在基准合成输入下为非草稿/错误码路径；正向 OCR 抽取及长尾分支回归留待 V2-5（`official-feed-golden-v2.json`）。
- 客户端活跃 URL 仍指向 v1，切换与 consent v2 留待 V2-6；本版本不发布 Release、不执行 77-C 内置删除。
- 四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。
