package com.cxincx.rstar_flutter

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/**
 * 通用本地提醒（v7）：一次同步多条单次闹钟（还款/到期/年费/预算/备份等）。
 *
 * 只用系统 AlarmManager + SharedPreferences；不引 WorkManager/通知插件。
 * 每条提醒保存 id/time/title/text/route，开机或应用升级后自动恢复。
 */
object ReminderScheduler {
    private const val PREFS = "scheduled_reminders"
    private const val KEY_ITEMS = "items"
    private const val CHANNEL_ID = "scheduled_reminders"
    private const val CHANNEL_ALARM_ID = "scheduled_alarms"
    private const val REQ_BASE = 5200

    /** 统一校验通知总开关与 API 33+ POST_NOTIFICATIONS 运行时授权。 */
    fun hasNotificationPermission(context: Context): Boolean {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (!manager.areNotificationsEnabled()) return false
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    /** 同步全部提醒：先取消旧闹钟，再按新列表挂起并持久化；返回当前通知权限是否可用。 */
    fun sync(context: Context, items: List<Map<String, Any?>>): Boolean {
        val sp = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val old = readItems(sp.getString(KEY_ITEMS, null))
        val alarm = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        for (item in old) {
            alarm.cancel(alarmIntent(context, item.id))
        }
        val kept = JSONArray()
        for (item in items) {
            val id = (item["id"] as? Number)?.toInt() ?: continue
            val time = (item["timeMs"] as? Number)?.toLong() ?: continue
            if (time <= System.currentTimeMillis()) continue
            val title = item["title"]?.toString() ?: "R星记账"
            val text = item["text"]?.toString() ?: ""
            val route = item["route"]?.toString() ?: "/"
            val isAlarm = item["alarm"] == true
            kept.put(
                JSONObject()
                    .put("id", id)
                    .put("time", time)
                    .put("title", title)
                    .put("text", text)
                    .put("route", route)
                    .put("alarm", isAlarm)
            )
            try {
                val canExact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                    alarm.canScheduleExactAlarms()
                if (canExact) {
                    alarm.setExactAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        time,
                        alarmIntent(context, id)
                    )
                } else {
                    alarm.setAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        time,
                        alarmIntent(context, id)
                    )
                }
            } catch (e: SecurityException) {
                // 精确闹钟权限被撤销：降级为不精确，提醒仍会到达。
                try {
                    alarm.setAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        time,
                        alarmIntent(context, id)
                    )
                } catch (fallbackErr: Exception) {
                    android.util.Log.w(
                        "RSTAR",
                        "reminder $id fallback failed: ${fallbackErr.message}"
                    )
                }
            } catch (e: Exception) {
                android.util.Log.w("RSTAR", "reminder $id schedule failed: ${e.message}")
            }
        }
        sp.edit().putString(KEY_ITEMS, kept.toString()).apply()
        return hasNotificationPermission(context)
    }

    fun cancelAll(context: Context) {
        sync(context, emptyList())
    }

    /** 开机/升级后恢复未触发的提醒。 */
    fun rescheduleIfEnabled(context: Context) {
        val sp = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val items = readItems(sp.getString(KEY_ITEMS, null))
        val alive = items.filter { it.time > System.currentTimeMillis() }
        if (alive.isEmpty()) return
        sync(
            context,
            alive.map {
                mapOf(
                    "id" to it.id,
                    "timeMs" to it.time,
                    "title" to it.title,
                    "text" to it.text,
                    "route" to it.route,
                    "alarm" to it.alarm
                )
            }
        )
    }

    fun notifyNow(
        context: Context,
        id: Int,
        title: String,
        text: String,
        route: String,
        isAlarm: Boolean = false
    ) {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = if (isAlarm) CHANNEL_ALARM_ID else CHANNEL_ID
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "账单提醒",
                    NotificationManager.IMPORTANCE_DEFAULT
                )
            )
            if (isAlarm) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        CHANNEL_ALARM_ID,
                        "账单闹钟",
                        NotificationManager.IMPORTANCE_HIGH
                    ).apply {
                        enableVibration(true)
                        setSound(
                            android.provider.Settings.System.DEFAULT_NOTIFICATION_URI,
                            android.media.AudioAttributes.Builder()
                                .setUsage(android.media.AudioAttributes.USAGE_ALARM)
                                .build()
                        )
                    }
                )
            }
        }
        val open = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra("rstar_route", route)
        }
        val content = PendingIntent.getActivity(
            context,
            REQ_BASE + id,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        if (isAlarm) {
            builder.setDefaults(Notification.DEFAULT_ALL)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_rstar)
            .setContentTitle(title)
            .setContentText(text)
            .setAutoCancel(true)
            .setContentIntent(content)
            .build()
        try {
            manager.notify(REQ_BASE + id, notification)
        } catch (e: SecurityException) {
            android.util.Log.w("RSTAR", "reminder notify denied: ${e.message}")
        }
    }

    internal fun alarmIntent(context: Context, id: Int): PendingIntent {
        val intent = Intent(context, ScheduledReminderReceiver::class.java).apply {
            putExtra("reminder_id", id)
        }
        return PendingIntent.getBroadcast(
            context,
            REQ_BASE + id,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private data class Item(
        val id: Int,
        val time: Long,
        val title: String,
        val text: String,
        val route: String,
        val alarm: Boolean
    )

    private fun readItems(raw: String?): List<Item> {
        if (raw.isNullOrEmpty()) return emptyList()
        return try {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val o = arr.optJSONObject(i) ?: return@mapNotNull null
                Item(
                    o.optInt("id"),
                    o.optLong("time"),
                    o.optString("title", "R星记账"),
                    o.optString("text", ""),
                    o.optString("route", "/"),
                    o.optBoolean("alarm", false)
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }
}

/** 提醒触发广播：读取持久化内容发通知；开机/升级只恢复闹钟。 */
class ScheduledReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context ?: return
        when (intent?.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED -> ReminderScheduler.rescheduleIfEnabled(ctx)
            else -> {
                val id = intent?.getIntExtra("reminder_id", 0) ?: 0
                val sp = ctx.getSharedPreferences("scheduled_reminders", Context.MODE_PRIVATE)
                val raw = sp.getString("items", null) ?: return
                try {
                    val arr = JSONArray(raw)
                    for (i in 0 until arr.length()) {
                        val o = arr.optJSONObject(i) ?: continue
                        if (o.optInt("id") != id) continue
                        ReminderScheduler.notifyNow(
                            ctx,
                            id,
                            o.optString("title", "R星记账"),
                            o.optString("text", ""),
                            o.optString("route", "/"),
                            o.optBoolean("alarm", false)
                        )
                        break
                    }
                } catch (_: Exception) {
                }
            }
        }
    }
}
