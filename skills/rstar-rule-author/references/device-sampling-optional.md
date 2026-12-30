# 可选：真机只读采样与清理清单

主流程只需要用户粘贴的脱敏/合成文本或 `make_fixture.py` 生成的合成样例。只有用户明确要求把规则
放到真机上核对时，才使用本页的可选步骤；所有命令都由用户在**测试设备**的终端执行，Skill 脚本
不调用 adb。

## 前提

- 只用测试设备和合成数据；不要对用户日常使用的 R星记账或真实账单做覆盖、恢复或替换。
- 不安装/修改软件、不创建 AVD、不修改系统设置；需要这些操作时先说明并取得用户明确同意。
- 从已安装的同版本 App 副本读取版本号与页面文本即可；不导出真实账单数据库。

## 只读获取最小信息

在用户终端执行（`<包名>` 换成目标 App 的包名）：

```sh
adb shell dumpsys package <包名>
adb shell uiautomator dump /sdcard/rstar-skill-window.xml
adb pull /sdcard/rstar-skill-window.xml work/raw/window.xml
```

- `dumpsys package` 用于确认 `versionName` / `versionCode`。
- `uiautomator dump` 用于观察当前页面的可见文本与控件顺序；只针对合成/测试数据页面。
- OCR 模式如需自查，可对测试设备当前画面执行 `adb exec-out screencap -p > work/raw/screen.png`；
  不要对真实账单或真实账户页面截图。

把页面文本整理成 `texts` 列表后再写入合成 fixture；不要直接提交原始 dump 或截图。

## 清理清单

采样结束后立即删除设备与本地临时物，并告知用户已清理：

```sh
adb shell rm -f /sdcard/rstar-skill-window.xml
```

- 删除本地 `work/raw/` 下的 XML、文本与截屏。
- 不保留设备上的原始 dump/截图；如需保留最小合成 fixture，只保留合成后的 `.case.json`。
- 不把任何真实页面文本、截图、商户、订单号、账户或令牌写入规则、示例、对话或提交。

## 与主流程的关系

- 真机采样不是主流程的必经步骤；没有采样时按「待真机验证」标注合成样例。
- 采样结果只用于修正最小正例/反例，不改变“先校验、再批量模拟、最后人话交付”的四步流程。
