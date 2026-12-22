package com.cxincx.rstar

import android.app.Activity
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ConcurrentHashMap

/** 面板取图错误码：由 RecordPanelHost 映射到稳定结果码与 i18n 文案。 */
internal enum class PanelPhotoError {
    UNAVAILABLE,
    EMPTY,
    TOO_LARGE,
    FAILED,
}

/** 透明取图 Activity 回传给面板的结果。 */
internal sealed class PanelPhotoResult {
    /** 来源临时文件路径；所有权交给面板，由面板压缩后删除。 */
    data class Picked(val sourceTempPath: String) : PanelPhotoResult()

    /** 失败原因码。 */
    data class Error(val code: PanelPhotoError) : PanelPhotoResult()

    /** 用户取消。 */
    object Canceled : PanelPhotoResult()
}

/**
 * 请求 token 结果总线（进程内）。
 *
 * 面板发起取图前注册回调，dismiss 时注销；`deliver` 先移表再主线程派发，
 * 无回调（旧面板已关闭/被替换）直接删除临时文件并丢弃，避免 cache 残留。
 */
internal object PanelPhotoResultBus {
    private val callbacks = ConcurrentHashMap<String, (PanelPhotoResult) -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    fun register(token: String, callback: (PanelPhotoResult) -> Unit): Boolean =
        callbacks.putIfAbsent(token, callback) == null

    fun unregister(token: String) {
        callbacks.remove(token)
    }

    fun deliver(token: String, result: PanelPhotoResult) {
        val callback = callbacks.remove(token)
        if (callback == null) {
            deleteTemp(result)
            return
        }
        main.post { callback(result) }
    }

    private fun deleteTemp(result: PanelPhotoResult) {
        if (result is PanelPhotoResult.Picked) {
            try {
                File(result.sourceTempPath).delete()
            } catch (_: Throwable) {
                // 忽略清理失败
            }
        }
    }
}

/**
 * 透明取图 Activity（ADR-0078）：只负责启动系统相机/相册并把结果回传 RecordPanelHost。
 *
 * 不持有面板/View 静态引用，不声明任何新权限；相机输出走既有 FileProvider 的
 * cache 路径，相册走 ACTION_GET_CONTENT（Android 11+ 无需额外 `<queries>`）。
 */
class PanelPhotoActivity : Activity() {
    private var pendingRequestToken: String? = null
    private var pendingSourcePath: String? = null
    private var delivered = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val token = intent?.getStringExtra(EXTRA_REQUEST_TOKEN).orEmpty()
        val source = intent?.getStringExtra(EXTRA_SOURCE).orEmpty()
        if (savedInstanceState != null) {
            // 系统重建：不重复拉起相机，删除上次临时文件并报失败。
            savedInstanceState.getString(KEY_PENDING_SOURCE)?.let { path ->
                try {
                    File(path).delete()
                } catch (_: Throwable) {
                    // 忽略
                }
            }
            deliverAndFinish(token, PanelPhotoResult.Error(PanelPhotoError.FAILED))
            return
        }
        pendingRequestToken = token
        if (token.isEmpty() || (source != SOURCE_CAMERA && source != SOURCE_GALLERY)) {
            deliverAndFinish(token, PanelPhotoResult.Error(PanelPhotoError.FAILED))
            return
        }
        try {
            if (source == SOURCE_CAMERA) startCamera(token) else startGallery()
        } catch (_: Throwable) {
            cleanupPending()
            deliverAndFinish(token, PanelPhotoResult.Error(PanelPhotoError.UNAVAILABLE))
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString(KEY_PENDING_TOKEN, pendingRequestToken)
        outState.putString(KEY_PENDING_SOURCE, pendingSourcePath)
    }

    override fun onDestroy() {
        if (!delivered) cleanupPending()
        super.onDestroy()
    }

    private fun startCamera(token: String) {
        val file = File(cacheDir, "panel-photo-camera-$token.jpg")
        if (file.exists()) file.delete()
        pendingSourcePath = file.absolutePath
        val uri: Uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        val intent = Intent(MediaStore.ACTION_IMAGE_CAPTURE)
            .putExtra(MediaStore.EXTRA_OUTPUT, uri)
            .addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        intent.clipData = ClipData.newRawUri("", uri)
        startActivityForResult(intent, REQ_CAMERA)
    }

    private fun startGallery() {
        val intent = Intent(Intent.ACTION_GET_CONTENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("image/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false)
        startActivityForResult(Intent.createChooser(intent, null), REQ_GALLERY)
    }

    @Deprecated("android.app.Activity 平台 API")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAMERA && requestCode != REQ_GALLERY) return
        val token = pendingRequestToken.orEmpty()
        if (resultCode != RESULT_OK) {
            cleanupPending()
            deliverAndFinish(token, PanelPhotoResult.Canceled)
            return
        }
        if (requestCode == REQ_CAMERA) {
            val file = pendingSourcePath?.let { File(it) }
            val result = when {
                file == null || !file.isFile -> PanelPhotoResult.Error(PanelPhotoError.EMPTY)
                file.length() <= 0L -> PanelPhotoResult.Error(PanelPhotoError.EMPTY)
                file.length() > MAX_INPUT_BYTES -> {
                    file.delete()
                    PanelPhotoResult.Error(PanelPhotoError.TOO_LARGE)
                }
                else -> {
                    pendingSourcePath = null
                    PanelPhotoResult.Picked(file.absolutePath)
                }
            }
            if (result !is PanelPhotoResult.Picked) cleanupPending()
            deliverAndFinish(token, result)
            return
        }
        val uri = data?.data
        if (uri == null) {
            cleanupPending()
            deliverAndFinish(token, PanelPhotoResult.Error(PanelPhotoError.EMPTY))
            return
        }
        val dest = File(cacheDir, "panel-photo-in-$token.bin")
        if (dest.exists()) dest.delete()
        pendingSourcePath = dest.absolutePath
        val result = try {
            var total = 0L
            val input = contentResolver.openInputStream(uri)
            if (input == null) {
                dest.delete()
                cleanupPending()
                PanelPhotoResult.Error(PanelPhotoError.EMPTY)
            } else {
                input.use { stream ->
                    FileOutputStream(dest).use { out ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = stream.read(buffer)
                            if (read <= 0) break
                            total += read
                            if (total > MAX_INPUT_BYTES) throw TooLargeInput()
                            out.write(buffer, 0, read)
                        }
                    }
                }
                when {
                    total == 0L -> {
                        dest.delete()
                        cleanupPending()
                        PanelPhotoResult.Error(PanelPhotoError.EMPTY)
                    }
                    total > MAX_INPUT_BYTES -> {
                        dest.delete()
                        cleanupPending()
                        PanelPhotoResult.Error(PanelPhotoError.TOO_LARGE)
                    }
                    else -> {
                        pendingSourcePath = null
                        PanelPhotoResult.Picked(dest.absolutePath)
                    }
                }
            }
        } catch (_: TooLargeInput) {
            dest.delete()
            cleanupPending()
            PanelPhotoResult.Error(PanelPhotoError.TOO_LARGE)
        } catch (_: Throwable) {
            dest.delete()
            cleanupPending()
            PanelPhotoResult.Error(PanelPhotoError.FAILED)
        }
        deliverAndFinish(token, result)
    }

    private fun cleanupPending() {
        pendingSourcePath?.let { path ->
            try {
                File(path).delete()
            } catch (_: Throwable) {
                // 忽略
            }
        }
        pendingSourcePath = null
    }

    private fun deliverAndFinish(token: String, result: PanelPhotoResult) {
        if (delivered) return
        delivered = true
        if (token.isNotEmpty()) PanelPhotoResultBus.deliver(token, result)
        finish()
        try {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        } catch (_: Throwable) {
            // 忽略
        }
    }

    private class TooLargeInput : Exception()

    companion object {
        const val EXTRA_REQUEST_TOKEN = "requestToken"
        const val EXTRA_SOURCE = "source"
        const val SOURCE_CAMERA = "camera"
        const val SOURCE_GALLERY = "gallery"
        private const val REQ_CAMERA = 1001
        private const val REQ_GALLERY = 1002
        private const val MAX_INPUT_BYTES = 64L * 1024 * 1024
        private const val KEY_PENDING_TOKEN = "pendingToken"
        private const val KEY_PENDING_SOURCE = "pendingSource"

        fun request(context: Context, requestToken: String, source: String): Intent =
            Intent(context, PanelPhotoActivity::class.java)
                .putExtra(EXTRA_REQUEST_TOKEN, requestToken)
                .putExtra(EXTRA_SOURCE, source)
    }
}
