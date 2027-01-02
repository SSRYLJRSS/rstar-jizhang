package com.cxincx.rstar_flutter

import android.app.Activity
import android.app.AlarmManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.net.Uri
import android.os.Build
import android.os.StatFs
import android.os.SystemClock
import android.provider.OpenableColumns
import android.provider.Settings
import android.text.TextUtils
import androidx.core.content.FileProvider
import com.cxincx.rstar.AppVersion
import com.cxincx.rstar.DevCaptureBridge
import com.cxincx.rstar.RstarAccessibilityService
import com.cxincx.rstar.WifiNetworkGate
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.text.Collator
import java.util.LinkedHashMap
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import org.json.JSONArray
import org.json.JSONObject

/**
 * 平台通道（WP-23a/23b/23c，ADR-0019 D3/D7）：
 * 无障碍状态/设置页跳转、浏览器打开授权页、SAF 选文件/另存为、设备名。
 *
 * 只用系统 API，不引入任何 Flutter 插件；channel 名与 Dart 侧
 * `app/lib/src/platform/channel.dart` 严格一致。
 */
class MainActivity : FlutterActivity() {

    override fun getInitialRoute(): String =
        intent.getStringExtra("rstar_route") ?: "/"

    private var pendingPick: MethodChannel.Result? = null
    private var pendingSave: MethodChannel.Result? = null
    private var pendingNotifPermission: MethodChannel.Result? = null

    /** 日期/时间/时区变化广播（F2-03：同一补跑处理器接日期改变）。 */
    private var dateReceiver: BroadcastReceiver? = null

    /** ADR-0082：已装应用探测在单线程后台执行，结果经主线程回传。 */
    private val installedAppsExecutor: ExecutorService =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "rstar-installed-apps").apply { isDaemon = true }
        }
    private val installedAppsCache = HashMap<String, InstalledAppsCacheEntry>()
    private val installedAppsInFlight = HashMap<String, MutableList<MethodChannel.Result>>()

    /** C2：应用图标解码/绘制独立单线程后台执行（不与已装探测共用）。 */
    private val appIconsExecutor: ExecutorService =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "rstar-app-icons").apply { isDaemon = true }
        }
    private val appIconsCacheLock = Any()
    private val appIconsCache =
        LinkedHashMap<String, ByteArray>(16, 0.75f, true)
    private var appIconsCacheBytes = 0L
    @Volatile
    private var destroyed = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        sChannel = channel
        registerDateReceiver()
        flushAuth()
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled())
                    "isAccessibilityRunning" ->
                        result.success(RstarAccessibilityService.isRunning())
                    // 直达本应用的无障碍服务详情页；不支持时退回无障碍总列表。
                    "openAccessibilityServiceDetails" -> {
                        val component = android.content.ComponentName(
                            packageName,
                            SERVICE_CLASS
                        )
                        val direct = Intent(
                            "android.settings.ACCESSIBILITY_DETAILS_SETTINGS"
                        ).putExtra(
                            "android.provider.extra.COMPONENT_NAME",
                            component
                        )
                        try {
                            startActivity(direct)
                        } catch (_: Exception) {
                            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        }
                        result.success(true)
                    }
                    // ADR-0059：通知监听授权状态/入口
                    "isNotificationListenerEnabled" ->
                        result.success(isNotificationListenerEnabled())
                    "isNotificationListenerConnected" ->
                        result.success(
                            com.cxincx.rstar.RstarNotificationListener.isConnected()
                        )
                    // B1a：自动记账诊断页只读汇总（授权/运行/保活/每包结果码）。
                    "autoDiagnostics" -> {
                        try {
                            result.success(
                                com.cxincx.rstar.AutoDiagnostics.snapshot(
                                    applicationContext,
                                    SERVICE_CLASS
                                )
                            )
                        } catch (e: Exception) {
                            result.error("diag_failed", e.message, null)
                        }
                    }
                    // 追加一行诊断日志（Dart 确认失败时记录原始错误，沿现有 DiagLog 通道）。
                    "writeDiagLog" -> {
                        val msg = call.argument<String>("message")
                        if (msg.isNullOrEmpty()) {
                            result.success(false)
                        } else {
                            com.cxincx.rstar.AutoDiagnostics.writeDiagLog(
                                applicationContext,
                                msg
                            )
                            result.success(true)
                        }
                    }
                    // B1a：把 rstar_diag.log 复制到 cache，由 Dart 走 SAF 另存。
                    "exportDiagLog" -> {
                        try {
                            com.cxincx.rstar.AutoDiagnostics.exportDiagLog(
                                applicationContext
                            ) { path, error ->
                                runOnUiThread {
                                    result.success(
                                        mapOf("path" to path, "error" to error)
                                    )
                                }
                            }
                        } catch (e: Exception) {
                            result.success(
                                mapOf<String, String?>(
                                    "path" to null,
                                    "error" to "unavailable"
                                )
                            )
                        }
                    }
                    "openNotificationListenerSettings" -> {
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                val component = android.content.ComponentName(
                                    packageName,
                                    com.cxincx.rstar.RstarNotificationListener::class.java.name
                                )
                                startActivity(
                                    Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                                        .putExtra(
                                            Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME,
                                            component.flattenToString()
                                        )
                                )
                            } else {
                                startActivity(
                                    Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                                )
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            // 个别 ROM 没有详情页/总列表：退回系统设置首页，仍返回 false 之外
                            // 的可操作路径；彻底失败才返回 false（由页面提示）。
                            try {
                                startActivity(Intent(Settings.ACTION_SETTINGS))
                                result.success(true)
                            } catch (e2: Exception) {
                                result.success(false)
                            }
                        }
                    }
                    // Android 12+ 动态取色：读取系统 accent1 的 500 档（ADR-0054）。
                    "dynamicAccentColor" -> result.success(dynamicAccentColor())
                    // B03：Android 13+ 应用级语言（平台 LocaleManager，不引 AppCompat）。
                    "setApplicationLanguage" -> {
                        val language = call.argument<String>("language") ?: ""
                        result.success(setApplicationLanguage(language))
                    }
                    // 内置阿里云盘应用凭据（构建期从 local.properties / CI 注入 resValue）。
                    "alipanCredentials" -> {
                        try {
                            result.success(
                                mapOf(
                                    "id" to getString(R.string.alipan_client_id),
                                    "secret" to getString(R.string.alipan_client_secret)
                                )
                            )
                        } catch (e: Exception) {
                            result.success(emptyMap<String, String>())
                        }
                    }
                    "canScheduleExactAlarms" -> result.success(canScheduleExactAlarms())
                    "openExactAlarmSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            try {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                                        Uri.parse("package:$packageName")
                                    )
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                result.success(false)
                            }
                        } else {
                            result.success(false)
                        }
                    }
                    "openAccessibilitySettings" -> {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        result.success(true)
                    }
                    "openUrl" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrEmpty()) {
                            result.error("bad_args", "url 为空", null)
                        } else {
                            // 网页链接只交给浏览器处理；显式声明 BROWSABLE，
                            // 避免个别 ROM 把无类别的隐式 VIEW 吞掉。
                            val view = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                                .addCategory(Intent.CATEGORY_BROWSABLE)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            try {
                                startActivity(view)
                                result.success(true)
                            } catch (first: Exception) {
                                // 部分 ROM 会拦截应用的隐式 ACTION_VIEW；再用
                                // chooser 明确让用户选择。仍失败则把原因交给
                                // Dart，由页面展示可复制链接，不假装成功。
                                try {
                                    startActivity(
                                        Intent.createChooser(view, null)
                                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    )
                                    result.success(true)
                                } catch (second: Exception) {
                                    result.error(
                                        "no_browser",
                                        second.message ?: first.message,
                                        null
                                    )
                                }
                            }
                        }
                    }
                    "pickFile" -> pickFile(result)
                    // ADR-0082：已装应用匹配（仅可见包，后台查询，主线程回传）。
                    "matchInstalledApps" -> matchInstalledApps(call.arguments, result)
                    // C2：已匹配已装应用图标（仅按传入包名查询，独立线程）。
                    "loadInstalledAppIcons" ->
                        loadInstalledAppIcons(call.arguments, result)
                    // v7：分享照片/导出文件（FileProvider；不引分享插件）。
                    "shareFile" -> {
                        val path = call.argument<String>("path")
                        val mime = call.argument<String>("mime") ?: "application/octet-stream"
                        if (path.isNullOrEmpty()) {
                            result.error("bad_args", "path 为空", null)
                        } else {
                            try {
                                shareFile(path, mime)
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("share_failed", e.message, null)
                            }
                        }
                    }
                    "saveFileAs" -> {
                        val src = call.argument<String>("srcPath")
                        val name = call.argument<String>("name")
                        if (src.isNullOrEmpty() || name.isNullOrEmpty()) {
                            result.error("bad_args", "srcPath/name 为空", null)
                        } else {
                            saveFileAs(src, name, result)
                        }
                    }
                    "storageFreeBytes" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrEmpty()) {
                            result.error("bad_args", "path 为空", null)
                        } else {
                            result.success(storageFreeBytes(path))
                        }
                    }
                    "showPreviewPanel" -> {
                        val id = (call.argument<Number>("draftId") ?: 0).toLong()
                        android.util.Log.d("RSTAR", "showPreviewPanel draft=$id")
                        // 服务未连接时面板根本弹不出来，不能回 success 让 UI 谎报成功。
                        result.success(RstarAccessibilityService.showPanelForDraft(id))
                    }
                    "deviceLabel" -> result.success(
                        (Build.MANUFACTURER + " " + Build.MODEL).trim()
                    )
                    // B3b：仅当前活动网络为非计费 Wi-Fi 时允许自动云备份/照片同步。
                    "isUnmeteredWifi" -> result.success(isUnmeteredWifi())
                    // RP-34：关于页版本号唯一来源是 PackageManager，不在 Dart 硬编码。
                    "appVersion" -> {
                        try {
                            val info = packageManager.getPackageInfo(packageName, 0)
                            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                info.longVersionCode
                            } else {
                                @Suppress("DEPRECATION")
                                info.versionCode.toLong()
                            }
                            result.success(
                                mapOf(
                                    "versionName" to (info.versionName ?: ""),
                                    "versionCode" to code,
                                    "packageName" to packageName
                                )
                            )
                        } catch (e: Exception) {
                            result.error("no_version", e.message, null)
                        }
                    }
                    "isAppInstalled" -> {
                        val pkg = call.argument<String>("package")
                        result.success(pkg != null && isInstalled(pkg))
                    }
                    // ADR-0069：通知栏入口/暂停/自动镜像与权限/渠道只读状态。
                    "autoNativeState" -> result.success(
                        com.cxincx.rstar.AutoStateBridge.nativeState(applicationContext)
                    )
                    "notificationState" -> result.success(
                        com.cxincx.rstar.AutoStateBridge.notificationState(applicationContext)
                    )
                    "setAutoEntryEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        com.cxincx.rstar.AutoStateBridge.setEntryEnabled(
                            applicationContext,
                            enabled
                        )
                        result.success(true)
                    }
                    "setAutoPaused" -> {
                        val paused = call.argument<Boolean>("paused") ?: false
                        com.cxincx.rstar.AutoStateBridge.setPaused(
                            applicationContext,
                            paused
                        )
                        result.success(true)
                    }
                    "clearAutoPause" -> {
                        com.cxincx.rstar.AutoStateBridge.clearPause(applicationContext)
                        result.success(true)
                    }
                    "setAutoEnabledMirror" -> {
                        val value = (call.argument<Number>("value") ?: -1).toInt()
                        com.cxincx.rstar.AutoStateBridge.setAutoEnabledMirror(
                            applicationContext,
                            value
                        )
                        result.success(true)
                    }
                    "openNotificationSettings" -> {
                        try {
                            startActivity(
                                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    // 首次进入设置页/首次启用无障碍后申请一次；notif_asked 防反复弹。
                    "requestNotificationPermissionOnce" -> {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
                            checkSelfPermission(
                                android.Manifest.permission.POST_NOTIFICATIONS
                            ) == PackageManager.PERMISSION_GRANTED
                        ) {
                            com.cxincx.rstar.AutoStateBridge.markNotifAsked(
                                applicationContext
                            )
                            result.success(true)
                        } else if (
                            com.cxincx.rstar.AutoStateBridge.notifAsked(applicationContext)
                        ) {
                            result.success(false)
                        } else {
                            com.cxincx.rstar.AutoStateBridge.markNotifAsked(
                                applicationContext
                            )
                            ensureNotificationPermission(result)
                        }
                    }
                    // 自动记账的「已记账」通知在 API 33+ 需要运行时授权；
                    // 拒绝只影响通知，不影响入库本身。
                    "ensureNotificationPermission" -> ensureNotificationPermission(result)
                    // v6：最小每日记账提醒（AlarmManager；不引额外插件）。
                    "scheduleDailyReminder" -> {
                        val hour = (call.argument<Number>("hour") ?: 20).toInt()
                        val minute = (call.argument<Number>("minute") ?: 0).toInt()
                        ensureNotificationPermission(
                            object : MethodChannel.Result {
                                override fun success(res: Any?) {
                                    val granted = res == true &&
                                        ReminderScheduler.hasNotificationPermission(
                                            applicationContext
                                        )
                                    // 仍挂闹钟以免后续在系统设置开启权限后丢失提醒，
                                    // 但必须将真实授权结果回传给 Flutter 提示用户。
                                    DailyReminder.schedule(applicationContext, hour, minute)
                                    result.success(granted)
                                }
                                override fun error(code: String, msg: String?, details: Any?) {
                                    DailyReminder.schedule(applicationContext, hour, minute)
                                    result.success(false)
                                }
                                override fun notImplemented() {
                                    DailyReminder.schedule(applicationContext, hour, minute)
                                    result.success(
                                        ReminderScheduler.hasNotificationPermission(
                                            applicationContext
                                        )
                                    )
                                }
                            }
                        )
                    }
                    "cancelDailyReminder" -> {
                        DailyReminder.cancel(applicationContext)
                        result.success(true)
                    }
                    // v7：一次同步多条账单提醒（还款/到期/年费/预算/备份），回传通知权限状态。
                    "syncReminders" -> {
                        val items = call.argument<List<Map<String, Any?>>>("items")
                            ?: emptyList()
                        val notifOk = ReminderScheduler.sync(applicationContext, items)
                        result.success(notifOk)
                    }
                    "cancelAllReminders" -> {
                        ReminderScheduler.cancelAll(applicationContext)
                        result.success(true)
                    }
                    "dailyReminderEnabled" ->
                        result.success(DailyReminder.isEnabled(applicationContext))
                    "takePendingAuthCode" -> result.success(takePendingAuth())
                    "startAlipanAuth" -> {
                        val url = call.argument<String>("url")
                        val state = call.argument<String>("state")
                        if (url.isNullOrEmpty() || state.isNullOrEmpty()) {
                            result.error("bad_args", "url/state 为空", null)
                        } else {
                            try {
                                // RP-42：持久化本次会话的 state，供进程冷启动后的回调校验。
                                getSharedPreferences(
                                    AlipanAuthActivity.PREFS,
                                    MODE_PRIVATE
                                ).edit()
                                    .putString(AlipanAuthActivity.KEY_EXPECTED_STATE, state)
                                    .apply()
                                startActivity(
                                    Intent(this, AlipanAuthActivity::class.java)
                                        .putExtra(AlipanAuthActivity.EXTRA_URL, url)
                                        .putExtra(AlipanAuthActivity.EXTRA_STATE, state)
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("no_auth_ui", e.message, null)
                            }
                        }
                    }
                    // P0：恢复临界区标志。原生事件路径可据此延后重试；强制门在 Rust。
                    "setRecoveryInProgress" -> {
                        sRecoveryInProgress =
                            call.argument<Boolean>("inProgress") == true
                        result.success(null)
                    }
                    // ADR-0070：备份密码（Keystore 包裹 + SharedPreferences 密文）。
                    "backupPasswordStatus" ->
                        result.success(
                            BackupPasswordStore.status(applicationContext)
                        )
                    "setBackupPassword" -> {
                        val pwd = call.argument<String>("password") ?: ""
                        result.success(
                            BackupPasswordStore.setPassword(applicationContext, pwd)
                        )
                    }
                    "getBackupPassword" ->
                        result.success(
                            BackupPasswordStore.getPassword(applicationContext)
                        )
                    "clearBackupPassword" ->
                        result.success(
                            BackupPasswordStore.clearPassword(applicationContext)
                        )
                    // 多槽位凭据：备份密码/阿里云盘 token/WebDAV，未知槽返回错误不崩溃。
                    "secretStatus" -> {
                        val slot = call.argument<String>("slot") ?: ""
                        result.success(
                            SecureSecretStore.status(applicationContext, slot)
                        )
                    }
                    "secretGet" -> {
                        val slot = call.argument<String>("slot") ?: ""
                        result.success(
                            SecureSecretStore.get(applicationContext, slot)
                        )
                    }
                    "secretSet" -> {
                        val slot = call.argument<String>("slot") ?: ""
                        val value = call.argument<String>("value") ?: ""
                        result.success(
                            SecureSecretStore.set(applicationContext, slot, value)
                        )
                    }
                    "secretClear" -> {
                        val slot = call.argument<String>("slot") ?: ""
                        result.success(
                            SecureSecretStore.clear(applicationContext, slot)
                        )
                    }
                    // DevBridge Card 1：开发者真机采样通道（默认关、不持久化）。
                    "devCaptureStatus" ->
                        result.success(DevCaptureBridge.status(applicationContext))
                    "devCaptureSetEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        result.success(
                            DevCaptureBridge.setEnabled(applicationContext, enabled)
                        )
                    }
                    "devCaptureSetNoticeEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        result.success(
                            DevCaptureBridge.setNoticeEnabled(applicationContext, enabled)
                        )
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** 精确闹钟权限（Android 12+ 需用户在系统设置允许）。 */
    private fun canScheduleExactAlarms(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return try {
            val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
            am.canScheduleExactAlarms()
        } catch (_: Exception) {
            false
        }
    }

    /** 系统动态主色（仅 Android 12+）；不可用时返回 null，Dart 侧回落品牌色。 */
    private fun dynamicAccentColor(): Int? =
        com.cxincx.rstar.PlatformAppearance.systemAccentColor(applicationContext)

    /**
     * B03：Android 13+ 通过平台 `android.app.LocaleManager` 设置应用级语言，
     * 让原生通知/无障碍资源跟随 `configs.app_language`。
     *
     * `system` 写空 LocaleList 清除应用级覆盖；`zh`/`en` 写对应语言标签。
     * Android <13 或系统不支持时返回 false（原生通知跟随系统语言，不假装成功）。
     * 不使用 AppCompatDelegate：本类保持纯 FlutterActivity，零新增依赖。
     */
    private fun setApplicationLanguage(language: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return false
        val tag = when (language) {
            "system" -> null
            "zh" -> "zh"
            "en" -> "en"
            else -> return false
        }
        return try {
            val manager = getSystemService(android.app.LocaleManager::class.java)
                ?: return false
            manager.applicationLocales =
                if (tag == null) {
                    android.os.LocaleList.getEmptyLocaleList()
                } else {
                    android.os.LocaleList.forLanguageTags(tag)
                }
            true
        } catch (_: Exception) {
            false
        }
    }

    /** 本应用的无障碍服务是否已启用（读系统安全设置，不依赖服务自身）。 */
    private fun isAccessibilityEnabled(): Boolean {
        val expected = "$packageName/${SERVICE_CLASS}"
        val enabled = Settings.Secure.getString(
            contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false
        val splitter = TextUtils.SimpleStringSplitter(':')
        splitter.setString(enabled)
        for (item in splitter) {
            if (item.equals(expected, ignoreCase = true)) {
                return true
            }
        }
        return false
    }

    /** 仅当前活动网络为非计费 Wi-Fi 时返回 true；无网络、低版本或异常返回 false。 */
    private fun isUnmeteredWifi(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            WifiNetworkGate.isUnmetered(
                Build.VERSION.SDK_INT,
                true,
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            )
        } catch (_: Throwable) {
            false
        }
    }

    /** ADR-0059：通知监听是否已授权（系统“通知使用权限”）。 */
    private fun isNotificationListenerEnabled(): Boolean {
        val expected = android.content.ComponentName(
            packageName,
            com.cxincx.rstar.RstarNotificationListener::class.java.name
        ).flattenToString()
        val enabled = Settings.Secure.getString(
            contentResolver,
            "enabled_notification_listeners"
        ) ?: return false
        return enabled.split(':').any { it.equals(expected, ignoreCase = true) }
    }

    private fun ensureNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        if (pendingNotifPermission != null) {
            // 系统弹窗已在进行：不排队，避免页面拿到过期结果
            result.success(false)
            return
        }
        pendingNotifPermission = result
        requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_NOTIF) return
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pendingNotifPermission?.success(granted)
        pendingNotifPermission = null
    }

    private fun pickFile(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "已有选择文件请求进行中", null)
            return
        }
        pendingPick = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
            }
            startActivityForResult(intent, REQ_PICK)
        } catch (e: Exception) {
            pendingPick = null
            result.error("no_picker", e.message, null)
        }
    }

    private fun shareFile(path: String, mime: String) {
        val file = File(path)
        if (!file.exists()) throw IllegalArgumentException("文件不存在")
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file
        )
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(send, null))
    }

    private fun saveFileAs(srcPath: String, name: String, result: MethodChannel.Result) {
        if (pendingSave != null) {
            result.error("busy", "已有另存为请求进行中", null)
            return
        }
        if (!File(srcPath).exists()) {
            result.error("not_found", "源文件不存在", null)
            return
        }
        pendingSave = result
        pendingSourcePath = srcPath
        try {
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/octet-stream"
                putExtra(Intent.EXTRA_TITLE, name)
            }
            startActivityForResult(intent, REQ_SAVE)
        } catch (e: Exception) {
            pendingSave = null
            result.error("no_saver", e.message, null)
        }
    }

    /**
     * 查询 [path] 所在卷对 App 可用的字节数（不新增权限）。
     *
     * [path] 可能尚未创建（如首次导入前的照片根目录），沿父目录找到最近的
     * 已存在目录再调用 StatFs；无法解析时返回 null，由 Dart 按空间不足拒绝。
     */
    private fun storageFreeBytes(path: String): Long? {
        return try {
            var existing = File(path)
            while (!existing.exists() && existing.parentFile != null) {
                existing = existing.parentFile
            }
            if (!existing.exists()) return null
            StatFs(existing.absolutePath).availableBytes
        } catch (_: Exception) {
            null
        }
    }

    @Deprecated("FlutterActivity 仍以 onActivityResult 为主通道")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        val uri = data?.data
        if (requestCode == REQ_PICK) {
            val result = pendingPick ?: return
            pendingPick = null
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
                return
            }
            // 真实路径（file:// 选择器）：原样返回，不复制、不删除。
            // 显示名直接取文件名（file:// 查询 provider 拿不到 DISPLAY_NAME）。
            if (uri.scheme == "file") {
                val file = uri.path?.let { File(it) }
                val name = file?.name ?: displayName(uri)
                if (file == null || !file.isFile || !file.canRead()) {
                    result.error("not_readable", "无法读取所选文件", null)
                } else if (file.length() == 0L) {
                    result.error("empty_file", "所选文件为空", null)
                } else if (file.length() > MAX_PICK_BYTES) {
                    result.error("too_large", "所选文件超过 512 MB", null)
                } else {
                    result.success(
                        mapOf(
                            "path" to file.absolutePath,
                            "name" to name,
                            "cached" to false
                        )
                    )
                }
                return
            }
            // SAF 副本：路径由本类固定生成（不用 provider 的显示名拼路径），
            // 只保留显示名的扩展名——恢复流程按扩展名区分 .rstar 与 .db。
            // 流式限额复制；空流/超限/空间不足分别返回错误码。
            val name = displayName(uri)
            val dest = File(
                cacheDir,
                "picked-${System.currentTimeMillis()}-${pickSeq++}${safeExtension(name)}"
            )
            try {
                contentResolver.openInputStream(uri).use { input ->
                    if (input == null) {
                        throw CopyError("empty_stream", "无法读取所选文件")
                    }
                    var total = 0L
                    FileOutputStream(dest).use { output ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            total += n
                            if (total > MAX_PICK_BYTES) {
                                throw CopyError("too_large", "所选文件超过 512 MB")
                            }
                            output.write(buf, 0, n)
                        }
                        output.flush()
                        output.fd.sync()
                    }
                    if (total == 0L) {
                        throw CopyError("empty_file", "所选文件为空")
                    }
                }
            } catch (e: CopyError) {
                dest.delete()
                result.error(e.code, e.message, null)
                return
            } catch (e: Exception) {
                dest.delete()
                result.error("copy_failed", e.message, null)
                return
            }
            result.success(
                mapOf(
                    "path" to dest.absolutePath,
                    "name" to name,
                    "cached" to true
                )
            )
        } else if (requestCode == REQ_SAVE) {
            val result = pendingSave ?: return
            pendingSave = null
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(false)
                return
            }
            try {
                val src = File(pendingSourcePath)
                val expected = src.length()
                var written = 0L
                contentResolver.openOutputStream(uri).use { output ->
                    if (output == null) {
                        throw CopyError("empty_stream", "无法写入所选位置")
                    }
                    FileInputStream(src).use { input ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            output.write(buf, 0, n)
                            written += n
                        }
                        output.flush()
                    }
                }
                if (written != expected) {
                    result.error("short_write", "写入不完整", null)
                    return
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("copy_failed", e.message, null)
            }
        }
    }

    private var pendingSourcePath: String = ""
    private var pickSeq: Int = 0

    /** SAF 复制失败：带可区分错误码。 */
    private class CopyError(val code: String, override val message: String) :
        Exception(message)

    /**
     * 仅供展示的文件名：只取最后一段并去掉控制字符/超长部分。
     *
     * 绝不用于拼接路径（SAF 副本名由本类固定生成）。
     */
    private fun displayName(uri: Uri): String {
        val raw = try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && cursor.moveToFirst()) cursor.getString(idx) else null
            }
        } catch (_: Exception) {
            null
        }
        val name = raw
            ?.substringAfterLast('/')
            ?.filter { !it.isISOControl() }
            ?.trim()
            ?.take(120)
        return if (name.isNullOrBlank()) "import.bin" else name
    }

    /**
     * 缓存副本的扩展名：取显示名末段，只接受 1..16 位 ASCII 字母数字。
     *
     * 恢复流程按扩展名判断 `.rstar`/`.db`；其余情况返回空串（无扩展名），
     * 由调用方按不可识别处理，绝不把显示名整段拼进路径。
     */
    private fun safeExtension(name: String): String {
        val dot = name.lastIndexOf('.')
        if (dot < 0 || dot == name.length - 1) return ""
        val ext = name.substring(dot + 1).lowercase()
        if (ext.length > 16) return ""
        if (ext.any { it !in 'a'..'z' && it !in '0'..'9' }) return ""
        return ".$ext"
    }

    /**
     * 注册日期/时间/时区变化广播（仅应用存活时）。
     *
     * 只通知 Flutter 重跑同一补跑处理器，不做任何后台常驻或跨进程调度；
     * 应用不在前台时由下次冷启动/回到前台的补跑兜底。
     */
    private fun registerDateReceiver() {
        if (dateReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                sChannel?.invokeMethod("systemDateChanged", null)
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_DATE_CHANGED)
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(receiver, filter)
            }
            dateReceiver = receiver
        } catch (e: Exception) {
            android.util.Log.w("RSTAR", "date receiver unavailable: ${e.message}")
        }
    }

    override fun onResume() {
        super.onResume()
        // 重新进入页面时丢弃旧探测/图标缓存；Dart 侧同时以 forceRefresh=true 调用。
        installedAppsCache.clear()
        clearAppIconsCache()
        AppVersion.invalidateAll()
    }

    override fun onDestroy() {
        destroyed = true
        installedAppsCache.clear()
        installedAppsInFlight.clear()
        installedAppsExecutor.shutdownNow()
        clearAppIconsCache()
        appIconsExecutor.shutdownNow()
        dateReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {
            }
        }
        dateReceiver = null
        super.onDestroy()
    }

    /**
     * ADR-0082 已装应用匹配：
     * 入参 `{apps: [{key, name, probePackages}], forceRefresh}`，按 key 去重后
     * 最多取字典序前 50 个（超出返回 warning=installed_apps_truncated）。
     * 返回 `{order:[key...], apps:[{key, installed, versionName?, versionCode?}], warning?}`
     * 或 `{error:"installed_apps_failed"}`；排序用每次新建的 Collator + key tie-break。
     */
    private fun matchInstalledApps(arguments: Any?, result: MethodChannel.Result) {
        val allCandidates: List<InstalledAppCandidate>
        val forceRefresh: Boolean
        try {
            val map = arguments as? Map<*, *>
            val rawApps: Any? =
                if (map != null) {
                    map["apps"]
                } else {
                    (arguments as? List<*>)?.getOrNull(0)
                }
            val rawForce: Any? =
                if (map != null) {
                    map["forceRefresh"]
                } else {
                    (arguments as? List<*>)?.getOrNull(1)
                }
            val rawList: List<*> =
                when (rawApps) {
                    null -> emptyList<Any?>()
                    is List<*> -> rawApps
                    else -> throw IllegalArgumentException("apps")
                }
            allCandidates = normalizeInstalledApps(rawList)
            forceRefresh = rawForce == true
        } catch (_: Throwable) {
            result.success(installedAppsError())
            return
        }

        val truncated = allCandidates.size > MAX_INSTALLED_APPS
        if (truncated) {
            // 超出上限按 key 字典序取前 50，并显式返回 warning，不静默截断。
            val effective =
                allCandidates.sortedBy { it.key }.take(MAX_INSTALLED_APPS)
            dispatchInstalledApps(
                effective,
                allCandidates,
                truncated,
                forceRefresh,
                result
            )
        } else {
            dispatchInstalledApps(
                allCandidates,
                allCandidates,
                false,
                forceRefresh,
                result
            )
        }
    }

    private fun dispatchInstalledApps(
        effectiveCandidates: List<InstalledAppCandidate>,
        allCandidates: List<InstalledAppCandidate>,
        truncated: Boolean,
        forceRefresh: Boolean,
        result: MethodChannel.Result
    ) {
        val signature =
            installedAppsSignature(allCandidates) + (if (truncated) "|T" else "|N")
        val now = SystemClock.elapsedRealtime()
        if (!forceRefresh) {
            val cached = installedAppsCache[signature]
            if (cached != null) {
                val age = now - cached.atMs
                if (age >= 0L && age < INSTALLED_APPS_TTL_MS) {
                    result.success(cached.result)
                    return
                }
                installedAppsCache.remove(signature)
            }
        } else {
            installedAppsCache.remove(signature)
        }

        val inFlightKey = signature + (if (forceRefresh) "|F" else "|N")
        val existing = installedAppsInFlight[inFlightKey]
        if (existing != null) {
            // 同帧重复调用合并到同一个后台探测任务。
            existing.add(result)
            return
        }
        val waiters = ArrayList<MethodChannel.Result>()
        waiters.add(result)
        installedAppsInFlight[inFlightKey] = waiters

        val appContext = applicationContext
        try {
            installedAppsExecutor.execute {
                val output: Map<String, Any?> =
                    try {
                        computeInstalledApps(
                            appContext.packageManager,
                            effectiveCandidates,
                            truncated
                        )
                    } catch (_: Throwable) {
                        installedAppsError()
                    }
                runOnUiThread {
                    val callbacks = installedAppsInFlight.remove(inFlightKey)
                    if (destroyed) {
                        return@runOnUiThread
                    }
                    if (output["error"] == null) {
                        installedAppsCache[signature] =
                            InstalledAppsCacheEntry(
                                SystemClock.elapsedRealtime(),
                                output
                            )
                    }
                    val targets = callbacks ?: waiters
                    for (callback in targets) {
                        callback.success(output)
                    }
                }
            }
        } catch (_: Throwable) {
            installedAppsInFlight.remove(inFlightKey)
            val error = installedAppsError()
            for (callback in waiters) {
                callback.success(error)
            }
        }
    }

    private fun normalizeInstalledApps(
        rawList: List<*>
    ): List<InstalledAppCandidate> {
        val byKey = LinkedHashMap<String, InstalledAppCandidate>()
        for (item in rawList) {
            val map = item as? Map<*, *> ?: throw IllegalArgumentException("app")
            val key = map["key"] as? String ?: throw IllegalArgumentException("key")
            val name = map["name"] as? String ?: ""
            val rawProbes: Any? = map["probePackages"]
            val probeList: List<*> =
                when (rawProbes) {
                    null -> emptyList<Any?>()
                    is List<*> -> rawProbes
                    else -> throw IllegalArgumentException("probePackages")
                }
            val probes = ArrayList<String>()
            for (rawProbe in probeList) {
                val probe =
                    rawProbe as? String
                        ?: throw IllegalArgumentException("probePackage")
                if (probe.isNotEmpty() && !probes.contains(probe)) {
                    probes.add(probe)
                }
            }
            if (!byKey.containsKey(key)) {
                byKey[key] = InstalledAppCandidate(key, name, probes)
            }
        }
        return byKey.values.toList()
    }

    private fun installedAppsSignature(
        candidates: List<InstalledAppCandidate>
    ): String {
        val sorted = candidates.sortedBy { it.key }
        val sb = StringBuilder()
        sb.append(sorted.size).append('#')
        for (candidate in sorted) {
            appendSignaturePart(sb, candidate.key)
            appendSignaturePart(sb, candidate.name)
            sb.append(candidate.probePackages.size).append('|')
            for (probe in candidate.probePackages) {
                appendSignaturePart(sb, probe)
            }
        }
        return sb.toString()
    }

    private fun appendSignaturePart(sb: StringBuilder, value: String) {
        sb.append(value.length).append(':').append(value).append(';')
    }

    private fun computeInstalledApps(
        pm: PackageManager,
        candidates: List<InstalledAppCandidate>,
        truncated: Boolean
    ): Map<String, Any?> {
        // 每次调用新建 Collator，随系统 locale 变化即时生效。
        val collator = Collator.getInstance(Locale.getDefault())
        val matches = ArrayList<InstalledAppMatch>(candidates.size)
        for (candidate in candidates) {
            matches.add(matchInstalledApp(pm, candidate))
        }
        val comparator =
            Comparator<InstalledAppMatch> { a, b ->
                val cmp = collator.compare(a.name, b.name)
                if (cmp != 0) cmp else a.key.compareTo(b.key)
            }
        val installed = matches.filter { it.installed }.sortedWith(comparator)
        val undetected = matches.filter { !it.installed }.sortedWith(comparator)
        val ordered = installed + undetected

        val apps = ArrayList<Map<String, Any?>>(ordered.size)
        for (match in ordered) {
            val item = LinkedHashMap<String, Any?>()
            item["key"] = match.key
            item["installed"] = match.installed
            if (match.installed) {
                if (match.versionName != null) {
                    item["versionName"] = match.versionName
                }
                item["versionCode"] = match.versionCode ?: 0L
            }
            apps.add(item)
        }
        val output = LinkedHashMap<String, Any?>()
        output["order"] = ordered.map { it.key }
        output["apps"] = apps
        if (truncated) {
            output["warning"] = "installed_apps_truncated"
        }
        return output
    }

    @Suppress("DEPRECATION")
    private fun matchInstalledApp(
        pm: PackageManager,
        candidate: InstalledAppCandidate
    ): InstalledAppMatch {
        var info: PackageInfo? = null
        for (pkg in candidate.probePackages) {
            try {
                // 仅查询系统允许可见的包；不可见/未安装抛 NameNotFoundException，视为未检测。
                val found = pm.getPackageInfo(pkg, 0)
                if (found != null) {
                    info = found
                    break
                }
            } catch (_: PackageManager.NameNotFoundException) {
                // 继续下一个探测包
            }
        }
        if (info == null) {
            return InstalledAppMatch(candidate.key, candidate.name, false, null, null)
        }
        val versionCode =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                info.versionCode.toLong()
            }
        return InstalledAppMatch(
            candidate.key,
            candidate.name,
            true,
            info.versionName,
            versionCode
        )
    }

    private fun installedAppsError(): Map<String, Any?> =
        linkedMapOf("error" to "installed_apps_failed")

    /**
     * C2 应用图标：入参 `{items:[{key, probePackages}], forceRefresh}`。
     *
     * 只按传入的精确包名查询，不枚举全机；非法/超限请求返回
     * `{error:"icons_invalid_request"}`，整体不可用返回
     * `{error:"icons_unavailable"}`，成功返回 `{icons: Map<key, ByteArray>}`。
     */
    private fun loadInstalledAppIcons(
        arguments: Any?,
        result: MethodChannel.Result
    ) {
        val request: AppIconsRequest =
            try {
                normalizeAppIconsRequest(arguments)
            } catch (_: Throwable) {
                result.success(appIconsError("icons_invalid_request"))
                return
            }
        val appContext = applicationContext
        try {
            appIconsExecutor.execute {
                val output: Map<String, Any?> =
                    try {
                        computeInstalledAppIcons(
                            appContext.packageManager,
                            request.items,
                            request.forceRefresh
                        )
                    } catch (_: Throwable) {
                        appIconsError("icons_unavailable")
                    }
                runOnUiThread {
                    // 已销毁/正在结束：拒绝回传，避免向已分离引擎写入。
                    if (destroyed || isFinishing) return@runOnUiThread
                    try {
                        result.success(output)
                    } catch (_: Throwable) {
                        // 引擎已分离时忽略回传失败。
                    }
                }
            }
        } catch (_: Throwable) {
            result.success(appIconsError("icons_unavailable"))
        }
    }

    private fun normalizeAppIconsRequest(arguments: Any?): AppIconsRequest {
        val map = arguments as? Map<*, *> ?: throw IllegalArgumentException("arguments")
        // 原始请求 JSON 总字节上限：防止把超长入参带入解码线程。
        val rawBytes =
            try {
                JSONObject(map).toString().toByteArray(Charsets.UTF_8).size
            } catch (_: Throwable) {
                throw IllegalArgumentException("arguments")
            }
        if (rawBytes > MAX_ICON_REQUEST_BYTES) {
            throw IllegalArgumentException("request_too_large")
        }
        val forceRefresh = map["forceRefresh"] == true
        val rawItems = map["items"] as? List<*> ?: throw IllegalArgumentException("items")
        if (rawItems.size > MAX_ICON_ITEMS) {
            throw IllegalArgumentException("items_count")
        }
        val items = ArrayList<AppIconRequestItem>(rawItems.size)
        val seenKeys = HashSet<String>()
        for (rawItem in rawItems) {
            val item = rawItem as? Map<*, *> ?: throw IllegalArgumentException("item")
            val key = item["key"] as? String ?: throw IllegalArgumentException("key")
            if (!APP_ICON_KEY_PATTERN.matches(key)) {
                throw IllegalArgumentException("key")
            }
            // 重复 key 只保留首个，避免同一应用重复解码/覆盖。
            if (!seenKeys.add(key)) continue
            val rawProbes: Any? = item["probePackages"]
            val probeList: List<*> =
                when (rawProbes) {
                    null -> emptyList<Any?>()
                    is List<*> -> rawProbes
                    else -> throw IllegalArgumentException("probePackages")
                }
            if (probeList.size > MAX_ICON_PROBE_PACKAGES) {
                throw IllegalArgumentException("probePackages_count")
            }
            val probes = ArrayList<String>()
            for (rawProbe in probeList) {
                val probe =
                    rawProbe as? String ?: throw IllegalArgumentException("probePackage")
                if (probe.length > MAX_ICON_PROBE_LENGTH) {
                    throw IllegalArgumentException("probePackage_length")
                }
                // 前缀 spec 不是精确包名，无法直接查询：跳过。
                if (probe.endsWith(".")) continue
                if (probe.isEmpty() || probe.startsWith(".") || probe.contains("..")) {
                    throw IllegalArgumentException("probePackage")
                }
                if (!EXACT_PACKAGE_PATTERN.matches(probe)) {
                    throw IllegalArgumentException("probePackage")
                }
                if (!probes.contains(probe)) probes.add(probe)
            }
            items.add(AppIconRequestItem(key, probes))
        }
        val request = AppIconsRequest(items, forceRefresh)
        if (appIconsRequestBytes(request) > MAX_ICON_REQUEST_BYTES) {
            throw IllegalArgumentException("request_too_large")
        }
        return request
    }

    private fun appIconsRequestBytes(request: AppIconsRequest): Int {
        val root = JSONObject()
        root.put("forceRefresh", request.forceRefresh)
        val items = JSONArray()
        for (item in request.items) {
            val obj = JSONObject()
            obj.put("key", item.key)
            val probes = JSONArray()
            for (probe in item.probePackages) probes.put(probe)
            obj.put("probePackages", probes)
            items.put(obj)
        }
        root.put("items", items)
        return root.toString().toByteArray(Charsets.UTF_8).size
    }

    private fun computeInstalledAppIcons(
        pm: PackageManager,
        items: List<AppIconRequestItem>,
        forceRefresh: Boolean
    ): Map<String, Any?> {
        val icons = LinkedHashMap<String, ByteArray>()
        var totalBytes = 0L
        for (item in items) {
            val bytes = loadIconBytesForItem(pm, item, forceRefresh) ?: continue
            if (bytes.size > MAX_ICON_BYTES) continue
            // 响应累计超过上限后停止加入后续项，已加入的保持不变。
            if (totalBytes + bytes.size > MAX_ICONS_RESPONSE_BYTES) break
            icons[item.key] = bytes
            totalBytes += bytes.size.toLong()
        }
        val output = LinkedHashMap<String, Any?>()
        output["icons"] = icons
        return output
    }

    private fun loadIconBytesForItem(
        pm: PackageManager,
        item: AppIconRequestItem,
        forceRefresh: Boolean
    ): ByteArray? {
        try {
            for (probe in item.probePackages) {
                var info: PackageInfo? = null
                try {
                    info = pm.getPackageInfo(probe, 0)
                } catch (_: PackageManager.NameNotFoundException) {
                    // 未安装/不可见：尝试下一个精确包名。
                    continue
                }
                if (info == null) continue
                val appInfo: ApplicationInfo? = info.applicationInfo
                if (appInfo == null) return null
                val versionCode =
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        info.longVersionCode
                    } else {
                        @Suppress("DEPRECATION")
                        info.versionCode.toLong()
                    }
                val cacheKey = "${item.key}|$probe|$versionCode"
                if (!forceRefresh) {
                    val cached = appIconsCacheGet(cacheKey)
                    if (cached != null) return cached
                }
                val bytes = drawAppIconBytes(pm, appInfo) ?: return null
                if (bytes.isEmpty() || bytes.size > MAX_ICON_BYTES) return null
                appIconsCachePut(cacheKey, bytes)
                return bytes
            }
        } catch (_: SecurityException) {
            // 包不可见：只省略该项。
            return null
        } catch (_: Throwable) {
            // 单项任何异常只省略该项。
            return null
        }
        return null
    }

    private fun drawAppIconBytes(
        pm: PackageManager,
        appInfo: ApplicationInfo
    ): ByteArray? {
        val drawable: Drawable? =
            try {
                appInfo.loadIcon(pm)
            } catch (_: Throwable) {
                null
            }
        if (drawable == null) return null
        val bitmap =
            try {
                Bitmap.createBitmap(
                    ICON_SIZE_PX,
                    ICON_SIZE_PX,
                    Bitmap.Config.ARGB_8888
                )
            } catch (_: Throwable) {
                return null
            }
        try {
            val canvas = Canvas(bitmap)
            // AdaptiveIcon 等系统 drawable 直接按 96×96 边界绘制。
            drawable.setBounds(0, 0, ICON_SIZE_PX, ICON_SIZE_PX)
            drawable.draw(canvas)
            val out = ByteArrayOutputStream()
            if (!bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) {
                return null
            }
            return out.toByteArray()
        } catch (_: Throwable) {
            return null
        } finally {
            bitmap.recycle()
        }
    }

    private fun appIconsCacheGet(key: String): ByteArray? =
        synchronized(appIconsCacheLock) { appIconsCache[key] }

    private fun appIconsCachePut(key: String, bytes: ByteArray) {
        synchronized(appIconsCacheLock) {
            val previous = appIconsCache.remove(key)
            if (previous != null) appIconsCacheBytes -= previous.size.toLong()
            appIconsCache[key] = bytes
            appIconsCacheBytes += bytes.size.toLong()
            val iterator = appIconsCache.entries.iterator()
            while (
                (appIconsCache.size > MAX_ICON_CACHE_ENTRIES ||
                    appIconsCacheBytes > MAX_ICON_CACHE_BYTES) &&
                    iterator.hasNext()
            ) {
                val eldest = iterator.next()
                appIconsCacheBytes -= eldest.value.size.toLong()
                iterator.remove()
            }
            if (appIconsCacheBytes < 0L) appIconsCacheBytes = 0L
        }
    }

    private fun clearAppIconsCache() {
        synchronized(appIconsCacheLock) {
            appIconsCache.clear()
            appIconsCacheBytes = 0L
        }
    }

    private fun appIconsError(code: String): Map<String, Any?> =
        linkedMapOf("error" to code)

    private data class AppIconsRequest(
        val items: List<AppIconRequestItem>,
        val forceRefresh: Boolean
    )

    private data class AppIconRequestItem(
        val key: String,
        val probePackages: List<String>
    )

    private data class InstalledAppsCacheEntry(
        val atMs: Long,
        val result: Map<String, Any?>
    )

    private data class InstalledAppCandidate(
        val key: String,
        val name: String,
        val probePackages: List<String>
    )

    private data class InstalledAppMatch(
        val key: String,
        val name: String,
        val installed: Boolean,
        val versionName: String?,
        val versionCode: Long?
    )

    /** 指定包名是否已安装（阿里云盘 App 一键授权判断）。 */
    private fun isInstalled(pkg: String): Boolean = try {
        packageManager.getPackageInfo(pkg, 0)
        true
    } catch (_: Exception) {
        false
    }

    /** 取走进程被杀期间落地的授权回调（无则 null）。 */
    private fun takePendingAuth(): Map<String, String?>? {
        val sp = getSharedPreferences(AlipanAuthActivity.PREFS, MODE_PRIVATE)
        if (!sp.contains("code") && !sp.contains("error")) return null
        val out = mapOf(
            "code" to sp.getString("code", null),
            "error" to sp.getString("error", null),
            "state" to sp.getString("state", null),
        )
        sp.edit().clear().apply()
        return out
    }

    companion object {
        const val CHANNEL = "com.cxincx.rstar_flutter/platform"
        const val SERVICE_CLASS =
            "com.google.android.accessibility.selecttospeak.SelectToSpeakService"
        const val REQ_PICK = 1001
        const val REQ_SAVE = 1002
        const val REQ_NOTIF = 1003

        /** 单次选文件复制上限：超过即判失败，避免把缓存写满。 */
        private const val MAX_PICK_BYTES = 512L * 1024 * 1024

        /** ADR-0082：已装应用探测结果缓存 30 秒、候选上限 50。 */
        private const val INSTALLED_APPS_TTL_MS = 30_000L
        private const val MAX_INSTALLED_APPS = 50

        /** C2：图标请求/响应/缓存上限（96×96 PNG，64 KiB 单张，2 MiB 总量）。 */
        private const val MAX_ICON_ITEMS = 50
        private const val MAX_ICON_PROBE_PACKAGES = 20
        private const val MAX_ICON_PROBE_LENGTH = 128
        private const val MAX_ICON_REQUEST_BYTES = 32 * 1024
        private const val ICON_SIZE_PX = 96
        private const val MAX_ICON_BYTES = 64 * 1024
        private const val MAX_ICONS_RESPONSE_BYTES = 2 * 1024 * 1024
        private const val MAX_ICON_CACHE_ENTRIES = 100
        private const val MAX_ICON_CACHE_BYTES = 2 * 1024 * 1024
        private val APP_ICON_KEY_PATTERN = Regex("^[A-Za-z0-9_.:-]{1,128}$")
        private val EXACT_PACKAGE_PATTERN =
            Regex("^[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)*$")

        @Volatile
        private var sChannel: MethodChannel? = null

        @Volatile
        private var sPendingAuthCode: String? = null

        @Volatile
        private var sPendingAuthError: String? = null

        @Volatile
        private var sPendingAuthState: String? = null

        /** 恢复临界区标志（进程内；只用于减少自动记账事件丢失，不替代 Rust 门）。 */
        @Volatile
        var sRecoveryInProgress: Boolean = false
            private set

        /**
         * 阿里云盘授权回调（由 [AlipanAuthActivity] 调用）。
         *
         * Flutter 引擎在就绪时直接下发；否则暂存，等 `configureFlutterEngine`
         * 或下次 `takePendingAuthCode` 取走。
         */
        fun deliverAuth(code: String?, error: String?, state: String?) {
            val ch = sChannel
            if (ch == null) {
                sPendingAuthCode = code
                sPendingAuthError = error
                sPendingAuthState = state
                return
            }
            ch.invokeMethod(
                "alipanAuthCode",
                mapOf("code" to code, "error" to error, "state" to state)
            )
        }

        private fun flushAuth() {
            val code = sPendingAuthCode
            val error = sPendingAuthError
            val state = sPendingAuthState
            if (code == null && error == null) return
            sPendingAuthCode = null
            sPendingAuthError = null
            sPendingAuthState = null
            sChannel?.invokeMethod(
                "alipanAuthCode",
                mapOf("code" to code, "error" to error, "state" to state)
            )
        }
    }
}
