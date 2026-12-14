package com.cxincx.rstar

import android.content.Context
import android.graphics.Typeface
import android.text.Editable
import android.text.InputType
import android.text.SpannableString
import android.text.TextWatcher
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import com.cxincx.rstar_flutter.R
import org.json.JSONObject

/** 悬浮窗分类项：id / 名称 / 一级组名（来自 panel_json 的 `categories`，Kotlin 不自造 id）。 */
internal data class CategoryItem(val id: Long, val name: String, val group: String)

/**
 * 完整分类选择器（UI-12 / 02 §9.3；B1 视觉）。
 *
 * 只负责渲染与收集选择：左侧一级大类、右侧二级小类、双列独立滚动；搜索跨全部大类并
 * 显示「大类 / 小类」。视图挂在 AutoPanel 的同一悬浮窗内（不再新开窗口），
 * 因此返回/选择后主面板的金额、类型、账户、备注等输入原样保留。
 *
 * 视觉与 Flutter 分类选择器同一套令牌：左列选中 accentSoft + 12dp 圆角 + 主色竖条；
 * 右列 44dp 数量组头 + 48dp 分类行与 1px 发丝线，选中 accentSoft + 对勾。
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
    private lateinit var clearButton: TextView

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

        sheet.addView(buildSearchRow(), LinearLayout.LayoutParams(-1, -2).apply {
            topMargin = theme.dp(4)
        })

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
            LinearLayout.LayoutParams(
                -1,
                columnHeightFor(context.resources.displayMetrics.heightPixels),
            ).apply { topMargin = theme.dp(8) },
        )

        renderGroups()
        renderRight("")

        query.addTextChangedListener(object : TextWatcher {
            override fun afterTextChanged(s: Editable) {
                val text = s.toString()
                clearButton.visibility = if (text.isEmpty()) View.GONE else View.VISIBLE
                // 搜索跨全部大类时左侧组列表让位；清空后恢复当前组。
                leftPane.visibility = if (text.trim().isEmpty()) View.VISIBLE else View.GONE
                renderRight(text)
            }

            override fun beforeTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
            override fun onTextChanged(s: CharSequence, a: Int, b: Int, c: Int) = Unit
        })

        return dim
    }

    /** 搜索行：左放大镜 + 输入框 + 有字时右侧清除（48dp 热区）。 */
    private fun buildSearchRow(): View {
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = theme.rounded(theme.fill, 12)
            minimumHeight = theme.dp(48)
            setPadding(theme.dp(12), 0, 0, 0)
        }
        row.addView(
            TextView(context).apply {
                text = "⌕"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
                setTextColor(theme.textTertiary)
                gravity = Gravity.CENTER
            },
            LinearLayout.LayoutParams(theme.dp(24), theme.dp(48)),
        )
        query = EditText(context).apply {
            hint = labels.optString("search", context.getString(R.string.auto_panel_search))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            setHintTextColor(theme.textTertiary)
            background = null
            setPadding(theme.dp(6), theme.dp(8), theme.dp(4), theme.dp(8))
            inputType = InputType.TYPE_CLASS_TEXT
            maxLines = 1
        }
        row.addView(query, LinearLayout.LayoutParams(0, -2, 1f))
        clearButton = TextView(context).apply {
            text = "✕"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTextColor(theme.textSecondary)
            gravity = Gravity.CENTER
            visibility = View.GONE
            setOnClickListener {
                query.setText("")
                query.requestFocus()
            }
        }
        row.addView(clearButton, LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)))
        return row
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
            val row = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                minimumHeight = theme.dp(48)
                setPadding(theme.dp(8), 0, theme.dp(8), 0)
                background = if (selected) theme.rounded(theme.accentSoft, 12) else null
                isClickable = true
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
            if (selected) {
                row.addView(
                    View(context).apply { setBackgroundColor(theme.accent) },
                    LinearLayout.LayoutParams(theme.dp(4), theme.dp(24)).apply {
                        marginEnd = theme.dp(8)
                    },
                )
            }
            row.addView(
                TextView(context).apply {
                    text = g
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    setTextColor(if (selected) theme.accent else theme.textSecondary)
                    if (selected) setTypeface(null, Typeface.BOLD)
                    singleLineEllipsize()
                },
                LinearLayout.LayoutParams(0, -2, 1f),
            )
            leftList.addView(row, LinearLayout.LayoutParams(-1, theme.dp(48)).apply {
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
        if (needle.isEmpty()) {
            val inGroup = items.filter { it.group == currentGroup }
            rightList.addView(countHeader(inGroup.size))
            // 全部分类为空：整块空态（不放假「+」）。
            if (items.isEmpty()) {
                rightList.addView(emptyState(context.getString(R.string.auto_panel_empty_type), null))
                return
            }
            if (inGroup.isEmpty()) {
                rightList.addView(emptyState(context.getString(R.string.auto_panel_group_empty), null))
            } else {
                for (c in inGroup) {
                    addItemRow(c, showPath = false)
                }
            }
            return
        }
        // 搜索：跨全部大类，显示「大类 / 小类」。
        val shown = items.filter {
            it.name.lowercase().contains(needle) || it.group.lowercase().contains(needle)
        }
        if (shown.isEmpty()) {
            rightList.addView(
                emptyState(
                    context.getString(R.string.auto_panel_no_match),
                    context.getString(R.string.auto_panel_clear_search),
                ),
            )
            return
        }
        for (c in shown) addItemRow(c, showPath = true)
    }

    /** 右列组头：只留当前一级组的分类数量；组名已在左列，重复展示反而增加噪音。 */
    private fun countHeader(count: Int): View {
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        box.addView(
            TextView(context).apply {
                text = context.getString(R.string.auto_panel_category_count, count)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setTextColor(theme.textTertiary)
                gravity = Gravity.CENTER_VERTICAL
                setPadding(theme.dp(16), 0, theme.dp(12), 0)
            },
            LinearLayout.LayoutParams(-1, theme.dp(44)),
        )
        box.addView(
            View(context).apply { setBackgroundColor(theme.hairline) },
            LinearLayout.LayoutParams(-1, theme.dp(1)),
        )
        return box
    }

    private fun addItemRow(c: CategoryItem, showPath: Boolean) {
        val selected = c.id == selectedId
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = theme.dp(48)
            setPadding(theme.dp(16), theme.dp(8), theme.dp(12), theme.dp(8))
            background = if (selected) theme.rounded(theme.accentSoft, 12) else null
            isClickable = true
            setOnClickListener { onPicked(c) }
        }
        val label = TextView(context).apply {
            text = if (showPath) pathText(c, selected) else c.name
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(if (selected) theme.accent else theme.textPrimary)
            if (selected) setTypeface(null, Typeface.BOLD)
            singleLineEllipsize()
        }
        row.addView(label, LinearLayout.LayoutParams(0, -2, 1f))
        if (selected) {
            row.addView(
                TextView(context).apply {
                    text = "✓"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
                    setTextColor(theme.accent)
                    gravity = Gravity.CENTER
                },
                LinearLayout.LayoutParams(theme.dp(20), -2).apply {
                    marginStart = theme.dp(8)
                },
            )
        }
        rightList.addView(row, LinearLayout.LayoutParams(-1, -2))
        rightList.addView(hairline())
    }

    /** 「大类 / 小类」路径：组名次文字色、条目主文字色，选中条目用主色加粗。 */
    private fun pathText(c: CategoryItem, selected: Boolean): CharSequence {
        val text = "${c.group} / ${c.name}"
        val span = SpannableString(text)
        val groupEnd = c.group.length
        val flags = android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE
        span.setSpan(ForegroundColorSpan(theme.textSecondary), 0, groupEnd, flags)
        span.setSpan(ForegroundColorSpan(theme.textTertiary), groupEnd, groupEnd + 3, flags)
        span.setSpan(
            ForegroundColorSpan(if (selected) theme.accent else theme.textPrimary),
            groupEnd + 3,
            text.length,
            flags,
        )
        if (selected) {
            span.setSpan(StyleSpan(Typeface.BOLD), groupEnd + 3, text.length, flags)
        }
        return span
    }

    private fun hairline(): View = View(context).apply {
        setBackgroundColor(theme.hairline)
    }.also { view ->
        view.layoutParams = LinearLayout.LayoutParams(-1, theme.dp(1)).apply {
            marginStart = theme.dp(16)
            marginEnd = theme.dp(12)
        }
    }

    /**
     * 空态：图标 + 文案（+ 可选「清除搜索」）。
     * 清除搜索走主题主色文字按钮，48dp 热区；没有回调时只显示纯文字。
     */
    private fun emptyState(message: String, action: String?): View {
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(theme.dp(16), theme.dp(24), theme.dp(16), theme.dp(24))
        }
        box.addView(
            TextView(context).apply {
                text = "⌕"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
                setTextColor(theme.textTertiary)
                gravity = Gravity.CENTER
            },
            LinearLayout.LayoutParams(-2, -2),
        )
        box.addView(
            TextView(context).apply {
                text = message
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setTextColor(theme.textSecondary)
                gravity = Gravity.CENTER
                setPadding(0, theme.dp(8), 0, 0)
            },
            LinearLayout.LayoutParams(-2, -2),
        )
        if (action != null) {
            box.addView(
                TextView(context).apply {
                    text = action
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    setTextColor(theme.accent)
                    setTypeface(null, Typeface.BOLD)
                    gravity = Gravity.CENTER
                    minimumHeight = theme.dp(48)
                    setPadding(theme.dp(16), theme.dp(12), theme.dp(16), theme.dp(12))
                    isClickable = true
                    setOnClickListener { query.setText("") }
                },
                LinearLayout.LayoutParams(-2, -2).apply { topMargin = theme.dp(4) },
            )
        }
        return box
    }
}
