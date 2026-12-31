# 真机 adb 只读采集速查

主流程第 5 步用本页：让用户在自己手机上打开真实 App 的对应页面或触发一条通知，由用户在本机终端
（或得到用户同意的 Agent）通过 `adb` 只读采集最小信息。**本机只读、不收集不上传**：不修改手机上
的 App、账本或系统设置，不安装软件、不创建模拟器或测试 App；采完立即清理原始临时物，并在写入
规则/fixture 前完成脱敏。Skill 自带脚本不调用 adb。文件名保留历史叫法，内容为真机采集速查。

## 1. 连机检查

用三句话带用户准备好手机：数据线连电脑、手机打开「开发者选项 → USB 调试」、弹窗点「允许」。然后：

```sh
adb devices
```

看到 `<序列号> device` 即可。`unauthorized` 让用户重新确认手机上的授权弹窗；列表为空就检查数据线、
USB 模式与驱动。无需 Root、无需模拟器、无需测试 App。

## 2. 查目标 App 包名与版本

用户只说软件名时，先按常见包名查，或列出已安装包匹配：

```sh
adb shell pm list packages
```

仍不确定时，让用户打开该 App，只读查当前前台包名，再记录版本：

```sh
adb shell dumpsys activity activities | grep mResumedActivity
adb shell dumpsys window | grep mCurrentFocus
adb shell dumpsys package <包名>
```

- 取 `mResumedActivity` / `mCurrentFocus` 对应组件名里 `/` 前的包名，任一行有效即可
  （Windows PowerShell 把 `grep` 换成 `Select-String`，或直接看输出全文）。
- `dumpsys package` 用于确认 `versionName` / `versionCode`，供规则的版本条件参考。

## 3. 三种方式的只读采集命令

以下命令在 Skill 根目录（或你指定的工作目录）执行；`work/raw/` 只保存临时原始物，采完即删。

### a11y：无障碍读界面文本

macOS / Linux：

```sh
mkdir -p work/raw
adb shell uiautomator dump /sdcard/rstar-ui.xml
adb pull /sdcard/rstar-ui.xml work/raw/ui.xml
```

Windows PowerShell：

```powershell
New-Item -ItemType Directory -Force work/raw | Out-Null
adb shell uiautomator dump /sdcard/rstar-ui.xml
adb pull /sdcard/rstar-ui.xml work/raw/ui.xml
```

读取 XML 里的节点文字与出现顺序，作为 `a11y.texts` 的来源。

### notice：读通知栏标题与正文

```sh
adb shell dumpsys notification --noredact
```

PowerShell 同样直接运行；macOS / Linux 可用 `| grep <包名>`、PowerShell 用 `| Select-String <包名>`
只看目标 App 的通知，摘录与场景相关的标题和正文行。

### ocr：截图并本地观察文字与坐标

macOS / Linux：

```sh
mkdir -p work/raw
adb exec-out screencap -p > work/raw/screen.png
```

Windows PowerShell（`>` 会改写二进制编码，用 `cmd /c` 原样重定向）：

```powershell
New-Item -ItemType Directory -Force work/raw | Out-Null
cmd /c "adb exec-out screencap -p > work\raw\screen.png"
```

用本机看图或 OCR 工具观察文字与坐标，整理成 OCR 行；不要把原始截图上传到云端。

## 4. 脱敏转成 fixture

1. 从界面 XML、通知文本或截图提取界面结构与固定标签，把真实金额、商户、姓名、账号、订单号、
   时间戳替换成占位值（如 `¥12.34`、`示例商户`）。
2. 按选定方式写成最小正例与反例 `.case.json` 放进 `work/fixtures/`；`notice`/`ocr` 的文本要与
   规则的 `when`/`examples` 对齐。
3. 跑两条命令核对（说明见 `SKILL.md` 第 6 步）：

```sh
python3 scripts/validate_rule_pack.py work/pack.v2.json --all-errors --lint --human
python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary
```

暂未连机时，可让用户粘贴脱敏文本或用 `make_fixture.py` 生成合成样例，交付时标「待真机验证」。

## 5. 清理清单

采完立即执行并告知用户已清理：

```sh
adb shell rm -f /sdcard/rstar-ui.xml
```

- 删除本地 `work/raw/` 下的 XML、通知文本与截图。
- 不保留设备上的原始 dump/截图；只保留脱敏后的最小 fixture。
- 不把任何真实页面文本、截图、商户、订单号、账户或令牌写入规则、示例、对话、报告或提交。
- 若 Agent 接入云端模型，提醒用户不要把未脱敏的真实账单或截图直接发给云端。
