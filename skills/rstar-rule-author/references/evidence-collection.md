# 证据采集、合成测试 App 与规则证据回放

本页说明如何在不接触真实账单 / 真实数据的前提下，为 R星记账规则包 v1 采集结构化证据并做确定性回放。规范语义见
[rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md)；操作流程见
[authoring-tutorial.md](authoring-tutorial.md)；合成 Android 测试夹具见
[../fixtures/android-rstar-skill-lab/README.md](../fixtures/android-rstar-skill-lab/README.md)。

## 基本原则

- **只用测试设备与合成数据**：使用专用测试机/模拟器与固定版本纯合成测试 App（`com.rstar.skillfixture`
  `1.0.0`/`1`，源码在 `fixtures/android-rstar-skill-lab/`）。页面文本、商户、金额、订单号、账户、时间、通知、
  截图内容全部是明显合成值。
- **不碰真实数据**：不对真实支付/银行/记账 App 的真实账单页面取证；不读取、不导出、不提交真实账单、原始截图、
  真实订单号、账号、凭据、令牌、个人路径。不要用“打码”代替合成——规则、evidence 与 fixture 一律写合成文本。
- **不改原 App / 不清用户数据**：不安装覆盖、不清数据、不改库；只操作本夹具的合成包。
- **原始临时物与最小合成证据二分**：原始设备 dump/截屏和本地 `work/raw-evidence/` 拉取文件采集完成后立即删除；
  最小合成 evidence、派生 fixture 与 collector 生成的 expectations 保留在 `work/receipts/evidence/` 与
  `work/receipts/fixtures/`，默认留到用户完成导入/交付后 30 天，用户可随时删除这两个目录。

## 合成 Android 测试 App（`fixtures/android-rstar-skill-lab/`）

固定只读场景清单 `fixtures/android-rstar-skill-lab/scenarios.v1.json` 锁定包名/版本、三个场景
（`pay_success` a11y、`notice_success` notice、`ocr_demo` ocr）的 activity、页面文本顺序、通知标题/正文、OCR
文本行与 bounds/`confPermille`（`synthetic-fixture` 固定值，不冒充真实 OCR 置信度）、截图尺寸与回放期望；canonical
规则在 `fixtures/android-rstar-skill-lab/rules/lab-pack.json`（教程复制为 `work/rule/pack.json` 作起点）。

离线构建（只用本机 JDK 与 Android SDK 的 `aapt2`/`d8`/`zipalign`/`apksigner`，无 Gradle/网络）：

```sh
python3 fixtures/android-rstar-skill-lab/build_apk.py --out work/android-rstar-skill-lab-debug.apk
```

启动已有测试 AVD `RstarSkillLab`（不自动安装/创建软件；首次创建 AVD 按用户环境说明并取得明确请求）：

```sh
emulator -avd RstarSkillLab -no-snapshot -no-boot-anim
```

另一终端从设备导出原始字节（文本在设备端重定向后用 `adb pull`，不让本机 shell 改写编码/换行；示例为
macOS/Linux，PowerShell 路径换成 `\` 且建目录用 `New-Item -ItemType Directory -Force`）：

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

`.NoticeDemoActivity` 启动即触发清单固定通知；`ocr.xml` bounds 来自合成页面原始像素布局，`ocr.png` 来自
`screencap -p`。完整三套 shell 命令与清理命令见夹具 README。

## `collect_evidence.py`：只读本地导出，派生 evidence/fixture/expectations

`collect_evidence.py` **只读**本地已导出的文件（`package.txt`、`pay.xml`、`notices.txt`、`ocr.xml`、`ocr.png`），
不调用 `adb`/网络/子进程。它按只读清单校验包名/版本、页面文本顺序、通知标题/正文（仅接受该合成包通知记录）与
OCR 行文本/bounds/PNG 尺寸；计算每个原始文件 SHA-256；派生最小化 `rstar-evidence.v1.json`（只留合成包名/版本/
activity、文本/通知/OCR 行与坐标、原始文件 hash、场景/模式、collector 版本，不保存原始截屏或 dump）以及带
`derived_from_evidence_sha256` 的正/负 fixture；并按只读清单生成带 `evidence_sha256`/`scenarios_sha256` 的
`<scenario>.expectations.json` 写到 `--out` 同目录（即 `work/receipts/evidence/`）。

```sh
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/pay.json --fixtures-dir work/receipts/fixtures --scenario pay_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/notice.json --fixtures-dir work/receipts/fixtures --scenario notice_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/ocr.json --fixtures-dir work/receipts/fixtures --scenario ocr_demo
```

成功退出 0，stdout 输出原始文件 SHA-256、模式、activity、evidence/expectations/fixture 路径、evidence SHA 与
`cleanup_required`/`retained` 清单；缺失文件、编码/XML/PNG 非法、包名/版本不符、页面/通知/OCR 文本、坐标或截图尺寸
不符时非 0，且不落 evidence/expectations/fixture。模型不得手写 `work/receipts/evidence/*.json`、
`*.expectations.json` 或 `work/receipts/fixtures/*.json` 作为交付；仅手工 fixture 只作语法演示，不算采集闭环。

## `verify_rule_evidence.py`：自动读取 expectations 并回放矩阵

`verify_rule_evidence.py` **不接受**任何命令行 expectations 路径（传 `--expectations` 直接用法错误退出 2）。
它自动读取 `--evidence` 目录下 collector 生成的 `<scenario>.expectations.json`，校验：

- `evidence_sha256` 等于所读 evidence 文件实际 SHA-256；
- `scenarios_sha256` 等于仓库只读 `fixtures/android-rstar-skill-lab/scenarios.v1.json` 的 SHA-256；
- expectations 的期望字段与该只读清单中该场景及全部矩阵分支的固定期望逐项一致；
- 每个 fixture 必须等于由 evidence 按清单确定性派生的结果（`derived_from_evidence_sha256` 绑定 evidence）；
- 用 `rule_sim.py` 的同进程函数回放正例与 §2.4.5 矩阵分支（when 子条件、版本组优先级/前缀/版本码/排除码/
  未知版本、手动组/过期回退/忽略版本/禁用、OCR 列表页/空文本/币种 8/10、a11y/notice 忽略币种、必填/可选
  extract、模板失败/金额非法/orderId 净化失败等），逐项核对 `matchedRuleId`/`matchedScene`/整数分金额/UTC 毫秒/
  币种/orderId/reason/blocked。

```sh
python3 scripts/verify_rule_evidence.py --pack work/rule/pack.json --evidence work/receipts/evidence --fixtures work/receipts/fixtures --receipt-dir work/receipts
```

退出 0 时 stdout 为严格 JSON（`"ok":true,"verdict":"ok"`），并在 `--receipt-dir` 写出确定性
`rule-evidence.v1.json`（`verdict:"ok"`，含 pack/scenarios/evidence/expectations/fixtures 哈希与矩阵摘要）；任何
缺失、手写/篡改 expectations、evidence/清单哈希不符、期望值不符、fixture 非由 evidence 派生、pack 不匹配、
传入 `--expectations` 均非 0 且不会留下成功 receipt。

## 清理与保留

- **删除**：设备端 `adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt`；
  本机删除 `work/raw-evidence/` 原始截图/XML/通知/OCR dump；`adb emu kill` 关闭测试模拟器。不把原始截屏、原始
  dump 或 APK 写进仓库或 receipt。
- **保留**：`work/receipts/evidence/`（最小合成 evidence + `*.expectations.json`）与
  `work/receipts/fixtures/`（派生正/负 fixture），默认保留到用户完成导入/交付后 30 天；需要提前删除时用
  `rm -rf work/receipts/evidence work/receipts/fixtures`（PowerShell：
  `Remove-Item -Recurse -Force work\receipts\evidence, work\receipts\fixtures`）。未被用户明确删除时不要自动丢弃，
  以便重放；交付验收要求原始临时物已清理、保留的最小 evidence 存在且 hash 匹配、fixture 与 expectations 可重放。

## 版本证据（versionName / versionCode）

在测试设备执行 `adb shell dumpsys package <合成包名>`，读取 `versionName=` 与 `versionCode=`。合成示例：

```text
Packages:
  Package [com.rstar.skillfixture] (synthetic):
    versionCode=1 minSdk=24 targetSdk=28
    versionName=1.0.0
```

- 记录 `name = "1.0.0"`、`code = 1`，写入模拟 fixture 的 `versionName` / `versionCode`。
- 未知版本 fixture：`versionName` 用 `""` 或全空白，`versionCode` 用 `-1`（运行时归一为无证据）。
- 版本证据规则：`versionName` 经 ASCII trim 后非空才算有 name 证据；`versionCode >= 0` 才算有 code 证据。
  约束组需要某种证据但缺失时不参与自动匹配；未知版本只会匹配通用组（无 `version` 的规则）。
- 多版本组与手动选择的合成分支由 `scenarios.v1.json` 固定并随 collector 派生，不靠手工改真实设备版本。

## 隐私与提交前检查

- 仓库/文档/对话/第三方服务中不得出现真实账单、原始截图、真实商户/订单号/账户、真实令牌、个人路径。
  规则与 fixture 全部使用合成数据；本夹具包名固定为 `com.rstar.skillfixture`，其他示例域名使用 `*.example.invalid`。
- 规则包元数据 `updateUrl` / `checkUpdateUrl` / `supportUri` 不要带查询串中的 token 或签名；日志与错误只保留
  脱敏 URL（scheme+host+path，隐藏 query/fragment 与疑似 token 段）。
- v4 明文备份包含规则覆盖、订阅及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；备份不携带
  token，但仍需向用户明确提醒。不要把真实备份文件或其片段贴进 issue/对话/提交。
- 只写合成示例到 `templates/`、`fixtures/` 或你自己的私有草稿；不要把规范、示例或测试向量复制进
  `skills/rstar-rule-author/` 的同名位置（打包器会从仓库唯一源逐字节复制）。
- `fixtures/android-rstar-skill-lab/build_apk.py` 内嵌的 base64 常量是合成测试签名密钥（公开口令、构建时只解码到临时
  构建目录并清理，原始字节 SHA-256 由 `self_test.py` 校验），不是真实凭据；不要复用到任何其他 APK 或账号，也不要改回提交 `.keystore` 二进制。

## 清理清单（取证后逐项勾选）

- [ ] 测试设备：`adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt`；
      关闭测试模拟器 `adb emu kill`。
- [ ] 本地：删除 `work/raw-evidence/` 原始截图/XML/通知/OCR dump；保留 `work/receipts/evidence/` 与
      `work/receipts/fixtures/` 中最小合成 evidence/fixture/expectations（或按用户要求整目录删除）。
- [ ] 确认规则、fixture、日志与提交中没有真实文本、真实订单号、真实商户、凭据/令牌、本机绝对路径或原始截图。
- [ ] 确认 `docs/rules/rule-pack-v1.md` 字节未改动（只通过打包器复制规范）；需要变更规范语义时走 ADR 流程，
      不要在技能或工具里私自改规范。
