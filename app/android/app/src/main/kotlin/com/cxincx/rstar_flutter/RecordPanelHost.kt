package com.cxincx.rstar

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.DisplayMetrics
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewTreeObserver
import android.view.WindowInsets
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import com.cxincx.rstar_flutter.R
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterTextureView
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.JSONMethodCodec
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * 统一记账面板的 Android 原生宿主。
 *
 * <p>只持有窗口、专用 FlutterEngine、通道、照片 detour、保存/新建后台任务与系统
 * 生命周期胶水；会话状态、ACK 超时与释放幂等由 [RecordPanelState] 唯一裁决。
 * 所有窗口/状态操作在主线程串行执行；IO、保存与照片压缩各自使用守护单线程池，
 * 服务销毁不打断在途保存。
 */
object RecordPanelHost {
    private const val CHANNEL = "rstar/record_panel"
    private const val PLATFORM_CHANNEL = "flutter/platform"
    private const val PANEL_LIBRARY = "package:rstar_flutter/main.dart"
    private const val PANEL_ENTRYPOINT = "recordPanelMain"
    private const val PROTOCOL = 1
    private const val PAYLOAD_VERSION = 2
    private const val DEBUG_ACTION = "com.cxincx.rstar.RECORD_PANEL_DEBUG"
    private const val ENGINE_START_TIMEOUT_MS = 120_000L
    private const val HIDDEN_ENGINE_RELEASE_DELAY_MS = 5L * 60L * 1000L

    private val main = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "rstar-panel-io").apply { isDaemon = true }
    }
    private val saveExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "rstar-panel-save").apply { isDaemon = true }
    }
    private val mediaExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "rstar-panel-media").apply { isDaemon = true }
    }

    private val state = RecordPanelState()
    private var serviceRef: RstarAccessibilityService? = null
    private var appContext: Context? = null
    private var isDebuggable = false

    private var root: PanelRoot? = null
    private var scrimView: View? = null
    private var flutterLayer: FrameLayout? = null
    private var loadingShell: FrameLayout? = null
    private var loadingCard: LinearLayout? = null
    private var loadingText: TextView? = null
    private var loadingCancel: TextView? = null
    private var errorShell: FrameLayout? = null
    private var errorCard: LinearLayout? = null
    private var errorTitle: TextView? = null
    private var errorMessage: TextView? = null
    private var errorButtons: LinearLayout? = null
    private var errorRetry: TextView? = null
    private var errorClose: TextView? = null
    private var windowParams: WindowManager.LayoutParams? = null
    private var rootAttached = false

    private var engine: FlutterEngine? = null
    private var engineLifecycleListener: FlutterEngine.EngineLifecycleListener? = null
    private var channel: MethodChannel? = null
    private var platformChannel: MethodChannel? = null
    private var flutterView: FlutterView? = null
    private var destroyingEngine = false
    private var lifecycleSuspended = true

    private var loadSeq = 0L
    private var pendingLoad: PendingLoad? = null
    private var sessionToken = ""
    private var activePayload: JSONObject? = null
    private var payloadJson = ""
    private var payloadVersion = 0
    private var activeBookId = 0L
    private var currentLang = "zh"
    private var currentErrorKind = RecordPanelState.ErrorKind.NONE
    private var lastSentImeBottomPx = 0
    private var lastImeDiagAt = 0L

    private var photosById = LinkedHashMap<Long, PhotoEntry>()
    private var nextPhotoSeq = 0
    private var nextPhotoId = 0L
    private var pendingPhoto: PendingPhoto? = null
    private var photoResultExtras = HashMap<Long, PhotoResultExtra>()
    private val operationTokens = HashMap<Long, String>()
    private val orphanNotifyOperations = HashSet<Long>()

    private var loadingCancelRunnable: Runnable? = null
    private var openTimeoutRunnable: Runnable? = null
    private var backTimeoutRunnable: Runnable? = null
    private var closeTimeoutRunnable: Runnable? = null
    private var commandAcceptRunnable: Runnable? = null
    private var photoTimeoutRunnable: Runnable? = null
    private var loadingHardTimeoutRunnable: Runnable? = null
    private var shellFrameListener: ViewTreeObserver.OnPreDrawListener? = null
    private var shellFrameFallback: Runnable? = null
    private var imeObserverRunnable: Runnable? = null
    private var hiddenEngineReleaseRunnable: Runnable? = null

    private var systemReceiver: BroadcastReceiver? = null
    private var systemReceiverRegistered = false
    private var debugReceiver: BroadcastReceiver? = null
    private var trimCallbacksRegistered = false
    private var debugFlags = java.util.Collections.synchronizedSet(LinkedHashSet<String>())

    private class PendingLoad(
        val seq: Long,
        val draftId: Long,
        val requestedAtMs: Long,
        val retry: Boolean,
    )

    private class PhotoEntry(val photoId: Long, val seq: Int, val file: File)

    private class PhotoResultExtra(val photoId: Long, val path: String)

    private class PendingPhoto(
        val requestId: Long,
        val sessionId: Long,
        val busToken: String,
        val source: String,
    ) {
        var tempPath: String? = null
        var photoId = 0L
        var seq = 0
    }

    private class PanelRoot(context: Context) : FrameLayout(context) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            if (event.keyCode == KeyEvent.KEYCODE_BACK) {
                if (event.action == KeyEvent.ACTION_UP) RecordPanelHost.onBackKey()
                return true
            }
            return super.dispatchKeyEvent(event)
        }

        override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
            super.onWindowFocusChanged(hasWindowFocus)
            RecordPanelHost.onRootFocusChanged(hasWindowFocus)
        }
    }

    private val trimCallbacks = object : ComponentCallbacks2 {
        override fun onTrimMemory(level: Int) {
            if (Looper.myLooper() != Looper.getMainLooper()) {
                main.post { onTrimMemory(level) }
                return
            }
            if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) {
                appContext?.let { AutoOcr.releaseIfIdle(it, "TrimMemory") }
            }
            val hidden = state.getPhase() == RecordPanelState.Phase.HIDDEN
            val releaseHiddenEngine =
                level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND ||
                    level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW
            if (hidden && releaseHiddenEngine) {
                cancelHiddenEngineRelease()
                if (engine != null) {
                    destroyEngine()
                    state.resetEngine()
                }
            } else if (!hidden) {
                forwardMemoryPressure()
            }
        }

        override fun onConfigurationChanged(newConfig: Configuration) {}

        override fun onLowMemory() {
            onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE)
        }
    }

    /** 服务连接时登记上下文、系统监听与 debug-only 注入入口。 */
    @JvmStatic
    fun onServiceConnected(service: RstarAccessibilityService) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onServiceConnected(service) }
            return
        }
        val app = service.applicationContext
        serviceRef = service
        appContext = app
        isDebuggable = (app.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        app.deleteSharedPreferences("auto_panel")
        registerSystemReceiver(app)
        registerTrimCallbacks(app)
        registerDebugReceiver(app)
        DiagLog.line(app, "panel host connected debug=$isDebuggable")
    }

    /** 悬浮窗入口；同一时刻新面板替换旧面板，旧草稿不删除。 */
    @JvmStatic
    fun show(service: RstarAccessibilityService, draftId: Long) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { show(service, draftId) }
            return
        }
        if (RstarAccessibilityService.sInstance !== service) return
        cancelHiddenEngineRelease()
        val app = service.applicationContext
        serviceRef = service
        appContext = app
        isDebuggable = (app.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        registerSystemReceiver(app)
        registerTrimCallbacks(app)
        registerDebugReceiver(app)

        val now = nowMs()
        if (state.getPhase() != RecordPanelState.Phase.HIDDEN) {
            val oldToken = sessionToken
            val fx = state.hardRelease("replaced", now)
            applyEffects(fx, oldToken)
        }
        cancelAllTimers()
        cancelShellFrameWait()
        loadSeq += 1L
        pendingLoad = null
        sessionToken = PanelPhotoStore.newToken()
        activePayload = null
        payloadJson = ""
        payloadVersion = 0
        activeBookId = 0L
        currentErrorKind = RecordPanelState.ErrorKind.NONE
        photosById = LinkedHashMap()
        nextPhotoSeq = 0
        nextPhotoId = 0L
        pendingPhoto = null
        photoResultExtras = HashMap()

        val seq = loadSeq
        pendingLoad = PendingLoad(seq, draftId, now, false)
        try {
            ioExecutor.execute {
                val json = try {
                    service.nativePanelData(draftId)
                } catch (t: Throwable) {
                    DiagLog.line(app, "panel data failed kind=${t.javaClass.simpleName}")
                    null
                }
                main.post { onPanelDataLoaded(seq, service, draftId, now, json) }
            }
        } catch (_: RejectedExecutionException) {
            pendingLoad = null
        }
    }

    /** 旧 AutoOcr 关闭既有面板的入口：非破坏关闭，不弹待确认通知。 */
    @JvmStatic
    fun dismiss(service: RstarAccessibilityService) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { dismiss(service) }
            return
        }
        if (serviceRef != null && serviceRef !== service) return
        loadSeq += 1L
        pendingLoad = null
        if (state.getPhase() != RecordPanelState.Phase.HIDDEN) {
            val token = sessionToken
            val fx = state.hardRelease("dismiss_request", nowMs())
            applyEffects(fx, token)
        }
    }

    /** 服务销毁：立即撤窗、注销监听并销毁暖 engine；在途保存不打断。 */
    @JvmStatic
    fun release(service: RstarAccessibilityService) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { release(service) }
            return
        }
        if (serviceRef != null && serviceRef !== service) return
        loadSeq += 1L
        pendingLoad = null
        if (state.getPhase() != RecordPanelState.Phase.HIDDEN) {
            val token = sessionToken
            val fx = state.hardRelease("service_destroy", nowMs())
            applyEffects(fx, token)
        } else {
            cancelHostPendingPhoto(0L)
            cancelAllTimers()
            cancelShellFrameWait()
            removeRootFromWindow(true)
            detachFlutterViewOnly()
            resetHostSessionFields()
        }
        destroyEngine()
        state.resetEngine()
        unregisterSystemReceiver()
        unregisterTrimCallbacks()
        unregisterDebugReceiver()
        serviceRef = null
    }

    // ---- 数据读取与 payload ----

    private fun onPanelDataLoaded(
        seq: Long,
        service: RstarAccessibilityService,
        draftId: Long,
        requestedAtMs: Long,
        json: String?,
    ) {
        val pending = pendingLoad
        if (seq != loadSeq || pending == null || pending.seq != seq) return
        if (serviceRef !== service) return
        if (RstarAccessibilityService.sInstance !== service && !pending.retry) return
        pendingLoad = null
        if (isKeyguardLocked()) {
            if (pending.retry) degradeLoadingSession(sessionToken)
            else degradeNoShellForRequest(draftId)
            return
        }
        if (json.isNullOrEmpty()) {
            DiagLog.line(appContext, "panel data empty retry=${pending.retry}")
            if (pending.retry) degradeLoadingSession(sessionToken)
            else degradeNoShellForRequest(draftId)
            return
        }
        val obj = preparePayload(draftId, json, pending.retry)
        if (obj == null) {
            DiagLog.line(appContext, "panel payload rejected retry=${pending.retry}")
            if (pending.retry) degradeLoadingSession(sessionToken)
            else degradeNoShellForRequest(draftId)
            return
        }
        val now = nowMs()
        val quick = obj.optBoolean("quick", false)
        activePayload = obj
        payloadVersion = PAYLOAD_VERSION
        payloadJson = obj.toString()
        activeBookId = obj.optLong("bookId", 0L)
        val app = prepareCurrentLang(obj)

        if (pending.retry) {
            val sid = state.getSessionId()
            if (sid == 0L || state.getPhase() != RecordPanelState.Phase.LOADING) return
            state.markPayloadReady(sid, now)
            resetLoadingUiForRetry()
            if (!ensureRootAttached()) {
                degradeLoadingSession(sessionToken)
                return
            }
            applyA11y()
            awaitShellFrame(sid, sessionToken)
            return
        }
        val fx = state.startSession(draftId, quick, requestedAtMs, now)
        applyEffects(fx, sessionToken)
        val sid = state.getSessionId()
        if (sid == 0L) return
        scheduleLoadingCancel(sid)
        if (!attachNewRoot(sid, sessionToken, app)) {
            degradeLoadingSession(sessionToken)
            return
        }
        awaitShellFrame(sid, sessionToken)
    }

    private fun preparePayload(draftId: Long, json: String, retry: Boolean): JSONObject? {
        val obj = try {
            JSONObject(json)
        } catch (_: Throwable) {
            DiagLog.line(appContext, "panel payload parse failed")
            return null
        }
        if (obj.optInt("protocolVersion", -1) != PROTOCOL) {
            DiagLog.line(appContext, "panel payload protocol mismatch")
            return null
        }
        if (obj.optInt("schemaVersion", -1) != PAYLOAD_VERSION) {
            DiagLog.line(appContext, "panel payload schema mismatch")
            return null
        }
        if (obj.optLong("panelOpenMs", 0L) <= 0L) {
            DiagLog.line(appContext, "panel payload openMs missing")
            return null
        }
        if (obj.optLong("draftId", -1L) != draftId) {
            DiagLog.line(appContext, "panel payload draft mismatch")
            return null
        }
        val quick = obj.optBoolean("quick", false)
        if (quick != (draftId == 0L)) {
            DiagLog.line(appContext, "panel payload quick mismatch")
            return null
        }
        if (quick && obj.optLong("bookId", 0L) <= 0L) {
            DiagLog.line(appContext, "panel payload book missing")
            return null
        }
        val app = obj.optJSONObject("appearance")
        if (app == null) {
            DiagLog.line(appContext, "panel payload appearance missing")
            return null
        }
        enrichAppearance(obj, app)
        if (retry) {
            val snap = state.getRetrySnapshot()
            if (snap != null) applyRetrySnapshot(obj, snap)
        }
        obj.put("appearance", app)
        return obj
    }

    private fun prepareCurrentLang(obj: JSONObject): Context {
        val app = obj.optJSONObject("appearance")
        currentLang = app?.optString("lang", "zh")?.let { PlatformAppearance.normalizeEffectiveLangTag(it) } ?: "zh"
        return localizedContext() ?: (appContext ?: serviceRef!!)
    }

    private fun enrichAppearance(obj: JSONObject, app: JSONObject) {
        val appLang = app.optString("appLanguage", "system")
        val fallback = app.optString("lang", obj.optString("lang", "zh"))
        val effective = PlatformAppearance.effectiveLangFor(
            appLang,
            fallback,
            PlatformAppearance.systemLanguageTag(),
        )
        app.put("lang", effective)
        obj.put("lang", effective)
        val ctx = appContext ?: serviceRef
        val accent = PlatformAppearance.systemAccentColor(ctx)
        if (accent == null) app.put("systemAccent", JSONObject.NULL) else app.put("systemAccent", accent)
        app.put("systemDark", PlatformAppearance.systemDark(ctx))
        app.put("systemFontScale", PlatformAppearance.systemFontScale(ctx).toDouble())
    }

    private fun applyRetrySnapshot(obj: JSONObject, snap: RecordPanelState.SaveSnapshot) {
        obj.put("kind", snap.kind)
        obj.put("amountCents", snap.amountCents)
        obj.put("timeMs", snap.occurredAtMs)
        obj.put("accountId", snap.accountId)
        obj.put("targetAccountId", snap.targetAccountId)
        obj.put("remark", snap.remark)
        obj.put("categoryId", snap.categoryId)
        obj.put("categoryExplicit", snap.categoryExplicit)
        val photos = JSONArray()
        for (id in snap.photoIds) {
            val entry = photosById[id]
            if (entry != null && entry.file.isFile) {
                val item = JSONObject()
                item.put("photoId", id)
                item.put("path", entry.file.absolutePath)
                photos.put(item)
            }
        }
        obj.put("photos", photos)
    }

    private fun degradeNoShellForRequest(draftId: Long) {
        if (draftId != 0L) notifyDraftPending()
    }

    private fun degradeLoadingSession(token: String) {
        if (state.getPhase() == RecordPanelState.Phase.LOADING) {
            val fx = state.cancelLoading(nowMs())
            applyEffects(fx, token)
        }
    }

    // ---- 窗口与 shell ----

    private fun attachNewRoot(sessionId: Long, token: String, localized: Context): Boolean {
        val service = serviceRef ?: return false
        if (!buildRootIfNeeded(service)) return false
        resetLoadingUiForRetry()
        val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager ?: return false
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED or
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.BOTTOM
            // 全 API 统一不缩放窗口：API < 30 仍由宿主 computeImeBottomPx 单路下发 IME 高度，
            // 避免窗口缩小导致 Dart 侧 MediaQuery 高度失真与 insets 双扣（ADR-0111）。
            softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
        }
        windowParams = params
        if (dbg("window_fail")) return false
        return try {
            wm.addView(root, params)
            rootAttached = true
            startImeObserverIfNeeded()
            appContext?.let { ctx ->
                try {
                    mediaExecutor.execute {
                        PanelPhotoStore.purgeStaleSessions(
                            ctx.filesDir,
                            ctx.cacheDir,
                        )
                    }
                } catch (_: RejectedExecutionException) {
                    // 清理失败不阻塞面板
                }
            }
            true
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel addView failed kind=${t.javaClass.simpleName}")
            rootAttached = false
            false
        }
    }

    private fun ensureRootAttached(): Boolean {
        val r = root ?: return false
        if (rootAttached && r.isAttachedToWindow) {
            resumeEngine()
            return true
        }
        val service = serviceRef ?: return false
        val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager ?: return false
        val params = windowParams ?: return false
        setRootFocusable(shouldRootBeFocusable())
        return try {
            wm.addView(r, params)
            rootAttached = true
            startImeObserverIfNeeded()
            r.requestLayout()
            r.invalidate()
            r.post {
                if (rootAttached && root === r) {
                    resumeEngine()
                    observeImeIfNeeded()
                }
            }
            true
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel reattach failed kind=${t.javaClass.simpleName}")
            rootAttached = false
            false
        }
    }

    /**
     * 加载/冷启动 engine 期间保持窗口不可获焦，避免主线程被 Flutter 初始化阻塞时
     * WindowManager 派发的 FocusEvent 等待超时触发 ANR；engine 就绪或错误壳出现后再放开。
     */
    private fun setRootFocusable(focusable: Boolean) {
        val params = windowParams ?: return
        val flag = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
        val wantNotFocusable = !focusable
        val currentlyNotFocusable = (params.flags and flag) != 0
        if (currentlyNotFocusable == wantNotFocusable) return
        params.flags = if (wantNotFocusable) {
            params.flags or flag
        } else {
            params.flags and flag.inv()
        }
        val r = root ?: return
        if (!rootAttached) return
        val wm = serviceRef?.getSystemService(Context.WINDOW_SERVICE) as? WindowManager ?: return
        try {
            wm.updateViewLayout(r, params)
            if (focusable) r.requestApplyInsets()
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel focus update failed kind=${t.javaClass.simpleName}")
        }
    }

    private fun shouldRootBeFocusable(): Boolean {
        if (state.getPhase() == RecordPanelState.Phase.ERROR_SHELL) return true
        return engine != null && state.isEngineReady() && !state.isEngineUnhealthy()
    }

    private fun buildRootIfNeeded(service: RstarAccessibilityService): Boolean {
        if (root != null) return true
        val r = PanelRoot(service)
        root = r
        val scrim = View(service).apply {
            isClickable = true
            contentDescription = null
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            setOnClickListener { onScrimClick() }
        }
        scrimView = scrim
        r.addView(
            scrim,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        val layer = FrameLayout(service).apply {
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        flutterLayer = layer
        r.addView(
            layer,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        val loading = FrameLayout(service).apply {
            isClickable = true
            contentDescription = null
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            setOnClickListener { }
        }
        loadingShell = loading
        val lCard = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
        }
        loadingCard = lCard
        val progress = ProgressBar(service).apply {
            isIndeterminate = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        lCard.addView(progress, LinearLayout.LayoutParams(dp(service, 32), dp(service, 32)))
        val lText = TextView(service).apply {
            gravity = Gravity.CENTER
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        loadingText = lText
        lCard.addView(
            lText,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(service, 12) },
        )
        val cancel = TextView(service).apply {
            gravity = Gravity.CENTER
            minHeight = dp(service, 48)
            minWidth = dp(service, 48)
            isClickable = true
            isFocusable = true
            visibility = View.GONE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            setOnClickListener { onLoadingCancelClick() }
        }
        loadingCancel = cancel
        lCard.addView(
            cancel,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(service, 12) },
        )
        loading.addView(
            lCard,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                gravity = Gravity.BOTTOM
                setMargins(dp(service, 12), 0, dp(service, 12), dp(service, 24))
            },
        )
        r.addView(
            loading,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )

        val error = FrameLayout(service).apply {
            isClickable = true
            contentDescription = null
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            visibility = View.GONE
            setOnClickListener { }
        }
        errorShell = error
        val eCard = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(service, 20), dp(service, 20), dp(service, 20), dp(service, 20))
        }
        errorCard = eCard
        val title = TextView(service).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            setTypeface(typeface, android.graphics.Typeface.BOLD)
            isFocusable = true
            isFocusableInTouchMode = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        errorTitle = title
        eCard.addView(
            title,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )
        val message = TextView(service).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
        }
        errorMessage = message
        eCard.addView(
            message,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(service, 8) },
        )
        val buttons = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
        }
        errorButtons = buttons
        val retry = TextView(service).apply {
            gravity = Gravity.CENTER
            minHeight = dp(service, 48)
            minWidth = dp(service, 48)
            isClickable = true
            isFocusable = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            setOnClickListener { onErrorRetryClick() }
        }
        errorRetry = retry
        buttons.addView(
            retry,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(service, 6)
            },
        )
        val close = TextView(service).apply {
            gravity = Gravity.CENTER
            minHeight = dp(service, 48)
            minWidth = dp(service, 48)
            isClickable = true
            isFocusable = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            setOnClickListener { onErrorCloseClick() }
        }
        errorClose = close
        buttons.addView(
            close,
            LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(service, 6)
            },
        )
        eCard.addView(
            buttons,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(service, 16) },
        )
        error.addView(
            eCard,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply {
                gravity = Gravity.BOTTOM
                setMargins(dp(service, 12), 0, dp(service, 12), dp(service, 24))
            },
        )
        r.addView(
            error,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        applyShellAppearance()
        return true
    }

    private fun resetLoadingUiForRetry() {
        loadingShell?.visibility = View.VISIBLE
        loadingCancel?.visibility = if (state.isCancelVisible()) View.VISIBLE else View.GONE
        errorShell?.visibility = View.GONE
        flutterLayer?.removeAllViews()
        flutterView = null
        currentErrorKind = RecordPanelState.ErrorKind.NONE
        applyShellAppearance()
    }

    private fun applyShellAppearance() {
        val ctx = appContext ?: serviceRef ?: return
        val service = serviceRef ?: return
        val dark = resolveDarkAppearance()
        val colors = PlatformAppearance.ShellColors.of(dark)
        scrimView?.setBackgroundColor(colors.scrim)
        loadingCard?.let { card ->
            card.background = roundedRect(service, colors.surface, 20, topOnly = true)
            card.setPadding(dp(service, 20), dp(service, 20), dp(service, 20), dp(service, 20))
        }
        loadingText?.let { t ->
            t.text = uiString(R.string.panel_loading)
            t.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            t.setTextColor(colors.textPrimary)
        }
        loadingCancel?.let { c ->
            val label = uiString(R.string.panel_loading_cancel)
            c.text = label
            c.contentDescription = label
            c.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            c.setTextColor(colors.accent)
            c.background = roundedRect(service, colors.accentSoft, 12)
            c.setPadding(dp(service, 16), dp(service, 10), dp(service, 16), dp(service, 10))
        }
        errorCard?.let { card ->
            card.background = roundedRect(service, colors.surface, 20, topOnly = true)
        }
        errorTitle?.setTextColor(colors.textPrimary)
        errorMessage?.setTextColor(colors.textSecondary)
        errorRetry?.let { b ->
            val label = uiString(R.string.panel_error_retry)
            b.text = label
            b.contentDescription = label
            b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            b.setTextColor(colors.onAccent)
            b.background = roundedRect(service, colors.accent, 12)
            b.setPadding(dp(service, 12), dp(service, 10), dp(service, 12), dp(service, 10))
        }
        errorClose?.let { b ->
            val label = uiString(R.string.panel_error_close)
            b.text = label
            b.contentDescription = label
            b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            b.setTextColor(colors.textPrimary)
            b.background = roundedRect(service, colors.fill, 12)
            b.setPadding(dp(service, 12), dp(service, 10), dp(service, 12), dp(service, 10))
        }
        if (errorShell?.visibility == View.VISIBLE) renderErrorCopy(currentErrorKind)
    }

    private fun roundedRect(ctx: Context, color: Int, radiusDp: Int, topOnly: Boolean = false): GradientDrawable {
        val r = dp(ctx, radiusDp).toFloat()
        return GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(color)
            if (topOnly) {
                cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
            } else {
                cornerRadius = r
            }
        }
    }

    private fun applyA11y() {
        val spec = state.getA11ySpec()
        root?.let { applyImportance(it, spec.root) }
        scrimView?.let { applyImportance(it, spec.scrim) }
        loadingShell?.let { v ->
            v.visibility = if (spec.loadingShellVisible) View.VISIBLE else View.GONE
            applyImportance(v, spec.loadingShell)
        }
        loadingCancel?.let { v ->
            v.visibility = if (spec.loadingCancelVisible) View.VISIBLE else View.GONE
            applyImportance(v, spec.loadingCancel)
        }
        errorShell?.let { v ->
            v.visibility = if (spec.errorShellVisible) View.VISIBLE else View.GONE
            applyImportance(v, spec.errorShell)
        }
        errorTitle?.let { v ->
            applyImportance(v, spec.errorTitle)
            v.accessibilityLiveRegion = if (spec.errorTitleLiveRegion) {
                View.ACCESSIBILITY_LIVE_REGION_POLITE
            } else {
                View.ACCESSIBILITY_LIVE_REGION_NONE
            }
        }
        errorMessage?.let { applyImportance(it, spec.errorMessage) }
        errorButtons?.let { applyImportance(it, spec.errorButtons) }
        errorRetry?.let { applyImportance(it, spec.errorButtons) }
        errorClose?.let { applyImportance(it, spec.errorButtons) }
        flutterView?.let { applyImportance(it, spec.flutterView) }
    }

    private fun applyImportance(view: View, importance: RecordPanelState.A11yImportance) {
        view.importantForAccessibility = when (importance) {
            RecordPanelState.A11yImportance.YES -> View.IMPORTANT_FOR_ACCESSIBILITY_YES
            RecordPanelState.A11yImportance.AUTO -> View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
            RecordPanelState.A11yImportance.NO,
            RecordPanelState.A11yImportance.REMOVED,
            -> View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
    }

    private fun showLoadingCancelButton() {
        loadingCancel?.visibility = View.VISIBLE
        applyA11y()
    }

    private fun hideLoadingShell() {
        loadingShell?.visibility = View.GONE
        loadingCancel?.visibility = View.GONE
    }

    private fun showErrorShell(kind: RecordPanelState.ErrorKind, updateOnly: Boolean) {
        val realKind = if (kind == RecordPanelState.ErrorKind.NONE) {
            RecordPanelState.ErrorKind.OPEN_FAILED
        } else {
            kind
        }
        currentErrorKind = realKind
        errorShell?.visibility = View.VISIBLE
        loadingShell?.visibility = View.GONE
        loadingCancel?.visibility = View.GONE
        renderErrorCopy(realKind)
        setRootFocusable(true)
        focusErrorTitle()
        DiagLog.line(appContext, "panel error shell kind=$realKind update=$updateOnly")
    }

    private fun renderErrorCopy(kind: RecordPanelState.ErrorKind) {
        val autoDraft = !state.isQuick() && state.getDraftId() != 0L
        val titleRes: Int
        val message: String
        val retryAllowed: Boolean
        when (kind) {
            RecordPanelState.ErrorKind.INTERACTIVE_LOST -> {
                titleRes = R.string.panel_error_title_lost
                message = uiString(R.string.panel_error_message_lost)
                retryAllowed = true
            }
            RecordPanelState.ErrorKind.SAVE_FAILED -> {
                titleRes = R.string.panel_error_title_save_failed
                message = uiString(R.string.panel_error_message_save_failed)
                retryAllowed = true
            }
            RecordPanelState.ErrorKind.SAVE_UNKNOWN -> {
                titleRes = R.string.panel_error_title_save_unknown
                message = if (autoDraft) {
                    uiString(R.string.panel_error_message_save_unknown_draft)
                } else {
                    uiString(R.string.panel_error_message_save_unknown)
                }
                retryAllowed = false
            }
            RecordPanelState.ErrorKind.OPEN_FAILED,
            RecordPanelState.ErrorKind.NONE,
            -> {
                titleRes = R.string.panel_error_title_open
                message = uiString(R.string.panel_error_message_open)
                retryAllowed = true
            }
        }
        val draftSuffix = if (autoDraft && kind != RecordPanelState.ErrorKind.SAVE_UNKNOWN) {
            "\n" + uiString(R.string.panel_error_draft_kept)
        } else {
            ""
        }
        errorTitle?.text = uiString(titleRes)
        errorMessage?.text = message + draftSuffix
        errorRetry?.visibility = if (retryAllowed) View.VISIBLE else View.GONE
        errorRetry?.isEnabled = retryAllowed
        errorClose?.visibility = View.VISIBLE
    }

    private fun focusErrorTitle() {
        val title = errorTitle ?: return
        title.post {
            if (state.getPhase() == RecordPanelState.Phase.ERROR_SHELL && title.isAttachedToWindow) {
                title.requestFocus()
                title.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, null)
                title.sendAccessibilityEvent(AccessibilityEvent.TYPE_VIEW_FOCUSED)
            }
        }
    }

    private fun hideErrorShell() {
        errorShell?.visibility = View.GONE
    }

    private fun removeRootFromWindow(detachRefs: Boolean) {
        stopImeObserver()
        cancelShellFrameWait()
        val service = serviceRef
        val r = root
        if (r != null && service != null) {
            val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (wm != null) {
                try {
                    wm.removeViewImmediate(r)
                } catch (_: Throwable) {
                    try {
                        wm.removeView(r)
                    } catch (_: Throwable) {
                        // 已移除
                    }
                }
            }
        }
        rootAttached = false
        if (detachRefs) {
            root = null
            scrimView = null
            flutterLayer = null
            loadingShell = null
            loadingCard = null
            loadingText = null
            loadingCancel = null
            errorShell = null
            errorCard = null
            errorTitle = null
            errorMessage = null
            errorButtons = null
            errorRetry = null
            errorClose = null
            windowParams = null
        }
    }

    private fun detachFlutterViewOnly() {
        val fv = flutterView
        flutterView = null
        if (fv != null) {
            try {
                fv.detachFromFlutterEngine()
            } catch (_: Throwable) {
                // engine 已销毁
            }
            try {
                (fv.parent as? ViewGroup)?.removeView(fv)
            } catch (_: Throwable) {
                // 已移除
            }
        }
        try {
            flutterLayer?.removeAllViews()
        } catch (_: Throwable) {
            // 已移除
        }
    }

    private fun onScrimClick() {
        if (state.getPhase() != RecordPanelState.Phase.INTERACTIVE) return
        val fx = state.gracefulClose("scrim", nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun onLoadingCancelClick() {
        if (state.getPhase() != RecordPanelState.Phase.LOADING) return
        val fx = state.cancelLoading(nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun onErrorRetryClick() {
        if (state.getPhase() != RecordPanelState.Phase.ERROR_SHELL) return
        if (state.getErrorKind() == RecordPanelState.ErrorKind.SAVE_UNKNOWN) return
        startRetryFromErrorShell()
    }

    private fun onErrorCloseClick() {
        if (state.getPhase() != RecordPanelState.Phase.ERROR_SHELL) return
        val fx = state.closeErrorShell(nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun startRetryFromErrorShell() {
        val now = nowMs()
        val draftId = state.getDraftId()
        val fx = state.retryFromErrorShell(now, now)
        if (fx.isEmpty()) return
        resetLoadingUiForRetry()
        applyEffects(fx, sessionToken)
        val sid = state.getSessionId()
        if (sid == 0L) return
        scheduleLoadingCancel(sid)
        loadSeq += 1L
        val seq = loadSeq
        pendingLoad = PendingLoad(seq, draftId, now, true)
        ioExecutor.execute {
            val json = try {
                serviceRef?.nativePanelData(draftId)
            } catch (t: Throwable) {
                DiagLog.line(appContext, "panel retry data failed kind=${t.javaClass.simpleName}")
                null
            }
            main.post {
                val service = serviceRef
                if (seq == loadSeq && pendingLoad?.seq == seq && service != null) {
                    onPanelDataLoaded(seq, service, draftId, now, json)
                }
            }
        }
    }

    // ---- 首帧、engine 与通道 ----

    private fun awaitShellFrame(sessionId: Long, token: String) {
        val r = root ?: return
        cancelShellFrameWait()
        val vto = r.viewTreeObserver
        val listener = object : ViewTreeObserver.OnPreDrawListener {
            override fun onPreDraw(): Boolean {
                if (vto.isAlive) vto.removeOnPreDrawListener(this)
                if (shellFrameListener === this) shellFrameListener = null
                cancelShellFrameFallback()
                onShellFirstFrame(sessionId, token)
                return true
            }
        }
        shellFrameListener = listener
        vto.addOnPreDrawListener(listener)
        val fallback = Runnable {
            if (shellFrameListener === listener) {
                if (vto.isAlive) vto.removeOnPreDrawListener(listener)
                shellFrameListener = null
                onShellFirstFrame(sessionId, token)
            }
        }
        shellFrameFallback = fallback
        main.postDelayed(fallback, 250L)
        r.requestLayout()
        r.invalidate()
    }

    private fun onShellFirstFrame(sessionId: Long, token: String) {
        if (state.getSessionId() != sessionId) return
        if (state.getPhase() != RecordPanelState.Phase.LOADING) return
        if (state.isShellRendered()) return
        val r = root ?: return
        if (!rootAttached || !r.isAttachedToWindow) return
        if (dbg("hw_unavailable") || !r.isHardwareAccelerated) {
            DiagLog.line(appContext, "panel hw unavailable")
            degradeLoadingSession(token)
            return
        }
        val fx = state.onShellRendered(sessionId, nowMs())
        applyEffects(fx, token)
    }

    private fun cancelShellFrameWait() {
        val vto = root?.viewTreeObserver
        shellFrameListener?.let { listener ->
            try {
                if (vto != null && vto.isAlive) vto.removeOnPreDrawListener(listener)
            } catch (_: Throwable) {
                // 已移除
            }
        }
        shellFrameListener = null
        cancelShellFrameFallback()
    }

    private fun cancelShellFrameFallback() {
        shellFrameFallback?.let { main.removeCallbacks(it) }
        shellFrameFallback = null
    }

    private fun startEngineForCurrentSession() {
        val sid = state.getSessionId()
        val token = sessionToken
        if (!state.canStartEngine(sid)) return
        val ctx = appContext ?: return
        if (dbg("engine_init_fail")) {
            failEngineCreation(sid, token)
            return
        }
        val existing = engine
        if (existing != null && state.isEngineReady() && !state.isEngineUnhealthy()) {
            attachWarmEngine(existing, sid, token)
            return
        }
        if (engine != null) {
            destroyEngine()
            state.resetEngine()
        }
        setRootFocusable(false)
        scheduleLoadingHardTimeout(sid)
        DiagLog.line(appContext, "panel engine start session=$sid")
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(ctx)
            loader.ensureInitializationCompleteAsync(
                ctx,
                null,
                main,
                Runnable {
                    if (state.getSessionId() != sid || sessionToken != token) return@Runnable
                    if (!state.canStartEngine(sid)) return@Runnable
                    val app = appContext ?: return@Runnable
                    scheduleLoadingHardTimeout(sid)
                    createFreshEngine(app, sid, token)
                },
            )
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel loader failed kind=${t.javaClass.simpleName}")
            failEngineCreation(sid, token)
        }
    }

    private fun createFreshEngine(ctx: Context, sid: Long, token: String) {
        if (!state.canStartEngine(sid)) return
        var newEngine: FlutterEngine? = null
        try {
            scheduleLoadingHardTimeout(sid)
            val eng = FlutterEngine(ctx, null, false)
            scheduleLoadingHardTimeout(sid)
            newEngine = eng
            engine = eng
            val recordChannel = MethodChannel(eng.dartExecutor.binaryMessenger, CHANNEL)
            recordChannel.setMethodCallHandler { call, result -> handleDartCall(call, result) }
            channel = recordChannel
            val plat = MethodChannel(
                eng.dartExecutor.binaryMessenger,
                PLATFORM_CHANNEL,
                JSONMethodCodec.INSTANCE,
            )
            plat.setMethodCallHandler { call, result -> handlePlatformCall(call, result) }
            platformChannel = plat
            val listener = object : FlutterEngine.EngineLifecycleListener {
                override fun onPreEngineRestart() {
                    onEngineLifecycleLost(eng)
                }

                override fun onEngineWillDestroy() {
                    onEngineLifecycleLost(eng)
                }
            }
            engineLifecycleListener = listener
            eng.addEngineLifecycleListener(listener)
            attachFlutterView(eng)
            scheduleLoadingHardTimeout(sid)
            val attachFx = state.onEngineAttached(sid, true, nowMs())
            applyEffects(attachFx, token)
            eng.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                    PANEL_LIBRARY,
                    PANEL_ENTRYPOINT,
                ),
            )
            scheduleLoadingHardTimeout(sid)
            resumeEngine(force = true)
            setRootFocusable(true)
            DiagLog.line(appContext, "panel engine created session=$sid")
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel engine create failed kind=${t.javaClass.simpleName}")
            if (newEngine != null) destroyEngine()
            failEngineCreation(sid, token)
        }
    }

    private fun attachWarmEngine(eng: FlutterEngine, sid: Long, token: String) {
        try {
            setRootFocusable(true)
            attachFlutterView(eng)
            val attachFx = state.onEngineAttached(sid, false, nowMs())
            applyEffects(attachFx, token)
            resumeEngine(force = true)
            val openFx = state.takeOpenToSend(sid, nowMs())
            applyEffects(openFx, token)
            DiagLog.line(appContext, "panel engine warm session=$sid")
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel warm attach failed kind=${t.javaClass.simpleName}")
            detachFlutterViewOnly()
            destroyEngine()
            failEngineCreation(sid, token)
        }
    }

    private fun attachFlutterView(eng: FlutterEngine) {
        val ctx = appContext ?: throw IllegalStateException("no context")
        val texture = FlutterTextureView(ctx).apply { setOpaque(false) }
        val fv = FlutterView(ctx, texture)
        fv.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        fv.attachToFlutterEngine(eng)
        flutterView = fv
        val layer = flutterLayer ?: throw IllegalStateException("no flutter layer")
        layer.addView(
            fv,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        lifecycleSuspended = true
    }

    private fun failEngineCreation(sid: Long, token: String) {
        val fx = state.onEngineCreateFailed(sid, nowMs())
        applyEffects(fx, token)
    }

    private fun onEngineLifecycleLost(eng: FlutterEngine) {
        if (destroyingEngine || engine !== eng) return
        main.post {
            if (destroyingEngine || engine !== eng) return@post
            val sid = state.getSessionId()
            if (sid != 0L && state.getPhase() != RecordPanelState.Phase.HIDDEN) {
                handleEngineLostSignal()
            } else {
                clearEngineRefsWithoutDestroy(eng)
                state.resetEngine()
            }
        }
    }

    private fun clearEngineRefsWithoutDestroy(eng: FlutterEngine) {
        if (engine !== eng) return
        val ch = channel
        val pch = platformChannel
        val listener = engineLifecycleListener
        channel = null
        platformChannel = null
        engineLifecycleListener = null
        engine = null
        try {
            ch?.setMethodCallHandler(null)
        } catch (_: Throwable) {
            // 忽略
        }
        try {
            pch?.setMethodCallHandler(null)
        } catch (_: Throwable) {
            // 忽略
        }
        if (listener != null) {
            try {
                eng.removeEngineLifecycleListener(listener)
            } catch (_: Throwable) {
                // 忽略
            }
        }
        detachFlutterViewOnly()
        lifecycleSuspended = true
    }

    private fun destroyEngine() {
        cancelHiddenEngineRelease()
        val eng = engine
        if (eng == null) {
            detachFlutterViewOnly()
            lifecycleSuspended = true
            return
        }
        val listener = engineLifecycleListener
        val ch = channel
        val pch = platformChannel
        destroyingEngine = true
        engine = null
        channel = null
        platformChannel = null
        engineLifecycleListener = null
        detachFlutterViewOnly()
        try {
            ch?.setMethodCallHandler(null)
        } catch (_: Throwable) {
            // 忽略
        }
        try {
            pch?.setMethodCallHandler(null)
        } catch (_: Throwable) {
            // 忽略
        }
        if (listener != null) {
            try {
                eng.removeEngineLifecycleListener(listener)
            } catch (_: Throwable) {
                // 忽略
            }
        }
        try {
            eng.lifecycleChannel.appIsDetached()
        } catch (_: Throwable) {
            // engine 可能已销毁
        }
        try {
            eng.destroy()
        } catch (_: Throwable) {
            // 忽略销毁异常
        }
        destroyingEngine = false
        lifecycleSuspended = true
    }

    private fun syncHiddenEngineRelease() {
        if (state.getPhase() != RecordPanelState.Phase.HIDDEN || engine == null) {
            cancelHiddenEngineRelease()
            return
        }
        if (hiddenEngineReleaseRunnable != null) return
        val runnable = Runnable {
            hiddenEngineReleaseRunnable = null
            if (state.getPhase() != RecordPanelState.Phase.HIDDEN || engine == null) {
                return@Runnable
            }
            destroyEngine()
            state.resetEngine()
        }
        hiddenEngineReleaseRunnable = runnable
        main.postDelayed(runnable, HIDDEN_ENGINE_RELEASE_DELAY_MS)
    }

    private fun cancelHiddenEngineRelease() {
        hiddenEngineReleaseRunnable?.let { main.removeCallbacks(it) }
        hiddenEngineReleaseRunnable = null
    }

    private fun resumeEngine(force: Boolean = false) {
        val eng = engine ?: return
        val fv = flutterView ?: return
        if (!force && !lifecycleSuspended) return
        lifecycleSuspended = false
        try {
            fv.visibility = View.VISIBLE
        } catch (_: Throwable) {
            // 视图已移除
        }
        try {
            eng.renderer.restoreSurfaceProducers()
            eng.lifecycleChannel.appIsResumed()
            eng.lifecycleChannel.aWindowIsFocused()
        } catch (_: Throwable) {
            // engine 正在销毁
        }
    }

    private fun suspendEngine() {
        if (lifecycleSuspended) return
        lifecycleSuspended = true
        val eng = engine ?: return
        try {
            flutterView?.visibility = View.GONE
        } catch (_: Throwable) {
            // 视图已移除
        }
        try {
            eng.lifecycleChannel.noWindowsAreFocused()
            eng.lifecycleChannel.appIsInactive()
            eng.lifecycleChannel.appIsPaused()
            eng.systemChannel.sendMemoryPressureWarning()
        } catch (_: Throwable) {
            // engine 正在销毁
        }
    }

    private fun onRootFocusChanged(hasFocus: Boolean) {
        if (hasFocus) {
            if (rootAttached && state.getPhase() != RecordPanelState.Phase.HIDDEN) resumeEngine()
        } else if (engine != null && state.getPhase() != RecordPanelState.Phase.HIDDEN) {
            suspendEngine()
        }
    }

    private fun forwardMemoryPressure() {
        try {
            engine?.systemChannel?.sendMemoryPressureWarning()
        } catch (_: Throwable) {
            // engine 不存在或正在销毁
        }
    }

    private fun handleEngineLostSignal() {
        val sid = state.getSessionId()
        if (sid == 0L || state.getPhase() == RecordPanelState.Phase.HIDDEN) return
        val fx = state.onEngineLost(sid, nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun handleDartCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments
        val map = toMap(args)
        when (call.method) {
            "overlayReady" -> {
                if (dbg("open_timeout")) {
                    result.success(null)
                    return
                }
                val fx = state.onOverlayReady(nowMs())
                applyEffects(fx, sessionToken)
                result.success(null)
            }
            "interactive" -> {
                val sessionId = asLong(map["sessionId"])
                val fx = state.onInteractive(sessionId, nowMs())
                val accepted = fx.removeLoadingShell
                applyEffects(fx, sessionToken)
                result.success(null)
                if (accepted && dbg("engine_lost_signal")) handleEngineLostSignal()
            }
            "backHandled" -> {
                if (dbg("engine_lost_ack")) {
                    result.success(null)
                    return
                }
                val sessionId = asLong(map["sessionId"])
                val backToken = asLong(map["backToken"])
                if (state.onBackHandled(sessionId, backToken)) {
                    cancelBackTimeout()
                    DiagLog.line(appContext, "panel back handled session=$sessionId")
                }
                result.success(null)
            }
            "closeAck" -> {
                if (dbg("close_ack_timeout")) {
                    result.success(null)
                    return
                }
                val sessionId = asLong(map["sessionId"])
                val fx = state.onCloseAck(sessionId, nowMs())
                applyEffects(fx, sessionToken)
                result.success(null)
            }
            "command" -> handleCommand(map, result)
            else -> result.notImplemented()
        }
    }

    private fun handlePlatformCall(call: MethodCall, result: MethodChannel.Result) {
        if (state.getPhase() == RecordPanelState.Phase.HIDDEN) {
            result.success(null)
            return
        }
        val ctx = appContext ?: serviceRef
        try {
            when (call.method) {
                "Clipboard.setData" -> {
                    val args = call.arguments
                    val text = when (args) {
                        is JSONObject -> args.optString("text", "")
                        is Map<*, *> -> args["text"] as? String ?: ""
                        else -> ""
                    }
                    val cm = ctx?.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    if (cm != null) {
                        cm.setPrimaryClip(ClipData.newPlainText("text", text))
                    }
                    result.success(null)
                }
                "Clipboard.getData" -> {
                    val text = readClipboard(ctx)
                    if (text == null) {
                        result.success(null)
                    } else {
                        result.success(mapOf("text" to text))
                    }
                }
                "Clipboard.hasStrings" -> {
                    val has = readClipboard(ctx) != null
                    result.success(mapOf("value" to has))
                }
                "Clipboard.clear" -> {
                    val cm = ctx?.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.clearPrimaryClip()
                    result.success(null)
                }
                else -> result.success(null)
            }
        } catch (t: Throwable) {
            DiagLog.line(ctx, "panel platform call failed kind=${t.javaClass.simpleName}")
            result.success(null)
        }
    }

    private fun readClipboard(ctx: Context?): String? {
        val cm = ctx?.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return null
        return try {
            val clip = cm.primaryClip ?: return null
            if (clip.itemCount == 0) return null
            clip.getItemAt(0).coerceToText(ctx)?.toString()
        } catch (_: Throwable) {
            null
        }
    }

    // ---- 命令处理 ----

    private fun handleCommand(map: Map<String, Any?>, result: MethodChannel.Result) {
        val sessionId = asLong(map["sessionId"])
        val requestId = asLong(map["requestId"])
        val type = map["type"] as? String
        val body = toMap(map["body"])
        var snapshot: RecordPanelState.SaveSnapshot? = null
        var photoSource: String? = null
        if (type == "save") {
            snapshot = buildSaveSnapshot(body)
            if (snapshot == null) {
                replyDecision(result, false, "invalid_args")
                return
            }
        } else if (type == "pickPhoto") {
            photoSource = (body["source"] as? String) ?: (body["photoSource"] as? String)
        }
        val now = nowMs()
        val decision = state.onCommand(
            RecordPanelState.CommandRequest(sessionId, requestId, type, snapshot, photoSource),
            now,
        )
        if (!decision.accepted) {
            replyDecision(result, false, decision.rejectCode ?: "rejected")
            return
        }
        val armed = state.armCommandAccept(sessionId, requestId, now)
        if (armed) scheduleCommandAcceptTimeout(sessionId)
        replyDecision(result, true, null)
        if (armed) {
            state.completeCommandAccept(sessionId, requestId)
            cancelCommandAcceptTimeout()
        }
        if (decision.startSave) startSaveOperation(decision.operationId)
        if (decision.startDiscard) startDiscardOperation(sessionId)
        if (decision.startPhoto) {
            launchPhoto(sessionId, requestId, decision.photoSource ?: photoSource ?: "")
        }
        if (decision.startCreateGroup) {
            startCreateCategoryCommand(
                sessionId,
                requestId,
                "createGroup",
                body,
            )
        }
        if (decision.startCreateCategory) {
            startCreateCategoryCommand(
                sessionId,
                requestId,
                "createCategory",
                body,
            )
        }
        if (!decision.effects.isEmpty()) {
            if (decision.showDraftSavedToast) {
                // 文案与 Toast 由 effects.showDraftSavedToast 统一触发，避免重复。
            }
            applyEffects(decision.effects, sessionToken)
        }
    }

    private fun replyDecision(result: MethodChannel.Result, accepted: Boolean, rejectCode: String?) {
        val out = HashMap<String, Any?>()
        out["accepted"] = accepted
        if (!accepted) out["reject"] = rejectCode ?: "rejected"
        result.success(out)
    }

    private fun buildSaveSnapshot(body: Map<String, Any?>): RecordPanelState.SaveSnapshot? {
        val kind = asLong(body["kind"])
        val amount = asLong(body["amountCents"])
        val categoryId = asLong(body["categoryId"])
        val categoryExplicit = body["categoryExplicit"] as? Boolean ?: false
        val accountId = asLong(body["accountId"])
        val targetAccountId = asLong(body["targetAccountId"])
        val remark = body["remark"] as? String ?: ""
        val rawPhotos = body["photoIds"]
        val photoValues: List<Any?> = when (rawPhotos) {
            null -> emptyList()
            is List<*> -> rawPhotos
            is JSONArray -> (0 until rawPhotos.length()).map { rawPhotos.opt(it) }
            else -> return null
        }
        if (photoValues.size > PanelPhotoStore.MAX_PANEL_PHOTOS) return null
        val photoIds = LongArray(photoValues.size)
        val seen = HashSet<Long>()
        val manifestItems = ArrayList<String>(photoValues.size)
        for ((index, value) in photoValues.withIndex()) {
            val id = asLongOrNull(value) ?: return null
            if (!seen.add(id)) return null
            val entry = photosById[id] ?: return null
            if (!entry.file.isFile) return null
            photoIds[index] = id
            manifestItems.add("\"$sessionToken/${entry.seq}.jpg\"")
        }
        val panelOpenMs = activePayload?.optLong("panelOpenMs", 0L) ?: 0L
        var occurredAtMs = asLong(body["occurredAtMs"])
        if (occurredAtMs <= 0L) occurredAtMs = asLong(body["timeMs"])
        if (occurredAtMs <= 0L) occurredAtMs = panelOpenMs
        if (occurredAtMs <= 0L) return null
        val localDate = try {
            PanelTime.localDate(occurredAtMs, TimeZone.getDefault())
        } catch (_: Throwable) {
            return null
        }
        val quick = activePayload?.optBoolean("quick", false) ?: false
        val bookId = activeBookId
        if (quick && bookId <= 0L) return null
        val photosJson = if (manifestItems.isEmpty()) {
            ""
        } else {
            "{\"s\":[" + manifestItems.joinToString(",") + "]}"
        }
        return RecordPanelState.SaveSnapshot(
            kind,
            amount,
            categoryId,
            accountId,
            targetAccountId,
            remark,
            photoIds,
            occurredAtMs,
            localDate,
            bookId,
            photosJson,
            categoryExplicit,
        )
    }

    private fun startSaveOperation(operationId: Long) {
        val op = state.getActiveSaveOperation() ?: return
        if (op.operationId != operationId) return
        val svc = serviceRef ?: run {
            completeSaveOperation(operationId, RecordPanelState.SaveOutcome.UNKNOWN, 0)
            return
        }
        val app = appContext
        val token = sessionToken
        operationTokens[operationId] = token
        val snapshot = op.snapshot
        val quick = op.quick
        val draftId = op.draftId
        try {
            saveExecutor.execute {
                var outcome = RecordPanelState.SaveOutcome.UNKNOWN
                var code = 0
                try {
                    if (dbg("save_throw")) throw IllegalStateException("debug save throw")
                    if (dbg("save_unknown")) {
                        outcome = RecordPanelState.SaveOutcome.UNKNOWN
                    } else if (dbg("save_fail")) {
                        outcome = RecordPanelState.SaveOutcome.FAILED
                        code = 1
                    } else if (quick) {
                        val dbPath = File(app!!.filesDir, "ledger.db").absolutePath
                        val raw = QuickEntry.nativeQuickConfirm(
                            dbPath,
                            snapshot.bookId,
                            snapshot.kind.toInt(),
                            snapshot.amountCents,
                            snapshot.categoryId,
                            snapshot.accountId,
                            snapshot.targetAccountId,
                            snapshot.remark,
                            snapshot.photosJson,
                            snapshot.occurredAtMs,
                            snapshot.localDate,
                        )
                        when {
                            raw == QuickEntry.OK -> {
                                outcome = RecordPanelState.SaveOutcome.SUCCEEDED
                                code = 0
                            }
                            raw in 1..7 -> {
                                outcome = RecordPanelState.SaveOutcome.FAILED
                                code = raw
                            }
                            else -> {
                                outcome = RecordPanelState.SaveOutcome.UNKNOWN
                                code = raw
                            }
                        }
                    } else {
                        val raw = svc.nativeConfirmDraft(
                            draftId,
                            snapshot.kind.toInt(),
                            snapshot.amountCents,
                            snapshot.categoryId,
                            snapshot.accountId,
                            snapshot.targetAccountId,
                            snapshot.remark,
                            snapshot.photosJson,
                            snapshot.occurredAtMs,
                        )
                        when {
                            raw == ConfirmDraftCode.OK -> {
                                outcome = RecordPanelState.SaveOutcome.SUCCEEDED
                                code = 0
                            }
                            raw in 1..3 -> {
                                outcome = RecordPanelState.SaveOutcome.FAILED
                                code = raw
                            }
                            else -> {
                                outcome = RecordPanelState.SaveOutcome.UNKNOWN
                                code = raw
                            }
                        }
                    }
                } catch (t: Throwable) {
                    DiagLog.line(app, "panel save jni threw kind=${t.javaClass.simpleName}")
                    outcome = RecordPanelState.SaveOutcome.UNKNOWN
                    code = 0
                }
                main.post { completeSaveOperation(operationId, outcome, code) }
            }
        } catch (_: RejectedExecutionException) {
            completeSaveOperation(operationId, RecordPanelState.SaveOutcome.UNKNOWN, 0)
        }
    }

    private fun completeSaveOperation(operationId: Long, outcome: RecordPanelState.SaveOutcome, code: Int) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { completeSaveOperation(operationId, outcome, code) }
            return
        }
        val fx = state.onSaveResult(operationId, outcome, code, nowMs())
        val tokenForOp = operationTokens[operationId]
        val notifyOrphan = orphanNotifyOperations.remove(operationId)
        val fxToken = if (state.getSessionId() != 0L && state.getSessionId() == fx.sessionId) {
            sessionToken
        } else {
            tokenForOp ?: sessionToken
        }
        val orphanCleanup = fx.cleanupOrphanOperationId != 0L
        applyEffects(fx, fxToken)
        if (!orphanCleanup) operationTokens.remove(operationId)
        if (notifyOrphan && orphanCleanup && outcome == RecordPanelState.SaveOutcome.FAILED) {
            notifyDraftPending()
        }
    }

    private fun startDiscardOperation(sessionId: Long) {
        val draftId = state.getDraftId()
        val svc = serviceRef
        if (svc == null) {
            completeDiscardOperation(sessionId)
            return
        }
        try {
            ioExecutor.execute {
                try {
                    svc.nativeDiscardDraft(draftId)
                } catch (t: Throwable) {
                    DiagLog.line(appContext, "panel discard failed kind=${t.javaClass.simpleName}")
                }
                main.post { completeDiscardOperation(sessionId) }
            }
        } catch (_: RejectedExecutionException) {
            completeDiscardOperation(sessionId)
        }
    }

    private fun completeDiscardOperation(sessionId: Long) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { completeDiscardOperation(sessionId) }
            return
        }
        val fx = state.onDiscardFinished(sessionId, nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun startCreateCategoryCommand(
        sessionId: Long,
        requestId: Long,
        type: String,
        body: Map<String, Any?>,
    ) {
        val name = body["name"] as? String ?: ""
        val detailType = asLong(body["kind"] ?: body["detailType"]).toInt()
        val groupId = asLong(body["groupId"] ?: body["group_id"])
        val requestedBookId = asLong(body["bookId"]).let {
            if (it > 0L) it else activeBookId
        }
        val app = appContext
        val dbPath = app?.let { File(it.filesDir, "ledger.db").absolutePath } ?: ""
        try {
            saveExecutor.execute {
                val bookId = if (requestedBookId > 0L) {
                    requestedBookId
                } else {
                    resolveAutoBookId(dbPath)
                }
                val id = try {
                    if (type == "createGroup") {
                        QuickEntry.nativeCreateGroup(dbPath, bookId, detailType, name)
                    } else {
                        QuickEntry.nativeCreateCategory(dbPath, bookId, groupId, name)
                    }
                } catch (t: Throwable) {
                    DiagLog.line(app, "panel create category failed kind=${t.javaClass.simpleName}")
                    QuickEntry.CAT_ERR_STORAGE
                }
                main.post {
                    if (!state.completeAsyncCommand(sessionId, requestId)) return@post
                    if (id > 0L) {
                        val data = HashMap<String, Any?>()
                        data["id"] = id
                        data["name"] = name
                        if (type == "createGroup") data["kind"] = detailType
                        if (type == "createCategory") data["groupId"] = groupId
                        sendCommandResultData(sessionId, requestId, type, 0, data)
                    } else {
                        sendCommandResultData(sessionId, requestId, type, id.toInt(), null)
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            if (state.completeAsyncCommand(sessionId, requestId)) {
                sendCommandResultData(sessionId, requestId, type, QuickEntry.CAT_ERR_STORAGE.toInt(), null)
            }
        }
    }

    /**
     * 自动草稿 payload 可能没有 bookId，但 nativeCreateGroup 需要真实账本 id；
     * 与 Rust auto_config 同口径读取只读配置：auto_book_id > current_book_id > 默认 1。
     */
    private fun resolveAutoBookId(dbPath: String): Long {
        if (dbPath.isEmpty()) return 1L
        var db: SQLiteDatabase? = null
        var cursor: Cursor? = null
        return try {
            db = SQLiteDatabase.openDatabase(dbPath, null, SQLiteDatabase.OPEN_READONLY)
            cursor = db.rawQuery(
                "SELECT key, value FROM configs WHERE key IN ('auto_book_id','current_book_id')",
                null,
            )
            var autoBook = 0L
            var currentBook = 0L
            while (cursor.moveToNext()) {
                val value = cursor.getString(1)?.trim()?.toLongOrNull() ?: 0L
                if (value <= 0L) continue
                if (cursor.getString(0) == "auto_book_id") autoBook = value else currentBook = value
            }
            when {
                autoBook > 0L -> autoBook
                currentBook > 0L -> currentBook
                else -> 1L
            }
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel create book resolve failed kind=${t.javaClass.simpleName}")
            1L
        } finally {
            try {
                cursor?.close()
            } catch (_: Throwable) {
                // 忽略关闭失败
            }
            try {
                db?.close()
            } catch (_: Throwable) {
                // 忽略关闭失败
            }
        }
    }

    // ---- 照片 detour ----

    private fun launchPhoto(sessionId: Long, requestId: Long, source: String) {
        val svc = serviceRef
        if (svc == null) {
            finishPhotoResult(sessionId, requestId, RecordPanelState.PHOTO_RESULT_UNAVAILABLE)
            return
        }
        if (dbg("photo_bus_fail")) {
            finishPhotoResult(sessionId, requestId, RecordPanelState.PHOTO_RESULT_UNAVAILABLE)
            return
        }
        val busToken = PanelPhotoStore.newToken()
        val pending = PendingPhoto(requestId, sessionId, busToken, source)
        val registered = PanelPhotoResultBus.register(busToken) { result ->
            onBusPhotoResult(busToken, result)
        }
        if (!registered) {
            finishPhotoResult(sessionId, requestId, RecordPanelState.PHOTO_RESULT_UNAVAILABLE)
            return
        }
        pendingPhoto = pending
        detachRootForPhoto(sessionId)
        schedulePhotoTimeout(sessionId)
        if (dbg("photo_start_fail")) {
            PanelPhotoResultBus.unregister(busToken)
            pendingPhoto = null
            applyEffects(
                state.onPhotoLaunchFailed(
                    sessionId,
                    requestId,
                    RecordPanelState.PHOTO_RESULT_UNAVAILABLE,
                    nowMs(),
                ),
                sessionToken,
            )
            return
        }
        try {
            svc.startActivity(
                PanelPhotoActivity.request(svc, busToken, source)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel photo start failed kind=${t.javaClass.simpleName}")
            PanelPhotoResultBus.unregister(busToken)
            pendingPhoto = null
            applyEffects(
                state.onPhotoLaunchFailed(
                    sessionId,
                    requestId,
                    RecordPanelState.PHOTO_RESULT_UNAVAILABLE,
                    nowMs(),
                ),
                sessionToken,
            )
        }
    }

    private fun detachRootForPhoto(sessionId: Long) {
        val r = root
        val service = serviceRef
        if (r == null || service == null || !rootAttached) return
        suspendEngine()
        sendImeInsetZeroIfNeeded(state.getSessionId())
        hideImeForRoot()
        stopImeObserver()
        val wm = service.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
        if (wm != null) {
            try {
                wm.removeViewImmediate(r)
            } catch (_: Throwable) {
                try {
                    wm.removeView(r)
                } catch (_: Throwable) {
                    // 已移除
                }
            }
        }
        rootAttached = false
        if (!state.onPhotoRootDetached(sessionId)) {
            // 状态已变化；重新挂回，后续迟到结果会被丢弃
            ensureRootAttached()
        }
    }

    private fun onBusPhotoResult(busToken: String, result: PanelPhotoResult) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onBusPhotoResult(busToken, result) }
            return
        }
        val pending = pendingPhoto
        if (pending == null || pending.busToken != busToken ||
            pending.sessionId != state.getSessionId() ||
            state.getPhase() != RecordPanelState.Phase.PHOTO_DETOUR
        ) {
            if (result is PanelPhotoResult.Picked) deleteFileQuietly(result.sourceTempPath)
            return
        }
        when (result) {
            is PanelPhotoResult.Canceled -> {
                pendingPhoto = null
                cancelPhotoTimeout()
                val fx = state.onPhotoResult(
                    pending.sessionId,
                    pending.requestId,
                    RecordPanelState.PHOTO_RESULT_CANCELED,
                    nowMs(),
                )
                applyEffects(fx, sessionToken)
            }
            is PanelPhotoResult.Error -> {
                pendingPhoto = null
                cancelPhotoTimeout()
                val code = photoErrorCode(result.code)
                val fx = state.onPhotoResult(pending.sessionId, pending.requestId, code, nowMs())
                applyEffects(fx, sessionToken)
            }
            is PanelPhotoResult.Picked -> {
                pending.tempPath = result.sourceTempPath
                if (!ensureRootAttached()) {
                    pendingPhoto = null
                    cancelPhotoTimeout()
                    deleteFileQuietly(result.sourceTempPath)
                    degradeAfterReattachFailure()
                    return
                }
                val seq = nextPhotoSeq++
                val photoId = ++nextPhotoId
                pending.seq = seq
                pending.photoId = photoId
                val token = sessionToken
                val app = appContext
                val sourceFile = File(result.sourceTempPath)
                try {
                    mediaExecutor.execute {
                        var stageFile: File? = null
                        val outcome = try {
                            if (app != null) {
                                PanelPhotoStore.compressToStage(
                                    app.filesDir,
                                    token,
                                    seq,
                                    sourceFile,
                                ).also { stageFile = it.getOrNull() }
                            } else {
                                Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
                            }
                        } catch (_: Throwable) {
                            Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
                        } finally {
                            deleteFileQuietly(sourceFile.absolutePath)
                        }
                        val captured = stageFile
                        main.post { onPhotoCompressed(pending, outcome, captured) }
                    }
                } catch (_: RejectedExecutionException) {
                    deleteFileQuietly(sourceFile.absolutePath)
                    pendingPhoto = null
                    cancelPhotoTimeout()
                    val fx = state.onPhotoResult(
                        pending.sessionId,
                        pending.requestId,
                        RecordPanelState.PHOTO_RESULT_FAILED,
                        nowMs(),
                    )
                    applyEffects(fx, sessionToken)
                }
            }
        }
    }

    private fun onPhotoCompressed(
        pending: PendingPhoto,
        outcome: Result<File>,
        stageFile: File?,
    ) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onPhotoCompressed(pending, outcome, stageFile) }
            return
        }
        if (pendingPhoto !== pending ||
            state.getSessionId() != pending.sessionId ||
            state.getPhase() != RecordPanelState.Phase.PHOTO_DETOUR
        ) {
            stageFile?.let { PanelPhotoStore.deleteStageFile(it) }
            return
        }
        val successFile = outcome.getOrNull()?.takeIf { it.isFile && it.length() > 0L }
        val code: Int
        if (outcome.isSuccess && successFile != null) {
            code = RecordPanelState.PHOTO_RESULT_OK
        } else {
            val err = outcome.exceptionOrNull()
            code = if (err is PanelPhotoException) photoErrorCode(err.code)
            else RecordPanelState.PHOTO_RESULT_FAILED
        }
        val fx = state.onPhotoResult(pending.sessionId, pending.requestId, code, nowMs())
        if (fx.isEmpty()) {
            successFile?.let { PanelPhotoStore.deleteStageFile(it) }
            return
        }
        pendingPhoto = null
        cancelPhotoTimeout()
        if (code == RecordPanelState.PHOTO_RESULT_OK && successFile != null) {
            val entry = PhotoEntry(pending.photoId, pending.seq, successFile)
            photosById[pending.photoId] = entry
            photoResultExtras[pending.requestId] =
                PhotoResultExtra(pending.photoId, successFile.absolutePath)
        } else {
            stageFile?.let { PanelPhotoStore.deleteStageFile(it) }
        }
        applyEffects(fx, sessionToken)
    }

    private fun finishPhotoResult(sessionId: Long, requestId: Long, code: Int) {
        val fx = state.onPhotoLaunchFailed(sessionId, requestId, code, nowMs())
        applyEffects(fx, sessionToken)
    }

    private fun photoErrorCode(error: PanelPhotoError): Int = when (error) {
        PanelPhotoError.UNAVAILABLE -> RecordPanelState.PHOTO_RESULT_UNAVAILABLE
        PanelPhotoError.EMPTY -> RecordPanelState.PHOTO_RESULT_EMPTY
        PanelPhotoError.TOO_LARGE -> RecordPanelState.PHOTO_RESULT_TOO_LARGE
        PanelPhotoError.FAILED -> RecordPanelState.PHOTO_RESULT_FAILED
    }

    private fun cancelHostPendingPhoto(requestId: Long) {
        val pending = pendingPhoto ?: return
        if (requestId != 0L && pending.requestId != requestId) return
        pendingPhoto = null
        cancelPhotoTimeout()
        try {
            PanelPhotoResultBus.unregister(pending.busToken)
        } catch (_: Throwable) {
            // 已注销
        }
        pending.tempPath?.let { deleteFileQuietly(it) }
    }

    private fun deleteFileQuietly(path: String) {
        try {
            val f = File(path)
            if (f.exists()) f.delete()
        } catch (_: Throwable) {
            // 清理失败不阻塞
        }
    }

    // ---- 副作用执行 ----

    private fun applyEffects(fx: RecordPanelState.Effects, token: String) {
        if (fx.isEmpty()) {
            syncHiddenEngineRelease()
            applyA11y()
            return
        }
        val effectSid = fx.sessionId
        if (fx.abortSessionId != 0L) sendAbort(fx.abortSessionId)
        if (fx.cancelPendingPhotoRequestId != 0L) {
            cancelHostPendingPhoto(fx.cancelPendingPhotoRequestId)
        }
        if (fx.showDraftSavedToast) showToast(uiString(R.string.panel_draft_saved))
        if (fx.reattachRoot) {
            if (!ensureRootAttached()) {
                degradeAfterReattachFailure()
                return
            }
        }
        if (fx.removeLoadingShell) hideLoadingShell()
        if (fx.showLoadingCancel) showLoadingCancelButton()
        if (fx.releasePartial) {
            hideImeForRoot()
            detachFlutterViewOnly()
            hideLoadingShell()
        }
        if (fx.showErrorShell) {
            showErrorShell(fx.errorKind, fx.updateErrorOnly)
        }
        if (fx.sendCommandResult) {
            sendCommandResultData(
                effectSid,
                fx.commandRequestId,
                fx.commandType ?: "",
                fx.commandResultCode,
                null,
            )
        }
        if (fx.sendOpen) sendOpen(effectSid)
        if (fx.sendBack) sendBack(effectSid, fx.backToken)
        if (fx.sendPhotoResult) sendPhotoResult(effectSid, fx.photoRequestId, fx.photoResultCode)
        if (fx.sendClose) sendClose(effectSid)
        if (fx.destroyBadEngine) destroyEngine()
        if (fx.releaseFull) {
            sendImeInsetZeroIfNeeded(effectSid)
            hideImeForRoot()
            if (!fx.destroyBadEngine) suspendEngine()
            detachFlutterViewOnly()
            removeRootFromWindow(true)
            hideLoadingShell()
            hideErrorShell()
        }
        if (fx.releaseFull && engine != null && !state.isEngineReady()) {
            destroyEngine()
            state.resetEngine()
        }
        if (fx.cleanupStaging) cleanupStagingToken(token)
        if (fx.cleanupOrphanOperationId != 0L) {
            cleanupOrphanOperation(fx.cleanupOrphanOperationId)
        }
        if (fx.notifyDraftPending) notifyDraftPending()
        if (fx.startEngine) {
            val sid = state.getSessionId()
            if (sid != 0L && !state.isOpenSent()) scheduleLoadingHardTimeout(sid)
            startEngineForCurrentSession()
        }
        if (fx.releaseFull && state.getPhase() == RecordPanelState.Phase.HIDDEN) {
            resetHostSessionFields()
        }
        cleanupStaleTimers()
        syncHiddenEngineRelease()
        applyA11y()
    }

    private fun degradeAfterReattachFailure() {
        val sid = state.getSessionId()
        if (state.getPhase() == RecordPanelState.Phase.ERROR_SHELL) {
            val fx = state.closeErrorShell(nowMs())
            applyEffects(fx, sessionToken)
            return
        }
        val autoDraft = !state.isQuick() && state.getDraftId() != 0L &&
            state.getErrorKind() != RecordPanelState.ErrorKind.SAVE_UNKNOWN
        if (sid != 0L) {
            val fx = state.hardRelease("reattach_failed", nowMs())
            applyEffects(fx, sessionToken)
            if (autoDraft) notifyDraftPending()
        }
    }

    private fun resetHostSessionFields() {
        cancelAllTimers()
        cancelShellFrameWait()
        cancelHostPendingPhoto(0L)
        loadSeq += 1L
        pendingLoad = null
        sessionToken = ""
        activePayload = null
        payloadJson = ""
        payloadVersion = 0
        activeBookId = 0L
        currentErrorKind = RecordPanelState.ErrorKind.NONE
        photosById = LinkedHashMap()
        nextPhotoSeq = 0
        nextPhotoId = 0L
        photoResultExtras = HashMap()
    }

    private fun cleanupStagingToken(token: String) {
        if (token.isEmpty()) return
        val app = appContext ?: return
        try {
            mediaExecutor.execute { PanelPhotoStore.deleteSessionDir(app.filesDir, token) }
        } catch (_: RejectedExecutionException) {
            PanelPhotoStore.deleteSessionDir(app.filesDir, token)
        }
    }

    private fun cleanupOrphanOperation(operationId: Long) {
        val token = operationTokens.remove(operationId) ?: return
        cleanupStagingToken(token)
    }

    private fun notifyDraftPending() {
        val app = appContext ?: return
        try {
            RstarNotifier.notifyDraftPending(app)
        } catch (_: Throwable) {
            // 通知失败不影响清理
        }
    }

    private fun showToast(text: String) {
        val ctx = appContext ?: return
        if (text.isEmpty()) return
        try {
            Toast.makeText(ctx, text, Toast.LENGTH_SHORT).show()
        } catch (_: Throwable) {
            // Toast 失败不影响关闭
        }
    }

    // ---- 通道发送 ----

    private fun sendAbort(sessionId: Long) {
        val ch = channel ?: return
        try {
            ch.invokeMethod("abort", mapOf("sessionId" to sessionId))
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel abort send failed kind=${t.javaClass.simpleName}")
        }
    }

    /**
     * 整屏逻辑高（dp），不随 IME/状态栏/导航栏变化。
     *
     * API >= 30 取 currentWindowMetrics.bounds（失败回退 maximumWindowMetrics）；
     * API < 30 取 Display.getRealMetrics。AccessibilityService 上下文若无法取得
     * WindowManager，则回退 resources.displayMetrics 兜底，任何异常都不崩溃并返回 0。
     */
    private fun displayHeightDp(): Double {
        val ctx = serviceRef ?: appContext ?: return 0.0
        val density = try {
            ctx.resources.displayMetrics.density
        } catch (_: Throwable) {
            0f
        }
        var modernPx = 0
        var legacyPx = 0
        try {
            val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            if (Build.VERSION.SDK_INT >= 30) {
                modernPx = try {
                    wm?.currentWindowMetrics?.bounds?.height() ?: 0
                } catch (_: Throwable) {
                    0
                }
                if (modernPx <= 0) {
                    modernPx = try {
                        wm?.maximumWindowMetrics?.bounds?.height() ?: 0
                    } catch (_: Throwable) {
                        0
                    }
                }
            }
            legacyPx = legacyDisplayHeightPx(wm)
            if (legacyPx <= 0) {
                legacyPx = try {
                    ctx.resources.displayMetrics.heightPixels
                } catch (_: Throwable) {
                    0
                }
            }
        } catch (_: Throwable) {
            // 兜底路径：保持 0，由 Dart 回落 MediaQuery。
        }
        return RecordPanelDisplayHeight.dp(Build.VERSION.SDK_INT, modernPx, legacyPx, density)
    }

    @Suppress("DEPRECATION")
    private fun legacyDisplayHeightPx(wm: WindowManager?): Int {
        return try {
            val manager = wm ?: return 0
            val metrics = DisplayMetrics()
            manager.defaultDisplay.getRealMetrics(metrics)
            metrics.heightPixels
        } catch (_: Throwable) {
            0
        }
    }

    private fun sendOpen(sessionId: Long) {
        val ch = channel ?: return
        val json = payloadJson
        if (json.isEmpty()) return
        cancelLoadingHardTimeout()
        val args = mapOf(
            "protocol" to PROTOCOL,
            "sessionId" to sessionId,
            "payloadVersion" to payloadVersion,
            "payloadJson" to json,
            "displayHeightDp" to displayHeightDp(),
        )
        try {
            ch.invokeMethod("open", args)
            DiagLog.line(
                appContext,
                "panel open sent session=$sessionId version=$payloadVersion",
            )
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel open send failed kind=${t.javaClass.simpleName}")
        }
        scheduleOpenTimeout(sessionId)
        main.post { observeImeIfNeeded(forceSend = true) }
    }

    private fun sendBack(sessionId: Long, backToken: Long) {
        val ch = channel ?: return
        try {
            ch.invokeMethod("back", mapOf("sessionId" to sessionId, "backToken" to backToken))
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel back send failed kind=${t.javaClass.simpleName}")
        }
        scheduleBackTimeout(sessionId)
    }

    private fun sendClose(sessionId: Long) {
        val ch = channel ?: return
        val reason = state.getCloseReason() ?: "close"
        sendImeInsetZeroIfNeeded(sessionId)
        try {
            ch.invokeMethod("close", mapOf("sessionId" to sessionId, "reason" to reason))
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel close send failed kind=${t.javaClass.simpleName}")
        }
        scheduleCloseTimeout(sessionId)
    }

    private fun sendCommandResultData(
        sessionId: Long,
        requestId: Long,
        type: String,
        code: Int,
        data: Any?,
    ) {
        val ch = channel ?: return
        val args = HashMap<String, Any?>()
        args["sessionId"] = sessionId
        args["requestId"] = requestId
        args["type"] = type
        args["code"] = code
        if (data != null) args["data"] = data
        try {
            ch.invokeMethod("commandResult", args)
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel commandResult send failed kind=${t.javaClass.simpleName}")
        }
    }

    private fun sendPhotoResult(sessionId: Long, requestId: Long, code: Int) {
        val ch = channel ?: return
        val args = HashMap<String, Any?>()
        args["sessionId"] = sessionId
        args["requestId"] = requestId
        args["code"] = code
        if (code == RecordPanelState.PHOTO_RESULT_OK) {
            val extra = photoResultExtras.remove(requestId)
            if (extra != null) {
                args["photoId"] = extra.photoId
                args["path"] = extra.path
            }
        }
        try {
            ch.invokeMethod("photoResult", args)
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel photoResult send failed kind=${t.javaClass.simpleName}")
        }
    }

    private fun sendAppearanceChanged() {
        if (!state.canSendAppearanceChanged()) return
        val ch = channel ?: return
        val payload = activePayload ?: return
        val app = payload.optJSONObject("appearance") ?: return
        enrichAppearance(payload, app)
        payload.put("appearance", app)
        currentLang = app.optString("lang", "zh")
        val accent = app.opt("systemAccent").let { if (it == null || it == JSONObject.NULL) null else (it as Number).toInt() }
        val appearance = linkedMapOf<String, Any?>(
            "themeMode" to app.optString("themeMode", "system"),
            "dynamicTheme" to app.optBoolean("dynamicTheme", false),
            "seedColor" to app.optLong("seedColor", 0L),
            "amountColorSwap" to app.optBoolean("amountColorSwap", true),
            "fontScaleMode" to app.optString("fontScaleMode", "system"),
            "lang" to app.optString("lang", "zh"),
            "appLanguage" to app.optString("appLanguage", "system"),
            "systemAccent" to accent,
            "systemDark" to app.optBoolean("systemDark", false),
            "systemFontScale" to app.optDouble("systemFontScale", 1.0),
        )
        val sid = state.getSessionId()
        try {
            ch.invokeMethod(
                "appearanceChanged",
                mapOf(
                    "sessionId" to sid,
                    "appearance" to appearance,
                    "displayHeightDp" to displayHeightDp(),
                ),
            )
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel appearance send failed kind=${t.javaClass.simpleName}")
        }
    }

    // ---- insets（仅 API < 30 走 root 可见帧单路；不在 FlutterView 上挂监听） ----

    private fun startImeObserverIfNeeded() {
        if (Build.VERSION.SDK_INT >= 30) return
        if (imeObserverRunnable != null) return
        val r = object : Runnable {
            override fun run() {
                if (!rootAttached || root == null) {
                    imeObserverRunnable = null
                    return
                }
                observeImeIfNeeded()
                if (imeObserverRunnable === this) main.postDelayed(this, 100L)
            }
        }
        imeObserverRunnable = r
        main.postDelayed(r, 100L)
    }

    private fun stopImeObserver() {
        imeObserverRunnable?.let { main.removeCallbacks(it) }
        imeObserverRunnable = null
    }

    private fun observeImeIfNeeded(forceSend: Boolean = false) {
        if (Build.VERSION.SDK_INT >= 30) return
        if (state.getPhase() == RecordPanelState.Phase.HIDDEN) return
        val r = root ?: return
        if (!rootAttached) return
        val px = computeImeBottomPx(r)
        if (dbg("ime_diag") && SystemClock.uptimeMillis() - lastImeDiagAt >= 500L) {
            lastImeDiagAt = SystemClock.uptimeMillis()
            diagImeSources(r, px)
        }
        if (!state.isOpenSent()) return
        val sid = state.getSessionId()
        if (sid == 0L) return
        if (forceSend || px != lastSentImeBottomPx) {
            sendImeInset(sid, px)
        }
    }

    private fun diagImeSources(r: View, px: Int) {
        val loc = IntArray(2)
        val vframe = Rect()
        val sysBottom = try {
            r.getLocationOnScreen(loc)
            r.getWindowVisibleDisplayFrame(vframe)
            r.rootWindowInsets?.systemWindowInsetBottom ?: -1
        } catch (_: Throwable) {
            -1
        }
        val sb = StringBuilder()
        sb.append("panel ime diag loc=${loc[0]},${loc[1]} h=${r.height} ")
        sb.append("vframe=${vframe.toShortString()} sysBottom=$sysBottom px=$px")
        try {
            val wins = serviceRef?.windows
            if (wins != null) {
                for (w in wins) {
                    try {
                        val b = Rect()
                        w.getBoundsInScreen(b)
                        sb.append(" win[type=${w.type} bounds=${b.toShortString()}")
                        if (w.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD) {
                            try {
                                val node = w.root
                                if (node != null) {
                                    val rb = Rect()
                                    node.getBoundsInScreen(rb)
                                    sb.append(" root=${rb.toShortString()}")
                                    try {
                                        node.recycle()
                                    } catch (_: Throwable) {
                                        // 节点回收失败不影响诊断
                                    }
                                }
                            } catch (_: Throwable) {
                                // 个别窗口不可取根节点
                            }
                            try {
                                val rootTop = loc[1]
                                sb.append(" treeTop=${imeTreeTop(w, rootTop, rootTop + r.height)}")
                            } catch (_: Throwable) {
                                // 诊断遍历失败不影响主路径
                            }
                        }
                        sb.append("]")
                    } finally {
                        recycleWindow(w)
                    }
                }
            }
        } catch (t: Throwable) {
            sb.append(" winsErr=${t.javaClass.simpleName}")
        }
        DiagLog.line(appContext, sb.toString())
    }

    private fun computeImeBottomPx(r: View): Int {
        if (Build.VERSION.SDK_INT >= 30) return 0
        val loc = IntArray(2)
        val vframe = Rect()
        var legacy = 0
        var insetBottom = 0
        try {
            r.getLocationOnScreen(loc)
            r.getWindowVisibleDisplayFrame(vframe)
            val bottom = if (vframe.bottom > 0) vframe.bottom else r.height
            legacy = maxOf(0, (loc[1] + r.height) - bottom)
            insetBottom = r.rootWindowInsets?.systemWindowInsetBottom ?: 0
        } catch (_: Throwable) {
            // 读取失败时保底 0，由 Dart 侧按剩余高度降级。
        }
        val phase = state.getPhase()
        if (phase != RecordPanelState.Phase.INTERACTIVE &&
            phase != RecordPanelState.Phase.SUBMITTING
        ) {
            return legacy
        }
        // API < 30 且窗口 ADJUST_NOTHING 时可见帧不随 IME 收缩；
        // 无障碍服务枚举 TYPE_INPUT_METHOD 窗口/节点几何，用其与根窗口重叠高度作为抬升量。
        val rootTop = loc[1]
        val rootBottom = rootTop + r.height
        val fromWindows = try {
            imeBottomFromAccessibility(rootTop, rootBottom, insetBottom)
        } catch (_: Throwable) {
            0
        }
        return maxOf(legacy, fromWindows)
    }

    private fun imeBottomFromAccessibility(
        rootTop: Int,
        rootBottom: Int,
        insetBottom: Int,
    ): Int {
        val service = serviceRef ?: return 0
        val wins = service.windows ?: return 0
        var best = 0
        for (w in wins) {
            try {
                if (w.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD) continue
                // 仅在确认存在 IME 窗口时采纳 rootWindowInsets，避免把导航栏底 inset 当键盘。
                if (insetBottom > best) best = insetBottom
                val b = Rect()
                w.getBoundsInScreen(b)
                val usable = RecordPanelImeInsets.isUsableImeBounds(rootTop, rootBottom, b.top, b.bottom)
                if (usable) {
                    val px = RecordPanelImeInsets.overlapBottomPx(rootTop, rootBottom, b.top, b.bottom)
                    if (px > best) best = px
                }
                if (best <= 0) {
                    val top = imeTreeTop(w, rootTop, rootBottom)
                    if (top >= 0) {
                        val px = RecordPanelImeInsets.overlapBottomPx(rootTop, rootBottom, top, b.bottom)
                        if (px > best) best = px
                    }
                }
            } finally {
                recycleWindow(w)
            }
        }
        return best
    }

    @Suppress("DEPRECATION")
    private fun recycleWindow(w: AccessibilityWindowInfo?) {
        if (w == null) return
        try {
            w.recycle()
        } catch (_: Throwable) {
            // 已回收或平台不支持时忽略
        }
    }

    private fun imeTreeTop(w: AccessibilityWindowInfo, rootTop: Int, rootBottom: Int): Int {
        val rootNode = try {
            w.root
        } catch (_: Throwable) {
            null
        } ?: return -1
        val tops = ArrayList<Int>()
        val bottoms = ArrayList<Int>()
        val queue = java.util.ArrayDeque<AccessibilityNodeInfo>()
        queue.add(rootNode)
        var visited = 0
        val maxNodes = 160
        while (queue.isNotEmpty() && visited < maxNodes) {
            val node = queue.removeFirst()
            visited += 1
            try {
                if (node.isVisibleToUser) {
                    val bounds = Rect()
                    node.getBoundsInScreen(bounds)
                    if (bounds.width() > 0 && bounds.height() > 0) {
                        tops.add(bounds.top)
                        bottoms.add(bounds.bottom)
                    }
                }
                val count = node.childCount
                for (i in 0 until count) {
                    if (visited + queue.size >= maxNodes) break
                    val child = try {
                        node.getChild(i)
                    } catch (_: Throwable) {
                        null
                    }
                    if (child != null) queue.add(child)
                }
            } finally {
                try {
                    node.recycle()
                } catch (_: Throwable) {
                    // 回收失败不影响结果
                }
            }
        }
        while (queue.isNotEmpty()) {
            try {
                queue.removeFirst().recycle()
            } catch (_: Throwable) {
                // 回收失败不影响结果
            }
        }
        val topArr = IntArray(tops.size) { tops[it] }
        val bottomArr = IntArray(bottoms.size) { bottoms[it] }
        return RecordPanelImeInsets.keyboardTopFromNodes(rootTop, rootBottom, topArr, bottomArr)
    }

    private fun sendImeInset(sessionId: Long, px: Int) {
        if (Build.VERSION.SDK_INT >= 30) return
        val ch = channel ?: return
        if (lastSentImeBottomPx == px) return
        lastSentImeBottomPx = px
        try {
            ch.invokeMethod("insets", mapOf("sessionId" to sessionId, "imeBottomPx" to px))
        } catch (t: Throwable) {
            DiagLog.line(appContext, "panel insets send failed kind=${t.javaClass.simpleName}")
        }
    }

    private fun sendImeInsetZeroIfNeeded(sessionId: Long) {
        if (Build.VERSION.SDK_INT >= 30) return
        if (lastSentImeBottomPx == 0) return
        val ch = channel ?: run {
            lastSentImeBottomPx = 0
            return
        }
        lastSentImeBottomPx = 0
        if (sessionId == 0L) return
        try {
            ch.invokeMethod("insets", mapOf("sessionId" to sessionId, "imeBottomPx" to 0))
        } catch (_: Throwable) {
            // 关闭路径尽力发送
        }
    }

    private fun currentImeVisible(): Boolean {
        val r = root ?: return false
        if (Build.VERSION.SDK_INT >= 30) {
            val insets = r.rootWindowInsets ?: flutterView?.rootWindowInsets
            val modernVisible = try {
                insets?.isVisible(WindowInsets.Type.ime()) == true
            } catch (_: Throwable) {
                false
            }
            return RecordPanelBackGate.isImeVisible(modernVisible, 0)
        }
        return RecordPanelBackGate.isImeVisible(false, computeImeBottomPx(r))
    }

    private fun hideImeIfVisible(): Boolean {
        val r = root ?: return false
        if (!RecordPanelBackGate.shouldConsumeBackForIme(currentImeVisible())) return false
        val imm = appContext?.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return false
        val token = r.windowToken ?: return false
        return try {
            imm.hideSoftInputFromWindow(token, 0)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun hideImeForRoot() {
        val r = root ?: return
        val imm = appContext?.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager ?: return
        try {
            val token = r.windowToken ?: return
            imm.hideSoftInputFromWindow(token, 0)
        } catch (_: Throwable) {
            // 尽力收起
        }
    }

    // ---- 返回键 ----

    private fun onBackKey() {
        val phase = state.getPhase()
        if (phase == RecordPanelState.Phase.HIDDEN) return
        if (phase == RecordPanelState.Phase.INTERACTIVE && hideImeIfVisible()) return
        val decision = state.dispatchBack(nowMs())
        when (decision.action) {
            RecordPanelState.BackAction.SEND_BACK -> {
                applyEffects(decision.effects, sessionToken)
            }
            RecordPanelState.BackAction.CLOSE_LOADING,
            RecordPanelState.BackAction.CLOSE_ERROR_SHELL,
            -> applyEffects(decision.effects, sessionToken)
            RecordPanelState.BackAction.IGNORE,
            RecordPanelState.BackAction.NONE,
            -> Unit
        }
    }

    // ---- 定时器 ----

    private fun scheduleLoadingCancel(sessionId: Long) {
        cancelLoadingCancel()
        val r = Runnable {
            loadingCancelRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val fx = state.onTimer(
                RecordPanelState.TimerKind.LOADING_CANCEL,
                sessionId,
                nowMs(),
            )
            applyEffects(fx, sessionToken)
        }
        loadingCancelRunnable = r
        main.postDelayed(r, RecordPanelState.LOADING_CANCEL_DELAY_MS)
    }

    private fun cancelLoadingCancel() {
        loadingCancelRunnable?.let { main.removeCallbacks(it) }
        loadingCancelRunnable = null
    }

    private fun scheduleLoadingHardTimeout(sessionId: Long) {
        cancelLoadingHardTimeout()
        if (state.getSessionId() != sessionId) return
        if (state.getPhase() != RecordPanelState.Phase.LOADING) return
        if (state.isOpenSent()) return
        val r = Runnable {
            loadingHardTimeoutRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            if (state.getPhase() != RecordPanelState.Phase.LOADING) return@Runnable
            val now = nowMs()
            val fx = if (state.isOpenSent()) {
                state.onTimer(RecordPanelState.TimerKind.OPEN_INTERACTIVE, sessionId, now)
            } else {
                state.releaseUiPartial(RecordPanelState.ErrorKind.OPEN_FAILED, now)
            }
            applyEffects(fx, sessionToken)
        }
        loadingHardTimeoutRunnable = r
        main.postDelayed(r, ENGINE_START_TIMEOUT_MS)
    }

    private fun cancelLoadingHardTimeout() {
        loadingHardTimeoutRunnable?.let { main.removeCallbacks(it) }
        loadingHardTimeoutRunnable = null
    }

    private fun scheduleOpenTimeout(sessionId: Long) {
        cancelOpenTimeout()
        cancelLoadingHardTimeout()
        val r = Runnable {
            openTimeoutRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val fx = state.onTimer(
                RecordPanelState.TimerKind.OPEN_INTERACTIVE,
                sessionId,
                nowMs(),
            )
            applyEffects(fx, sessionToken)
        }
        openTimeoutRunnable = r
        main.postDelayed(r, RecordPanelState.OPEN_INTERACTIVE_TIMEOUT_MS)
    }

    private fun cancelOpenTimeout() {
        openTimeoutRunnable?.let { main.removeCallbacks(it) }
        openTimeoutRunnable = null
    }

    private fun scheduleBackTimeout(sessionId: Long) {
        cancelBackTimeout()
        val r = Runnable {
            backTimeoutRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val fx = state.onTimer(RecordPanelState.TimerKind.BACK_ACK, sessionId, nowMs())
            applyEffects(fx, sessionToken)
        }
        backTimeoutRunnable = r
        main.postDelayed(r, RecordPanelState.BACK_ACK_TIMEOUT_MS)
    }

    private fun cancelBackTimeout() {
        backTimeoutRunnable?.let { main.removeCallbacks(it) }
        backTimeoutRunnable = null
    }

    private fun scheduleCloseTimeout(sessionId: Long) {
        cancelCloseTimeout()
        val r = Runnable {
            closeTimeoutRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val fx = state.onTimer(RecordPanelState.TimerKind.CLOSE_ACK, sessionId, nowMs())
            applyEffects(fx, sessionToken)
        }
        closeTimeoutRunnable = r
        main.postDelayed(r, RecordPanelState.CLOSE_ACK_TIMEOUT_MS)
    }

    private fun cancelCloseTimeout() {
        closeTimeoutRunnable?.let { main.removeCallbacks(it) }
        closeTimeoutRunnable = null
    }

    private fun scheduleCommandAcceptTimeout(sessionId: Long) {
        cancelCommandAcceptTimeout()
        val r = Runnable {
            commandAcceptRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val fx = state.onTimer(RecordPanelState.TimerKind.COMMAND_ACCEPT, sessionId, nowMs())
            applyEffects(fx, sessionToken)
        }
        commandAcceptRunnable = r
        main.postDelayed(r, RecordPanelState.COMMAND_ACCEPT_TIMEOUT_MS)
    }

    private fun cancelCommandAcceptTimeout() {
        commandAcceptRunnable?.let { main.removeCallbacks(it) }
        commandAcceptRunnable = null
    }

    private fun schedulePhotoTimeout(sessionId: Long) {
        cancelPhotoTimeout()
        val r = Runnable {
            photoTimeoutRunnable = null
            if (state.getSessionId() != sessionId) return@Runnable
            val pendingReq = pendingPhoto?.requestId ?: 0L
            val fx = state.onTimer(RecordPanelState.TimerKind.PHOTO_TIMEOUT, sessionId, nowMs())
            if (!fx.isEmpty()) {
                if (pendingReq != 0L && fx.photoRequestId == pendingReq) {
                    cancelHostPendingPhoto(pendingReq)
                }
                applyEffects(fx, sessionToken)
            }
        }
        photoTimeoutRunnable = r
        main.postDelayed(r, RecordPanelState.PHOTO_RESULT_TIMEOUT_MS)
    }

    private fun cancelPhotoTimeout() {
        photoTimeoutRunnable?.let { main.removeCallbacks(it) }
        photoTimeoutRunnable = null
    }

    private fun cancelAllTimers() {
        cancelLoadingCancel()
        cancelOpenTimeout()
        cancelBackTimeout()
        cancelCloseTimeout()
        cancelCommandAcceptTimeout()
        cancelPhotoTimeout()
        cancelLoadingHardTimeout()
    }

    private fun cleanupStaleTimers() {
        val phase = state.getPhase()
        if (phase != RecordPanelState.Phase.LOADING) {
            cancelLoadingCancel()
            cancelOpenTimeout()
            cancelLoadingHardTimeout()
        } else if (state.isOpenSent()) {
            cancelLoadingHardTimeout()
        }
        if (phase != RecordPanelState.Phase.INTERACTIVE) {
            cancelBackTimeout()
            cancelCommandAcceptTimeout()
        }
        if (phase != RecordPanelState.Phase.CLOSING) cancelCloseTimeout()
        if (phase != RecordPanelState.Phase.PHOTO_DETOUR) cancelPhotoTimeout()
        if (phase == RecordPanelState.Phase.HIDDEN) cancelAllTimers()
    }

    // ---- 系统配置/锁屏 ----

    private fun registerSystemReceiver(app: Context) {
        if (systemReceiverRegistered) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                when (intent.action) {
                    Intent.ACTION_CONFIGURATION_CHANGED,
                    Intent.ACTION_TIMEZONE_CHANGED,
                    -> onSystemAppearanceChanged()
                    Intent.ACTION_SCREEN_OFF -> onScreenOff()
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_CONFIGURATION_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
            addAction(Intent.ACTION_SCREEN_OFF)
        }
        try {
            if (Build.VERSION.SDK_INT >= 33) {
                app.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                app.registerReceiver(receiver, filter)
            }
            systemReceiver = receiver
            systemReceiverRegistered = true
        } catch (_: Throwable) {
            systemReceiver = null
            systemReceiverRegistered = false
        }
    }

    private fun unregisterSystemReceiver() {
        if (!systemReceiverRegistered) return
        val app = appContext
        val receiver = systemReceiver
        systemReceiver = null
        systemReceiverRegistered = false
        if (app != null && receiver != null) {
            try {
                app.unregisterReceiver(receiver)
            } catch (_: Throwable) {
                // 已注销
            }
        }
    }

    private fun onSystemAppearanceChanged() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onSystemAppearanceChanged() }
            return
        }
        if (state.getPhase() == RecordPanelState.Phase.HIDDEN) return
        applyShellAppearance()
        applyA11y()
        sendAppearanceChanged()
    }

    private fun onScreenOff() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onScreenOff() }
            return
        }
        if (state.getPhase() == RecordPanelState.Phase.HIDDEN) return
        val sid = state.getSessionId()
        if (sid == 0L) return
        val autoDraft = !state.isQuick() && state.getDraftId() != 0L
        val phaseBefore = state.getPhase()
        val errorBefore = state.getErrorKind()
        val runningSave = state.getActiveSaveOperation()
        if (autoDraft && runningSave != null) {
            orphanNotifyOperations.add(runningSave.operationId)
        }
        val fx = state.hardRelease("screen_off", nowMs())
        applyEffects(fx, sessionToken)
        if (autoDraft && runningSave == null) {
            val suppressUnknown = phaseBefore == RecordPanelState.Phase.ERROR_SHELL &&
                errorBefore == RecordPanelState.ErrorKind.SAVE_UNKNOWN
            if (!suppressUnknown) notifyDraftPending()
        }
    }

    private fun registerTrimCallbacks(app: Context) {
        if (trimCallbacksRegistered) return
        try {
            app.registerComponentCallbacks(trimCallbacks)
            trimCallbacksRegistered = true
        } catch (_: Throwable) {
            trimCallbacksRegistered = false
        }
    }

    private fun unregisterTrimCallbacks() {
        if (!trimCallbacksRegistered) return
        trimCallbacksRegistered = false
        val app = appContext
        if (app != null) {
            try {
                app.unregisterComponentCallbacks(trimCallbacks)
            } catch (_: Throwable) {
                // 已注销
            }
        }
    }

    // ---- debug-only 故障注入（release 不注册入口、不显示开关） ----

    private fun registerDebugReceiver(app: Context) {
        if (!isDebuggable || debugReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                handleDebugBroadcast(intent)
            }
        }
        val filter = IntentFilter(DEBUG_ACTION)
        try {
            if (Build.VERSION.SDK_INT >= 33) {
                app.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                app.registerReceiver(receiver, filter)
            }
            debugReceiver = receiver
            DiagLog.line(app, "panel debug receiver registered")
        } catch (t: Throwable) {
            debugReceiver = null
            DiagLog.line(app, "panel debug receiver failed kind=${t.javaClass.simpleName}")
        }
    }

    private fun unregisterDebugReceiver() {
        val receiver = debugReceiver ?: return
        debugReceiver = null
        val app = appContext
        if (app != null) {
            try {
                app.unregisterReceiver(receiver)
            } catch (_: Throwable) {
                // 已注销
            }
        }
    }

    private fun handleDebugBroadcast(intent: Intent) {
        val cmd = intent.getStringExtra("cmd")
        DiagLog.line(appContext, "panel debug cmd=${cmd ?: ""} service=${RstarAccessibilityService.sInstance != null}")
        when (cmd) {
            "show" -> {
                val draftId = intent.getLongExtra("draftId", 0L)
                RstarAccessibilityService.sInstance?.showPanel(draftId)
            }
            "flags" -> {
                val raw = intent.getStringExtra("flags").orEmpty()
                debugFlags.clear()
                for (name in raw.split(",")) {
                    val trimmed = name.trim()
                    if (trimmed.isNotEmpty()) debugFlags.add(trimmed)
                }
            }
            "clear" -> debugFlags.clear()
            "engine_lost" -> handleEngineLostSignal()
            "close" -> dismiss(serviceRef ?: return)
            "dump" -> DiagLog.line(
                appContext,
                "panel debug phase=${state.getPhase()} session=${state.getSessionId()} " +
                    "engine=${engine != null} loadingVisible=${state.getLoadingVisibleAtMs()} " +
                    "openSent=${state.isOpenSent()} interactive=${state.isInteractiveReceived()} " +
                    "partial=${state.getPartialReleaseCount()} full=${state.getFullReleaseCount()}",
            )
        }
    }

    private fun dbg(name: String): Boolean = isDebuggable && debugFlags.contains(name)

    // ---- 小工具 ----

    private fun nowMs(): Long = System.currentTimeMillis()

    private fun dp(ctx: Context, value: Int): Int =
        (value * ctx.resources.displayMetrics.density + 0.5f).toInt()

    private fun resolveDarkAppearance(): Boolean {
        val app = activePayload?.optJSONObject("appearance")
        val mode = app?.optString("themeMode", "system") ?: "system"
        val ctx = appContext ?: serviceRef
        return PlatformAppearance.resolveDark(mode, PlatformAppearance.systemDark(ctx))
    }

    private fun localizedContext(): Context? {
        val base = appContext ?: return null
        return try {
            val config = Configuration(base.resources.configuration)
            config.setLocale(
                if (PlatformAppearance.LANG_EN == currentLang) Locale.ENGLISH else Locale.SIMPLIFIED_CHINESE,
            )
            base.createConfigurationContext(config)
        } catch (_: Throwable) {
            base
        }
    }

    private fun uiString(resId: Int): String {
        val ctx = localizedContext() ?: appContext
        return try {
            ctx?.getString(resId) ?: ""
        } catch (_: Throwable) {
            appContext?.getString(resId) ?: ""
        }
    }

    private fun isKeyguardLocked(): Boolean {
        val ctx = appContext ?: serviceRef ?: return false
        return try {
            val km = ctx.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            km?.isKeyguardLocked == true
        } catch (_: Throwable) {
            false
        }
    }

    private fun toMap(value: Any?): Map<String, Any?> {
        return when (value) {
            is Map<*, *> -> {
                val out = HashMap<String, Any?>()
                for ((k, v) in value) {
                    if (k != null) out[k.toString()] = v
                }
                out
            }
            is JSONObject -> {
                val out = HashMap<String, Any?>()
                val keys = value.keys()
                while (keys.hasNext()) {
                    val key = keys.next()
                    out[key] = value.opt(key)
                }
                out
            }
            else -> emptyMap()
        }
    }

    private fun asLong(value: Any?): Long = asLongOrNull(value) ?: 0L

    private fun asLongOrNull(value: Any?): Long? {
        return when (value) {
            is Number -> value.toLong()
            is String -> value.trim().toLongOrNull()
            else -> null
        }
    }
}
