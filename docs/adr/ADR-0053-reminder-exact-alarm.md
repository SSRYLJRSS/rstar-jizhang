# ADR-0053：通知与提醒合并、自定义提醒与精确闹钟

- 状态：已批准（2026-12-04）
- 相关：ADR-0019、ADR-0036、ADR-0047
- 实施：`app/lib/src/reminder_planner.dart`、`pages/reminder_page.dart`、
  `platform/channel.dart`、`app/android/.../ReminderScheduler.kt`、
  `AndroidManifest.xml`

## 背景

设置页“每日记账提醒”和“通知与提醒”指向同一页；还款/有效期提醒固定
09:00；用户要求可自定义时间、提前天数，并新增多条自定义提醒（名称/
时间/是否响铃）。现有 `ReminderScheduler` 只支持单次闹钟、整表替换、
无重复规则；Android 12+ 未声明精确闹钟权限，异常被吞掉后用户以为已设置。

## 决策

1. **入口合并**：设置页只保留一张“通知与提醒”，进入统一 `ReminderPage`；
   `/notifications` 与 `/reminder` 均可到达同一页，删除重复卡片。
2. **统一同步**：新增 `ReminderCenter.syncAll()`，一次构建账户提醒（还款/
   有效期）+ 自定义提醒 + 其他一次性提醒，调用单次 `syncReminders` 整表
   替换；禁止各页面各自调用同步导致互相擦除。启动、回前台、修改设置后
   都走同一入口。
3. **时间与提前量**：还款/有效期新增 `hour/minute` 与 `aheadDays` 配置
   （0/1/3/7 天），触发时间 = 到期日 − aheadDays 的本地 hour:minute。
4. **自定义提醒**：configs `custom_reminders` JSON 数组，字段
   `{id,name,hour,minute,repeat(daily|weekly|monthly),weekday,dayOfMonth,alarm,enabled}`。
   由 Dart 生成未来触发点（日 30 天、周 8 次、月 3 次）作为单次闹钟下发，
   每次 App 启动/回前台重算并续排；不引入 WorkManager。
5. **“是否闹钟”**：`alarm=true` 使用独立高优先级通知渠道 + 响铃/震动，
   `false` 使用默认渠道静默程度；不做全屏 AlarmClock Activity，避免
   额外权限与商店政策风险。UI 写“响铃提醒”，不写“系统闹钟”。
6. **精确闹钟**：Manifest 增加 `SCHEDULE_EXACT_ALARM`；调度前检查
   `AlarmManager.canScheduleExactAlarms()`。可用则 `setExactAndAllowWhileIdle`，
   不可用回退 `setAndAllowWhileIdle` 并在提醒页提示“可能延迟”，提供跳转
   `ACTION_REQUEST_SCHEDULE_EXACT_ALARM` 的入口；异常必须记录并在 UI 暴露，
   不再静默吞掉。
7. **通知权限**：开启/修改提醒前调用 `ensureNotificationPermission()`；
   拒绝时明确提示“通知不会显示”，仍保留调度但不宣称成功。
8. **开机恢复**：`rescheduleIfEnabled` 保留未来项；重复提醒的下一次由
   Dart 续排，Kotlin 不猜重复规则。
9. **id 规划**：账户提醒沿用 `account.id*10+1/2`；自定义提醒使用
   `1_000_000 + reminderId*1000 + occurrenceIndex`，避开 requestCode 冲突。

## 影响

- 新增 manifest 权限与一个通知渠道；Android 12/13/14 真机需分别验收
  允许/拒绝精确闹钟与通知权限。
- 不新增持久化表；`custom_reminders` 随 configs 备份，恢复后重新同步。
- 提醒页标题改为“通知与提醒”，副标题写清各自作用。

## 备选与否决理由

- “用 WorkManager 做重复提醒”：新增依赖与后台限制，收益不足，否决。
- “全屏闹钟 Activity”：权限/政策成本高，否决。
- “每个页面各自 sync”：已证明会整表覆盖，否决。
