package com.cxincx.rstar

import android.content.Context
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject

/**
 * 存草稿丢弃确认层（ADR-0078）：面板里新填的备注/照片不会随草稿保存，关闭前告知。
 *
 * 同一悬浮窗内的遮罩 + 居中卡片，不写库、不改草稿；遮罩/返回键等同取消。
 */
internal class PanelConfirmDialog(
    private val context: Context,
    private val theme: AutoPanelTheme,
    private val labels: JSONObject,
    private val onCancel: () -> Unit,
    private val onConfirm: () -> Unit,
) {
    private var overlay: View? = null

    fun show(root: FrameLayout) {
        close()
        val scrim = FrameLayout(context).apply {
            setBackgroundColor(theme.scrim)
            isClickable = true
            isFocusable = true
            contentDescription = labels.optString("cancel")
            setOnClickListener { cancel() }
        }
        val card = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = theme.rounded(theme.sheet, 16)
            setPadding(theme.dp(16), theme.dp(16), theme.dp(16), theme.dp(16))
            isClickable = true
            setOnClickListener { /* 吃掉卡片内点击 */ }
        }
        val message = TextView(context).apply {
            text = labels.optString("draftDropConfirm")
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
        }
        card.addView(message)
        val actions = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val cancel = action(labels.optString("cancel"), primary = false) { cancel() }
        val confirm = action(labels.optString("draft"), primary = true) {
            close()
            onConfirm()
        }
        actions.addView(
            cancel,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = theme.dp(8)
            },
        )
        actions.addView(
            confirm,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f),
        )
        card.addView(
            actions,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = theme.dp(16) },
        )
        scrim.addView(
            card,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                gravity = Gravity.CENTER
                marginStart = theme.dp(24)
                marginEnd = theme.dp(24)
            },
        )
        root.addView(
            scrim,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        overlay = scrim
    }

    private fun action(text: String, primary: Boolean, onClick: () -> Unit): TextView =
        TextView(context).apply {
            setText(text)
            gravity = Gravity.CENTER
            minimumHeight = theme.dp(48)
            setPadding(theme.dp(10), theme.dp(11), theme.dp(10), theme.dp(11))
            setTypeface(null, android.graphics.Typeface.BOLD)
            setTextColor(if (primary) theme.onAccent else theme.textSecondary)
            background = theme.rounded(if (primary) theme.accent else theme.fill, 20)
            singleLineAutoSize(11f, 15f)
            contentDescription = text
            setOnClickListener { onClick() }
        }

    fun close() {
        val view = overlay ?: return
        overlay = null
        try {
            (view.parent as? ViewGroup)?.removeView(view)
        } catch (_: Throwable) {
            // 已移除
        }
    }

    private fun cancel() {
        close()
        onCancel()
    }
}
