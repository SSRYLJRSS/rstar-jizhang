package com.cxincx.rstar

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.util.TypedValue
import android.widget.TextView

/**
 * 悬浮窗原生色 token（UI-12）。
 *
 * 原生窗口不引入 Material/AndroidX 组件，因此浅色/深色两套取值集中登记在这里，
 * 数值与 Flutter 侧 `app/lib/src/design/tokens.dart` 对齐（surface / fill / text 三级 /
 * hairline / accent / 收支配色），避免 AutoPanel 与选择器散落色值。
 *
 * 收支配色跟随应用的「红涨绿跌」开关（默认开）：`swapAmountColors=true` 时
 * 支出绿、收入红，与应用页面一致；关掉才回到支出红/收入绿。深浅只跟随创建窗口
 * 时的系统 uiMode 取一次，运行中切换需要重建窗口。
 */
internal class AutoPanelTheme(
    private val context: Context,
    /** 红涨绿跌：true = 支出绿、收入红（默认，与中国股市/应用默认一致）。 */
    swapAmountColors: Boolean = true,
) {

    private val dark: Boolean =
        (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES

    /** 面板表面（sheet 底）。 */
    val sheet: Int = if (dark) 0xFF191C20.toInt() else 0xFFFFFFFF.toInt()

    /** 输入表面 / 未选中 chip 底（浅色分区）。 */
    val fill: Int = if (dark) 0xFF22262B.toInt() else 0xFFF5F5F7.toInt()

    val textPrimary: Int = if (dark) 0xFFECEEF1.toInt() else 0xFF1D1D1F.toInt()
    val textSecondary: Int = if (dark) 0xFFB7BDC5.toInt() else 0xFF6E6E73.toInt()
    val textTertiary: Int = if (dark) 0xFF9AA1A9.toInt() else 0xFF86868B.toInt()

    val hairline: Int = if (dark) 0x17FFFFFF else 0x12000000

    /** 单蓝强调。 */
    val accent: Int = if (dark) 0xFF7FB5EC.toInt() else 0xFF2C7AD9.toInt()

    /** 强调色填充上的文字色（深色下强调色偏亮，用深字）。 */
    val onAccent: Int = if (dark) 0xFF0B1D2E.toInt() else Color.WHITE

    /** 选中态的浅底（accent 16%）。 */
    val accentSoft: Int =
        Color.argb(41, Color.red(accent), Color.green(accent), Color.blue(accent))

    private val expenseColor: Int = if (dark) 0xFFFFB4AB.toInt() else 0xFFB3261E.toInt()
    private val incomeColor: Int = if (dark) 0xFF6FD3B4.toInt() else 0xFF0D7A5F.toInt()

    /** 支出色：红涨绿跌时用绿色（与应用 `AmountPalette` 一致）。 */
    val expense: Int = if (swapAmountColors) incomeColor else expenseColor

    /** 收入色：红涨绿跌时用红色。 */
    val income: Int = if (swapAmountColors) expenseColor else incomeColor

    /** 模态遮罩：32% 黑（与 Flutter `Tokens.scrim` 一致）。 */
    val scrim: Int = 0x52000000

    fun dp(v: Int): Int = (v * context.resources.displayMetrics.density).toInt()

    fun rounded(color: Int, radiusDp: Int): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(radiusDp).toFloat()
    }

    /** 只有顶部两角圆角（底部面板形态）。 */
    fun roundedTop(color: Int, radiusDp: Int): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        val r = dp(radiusDp).toFloat()
        // 顺序：左上、右上、右下、左下（各 x/y 一对）。
        cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
    }
}

/**
 * 单行文字：截断省略 + 26 及以上按可用宽度自动缩字号（最低 11sp）。
 *
 * 用于底部“取消 / 存草稿 / 保存”在 320dp + 1.5 倍字体下仍保持一行。
 */
internal fun TextView.singleLineAutoSize(minSp: Float, maxSp: Float) {
    maxLines = 1
    ellipsize = android.text.TextUtils.TruncateAt.END
    setTextSize(TypedValue.COMPLEX_UNIT_SP, maxSp)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        setAutoSizeTextTypeUniformWithConfiguration(
            minSp.toInt(),
            maxSp.toInt(),
            1,
            TypedValue.COMPLEX_UNIT_SP,
        )
    }
}

/** 单行截断（不缩放），用于分类/账户名等长文本。 */
internal fun TextView.singleLineEllipsize() {
    maxLines = 1
    ellipsize = android.text.TextUtils.TruncateAt.END
}
