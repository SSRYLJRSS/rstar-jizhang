package com.cxincx.spike1_probe

// Debug-only SPIKE-1 probe host. Not production code.
// Adds a TYPE_ACCESSIBILITY_OVERLAY root with a transparent FlutterView attached
// to FlutterEngine(applicationContext, null, false), polls WindowInsets/frames
// without installing any insets listener, and optionally registers a minimal
// flutter/platform clipboard handler.

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.PixelFormat
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import io.flutter.embedding.android.FlutterTextureView
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.JSONMethodCodec
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.json.JSONArray
import org.json.JSONObject

object SpikeOverlayController {
    const val TAG = "Spike1Probe"

    private val main = Handler(Looper.getMainLooper())
    private var root: ProbeRoot? = null
    private var flutterView: FlutterView? = null
    private var engine: FlutterEngine? = null
    private var probeChannel: MethodChannel? = null
    private var platformChannel: MethodChannel? = null
    private var params: WindowManager.LayoutParams? = null
    private var lastHostLine: String = ""
    private var minimalClipboard: Boolean = false
    private var sessionSeq: Int = 0
    private var showSeq: Int = 0
    private var lastKeyLog: String = ""

    private val pollRunnable = object : Runnable {
        override fun run() {
            val r = root ?: return
            logHostMetrics(r, "poll")
            main.postDelayed(this, 120L)
        }
    }

    private var lastInsetEvent: String = ""

    private fun logInsetEvent(v: View, insets: WindowInsets) {
        val line = "v=${v.javaClass.simpleName} " + insetsJson(insets)?.toString()
        if (line != lastInsetEvent) {
            lastInsetEvent = line
            Log.i(TAG, "I rootOnApplyWindowInsets $line")
        }
    }

    fun setHostInset(px: Int) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { setHostInset(px) }
            return
        }
        Log.i(TAG, "HOST_INSET px=$px")
        try {
            probeChannel?.invokeMethod("setHostInset", px, object : MethodChannel.Result {
                override fun success(result: Any?) {}
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    Log.i(TAG, "HOST_INSET error $errorCode $errorMessage")
                }
                override fun notImplemented() {
                    Log.i(TAG, "HOST_INSET notImplemented")
                }
            })
        } catch (t: Throwable) {
            Log.i(TAG, "HOST_INSET exception ${t.javaClass.simpleName}")
        }
    }

    fun setText(text: String) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { setText(text) }
            return
        }
        Log.i(TAG, "SET_TEXT len=${text.length}")
        try {
            probeChannel?.invokeMethod("setText", text, null)
        } catch (t: Throwable) {
            Log.i(TAG, "SET_TEXT exception ${t.javaClass.simpleName}")
        }
    }

    fun dartCommand(cmd: String) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { dartCommand(cmd) }
            return
        }
        Log.i(TAG, "DART_CMD $cmd")
        try {
            probeChannel?.invokeMethod("command", cmd, null)
        } catch (t: Throwable) {
            Log.i(TAG, "DART_CMD exception ${t.javaClass.simpleName}")
        }
    }

    fun status(): String = "attached=${root?.isAttachedToWindow} engine=${engine != null}"

    fun resumeEngine() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { resumeEngine() }
            return
        }
        val eng = engine ?: return
        try {
            eng.renderer.restoreSurfaceProducers()
            eng.lifecycleChannel.appIsResumed()
            eng.lifecycleChannel.aWindowIsFocused()
            Log.i(TAG, "ENGINE_RESUME sent")
        } catch (t: Throwable) {
            Log.i(TAG, "ENGINE_RESUME error ${t.javaClass.simpleName}")
        }
    }

    fun show(rawContext: Context, minimalClipboard: Boolean, adjustResize: Boolean) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { show(rawContext, minimalClipboard, adjustResize) }
            return
        }
        hideInternal()
        showSeq += 1
        val context: Context = rawContext.applicationContext
        val hostContext: Context = SpikeOverlayService.instance ?: rawContext
        this.minimalClipboard = minimalClipboard
        lastHostLine = ""
        lastKeyLog = ""
        Log.i(
            TAG,
            "SHOW #$showSeq sdk=${Build.VERSION.SDK_INT} " +
                "minimalClipboard=$minimalClipboard adjustResize=$adjustResize " +
                "serviceInstance=${SpikeOverlayService.instance != null}",
        )
        try {
            val eng = FlutterEngine(context, null, false)
            engine = eng
            val ch = MethodChannel(eng.dartExecutor.binaryMessenger, "spike1/probe", StandardMethodCodec.INSTANCE)
            ch.setMethodCallHandler { call, result -> onDartCall(call, result) }
            probeChannel = ch
            if (minimalClipboard) registerMinimalClipboard(eng, context)

            val texture = FlutterTextureView(context).apply { setOpaque(false) }
            val fv = FlutterView(context, texture)
            fv.attachToFlutterEngine(eng)
            flutterView = fv

            val r = ProbeRoot(hostContext)
            r.addView(
                fv,
                FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                ),
            )
            root = r
            // Root-only observation (never on FlutterView). The root listener is only
            // for logging/fallback diagnostics; it passes insets through unchanged.
            r.setOnApplyWindowInsetsListener { v, insets ->
                logInsetEvent(v, insets)
                insets
            }

            val wm = hostContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager
            val p =
                WindowManager.LayoutParams(
                    WindowManager.LayoutParams.MATCH_PARENT,
                    WindowManager.LayoutParams.MATCH_PARENT,
                    WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                        WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
                    PixelFormat.TRANSLUCENT,
                )
            p.gravity = Gravity.BOTTOM
            // Default is the preferred path: do not resize; let FlutterView metrics
            // carry the IME inset single-path. `resize` is a control experiment only.
            p.softInputMode =
                if (adjustResize) {
                    WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                } else {
                    WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
                }
            params = p
            wm.addView(r, p)
            Log.i(TAG, "ADDED #$showSeq hw=${r.isHardwareAccelerated} wmContext=${hostContext === SpikeOverlayService.instance}")

            eng.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
            logHostMetrics(r, "afterAdd")
            main.removeCallbacks(pollRunnable)
            main.postDelayed(pollRunnable, 100L)
        } catch (t: Throwable) {
            Log.i(TAG, "SHOW_FAILED ${t.javaClass.name}: ${t.message}")
            hideInternal()
        }
    }

    fun hide() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { hide() }
            return
        }
        Log.i(TAG, "HIDE requested")
        hideInternal()
    }

    private fun hideInternal() {
        main.removeCallbacks(pollRunnable)
        val r = root
        root = null
        flutterView = null
        if (r != null) {
            try {
                val wm = r.context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
                wm.removeViewImmediate(r)
            } catch (t: Throwable) {
                Log.i(TAG, "HIDE removeView error ${t.javaClass.simpleName}")
            }
        }
        try {
            probeChannel?.setMethodCallHandler(null)
        } catch (_: Throwable) {
        }
        probeChannel = null
        try {
            platformChannel?.setMethodCallHandler(null)
        } catch (_: Throwable) {
        }
        platformChannel = null
        try {
            engine?.destroy()
        } catch (_: Throwable) {
        }
        engine = null
    }

    fun dumpNow() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { dumpNow() }
            return
        }
        val r = root ?: run {
            Log.i(TAG, "DUMP no-root")
            return
        }
        lastHostLine = ""
        logHostMetrics(r, "dump")
    }

    private fun onDartCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "log" -> {
                Log.i(TAG, "F " + call.arguments)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun registerMinimalClipboard(eng: FlutterEngine, context: Context) {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val ch = MethodChannel(eng.dartExecutor.binaryMessenger, "flutter/platform", JSONMethodCodec.INSTANCE)
        ch.setMethodCallHandler { call, result ->
            val args = call.arguments
            Log.i(TAG, "P channel=flutter/platform method=${call.method} args=$args")
            try {
                when (call.method) {
                    "Clipboard.setData" -> {
                        val text =
                            when (args) {
                                is org.json.JSONObject -> args.optString("text", "")
                                is Map<*, *> -> args["text"] as? String ?: ""
                                else -> ""
                            }
                        cm.setPrimaryClip(ClipData.newPlainText("text", text))
                        Log.i(TAG, "P setData len=${text.length}")
                        result.success(null)
                    }
                    "Clipboard.getData" -> {
                        val text = readClipboard(context, cm)
                        Log.i(TAG, "P getData -> ${if (text == null) "null" else "len=${text.length}"}")
                        if (text == null) result.success(null) else result.success(mapOf<String, Any>("text" to text))
                    }
                    "Clipboard.hasStrings" -> {
                        val has = readClipboard(context, cm) != null
                        Log.i(TAG, "P hasStrings -> $has")
                        result.success(mapOf<String, Any>("value" to has))
                    }
                    "Clipboard.clear" -> {
                        cm.clearPrimaryClip()
                        result.success(null)
                    }
                    else -> {
                        // Keep unrelated platform calls harmless for this probe.
                        result.success(null)
                    }
                }
            } catch (t: Throwable) {
                Log.i(TAG, "P error method=${call.method} ${t.javaClass.name}: ${t.message}")
                result.error("probe_error", t.message, null)
            }
        }
        platformChannel = ch
    }

    private fun readClipboard(context: Context, cm: ClipboardManager): String? {
        return try {
            val clip = cm.primaryClip ?: return null
            if (clip.itemCount == 0) return null
            clip.getItemAt(0).coerceToText(context)?.toString()
        } catch (t: Throwable) {
            Log.i(TAG, "P readClipboard error ${t.javaClass.name}: ${t.message}")
            null
        }
    }

    fun onKeyEvent(event: KeyEvent) {
        if (event.keyCode != KeyEvent.KEYCODE_BACK) return
        val line = "action=${event.action} repeat=${event.repeatCount} fvFocus=${SpikeOverlayController.flutterView?.hasFocus()} rootFocus=${root?.isFocused} imeActive=${imeState().first} imeAccepting=${imeState().second}"
        if (line != lastKeyLog) {
            lastKeyLog = line
            Log.i(TAG, "K back $line")
        }
    }

    fun imeState(): Pair<Boolean, Boolean> {
        val c = root?.context ?: return Pair(false, false)
        val imm = c.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return Pair(false, false)
        return Pair(imm.isActive, imm.isAcceptingText)
    }

    private fun logHostMetrics(r: ProbeRoot, reason: String) {
        try {
            val fv = flutterView ?: return
            val json = JSONObject()
            json.put("reason", reason)
            json.put("sdk", Build.VERSION.SDK_INT)
            json.put("root", JSONArray().put(r.width).put(r.height))
            val loc = IntArray(2)
            r.getLocationOnScreen(loc)
            json.put("rootLoc", JSONArray().put(loc[0]).put(loc[1]))
            val dm = r.resources.displayMetrics
            json.put("screenPx", JSONArray().put(dm.widthPixels).put(dm.heightPixels))
            json.put("fv", JSONArray().put(fv.width).put(fv.height))
            json.put("density", r.resources.displayMetrics.density)
            json.put("hw", r.isHardwareAccelerated)
            json.put("rootFocus", r.isFocused)
            json.put("windowFocus", r.hasWindowFocus())
            json.put("fvFocus", fv.hasFocus())
            val (imeActive, imeAccepting) = imeState()
            json.put("imeActive", imeActive)
            json.put("imeAccepting", imeAccepting)
            json.put("softInputMode", params?.softInputMode)
            val rect = Rect()
            r.getWindowVisibleDisplayFrame(rect)
            json.put("vframe", JSONArray().put(rect.left).put(rect.top).put(rect.right).put(rect.bottom))
            json.put("rwi", insetsJson(r.rootWindowInsets))
            json.put("fvi", insetsJson(fv.rootWindowInsets))
            val line = json.toString()
            if (line != lastHostLine) {
                lastHostLine = line
                Log.i(TAG, "H " + line)
            }
        } catch (t: Throwable) {
            Log.i(TAG, "H error ${t.javaClass.name}: ${t.message}")
        }
    }

    private fun insetsJson(insets: WindowInsets?): JSONObject? {
        if (insets == null) return null
        val o = JSONObject()
        try {
            if (Build.VERSION.SDK_INT >= 30) {
                val ime = insets.getInsets(WindowInsets.Type.ime())
                val bars = insets.getInsets(WindowInsets.Type.systemBars())
                val gestures = insets.getInsets(WindowInsets.Type.systemGestures())
                o.put("imeB", ime.bottom)
                o.put("imeTL", JSONArray().put(ime.top).put(ime.left))
                o.put("imeR", ime.right)
                o.put("imeVisible", insets.isVisible(WindowInsets.Type.ime()))
                o.put("barsB", bars.bottom)
                o.put("barsT", bars.top)
                o.put("barsL", bars.left)
                o.put("barsR", bars.right)
                o.put("gesturesB", gestures.bottom)
                o.put("cutoutB", insets.displayCutout?.safeInsetBottom ?: 0)
                o.put("cutoutT", insets.displayCutout?.safeInsetTop ?: 0)
            } else {
                o.put("sysWinB", insets.systemWindowInsetBottom)
                o.put("sysWinT", insets.systemWindowInsetTop)
                o.put("sysWinL", insets.systemWindowInsetLeft)
                o.put("sysWinR", insets.systemWindowInsetRight)
                o.put("stableB", insets.stableInsetBottom)
                o.put("stableT", insets.stableInsetTop)
                o.put("stableL", insets.stableInsetLeft)
                o.put("stableR", insets.stableInsetRight)
                if (Build.VERSION.SDK_INT >= 28) {
                    o.put("cutoutB", insets.displayCutout?.safeInsetBottom ?: 0)
                    o.put("cutoutT", insets.displayCutout?.safeInsetTop ?: 0)
                }
            }
        } catch (t: Throwable) {
            o.put("err", t.javaClass.simpleName + ":" + t.message)
        }
        return o
    }

    class ProbeRoot(context: Context) : FrameLayout(context) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            SpikeOverlayController.onKeyEvent(event)
            return super.dispatchKeyEvent(event)
        }

        override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
            super.onWindowFocusChanged(hasWindowFocus)
            Log.i(TAG, "FOCUS root=$hasWindowFocus rootFocus=$isFocused fvFocus=${SpikeOverlayController.flutterView?.hasFocus()}")
            if (hasWindowFocus) SpikeOverlayController.resumeEngine()
        }
    }
}
