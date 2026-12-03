# ADR-0013 IME/输入验证结果（M1 风险 R1 验证）

- 日期：2026-11-28
- 状态：自动化部分全部通过；CJK 组合输入待人工补验一次

## 实测证据（api34 模拟器，eframe 0.37 + NativeActivity）

| 验证项 | 结果 | 证据 |
|---|---|---|
| APK 安装 | ✅ Success | adb install -r dist/xxjz-rs.apk |
| 冷启动 | ✅ 无崩溃，Displayed +6.5s | logcat（无 AndroidRuntime/FATAL） |
| egui 渲染 | ✅ | build-cache/m1-launch.png |
| **中文字形** | ✅ 系统字体兜底生效（输入框/按钮/标签全部正常显示） | 同上 |
| 触控（按钮） | ✅ 点击次数 0→2 | build-cache/m1-tap2.png |
| 文本输入（事件注入） | ✅ "hello123" 8 码点正确回显 | build-cache/m1-interact.png |
| **软键盘弹出** | ✅ 点击输入框后 GBoard 正常弹出（R1 最大担忧解除） | 同上 |
| CJK 组合输入（真实 IME 拼音上屏） | ⏳ 待人工：需在模拟器/真机用中文输入法敲一次拼音 | — |

## 已知小问题（WP-05 处理）
1. App 内容绘制到状态栏之下（无 insets 处理），标题与状态栏时钟重叠 → WP-05 加 window insets 适配。
2. 字体走 `/system/fonts` 兜底（NotoSansCJK-Regular.ttc 命中），正式方案（打包 OFL 字体）在 WP-05 落地。

## 结论
ADR-1（eframe/egui 首选）**维持不变**：渲染/触控/文本输入/软键盘全部可用，
CJK 组合输入若人工验证失败再按 ADR-1 降级到 Slint。
