package com.cxincx.rstar

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.GridLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import org.json.JSONObject
import java.math.BigDecimal
import java.math.RoundingMode

/**
 * 自动记账确认悬浮窗（WP-23a2 / ADR-0020）。
 *
 * 由无障碍服务以 `TYPE_ACCESSIBILITY_OVERLAY` 盖在支付页上；数据与入库全部在 Rust：
 * - 数据：`nativePanelData(draftId)` → JSON；
 * - 保存：`nativeConfirmDraft(...)`（改金额/分类/账户/备注后入库）；
 * - 取消：`nativeDiscardDraft(draftId)`；存入草稿 = 直接关闭（草稿本来就在库里）。
 *
 * 这里只做原生 View 渲染，不查库、不拼业务语义。
 */
class AutoPanel private constructor(
    private val service: RstarAccessibilityService,
    private val draftId: Long,
    private val data: JSONObject,
) {
    private val wm = service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val dark = (service.resources.configuration.uiMode and
        android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
        android.content.res.Configuration.UI_MODE_NIGHT_YES

    private val bgColor = if (dark) Color.parseColor("#1E1F22") else Color.WHITE
    private val textColor = if (dark) Color.parseColor("#E8EAED") else Color.parseColor("#1B1B1F")
    private val subColor = if (dark) Color.parseColor("#9AA0A6") else Color.parseColor("#5F6368")
    private val chipBg = if (dark) Color.parseColor("#2A2C30") else Color.parseColor("#F1F3F4")
    private val accent = Color.parseColor("#1A73E8")
    private val expenseColor = Color.parseColor("#E5484D")
    private val incomeColor = Color.parseColor("#2E9E5B")

    private lateinit var root: FrameLayout
    private lateinit var amountInput: EditText
    private lateinit var remarkInput: EditText
    private lateinit var categoryGrid: GridLayout
    private lateinit var accountGrid: GridLayout
    private lateinit var targetLabel: TextView
    private lateinit var targetGrid: GridLayout
    private lateinit var categoryLabel: TextView
    private val tabViews = mutableListOf<TextView>()

    private var kind: Int = data.optInt("kind", 0)
    private var categoryId: Long = 0
    private var accountId: Long = data.optLong("accountId", 0)
    private var targetId: Long = data.optLong("targetAccountId", 0)

    private val labels = data.optJSONObject("labels") ?: JSONObject()
    private val accounts = data.optJSONArray("accounts") ?: org.json.JSONArray()
    private val categories = data.optJSONObject("categories") ?: JSONObject()

    /** 分类行缓存（id / 名称 / 一级组名）。 */
    private data class Cat(val id: Long, val name: String, val group: String)

    /** 面板偏好：用户把哪些分类放进「常用」（CSV id，按最近使用排序）。 */
    private val prefs by lazy {
        service.getSharedPreferences("auto_panel", Context.MODE_PRIVATE)
    }
    /** 「更多分类」弹层（null = 未打开）。 */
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
        return this
    }

    /** 关闭面板。 */
    fun dismiss() {
        closePicker()
        try {
            if (root.isAttachedToWindow) wm.removeView(root)
        } catch (_: Exception) {
            // 已移除
        }
    }

    // ---- UI ----

    private fun build() {
        root = FrameLayout(service).apply {
            setBackgroundColor(if (dark) Color.parseColor("#99000000") else Color.parseColor("#66000000"))
            isClickable = true // 拦截面板外的点击穿透
        }
        val panel = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(bgColor, dp(20))
            setPadding(dp(16), dp(8), dp(16), dp(16))
        }
        val lp = FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.MATCH_PARENT,
            FrameLayout.LayoutParams.WRAP_CONTENT,
        ).apply { gravity = Gravity.BOTTOM }
        root.addView(panel, lp)

        // 标题行：☰ 自动记账 · 账本名 ......
        val header = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4), dp(8), dp(4), dp(4))
        }
        header.addView(tv(labels.optString("title"), 15f, subColor, bold = true))
        header.addView(tv("  " + data.optString("bookName"), 15f, textColor, bold = true))
        header.addView(View(service).apply {
            layoutParams = LinearLayout.LayoutParams(0, 1, 1f)
        })
        header.addView(tv("✕", 18f, subColor).apply {
            setPadding(dp(12), dp(4), dp(4), dp(4))
            setOnClickListener {
                discard()
            }
        })
        panel.addView(header)

        // 金额
        amountInput = EditText(service).apply {
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_FLAG_DECIMAL
            setText(yuanText(data.optLong("amountCents", 0)))
            setSelection(text.length)
            textSize = 32f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(if (kind == 1) incomeColor else expenseColor)
            gravity = Gravity.END
            setBackgroundColor(Color.TRANSPARENT)
            setPadding(0, dp(4), dp(4), dp(4))
        }
        panel.addView(amountInput)

        // 三档页签
        val tabs = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(4), 0, dp(8))
        }
        listOf(
            labels.optString("expense") to 0,
            labels.optString("income") to 1,
            labels.optString("transfer") to 2,
        ).forEach { (name, k) ->
            val t = tv(name, 15f, if (kind == k) accent else subColor, bold = kind == k)
            t.gravity = Gravity.CENTER
            t.setPadding(0, dp(10), 0, dp(10))
            t.layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            t.setOnClickListener { selectKind(k) }
            tabViews.add(t)
            tabs.addView(t)
        }
        panel.addView(tabs)

        val scroll = ScrollView(service)
        val body = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        scroll.addView(body)

        // 分类
        categoryLabel = tv(labels.optString("chooseCategory"), 13f, subColor)
        body.addView(categoryLabel)
        categoryGrid = grid()
        body.addView(categoryGrid)

        // 账户
        body.addView(tv(labels.optString("account"), 13f, subColor))
        accountGrid = grid()
        body.addView(accountGrid)

        // 转入账户（仅转账）
        targetLabel = tv(labels.optString("transfer"), 13f, subColor)
        targetGrid = grid()
        body.addView(targetLabel)
        body.addView(targetGrid)

        // 备注
        body.addView(tv(labels.optString("remark"), 13f, subColor))
        remarkInput = EditText(service).apply {
            setText(data.optString("remark"))
            textSize = 15f
            setTextColor(textColor)
            setHintTextColor(subColor)
            setBackground(rounded(chipBg, dp(12)))
            setPadding(dp(12), dp(8), dp(12), dp(8))
        }
        body.addView(remarkInput, LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(4) })

        // 可滚动内容最多占屏幕 55%；布局后按实际内容收缩，避免页面留大片空白
        val maxH = (service.resources.displayMetrics.heightPixels * 0.55).toInt()
        panel.addView(scroll, LinearLayout.LayoutParams(-1, maxH))
        panel.post {
            val contentH = body.measuredHeight
            if (contentH in 1 until maxH) {
                scroll.layoutParams = LinearLayout.LayoutParams(-1, contentH)
            }
        }

        // 底部按钮
        val actions = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(12), 0, 0)
        }
        actions.addView(button(labels.optString("cancel"), false) { discard() })
        actions.addView(button(labels.optString("draft"), false) {
            Toast.makeText(service, labels.optString("draftSaved"), Toast.LENGTH_SHORT).show()
            dismiss() // 草稿已在库中
        })
        actions.addView(button(labels.optString("save"), true) { save() })
        panel.addView(actions)

        selectKind(kind)
    }

    private fun selectKind(k: Int) {
        kind = k
        tabViews.forEachIndexed { i, v ->
            v.setTextColor(if (i == kind) accent else subColor)
            v.setTypeface(null, if (i == kind) Typeface.BOLD else Typeface.NORMAL)
        }
        amountInput.setTextColor(if (kind == 1) incomeColor else expenseColor)
        val isTransfer = kind == 2
        categoryLabel.visibility = if (isTransfer) View.GONE else View.VISIBLE
        categoryGrid.visibility = if (isTransfer) View.GONE else View.VISIBLE
        targetLabel.visibility = if (isTransfer) View.VISIBLE else View.GONE
        targetGrid.visibility = if (isTransfer) View.VISIBLE else View.GONE
        fillCategories()
        fillAccounts()
        if (isTransfer) fillTargets()
    }

    /** 分类 chips：常用分类（最近使用排序）+「更多」全部分类选择。 */
    private fun fillCategories() {
        categoryGrid.removeAllViews()
        val all = cats(kind)
        if (all.isEmpty()) return
        val byId = all.associateBy { it.id }
        val common = commonIds(kind, all).toMutableList()
        if (categoryId != 0L && categoryId !in common) common.add(0, categoryId)
        for (id in common) {
            val c = byId[id] ?: continue
            chip(categoryGrid, c.name, categoryId == id) {
                categoryId = id
                rememberCategory(id)
                fillCategories()
                categoryLabel.text = c.name
            }
        }
        // 「更多」：打开带搜索的全部分类
        val more = TextView(service).apply {
            setText(labels.optString("more"))
            textSize = 14f
            gravity = Gravity.CENTER
            setPadding(dp(8), dp(7), dp(8), dp(7))
            setTextColor(accent)
            background = rounded(chipBg, dp(16))
            setOnClickListener { openPicker() }
        }
        val p = GridLayout.LayoutParams().apply {
            width = 0
            columnSpec = GridLayout.spec(GridLayout.UNDEFINED, 1f)
            setMargins(dp(2), dp(3), dp(2), dp(3))
        }
        categoryGrid.addView(more, p)
    }

    /** 当前档位的全部分类（JSON 已按一级组顺序展开）。 */
    private fun cats(k: Int): List<Cat> {
        val arr = categories.optJSONArray(k.toString()) ?: return emptyList()
        val out = ArrayList<Cat>(arr.length())
        for (i in 0 until arr.length()) {
            val c = arr.optJSONObject(i) ?: continue
            out.add(Cat(c.optLong("id"), c.optString("name"), c.optString("groupName")))
        }
        return out
    }

    /** 常用分类 id：默认前 12 个；用户从「更多」选过的排到最前。 */
    private fun commonIds(k: Int, all: List<Cat>): List<Long> {
        val saved = prefs.getString("common_$k", null)
        if (saved == null) return all.take(12).map { it.id }
        val ids = saved.split(',').mapNotNull { it.trim().toLongOrNull() }
        val valid = ids.filter { id -> all.any { it.id == id } }
        return (valid + all.map { it.id }).distinct().take(12)
    }

    /** 记住选择：最近选的分类排到「常用」第一位（最多 12 个）。 */
    private fun rememberCategory(id: Long) {
        val all = cats(kind)
        val rest = commonIds(kind, all).filter { it != id }
        prefs.edit()
            .putString("common_$kind", (listOf(id) + rest).take(12).joinToString(","))
            .apply()
    }

    /** 全部分类选择层：搜索 + 按一级组展示；选中即回填并记入常用。 */
    private fun openPicker() {
        if (picker != null) return
        val all = cats(kind)
        if (all.isEmpty()) return
        val dim = FrameLayout(service).apply {
            setBackgroundColor(0x99000000.toInt())
            isClickable = true
            setOnClickListener { closePicker() }
        }
        val box = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(bgColor, dp(20))
            setPadding(dp(16), dp(12), dp(16), dp(16))
            isClickable = true // 吃掉点击，避免透传到遮罩
        }
        dim.addView(
            box,
            FrameLayout.LayoutParams(-1, -2).apply {
                gravity = Gravity.BOTTOM
                setMargins(dp(12), 0, dp(12), dp(24))
            },
        )
        val titleRow = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        titleRow.addView(tv(labels.optString("all"), 16f, textColor, bold = true))
        titleRow.addView(View(service).apply {
            layoutParams = LinearLayout.LayoutParams(0, 1, 1f)
        })
        titleRow.addView(tv("✕", 18f, subColor).apply {
            setPadding(dp(12), dp(4), dp(4), dp(4))
            setOnClickListener { closePicker() }
        })
        box.addView(titleRow)

        val search = EditText(service).apply {
            hint = labels.optString("search")
            textSize = 15f
            setTextColor(textColor)
            setHintTextColor(subColor)
            setBackground(rounded(chipBg, dp(12)))
            setPadding(dp(12), dp(8), dp(12), dp(8))
            inputType = InputType.TYPE_CLASS_TEXT
        }
        box.addView(
            search,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(8) },
        )

        val list = LinearLayout(service).apply { orientation = LinearLayout.VERTICAL }
        val scroll = ScrollView(service).apply { addView(list) }
        val maxH = (service.resources.displayMetrics.heightPixels * 0.5).toInt()
        box.addView(scroll, LinearLayout.LayoutParams(-1, maxH))

        fun render(query: String) {
            list.removeAllViews()
            val needle = query.trim().lowercase()
            val groups = LinkedHashMap<String, MutableList<Cat>>()
            for (c in all) {
                if (needle.isNotEmpty() &&
                    !c.name.lowercase().contains(needle) &&
                    !c.group.lowercase().contains(needle)
                ) {
                    continue
                }
                groups.getOrPut(c.group) { mutableListOf() }.add(c)
            }
            for ((group, items) in groups) {
                list.addView(tv(group, 12f, subColor).apply {
                    setPadding(dp(4), dp(10), 0, dp(2))
                })
                val g = grid()
                list.addView(g)
                for (c in items) {
                    chip(g, c.name, categoryId == c.id) {
                        categoryId = c.id
                        rememberCategory(c.id)
                        fillCategories()
                        categoryLabel.text = c.name
                        closePicker()
                    }
                }
            }
        }
        render("")
        search.addTextChangedListener(object : android.text.TextWatcher {
            override fun afterTextChanged(s: android.text.Editable) {
                render(s.toString())
            }

            override fun beforeTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
            override fun onTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
        })

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            android.graphics.PixelFormat.TRANSLUCENT,
        )
        wm.addView(dim, params)
        picker = dim
    }

    private fun closePicker() {
        val p = picker ?: return
        picker = null
        try {
            if (p.isAttachedToWindow) wm.removeView(p)
        } catch (_: Exception) {
            // 已移除
        }
    }

    private fun fillAccounts() {
        accountGrid.removeAllViews()
        // 若未选账户，默认选 JSON 里的 accountId
        if (accountId == 0L) accountId = data.optLong("accountId", 0)
        for (i in 0 until accounts.length()) {
            val a = accounts.optJSONObject(i) ?: continue
            val id = a.optLong("id")
            chip(accountGrid, a.optString("name"), accountId == id) {
                accountId = id
                fillAccounts()
            }
        }
    }

    private fun fillTargets() {
        targetGrid.removeAllViews()
        if (targetId == 0L) targetId = data.optLong("targetAccountId", 0)
        for (i in 0 until accounts.length()) {
            val a = accounts.optJSONObject(i) ?: continue
            val id = a.optLong("id")
            if (id == accountId) continue
            chip(targetGrid, a.optString("name"), targetId == id) {
                targetId = id
                fillTargets()
            }
        }
    }

    private fun save() {
        val cents = parseCents(amountInput.text.toString())
        if (cents <= 0) {
            Toast.makeText(service, labels.optString("invalidAmount"), Toast.LENGTH_SHORT).show()
            return
        }
        if (kind == 2 && targetId == 0L) {
            Toast.makeText(service, labels.optString("transfer"), Toast.LENGTH_SHORT).show()
            return
        }
        val ok = service.nativeConfirmDraft(
            draftId,
            kind,
            cents,
            categoryId,
            accountId,
            if (kind == 2) targetId else 0,
            remarkInput.text.toString(),
        )
        if (ok) {
            dismiss()
        } else {
            Toast.makeText(service, labels.optString("saveFailed"), Toast.LENGTH_SHORT).show()
        }
    }

    private fun discard() {
        service.nativeDiscardDraft(draftId)
        dismiss()
    }

    // ---- 小工具 ----

    private fun tv(text: String, sp: Float, color: Int, bold: Boolean = false): TextView =
        TextView(service).apply {
            setText(text)
            textSize = sp
            setTextColor(color)
            if (bold) setTypeface(null, Typeface.BOLD)
        }

    private fun grid(): GridLayout = GridLayout(service).apply {
        columnCount = 4
        setPadding(0, dp(6), 0, dp(10))
    }

    private fun chip(parent: GridLayout, name: String, selected: Boolean, onClick: () -> Unit) {
        val t = TextView(service).apply {
            setText(name)
            textSize = 14f
            gravity = Gravity.CENTER
            setPadding(dp(8), dp(7), dp(8), dp(7))
            setTextColor(if (selected) Color.WHITE else textColor)
            background = rounded(if (selected) accent else chipBg, dp(16))
            setOnClickListener { onClick() }
        }
        val p = GridLayout.LayoutParams().apply {
            width = 0
            columnSpec = GridLayout.spec(GridLayout.UNDEFINED, 1f)
            setMargins(dp(2), dp(3), dp(2), dp(3))
        }
        parent.addView(t, p)
    }

    private fun button(text: String, primary: Boolean, onClick: () -> Unit): TextView {
        val t = TextView(service).apply {
            setText(text)
            textSize = 15f
            gravity = Gravity.CENTER
            setTypeface(null, Typeface.BOLD)
            setTextColor(if (primary) Color.WHITE else subColor)
            background = rounded(if (primary) accent else chipBg, dp(20))
            setPadding(dp(12), dp(11), dp(12), dp(11))
            setOnClickListener { onClick() }
        }
        t.layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            .apply { marginStart = dp(4); marginEnd = dp(4) }
        return t
    }

    private fun rounded(color: Int, radius: Int): GradientDrawable =
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = radius.toFloat()
        }

    private fun dp(v: Int): Int =
        (v * service.resources.displayMetrics.density).toInt()

    private fun yuanText(cents: Long): String =
        BigDecimal(cents).divide(BigDecimal(100)).setScale(2, RoundingMode.HALF_UP).toPlainString()

    private fun parseCents(text: String): Long = try {
        BigDecimal(text.trim()).multiply(BigDecimal(100))
            .setScale(0, RoundingMode.HALF_UP).toLong()
    } catch (_: Exception) {
        0
    }

    companion object {
        /** 由服务调用：拉取数据并显示面板；数据为空则不弹。 */
        @JvmStatic
        fun show(service: RstarAccessibilityService, draftId: Long): AutoPanel? {
            val json = service.nativePanelData(draftId)
            android.util.Log.d("RSTAR", "panel data len=" + (json?.length ?: -1))
            if (json.isNullOrEmpty()) return null
            return try {
                AutoPanel(service, draftId, JSONObject(json)).show()
            } catch (e: Exception) {
                android.util.Log.e("RstarAuto", "panel build failed", e)
                null
            }
        }
    }
}
