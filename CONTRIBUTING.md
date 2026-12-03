# Contributing

感谢关注 R星记账。当前仓库以单人/小团队内部开发为主，提交前请先确认改动范围。

## 基本约定

- 一次只解决一个功能或缺陷，避免顺手重构无关文件。
- 保持现有 schema、表名、DTO、bridge 公共函数与备份格式兼容；需要变更时先写 ADR。
- 金额一律使用 `i64` 分，时间一律使用 `i64` UTC 毫秒。
- 新页面优先复用 `app/lib/src/design` 的组件与 token，不硬编码颜色/间距。
- 测试只使用合成数据，不提交真实账单、截图、原库、附件、个人路径或令牌。

## 提交前门禁

```bash
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace

cd app
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

修改 bridge 后还需重新生成 FRB 绑定、构建双 ABI 并更新 `jniLibs`。

## 提交

- 提交信息使用 `type(scope): summary`，例如 `fix(RP-34): ...`。
- 不提交 APK/AAB、数据库、签名文件、本机路径或任何真实凭据。
- 对外分发与 release 需要维护者明确同意。
