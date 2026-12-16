package com.cxincx.rstar

import android.content.Context
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import com.cxincx.rstar_flutter.R
import org.json.JSONObject

/**
 * 面板内照片来源选择层（拍照 / 从相册选择，ADR-0078）。
 *
 * 与主面板同一个 `TYPE_ACCESSIBILITY_OVERLAY` 窗口：全屏遮罩 + 底部两行 56dp 选项，
 * 不弹系统对话框；点击遮罩/返回关闭。打开前由 AutoPanel 先收起输入法，避免键盘
 * 挡住两行选项。
 */
internal class PanelPhotoSourceSheet(
    private val context: Context,
    private val theme: AutoPanelTheme,
    private val labels: JSONObject,
    private val onClose: () -> Unit,
    private val onPick: (String) -> Unit,
) {
    private var overlay: View? = null

    fun show(root: FrameLayout) {
        close()
        val scrim = FrameLayout(context).apply {
            setBackgroundColor(theme.scrim)
            isClickable = true
            isFocusable = true
            contentDescription = labels.optString("cancel")
            setOnClickListener { dismiss() }
        }
        val sheet = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = theme.roundedTop(theme.sheet, 20)
            setPadding(theme.dp(16), theme.dp(16), theme.dp(16), theme.dp(16))
            isClickable = true
            setOnClickListener { /* 吃掉面板内点击，避免透传到遮罩 */ }
        }
        val cameraText = labels.optString("photoCamera")
        val galleryText = labels.optString("photoGallery")
        sheet.addView(
            row(R.drawable.ic_panel_camera, cameraText) {
                dismiss()
                onPick(PanelPhotoActivity.SOURCE_CAMERA)
            },
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        sheet.addView(
            View(context).apply { setBackgroundColor(theme.hairline) },
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                theme.dp(1),
            ),
        )
        sheet.addView(
            row(R.drawable.ic_panel_gallery, galleryText) {
                dismiss()
                onPick(PanelPhotoActivity.SOURCE_GALLERY)
            },
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        scrim.addView(
            sheet,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ).apply { gravity = Gravity.BOTTOM },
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

    private fun row(iconRes: Int, text: String, onClick: () -> Unit): View {
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = theme.dp(56)
            isClickable = true
            isFocusable = true
            contentDescription = text
            setOnClickListener { onClick() }
        }
        val icon = ImageView(context).apply {
            setImageResource(iconRes)
            setColorFilter(theme.textSecondary)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        row.addView(icon, LinearLayout.LayoutParams(theme.dp(20), theme.dp(20)))
        val label = TextView(context).apply {
            this.text = text
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(theme.textPrimary)
            singleLineEllipsize()
        }
        row.addView(
            label,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = theme.dp(12)
            },
        )
        return row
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

    private fun dismiss() {
        close()
        onClose()
    }
}
