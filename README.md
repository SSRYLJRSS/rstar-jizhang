# R星记账（Rstar）

Flutter + Rust + SQLite 的本地记账应用。界面用 Flutter，业务与存储用 Rust（通过
flutter_rust_bridge 暴露），数据落在本机 SQLite；不依赖云服务即可完成记账、预算、
周期、账户、报表与备份恢复。

> 最新 release：[v1.1.0](https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/v1.1.0)。APK 为自签名、非应用商店分发；源码与构建脚本都在本仓库。

## 下载与安装

- 从 [Releases](https://github.com/SSRYLJRSS/rstar-jizhang/releases) 下载 `rstar-v1.1.0.apk`。
- 支持 `arm64-v8a` 与 `x86_64`，minSdk 24（Android 7.0+），16 KB 页对齐。
- 签名证书 SHA-256：`720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e`（自签名，非 CA 证书），与 v1.0.2 为同一证书；可直接覆盖升级，不丢账本，无需卸载。
- 校验下载：`sha256sum rstar-v1.1.0.apk`，应为 `9b09122ecb6457491c84af8439f037ca6d97c717cbbd9a1e541023c5da7ab645`。
- **升级前先导出备份。** 本版数据库 schema 由 7 升到 9，升级迁移不可逆；装过 v1.1.0 后再退回 v1.0.2 会打不开数据库。备份与恢复步骤见应用内「备份」页。

## v1.1.0 需要手动授予的权限

自动记账依赖系统授权，首次使用请逐项开启（应用内「自动记账」页有跳转入口）：

| 权限 | 开启位置 | 不授权时的影响 |
|---|---|---|
| 无障碍服务 | 系统设置 → 无障碍 → 已下载的应用 → R星记账 | 读不到支付页面，自动记账不可用，仅剩通知兜底 |
| 通知使用权 | 系统设置 → 通知使用权（通知访问）→ 勾选 R星记账 | 通知兜底失效，只在支付通知里出现、支付页又没识别到的账单会漏记 |
| 通知权限（Android 13+） | 系统弹窗或 应用信息 → 通知 | 常驻通知与「已记账」提示不可见；前台服务仍在，但更易被系统回收，自动记账可能中断 |

- `FOREGROUND_SERVICE_SPECIAL_USE` 是普通权限，随安装自动授予，无需在设置里单独勾选；它用于把无障碍服务提升为前台服务，并在通知栏显示常驻通知（Android 13+ 还需允许通知才看得见）。
- 以上授权都不是手动记账的前提：不授权时手动记账、账户、预算、报表、导入导出、备份恢复照常可用。

## 结构

```
crates/
  rstar-core/       金额、时间、领域常量
  rstar-storage/    SQLite schema/迁移、仓储、CSV/XLSX/图片导出、备份包
  rstar-bridge/     FRB 桥接 API（Dart 自动生成绑定）
  rstar-autoparse/  支付账单解析规则（可选）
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

发布用的构建、验签与上传步骤见 [`docs/maintenance/release.md`](docs/maintenance/release.md)，真机自测清单见
[`docs/maintenance/release-checklist.md`](docs/maintenance/release-checklist.md)。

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
