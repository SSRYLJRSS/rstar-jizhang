# Official Rules Feed Changelog

## 1 — 2026-12-25
- 首版官方规则包 `rstar.official`（schema 1，minEngine 1）。
- 仅覆盖 `rules-source/expressiveness-audit-result.json` 的 `v1Covered`：alipay / mybank 的 a11y 支付成功标准版式；其余 27 场景列入排除/最小引擎承接清单，第三类去向等待 owner 确认（不宣称已删除内置规则）。
- 四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。
