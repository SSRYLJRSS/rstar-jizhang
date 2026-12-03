package com.cxincx.rstar_flutter

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import java.util.Calendar

/**
 * 最小每日记账提醒（v6）：AlarmManager 每 24 小时一次（不精确，省电）。
 *
 * 只依赖系统 API：不引进 WorkManager/通知插件；开机或应用升级后由
 * [DailyReminderReceiver] 按 SharedPreferences 里的时间重新挂起。
 */
object DailyReminder {
    private const val PREFS = "daily_reminder"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_HOUR = "hour"
    private const val KEY_MINUTE = "minute"
    private const val CHANNEL_ID = "daily_reminder"
    private const val REQ_ALARM = 4101
    private const val REQ_NOTIFY = 4102

    fun schedule(context: Context, hour: Int, minute: Int) {
        val h = hour.coerceIn(0, 23)
        val m = minute.coerceIn(0, 59)
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_ENABLED, true)
            .putInt(KEY_HOUR, h)
            .putInt(KEY_MINUTE, m)
            .apply()

        val alarm = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pending = alarmIntent(context)
        val now = Calendar.getInstance()
        val next = Calendar.getInstance().apply {
            set(Calendar.HOUR_OF_DAY, h)
            set(Calendar.MINUTE, m)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
            if (timeInMillis <= now.timeInMillis) add(Calendar.DAY_OF_YEAR, 1)
        }
        try {
            alarm.setInexactRepeating(
                AlarmManager.RTC_WAKEUP,
                next.timeInMillis,
                AlarmManager.INTERVAL_DAY,
                pending
            )
        } catch (e: Exception) {
            android.util.Log.w("RSTAR", "daily reminder schedule failed: ${e.message}")
        }
    }

    fun cancel(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_ENABLED, false)
            .apply()
        val alarm = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        alarm.cancel(alarmIntent(context))
    }

    fun isEnabled(context: Context): Boolean = context
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        .getBoolean(KEY_ENABLED, false)

    /** 开机/升级后按已保存时间恢复（未启用则什么都不做）。 */
    fun rescheduleIfEnabled(context: Context) {
        val sp = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!sp.getBoolean(KEY_ENABLED, false)) return
        schedule(context, sp.getInt(KEY_HOUR, 20), sp.getInt(KEY_MINUTE, 0))
    }

    private fun alarmIntent(context: Context): PendingIntent {
        val intent = Intent(context, DailyReminderReceiver::class.java)
        return PendingIntent.getBroadcast(
            context,
            REQ_ALARM,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    fun notifyNow(context: Context) {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "每日记账提醒",
                NotificationManager.IMPORTANCE_DEFAULT
            )
            manager.createNotificationChannel(channel)
        }
        val open = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val content = PendingIntent.getActivity(
            context,
            REQ_NOTIFY,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val notification = builder
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("R星记账")
            .setContentText("别忘了记录今天的收支")
            .setAutoCancel(true)
            .setContentIntent(content)
            .build()
        try {
            manager.notify(REQ_NOTIFY, notification)
        } catch (e: SecurityException) {
            android.util.Log.w("RSTAR", "daily reminder notification denied: ${e.message}")
        }
    }
}

/** 每日提醒广播：正常触发发通知；开机/升级只恢复闹钟。 */
class DailyReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context ?: return
        when (intent?.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED -> DailyReminder.rescheduleIfEnabled(ctx)
            else -> DailyReminder.notifyNow(ctx)
        }
    }
}
