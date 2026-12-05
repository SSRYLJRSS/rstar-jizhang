# R星记账（Rstar）

Flutter + Rust + SQLite 的本地记账应用。界面用 Flutter，业务与存储用 Rust（通过
flutter_rust_bridge 暴露），数据落在本机 SQLite；不依赖云服务即可完成记账、预算、
周期、账户、报表与备份恢复。

> 最新 release：[v1.0.2](https://github.com/SSRYLJRSS/rstar-jizhang/releases)。APK 为自签名、非应用商店分发；源码与构建脚本都在本仓库。

## 下载与安装

- 从 [Releases](https://github.com/SSRYLJRSS/rstar-jizhang/releases) 下载 `rstar-v1.0.2.apk`。
- 支持 `arm64-v8a` 与 `x86_64`，minSdk 24（Android 7.0+），16 KB 页对齐。
- 签名证书 SHA-256：`720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e`（自签名，非 CA 证书）。
- 升级必须使用同一证书；若换了签名，需先卸载旧版（会清除本地账本），请先导出备份。
- 校验下载：`sha256sum app-release.apk`，与 release 说明中的值比对。

## 结构

```
crates/
  rstar-core/       金额、时间、领域常量
  rstar-storage/    SQLite schema/迁移、仓储、CSV/XLSX/图片导出、备份包
  rstar-bridge/     FRB 桥接 API（Dart 自动生成绑定）
  rstar-autoparse/  支付账单解析规则（可选）
  rstar-android/    原生/Android 侧辅助代码
app/                Flutter 应用（页面、设计系统、平台通道）
docs/               ADR、页面规格、迁移记录与验收报告
vendor/             本仓库锁定的 vendored crate 源码
```

## 本地构建

前置：Rust（workspace 的 `rust-version`）、Flutter、Android SDK/NDK。

```bash
# Rust 门禁
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace

# Flutter 门禁
cd app
flutter pub get
flutter analyze
flutter test

# 生成桥接（仅改 bridge DTO/函数后）
cd ..
flutter_rust_bridge_codegen generate

# Android 双 ABI（arm64-v8a / x86_64）
cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release
# 将 target/<abi>/release/librstar_bridge.so 复制到
# app/android/app/src/main/jniLibs/<abi>/

# 本地可安装包（自签名 debug）
cd app
flutter build apk --debug

# 正式包（签名与版本参数见 android/local.properties，缺参数会明确失败）
flutter build apk --release --target-platform android-arm64,android-x64
```

阿里云盘为可选的云备份能力，应用凭据随 APK 内置，终端用户无需申请。构建前在
`app/android/local.properties`（不提交）写入：

```properties
alipan.client.id=<开放平台 client_id>
alipan.client.secret=<开放平台 client_secret>
alipan.auth.scheme=ypauth<client_id>
```

Gradle 会把两项写成 `resValue`，运行时经平台通道读取；CI 也可改用
`--dart-define=ALIPAN_CLIENT_ID=... --dart-define=ALIPAN_CLIENT_SECRET=...`
注入（优先级高于 resValue）。两项都为空时，云盘页会明确提示未配置。

## 数据与隐私

- 账本、照片、备份都保存在设备本地；照片以相对路径存储。
- 仓库与测试只使用合成数据，不包含真实账单、原始截图、原库或附件。
- 备份包可选口令加密；请妥善保管口令，遗失无法恢复。

## 许可

代码以 MIT 许可发布，见 [LICENSE](LICENSE)；第三方组件见 [NOTICE](NOTICE)。
