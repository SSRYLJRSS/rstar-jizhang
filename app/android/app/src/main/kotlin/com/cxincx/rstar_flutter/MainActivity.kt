package com.cxincx.rstar_flutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import android.text.TextUtils
import com.cxincx.rstar.RstarAccessibilityService
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * 平台通道（WP-23a/23b/23c，ADR-0019 D3/D7）：
 * 无障碍状态/设置页跳转、浏览器打开授权页、SAF 选文件/另存为、设备名。
 *
 * 只用系统 API，不引入任何 Flutter 插件；channel 名与 Dart 侧
 * `app/lib/src/platform/channel.dart` 严格一致。
 */
class MainActivity : FlutterActivity() {

    private var pendingPick: MethodChannel.Result? = null
    private var pendingSave: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        sChannel = channel
        flushAuth()
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled())
                    "openAccessibilitySettings" -> {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        result.success(true)
                    }
                    "openUrl" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrEmpty()) {
                            result.error("bad_args", "url 为空", null)
                        } else {
                            try {
                                startActivity(
                                    Intent(Intent.ACTION_VIEW, Uri.parse(url))
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("no_browser", e.message, null)
                            }
                        }
                    }
                    "pickFile" -> pickFile(result)
                    "saveFileAs" -> {
                        val src = call.argument<String>("srcPath")
                        val name = call.argument<String>("name")
                        if (src.isNullOrEmpty() || name.isNullOrEmpty()) {
                            result.error("bad_args", "srcPath/name 为空", null)
                        } else {
                            saveFileAs(src, name, result)
                        }
                    }
                    "showPreviewPanel" -> {
                        val id = (call.argument<Number>("draftId") ?: 0).toLong()
                        android.util.Log.d("RSTAR", "showPreviewPanel draft=$id")
                        RstarAccessibilityService.showPanelForDraft(id)
                        result.success(true)
                    }
                    "deviceLabel" -> result.success(
                        (Build.MANUFACTURER + " " + Build.MODEL).trim()
                    )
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
                    else -> result.notImplemented()
                }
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
            try {
                val name = displayName(uri) ?: "import-${System.currentTimeMillis()}.csv"
                val dest = File(cacheDir, name)
                contentResolver.openInputStream(uri).use { input ->
                    FileOutputStream(dest).use { output ->
                        input?.copyTo(output)
                    }
                }
                result.success(dest.absolutePath)
            } catch (e: Exception) {
                result.error("copy_failed", e.message, null)
            }
        } else if (requestCode == REQ_SAVE) {
            val result = pendingSave ?: return
            pendingSave = null
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(false)
                return
            }
            try {
                contentResolver.openOutputStream(uri).use { output ->
                    FileInputStream(pendingSourcePath).use { input ->
                        if (output != null) {
                            input.copyTo(output)
                        }
                    }
                }
                result.success(true)
            } catch (e: Exception) {
                result.error("copy_failed", e.message, null)
            }
        }
    }

    private var pendingSourcePath: String = ""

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

    private fun displayName(uri: Uri): String? {
        contentResolver.query(uri, null, null, null, null)?.use { cursor ->
            val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (idx >= 0 && cursor.moveToFirst()) {
                return cursor.getString(idx)
            }
        }
        return null
    }

    companion object {
        const val CHANNEL = "com.cxincx.rstar_flutter/platform"
        const val SERVICE_CLASS = "com.cxincx.rstar.RstarAccessibilityService"
        const val REQ_PICK = 1001
        const val REQ_SAVE = 1002

        @Volatile
        private var sChannel: MethodChannel? = null

        @Volatile
        private var sPendingAuthCode: String? = null

        @Volatile
        private var sPendingAuthError: String? = null

        @Volatile
        private var sPendingAuthState: String? = null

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
