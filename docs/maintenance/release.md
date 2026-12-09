# 发布手册：版本、构建、验签、上传与回滚

> 适用：Rstar / R星记账 Android release。发布是 owner 的动作；本文只写怎么做与怎么验。
> 环境、jniLibs、装机排错见 [`pitfalls.md`](pitfalls.md)。

## 1. 版本规则

一次发布要**同时**改两处，少一处都不算改：

| 位置 | 字段 | 本次值 |
|---|---|---|
| `app/pubspec.yaml` | `version:` | `1.1.0+4`（`+` 后是 build number） |
| `app/android/local.properties` | `rstar.versionCode` / `rstar.versionName` | `4` / `1.1.0` |

`local.properties` **优先**：`app/android/app/build.gradle.kts` 取
`rstar.versionCode/versionName`（本地属性或同名环境变量/`-P`），取不到才回落到
Flutter 从 `pubspec.yaml` 注入的值。且 release 构建强制要求显式的、大于 1 的
`versionCode`，缺失会直接 `GradleException`。所以：

- 只改 `pubspec.yaml`：在已配置 `local.properties` 的机器上被覆盖，APK 仍是旧版本；
  在没有 `local.properties` 的机器上 release 直接构建失败。
- `local.properties` 含签名与云盘密钥，**不读取、不打印、不提交**；CI 改用
  `-Prstar.versionCode=N -Prstar.versionName=X` 或环境变量注入。

`versionCode` 只增不减；同一版本号不得重复发布。

## 2. 构建（本机）

前置：`ANDROID_HOME`（含 `build-tools`/`ndk`）、`JAVA_HOME`、Rust 与 NDK 已按
`pitfalls.md` 配好。工作目录是 `app/`。

```bash
cd app
export FLUTTER_ROOT="F:/tools/flutter"
export PATH="/f/tools/flutter/bin/mingit/cmd:/f/tools/flutter/bin/cache/dart-sdk/bin:$PATH"
DART="$(cygpath -m /f/tools/flutter/bin/cache/dart-sdk/bin/dart.exe)"
SNAP="$(cygpath -m /f/tools/flutter/bin/cache/flutter_tools.snapshot)"
PKGS="$(cygpath -m /f/tools/flutter/packages/flutter_tools/.dart_tool/package_config.json)"
"$DART" --disable-dart-dev --packages="$PKGS" "$SNAP" build apk --release --no-pub \
  --target-platform android-arm64,android-x64
```

产物：`app/build/app/outputs/flutter-apk/app-release.apk`。

要点：

- `FLUTTER_ROOT` 必须写原生 `F:/tools/flutter`，不要写 MSYS 的 `/f/...`：后者会让
  `flutter build` 在 `Git.logSync` 报「目录名称无效」。
- 把 Flutter 自带的 mingit 放进 `PATH`，并直接调用 `flutter_tools.snapshot`：这台
  机器 `flutter` 包装脚本会因 PowerShell 的 `git.exe`/编码问题失败（原因见
  `scripts/gate.sh` 头部注释）。
- `--no-pub` 防止构建过程改写 `app/pubspec.lock`（仓库锁 `pub.dev`，本地镜像会改写）。
- 不用 `--split-per-abi`：发布包必须同时带 `arm64-v8a` 与 `x86_64`。
- 构建前先确认原生库未漂移：`sha256sum -c scripts/native-artifacts.lock`（仓库根执行）
  必须全 `OK`。不一致先停下报告，**不要顺手重编 `.so`**。
- 产物原地保留，不要删除/移动。

## 3. 校验

三条都跑，输出留证。

### 3.1 发布脚本

第二个参数是**上一发布版**的 `versionCode`（不是新版的）；脚本判 `<=` 即失败。

```bash
bash scripts/verify_release_apk.sh \
  app/build/app/outputs/flutter-apk/app-release.apk 3
```

必须 `exit 0`，输出含 `versionCode=4 versionName=1.1.0`。

⚠ 脚本在找不到 Android SDK（`apksigner`/`aapt`）时会打印 `WARN` 并**静默跳过**
对应检查，仍然 `exit 0`。所以先断言 SDK 与工具存在，再看脚本结论：

```bash
: "${ANDROID_HOME:?ANDROID_HOME 未设置}"
ls "$ANDROID_HOME"/build-tools/*/apksigner* >/dev/null
ls "$ANDROID_HOME"/build-tools/*/aapt2*   >/dev/null
```

### 3.2 证书指纹

```bash
APK=app/build/app/outputs/flutter-apk/app-release.apk
APKSIGNER="$(ls -1 "$ANDROID_HOME"/build-tools/*/apksigner* | sort -V | tail -1)"
"$APKSIGNER" verify --print-certs "$APK"
```

`Signer #1 certificate SHA-256 digest` 必须等于
`720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e`。不等就**停下
报告**：换证书意味着老用户必须卸载重装，本地账本会丢。

### 3.3 APK 摘要

```bash
sha256sum "$APK"
```

把值回填到 `README.md` 的 `<!-- sha256 -->` 占位处，再提交。上传后以同一值核对
Release 资产（见下一节）。

## 4. 发布步骤

确认工作树只含本次改动、`gate.sh` 全绿、上面的校验都通过后：

```bash
git tag -a v1.1.0 -m "v1.1.0"
# 远端默认分支是 main；本地分支可能叫 master，推到 main 而不是新建 master
git push origin HEAD:main
git push origin v1.1.0

# gh 不会重命名资产：先按发布名复制（dist/ 已被 .gitignore 忽略）
mkdir -p dist
cp app/build/app/outputs/flutter-apk/app-release.apk dist/rstar-v1.1.0.apk
gh release create v1.1.0 dist/rstar-v1.1.0.apk \
  --title "v1.1.0" --notes-file <发布说明.md>

# 回读资产名
gh release view v1.1.0 --json assets --jq '.assets[].name'

# 下载回来比 sha256
gh release download v1.1.0 --pattern rstar-v1.1.0.apk --dir /tmp/rstar-v1.1.0
sha256sum /tmp/rstar-v1.1.0/rstar-v1.1.0.apk
```

下载回来的摘要必须与 `dist/rstar-v1.1.0.apk`、README 中的值三者一致。发布说明至少
包含：版本号、证书 SHA-256、支持的 ABI、schema 升级不可回退与备份提醒、需手动授予
的权限。

## 5. 回滚

分支保护用 classic API 设置，只开了禁 force-push 与禁删除，直推仍允许。删除保护：

```bash
gh api -X DELETE repos/SSRYLJRSS/rstar-jizhang/branches/main/protection
```

撤销 release 与 tag：

```bash
gh release delete v1.1.0 --yes --cleanup-tag
# 若远端 tag 仍在：
git push origin :refs/tags/v1.1.0
git tag -d v1.1.0
```

- 已发布的 APK 不要原地替换：修复后**递增 `versionCode`** 重新发布，不重用 4。
- 用户装过 v1.1.0 后不能回退到能打开数据库的旧版（schema 7→9 不可逆）；回滚只撤
  分发，不等于用户可降级。

## 6. 为什么 CI 不构建 release

`.github/workflows/gate.yml` 只跑门禁与生成物一致性检查，不构建、不签名：

- 仓库没有配置任何 Actions secret，workflow 里也没有 `secrets.*` 引用。
- keystore 不入库（`.gitignore` 屏蔽 `*.jks`/`*.keystore`），而
  `build.gradle.kts` 在 release 构建里强制要求 4 项签名参数，缺一项就失败。
- 要让 CI 出签名包，得先把 keystore base64 与 `storePassword`/`keyAlias`/
  `keyPassword` 加进仓库 secrets，再加固解密与发布权限——这是供应链层面的决定，
  不在本次发布范围内。

## 7. 相关

- 真机自测：[`release-checklist.md`](release-checklist.md)
- 环境与构建排错：[`pitfalls.md`](pitfalls.md)
- 决策记录：[`../adr/README.md`](../adr/README.md)
