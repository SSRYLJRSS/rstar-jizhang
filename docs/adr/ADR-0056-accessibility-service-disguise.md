# ADR-0056：无障碍服务同名类伪装（C1）

- 状态：已批准（2026-12-07 用户明确确认 C1+C2+C3+C4）
- 相关：ADR-0021、ADR-0038、`RstarAccessibilityService`
- 实施：新增 `com/google/android/accessibility/selecttospeak/SelectToSpeakService.java`；
  `AndroidManifest.xml`；`MainActivity.kt`；`probe.py`/SOP

## 背景

微信 8.0.52+ 被社区指称对第三方无障碍服务做节点混淆，绕过方式是注册与系统
服务同名类的无障碍服务（`TalkBackService` / `SelectToSpeakService`）。原版小星
记账使用 `com.google.android.accessibility.selecttospeak.SelectToSpeakService`
（见 `apktool-out/AndroidManifest.xml:282` 与对应 jadx 类）。

本机 8.0.80 的微信主界面/账单列表文本仍可读，因此“混淆”与“同名类可绕过”都只是
假设，必须 A/B；本 ADR 只决定“提供可切换的实现”，不宣称它一定有效。

## 决策

1. 新增空子类 `com.google.android.accessibility.selecttospeak.SelectToSpeakService
   extends RstarAccessibilityService`；JNI 符号仍绑定父类，子类继承调用即可。
2. Manifest 只声明新组件，删除旧 `com.cxincx.rstar.RstarAccessibilityService`
   声明；不写 `android:persistent`（不是 `<service>` 合法属性）。
3. `android:label` 保持 `@string/app_name`（不冒充“选择朗读”），并同步
   `auto_service_desc` 的中性描述。
4. 迁移：旧组件已不在 Manifest 声明，系统不会再绑定它，因此不做运行期
   `disableSelf`（没有第二实例可跑）。UI 侧 `SERVICE_CLASS`、
   `openAccessibilityServiceDetails` 改到新组件；`isAccessibilityEnabled` 只认新组件，
   旧授权在升级后显示“未开启”，引导用户在新组件上重新打开。
5. 不伪造包名（两个 App 不能同包名），不改系统分区，不申请签名权限。

## 影响

- 覆盖安装后无障碍可能变为“未开启”，需要用户在设置里重新打开“R星记账”；
  这是迁移成本，SOP 已写明。
- 小米已有 `com.xiaomi.aicr/...SelectToSpeakService`，设置页可能同名；用 app label 区分。
- 微信 8.0.80 是否按类名放行未知；S2 用“文本数/关键词命中/乱码误记数”三项 A/B，
  不以 `n` 变大作为唯一判据。

## 备选与否决理由

- 同时保留新旧两个 `<service>`：两个实例会各自跑 worker/节流/重试，`sInstance`
  被后连的覆盖，产生双份事件；否决。
- 把 `android:name` 写成 `com.google.android.marvin.talkback.TalkBackService`：
  小米会常驻两行提示文字；否决。
- 直接改包名为 `com.google.*`：不可能，且属于冒充系统应用；否决。
