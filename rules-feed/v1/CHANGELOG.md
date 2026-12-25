# Official Rules Feed Changelog

## 1 — 2026-12-25
- 首版官方规则包 `rstar.official`（schema 1，minEngine 1）。
- 经真实内置 `rstar-autoparse` oracle 逐字段核验：`v1Covered=0`（无全字段等价项）；本包保留的 12 条规则（alipay / mybank 的 a11y 支付成功标准版式）仅作**部分覆盖**与 feed 通道验证（v1 规范禁止空 `apps`），不得作为 77-C0 等价依据。
- 第三类未等价清单共 case=38 / App=10 / unique scene=29 / unique scene+mode=37（其中零覆盖 case=36 / unique scene=28 / unique scene+mode=35，标准版式部分覆盖 partial=2），等待 owner 确认 A1/A2/A3（不宣称已删除内置规则）。
- 四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。
