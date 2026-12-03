package com.cxincx.rstar

import android.content.Context
import android.graphics.Typeface
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONObject

/** 悬浮窗分类项：id / 名称 / 一级组名（来自 panel_json 的 `categories`，Kotlin 不自造 id）。 */
internal data class CategoryItem(val id: Long, val name: String, val group: String)

/**
 * 完整分类选择器（UI-12 / 02 §9.3）。
 *
 * 只负责渲染与收集选择：左侧一级大类、右侧二级小类、双列独立滚动；搜索跨全部大类并
 * 显示“大类 / 小类”。视图挂在 AutoPanel 的同一悬浮窗内（不再新开窗口），
 * 因此返回/选择后主面板的金额、类型、账户、备注等输入原样保留。
 */
internal class CategoryPicker(
    private val context: Context,
    private val theme: AutoPanelTheme,
    private val labels: JSONObject,
    private val items: List<CategoryItem>,
    initialCategoryId: Long,
    initialGroup: String?,
    private val onPicked: (CategoryItem) -> Unit,
) {
    private val groups: List<String> = items.map { it.group }.distinct()
    private var selectedId: Long = initialCategoryId
    private var currentGroup: String =
        initialGroup?.takeIf { it in groups } ?: groups.firstOrNull().orEmpty()

    private lateinit var leftPane: ScrollView
    private lateinit var leftList: LinearLayout
    private lateinit var rightPane: ScrollView
    private lateinit var rightList: LinearLayout
    private lateinit var columns: LinearLayout
    private lateinit var query: EditText

    /** 构建整层视图；`onClose` 用于返回箭头与遮罩点击。 */
    fun build(onClose: () -> Unit): View {
        val dim = PickerRoot(context).apply {
            setBackgroundColor(theme.scrim)
            isClickable = true
            setOnClickListener { onClose() }
        }

        val sheet = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = theme.roundedTop(theme.sheet, 20)
            isClickable = true // 吃掉点击，避免透传到遮罩
            setPadding(theme.dp(16), theme.dp(6), theme.dp(16), theme.dp(12))
        }
        dim.addView(
            sheet,
            FrameLayout.LayoutParams(-1, -2).apply { gravity = Gravity.BOTTOM },
        )

        // 顶栏：返回 + 标题
        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        header.addView(
            TextView(context).apply {
                text = "‹"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 26f)
                setTextColor(theme.textSecondary)
                gravity = Gravity.CENTER
                setBackgroundColor(android.graphics.Color.TRANSPARENT)
                setOnClickListener { onClose() }
            },
            LinearLayout.LayoutParams(theme.dp(44), theme.dp(44)),
        )
        header.addView(
            TextView(context).apply {
                text = labels.optString("all")
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
                setTextColor(theme.textPrimary)
                setTypeface(null, Typeface.BOLD)
            },
            LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = theme.dp(2) },
        )
        sheet.addView(header)

        // 跨大类搜索
        query = EditText(context).apply {
            hint = labels.optString("search")
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            setHintTextColor(theme.textTertiary)
            background = theme.rounded(theme.fill, 12)
            setPadding(theme.dp(12), theme.dp(8), theme.dp(12), theme.dp(8))
            inputType = InputType.TYPE_CLASS_TEXT
            maxLines = 1
        }
        sheet.addView(
            query,
            LinearLayout.LayoutParams(-1, -2).apply { topMargin = theme.dp(4) },
        )

        // 双列：左一级大类 / 右二级小类，各自独立滚动；高度由 PickerRoot 按屏幕重算。
        columns = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL }
        leftPane = ScrollView(context).apply { isFillViewport = false }
        leftList = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        leftPane.addView(leftList)
        rightPane = ScrollView(context).apply { isFillViewport = false }
        rightList = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        rightPane.addView(rightList)

        columns.addView(leftPane, LinearLayout.LayoutParams(0, -1, 1f).apply {
            marginEnd = theme.dp(6)
        })
        columns.addView(
            View(context).apply { setBackgroundColor(theme.hairline) },
            LinearLayout.LayoutParams(theme.dp(1), -1),
        )
        columns.addView(rightPane, LinearLayout.LayoutParams(0, -1, 1.4f).apply {
            marginStart = theme.dp(10)
        })
        sheet.addView(
            columns,
            LinearLayout.LayoutParams(-1, columnHeightFor(
                context.resources.displayMetrics.heightPixels,
            )).apply { topMargin = theme.dp(8) },
        )

        renderGroups()
        renderRight("")

        query.addTextChangedListener(object : TextWatcher {
            override fun afterTextChanged(s: Editable) {
                val text = s.toString()
                // 搜索跨全部大类时左侧组列表让位；清空后恢复当前组。
                leftPane.visibility = if (text.trim().isEmpty()) View.VISIBLE else View.GONE
                renderRight(text)
            }

            override fun beforeTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
            override fun onTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
        })

        return dim
    }

    /** 双列高度：屏幕 55%，且整层（标题+搜索+双列）不超出屏幕。 */
    private fun columnHeightFor(screenH: Int): Int {
        if (screenH <= 0) return theme.dp(240)
        val usable = (screenH - theme.dp(150)).coerceAtLeast(theme.dp(96))
        return minOf((screenH * 0.55f).toInt(), usable)
    }

    private fun applyColumnHeight(screenH: Int) {
        if (!this::columns.isInitialized || screenH <= 0) return
        val target = columnHeightFor(screenH)
        val lp = columns.layoutParams ?: return
        if (lp.height != target) {
            lp.height = target
            columns.layoutParams = lp
        }
    }

    /** 选择器根视图：尺寸变化（含旋转）时重算双列高度，不把整层撑出屏幕。 */
    private inner class PickerRoot(context: Context) : FrameLayout(context) {
        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            post { applyColumnHeight(h) }
        }
    }

    private fun renderGroups() {
        leftList.removeAllViews()
        var selectedView: View? = null
        for (g in groups) {
            val selected = g == currentGroup
            val row = TextView(context).apply {
                text = g
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setTextColor(if (selected) theme.accent else theme.textSecondary)
                if (selected) setTypeface(null, Typeface.BOLD)
                gravity = Gravity.CENTER_VERTICAL
                setPadding(theme.dp(10), theme.dp(10), theme.dp(8), theme.dp(10))
                background = if (selected) theme.rounded(theme.accentSoft, 10) else null
                singleLineEllipsize()
                setOnClickListener {
                    if (currentGroup != g) {
                        currentGroup = g
                        val hadQuery = query.text.isNotEmpty()
                        // 从搜索态点组：清空搜索（watcher 会恢复右侧当前组），再刷新左列高亮
                        if (hadQuery) query.setText("")
                        renderGroups()
                        if (!hadQuery) renderRight("")
                    }
                }
            }
            leftList.addView(row, LinearLayout.LayoutParams(-1, -2).apply {
                bottomMargin = theme.dp(2)
            })
            if (selected) selectedView = row
        }
        // 大量大类时把当前组滚到可见范围
        val target = selectedView
        if (target != null) {
            leftPane.post {
                val top = maxOf(0, target.top - theme.dp(8))
                leftPane.scrollTo(0, top)
            }
        }
    }

    private fun renderRight(rawQuery: String) {
        rightList.removeAllViews()
        val needle = rawQuery.trim().lowercase()
        // 搜索：跨全部大类，显示“大类 / 小类”；否则只显示当前组的二级分类。
        val shown = if (needle.isEmpty()) {
            items.filter { it.group == currentGroup }
        } else {
            items.filter {
                it.name.lowercase().contains(needle) || it.group.lowercase().contains(needle)
            }
        }
        if (shown.isEmpty()) {
            rightList.addView(
                TextView(context).apply {
                    text = "—"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    setTextColor(theme.textTertiary)
                    gravity = Gravity.CENTER
                    setPadding(0, theme.dp(16), 0, theme.dp(16))
                },
                LinearLayout.LayoutParams(-1, -2),
            )
            return
        }
        for (c in shown) {
            val selected = c.id == selectedId
            val row = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(theme.dp(10), theme.dp(9), theme.dp(8), theme.dp(9))
                background = if (selected) theme.rounded(theme.accentSoft, 10) else null
                isClickable = true
            }
            val label = TextView(context).apply {
                text = if (needle.isEmpty()) c.name else c.group + " / " + c.name
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setTextColor(if (selected) theme.accent else theme.textPrimary)
                if (selected) setTypeface(null, Typeface.BOLD)
                singleLineEllipsize()
            }
            row.addView(label, LinearLayout.LayoutParams(0, -2, 1f))
            row.addView(
                TextView(context).apply {
                    text = if (selected) "✓" else ""
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    setTextColor(theme.accent)
                },
                LinearLayout.LayoutParams(-2, -2).apply { marginStart = theme.dp(6) },
            )
            row.setOnClickListener { onPicked(c) }
            rightList.addView(row, LinearLayout.LayoutParams(-1, -2).apply {
                bottomMargin = theme.dp(2)
            })
        }
    }
}
