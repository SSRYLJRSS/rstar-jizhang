# ADR-0054：动态主题用原生系统取色，不引入 dynamic_color

- 状态：已批准（2026-12-04）
- 相关：ADR-0017、ADR-0037
- 实施：`app/android/.../MainActivity.kt`、`app/lib/src/platform/channel.dart`、
  `app/lib/main.dart`、`app/lib/src/design/theme.dart`

## 背景

设置页已有“动态主题”开关但只落库、从未消费，用户要求真正接入。
Flutter 生态常用 `dynamic_color`，但本项目 UI 使用 `material_ui` 包，
它自带独立的 `ColorScheme` 类型；`dynamic_color` 返回的是
`package:flutter/material.dart` 的 `ColorScheme`，二者类型不兼容。新增依赖
还会触发 AGENTS.md『公共边界』的依赖决策与额外维护面。

## 决策

1. 不引入 `dynamic_color`。在 `MainActivity` 增加平台通道
   `dynamicAccentColor`：Android 12+ 读取系统 `system_accent1_500`，
   低版本返回 null。
2. `RstarApp` 在 `dynamicTheme=true` 时异步取 accent，作为
   `ColorScheme.fromSeed` 的种子色；取不到时回退现有 `seedColor`/品牌蓝，
   不白屏、不报错。
3. 动态主题优先于手选主题色；设置页在开启时提示“动态主题会忽略自选主题色”。
4. 系统 accent 变化不常发生；在 App 启动、开关切换、回前台时重新取色，
   `ThemeController` 不缓存动态结果。
5. 仅替换主题种子色，不改变已固定的中性表面/金额语义色，避免破坏
   收支配色与对比度。

## 影响

- 无新 pub 依赖；新增一个平台通道方法，Android 目标编译与 release 需复核。
- Android 12 以下或无系统取色时开关无可见变化，UI 副标题说明并保留回退。

## 备选与否决理由

- 引入 `dynamic_color`：类型不兼容、需额外依赖 ADR，否决。
- 自建完整 Material You 调色板：维护成本高且收益有限，否决。
