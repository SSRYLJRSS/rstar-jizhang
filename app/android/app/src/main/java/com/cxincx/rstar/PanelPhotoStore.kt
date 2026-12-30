package com.cxincx.rstar

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Rect
import android.media.ExifInterface
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import kotlin.math.roundToInt

/** 面板已选中、暂存在 staging 的一张照片（seq 单调递增，删除不复用）。 */
internal data class PanelPhoto(val seq: Int, val file: File)

/** 压缩/暂存失败原因，映射到面板文案。 */
internal class PanelPhotoException(val code: PanelPhotoError) : Exception(code.name)

/**
 * 面板照片暂存与压缩（ADR-0078）。
 *
 * 选图后只压到应用私有 staging，绝不写 `rstar-photos` 最终目录；最终文件由 Rust
 * 在确认 JNI 里按确定性 key 落盘。输出统一 JPEG 85、宽度 ≤2048 等比、EXIF 旋转
 * 烘焙到像素并剥离元数据（透明区域平坦到白底，与记账页 PNG 分支的已知差异见 ADR）。
 */
internal object PanelPhotoStore {
    const val MAX_PANEL_PHOTOS = 9
    const val MAX_EDGE_WIDTH = 2048
    const val JPEG_QUALITY = 85
    const val STAGE_ROOT_DIR = "panel-photo-stage"
    const val MAX_INPUT_BYTES = 64L * 1024 * 1024
    const val MAX_STAGE_BYTES = 20L * 1024 * 1024
    private const val MAX_AGE_MS = 24L * 60 * 60 * 1000

    fun newToken(): String = UUID.randomUUID().toString().replace("-", "").lowercase()

    fun stageDir(filesDir: File, token: String): File = File(File(filesDir, STAGE_ROOT_DIR), token)

    /**
     * 把相机/相册来源文件压缩成 `<stage>/<seq>.jpg`。
     *
     * 两遍解码先算 `inSampleSize` 防大图 OOM；EXIF 方向用平台 API 读取后旋转像素；
     * 失败清理 `.tmp` 并删除来源临时文件。调用方须在后台线程执行。
     */
    fun compressToStage(
        filesDir: File,
        token: String,
        seq: Int,
        sourceFile: File,
    ): Result<File> {
        val dir = stageDir(filesDir, token)
        val tmp = File(dir, "$seq.jpg.tmp")
        val target = File(dir, "$seq.jpg")
        var decoded: Bitmap? = null
        var oriented: Bitmap? = null
        var output: Bitmap? = null
        try {
            if (!sourceFile.isFile || sourceFile.length() <= 0L) {
                return Result.failure(PanelPhotoException(PanelPhotoError.EMPTY))
            }
            if (sourceFile.length() > MAX_INPUT_BYTES) {
                return Result.failure(PanelPhotoException(PanelPhotoError.TOO_LARGE))
            }
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            FileInputStream(sourceFile).use { BitmapFactory.decodeStream(it, null, bounds) }
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
                return Result.failure(PanelPhotoException(PanelPhotoError.EMPTY))
            }
            var sample = 1
            while (bounds.outWidth / (sample * 2) >= MAX_EDGE_WIDTH) sample *= 2
            val decodeOpts = BitmapFactory.Options().apply {
                inSampleSize = sample
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decodedBitmap = FileInputStream(sourceFile).use {
                BitmapFactory.decodeStream(it, null, decodeOpts)
            } ?: return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
            decoded = decodedBitmap
            val orientation = try {
                FileInputStream(sourceFile).use {
                    ExifInterface(it).getAttributeInt(
                        ExifInterface.TAG_ORIENTATION,
                        ExifInterface.ORIENTATION_NORMAL,
                    )
                }
            } catch (_: Throwable) {
                ExifInterface.ORIENTATION_NORMAL
            }
            val orientedBitmap = orient(decodedBitmap, orientation)
            oriented = orientedBitmap
            if (orientedBitmap !== decodedBitmap) decodedBitmap.recycle()
            val outWidth = orientedBitmap.width
            val outHeight = orientedBitmap.height
            if (outWidth <= 0 || outHeight <= 0) {
                orientedBitmap.recycle()
                return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
            }
            val targetWidth: Int
            val targetHeight: Int
            if (outWidth > MAX_EDGE_WIDTH) {
                targetWidth = MAX_EDGE_WIDTH
                targetHeight =
                    (outHeight.toDouble() * MAX_EDGE_WIDTH / outWidth).roundToInt().coerceAtLeast(1)
            } else {
                targetWidth = outWidth
                targetHeight = outHeight
            }
            val outputBitmap =
                Bitmap.createBitmap(targetWidth, targetHeight, Bitmap.Config.ARGB_8888)
            output = outputBitmap
            val canvas = Canvas(outputBitmap)
            canvas.drawColor(Color.WHITE)
            canvas.drawBitmap(
                orientedBitmap,
                null,
                Rect(0, 0, targetWidth, targetHeight),
                Paint(Paint.FILTER_BITMAP_FLAG),
            )
            if (orientedBitmap !== outputBitmap) orientedBitmap.recycle()
            dir.mkdirs()
            if (tmp.exists()) tmp.delete()
            var written = false
            FileOutputStream(tmp).use { out ->
                written = outputBitmap.compress(Bitmap.CompressFormat.JPEG, JPEG_QUALITY, out)
                out.flush()
            }
            outputBitmap.recycle()
            if (!written || tmp.length() <= 0L) {
                tmp.delete()
                return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
            }
            if (tmp.length() > MAX_STAGE_BYTES) {
                tmp.delete()
                return Result.failure(PanelPhotoException(PanelPhotoError.TOO_LARGE))
            }
            if (target.exists()) target.delete()
            if (!tmp.renameTo(target)) {
                tmp.delete()
                return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
            }
            return Result.success(target)
        } catch (_: OutOfMemoryError) {
            tmp.delete()
            return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
        } catch (_: Throwable) {
            tmp.delete()
            return Result.failure(PanelPhotoException(PanelPhotoError.FAILED))
        } finally {
            if (output != null && !output.isRecycled) output.recycle()
            if (oriented != null && !oriented.isRecycled) oriented.recycle()
            if (decoded != null && !decoded.isRecycled) decoded.recycle()
            if (sourceFile.exists()) sourceFile.delete()
        }
    }

    private fun orient(source: Bitmap, orientation: Int): Bitmap {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.setScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.setRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.setRotate(270f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(270f)
            else -> return source
        }
        return try {
            Bitmap.createBitmap(source, 0, 0, source.width, source.height, matrix, true)
        } catch (_: Throwable) {
            source
        }
    }

    /** 下采样缩略图（后台调用；失败返回 null，不崩）。 */
    fun decodeThumbnail(stageFile: File, maxPx: Int = 144): Bitmap? {
        return try {
            if (!stageFile.isFile) return null
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            FileInputStream(stageFile).use { BitmapFactory.decodeStream(it, null, bounds) }
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
            var sample = 1
            val longest = maxOf(bounds.outWidth, bounds.outHeight)
            while (longest / (sample * 2) >= maxPx) sample *= 2
            val opts = BitmapFactory.Options().apply { inSampleSize = sample }
            FileInputStream(stageFile).use { BitmapFactory.decodeStream(it, null, opts) }
        } catch (_: Throwable) {
            null
        }
    }

    fun deleteStageFile(file: File) {
        try {
            if (file.exists()) file.delete()
        } catch (_: Throwable) {
            // 清理失败不阻塞关闭流程
        }
    }

    fun deleteSessionDir(filesDir: File, token: String) {
        try {
            val dir = stageDir(filesDir, token)
            if (dir.exists()) dir.deleteRecursively()
        } catch (_: Throwable) {
            // 清理失败留给下次启动的过期清理
        }
    }

    /** 清理上次进程崩溃残留的 staging 与 cache 临时文件（mtime 超过 24h）。 */
    fun purgeStaleSessions(
        filesDir: File,
        cacheDir: File? = null,
        maxAgeMs: Long = MAX_AGE_MS,
        nowMs: Long = System.currentTimeMillis(),
    ) {
        try {
            val root = File(filesDir, STAGE_ROOT_DIR)
            root.listFiles()?.forEach { entry ->
                if (nowMs - entry.lastModified() >= maxAgeMs) {
                    entry.deleteRecursively()
                }
            }
        } catch (_: Throwable) {
            // 过期清理 best-effort
        }
        try {
            cacheDir?.listFiles()?.forEach { entry ->
                if (entry.name.startsWith("panel-photo-") && nowMs - entry.lastModified() >= maxAgeMs) {
                    entry.deleteRecursively()
                }
            }
        } catch (_: Throwable) {
            // 过期清理 best-effort
        }
    }
}
