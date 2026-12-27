# ADR-0057：无障碍服务保活（C2）

- 状态：已批准（2026-12-07 用户明确确认 C1+C2+C3+C4）
- 相关：ADR-0056、`AndroidManifest.xml`、`RstarAccessibilityService`
- 实施：无障碍服务声明 `foregroundServiceType="specialUse"`；`onServiceConnected`
  对自身调用 `startForeground`

## 背景

当前无障碍服务无前台服务/常驻通知，支付页事件在进程被回收后丢失。评审否决了
两种常见写法：在后台态 `startForegroundService`（Android 12+ 抛
`ForegroundServiceStartNotAllowedException`），以及 `android:persistent`（只对
系统镜像应用生效，写在 `<service>` 上无效）。

## 决策

1. 无障碍 `<service>` 增加 `android:foregroundServiceType="specialUse"` 与
   `<property android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
   android:value="autobookkeeping"/>`。
2. Manifest 增加 `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_SPECIAL_USE`
   （API 34+）；`POST_NOTIFICATIONS` 已有。
3. `onServiceConnected` 里对**自身**调用 `startForeground`（不是
   `startForegroundService`）：服务已被系统 bind，不需要再启动；API 34+ 传
   `ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE`。任何
   `RuntimeException`（含 OEM 限制）只写 `DiagLog`，不阻断无障碍。
4. 通知渠道 `auto_keepalive`，`IMPORTANCE_MIN`，无声音/震动；标题“自动记账运行中”，
   正文说明“仅读取支付页面文本生成账单”（两段文案走 `values/strings.xml`，跟随
   系统语言）。`setOngoing(true)`。
5. 1px `TYPE_ACCESSIBILITY_OVERLAY` 覆盖层**本期不做**：收益无证据，且加窗失败
   需要额外异常处理；若后续需要，只允许 2032，默认关闭。

## 影响

- 用户会看到一条常驻通知；这是保活的代价，设置页文案需说明。
- 若 OEM 不允许无障碍服务自身 `startForeground`，日志会记录失败，服务仍可用但
  仍可能被回收；SOP 要求小米省电策略设为“无限制”。
- 不申请 `SYSTEM_ALERT_WINDOW`，不申请额外存储权限。

## 备选与否决理由

- 独立 `AutoKeepAliveService` 由 MainActivity 启动：可行，但需要 Flutter/设置页
  联动与额外的启停 UI；本期先用“自身 startForeground”，失败再评估。
- `android:persistent="true"`：无效，否决。
- 1px 覆盖层用 2003：需要悬浮窗权限，与“不申请无关权限”冲突，否决。
