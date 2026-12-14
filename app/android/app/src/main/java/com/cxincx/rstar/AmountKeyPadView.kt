package com.cxincx.rstar

import android.content.Context
import android.graphics.Typeface
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.widget.LinearLayout
import android.widget.TextView
import com.cxincx.rstar_flutter.R

/**
 * 悬浮面板自绘金额键盘（A2/A3）。
 *
 * 与 Flutter 记账页键盘同一语言：键底 `fill`、16dp 圆角、按压缩放 0.96/90ms、
 * 数字键 17sp；右侧 68dp 一列放「收起 ⌄」，占满四行。数字键用 dp 而非 sp
 * 设置字号，避免系统字体放大撑破固定键高（与 Flutter 键盘不随字号缩放一致）。
 *
 * 键高由面板中部槽决定：>=236dp 用 56，>=212dp 用 48，否则 44（见 AutoPanel）。
 */
internal class AmountKeyPadView(
    context: Context,
    private val theme: AutoPanelTheme,
    keyHeightDp: Int,
    onDigit: (Int) -> Unit,
    onDot: () -> Unit,
    onBackspace: () -> Unit,
    onCollapse: () -> Unit,
) : LinearLayout(context) {

    /** 键盘自然高度（四行键 + 三道 4dp 间隙）。 */
    val totalHeight: Int

    init {
        orientation = HORIZONTAL
        val keyH = theme.dp(keyHeightDp)
        val gap = theme.dp(4)
        totalHeight = keyH * 4 + gap * 3

        val left = LinearLayout(context).apply { orientation = VERTICAL }
        val rows = listOf(
            listOf("7", "8", "9"),
            listOf("4", "5", "6"),
            listOf("1", "2", "3"),
            listOf(".", "0", "⌫"),
        )
        rows.forEachIndexed { rowIndex, labels ->
            val row = LinearLayout(context).apply {
                orientation = HORIZONTAL
            }
            labels.forEachIndexed { index, label ->
                if (index > 0) {
                    row.addView(View(context), LayoutParams(gap, 1))
                }
                val key = TextView(context).apply {
                    text = label
                    gravity = Gravity.CENTER
                    setTextColor(theme.textPrimary)
                    setTextSize(TypedValue.COMPLEX_UNIT_DIP, 17f)
                    typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                    background = theme.rounded(theme.fill, 16)
                    isClickable = true
                }
                pressScale(key)
                key.setOnClickListener {
                    when (label) {
                        "." -> onDot()
                        "⌫" -> onBackspace()
                        else -> label.toIntOrNull()?.let(onDigit)
                    }
                }
                row.addView(key, LayoutParams(0, keyH, 1f))
            }
            left.addView(row, LayoutParams(LayoutParams.MATCH_PARENT, keyH))
            if (rowIndex < rows.lastIndex) {
                left.addView(View(context), LayoutParams(1, gap))
            }
        }
        addView(left, LayoutParams(0, totalHeight, 1f))
        addView(View(context), LayoutParams(gap, 1))

        val collapse = TextView(context).apply {
            text = context.getString(R.string.auto_panel_collapse)
            gravity = Gravity.CENTER
            setTextColor(theme.textSecondary)
            setTextSize(TypedValue.COMPLEX_UNIT_DIP, 13f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            background = theme.rounded(theme.fill, 16)
            isClickable = true
        }
        pressScale(collapse)
        collapse.setOnClickListener { onCollapse() }
        addView(collapse, LayoutParams(theme.dp(68), totalHeight))
    }

    /** 按压缩放：0.96 / 90ms（与 Flutter `Tokens.pressedScale` 一致）。 */
    private fun pressScale(view: View) {
        view.setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN ->
                    v.animate().scaleX(0.96f).scaleY(0.96f).setDuration(90).start()
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL ->
                    v.animate().scaleX(1f).scaleY(1f).setDuration(90).start()
            }
            false
        }
    }
}
