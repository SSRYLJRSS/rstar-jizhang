# Rstar Skill Lab（纯合成 Android 测试 App）

这是规则作者 Skill 自带的**纯合成** Android 测试夹具，用于在不接触真实账单、真实应用、真实截图或真实凭据的前提下，
完成「固定设备导出 → 证据采集 → 规则证据回放」闭环。所有文本、商户、金额、订单号、通知、图标与截图内容都是
明显合成值；包名/版本固定为：

- 包名：`com.rstar.skillfixture`
- `versionName`：`1.0.0`
- `versionCode`：`1`

只读场景清单在 [scenarios.v1.json](scenarios.v1.json)，canonical 规则在
[rules/lab-pack.json](rules/lab-pack.json)。两者由 `collect_evidence.py` 与 `verify_rule_evidence.py`
读取；不要修改清单或把真实数据写入本目录。

## 固定场景

| `scenario_id` | 模式 | Activity | 固定内容 |
|---|---|---|---|
| `pay_success` | `a11y` | `com.rstar.skillfixture.PaySuccessActivity` | 合成支付成功页文本顺序（金额 `12.34`、合成商户/订单号/时间/渠道） |
| `notice_success` | `notice` | `com.rstar.skillfixture.NoticeDemoActivity` | 启动即发送固定通知：标题 `88.80`，正文 `支付成功 订单号:SYNTH-LAB-NOTICE-0001` |
| `ocr_demo` | `ocr` | `com.rstar.skillfixture.OcrDemoActivity` | 固定满屏合成文本、原始像素 bounds 与 `1080x2340` PNG 截图；`confPermille` 是 fixture 版本固定值（`synthetic-fixture`），不是真实 OCR 置信度 |

`notice` 固定通知由 `.NoticeDemoActivity` 的 `onCreate` 触发；`ocr` 坐标是 App 的原始像素布局，`ocr.xml`
来自 `uiautomator dump` 的 bounds，`ocr.png` 来自 `screencap -p`。

## 离线构建（不使用 Gradle、不联网）

前置：本机已有 JDK（`java`/`javac`，可用 `JAVA_HOME`）与 Android SDK（`ANDROID_HOME`/`ANDROID_SDK_ROOT` 或
Windows 默认 `%LOCALAPPDATA%\Android\Sdk`，包含 `build-tools` 与任一 `platforms/android-*`）。脚本只用标准库和
本机 SDK 工具 `aapt2` / `d8` / `zipalign` / `apksigner`；不下载依赖、不访问网络。仓库根 `scripts/package_rule_skill.py`
会把整个 `fixtures/` 逐字节复制进发布包，因此在解压后的 Skill 根目录同样可运行：

```powershell
py -3 fixtures\android-rstar-skill-lab\build_apk.py --out work\android-rstar-skill-lab-debug.apk
```

```bat
py -3 fixtures\android-rstar-skill-lab\build_apk.py --out work\android-rstar-skill-lab-debug.apk
```

```sh
python3 fixtures/android-rstar-skill-lab/build_apk.py --out work/android-rstar-skill-lab-debug.apk
```

APK 固定使用内嵌在 `build_apk.py` 的合成测试签名密钥（base64 常量，原始字节与 SHA-256 由 `self_test.py` 校验；构建时只解码到临时
构建目录、随构建清理，仓库与发布包不携带 `.keystore` 二进制）。它只是**合成测试签名密钥**（公开口令 `syntheticlab`），供本夹具
在模拟器/测试设备安装使用，不是真实凭据，也不得用于任何其他用途。不要提交 `work/`、`*.apk` 或任何 keystore 二进制。

## 启动 AVD 与导出原始字节

`emulator`/`adb`/`avdmanager` 属于用户环境；安装软件或新建 AVD 前先说明并取得用户明确请求。以下命令在
解压后的 Skill 根目录（或仓库的 `skills/rstar-rule-author/`）执行，终端 A 保持模拟器前台，终端 B 执行 `adb`；
只用专用测试 AVD（如 `RstarSkillLab`）与合成 App，不对真实 App 或真实数据取证。示例设备屏幕尺寸须与清单的
OCR 截图 `1080x2340` 一致（默认 pixel_5 AVD 配置）。

终端 A（Windows 示例）：

```powershell
emulator -avd RstarSkillLab -no-snapshot -no-boot-anim
```

终端 B（Windows PowerShell；CMD 把 `New-Item` 换 `mkdir` 即可，macOS/Linux 见下方）：

```powershell
New-Item -ItemType Directory -Force work\raw-evidence | Out-Null
adb wait-for-device
adb devices
adb install -r work\android-rstar-skill-lab-debug.apk
adb shell "dumpsys package com.rstar.skillfixture > /sdcard/package.txt"
adb pull /sdcard/package.txt work\raw-evidence\package.txt
adb shell am start -W -n com.rstar.skillfixture/.PaySuccessActivity
adb shell uiautomator dump /sdcard/window.xml
adb pull /sdcard/window.xml work\raw-evidence\pay.xml
adb shell am start -W -n com.rstar.skillfixture/.NoticeDemoActivity
adb shell "dumpsys notification --noredact > /sdcard/notices.txt"
adb pull /sdcard/notices.txt work\raw-evidence\notices.txt
adb shell am start -W -n com.rstar.skillfixture/.OcrDemoActivity
adb shell screencap -p /sdcard/ocr.png
adb pull /sdcard/ocr.png work\raw-evidence\ocr.png
adb shell uiautomator dump /sdcard/window.xml
adb pull /sdcard/window.xml work\raw-evidence\ocr.xml
```

macOS/Linux：

```sh
mkdir -p work/raw-evidence
adb wait-for-device
adb devices
adb install -r work/android-rstar-skill-lab-debug.apk
adb shell "dumpsys package com.rstar.skillfixture > /sdcard/package.txt"
adb pull /sdcard/package.txt work/raw-evidence/package.txt
adb shell am start -W -n com.rstar.skillfixture/.PaySuccessActivity
adb shell uiautomator dump /sdcard/window.xml
adb pull /sdcard/window.xml work/raw-evidence/pay.xml
adb shell am start -W -n com.rstar.skillfixture/.NoticeDemoActivity
adb shell "dumpsys notification --noredact > /sdcard/notices.txt"
adb pull /sdcard/notices.txt work/raw-evidence/notices.txt
adb shell am start -W -n com.rstar.skillfixture/.OcrDemoActivity
adb shell screencap -p /sdcard/ocr.png
adb pull /sdcard/ocr.png work/raw-evidence/ocr.png
adb shell uiautomator dump /sdcard/window.xml
adb pull /sdcard/window.xml work/raw-evidence/ocr.xml
```

文本 dump 在设备端重定向再用 `adb pull`，避免 PowerShell/CMD 在本机重定向时改写编码或换行；collector 按实际拉回
字节计算 SHA-256。导出后分别运行 collector（只读本地文件，不调用 `adb`/网络/子进程，明确拒绝缺失或与清单不符的
页面文本、通知标题/正文、OCR 文本/坐标/截屏尺寸）：

```powershell
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\pay.json --fixtures-dir work\receipts\fixtures --scenario pay_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\notice.json --fixtures-dir work\receipts\fixtures --scenario notice_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\ocr.json --fixtures-dir work\receipts\fixtures --scenario ocr_demo
```

collector 会输出每个原始文件 SHA-256、模式、activity、派生 fixture 路径、evidence SHA 与清理/保留清单，并在
`work\receipts\evidence\` 写出带 `evidence_sha256`/`scenarios_sha256` 的 `<scenario>.expectations.json`。
复制 canonical 规则作起点：

```powershell
New-Item -ItemType Directory -Force work\rule | Out-Null
Copy-Item fixtures\android-rstar-skill-lab\rules\lab-pack.json work\rule\pack.json
```

## 清理与保留（二分）

**立即删除**原始临时物（设备端与本机）：

```powershell
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
Remove-Item -Recurse -Force work\raw-evidence
adb emu kill
```

```bat
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
rmdir /s /q work\raw-evidence
adb emu kill
```

```sh
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
rm -rf work/raw-evidence
adb emu kill
```

**保留**最小合成证据：`work/receipts/evidence/`（`*.json` evidence 与 collector 生成的 `*.expectations.json`）和
`work/receipts/fixtures/`（由 evidence 派生、带 `derived_from_evidence_sha256` 的正/负 fixture）。它们只含合成文本、
坐标与哈希，不含原始截图/原始 dump；默认保留到用户完成导入/交付后 30 天，可随时手动删除两个目录：

```powershell
Remove-Item -Recurse -Force work\receipts\evidence, work\receipts\fixtures
```

```sh
rm -rf work/receipts/evidence work/receipts/fixtures
```

证据回放（不使用 `--expectations`；自动读取 `--evidence` 目录下 collector 生成的 `<scenario>.expectations.json`，
核对证据/清单哈希、与只读清单逐项比对并重放全部场景与矩阵分支）：

```powershell
py -3 scripts\verify_rule_evidence.py --pack work\rule\pack.json --evidence work\receipts\evidence --fixtures work\receipts\fixtures --receipt-dir work\receipts
```

成功输出单行严格 JSON：`"ok":true`、`"verdict":"ok"`，并在 `--receipt-dir` 写出确定性
`rule-evidence.v1.json`（`verdict:"ok"`）。手写/篡改 expectations、篡改 evidence/清单哈希、期望值或 fixture 与清单
不符、缺失文件、传入 `--expectations` 参数都会非 0 失败且不写成功 receipt。更详细隐私/清理说明见
[../../references/evidence-collection.md](../../references/evidence-collection.md)。
