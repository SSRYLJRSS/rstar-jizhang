package com.cxincx.rstar

import android.app.KeyguardManager
import android.content.Context
import android.graphics.Typeface
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.GridLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import org.json.JSONObject
import java.math.BigDecimal
import java.math.RoundingMode

/**
 * 自动记账确认悬浮窗（WP-23a2 / ADR-0020；视觉与分类交互见 UI-12）。
 *
 * 由无障碍服务以 `TYPE_ACCESSIBILITY_OVERLAY` 盖在支付页上；数据与入库全部在 Rust：
 * - 数据：`nativePanelData(draftId)` → panel_json；
 * - 保存：`nativeConfirmDraft(...)`（改金额/分类/账户/备注后入库）；
 * - 取消：`nativeDiscardDraft(draftId)`；存草稿 = 直接关闭（草稿本来就在库里）。
 *
 * 通知常驻栏「+」复用同一面板（ADR-0066）：`"quick": true` 时无草稿、无备注字段，
 * 保存走 `QuickEntry.nativeQuickConfirm(...)`，关闭（遮罩/返回/✕/取消）只关窗。
 *
 * 这里只做原生 View 渲染与输入收集，不查库、不算余额、不实现判重/幂等。
 * 全部交互（含完整分类选择器）都在同一个悬浮窗实例内，避免多窗口残留。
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
    private lateinit var amountInput: TextView
    private lateinit var remarkInput: EditText
    private lateinit var scroll: ScrollView
    private lateinit var body: LinearLayout

    /** 中部内容槽：键盘与滚动内容互斥占用，底部动作区始终在槽外。 */
    private lateinit var contentSlot: FrameLayout
    private lateinit var tabBar: LinearLayout

    /** 自绘金额键盘（null / 未展开 = 显示内容）。 */
    private var keypad: AmountKeyPadView? = null
    private var keypadOpen = false

    /** 展开键盘前的中部槽高度：收起后原样恢复，面板总高不跳。 */
    private var slotHeightBeforeKeypad = 0

    private lateinit var categorySection: LinearLayout
    private lateinit var categoryHeader: TextView
    private lateinit var groupTabs: LinearLayout
    private lateinit var categoryGrid: GridLayout

    private lateinit var accountSection: LinearLayout
    private lateinit var accountGrid: GridLayout

    private lateinit var transferSection: LinearLayout
    private lateinit var sourceGrid: GridLayout
    private lateinit var targetGrid: GridLayout

    private val tabViews = mutableListOf<TextView>()
    private val actionButtons = mutableListOf<TextView>()

    /** 当前输入状态（进入/返回完整选择器、旋转时都只改这些字段，不重建输入框）。 */
    private var kind: Int = data.optInt("kind", 0)
    private var categoryId: Long = 0
    private var selectedGroup: String? = null
    private var accountId: Long = data.optLong("accountId", 0)
    private var targetId: Long = data.optLong("targetAccountId", 0)
    private var saving = false

    /**
     * 保存/取消要走 JNI 读 SQLite，不能占主线程（通知监听持锁时最长 5 秒 busy_timeout）。
     * 面板自己的单线程就够：同一时刻只有一个保存动作。
     */
    private val io = java.util.concurrent.Executors.newSingleThreadExecutor()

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
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            android.graphics.PixelFormat.TRANSLUCENT,
        )
        params.gravity = Gravity.BOTTOM
        wm.addView(root, params)
        root.post { applyScrollHeight() }
        return this
    }

    /** 关闭面板：先撤完整选择层与输入法，再移除窗口（服务销毁/保存/取消/关闭共用）。 */
    fun dismiss() {
        dismissed = true
        io.shutdown()
        closePicker()
        hideIme()
        try {
            if (root.isAttachedToWindow) wm.removeView(root)
        } catch (_: Exception) {
            // 已移除
        }
    }

    // ---- UI ----

    private fun build() {
        root = RootLayout(service).apply {
            setBackgroundColor(theme.scrim)
            isClickable = true // 拦截面板外的点击，避免穿透到支付页
            setOnClickListener { dismiss() }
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

    /**
     * 金额：只读大字（32sp 粗体右对齐）。点一下展开自绘键盘，再点一下收起；
     * 不再唤起系统 IME（键盘与输入法互斥）。
     */
    private fun buildAmount() {
        val surface = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            background = theme.rounded(theme.fill, 16)
            setPadding(theme.dp(16), theme.dp(10), theme.dp(16), theme.dp(10))
        }
        amountInput = TextView(service).apply {
            isSingleLine = true
            isClickable = true
            isFocusable = false
            // 金额为 0（快速面板、或金额没解析出来的草稿）时不预填，只给占位提示：
            // 用户点进来直接输数字，不用先删掉「0.00」。非零草稿金额仍照常预填。
            val cents = data.optLong("amountCents", 0)
            if (cents != 0L) {
                setText(yuanText(cents))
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
            setOnClickListener { toggleKeypad() }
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
        tabBar = bar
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
        // 内容随类型切换/旋转增减时重算滚动高度：内容少则收缩，超出 55% 才滚动。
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

        // 备注：快速面板不显示备注字段（入库固定空备注），但仍构造输入框，
        // 保证保存路径不必区分是否初始化。
        remarkInput = EditText(service).apply {
            setText(data.optString("remark"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            setHintTextColor(theme.textTertiary)
            background = theme.rounded(theme.fill, 12)
            setPadding(theme.dp(12), theme.dp(9), theme.dp(12), theme.dp(9))
            maxLines = 3
            // 自绘键盘与系统 IME 互斥：备注聚焦前先收起键盘。
            setOnFocusChangeListener { _, hasFocus -> if (hasFocus) closeKeypad() }
        }
        if (!quick) {
            body.addView(
                sectionLabel(labels.optString("remark")),
                LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(6) },
            )
            body.addView(
                remarkInput,
                LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(4) },
            )
        }

        // 中部内容槽：滚动内容与自绘键盘互斥占用，高度不超过 55% 屏幕；
        // 布局后按实际内容收缩（applyScrollHeight）。底部动作区在槽外，永不被键盘遮挡。
        contentSlot = FrameLayout(service).apply {
            addView(scroll, FrameLayout.LayoutParams(-1, -1))
        }
        panel.addView(
            contentSlot,
            LinearLayout.LayoutParams(-1, maxScrollHeight()).apply {
                topMargin = theme.dp(2)
            },
        )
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
            // 存草稿：草稿本来就在库里，提示后直接关闭；唯一不删草稿的“关闭”语义。
            if (!saving) {
                toast(labels.optString("draftSaved"))
                dismiss()
            }
        }
        val save = actionButton(labels.optString("save"), primary = true) { save() }
        // 快速面板没有草稿，隐藏「存草稿」，只留取消/保存两键。
        val buttons = if (quick) listOf(cancel, save) else listOf(cancel, draft, save)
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
    }

    // ---- 状态 ----

    private fun selectKind(k: Int) {
        // 切档时收起自绘键盘，避免键盘目标与当前档位不一致。
        closeKeypad()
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
            out.add(CategoryItem(c.optLong("id"), c.optString("name"), c.optString("groupName")))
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
        // 打开分类选择器前收起金额键盘，两层不叠加。
        closeKeypad()
        val all = cats(kind)
        val view = CategoryPicker(
            service,
            theme,
            labels,
            all,
            categoryId,
            selectedGroup,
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

    // ---- 保存 / 取消 / 存草稿 / 关闭 ----

    /**
     * 保存：调 Rust 确认入账。保存中禁用所有动作按钮防双击；失败保留面板与全部输入。
     */
    private fun save() {
        if (saving) return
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
        try {
            io.execute {
                val ok = try {
                    service.nativeConfirmDraft(
                        draftId,
                        kindNow,
                        cents,
                        categoryNow,
                        accountNow,
                        targetNow,
                        remarkNow,
                    )
                } catch (_: Throwable) {
                    false
                }
                root.post {
                    if (dismissed) return@post
                    if (ok) {
                        dismiss()
                    } else {
                        setSaving(false)
                        toast(labels.optString("saveFailed"))
                    }
                }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            // 面板已关闭（io 已 shutdown）：用户意图已不成立
            setSaving(false)
        }
    }

    /**
     * 快速面板保存：当前账本手工入库（MANUAL，无草稿/通知/幂等键，ADR-0066）。
     *
     * 与自动草稿共用同一把「保存中禁用按钮」的锁；成功直接关窗，失败保留输入并显示原因。
     * 入库走 JNI 读 SQLite，必须在面板自己的 io 线程执行，不能占主线程。
     */
    private fun saveQuick(cents: Long) {
        setSaving(true)
        val kindNow = kind
        val categoryNow = categoryId
        val accountNow = accountId
        val targetNow = if (kind == 2) targetId else 0L
        // 面板没有备注字段，手工入库固定空备注。
        val remarkNow = ""
        val dbPath = java.io.File(service.filesDir, "ledger.db").absolutePath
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
                    )
                } catch (_: Throwable) {
                    QuickEntry.ERR_STORAGE
                }
                root.post {
                    if (dismissed) return@post
                    if (code == QuickEntry.OK) {
                        dismiss()
                    } else {
                        setSaving(false)
                        toast(QuickEntry.reason(service, code))
                    }
                }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            // 面板已关闭（io 已 shutdown）：用户意图已不成立
            setSaving(false)
        }
    }

    /** 取消：删除草稿后关闭（唯一会丢弃草稿的入口）。 */
    private fun discard() {
        if (saving) return
        saving = true
        val id = draftId
        try {
            io.execute {
                try {
                    service.nativeDiscardDraft(id)
                } catch (_: Throwable) {
                    // 草稿可能已被确认/删除：关闭面板即可
                }
                root.post { dismiss() }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            dismiss()
        }
    }

    private fun setSaving(on: Boolean) {
        saving = on
        // 保存中收起键盘（同时阻止继续输入）。
        if (on) closeKeypad()
        for (b in actionButtons) {
            b.isEnabled = !on
            b.alpha = if (on) 0.55f else 1f
        }
    }

    // ---- 高度策略 ----

    private fun maxScrollHeight(): Int {
        val h = if (root.isLaidOut && root.height > 0) root.height
        else service.resources.displayMetrics.heightPixels
        return (h * 0.55f).toInt()
    }

    /**
     * 中部内容不超过 55% 屏幕；同时保证面板总高不超出屏幕（横屏/大字体时先压内容区），
     * 少量内容时按实际高度收缩，避免大片空白。旋转后由 [RootLayout.onSizeChanged] 重算。
     */
    private fun applyScrollHeight() {
        if (!this::contentSlot.isInitialized || keypadOpen) return
        val screenH = if (root.isLaidOut && root.height > 0) root.height
        else service.resources.displayMetrics.heightPixels
        val chrome = if (panel.height > 0 && contentSlot.height > 0)
            panel.height - contentSlot.height
        else theme.dp(200)
        val maxByChrome = (screenH - chrome - theme.dp(4)).coerceAtLeast(theme.dp(96))
        val maxH = minOf((screenH * 0.55f).toInt(), maxByChrome)
        val contentH = body.measuredHeight
        val target = if (contentH in 1 until maxH) contentH else maxH
        val lp = contentSlot.layoutParams ?: return
        if (lp.height != target) {
            lp.height = target
            contentSlot.layoutParams = lp
        }
    }

    // ---- 自绘金额键盘 ----

    /** 点金额：展开 / 收起自绘键盘（保存中忽略）。 */
    private fun toggleKeypad() {
        if (saving) return
        if (keypadOpen) closeKeypad() else openKeypad()
    }

    private fun openKeypad() {
        if (keypadOpen || saving) return
        // 金额只读：弹键盘前先让备注等系统输入法收起，两者不叠加。
        hideIme()
        val screenH = if (root.isLaidOut && root.height > 0) root.height
        else service.resources.displayMetrics.heightPixels
        slotHeightBeforeKeypad = if (contentSlot.height > 0) contentSlot.height
        else maxScrollHeight()
        // 超小屏：键盘覆盖金额以下区域（先让开页签），底部动作区仍固定可见。
        if (screenH < theme.dp(520)) tabBar.visibility = View.GONE
        val keyDp = when {
            slotHeightBeforeKeypad >= theme.dp(236) -> 56
            slotHeightBeforeKeypad >= theme.dp(212) -> 48
            else -> 44
        }
        val pad = AmountKeyPadView(
            service,
            theme,
            keyDp,
            onDigit = { appendDigit(it) },
            onDot = { appendDot() },
            onBackspace = { backspace() },
            onCollapse = { closeKeypad() },
        )
        // 内容区比键盘矮时按键盘自然高度撑开，避免按键被裁。
        if (pad.totalHeight > slotHeightBeforeKeypad) {
            val lp = contentSlot.layoutParams
            lp.height = pad.totalHeight
            contentSlot.layoutParams = lp
        }
        scroll.visibility = View.GONE
        contentSlot.removeAllViews()
        contentSlot.addView(
            pad,
            FrameLayout.LayoutParams(-1, pad.totalHeight, Gravity.TOP),
        )
        keypad = pad
        keypadOpen = true
    }

    private fun closeKeypad() {
        if (!keypadOpen) return
        keypadOpen = false
        keypad = null
        contentSlot.removeAllViews()
        contentSlot.addView(scroll, FrameLayout.LayoutParams(-1, -1))
        scroll.visibility = View.VISIBLE
        if (this::tabBar.isInitialized) tabBar.visibility = View.VISIBLE
        // 恢复展开前的高度：内容回来，面板总高与展开前一致。
        if (slotHeightBeforeKeypad > 0) {
            val lp = contentSlot.layoutParams
            if (lp.height != slotHeightBeforeKeypad) {
                lp.height = slotHeightBeforeKeypad
                contentSlot.layoutParams = lp
            }
        }
    }

    private fun appendDigit(d: Int) {
        val cur = amountInput.text.toString()
        if (cur.length >= 12) return
        amountInput.text = if (cur == "0") d.toString() else cur + d
    }

    private fun appendDot() {
        val cur = amountInput.text.toString()
        if (cur.contains('.')) return
        amountInput.text = if (cur.isEmpty()) "0." else "$cur."
    }

    private fun backspace() {
        val cur = amountInput.text.toString()
        if (cur.isNotEmpty()) amountInput.text = cur.substring(0, cur.length - 1)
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

    /** 根视图：拦截返回键（先收键盘，再关选择器，最后关面板），并在旋转/尺寸变化后重算滚动高度。 */
    private inner class RootLayout(context: Context) : FrameLayout(context) {
        override fun dispatchKeyEvent(event: KeyEvent): Boolean {
            if (event.keyCode == KeyEvent.KEYCODE_BACK) {
                if (event.action == KeyEvent.ACTION_UP) {
                    when {
                        keypadOpen -> closeKeypad() // 先收自绘键盘
                        hideIme() -> Unit // 再收系统输入法，保留面板与输入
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
            post { applyScrollHeight() }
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
            android.util.Log.d("RSTAR", "panel data len=" + (json?.length ?: -1))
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
