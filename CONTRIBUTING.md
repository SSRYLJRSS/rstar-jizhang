# Contributing

感谢关注 R星记账。仓库以内部维护为主；规则本体在 [AGENTS.md](AGENTS.md)，这里只给外部贡献者三条。

- 一次只解决一个功能或缺陷，不顺手重构无关文件。
- 金额一律 `i64` 分、时间一律 `i64` UTC 毫秒；不提交真实账单、原始截图、原库、附件、个人路径或令牌，测试只用合成数据。
- 改公共边界（bridge 签名/DTO、schema、CSV 列、备份格式、包名）或要加依赖：先开 ADR，等维护者确认。

提交前跑 `bash scripts/gate.sh`（没有就用 [AGENTS.md](AGENTS.md)『一条命令验收』）。提交信息用 `type(scope): summary`。对外分发与 release 需要维护者明确同意。
