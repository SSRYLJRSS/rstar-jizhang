package com.cxincx.rstar

import android.content.Context
import android.content.ComponentCallbacks2
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.FrameLayout
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterTextureView
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 自动记账悬浮窗时间选择器宿主（Item 73B）。
 *
 * 只在既有 TYPE_ACCESSIBILITY_OVERLAY 窗口内做 Android side effects：惰性复用
 * FlutterEngine、透明 FlutterTextureView、唯一原生 scrim、不绘制加载触摸拦截层、
 * 5s 启动/3s 关闭超时、abort 顺序与 cleanup。所有会话状态转换委托纯 Java
 * [DateTimeOverlayState]，不在这里维护平行状态机。
 */
object DateTimeOverlayHost {
    private const val CHANNEL = "rstar/date_time_overlay"
    private const val START_TIMEOUT_MS = 5_000L
    private const val CLOSE_TIMEOUT_MS = 3_000L

    private enum class Outcome { PICKED, CANCELLED, FAILED }

    interface Callback {
        fun onPicked(sessionId: Long, occurredMs: Long)
        fun onCancelled(sessionId: Long)
        fun onFailed(sessionId: Long)
    }

    private val main = Handler(Looper.getMainLooper())
    private val state = DateTimeOverlayState()

    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var rootRef: FrameLayout? = null
    private var flutterView: FlutterView? = null
    private var scrimView: View? = null
    private var blockerView: View? = null
    private var lifecycleProbe: OverlayLifecycleView? = null
    private var callback: Callback? = null
    private var callbackSessionId = 0L
    private var scrimColor = 0x52000000
    private var startTimeout: Runnable? = null
    private var closeTimeout: Runnable? = null
    private var completedCleanupToken = 0L
    private var engineExecuteCount = 0
    private var lifecycleSuspended = true
    private var trimCallbacksRegistered = false
    private var appContext: Context? = null
    private val trimCallbacks =
        object : ComponentCallbacks2 {
            override fun onTrimMemory(level: Int) {
                if (state.isActive()) {
                    try {
                        engine?.systemChannel?.sendMemoryPressureWarning()
                    } catch (_: Exception) {
                        // engine 正在销毁
                    }
                }
            }

            override fun onConfigurationChanged(newConfig: Configuration) {}

            override fun onLowMemory() {
                onTrimMemory(ComponentCallbacks2.TRIM_MEMORY_COMPLETE)
            }
        }

    /** 是否正由本宿主在指定 root 上展示会话。 */
    @JvmStatic
    fun isShowing(root: FrameLayout): Boolean = state.isActive() && rootRef === root

    /**
     * 打开一次时间选择会话：先在 root 内建立唯一原生 scrim 与透明 FlutterView，
     * 再把 open 发给 Dart；连续点击在会话活动时忽略。
     */
    @JvmStatic
    fun open(
        root: FrameLayout,
        initialMs: Long,
        lang: String,
        swapAmountColors: Boolean,
        dark: Boolean,
        scrimColor: Int,
        callback: Callback,
    ): Long {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post {
                open(root, initialMs, lang, swapAmountColors, dark, scrimColor, callback)
            }
            return 0L
        }
        if (state.isActive()) return 0L
        val context = root.context
        if (!root.isHardwareAccelerated) {
            DiagLog.line(context, "overlay open failed: isHardwareAccelerated=false")
            callback.onFailed(0L)
            return 0L
        }

        if (engine != null && state.needsEngineRebuild()) {
            DiagLog.line(context, "overlay engine rebuild: unhealthy")
            destroyEngine()
            state.resetEngine()
        }
        if (engine == null && (state.needsEngineRebuild() || state.isDartStarted())) {
            DiagLog.line(context, "overlay engine rebuild: prior unhealthy")
            state.resetEngine()
        }

        val insets = readInsetsDp(root)
        val params =
            DateTimeOverlayState.SessionParams(
                initialMs,
                PanelTime.normalizeLang(lang),
                swapAmountColors,
                dark,
                insets[0],
                insets[1],
                insets[2],
                insets[3],
            )
        val sessionId = state.beginSession(params)
        if (sessionId == 0L) return 0L
        this.rootRef = root
        this.scrimColor = scrimColor
        this.callback = callback
        this.callbackSessionId = sessionId

        if (engine == null && !createEngine(context)) {
            val cleanup = state.cancelDirect()
            if (cleanup != null) finishSession(cleanup, Outcome.FAILED, 0L)
            return sessionId
        }
        registerTrimCallbacks(context)

        root.setBackgroundColor(Color.TRANSPARENT)
        val scrim =
            View(context).apply {
                setBackgroundColor(scrimColor)
                isClickable = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
        root.addView(
            scrim,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        scrimView = scrim

        val eng = engine
        if (eng == null) {
            val cleanup = state.cancelDirect()
            if (cleanup != null) finishSession(cleanup, Outcome.FAILED, 0L)
            return sessionId
        }
        val textureView = FlutterTextureView(context).apply { setOpaque(false) }
        val fv = FlutterView(context, textureView)
        fv.attachToFlutterEngine(eng)
        root.addView(
            fv,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        flutterView = fv

        val blocker =
            View(context).apply {
                // 不设置背景：只拦触摸，不参与遮罩绘制。
                isClickable = true
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                contentDescription = null
                setOnClickListener { onBlockerClicked() }
            }
        root.addView(
            blocker,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            ),
        )
        blockerView = blocker

        val probe =
            OverlayLifecycleView(context).apply {
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                onVisibility = { visibility ->
                    if (visibility == View.VISIBLE) resumeIfFocused() else pauseEngine()
                }
                onFocus = { focused ->
                    if (focused) resumeIfFocused() else pauseEngine()
                }
            }
        root.addView(probe, FrameLayout.LayoutParams(0, 0))
        lifecycleProbe = probe

        if (!root.isHardwareAccelerated) {
            DiagLog.line(context, "overlay view failed: isHardwareAccelerated=false")
            val cleanup = state.cancelDirect()
            if (cleanup != null) finishSession(cleanup, Outcome.FAILED, 0L)
            return sessionId
        }

        lifecycleSuspended = true
        resumeEngine(eng)
        DiagLog.line(
            context,
            "overlay open session=$sessionId phase=${state.getPhase()} " +
                "dartStarted=${state.isDartStarted()} dartReady=${state.isDartReady()} " +
                "openSent=${state.isOpenSent()} execCount=$engineExecuteCount " +
                "insetsDp=${insets.joinToString(",")}",
        )

        val sendId = state.takeOpenToSend()
        if (sendId != 0L) {
            sendOpen(sendId)
            DiagLog.line(
                context,
                "overlay openSent session=$sendId phase=${state.getPhase()}",
            )
        }
        scheduleStartTimeout(sessionId)
        return sessionId
    }

    /** 系统 BACK 统一入口：返回 true 表示由 overlay 消费，不再交给 AutoPanel。 */
    @JvmStatic
    fun dispatchBack(root: FrameLayout): Boolean {
        if (rootRef !== root || !state.isActive()) return false
        val decision = state.dispatchBack()
        return when (decision.action) {
            DateTimeOverlayState.BackAction.NONE -> false
            DateTimeOverlayState.BackAction.IGNORE -> true
            DateTimeOverlayState.BackAction.SEND_BACK -> {
                channel?.invokeMethod("back", mapOf("sessionId" to decision.sessionId))
                true
            }
            DateTimeOverlayState.BackAction.DIRECT_CANCEL -> {
                decision.cleanup?.let { finishSession(it, Outcome.CANCELLED, 0L) }
                true
            }
        }
    }

    /** AutoPanel.dismiss()/detachOverlay() 调用：先清掉回调，再幂等清理且不回调。 */
    @JvmStatic
    fun close(root: FrameLayout) {
        if (rootRef !== root) {
            clearCallback()
            return
        }
        clearCallback()
        val cleanup = state.cancelDirect()
        if (cleanup != null) {
            finishSession(cleanup, Outcome.CANCELLED, 0L)
        } else {
            removeViewsAndRestore(rootRef)
            rootRef = null
        }
    }

    /** 服务销毁：清理会话（需要时先 abort）、appIsDetached、销毁 engine。 */
    @JvmStatic
    fun release() {
        cancelStartTimeout()
        cancelCloseTimeout()
        clearCallback()
        val cleanup = state.resetAll()
        if (cleanup != null) {
            finishSession(cleanup, Outcome.CANCELLED, 0L)
        } else {
            removeViewsAndRestore(rootRef)
            rootRef = null
        }
        destroyEngine()
        state.resetEngine()
        unregisterTrimCallbacks()
        completedCleanupToken = state.getCleanupToken()
        lifecycleProbe = null
        engineExecuteCount = 0
    }

    private fun registerTrimCallbacks(context: Context) {
        if (trimCallbacksRegistered) return
        trimCallbacksRegistered = true
        try {
            val app = context.applicationContext
            appContext = app
            app.registerComponentCallbacks(trimCallbacks)
        } catch (_: Exception) {
            trimCallbacksRegistered = false
            appContext = null
        }
    }

    private fun unregisterTrimCallbacks() {
        if (!trimCallbacksRegistered) return
        trimCallbacksRegistered = false
        try {
            appContext?.unregisterComponentCallbacks(trimCallbacks)
        } catch (_: Exception) {
            // 已注销
        }
        appContext = null
    }

    private fun createEngine(context: Context): Boolean {
        return try {
            val eng = FlutterEngine(context.applicationContext, null, false)
            val ch = MethodChannel(eng.dartExecutor.binaryMessenger, CHANNEL)
            ch.setMethodCallHandler { call, result -> handleDartCall(call, result) }
            engine = eng
            channel = ch
            state.markDartStarted()
            engineExecuteCount += 1
            eng.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                    "package:rstar_flutter/main.dart",
                    "dateTimeOverlayMain",
                )
            )
            DiagLog.line(
                context,
                "overlay engine started execCount=$engineExecuteCount " +
                    "dartStarted=${state.isDartStarted()} dartReady=${state.isDartReady()}",
            )
            true
        } catch (error: Throwable) {
            DiagLog.line(context, "overlay engine start failed: ${error.javaClass.simpleName}")
            state.markEngineUnhealthy()
            destroyEngine()
            false
        }
    }

    private fun destroyEngine() {
        channel?.setMethodCallHandler(null)
        val eng = engine
        engine = null
        channel = null
        if (eng != null) {
            try {
                eng.lifecycleChannel.appIsDetached()
            } catch (_: Exception) {
                // engine 已销毁/未启动
            }
            try {
                eng.destroy()
            } catch (_: Exception) {
                // 忽略销毁竞态
            }
        }
        lifecycleSuspended = true
    }

    private fun handleDartCall(call: MethodCall, result: MethodChannel.Result) {
        val sessionId = (call.argument<Number>("sessionId") ?: 0).toLong()
        when (call.method) {
            "overlayReady" -> {
                val sendId = if (state.isDartStarted()) state.onOverlayReady() else 0L
                DiagLog.line(
                    rootRef?.context,
                    "overlay ready session=${state.getActiveSessionId()} " +
                        "dartReady=${state.isDartReady()} openSent=${state.isOpenSent()} " +
                        "execCount=$engineExecuteCount",
                )
                result.success(null)
                if (sendId != 0L) sendOpen(sendId)
            }
            "interactive" -> {
                if (state.onInteractive(sessionId)) {
                    cancelStartTimeout()
                    removeBlocker()
                    DiagLog.line(rootRef?.context, "overlay interactive session=$sessionId")
                }
                result.success(null)
            }
            "shown" -> {
                if (state.onShown(sessionId)) {
                    DiagLog.line(rootRef?.context, "overlay shown session=$sessionId")
                }
                result.success(null)
            }
            "closing" -> {
                if (state.onClosing(sessionId)) {
                    cancelStartTimeout()
                    scheduleCloseTimeout(sessionId)
                    DiagLog.line(rootRef?.context, "overlay closing session=$sessionId")
                }
                result.success(null)
            }
            "picked" -> {
                val occurredMs = (call.argument<Number>("occurredMs") ?: 0).toLong()
                val cleanup = state.onPicked(sessionId)
                result.success(null)
                if (cleanup != null) {
                    val outcome = if (occurredMs > 0L) Outcome.PICKED else Outcome.CANCELLED
                    finishSession(cleanup, outcome, occurredMs)
                }
            }
            "cancelled" -> {
                val cleanup = state.onCancelled(sessionId)
                result.success(null)
                if (cleanup != null) finishSession(cleanup, Outcome.CANCELLED, 0L)
            }
            else -> result.notImplemented()
        }
    }

    private fun sendOpen(sessionId: Long) {
        val params = state.getCurrentParams() ?: return
        val context = rootRef?.context
        DiagLog.line(context, "overlay send open session=$sessionId")
        channel?.invokeMethod(
            "open",
            mapOf(
                "sessionId" to sessionId,
                "initialMs" to params.initialMs,
                "lang" to params.lang,
                "swapAmountColors" to params.swapAmountColors,
                "dark" to params.dark,
                "insetsDp" to
                    mapOf(
                        "left" to params.insetLeftDp,
                        "top" to params.insetTopDp,
                        "right" to params.insetRightDp,
                        "bottom" to params.insetBottomDp,
                    ),
            ),
            object : MethodChannel.Result {
                override fun success(result: Any?) {}

                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    DiagLog.line(context, "overlay open channel error=$errorCode")
                }

                override fun notImplemented() {
                    DiagLog.line(context, "overlay open channel notImplemented")
                }
            },
        )
    }

    private fun onBlockerClicked() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { onBlockerClicked() }
            return
        }
        val cleanup = state.cancelDirect()
        if (cleanup != null) finishSession(cleanup, Outcome.CANCELLED, 0L)
    }

    private fun scheduleStartTimeout(sessionId: Long) {
        cancelStartTimeout()
        val runnable =
            Runnable {
                startTimeout = null
                val cleanup = state.timeoutStartup(sessionId) ?: return@Runnable
                DiagLog.line(
                    rootRef?.context,
                    "overlay start timeout session=$sessionId phase=${state.getPhase()}",
                )
                finishSession(cleanup, Outcome.FAILED, 0L)
            }
        startTimeout = runnable
        main.postDelayed(runnable, START_TIMEOUT_MS)
    }

    private fun cancelStartTimeout() {
        startTimeout?.let { main.removeCallbacks(it) }
        startTimeout = null
    }

    private fun scheduleCloseTimeout(sessionId: Long) {
        cancelCloseTimeout()
        val runnable =
            Runnable {
                closeTimeout = null
                val cleanup = state.timeoutClosing(sessionId) ?: return@Runnable
                DiagLog.line(
                    rootRef?.context,
                    "overlay close timeout session=$sessionId phase=${state.getPhase()}",
                )
                finishSession(cleanup, Outcome.CANCELLED, 0L)
            }
        closeTimeout = runnable
        main.postDelayed(runnable, CLOSE_TIMEOUT_MS)
    }

    private fun cancelCloseTimeout() {
        closeTimeout?.let { main.removeCallbacks(it) }
        closeTimeout = null
    }

    private fun finishSession(
        cleanup: DateTimeOverlayState.Cleanup,
        outcome: Outcome,
        occurredMs: Long,
    ) {
        if (cleanup.token <= completedCleanupToken) return
        completedCleanupToken = cleanup.token
        cancelStartTimeout()
        cancelCloseTimeout()

        val cb = callback
        val cbSession = callbackSessionId
        clearCallback()
        val context = rootRef?.context

        if (cleanup.abortSessionId != 0L) {
            channel?.invokeMethod(
                "abort",
                mapOf("sessionId" to cleanup.abortSessionId),
            )
        }

        removeViewsAndRestore(rootRef)
        rootRef = null
        DiagLog.line(
            context,
            "overlay cleanup session=${cleanup.sessionId} reason=${cleanup.reason} " +
                "abort=${cleanup.abortSessionId != 0L} " +
                "phase=${cleanup.phaseBeforeCleanup} " +
                "openSent=${cleanup.openSentBeforeCleanup} " +
                "dartReady=${cleanup.dartReadyBeforeCleanup} " +
                "dartStarted=${state.isDartStarted()} execCount=$engineExecuteCount",
        )

        if (cb != null && cbSession == cleanup.sessionId) {
            when (outcome) {
                Outcome.PICKED -> cb.onPicked(cleanup.sessionId, occurredMs)
                Outcome.CANCELLED -> cb.onCancelled(cleanup.sessionId)
                Outcome.FAILED -> cb.onFailed(cleanup.sessionId)
            }
        }
    }

    private fun clearCallback() {
        callback = null
        callbackSessionId = 0L
    }

    private fun removeBlocker() {
        blockerView?.let { blocker ->
            try {
                (blocker.parent as? ViewGroup)?.removeView(blocker)
            } catch (_: Exception) {
                // 已在清理
            }
        }
        blockerView = null
    }

    private fun removeViewsAndRestore(root: FrameLayout?) {
        if (flutterView != null) pauseEngine()
        val fv = flutterView
        flutterView = null
        if (fv != null) {
            try {
                fv.detachFromFlutterEngine()
            } catch (_: Exception) {
                // engine 已销毁
            }
            try {
                (fv.parent as? ViewGroup)?.removeView(fv)
            } catch (_: Exception) {
                // 已移除
            }
        }
        if (root != null) {
            for (view in listOf(blockerView, lifecycleProbe, scrimView)) {
                if (view != null) {
                    try {
                        root.removeView(view)
                    } catch (_: Exception) {
                        // 已移除
                    }
                }
            }
            try {
                root.setBackgroundColor(scrimColor)
            } catch (_: Exception) {
                // root 已销毁
            }
        }
        blockerView = null
        lifecycleProbe = null
        scrimView = null
        lifecycleSuspended = true
    }

    private fun resumeIfFocused() {
        val root = rootRef ?: return
        if (root.windowVisibility == View.VISIBLE && root.hasWindowFocus()) {
            engine?.let { resumeEngine(it) }
        }
    }

    private fun resumeEngine(eng: FlutterEngine) {
        if (!lifecycleSuspended) return
        lifecycleSuspended = false
        flutterView?.visibility = View.VISIBLE
        try {
            eng.renderer.restoreSurfaceProducers()
            eng.lifecycleChannel.appIsResumed()
            eng.lifecycleChannel.aWindowIsFocused()
        } catch (_: Exception) {
            // engine 正在销毁
        }
    }

    private fun pauseEngine() {
        if (lifecycleSuspended) return
        lifecycleSuspended = true
        val eng = engine ?: return
        flutterView?.visibility = View.GONE
        try {
            eng.lifecycleChannel.noWindowsAreFocused()
            eng.lifecycleChannel.appIsInactive()
            eng.lifecycleChannel.appIsPaused()
            eng.systemChannel.sendMemoryPressureWarning()
        } catch (_: Exception) {
            // engine 正在销毁
        }
    }

    private fun readInsetsDp(root: FrameLayout): DoubleArray {
        val insets = root.rootWindowInsets
        var px =
            when {
                insets != null && Build.VERSION.SDK_INT >= 30 -> {
                    val bars =
                        insets.getInsets(
                            WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()
                        )
                    intArrayOf(bars.left, bars.top, bars.right, bars.bottom)
                }
                insets != null && Build.VERSION.SDK_INT >= 28 -> {
                    @Suppress("DEPRECATION")
                    val system =
                        intArrayOf(
                            insets.systemWindowInsetLeft,
                            insets.systemWindowInsetTop,
                            insets.systemWindowInsetRight,
                            insets.systemWindowInsetBottom,
                        )
                    val cutout = insets.displayCutout
                    if (cutout == null) {
                        system
                    } else {
                        intArrayOf(
                            maxOf(system[0], cutout.safeInsetLeft),
                            maxOf(system[1], cutout.safeInsetTop),
                            maxOf(system[2], cutout.safeInsetRight),
                            maxOf(system[3], cutout.safeInsetBottom),
                        )
                    }
                }
                insets != null -> {
                    @Suppress("DEPRECATION")
                    intArrayOf(
                        insets.systemWindowInsetLeft,
                        insets.systemWindowInsetTop,
                        insets.systemWindowInsetRight,
                        insets.systemWindowInsetBottom,
                    )
                }
                else -> intArrayOf(0, 0, 0, 0)
            }
        if (px.all { it <= 0 } && Build.VERSION.SDK_INT < 28) {
            px = visibleFrameInsets(root)
        }
        val density = root.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        return doubleArrayOf(
            px[0] / density.toDouble(),
            px[1] / density.toDouble(),
            px[2] / density.toDouble(),
            px[3] / density.toDouble(),
        )
    }

    /** API 24–27 在系统未下发 insets 时用真实屏幕与可见区域差集兜底。 */
    private fun visibleFrameInsets(root: FrameLayout): IntArray {
        return try {
            val wm =
                root.context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
                    ?: return intArrayOf(0, 0, 0, 0)
            @Suppress("DEPRECATION")
            val display = wm.defaultDisplay ?: return intArrayOf(0, 0, 0, 0)
            val real = android.util.DisplayMetrics()
            @Suppress("DEPRECATION")
            display.getRealMetrics(real)
            val visible = Rect()
            root.getWindowVisibleDisplayFrame(visible)
            if (visible.isEmpty) return intArrayOf(0, 0, 0, 0)
            intArrayOf(
                visible.left.coerceAtLeast(0),
                visible.top.coerceAtLeast(0),
                (real.widthPixels - visible.right).coerceAtLeast(0),
                (real.heightPixels - visible.bottom).coerceAtLeast(0),
            )
        } catch (_: Exception) {
            intArrayOf(0, 0, 0, 0)
        }
    }

    private class OverlayLifecycleView(context: Context) : View(context) {
        var onVisibility: ((Int) -> Unit)? = null
        var onFocus: ((Boolean) -> Unit)? = null

        override fun onWindowVisibilityChanged(visibility: Int) {
            super.onWindowVisibilityChanged(visibility)
            onVisibility?.invoke(visibility)
        }

        override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
            super.onWindowFocusChanged(hasWindowFocus)
            onFocus?.invoke(hasWindowFocus)
        }
    }
}
