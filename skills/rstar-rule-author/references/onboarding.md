# rstar-rule-author 第一次使用（文字教程，无截图）

本文件是 `rstar-rule-author` 的首启文字入口与完整教程，不依赖 Bash、不含截图（截图按 owner 决定等界面定稿后另做）。安装包顶层另有 `QUICKSTART.md`（由仓库 `docs/skills/quick-start.md` 适配复制进安装包）；源树中没有 `QUICKSTART.md` 文件，所以本页只以文字说明，不建立指向它的相对链接。

先确认你操作的是**解压/安装后的 Skill 根目录** `rstar-rule-author/`：其下直接有 `scripts/`、`references/`、`templates/`、`fixtures/`、`examples/`、`test-vectors/`，后续 `scripts\...`、`templates\...`、`fixtures\...`、`work\...` 都相对它（仓库源码布局是 `skills/rstar-rule-author/`，不要把源码前缀混进安装后的命令）。唯一规范语义见 [rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md)；详细字段教程见 [authoring-tutorial.md](authoring-tutorial.md)，证据采集细节见 [evidence-collection.md](evidence-collection.md)，错误码与恢复见 [troubleshooting.md](troubleshooting.md)，纯合成测试 App 见 [fixtures/android-rstar-skill-lab/README.md](../fixtures/android-rstar-skill-lab/README.md)。

隐私底线：只用**测试设备/模拟器 + 合成数据**。不接触真实账单、真实截图、真实订单号、真实商户、账号或令牌；不对真实 App 取证、不覆盖安装、不清用户数据、不改库；不改规范字节。所有示例文本、商户、金额、订单号、通知与截图内容均为明显合成值。

## 第 0 步：Python 与现有模板先跑通（无需手机）

需要 Python 3.8+；Windows 依次试 `py -3 --version`、`python --version`，macOS/Linux 试 `python3 --version`。没有时先向用户说明并取得明确请求再安装；Skill 不自动安装、不联网、不 pip。纯聊天 Agent 不能运行本地脚本，只能给草案，不能声称已校验或已回放。

在 Skill 根目录执行（PowerShell / CMD 用 `py -3` 与 `\` 路径，macOS/Linux 用 `python3` 与 `/` 路径）：

PowerShell：

```powershell
py -3 scripts\validate_rule_pack.py templates\minimal.json --lint
py -3 scripts\self_test.py --root .
```

CMD：

```bat
py -3 scripts\validate_rule_pack.py templates\minimal.json --lint
py -3 scripts\self_test.py --root .
```

macOS / Linux：

```sh
python3 scripts/validate_rule_pack.py templates/minimal.json --lint
python3 scripts/self_test.py --root .
```

成功判据：

1. `validate_rule_pack.py ... --lint` 退出码 `0` 且精确输出：

   ```json
   {"ok":true,"warnings":[]}
   ```

   `--lint` 是纯语法/静态 lint（与表格严格 context 无关，不增加 `mode`/`deliverable` 字段），不是证据回放，**不能当作最终规则交付**。`templates/minimal.json` 只是语法示例，不用于设备回放。

2. `self_test.py --root .` 退出码 `0`，输出以下五行（规范 SHA + 四项计数，共五行；**没有 `PASS` 行，也没有 `{"ok":true}`**；`self_test` 内部还包含证据 self-test 与 AST 纯度检查，但不额外打印 converter 的 `scripts/samples/...` 字段）：

   ```text
   rule-pack-v1.md sha256: ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b
   validation: 130 cases
   simulate: 55 cases
   override: 21 cases (envelope only)
   examples: 2
   ```

   在仓库根运行 `python skills/rstar-rule-author/scripts/self_test.py --root .` 得到同样的五行输出（没有 `repo`/`packed` 模式串）。后续增向量时以脚本实际输出更新教程与门禁。

## 第 1 步：构建、安装并打开固定合成 AVD 测试 App

额外前提：Android SDK / `adb` / 已有测试 AVD（例如 `RstarSkillLab`，屏幕尺寸与清单 OCR 截图 `1080x2340` 一致，默认 pixel_5 配置）。`emulator`/`adb` 属于用户环境；安装软件或创建 AVD 前先向用户说明并取得明确请求，Skill 不自动安装、不调用 adb。只用专用测试设备/模拟器与合成包 `com.rstar.skillfixture`（`versionName` `1.0.0`、`versionCode` `1`），不碰真实 App 或真实数据。

先按夹具 README 离线构建固定合成 APK（只需本机 JDK 与 Android SDK 的 `aapt2`/`d8`/`zipalign`/`apksigner`，无 Gradle/网络；输出到 `work\android-rstar-skill-lab-debug.apk`）：

PowerShell：

```powershell
py -3 fixtures\android-rstar-skill-lab\build_apk.py --out work\android-rstar-skill-lab-debug.apk
```

CMD：

```bat
py -3 fixtures\android-rstar-skill-lab\build_apk.py --out work\android-rstar-skill-lab-debug.apk
```

macOS / Linux：

```sh
python3 fixtures/android-rstar-skill-lab/build_apk.py --out work/android-rstar-skill-lab-debug.apk
```

**终端 A**（`emulator` 是前台阻塞进程，保持运行；三套 shell 命令相同）：

```powershell
emulator -avd RstarSkillLab -no-snapshot -no-boot-anim
```

```bat
emulator -avd RstarSkillLab -no-snapshot -no-boot-anim
```

```sh
emulator -avd RstarSkillLab -no-snapshot -no-boot-anim
```

**终端 B** 先建工作目录、等待设备并安装打开合成 App：

PowerShell：

```powershell
New-Item -ItemType Directory -Force work\raw-evidence | Out-Null
adb wait-for-device
adb devices
adb install -r work\android-rstar-skill-lab-debug.apk
adb shell am start -W -n com.rstar.skillfixture/.PaySuccessActivity
```

CMD：

```bat
if not exist work\raw-evidence mkdir work\raw-evidence
adb wait-for-device
adb devices
adb install -r work\android-rstar-skill-lab-debug.apk
adb shell am start -W -n com.rstar.skillfixture/.PaySuccessActivity
```

macOS / Linux：

```sh
mkdir -p work/raw-evidence
adb wait-for-device
adb devices
adb install -r work/android-rstar-skill-lab-debug.apk
adb shell am start -W -n com.rstar.skillfixture/.PaySuccessActivity
```

固定三个场景：`pay_success`（`PaySuccessActivity`，a11y）、`notice_success`（`NoticeDemoActivity`，启动即发固定通知）、`ocr_demo`（`OcrDemoActivity`，固定文本/坐标/截图）。包名、版本、activity、页面文本顺序、通知标题/正文、OCR 坐标与回放期望都由只读清单 [scenarios.v1.json](../fixtures/android-rstar-skill-lab/scenarios.v1.json) 锁定；不要修改清单或换成真实 App。

## 第 2 步：从设备导出原始字节，用 collector 生成 evidence/fixture/expectations

文本 dump 一律在**设备端**重定向到 `/sdcard/`（`adb shell "..."` 整体加引号，避免 PowerShell/CMD 在本机重定向并改写编码/换行），再 `adb pull`；截图也用 `screencap -p /sdcard/...` 后 `adb pull`，不让 shell 重定向二进制。

PowerShell：

```powershell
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

CMD：

```bat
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

macOS / Linux：

```sh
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

三个场景都导出完后，对每个场景运行一次 collector（**只读本地文件，不调用 adb/网络/子进程**；`--scenario` 固定为 `pay_success`/`notice_success`/`ocr_demo`）：

PowerShell：

```powershell
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\pay.json --fixtures-dir work\receipts\fixtures --scenario pay_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\notice.json --fixtures-dir work\receipts\fixtures --scenario notice_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\ocr.json --fixtures-dir work\receipts\fixtures --scenario ocr_demo
```

CMD：

```bat
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\pay.json --fixtures-dir work\receipts\fixtures --scenario pay_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\notice.json --fixtures-dir work\receipts\fixtures --scenario notice_success
py -3 scripts\collect_evidence.py --input work\raw-evidence --out work\receipts\evidence\ocr.json --fixtures-dir work\receipts\fixtures --scenario ocr_demo
```

macOS / Linux：

```sh
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/pay.json --fixtures-dir work/receipts/fixtures --scenario pay_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/notice.json --fixtures-dir work/receipts/fixtures --scenario notice_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/ocr.json --fixtures-dir work/receipts/fixtures --scenario ocr_demo
```

collector 成功时退出 `0` 并输出单行 JSON，字段顺序固定为 `ok,scenario_id,mode,package,versionName,versionCode,activity,raw_files,evidence_sha256,expectations_sha256,evidence,expectations,fixtures,cleanup_required,retained`：`ok:true`、`package:"com.rstar.skillfixture"`、`versionName:"1.0.0"`、`versionCode:1`；`pay_success` 的 `mode:"a11y"`、`activity:"com.rstar.skillfixture.PaySuccessActivity"`、`cleanup_required:["package.txt","pay.xml"]`；`notice_success` 的 `mode:"notice"`、`activity:"com.rstar.skillfixture.NoticeDemoActivity"`、`cleanup_required:["package.txt","notices.txt"]`；`ocr_demo` 的 `mode:"ocr"`、`activity:"com.rstar.skillfixture.OcrDemoActivity"`、`cleanup_required:["package.txt","ocr.xml","ocr.png"]`。`raw_files`/`fixtures`/`retained` 完整列出原始文件与派生 fixture 路径及各自 SHA-256；哈希随实际拉回字节变化。

collector 会按只读清单校验包名/版本、页面文本顺序、通知标题/正文、OCR 行文本/坐标与 PNG 尺寸（共享实现 `scripts/evidence_lab.py`），并从原始字节派生最小化 `rstar-evidence.v1.json`、带 `derived_from_evidence_sha256` 的正/负 fixture，以及 `work/receipts/evidence/<scenario>.expectations.json`（含 `evidence_sha256`、`scenarios_sha256` 与清单固定期望）。任何不符都非 0 失败且不落 evidence/expectations/fixture。**模型不得直接手写 `work/receipts/evidence/*.json`、`*.expectations.json` 或 `work/receipts/fixtures/*.json` 作为交付**；仅手工 fixture 只作语法演示，不算设备采集闭环。

## 第 3 步：写规则与证据绑定

在 Skill 根下建 `work\rule` 并复制 canonical 规则 `fixtures/android-rstar-skill-lab/rules/lab-pack.json` 作为起点（`templates\minimal.json` 只作语法示例，不用于设备回放；清单的 `matchedRuleId` 固定指向该 canonical 规则的 id，不匹配固定 id 的规则 verify 必失败）：

PowerShell：

```powershell
New-Item -ItemType Directory -Force work\rule | Out-Null
Copy-Item fixtures\android-rstar-skill-lab\rules\lab-pack.json work\rule\pack.json
```

CMD：

```bat
if not exist work\rule mkdir work\rule
copy fixtures\android-rstar-skill-lab\rules\lab-pack.json work\rule\pack.json
```

macOS / Linux：

```sh
mkdir -p work/rule
cp fixtures/android-rstar-skill-lab/rules/lab-pack.json work/rule/pack.json
```

逐字段含义（`schema/id/name/version/minEngine/apps`、`scenes`、`when`、`extract`、`emit`、版本组、金额/时间/订单号、严格 JSON 陷阱）见 [authoring-tutorial.md](authoring-tutorial.md)；规则 id 与场景匹配期望由只读清单固定。模型只提议规则意图/解释，最终规则由 canonical 模板/规范化生成器或脚本生成；对未知标签、版本、字段先问用户或回看合成 App 证据，不猜。

每条规则通过 `rule-evidence.v1` 绑定 evidence SHA、正例/负例 fixture SHA；匹配期望只来自只读清单 `fixtures/android-rstar-skill-lab/scenarios.v1.json`（三场景 + 47 个覆盖分支，共 50 项回放），不是手写 `work/rule/expectations.json`。覆盖矩阵包括 `when` 各子条件（activity/文本/`all`/`any`/`none`/pair/pageKind）、版本组优先级/前缀/版本码/排除码/未知版本、手动组/过期回退/忽略版本/禁用 scene/mode、OCR 列表页/空文本/币种非法或与账本主币不符（8/10）、a11y/notice 忽略币种、必填/可选 `extract`、模板失败/金额非法/orderId 净化失败等。

## 第 4 步：严格校验与证据回放（精确退出码/输出）

- 静态 lint：`validate_rule_pack.py work\rule\pack.json --lint`（macOS/Linux 用 `/`）退出 `0` 且精确输出 `{"ok":true,"warnings":[]}`；按首错字段路径修正。它只是规则包语法/静态校验，不是证据回放或最终规则交付。
- 证据回放（不接受任何命令行 expectations 路径；传 `--expectations` 直接用法错误退出 `2`；自动读取 `--evidence` 下 collector 生成的 `<scenario>.expectations.json`，校验 `evidence_sha256`/`scenarios_sha256` 并与只读清单逐项比对，再用 `rule_sim.py` 同进程函数回放全部场景与矩阵分支）：

PowerShell：

```powershell
py -3 scripts\verify_rule_evidence.py --pack work\rule\pack.json --evidence work\receipts\evidence --fixtures work\receipts\fixtures --receipt-dir work\receipts
```

CMD：

```bat
py -3 scripts\verify_rule_evidence.py --pack work\rule\pack.json --evidence work\receipts\evidence --fixtures work\receipts\fixtures --receipt-dir work\receipts
```

macOS / Linux：

```sh
python3 scripts/verify_rule_evidence.py --pack work/rule/pack.json --evidence work/receipts/evidence --fixtures work/receipts/fixtures --receipt-dir work/receipts
```

成功退出 `0`，stdout 为单行紧凑 JSON，包含 `"ok":true`、`"verdict":"ok"`、`"scenarios":3`、`"branches":50`，并在 `work/receipts/rule-evidence.v1.json` 写出确定性 receipt（`verdict:"ok"`、矩阵 50 项、pack/scenarios/evidence/expectations/fixtures 哈希）。以合成自测原始字节为例的完整输出形状如下（`pack_sha256`/`scenarios_sha256` 由仓库 fixture 固定；`receipt_sha256` 随实际原始导出字节变化，但 `ok/verdict/scenarios/branches` 必须一致）：

```json
{"ok":true,"verdict":"ok","pack_id":"rstar.skillfixture.lab","pack_sha256":"cf80590d567b78e8106924feeab65808178199a7e58229320afe77909207f5cd","scenarios_sha256":"916a4c08993c091e0590497d36c5e261c684f84cd193f5c874cb82728aa7d39b","scenarios":3,"branches":50,"receipt":"work/receipts/rule-evidence.v1.json","receipt_sha256":"bbeca608b92b6b871a9bc534b261ae71dc642f2f871dec616606a8f96dc072b0"}
```

负例与必失败条件：少一个 `when` 条件、错误版本、禁用 scene/mode、OCR 币种不符（8/10）、无命中应为 `draft:null` + 固定 `reason`；手写 `work\rule\expectations.json`、改 expectations/evidence/清单哈希或期望值不符、fixture 非由 evidence 派生、pack 输出不符、传入 `--expectations` 都非 0 失败且不写成功 receipt。任何“猜一笔草稿”都不得最终交付。

## 第 5 步：仓库根维护步骤：构建测试 ZIP 自用与发布边界（非首启必需）

本步属于**仓库根维护步骤**，普通用户使用已解压 Skill 时跳过。进入仓库检出的根目录（把示例路径换成你本机实际仓库路径；Windows 上 `bash` 门禁需要 Git Bash，首启不需要它，不要把 `bash` 直接复制到 CMD）：

PowerShell：

```powershell
cd C:\rstar-repo
py -3 scripts\package_rule_skill.py
```

CMD：

```bat
cd /d C:\rstar-repo
py -3 scripts\package_rule_skill.py
```

macOS / Linux：

```sh
cd /path/to/rust-rewrite
python3 scripts/package_rule_skill.py
```

打包成功输出 `rule-pack-v1.md sha256:`、`files:` 与 `zip sha256:`（默认 `dist/rstar-rule-author-skill-<VERSION>.zip`，`dist/` 不提交）；打包器把 `fixtures/`（含 `android-rstar-skill-lab/` 清单、构建说明、canonical 规则）、`references/onboarding.md`、`references/troubleshooting.md` 等复制进包，生成 `references/SOURCES.md` 与 `SHA256SUMS`，并校验冻结规范 SHA-256。维护者门禁在 Git Bash / macOS / Linux 运行：

```sh
bash scripts/check-rule-skill.sh
bash scripts/check-docs.sh
python3 scripts/package_skillhub.py --check
```

解压测试 ZIP 后，在解压出的 `rstar-rule-author/` 根运行 `scripts/self_test.py --root .`（Windows 用 `py -3 scripts\self_test.py --root .`），应退出 `0` 并输出第 0 步的五行的同样内容（`rule-pack-v1.md sha256` + validation/simulate/override/examples 计数，无 PASS 行）。

Q4 边界：今天可以正常构建两份测试 ZIP（`package_rule_skill.py`、`package_import_skill.py`）自用并跑门禁/解压自检；**不做 Release、tag、上传或公开发布（含 SkillHub/GitHub）**；对外发布动作仍须仓库 owner 后续明确请求。

## 第 6 步：清理原始物、保留最小合成证据

原始临时物采集完成后立即删除（设备端与本机），最小合成 evidence/fixture/expectations 保留在 `work/receipts/` 供回放：

PowerShell：

```powershell
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
Remove-Item -Recurse -Force work\raw-evidence
adb emu kill
```

CMD：

```bat
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
rmdir /s /q work\raw-evidence
adb emu kill
```

macOS / Linux：

```sh
adb shell rm -f /sdcard/package.txt /sdcard/window.xml /sdcard/ocr.png /sdcard/notices.txt
rm -rf work/raw-evidence
adb emu kill
```

保留：`work/receipts/evidence/*.json`（最小合成 evidence 与 collector 生成的 `*.expectations.json`）和 `work/receipts/fixtures/*.json`（由 evidence 派生、带 `derived_from_evidence_sha256` 的正/负 fixture），以及 `work/receipts/rule-evidence.v1.json`。默认保留到用户完成导入/交付后 30 天，用户可随时手动删除两个目录：

PowerShell：

```powershell
Remove-Item -Recurse -Force work\receipts\evidence, work\receipts\fixtures
```

CMD：

```bat
rmdir /s /q work\receipts\evidence & rmdir /s /q work\receipts\fixtures
```

macOS / Linux：

```sh
rm -rf work/receipts/evidence work/receipts/fixtures
```

交付验收要求：原始临时物已清理、保留的最小合成 evidence 存在且 hash 匹配、fixture 与 expectations 能由其重放；不要写成“本地临时证据全部删除”。不要删除用户源文件或把原始截图/原始 dump/APK 写进仓库或 receipt。

## 第 7 步：常见失败恢复

| 症状 | 原因 | 正确恢复 |
|---|---|---|
| `self_test.py` 退出 `0` 但看不到 `PASS` | 正常：rule-author 当前没有 PASS 行 | 核对退出码 `0` + 规范 SHA + validation/simulate/override/examples 计数 |
| `json5_unsupported` / `invalid_json` | 注释、尾逗号、单引号、重复键、指数等 | 按 `path` 改严格 JSON；不要换宽松解析器 |
| `unsupported_rule_feature` | 未知/已删除字段 | 按冻结规范和首错字段删除/改名 |
| `invalid_scene` / 模板错误 | scene 未声明、变量未 extract、非法占位符 | 核对场景和 `{var}`/`{var?}`；`{now?}` 非法 |
| `collect_evidence.py` 失败（`raw_missing`/`xml_invalid`/`png_invalid`/`package_mismatch`/`version_mismatch`/`page_text_mismatch`/`notice_mismatch`/`ocr_lines_mismatch`/`ocr_bounds_mismatch`/`png_dimensions_mismatch`） | 原始文件缺失/编码不对、包名/版本不符、页面/通知文本或 OCR 坐标/截图尺寸与清单不符 | 重新执行固定 adb 导出（文本在设备端重定向再 pull）让 collector 生成；不手写 evidence/fixture/expectations、不改清单 |
| `version_not_matched` / 模拟不命中 | 版本证据或条件/分支错误 | 用固定合成版本和证据回放矩阵修正规则，不猜版本 |
| OCR 8/10、禁用、覆盖不匹配 | 运行时语义分支未按预期 | 对照场景清单的 `reason`/`blocked` 修正规则或证据；不把手动合成币种改成“能过” |
| `expectations_missing`/`evidence_hash_mismatch`/`scenarios_hash_mismatch`/`expectation_mismatch`/`fixture_mismatch` 或传了 `--expectations` | 传了手写期望、改了 evidence/清单/同目录 expectations、fixture 非派生 | 删除手写期望，重新运行 collector 生成 `<scenario>.expectations.json`；`verify_rule_evidence.py` 自动读取并逐项比对 |
| 找不到 `emulator`/`adb` 或 APK 构建失败 | 本机缺少 Android SDK/JDK 或未加入 PATH；未创建 AVD | 先向用户说明并取得明确请求再安装/配置；按夹具 README 核对 `JAVA_HOME`/`ANDROID_HOME`/AVD 与 `1080x2340` 屏幕 |
| 把 `bash scripts/check-rule-skill.sh` 粘贴到 PowerShell/CMD 报错 | Windows 门禁需要 Git Bash | 首次使用不需要它；维护者在 Git Bash 运行门禁，未提供 PowerShell wrapper 前不要复制到 CMD |

更完整的错误码、退出码、lint 警告与 OCR 8/10 区别见 [troubleshooting.md](troubleshooting.md)。
