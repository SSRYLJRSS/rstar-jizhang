<div align="center">

<img src="docs/assets/icon.png" alt="R星记账" width="132"/>

# R星记账 · Rstar

**本地优先的 Android 记账应用** —— 数据只在自己手机里，不注册账号、不依赖云端。
Flutter 界面 + Rust 内核 + SQLite，自动记账、账单图片、导入与备份恢复全部离线可用。

[![Release](https://img.shields.io/github/v/release/SSRYLJRSS/rstar-jizhang?style=flat-square)](https://github.com/SSRYLJRSS/rstar-jizhang/releases)
[![Platform](https://img.shields.io/badge/Android-7.0%2B-3ddc84?style=flat-square&logo=android&logoColor=white)](#下载与安装)
[![License](https://img.shields.io/badge/license-MITNC--1.0-blue?style=flat-square)](LICENSE)
[![Stack](https://img.shields.io/badge/Flutter%20%2B%20Rust-SQLite-02569B?style=flat-square&logo=flutter&logoColor=white)](#技术架构)

[下载](#下载与安装) · [功能](#功能) · [界面](#界面) · [权限](#首次需要手动开启的权限) · [隐私](#数据与隐私) · [构建](#从源码构建)

</div>

---

## 功能

- **快速记账**：数字键盘两下记一笔；常驻通知栏的「＋」可在任意界面弹出记账面板。
- **自动记账**：读支付页与支付通知，按规则生成账单，可逐条确认与回滚（需自行授权无障碍与通知使用权）。
- **账本与账户**：多账本、多账户、账户间转账、借贷与应收应付、周期账单、预算与标签。
- **账单图片**：一笔账可挂多张图，列表直接出缩略图；点开是大图查看器，支持左右切换、底部缩略条、拖动排序、分享、删除与继续添加。
- **报表**：按月/年统计，分类排行、收入支出趋势与结余。
- **导入与导出**：支持标准账单 CSV/XLSX（v1/v2）、统一账单包（`ledger-package-v1`）、旧图文包（`photo-package-v1/v2`）与账户初始化包（`rstar-account-init-v1`）；导入前只读预检，缺失项可确认后新建或映射，坏行可确认跳过，导入后支持整批撤销。
- **账单转换 Skill**：可在本机把第三方账单与旧 Rstar 导出转成统一账单包或标准账单；统一新流程包含来源检查、本地 `CONFIRM`、确定性 ZIP、独立回执和四层 SHA/行数/金额重算，旧命令继续兼容。使用说明见 [Skill 快速上手](docs/skills/quick-start.md)。
- **备份与恢复**：本地 `.rstar` 包（可设口令加密）一键备份与恢复；可选自动上传阿里云盘，照片按账本目录增量上传，删除同步、可配对恢复。
- **版本更新**：内置更新检查，直连 GitHub 失败自动走镜像降级；只在你点「去下载」时才打开 Release 页。
- **深色模式**、中英文界面；无广告、无统计上报、无账号体系。

## 界面

<div align="center">
  <img src="docs/assets/screenshot-home.jpg" width="24%" alt="首页与账单列表"/>
  <img src="docs/assets/screenshot-accounts.jpg" width="24%" alt="账户"/>
  <img src="docs/assets/screenshot-report.jpg" width="24%" alt="报表"/>
  <img src="docs/assets/screenshot-viewer.jpg" width="24%" alt="图片查看器"/>
</div>

<div align="center">
  <sub><b>首页</b>：本月收支与最近记录，有图的账目直接出缩略图　·　<b>账户</b>：余额与账户分布　·　<b>报表</b>：分类构成与趋势　·　<b>图片查看器</b>：多图滑动、底部缩略条、长按拖动排序</sub>
</div>

## 下载与安装

从 [Releases](https://github.com/SSRYLJRSS/rstar-jizhang/releases) 下载最新的 `rstar-v*.apk`。

- 支持 `arm64-v8a` 与 `x86_64`，最低 Android 7.0（API 24），16 KB 页对齐。
- 自签名分发，不上应用商店。签名证书 SHA-256：`720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e`；同一证书的版本可**直接覆盖升级，不丢账本，无需卸载**。
- 校验下载文件：`sha256sum rstar-v*.apk`，与 Release 说明里的值一致即可。
- **升级前建议先导出备份**：跨大版本升级会迁移数据库，迁移不可逆，降级可能打不开库。

## 首次需要手动开启的权限

自动记账依赖系统授权，首次使用请在应用内「自动记账」页按提示逐项开启：

| 权限 | 开启位置 | 不授权的影响 |
|---|---|---|
| 无障碍服务 | 系统设置 → 无障碍 → 已下载的应用 → R星记账 | 读不到支付页面，自动记账不可用，只剩通知兜底 |
| 通知使用权 | 系统设置 → 通知使用权（通知访问）→ 勾选 R星记账 | 通知兜底失效，只在支付通知里出现、支付页又没识别到的账单会漏记 |
| 通知权限（Android 13+） | 系统弹窗或 应用信息 → 通知 | 常驻通知与「已记账」提示不可见，前台服务更易被系统回收 |

`FOREGROUND_SERVICE_SPECIAL_USE` 是普通权限，随安装自动授予，用于把无障碍服务提升为前台服务并显示常驻通知。

以上授权都不是手动记账的前提：不授权时记账、账户、预算、报表、导入导出、备份恢复照常可用。

## 数据与隐私

- 账本、照片、配置全部存放在应用私有目录（SQLite + 照片目录），**不上传到 R星记账的服务器**，也没有账号体系。**仅当你开启联网汇率时**，应用会向汇率源（Frankfurter 与欧洲央行 ECB）发送所选币种代码以获取汇率，不包含账本、金额或个人信息；首次启动会先征求你的同意，拒绝或关闭后不联网，可随时在「设置 → 账本管理」里关闭或重新开启。
- 云备份写进你自己的阿里云盘：需要你自行登录授权。自动上传的是未加密数据库快照，照片按内容增量单独上传；云端文件以明文（仅压缩）形式存在，请自行评估。
- 在应用里删除照片会**同步删除云端**对应文件，删除前二次确认；批量删除（≥10 张或 ≥20%）会再确认一次。
- 仓库与测试只使用合成数据，不含真实账单、原库或附件。
- 应用内不含统计、埋点与广告 SDK。

## 技术架构

```
Flutter（界面 / 状态 / 平台通道）
        │  flutter_rust_bridge（生成绑定）
Rust（金额与时间为 i64，业务规则、SQLite 仓储、导入、备份、云同步）
        │
   SQLite（本地库） + 照片目录（按代发布，写入后原子切换）
```

| 目录 | 作用 |
|---|---|
| `crates/rstar-core` | 金额、时间、领域常量与纯函数 |
| `crates/rstar-storage` | schema 与迁移、仓储、导入、备份包、照片同步 |
| `crates/rstar-bridge` | FRB 桥接 API（Dart 侧自动生成绑定） |
| `crates/rstar-autoparse` | 支付账单解析规则 |
| `app/` | Flutter 应用（页面、设计系统、平台通道） |
| `docs/` | ADR、导入与规则规范、维护与发版手册 |

约定：金额一律 `i64` 分、时间一律 `i64` UTC 毫秒；日/月边界由 Flutter 算好区间传入，Rust 只按显式区间聚合。

## 从源码构建

前置：Flutter 3.50+、Rust 1.98.1（见 `rust-toolchain.toml`）、Android SDK 与 NDK。

```bash
# 1) 生成桥接代码（仅改 bridge DTO/函数后需要）
flutter_rust_bridge_codegen generate

# 2) 编译双 ABI 原生库并放入 Flutter 工程
cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release
cp target/aarch64-linux-android/release/librstar_bridge.so app/android/app/src/main/jniLibs/arm64-v8a/
cp target/x86_64-linux-android/release/librstar_bridge.so  app/android/app/src/main/jniLibs/x86_64/

# 3) 打包（签名与版本参数见 android/local.properties，缺参数会明确失败）
cd app && flutter build apk --release --target-platform android-arm64,android-x64
```

`app/android/local.properties`（不入库）需要包含签名与阿里云盘内置凭据：

```properties
alipan.client.id=<开放平台 client_id>
alipan.client.secret=<开放平台 client_secret>
alipan.auth.scheme=ypauth<client_id>
```

本地门禁：`bash scripts/gate.sh`（fmt / clippy / 单测 / 用例下限 / Dart format / analyze / flutter test / 原生产物一致性 / 文档链接）。
改 Rust 后必须重新执行 ②③，否则 APK 里仍是旧 `.so`。

发版前对照 [发布清单](docs/maintenance/release-checklist.md)，构建与装机坑见 [踩坑记录](docs/maintenance/pitfalls.md)，发布步骤见 [发布流程](docs/maintenance/release.md)。

## 文档

- [AGENTS.md](AGENTS.md)：仓库硬约束（改桥接、schema、备份格式前必读）
- [docs/adr](docs/adr)：架构决策记录
- [docs/maintenance](docs/maintenance)：构建、装机、发版与踩坑

## 反馈

问题与建议请提 [Issue](https://github.com/SSRYLJRSS/rstar-jizhang/issues)，附上机型、Android 版本与复现步骤会更快定位。涉及账目数据的问题请先自行导出备份再排查。

## 许可

代码以 [MITNC-1.0](LICENSE)（`LicenseRef-MITNC-1.0`，MIT + No Claude）许可发布：源码可见但非 OSI 开源，禁止 Anthropic/Claude 相关使用（详见 LICENSE 第 2 条对 Excluded Party 与排除用途的限制；独立第三方用户用于非 Anthropic 目的不受影响）。第三方组件声明见 [NOTICE](NOTICE)。
