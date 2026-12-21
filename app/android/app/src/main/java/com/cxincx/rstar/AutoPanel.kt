package com.cxincx.rstar

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.ComponentCallbacks
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.GridLayout
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Space
import android.widget.TextView
import android.widget.Toast
import com.cxincx.rstar_flutter.R
import org.json.JSONObject
import java.io.File
import java.math.BigDecimal
import java.math.RoundingMode
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit

/**
 * 自动记账确认悬浮窗（WP-23a2 / ADR-0020；视觉与分类交互见 UI-12；备注/照片见 ADR-0078）。
 *
 * 由无障碍服务以 `TYPE_ACCESSIBILITY_OVERLAY` 盖在支付页上；数据与入库全部在 Rust：
 * - 数据：`nativePanelData(draftId)` → panel_json；
 * - 保存：`nativeConfirmDraft(...)`（金额/分类/账户/备注 + photosJson staging 清单）；
 * - 取消：`nativeDiscardDraft(draftId)`；存草稿 = 关闭（草稿本来就在库里；面板新填
 *   备注/照片不随草稿保存，有改动时先确认告知）。
 *
 * 通知常驻栏「+」复用同一面板（ADR-0066）：`"quick": true` 时无草稿，但同样提供
 * 备注与照片，保存走 `QuickEntry.nativeQuickConfirm(...)`，关闭只关窗。
 *
 * 照片只在选图时压缩到 `<filesDir>/panel-photo-stage/<photoToken>/`；最终文件与
 * `details.img_json` 由 Rust 在确认 JNI 内同事务创建。Kotlin 只清理 staging/cache
 * 临时文件、绝不删除最终照片；关闭收尾按「保存任务 → mediaIo 终止 → 删 session」
 * 排队，避免保存提交后删图。
 *
 * 这里只做原生 View 渲染与输入收集，不查库、不算余额、不实现判重/幂等。
 * 全部交互（含完整分类选择器、照片来源/存草稿确认层）都在同一个悬浮窗实例内。
 */
class AutoPanel private constructor(
    private val service: RstarAccessibilityService,
    private val draftId: Long,
    private val data: JSONObject,
) {
    private val wm = service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val theme =
        AutoPanelTheme(service, data.optBoolean("swapAmountColors", true))

    private lateinit var root: FrameLayout
    private lateinit var panel: LinearLayout
    private lateinit var amountInput: EditText
    private lateinit var remarkInput: EditText
    private lateinit var scroll: ScrollView
    private lateinit var body: LinearLayout
    private lateinit var windowParams: WindowManager.LayoutParams

    private lateinit var categorySection: LinearLayout
    private lateinit var categoryHeader: TextView
    private lateinit var groupTabs: LinearLayout
    private lateinit var categoryGrid: GridLayout

    private lateinit var accountSection: LinearLayout
    private lateinit var accountGrid: GridLayout

    private lateinit var transferSection: LinearLayout
    private lateinit var sourceGrid: GridLayout
    private lateinit var targetGrid: GridLayout

    private lateinit var photoCountLabel: TextView
    private lateinit var photoAddButton: FrameLayout
    private lateinit var photoStrip: HorizontalScrollView
    private lateinit var photoStripRow: LinearLayout
    private val deleteButtons = mutableListOf<View>()
    private lateinit var saveAction: TextView
    private var draftAction: TextView? = null

    private val tabViews = mutableListOf<TextView>()
    private val actionButtons = mutableListOf<TextView>()

    /** 当前输入状态（进入/返回完整选择器、旋转时都只改这些字段，不重建输入框）。 */
    private var kind: Int = data.optInt("kind", 0)
    private var categoryId: Long = 0
    private var selectedGroup: String? = null
    private var accountId: Long = data.optLong("accountId", 0)
    private var targetId: Long = data.optLong("targetAccountId", 0)
    private var saving = false

    /** 当前面板 session 的 staging token（32 hex）；每次面板打开唯一。 */
    private val photoToken = PanelPhotoStore.newToken()
    private val photos = mutableListOf<PanelPhoto>()
    private var photoSeq = 0
    private var photoBusy = false
    private var savedScrollY = 0
    private var overlayAttached = false
    private var photoSourceSheet: PanelPhotoSourceSheet? = null
    private var confirmDialog: PanelConfirmDialog? = null

    private data class PendingPhoto(val requestToken: String, val source: String)

    private var pendingPhotoRequest: PendingPhoto? = null

    /** 键盘高度（px）：悬浮窗不被系统 resize，自行抬升面板并收缩滚动区。 */
    private var imeInsetPx = 0

    /** 滚动区外固定高度的稳定上界，避免面板被窗口约束时读到被挤压的 0 高动作栏。 */
    private var chromeHeightCache = 0

    /**
     * 中部内容高度是否已在本次显示内定下：定高后切档、分类/账户增减只滚动或留白，
     * 不再改 scroll 高度；否则面板会随内容伸缩，且矮下去后回不到原高度。
     * 只有窗口尺寸真正变化（旋转、分屏）才重置，允许重新定一次。
     */
    private var scrollHeightLocked = false

    /**
     * 保存/取消要走 JNI 读 SQLite，不能占主线程（通知监听持锁时最长 5 秒 busy_timeout）。
     * 面板自己的单线程就够：同一时刻只有一个保存动作；dismiss 收尾也排在此队列，
     * 排在保存任务之后、等 mediaIo 终止再删 staging。
     */
    private val io = Executors.newSingleThreadExecutor()

    /** 照片压缩与缩略图解码专用后台线程；不等待 io，避免与收尾互相等待。 */
    private val mediaIo = Executors.newSingleThreadExecutor()

    /** 所有异步结果回主线程；入口检查 dismissed/token，不依赖已 detach 的 root.post。 */
    private val uiHandler = Handler(Looper.getMainLooper())

    /** dismiss 后不再回写 UI；保存线程就绪时可能面板已被关闭/替换。 */
    @Volatile
    private var dismissed = false

    /** 通知常驻栏「+」面板：无草稿，关闭不删库、保存走 QuickEntry。 */
    private val quick = data.optBoolean("quick", false)

    /** 快速面板打开时的账本 id（保存时随请求回传，Rust 再核对仍是当前账本）。 */
    private val bookId: Long = data.optLong("bookId", 0)

    private val labels = data.optJSONObject("labels") ?: JSONObject()
    private val accounts = data.optJSONArray("accounts") ?: org.json.JSONArray()
    private val categories = data.optJSONObject("categories") ?: JSONObject()

    /** 面板打开时刻（截断到分钟）；草稿 timeMs<=0 与快速面板以它为初值。 */
    private val openedAtMs: Long = System.currentTimeMillis()
    private val panelOpenMs: Long = openedAtMs - Math.floorMod(openedAtMs, 60_000L)
    private var occurredMs: Long =
        data.optLong("timeMs", 0L).takeIf { it > 0L } ?: panelOpenMs
    private var timeRow: TextView? = null
    private var timeZoneReceiver: BroadcastReceiver? = null
    private var timeRefreshRegistered = false
    private var overlayCallbackSessionId = 0L
    private var awaitingOverlayCallback = false
    private val configCallbacks =
        object : ComponentCallbacks {
            override fun onConfigurationChanged(newConfig: Configuration) {
                refreshTimeRow()
            }

            override fun onLowMemory() {}
        }
    private val timeOverlayCallback =
        object : DateTimeOverlayHost.Callback {
            override fun onPicked(sessionId: Long, occurredMs: Long) {
                if (!acceptOverlayCallback(sessionId)) return
                if (occurredMs > 0L) this@AutoPanel.occurredMs = occurredMs
                refreshTimeRow()
                refreshControls()
                restoreTimeRowA11yFocus()
            }

            override fun onCancelled(sessionId: Long) {
                if (!acceptOverlayCallback(sessionId)) return
                refreshControls()
                restoreTimeRowA11yFocus()
            }

            override fun onFailed(sessionId: Long) {
                if (!acceptOverlayCallback(sessionId)) return
                refreshControls()
                val message = labels.optString("autoPanelTimeUnavailable")
                if (message.isNotEmpty()) toast(message)
                restoreTimeRowA11yFocus()
            }
        }

    /** 面板偏好：用户把哪些分类放进「常用」（CSV id，按最近使用排序）。 */
    private val prefs by lazy {
        service.getSharedPreferences("auto_panel", Context.MODE_PRIVATE)
    }

    /**
     * 常用顺序快照（key = kind）：面板打开后每个档位只取一次，本次面板内只读。
     * 点击分类只写偏好，下次打开才重排；否则被点的分类会立刻跳到第一位。
     */
    private val commonOrder = HashMap<Int, List<Long>>()

    /** 完整分类选择层（null = 未打开）；与主面板同一悬浮窗，不新开窗口。 */
    private var picker: View? = null

    /** 显示面板；返回实例（服务可持有以便关闭）。 */
    fun show(): AutoPanel {
        build()
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            // 可获取焦点（备注输入需要 IME）；不拦截按键以外的系统手势
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            android.graphics.PixelFormat.TRANSLUCENT,
        )
        params.gravity = Gravity.BOTTOM
        // 悬浮窗不是 Activity，默认不会给 IME 让位；显式 resize 让导入备注时底部
        // 取消/保存仍在键盘之上，滚动区按新高度重算（onSizeChanged 解锁一次）。
        params.softInputMode = WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
        windowParams = params
        try {
            io.execute {
                PanelPhotoStore.purgeStaleSessions(service.filesDir, service.cacheDir)
            }
        } catch (_: RejectedExecutionException) {
            // 极小窗口：面板被立即关闭，跳过过期清理
        }
        wm.addView(root, params)
        overlayAttached = true
        registerTimeRefresh()
        root.post {
            val hw = root.isHardwareAccelerated
            DiagLog.line(service, "panel shown hw=$hw")
        }
        return this
    }

    /**
     * 关闭面板并收尾（服务销毁/保存成功/取消/关闭共用）。
     *
     * 固定顺序：标记 dismissed → unregister 待取图回调 → 关浮层/输入法/撤窗 →
     * `mediaIo.shutdown()`（让压缩任务在结束点自清产物）→ 把唯一收尾任务排到 `io`
     * 队列尾部（先等 mediaIo 终止，再删本 session staging）→ `io.shutdown()`。
     * 保存 JNI 任务在 `io` 上先于收尾执行，Rust 已决定最终文件去留，Kotlin 永不删最终目录。
     */
    fun dismiss() {
        if (dismissed) return
        dismissed = true
        pendingPhotoRequest?.let { PanelPhotoResultBus.unregister(it.requestToken) }
        pendingPhotoRequest = null
        photoSourceSheet?.close()
        photoSourceSheet = null
        confirmDialog?.close()
        confirmDialog = null
        closePicker()
        hideIme()
        overlayCallbackSessionId = 0L
        awaitingOverlayCallback = false
        unregisterTimeRefresh()
        DateTimeOverlayHost.close(root)
        try {
            if (overlayAttached || root.isAttachedToWindow) {
                wm.removeView(root)
            }
        } catch (_: Exception) {
            // 已移除
        }
        overlayAttached = false
        mediaIo.shutdown()
        val cleanup = Runnable {
            val terminated = try {
                mediaIo.awaitTermination(10, TimeUnit.SECONDS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                false
            }
            PanelPhotoStore.deleteSessionDir(service.filesDir, photoToken)
            if (!terminated) {
                // 压缩任务超时仍未结束：等它终止后再清一次，避免晚到的 mkdirs/rename
                // 在本次清理之后重建 session 目录；若进程随后退出，由下次打开面板的
                // purgeStaleSessions（24h 阈值）兜底，不长期累积。
                Thread({
                    try {
                        mediaIo.awaitTermination(Long.MAX_VALUE, TimeUnit.NANOSECONDS)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                    }
                    PanelPhotoStore.deleteSessionDir(service.filesDir, photoToken)
                }, "rstar-panel-cleanup-late").apply {
                    isDaemon = true
                    priority = Thread.MIN_PRIORITY
                    start()
                }
            }
        }
        try {
            io.execute(cleanup)
            io.shutdown()
        } catch (_: RejectedExecutionException) {
            // io 已因异常关闭：用一次性 daemon 线程做同样的收尾
            Thread(cleanup, "rstar-panel-cleanup").apply {
                isDaemon = true
                start()
            }
        }
    }

    private fun detachOverlay() {
        if (!overlayAttached) return
        overlayCallbackSessionId = 0L
        awaitingOverlayCallback = false
        DateTimeOverlayHost.close(root)
        try {
            if (root.isAttachedToWindow) wm.removeView(root)
        } catch (_: Exception) {
            // 已移除
        }
        overlayAttached = false
    }

    private fun reattachOverlay() {
        if (dismissed || overlayAttached) return
        try {
            wm.addView(root, windowParams)
            overlayAttached = true
        } catch (_: Exception) {
            // 加窗失败：保持面板关闭，由用户重新唤起
        }
    }

    /** 注册时区广播与配置变化；面板存活期间时间行随系统时区即时刷新，epoch 不变。 */
    private fun registerTimeRefresh() {
        if (timeRefreshRegistered) return
        timeRefreshRegistered = true
        val receiver =
            object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action == Intent.ACTION_TIMEZONE_CHANGED) refreshTimeRow()
                }
            }
        timeZoneReceiver = receiver
        try {
            val filter = IntentFilter(Intent.ACTION_TIMEZONE_CHANGED)
            if (Build.VERSION.SDK_INT >= 33) {
                service.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                service.registerReceiver(receiver, filter)
            }
        } catch (_: Exception) {
            timeZoneReceiver = null
        }
        try {
            service.registerComponentCallbacks(configCallbacks)
        } catch (_: Exception) {
            // 配置回调注册失败不影响时间行初始显示
        }
    }

    private fun unregisterTimeRefresh() {
        if (!timeRefreshRegistered) return
        timeRefreshRegistered = false
        try {
            timeZoneReceiver?.let { service.unregisterReceiver(it) }
        } catch (_: Exception) {
            // 尚未注册或已注销
        }
        timeZoneReceiver = null
        try {
            service.unregisterComponentCallbacks(configCallbacks)
        } catch (_: Exception) {
            // 未注册
        }
    }

    private fun refreshTimeRow() {
        val row = timeRow ?: return
        val formatted = PanelTime.formatDateTime(occurredMs, TimeZone.getDefault())
        row.text = formatted
        row.contentDescription = "${labels.optString("time")} $formatted".trim()
    }

    private fun openDateTimeOverlay() {
        if (dismissed || saving || photoBusy || pendingPhotoRequest != null) return
        if (DateTimeOverlayHost.isShowing(root)) return
        hideIme()
        val lang = PanelTime.normalizeLang(data.optString("lang"))
        overlayCallbackSessionId = 0L
        awaitingOverlayCallback = true
        val sessionId = DateTimeOverlayHost.open(
            root,
            occurredMs,
            lang,
            data.optBoolean("swapAmountColors", true),
            theme.dark,
            theme.scrim,
            timeOverlayCallback,
        )
        if (awaitingOverlayCallback) {
            overlayCallbackSessionId = sessionId
            awaitingOverlayCallback = false
        }
        refreshControls()
    }

    /** 只接受当前打开会话的终态回调；宿主同步失败（session=0）也走同一条校验。 */
    private fun acceptOverlayCallback(sessionId: Long): Boolean {
        if (dismissed) return false
        if (awaitingOverlayCallback) {
            awaitingOverlayCallback = false
            overlayCallbackSessionId = sessionId
            return true
        }
        if (sessionId != overlayCallbackSessionId) return false
        overlayCallbackSessionId = 0L
        return true
    }

    /** 关闭 overlay 后按固定成功条件把无障碍焦点还给时间行；announce 只作补充。 */
    private fun restoreTimeRowA11yFocus() {
        uiHandler.post {
            if (dismissed) return@post
            val row = timeRow ?: return@post
            val attached = row.isAttachedToWindow
            val shown = row.isShown
            val focusable = row.isFocusable
            if (!attached || !shown || !focusable) {
                DiagLog.line(
                    service,
                    "time row a11y focus unavailable attached=$attached shown=$shown focusable=$focusable",
                )
                return@post
            }
            val requested = row.requestFocus()
            row.sendAccessibilityEvent(AccessibilityEvent.TYPE_VIEW_FOCUSED)
            val a11yFocused =
                row.performAccessibilityAction(
                    AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS,
                    null,
                )
            if (!requested || !a11yFocused) {
                DiagLog.line(
                    service,
                    "time row a11y focus incomplete request=$requested a11y=$a11yFocused",
                )
                return@post
            }
            row.announceForAccessibility(labels.optString("time"))
        }
    }

    // ---- UI ----

    private fun build() {
        root = RootLayout(service).apply {
            setBackgroundColor(theme.scrim)
            isClickable = true // 拦截面板外的点击，避免穿透到支付页
            // 保存中忽略遮罩点击，避免重复提交/关闭竞态
            setOnClickListener { if (!saving) dismiss() }
            setOnApplyWindowInsetsListener { _, insets ->
                updateImeInset()
                insets
            }
            viewTreeObserver.addOnGlobalLayoutListener { updateImeInset() }
        }
        panel = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            background = theme.roundedTop(theme.sheet, 20)
            isClickable = true // 吃掉面板内点击，避免透传到遮罩
            setPadding(theme.dp(16), theme.dp(6), theme.dp(16), theme.dp(16))
        }
        root.addView(
            panel,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ).apply { gravity = Gravity.BOTTOM },
        )

        buildHeader()
        buildAmount()
        buildTabs()
        buildBody()
        buildActions()
        selectKind(kind)
    }

    /** 标题行：“自动记账”/“快速记账”、账本名、关闭（✕：草稿面板=取消并删草稿，快速面板=只关窗）。 */
    private fun buildHeader() {
        val header = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, theme.dp(2), 0, theme.dp(2))
        }
        header.addView(tv(labels.optString("title"), 16f, theme.textPrimary, bold = true))
        header.addView(
            tv(data.optString("bookName"), 13f, theme.textSecondary).apply {
                singleLineEllipsize()
            },
            LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = theme.dp(8) },
        )
        header.addView(
            tv("✕", 18f, theme.textTertiary).apply {
                gravity = Gravity.CENTER
                // 草稿面板：标题 ✕ = 取消（nativeDiscardDraft 后关闭）；快速面板无草稿可删，只关窗。
                setOnClickListener {
                    if (!saving) {
                        if (quick) dismiss() else discard()
                    }
                }
            },
            LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)),
        )
        panel.addView(header)
    }

    /** 金额：浅色输入表面 + 32sp，文字与边框之间留白；点它弹系统数字键盘。 */
    private fun buildAmount() {
        val surface = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            background = theme.rounded(theme.fill, 16)
            setPadding(theme.dp(16), theme.dp(10), theme.dp(16), theme.dp(10))
        }
        amountInput = EditText(service).apply {
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL
            isSingleLine = true
            // 金额为 0（快速面板、或金额没解析出来的草稿）时不预填，只给占位提示：
            // 用户点进来直接输数字，不用先删掉「0.00」。非零草稿金额仍照常预填。
            val cents = data.optLong("amountCents", 0)
            if (cents != 0L) {
                setText(yuanText(cents))
                setSelection(text.length)
            } else {
                hint = yuanText(0)
                setHintTextColor(theme.textTertiary)
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 32f)
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(amountColor())
            gravity = Gravity.END or Gravity.CENTER_VERTICAL
            background = null
            setPadding(0, theme.dp(2), 0, theme.dp(2))
        }
        surface.addView(amountInput, LinearLayout.LayoutParams(0, -2, 1f))
        panel.addView(
            surface,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )
    }

    /** 支出 / 收入 / 转账三档。 */
    private fun buildTabs() {
        val bar = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            background = theme.rounded(theme.fill, 12)
            setPadding(theme.dp(3), theme.dp(3), theme.dp(3), theme.dp(3))
        }
        listOf(
            labels.optString("expense") to 0,
            labels.optString("income") to 1,
            labels.optString("transfer") to 2,
        ).forEach { (name, k) ->
            val t = TextView(service).apply {
                text = name
                gravity = Gravity.CENTER
                setPadding(theme.dp(2), theme.dp(8), theme.dp(2), theme.dp(8))
                singleLineAutoSize(11f, 15f)
                setOnClickListener { if (!saving) selectKind(k) }
            }
            bar.addView(t, LinearLayout.LayoutParams(0, -2, 1f))
            tabViews.add(t)
        }
        panel.addView(
            bar,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(10) },
        )
    }

    private fun buildBody() {
        scroll = ScrollView(service).apply {
            isFillViewport = false
            overScrollMode = View.OVER_SCROLL_NEVER
        }
        body = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        // 首次布局按内容定高；定高后内容再变（切档、分类/账户增减）也不动滚动区高度。
        body.addOnLayoutChangeListener { _, _, top, _, bottom, _, oldTop, _, oldBottom ->
            if (bottom - top != oldBottom - oldTop) applyScrollHeight()
        }
        scroll.addView(body)

        // 分类：标题行（当前“大类 / 小类” + 全部）、一级大类横向切换、当前组四列快捷小类
        categorySection = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        val catHeaderRow = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        categoryHeader = tv("", 13f, theme.textSecondary).apply { singleLineEllipsize() }
        catHeaderRow.addView(categoryHeader, LinearLayout.LayoutParams(0, -2, 1f))
        catHeaderRow.addView(
            tv(labels.optString("all"), 13f, theme.accent, bold = true).apply {
                gravity = Gravity.CENTER
                setPadding(theme.dp(12), theme.dp(8), theme.dp(2), theme.dp(8))
                setOnClickListener { if (!saving) openPicker() }
            },
        )
        categorySection.addView(catHeaderRow)

        val groupScroll = HorizontalScrollView(service).apply {
            isHorizontalScrollBarEnabled = false
            isFillViewport = true
            // 一级分组多到一屏放不下：右侧渐隐提示还能横滑（只在可滚动时绘制）。
            isHorizontalFadingEdgeEnabled = true
            setFadingEdgeLength(theme.dp(24))
        }
        groupTabs = LinearLayout(service).apply { orientation = LinearLayout.HORIZONTAL }
        groupScroll.addView(groupTabs)
        categorySection.addView(
            groupScroll,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(2) },
        )
        categoryGrid = grid(4)
        categorySection.addView(categoryGrid)
        body.addView(categorySection)

        // 账户（支出/收入）
        accountSection = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        accountSection.addView(sectionLabel(labels.optString("account")))
        accountGrid = grid(4)
        accountSection.addView(accountGrid)
        body.addView(
            accountSection,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )

        // 转账：转出 / 转入账户左右同排，长名称单行省略
        transferSection = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        transferSection.addView(sectionLabel(labels.optString("transfer")))
        val transferRow = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.TOP
        }
        sourceGrid = grid(2)
        targetGrid = grid(2)
        transferRow.addView(sourceGrid, LinearLayout.LayoutParams(0, -2, 1f))
        transferRow.addView(
            tv("→", 16f, theme.textTertiary).apply {
                gravity = Gravity.TOP
                setPadding(theme.dp(6), theme.dp(12), theme.dp(6), 0)
            },
            LinearLayout.LayoutParams(-2, -2),
        )
        transferRow.addView(targetGrid, LinearLayout.LayoutParams(0, -2, 1f))
        transferSection.addView(transferRow)
        body.addView(
            transferSection,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )

        // 时间：单一可点语义节点，TalkBack 读「时间 + 日期时间」，点击进入同一滚轮。
        val row =
            TextView(service).apply {
                minHeight = theme.dp(48)
                gravity = Gravity.CENTER_VERTICAL
                setPadding(theme.dp(12), theme.dp(10), theme.dp(12), theme.dp(10))
                background = theme.rounded(theme.fill, 12)
                setTextColor(theme.textPrimary)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                isClickable = true
                isFocusable = true
                isFocusableInTouchMode = true
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
                setOnClickListener { openDateTimeOverlay() }
            }
        timeRow = row
        refreshTimeRow()
        body.addView(
            sectionLabel(labels.optString("time")),
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )
        body.addView(
            row,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(4) },
        )

        // 备注：快速与草稿两端都显示（ADR-0078 恢复快速面板备注）；三档类型都保留。
        remarkInput = EditText(service).apply {
            setText(data.optString("remark"))
            hint = labels.optString("remarkHint")
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            gravity = Gravity.TOP or Gravity.START
            setSingleLine(false)
            minLines = 1
            maxLines = 3
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            setHintTextColor(theme.textTertiary)
            background = theme.rounded(theme.fill, 12)
            setPadding(theme.dp(12), theme.dp(9), theme.dp(12), theme.dp(9))
            setOnFocusChangeListener { _, hasFocus ->
                if (hasFocus) {
                    // 备注在滚动区靠下：键盘弹出后滚动区会变矮，主动滚到输入框可见。
                    post {
                        if (!dismissed) {
                            scroll.smoothScrollTo(0, (remarkInput.top - theme.dp(6)).coerceAtLeast(0))
                        }
                    }
                }
            }
        }
        body.addView(
            sectionLabel(labels.optString("remark")),
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )
        body.addView(
            remarkInput,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(4) },
        )

        buildPhotoSection()

        // 中间内容独立滚动，高度不超过 55% 屏幕；面板每次显示后首次布局按内容定高一次。
        panel.addView(
            scroll,
            LinearLayout.LayoutParams(-1, maxScrollHeight()).apply { topMargin = theme.dp(2) },
        )
    }

    /** 照片行（标签 + 计数 + 48dp 添加按钮）与横向缩略图条。 */
    private fun buildPhotoSection() {
        val photoRow = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = theme.dp(48)
        }
        val photoLabel = tv(labels.optString("photos"), 13f, theme.textSecondary).apply {
            singleLineEllipsize()
        }
        photoRow.addView(photoLabel, LinearLayout.LayoutParams(-2, -2))
        photoCountLabel = tv("0/${PanelPhotoStore.MAX_PANEL_PHOTOS}", 12f, theme.textTertiary).apply {
            singleLineEllipsize()
        }
        photoRow.addView(
            photoCountLabel,
            LinearLayout.LayoutParams(-2, -2).apply { marginStart = theme.dp(4) },
        )
        photoRow.addView(
            Space(service),
            LinearLayout.LayoutParams(0, 1, 1f),
        )
        photoAddButton = FrameLayout(service).apply {
            background = theme.rounded(theme.fill, 12)
            isClickable = true
            isFocusable = true
            contentDescription = labels.optString("photoAdd")
            setOnClickListener { showPhotoSource() }
        }
        val addIcon = ImageView(service).apply {
            setImageResource(R.drawable.ic_panel_camera)
            setColorFilter(theme.textSecondary)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        photoAddButton.addView(
            addIcon,
            FrameLayout.LayoutParams(theme.dp(20), theme.dp(20)).apply { gravity = Gravity.CENTER },
        )
        photoRow.addView(
            photoAddButton,
            LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)),
        )
        body.addView(
            photoRow,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
        )

        photoStrip = HorizontalScrollView(service).apply {
            visibility = View.GONE
            isHorizontalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            isHorizontalFadingEdgeEnabled = true
            setFadingEdgeLength(theme.dp(24))
            setPadding(0, theme.dp(6), 0, theme.dp(6))
            layoutParams = LinearLayout.LayoutParams(-1, theme.dp(84)).apply {
                topMargin = theme.dp(4)
            }
        }
        photoStripRow = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        photoStrip.addView(
            photoStripRow,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        body.addView(photoStrip)
    }

    private fun buildActions() {
        panel.addView(
            View(service).apply { setBackgroundColor(theme.hairline) },
            LinearLayout.LayoutParams(-1, theme.dp(1)).apply { topMargin = theme.dp(10) },
        )
        val actions = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, theme.dp(10), 0, 0)
        }
        val cancel = actionButton(labels.optString("cancel"), primary = false) {
            if (!saving) {
                if (quick) dismiss() else discard()
            }
        }
        val draft = actionButton(labels.optString("draft"), primary = false) {
            // 存草稿：草稿本来就在库里，提示后关闭；面板新填备注/照片不随草稿保存，
            // 有改动时先用确认层告知再关闭（不写库、不改草稿）。
            if (saving) return@actionButton
            if (photoBusy || pendingPhotoRequest != null) {
                toast(labels.optString("photoBusy"))
                return@actionButton
            }
            val remarkNow = remarkInput.text.toString()
            if (photos.isEmpty() && remarkNow == data.optString("remark")) {
                toast(labels.optString("draftSaved"))
                dismiss()
            } else {
                showDropConfirm()
            }
        }
        val save = actionButton(labels.optString("save"), primary = true) { save() }
        saveAction = save
        // 快速面板没有草稿，隐藏「存草稿」，只留取消/保存两键。
        val buttons = if (quick) {
            listOf(cancel, save)
        } else {
            draftAction = draft
            listOf(cancel, draft, save)
        }
        for (b in buttons) {
            actions.addView(
                b,
                LinearLayout.LayoutParams(0, -2, 1f).apply {
                    marginStart = theme.dp(4)
                    marginEnd = theme.dp(4)
                },
            )
            actionButtons.add(b)
        }
        panel.addView(actions)
        refreshControls()
    }

    // ---- 状态 ----

    private fun selectKind(k: Int) {
        kind = k
        tabViews.forEachIndexed { i, v ->
            val selected = i == k
            v.setTextColor(if (selected) theme.accent else theme.textSecondary)
            v.setTypeface(null, if (selected) Typeface.BOLD else Typeface.NORMAL)
            v.background = if (selected) theme.rounded(theme.accentSoft, 10) else null
        }
        amountInput.setTextColor(amountColor())

        val all = cats(k)
        // 切档后原分类可能不属于新类型：丢弃选择，避免把其他类型分类 id 传给 Rust。
        if (categoryId != 0L && all.none { it.id == categoryId }) {
            categoryId = 0
            selectedGroup = null
        }

        val transfer = k == 2
        categorySection.visibility = if (transfer) View.GONE else View.VISIBLE
        accountSection.visibility = if (transfer) View.GONE else View.VISIBLE
        transferSection.visibility = if (transfer) View.VISIBLE else View.GONE

        fillCategories()
        fillAccounts()
        if (transfer) fillTargets()
    }

    private fun amountColor(): Int = when (kind) {
        1 -> theme.income
        2 -> theme.textPrimary
        else -> theme.expense
    }

    /** 分类区：当前组标题、一级大类横向切换、本组四列快捷小类（最多 12 个，常用优先）。 */
    private fun fillCategories() {
        val all = cats(kind)
        if (kind == 2 || all.isEmpty()) {
            categorySection.visibility = View.GONE
            return
        }
        categorySection.visibility = View.VISIBLE
        val groups = all.map { it.group }.distinct()
        if (selectedGroup == null || groups.none { it == selectedGroup }) {
            selectedGroup = all.firstOrNull { it.id == categoryId }?.group ?: groups.first()
        }

        val current = all.firstOrNull { it.id == categoryId }
        categoryHeader.text = when {
            current != null && current.group.isNotEmpty() -> current.group + " / " + current.name
            current != null -> current.name
            else -> labels.optString("chooseCategory")
        }

        groupTabs.removeAllViews()
        for (g in groups) {
            val selected = g == selectedGroup
            val tab = TextView(service).apply {
                text = g
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setTextColor(if (selected) theme.accent else theme.textSecondary)
                if (selected) setTypeface(null, Typeface.BOLD)
                gravity = Gravity.CENTER
                setPadding(theme.dp(10), theme.dp(7), theme.dp(10), theme.dp(7))
                background = if (selected) theme.rounded(theme.accentSoft, 12) else null
                singleLineEllipsize()
                setOnClickListener {
                    if (saving || selectedGroup == g) return@setOnClickListener
                    selectedGroup = g
                    fillCategories()
                }
            }
            groupTabs.addView(
                tab,
                LinearLayout.LayoutParams(-2, -2).apply {
                    marginStart = theme.dp(2)
                    marginEnd = theme.dp(2)
                },
            )
        }

        categoryGrid.removeAllViews()
        val quick = quickCats(all, selectedGroup).toMutableList()
        // 已选分类若不在本组前 12 个（多是从「全部」跨组选回来的），仍需在网格里可见。
        // 追加到末尾、挤掉快照里的第 12 个；插到首位会让点击后跳位。
        if (categoryId != 0L && quick.none { it.id == categoryId }) {
            val selectedCat = all.firstOrNull { it.id == categoryId && it.group == selectedGroup }
            if (selectedCat != null) {
                if (quick.size >= 12) quick.removeAt(quick.size - 1)
                quick.add(selectedCat)
            }
        }
        for (c in quick) {
            chip(categoryGrid, c.name, c.id == categoryId) { applyCategory(c) }
        }
    }

    /**
     * 应用一次分类选择：更新 categoryId 与当前组并刷新选中态。
     * 偏好在 [rememberCategory] 里照常写（下次打开生效），但本次网格顺序取自快照，不重排。
     */
    private fun applyCategory(c: CategoryItem) {
        categoryId = c.id
        selectedGroup = c.group
        rememberCategory(c.id)
        fillCategories()
    }

    /** 当前档位的全部分类（panel_json 已按一级组顺序展开）。 */
    private fun cats(k: Int): List<CategoryItem> {
        val arr = categories.optJSONArray(k.toString()) ?: return emptyList()
        val out = ArrayList<CategoryItem>(arr.length())
        for (i in 0 until arr.length()) {
            val c = arr.optJSONObject(i) ?: continue
            out.add(
                CategoryItem(
                    c.optLong("id"),
                    c.optString("name"),
                    c.optString("groupName"),
                    c.optLong("groupId"),
                    c.optString("icon"),
                    c.optString("color"),
                ),
            )
        }
        return out
    }

    /**
     * 当前组快捷小类：按打开面板时取的常用顺序快照优先，再按库内顺序，最多 12 个（4×3）。
     * 只读 [commonOrder]，点击分类不会重排本面板的网格。
     */
    private fun quickCats(all: List<CategoryItem>, group: String?): List<CategoryItem> {
        if (group == null) return emptyList()
        val inGroup = all.filter { it.group == group }
        if (inGroup.isEmpty()) return emptyList()
        val rank = commonOrder.getOrPut(kind) { commonIds(all) }
            .withIndex().associate { it.value to it.index }
        val order = inGroup.withIndex().associate { it.value.id to it.index }
        return inGroup
            .sortedWith(
                compareBy(
                    { rank[it.id] ?: Int.MAX_VALUE },
                    { order[it.id] ?: Int.MAX_VALUE },
                ),
            )
            .take(12)
    }

    /** 常用分类 id：默认前 12 个；用户选过的排到最前（沿用 `auto_panel/common_<kind>`）。 */
    private fun commonIds(all: List<CategoryItem>): List<Long> {
        val saved = prefs.getString("common_$kind", null)
        if (saved == null) return all.take(12).map { it.id }
        val ids = saved.split(',').mapNotNull { it.trim().toLongOrNull() }
        val valid = ids.filter { id -> all.any { it.id == id } }
        return (valid + all.map { it.id }).distinct().take(12)
    }

    /** 记住选择：最近选的分类排到「常用」第一位（最多 12 个）。 */
    private fun rememberCategory(id: Long) {
        val all = cats(kind)
        val rest = commonIds(all).filter { it != id }
        prefs.edit()
            .putString("common_$kind", (listOf(id) + rest).take(12).joinToString(","))
            .apply()
    }

    /** 账户：主面板与转账“转出”列共用同一份选择状态。 */
    private fun fillAccounts() {
        accountGrid.removeAllViews()
        sourceGrid.removeAllViews()
        val fallback = data.optLong("accountId", 0)
        if (accountId == 0L) accountId = fallback
        val list = accountList()
        if (accountId != 0L && list.none { it.first == accountId }) accountId = fallback

        for ((id, name) in list) {
            chip(accountGrid, name, accountId == id) { onAccountPicked(id) }
            chip(sourceGrid, name, accountId == id) { onAccountPicked(id) }
        }
    }

    private fun onAccountPicked(id: Long) {
        accountId = id
        if (targetId == id) targetId = 0
        fillAccounts()
        fillTargets()
    }

    /** 转账“转入”列：排除已选转出账户。 */
    private fun fillTargets() {
        targetGrid.removeAllViews()
        val fallback = data.optLong("targetAccountId", 0)
        if (targetId == accountId) targetId = fallback
        val list = accountList().filter { it.first != accountId }
        if (targetId != 0L && list.none { it.first == targetId }) {
            targetId = if (list.any { it.first == fallback }) fallback else 0L
        }
        for ((id, name) in list) {
            chip(targetGrid, name, targetId == id) {
                targetId = id
                fillTargets()
            }
        }
    }

    private fun accountList(): List<Pair<Long, String>> {
        val out = ArrayList<Pair<Long, String>>(accounts.length())
        for (i in 0 until accounts.length()) {
            val a = accounts.optJSONObject(i) ?: continue
            out.add(a.optLong("id") to a.optString("name"))
        }
        return out
    }

    // ---- 完整分类选择器（同一悬浮窗内） ----

    /** 打开左组右项、可跨类搜索的完整选择器；不新开窗口，主面板输入保持原样。 */
    private fun openPicker() {
        if (picker != null || saving) return
        val all = cats(kind)
        val view = CategoryPicker(
            service,
            theme,
            labels,
            all,
            categoryId,
            selectedGroup,
            bookId,
            kind,
        ) { item ->
            applyCategory(item)
            closePicker()
        }.build { closePicker() }
        root.addView(view, FrameLayout.LayoutParams(-1, -1))
        picker = view
    }

    private fun closePicker() {
        val p = picker ?: return
        picker = null
        try {
            if (p.isAttachedToWindow) root.removeView(p)
        } catch (_: Exception) {
            // 已移除
        }
    }

    // ---- 面板备注 / 照片（ADR-0078） ----

    private fun canAddPhoto(): Boolean =
        !saving && !photoBusy && pendingPhotoRequest == null &&
            photos.size < PanelPhotoStore.MAX_PANEL_PHOTOS && !dismissed

    /** 点添加照片：先收键盘再显示同悬浮窗来源层（拍照/从相册选择）。 */
    private fun showPhotoSource() {
        if (!canAddPhoto()) return
        photoSourceSheet?.close()
        hideIme()
        val sheet = PanelPhotoSourceSheet(
            service,
            theme,
            labels,
            onClose = { photoSourceSheet = null },
            onPick = { source -> launchPhoto(source) },
        )
        photoSourceSheet = sheet
        sheet.show(root)
    }

    private fun showDropConfirm() {
        confirmDialog?.close()
        val dialog = PanelConfirmDialog(
            service,
            theme,
            labels,
            onCancel = { confirmDialog = null },
            onConfirm = {
                confirmDialog = null
                toast(labels.optString("draftSaved"))
                dismiss()
            },
        )
        confirmDialog = dialog
        dialog.show(root)
    }

    private fun buildStageManifest(): String {
        if (photos.isEmpty()) return ""
        val items = photos.joinToString(",") { "\"$photoToken/${it.seq}.jpg\"" }
        return "{\"s\":[$items]}"
    }

    /** 发起系统取图：记录滚动位置、注册结果回调、暂时撤掉悬浮窗让外部 Activity 正常显示。 */
    private fun launchPhoto(source: String) {
        if (!canAddPhoto()) return
        val token = PanelPhotoStore.newToken()
        savedScrollY = scroll.scrollY
        pendingPhotoRequest = PendingPhoto(token, source)
        val registered = PanelPhotoResultBus.register(token) { result ->
            handlePhotoResult(token, result)
        }
        if (!registered) {
            pendingPhotoRequest = null
            toast(labels.optString("photoUnavailable"))
            return
        }
        detachOverlay()
        try {
            service.startActivity(
                PanelPhotoActivity.request(service, token, source)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (_: Throwable) {
            PanelPhotoResultBus.unregister(token)
            pendingPhotoRequest = null
            reattachOverlay()
            scroll.post { if (!dismissed) scroll.scrollTo(0, savedScrollY) }
            toast(labels.optString("photoUnavailable"))
        }
    }

    private fun handlePhotoResult(token: String, result: PanelPhotoResult) {
        if (dismissed || pendingPhotoRequest?.requestToken != token) {
            if (result is PanelPhotoResult.Picked) {
                try {
                    File(result.sourceTempPath).delete()
                } catch (_: Throwable) {
                    // 忽略
                }
            }
            return
        }
        pendingPhotoRequest = null
        reattachOverlay()
        when (result) {
            is PanelPhotoResult.Canceled -> {
                scroll.post { if (!dismissed) scroll.scrollTo(0, savedScrollY) }
            }
            is PanelPhotoResult.Error -> {
                scroll.post { if (!dismissed) scroll.scrollTo(0, savedScrollY) }
                toast(photoErrorText(result.code))
            }
            is PanelPhotoResult.Picked -> {
                compressPicked(result.sourceTempPath)
            }
        }
    }

    private fun compressPicked(sourcePath: String) {
        val sourceFile = File(sourcePath)
        photoBusy = true
        refreshControls()
        val seq = photoSeq++
        try {
            mediaIo.execute {
                var stageFile: File? = null
                val outcome = try {
                    PanelPhotoStore.compressToStage(service.filesDir, photoToken, seq, sourceFile)
                        .also { stageFile = it.getOrNull() }
                } catch (_: Throwable) {
                    Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
                } finally {
                    try {
                        if (sourceFile.exists()) sourceFile.delete()
                    } catch (_: Throwable) {
                        // 忽略
                    }
                }
                uiHandler.post {
                    if (dismissed) {
                        stageFile?.let { PanelPhotoStore.deleteStageFile(it) }
                        return@post
                    }
                    photoBusy = false
                    if (outcome.isSuccess) {
                        val file = outcome.getOrNull()
                        if (file != null) {
                            photos.add(PanelPhoto(seq, file))
                        }
                        refreshPhotos()
                        refreshControls()
                        scroll.post { if (!dismissed) scroll.fullScroll(View.FOCUS_DOWN) }
                    } else {
                        refreshPhotos()
                        refreshControls()
                        val code =
                            (outcome.exceptionOrNull() as? PanelPhotoException)?.code
                                ?: PanelPhotoError.FAILED
                        toast(photoErrorText(code))
                        scroll.post { if (!dismissed) scroll.scrollTo(0, savedScrollY) }
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            photoBusy = false
            refreshControls()
            try {
                if (sourceFile.exists()) sourceFile.delete()
            } catch (_: Throwable) {
                // 忽略
            }
        }
    }

    private fun removePhoto(photo: PanelPhoto) {
        if (saving || photoBusy || dismissed) return
        if (!photos.remove(photo)) return
        refreshPhotos()
        refreshControls()
        try {
            mediaIo.execute { PanelPhotoStore.deleteStageFile(photo.file) }
        } catch (_: RejectedExecutionException) {
            PanelPhotoStore.deleteStageFile(photo.file)
        }
    }

    /** 重建计数/缩略图条；顺序即 photos 顺序即 photosJson 顺序即 img_json 顺序。 */
    private fun refreshPhotos() {
        if (!this::photoCountLabel.isInitialized) return
        photoCountLabel.text = "${photos.size}/${PanelPhotoStore.MAX_PANEL_PHOTOS}"
        photoStrip.visibility = if (photos.isEmpty()) View.GONE else View.VISIBLE
        photoStripRow.removeAllViews()
        deleteButtons.clear()
        photos.forEachIndexed { index, photo ->
            val tile = FrameLayout(service).apply {
                background = theme.rounded(theme.fill, 8)
                contentDescription = "${labels.optString("photos")} ${index + 1}"
            }
            val image = ImageView(service).apply {
                scaleType = ImageView.ScaleType.CENTER_CROP
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            tile.addView(
                image,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                ),
            )
            val delete = FrameLayout(service).apply {
                isClickable = true
                isFocusable = true
                contentDescription = labels.optString("photoDelete")
                setOnClickListener { removePhoto(photo) }
            }
            val deleteIcon = ImageView(service).apply {
                setImageResource(R.drawable.ic_panel_close)
                setBackgroundResource(R.drawable.bg_panel_photo_delete)
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            delete.addView(
                deleteIcon,
                FrameLayout.LayoutParams(theme.dp(22), theme.dp(22)).apply { gravity = Gravity.CENTER },
            )
            tile.addView(
                delete,
                FrameLayout.LayoutParams(theme.dp(48), theme.dp(48)).apply {
                    gravity = Gravity.TOP or Gravity.END
                },
            )
            deleteButtons.add(delete)
            photoStripRow.addView(
                tile,
                LinearLayout.LayoutParams(theme.dp(72), theme.dp(72)).apply {
                    if (index < photos.size - 1) marginEnd = theme.dp(8)
                },
            )
            // 后台生成缩略图，主线程只 setImageBitmap；入口检查 dismissed 与条目仍在。
            try {
                mediaIo.execute {
                    val bitmap = PanelPhotoStore.decodeThumbnail(photo.file, 144)
                    if (bitmap == null) return@execute
                    uiHandler.post {
                        val stillPresent = !dismissed &&
                            photos.any { it.seq == photo.seq && it.file.absolutePath == photo.file.absolutePath }
                        if (!stillPresent) {
                            bitmap.recycle()
                            return@post
                        }
                        val old = (image.drawable as? BitmapDrawable)?.bitmap
                        image.setImageBitmap(bitmap)
                        if (old != null && old !== bitmap && !old.isRecycled) old.recycle()
                    }
                }
            } catch (_: RejectedExecutionException) {
                // 面板正在关闭，不再加载缩略图
            }
        }
    }

    /** 根据 saving/photoBusy/pending 更新按钮可用态与文案，避免点击无响应。 */
    private fun refreshControls() {
        if (!this::saveAction.isInitialized) return
        val busy = photoBusy || pendingPhotoRequest != null
        for (b in actionButtons) {
            val locked = saving || (busy && (b === saveAction || b === draftAction))
            b.isEnabled = !locked
            b.alpha = if (locked) 0.55f else 1f
        }
        if (this::remarkInput.isInitialized) remarkInput.isEnabled = !saving
        if (this::amountInput.isInitialized) amountInput.isEnabled = !saving
        timeRow?.let { row ->
            val enabled =
                !saving && !photoBusy && pendingPhotoRequest == null &&
                    !dismissed && !DateTimeOverlayHost.isShowing(root)
            row.isEnabled = enabled
            row.alpha = if (enabled) 1f else 0.55f
        }
        if (this::photoAddButton.isInitialized) {
            val full = photos.size >= PanelPhotoStore.MAX_PANEL_PHOTOS
            val canAdd = !saving && !photoBusy && pendingPhotoRequest == null && !full
            photoAddButton.isEnabled = canAdd
            photoAddButton.alpha = if (canAdd) 1f else 0.38f
            photoAddButton.contentDescription =
                labels.optString(if (full) "photoLimit" else "photoAdd")
        }
        if (this::photoCountLabel.isInitialized) {
            photoCountLabel.text = "${photos.size}/${PanelPhotoStore.MAX_PANEL_PHOTOS}"
        }
        val deleteEnabled = !saving && !photoBusy
        for (view in deleteButtons) {
            view.isEnabled = deleteEnabled
            view.alpha = if (deleteEnabled) 1f else 0.38f
        }
    }

    private fun photoErrorText(code: PanelPhotoError): String = when (code) {
        PanelPhotoError.UNAVAILABLE -> labels.optString("photoUnavailable")
        PanelPhotoError.EMPTY -> labels.optString("photoEmpty")
        PanelPhotoError.TOO_LARGE -> labels.optString("photoTooLarge")
        PanelPhotoError.FAILED -> labels.optString("photoFailed")
    }

    // ---- 保存 / 取消 / 存草稿 / 关闭 ----

    /**
     * 保存：调 Rust 确认入账（带照片 staging 清单）。保存中禁用所有动作按钮防双击；
     * 失败保留面板、输入与 stage 照片供重试（失败时 Rust 已清理本次新建最终文件）。
     */
    private fun save() {
        if (saving) return
        if (photoBusy || pendingPhotoRequest != null) {
            toast(labels.optString("photoBusy"))
            return
        }
        val cents = parseCents(amountInput.text.toString())
        if (cents <= 0) {
            toast(labels.optString("invalidAmount"))
            return
        }
        if (kind == 2 && (accountId == 0L || targetId == 0L || targetId == accountId)) {
            toast(labels.optString("transfer"))
            return
        }
        if (quick) {
            saveQuick(cents)
            return
        }
        setSaving(true)
        val kindNow = kind
        val categoryNow = categoryId
        val accountNow = accountId
        val targetNow = if (kind == 2) targetId else 0L
        val remarkNow = remarkInput.text.toString()
        val photosJsonSnap = buildStageManifest()
        val occurredNow = occurredMs
        try {
            io.execute {
                val code = try {
                    service.nativeConfirmDraft(
                        draftId,
                        kindNow,
                        cents,
                        categoryNow,
                        accountNow,
                        targetNow,
                        remarkNow,
                        photosJsonSnap,
                        occurredNow,
                    )
                } catch (_: Throwable) {
                    ConfirmDraftCode.FAILED
                }
                uiHandler.post {
                    if (dismissed) return@post
                    if (code == ConfirmDraftCode.OK) {
                        dismiss()
                    } else {
                        setSaving(false)
                        val text = when (code) {
                            ConfirmDraftCode.BOOK_CURRENCY_MISMATCH ->
                                service.getString(R.string.ocr_confirm_book_currency_mismatch)
                            ConfirmDraftCode.CURRENCY_UNAVAILABLE ->
                                service.getString(R.string.ocr_confirm_currency_unavailable)
                            else -> labels.optString("saveFailed").ifEmpty {
                                service.getString(R.string.ocr_confirm_failed)
                            }
                        }
                        toast(text)
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            // 面板已关闭（io 已 shutdown）：用户意图已不成立
            setSaving(false)
        }
    }

    /**
     * 快速面板保存：当前账本手工入库（MANUAL，无草稿/通知/幂等键，ADR-0066）。
     *
     * 备注取面板输入，照片传 staging 清单（ADR-0078）；成功直接关窗，失败保留输入与
     * stage 供重试并显示原因。入库走 JNI 读 SQLite，必须在面板自己的 io 线程执行。
     */
    private fun saveQuick(cents: Long) {
        setSaving(true)
        val kindNow = kind
        val categoryNow = categoryId
        val accountNow = accountId
        val targetNow = if (kind == 2) targetId else 0L
        val remarkNow = remarkInput.text.toString()
        val photosJsonSnap = buildStageManifest()
        val occurredNow = occurredMs
        val zoneNow = TimeZone.getDefault()
        val localDateNow = PanelTime.localDate(occurredNow, zoneNow)
        val dbPath = File(service.filesDir, "ledger.db").absolutePath
        try {
            io.execute {
                val code = try {
                    QuickEntry.nativeQuickConfirm(
                        dbPath,
                        bookId,
                        kindNow,
                        cents,
                        categoryNow,
                        accountNow,
                        targetNow,
                        remarkNow,
                        photosJsonSnap,
                        occurredNow,
                        localDateNow,
                    )
                } catch (_: Throwable) {
                    QuickEntry.ERR_STORAGE
                }
                uiHandler.post {
                    if (dismissed) return@post
                    if (code == QuickEntry.OK) {
                        dismiss()
                    } else {
                        setSaving(false)
                        toast(QuickEntry.reason(service, code))
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            // 面板已关闭（io 已 shutdown）：用户意图已不成立
            setSaving(false)
        }
    }

    /** 取消：删除草稿后关闭（唯一会丢弃草稿的入口）。 */
    private fun discard() {
        if (saving) return
        saving = true
        refreshControls()
        val id = draftId
        try {
            io.execute {
                try {
                    service.nativeDiscardDraft(id)
                } catch (_: Throwable) {
                    // 草稿可能已被确认/删除：关闭面板即可
                }
                uiHandler.post { dismiss() }
            }
        } catch (_: RejectedExecutionException) {
            dismiss()
        }
    }

    private fun setSaving(on: Boolean) {
        saving = on
        refreshControls()
    }

    // ---- 高度策略 ----

    /** 托盘窗口不被输入法顶起：检测 IME 高度，底部 padding 让面板落在键盘上方。 */
    private fun updateImeInset() {
        if (dismissed || !this::root.isInitialized) return
        val h = root.height
        if (h <= 0) return
        val insets = root.rootWindowInsets
        var ime = 0
        if (insets != null) {
            ime = if (android.os.Build.VERSION.SDK_INT >= 30) {
                insets.getInsets(android.view.WindowInsets.Type.ime()).bottom
            } else {
                @Suppress("DEPRECATION")
                insets.systemWindowInsetBottom
            }
        }
        if (ime == 0) {
            // 旧系统/未下发 IME inset 时退回到可见区域差值；过滤导航栏高度。
            val visible = android.graphics.Rect()
            root.getWindowVisibleDisplayFrame(visible)
            val frameIme = (h - visible.bottom).coerceAtLeast(0)
            if (frameIme > h / 6) ime = frameIme
        }
        if (ime == imeInsetPx) return
        imeInsetPx = ime
        root.setPadding(0, 0, 0, ime)
        scrollHeightLocked = false
        root.post {
            if (!dismissed) {
                applyScrollHeight()
                scrollToRemarkIfFocused()
            }
        }
    }

    private fun scrollToRemarkIfFocused() {
        if (!this::scroll.isInitialized || !this::remarkInput.isInitialized) return
        if (remarkInput.hasFocus()) {
            scroll.post {
                if (!dismissed) {
                    scroll.smoothScrollTo(0, (remarkInput.top - theme.dp(6)).coerceAtLeast(0))
                }
            }
        }
    }

    private fun availableScreenHeight(): Int {
        val h = if (root.isLaidOut && root.height > 0) root.height
        else service.resources.displayMetrics.heightPixels
        return (h - imeInsetPx).coerceAtLeast(0)
    }

    private fun maxScrollHeight(): Int {
        val h = availableScreenHeight()
        return (h * 0.55f).toInt()
    }

    /**
     * 中部内容区定高：每次显示后只在首次布局算一次，内容少按内容、多则封顶滚动；
     * 上限为 min(55% 屏幕, 屏幕高 - 固定区高 - 4dp)，下限 dp(96)。旋转等窗口尺寸
     * 真变化时由 [RootLayout.onSizeChanged] 解锁重算一次。
     *
     * 固定区高必须由滚动区以外的子视图实测高度求和，不能拿 panel.height - scroll.height
     * 反推：panel 高度本身由 scroll 决定，面板一旦被窗口高度压过一次，反推值就偏小，
     * 上限随之变小，之后每次重算只会更矮，永远回不到原高度。
     */
    private fun applyScrollHeight() {
        if (!this::scroll.isInitialized || !this::body.isInitialized) return
        if (scrollHeightLocked) return
        // 首次布局前 body 还没有实测内容高度，此时算出来的是上限而不是内容。
        if (!body.isLaidOut) return
        val screenH = availableScreenHeight()
        val maxByChrome = (screenH - stableChromeHeight() - theme.dp(4)).coerceAtLeast(theme.dp(96))
        val maxH = minOf((screenH * 0.55f).toInt(), maxByChrome)
        val contentH = body.measuredHeight
        val target = if (contentH in 1 until maxH) contentH else maxH
        val lp = scroll.layoutParams ?: return
        if (lp.height != target) {
            lp.height = target
            scroll.layoutParams = lp
        }
        scrollHeightLocked = true
    }

    /** 滚动区以外的固定高度：面板内边距 + 其它可见子视图（含滚动区自身的外边距）实测高度之和。 */
    private fun chromeHeight(): Int {
        var h = panel.paddingTop + panel.paddingBottom
        for (i in 0 until panel.childCount) {
            val child = panel.getChildAt(i)
            if (child === scroll || child.visibility == View.GONE) continue
            val lp = child.layoutParams as? LinearLayout.LayoutParams
            h += child.measuredHeight + (lp?.topMargin ?: 0) + (lp?.bottomMargin ?: 0)
        }
        val lp = scroll.layoutParams as? LinearLayout.LayoutParams
        if (lp != null) h += lp.topMargin + lp.bottomMargin
        return h
    }

    /**
     * 滚动区外固定高度（带缓存最大值）。
     *
     * 面板被窗口高度约束时，排在滚动区之后的底部动作栏会被 LinearLayout 压成 0 高；
     * 此时直接读 measuredHeight 会低估固定区、算出的滚动区反而更大，形成「越算越挤」。
     * 固定区本身不随滚动区高度变化，取历次未受挤压测量值的最大值即可稳定收敛
     * （字体缩小只会让滚动区略短，不会溢出）。
     */
    private fun stableChromeHeight(): Int {
        val measured = chromeHeight()
        if (measured > chromeHeightCache) chromeHeightCache = measured
        return maxOf(measured, chromeHeightCache)
    }

    // ---- 小工具 ----

    /** 收起输入法；返回是否真的有关联输入法在显示（用于返回键“先收键盘再关窗”）。 */
    private fun hideIme(): Boolean {
        val imm = service.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            ?: return false
        if (!imm.isAcceptingText) return false
        val token = root.windowToken ?: return false
        imm.hideSoftInputFromWindow(token, 0)
        return true
    }

    /** 根视图：拦截返回键（先收键盘，再关确认/来源/选择层，最后关面板），窗口尺寸真变化时允许重新定高。 */
    private inner class RootLayout(context: Context) : FrameLayout(context) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            if (event.keyCode == KeyEvent.KEYCODE_BACK) {
                if (event.action == KeyEvent.ACTION_UP) {
                    when {
                        DateTimeOverlayHost.dispatchBack(root) -> Unit
                        hideIme() -> Unit // 先收起输入法，保留面板与输入
                        confirmDialog != null -> {
                            val dialog = confirmDialog
                            confirmDialog = null
                            dialog?.close()
                        }
                        photoSourceSheet != null -> {
                            val sheet = photoSourceSheet
                            photoSourceSheet = null
                            sheet?.close()
                        }
                        picker != null -> closePicker()
                        saving -> Unit // 保存中忽略，等结果返回
                        else -> dismiss() // 遮罩/返回关闭：不删草稿
                    }
                }
                return true
            }
            return super.dispatchKeyEvent(event)
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            // 只有宽或高真的变了（旋转、分屏）才解锁重算；首次布局 0 → 实际尺寸也在这里解锁一次，
            // 与首次定高幂等（已定高时直接跳过）。
            if (w != oldw || h != oldh) {
                scrollHeightLocked = false
                post { applyScrollHeight() }
            }
        }
    }

    private fun tv(text: String, sp: Float, color: Int, bold: Boolean = false): TextView =
        TextView(service).apply {
            setText(text)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
            setTextColor(color)
            if (bold) setTypeface(null, Typeface.BOLD)
        }

    private fun sectionLabel(text: String): TextView = tv(text, 13f, theme.textSecondary)

    private fun grid(columns: Int): GridLayout = GridLayout(service).apply {
        columnCount = columns
        setPadding(0, theme.dp(4), 0, theme.dp(6))
    }

    private fun chip(parent: GridLayout, name: String, selected: Boolean, onClick: () -> Unit) {
        val t = TextView(service).apply {
            setText(name)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            gravity = Gravity.CENTER
            setPadding(theme.dp(8), theme.dp(7), theme.dp(8), theme.dp(7))
            minHeight = theme.dp(40)
            setTextColor(if (selected) theme.accent else theme.textPrimary)
            background = theme.rounded(if (selected) theme.accentSoft else theme.fill, 12)
            if (selected) setTypeface(null, Typeface.BOLD)
            singleLineEllipsize()
            setOnClickListener { if (!saving) onClick() }
        }
        val p = GridLayout.LayoutParams().apply {
            width = 0
            height = GridLayout.LayoutParams.WRAP_CONTENT
            columnSpec = GridLayout.spec(GridLayout.UNDEFINED, 1f)
            setMargins(theme.dp(2), theme.dp(3), theme.dp(2), theme.dp(3))
        }
        parent.addView(t, p)
    }

    private fun actionButton(text: String, primary: Boolean, onClick: () -> Unit): TextView =
        TextView(service).apply {
            setText(text)
            gravity = Gravity.CENTER
            minHeight = theme.dp(48)
            setPadding(theme.dp(10), theme.dp(11), theme.dp(10), theme.dp(11))
            setTypeface(null, Typeface.BOLD)
            setTextColor(if (primary) theme.onAccent else theme.textSecondary)
            background = theme.rounded(if (primary) theme.accent else theme.fill, 20)
            singleLineAutoSize(11f, 15f)
            setOnClickListener { onClick() }
        }

    private fun toast(text: String) {
        Toast.makeText(service, text, Toast.LENGTH_SHORT).show()
    }

    private fun yuanText(cents: Long): String =
        BigDecimal(cents).divide(BigDecimal(100)).setScale(2, RoundingMode.HALF_UP).toPlainString()

    private fun parseCents(text: String): Long = try {
        BigDecimal(text.trim()).multiply(BigDecimal(100))
            .setScale(0, RoundingMode.HALF_UP).toLong()
    } catch (_: Exception) {
        0
    }

    companion object {
        /**
         * 由服务调用：用后台线程预先取好的 panel_json 显示面板；数据为空则不弹。
         *
         * <p>数据经 JNI 读 SQLite，不能在主线程调用——服务在读完后才 post 到这里。
         *
         * <p>锁屏时不弹：面板盖在锁屏上既看不见也容易误触；草稿在召唤本方法前已落库，
         * 返回 null 后服务会改发「待确认」通知（正文不含金额）。分屏/多窗口不拦截，
         * 悬浮窗用 `TYPE_ACCESSIBILITY_OVERLAY` 在分屏下仍可添加；添加失败由下面的
         * try/catch 兜底，不会因窗口类型异常崩溃。
         */
        @JvmStatic
        fun show(service: RstarAccessibilityService, draftId: Long, json: String?): AutoPanel? {
            if (json.isNullOrEmpty()) return null
            if (isKeyguardLocked(service)) {
                // 锁屏：不弹面板，草稿照常保留，由服务退回通知提醒。
                android.util.Log.d("RstarAutoDiag", "panel skipped: keyguard locked")
                return null
            }
            return try {
                AutoPanel(service, draftId, JSONObject(json)).show()
            } catch (e: Exception) {
                android.util.Log.e("RstarAuto", "panel build failed", e)
                null
            }
        }

        /** 读系统锁屏状态；取不到服务时按未锁屏处理（宁可弹面板，不让草稿静默）。 */
        private fun isKeyguardLocked(service: RstarAccessibilityService): Boolean {
            val km = service.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
            return km?.isKeyguardLocked == true
        }
    }
}
