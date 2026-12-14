package com.cxincx.rstar

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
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

/**
 * 悬浮窗分类项：id / 名称 / 一级组名与组 id / 样式（来自 panel_json 的 `categories`，
 * Kotlin 不自造 id）。`icon`/`color` 为库内原始文本，缺失时回退默认圆标。
 */
internal data class CategoryItem(
    val id: Long,
    val name: String,
    val group: String,
    val groupId: Long,
    val icon: String = "",
    val color: String = "",
)

/**
 * 完整分类选择器（UI-12 / 02 §9.3；B1 视觉）。
 *
 * 只负责渲染与收集选择：左侧一级大类、右侧二级小类、双列独立滚动；搜索跨全部大类并
 * 显示「大类 / 小类」。视图挂在 AutoPanel 的同一悬浮窗内（不再新开窗口），
 * 因此返回/选择后主面板的金额、类型、账户、备注等输入原样保留。
 *
 * 视觉与 Flutter 分类选择器同一套令牌：左列 48dp 行 + 1px 发丝线（左右内缩 16dp），
 * 选中 fill 浅底 + 8dp 圆角 + 3×24dp 主色竖条（常占位，未选中透明，文字起点不跳）；
 * 右列保留 44dp 数量组头，分类行为 48dp + 40dp 圆标（分类色 16% 底、图标 60%），
 * 行间 1px 发丝线，选中 accentSoft + 20dp 对勾。
 *
 * 搜索行右侧框外「+」新建一级 / 二级分类（ADR-0073）：成功后只更新本选择器的内存
 * 列表并选中新项，不重建面板；失败在面板内显示原因。面板这里仍不放属性 / 删除。
 */
internal class CategoryPicker(
    private val context: Context,
    private val theme: AutoPanelTheme,
    private val labels: JSONObject,
    items: List<CategoryItem>,
    initialCategoryId: Long,
    initialGroup: String?,
    private val bookId: Long,
    private val detailType: Int,
    private val onPicked: (CategoryItem) -> Unit,
) {
    /** 分类图标解析（照搬 Flutter 候选表；字体缺失时回退首字符）。 */
    private val glyphs = CategoryGlyphs(context)

    /** 本选择器自己的内存分类列表（新建成功后直接追加，不重建面板）。 */
    private val categories: MutableList<CategoryItem> = items.toMutableList()
    private val groups: MutableList<String> =
        items.map { it.group }.distinct().toMutableList()
    private var selectedId: Long = initialCategoryId
    private var currentGroup: String =
        initialGroup?.takeIf { it in groups } ?: groups.firstOrNull().orEmpty()
    private var currentGroupId: Long =
        items.firstOrNull { it.group == currentGroup }?.groupId ?: 0L

    private lateinit var leftPane: ScrollView
    private lateinit var leftList: LinearLayout
    private lateinit var rightPane: ScrollView
    private lateinit var rightList: LinearLayout
    private lateinit var columns: LinearLayout
    private lateinit var query: EditText
    private lateinit var clearButton: TextView

    /** 新建入口的宿主视图（后台 JNI 完成后 post 回主线程）。 */
    private lateinit var host: View

    /** 「+」菜单 / 名称输入区 / 错误提示。 */
    private lateinit var addMenu: LinearLayout
    private lateinit var addMenuGroup: TextView
    private lateinit var addMenuCategory: TextView
    private lateinit var namePanel: LinearLayout
    private lateinit var nameInput: EditText
    private lateinit var nameError: TextView
    private lateinit var nameConfirm: TextView
    private var creatingGroup = true
    private var creating = false

    /** 连库路径与 AutoPanel 保存走同一份（Rust 侧再校验账本 / 父子归属）。 */
    private val dbPath: String
        get() = java.io.File(context.filesDir, "ledger.db").absolutePath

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
        host = sheet

        sheet.addView(buildSearchArea(), LinearLayout.LayoutParams(-1, -2).apply {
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

    /** 搜索区：框内搜索（左放大镜 / 有字清除）+ 框外右侧「+」（48dp）+ 新建下拉与名称输入。 */
    private fun buildSearchArea(): View {
        val area = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }

        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = theme.rounded(theme.fill, 12)
            minimumHeight = theme.dp(48)
            setPadding(theme.dp(12), 0, 0, 0)
        }
        box.addView(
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
        box.addView(query, LinearLayout.LayoutParams(0, -2, 1f))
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
        box.addView(clearButton, LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)))
        row.addView(box, LinearLayout.LayoutParams(0, -2, 1f))

        row.addView(
            TextView(context).apply {
                text = "+"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
                setTextColor(theme.accent)
                gravity = Gravity.CENTER
                isClickable = true
                contentDescription = pick("新建分类", "New category")
                setOnClickListener {
                    if (addMenu.visibility == View.VISIBLE) hideAddUi() else showAddMenu()
                }
            },
            LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)).apply {
                marginStart = theme.dp(8)
            },
        )
        area.addView(row, LinearLayout.LayoutParams(-1, -2))

        // 下拉菜单：新建一级 / 在当前一级下新建二级；没选一级时第二项置灰。
        addMenu = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = theme.rounded(theme.fill, 12)
            visibility = View.GONE
            setPadding(theme.dp(4), theme.dp(4), theme.dp(4), theme.dp(4))
        }
        addMenuGroup = addMenuItem { startCreate(group = true) }
        addMenuCategory = addMenuItem { startCreate(group = false) }
        addMenu.addView(addMenuGroup, LinearLayout.LayoutParams(-1, theme.dp(48)))
        addMenu.addView(addMenuCategory, LinearLayout.LayoutParams(-1, theme.dp(48)))
        area.addView(addMenu, LinearLayout.LayoutParams(-1, -2).apply {
            topMargin = theme.dp(4)
        })

        // 名称输入：输入框 + 取消 / 确定；错误在面板内红字显示。
        namePanel = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
        }
        val inputRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        nameInput = EditText(context).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            setHintTextColor(theme.textTertiary)
            inputType = InputType.TYPE_CLASS_TEXT
            maxLines = 1
        }
        inputRow.addView(nameInput, LinearLayout.LayoutParams(0, -2, 1f))
        inputRow.addView(
            textAction(pick("取消", "Cancel")) { hideAddUi() },
            LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)),
        )
        nameConfirm = textAction(pick("确定", "OK")) { submitCreate() }
        inputRow.addView(nameConfirm, LinearLayout.LayoutParams(theme.dp(48), theme.dp(48)))
        namePanel.addView(inputRow, LinearLayout.LayoutParams(-1, -2))
        nameError = TextView(context).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            // 固定错误红：支出色会随「收支配色互换」偏好变绿，不能当错误色。
            setTextColor(0xFFB3261E.toInt())
            visibility = View.GONE
            setPadding(theme.dp(4), theme.dp(2), theme.dp(4), 0)
        }
        namePanel.addView(nameError, LinearLayout.LayoutParams(-1, -2))
        area.addView(namePanel, LinearLayout.LayoutParams(-1, -2).apply {
            topMargin = theme.dp(4)
        })

        return area
    }

    /** 菜单项：48dp 高、主文字色；点击由调用方决定。 */
    private fun addMenuItem(onClick: () -> Unit): TextView = TextView(context).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(theme.textPrimary)
        gravity = Gravity.CENTER_VERTICAL
        setPadding(theme.dp(12), 0, theme.dp(12), 0)
        isClickable = true
        setOnClickListener { if (isEnabled) onClick() }
    }

    /** 48dp 热区的文字按钮（取消 / 确定）。 */
    private fun textAction(text: String, onClick: () -> Unit): TextView = TextView(context).apply {
        this.text = text
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(theme.accent)
        setTypeface(null, Typeface.BOLD)
        gravity = Gravity.CENTER
        isClickable = true
        setOnClickListener { onClick() }
    }

    private fun showAddMenu() {
        addMenuGroup.text = pick("新建一级分类", "New group")
        addMenuCategory.text = if (currentGroup.isEmpty()) {
            pick("新建二级分类", "New subcategory")
        } else {
            pick("在「$currentGroup」下新建二级分类", "New subcategory under \"$currentGroup\"")
        }
        addMenuCategory.isEnabled = currentGroup.isNotEmpty()
        addMenuCategory.alpha = if (currentGroup.isEmpty()) 0.38f else 1f
        namePanel.visibility = View.GONE
        addMenu.visibility = View.VISIBLE
    }

    /** 收起「+」派生的菜单 / 名称输入，清除错误。 */
    private fun hideAddUi() {
        addMenu.visibility = View.GONE
        namePanel.visibility = View.GONE
        nameError.visibility = View.GONE
    }

    private fun startCreate(group: Boolean) {
        if (!group && currentGroup.isEmpty()) return
        creatingGroup = group
        addMenu.visibility = View.GONE
        nameError.visibility = View.GONE
        nameInput.setText("")
        nameInput.hint = if (group) {
            pick("一级分类名称", "Group name")
        } else {
            pick("二级分类名称", "Subcategory name")
        }
        namePanel.visibility = View.VISIBLE
        nameInput.requestFocus()
    }

    private fun submitCreate() {
        if (creating) return
        val name = nameInput.text.toString().trim()
        if (name.isEmpty()) {
            showNameError(pick("请输入名称", "Enter a name"))
            return
        }
        if (!creatingGroup && currentGroupId <= 0L) {
            showNameError(pick("当前一级分类已失效", "Current group is unavailable"))
            return
        }
        creating = true
        nameConfirm.isEnabled = false
        val group = creatingGroup
        val parentId = currentGroupId
        val path = dbPath
        val type = detailType
        Thread {
            val result = try {
                if (group) {
                    QuickEntry.nativeCreateGroup(path, bookId, type, name)
                } else {
                    QuickEntry.nativeCreateCategory(path, bookId, parentId, name)
                }
            } catch (_: Throwable) {
                QuickEntry.CAT_ERR_STORAGE
            }
            host.post { onCreated(group, name, result) }
        }.start()
    }

    /** JNI 返回：正值是新 id；负值按 QuickEntry.CAT_ERR_* 提示，留在面板内不丢输入。 */
    private fun onCreated(group: Boolean, name: String, result: Long) {
        creating = false
        nameConfirm.isEnabled = true
        if (result <= 0L) {
            showNameError(categoryErrorText(result))
            return
        }
        hideAddUi()
        // 清空搜索，避免新项被当前关键字过滤掉。
        if (query.text.isNotEmpty()) query.setText("")
        if (group) {
            if (groups.none { it == name }) groups.add(name)
            currentGroup = name
            currentGroupId = result
            renderGroups()
            renderRight("")
        } else {
            categories.add(CategoryItem(result, name, currentGroup, currentGroupId))
            selectedId = result
            renderRight("")
        }
    }

    private fun showNameError(message: String) {
        nameError.text = message
        nameError.visibility = View.VISIBLE
    }

    private fun categoryErrorText(code: Long): String = when (code) {
        QuickEntry.CAT_ERR_NAME -> pick("名称不能为空", "Name cannot be empty")
        QuickEntry.CAT_ERR_DUPLICATE ->
            pick("同名分类已存在", "A category with this name already exists")
        QuickEntry.CAT_ERR_PARENT ->
            pick("当前一级分类已失效", "Current group is unavailable")
        else -> pick("创建失败", "Create failed")
    }

    /** 面板文案跟随系统语言（面板标签来自 Rust，这里只有新增入口需要本地判断）。 */
    private fun pick(zh: String, en: String): String =
        if (java.util.Locale.getDefault().language.startsWith("zh")) zh else en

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
        for ((index, g) in groups.withIndex()) {
            val selected = g == currentGroup
            val row = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                minimumHeight = theme.dp(48)
                setPadding(theme.dp(8), 0, theme.dp(8), 0)
                background = if (selected) theme.rounded(theme.fill, 8) else null
                isClickable = true
                setOnClickListener {
                    if (currentGroup != g) {
                        currentGroup = g
                        currentGroupId =
                            categories.firstOrNull { it.group == g }?.groupId ?: 0L
                        val hadQuery = query.text.isNotEmpty()
                        // 从搜索态点组：清空搜索（watcher 会恢复右侧当前组），再刷新左列高亮
                        if (hadQuery) query.setText("")
                        renderGroups()
                        if (!hadQuery) renderRight("")
                    }
                }
            }
            // 竖条始终占位：未选中也保留同宽透明条，文字左起点不随选中态左右跳动。
            row.addView(
                View(context).apply {
                    setBackgroundColor(if (selected) theme.accent else Color.TRANSPARENT)
                },
                LinearLayout.LayoutParams(theme.dp(3), theme.dp(24)).apply {
                    marginEnd = theme.dp(8)
                },
            )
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
            leftList.addView(row, LinearLayout.LayoutParams(-1, theme.dp(48)))
            if (index != groups.lastIndex) leftList.addView(leftHairline())
        }
        // 选中只改样式：不自动滚到选中项，避免列表看起来被「帮你上滑」。
    }

    private fun renderRight(rawQuery: String) {
        rightList.removeAllViews()
        val needle = rawQuery.trim().lowercase()
        if (needle.isEmpty()) {
            val inGroup = categories.filter { it.group == currentGroup }
            rightList.addView(countHeader(inGroup.size))
            // 全部分类为空：整块空态（新建走搜索行右侧「+」）。
            if (categories.isEmpty()) {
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
        val shown = categories.filter {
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
            setPadding(theme.dp(16), theme.dp(4), theme.dp(12), theme.dp(4))
            background = if (selected) theme.rounded(theme.accentSoft, 8) else null
            isClickable = true
            setOnClickListener { onPicked(c) }
        }
        row.addView(
            categoryAvatar(c),
            LinearLayout.LayoutParams(theme.dp(40), theme.dp(40)),
        )
        val label = TextView(context).apply {
            text = if (showPath) pathText(c, selected) else c.name
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(if (selected) theme.accent else theme.textPrimary)
            if (selected) setTypeface(null, Typeface.BOLD)
            singleLineEllipsize()
        }
        row.addView(label, LinearLayout.LayoutParams(0, -2, 1f).apply {
            marginStart = theme.dp(12)
        })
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
        rightList.addView(row, LinearLayout.LayoutParams(-1, theme.dp(48)))
        rightList.addView(hairline())
    }

    /**
     * 40dp 分类圆标：正圆、分类色 16% 底、图标占 60%。
     *
     * 图标优先用 Flutter 打包的 MaterialIcons 字体；字体不可用时回退分类名首字符，
     * 保证缺图标/未知资源名时仍有可辨识的圆标，不空白、不崩。
     */
    private fun categoryAvatar(c: CategoryItem): View {
        val color = theme.categoryColor(c.color, c.id)
        val size = theme.dp(40)
        val box = FrameLayout(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(theme.categoryTint(color))
            }
        }
        val typeface = glyphs.typeface
        box.addView(
            TextView(context).apply {
                text = if (typeface != null) {
                    String(Character.toChars(glyphs.codePoint(c.icon, c.name)))
                } else {
                    c.name.take(1)
                }
                setTextColor(color)
                gravity = Gravity.CENTER
                includeFontPadding = false
                if (typeface != null) {
                    this.typeface = typeface
                    setTextSize(TypedValue.COMPLEX_UNIT_PX, size * 0.6f)
                } else {
                    setTextSize(TypedValue.COMPLEX_UNIT_PX, size * 0.5f)
                }
            },
            FrameLayout.LayoutParams(size, size, Gravity.CENTER),
        )
        return box
    }

    /** 左列行间发丝线：左右各内缩 16dp（行与行之间，不含首尾）。 */
    private fun leftHairline(): View = View(context).apply {
        setBackgroundColor(theme.hairline)
        layoutParams = LinearLayout.LayoutParams(-1, theme.dp(1)).apply {
            marginStart = theme.dp(16)
            marginEnd = theme.dp(16)
        }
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
