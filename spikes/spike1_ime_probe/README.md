# SPIKE-1 IME/insets 探针（debug-only）

独立调试 APK，不属于发布产物，也不由主工程构建。用于验证 `TYPE_ACCESSIBILITY_OVERLAY` + `FlutterView` 在 API 24–29 / 30–34 / 35+ 上的 IME、insets、返回键与剪贴板行为。

- 包名：`com.cxincx.spike1_probe`（与发布包隔离）
- 宿主入口：`android/app/src/main/kotlin/com/cxincx/spike1_probe/SpikeOverlayController.kt`
- 探针 UI：`lib/main.dart`
- 无障碍服务：`SpikeOverlayService`（`SpikeOverlayService.instance` 提供 overlay 的 WindowManager context）
- adb 命令入口：`SpikeCommandReceiver`

## 构建与安装

```powershell
$env:JAVA_HOME = 'C:\Users\33887\Tools\jdk-21.0.13+9'
$env:ANDROID_HOME = 'C:\Users\33887\AppData\Local\Android\Sdk'
flutter build apk --debug --target-platform android-x64
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

模拟器/真机首次安装后需启用无障碍服务，并等服务连接（约 2 秒）再发 `SHOW`，否则 `addView` 会 `BadTokenException`：

```powershell
adb shell settings put secure enabled_accessibility_services com.cxincx.spike1_probe/com.cxincx.spike1_probe.SpikeOverlayService
adb shell settings put secure accessibility_enabled 1
```

## adb 命令

```powershell
# 显示探针面板；默认 softInputMode=ADJUST_NOTHING，不含剪贴板通道
adb shell am broadcast -a com.cxincx.spike1_probe.SHOW -n com.cxincx.spike1_probe/.SpikeCommandReceiver
# 可选开关：
#   --ez clipboard true   注册最小 flutter/platform Clipboard.* 处理器
#   --ez resize true      改用 SOFT_INPUT_ADJUST_RESIZE（对照实验）
adb shell am broadcast -a com.cxincx.spike1_probe.HIDE -n com.cxincx.spike1_probe/.SpikeCommandReceiver
adb shell am broadcast -a com.cxincx.spike1_probe.DUMP -n com.cxincx.spike1_probe/.SpikeCommandReceiver
# 宿主向 Dart 注入底部 inset（px），0 清除；用于验证 API<30 回退通道
adb shell am broadcast -a com.cxincx.spike1_probe.INSET -n com.cxincx.spike1_probe/.SpikeCommandReceiver --ei px 685
adb shell am broadcast -a com.cxincx.spike1_probe.CMD -n com.cxincx.spike1_probe/.SpikeCommandReceiver --es cmd blur
adb shell am broadcast -a com.cxincx.spike1_probe.SET_TEXT -n com.cxincx.spike1_probe/.SpikeCommandReceiver --es text "abc"
```

## 日志

单一 tag `Spike1Probe`（`adb logcat -s Spike1Probe:I`）：

- `H {...}`：宿主快照（window/FlutterView 尺寸、`rootLoc`、`getWindowVisibleDisplayFrame`、`rootWindowInsets`、`softInputMode`、焦点/IME 状态），内容变化或 `DUMP` 时输出
- `F {...}`：Dart 帧上报（`MediaQuery` 尺寸/insets/padding、TextField/按钮物理坐标、文本/选区、剪贴板日志、`hostInsetPx`）
- `I rootOnApplyWindowInsets ...`：只挂在 overlay 根视图上的诊断监听，透传 insets；从不挂到 `FlutterView`
- `P ...`：最小 `flutter/platform` 剪贴板通道调用日志
- `K back ...`：overlay 根收到的 BACK 键事件
- `SHOW/HIDE/ADDED/FOCUS/ENGINE_RESUME`：生命周期与焦点

宿主只在窗口获得焦点时主动调用 `lifecycleChannel.appIsResumed()/aWindowIsFocused()` 并恢复 surface producer，否则 Dart 的 `setState` 帧不会在当前 overlay 上刷新。

截图、日志与结论不放进仓库，见任务记录 `spike-1-ime.md` 与 `device/spike1/` 证据目录。
