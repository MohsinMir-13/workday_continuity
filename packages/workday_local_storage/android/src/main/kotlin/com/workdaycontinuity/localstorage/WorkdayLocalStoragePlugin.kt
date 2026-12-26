package com.workdaycontinuity.localstorage

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

/**
 * Data backup is disabled by the plugin's manifest merge (allowBackup=false).
 * At runtime the plugin renders PDF pages to PNG with the system PdfRenderer.
 */
class WorkdayLocalStoragePlugin : FlutterPlugin {
    private var channel: MethodChannel? = null
    private var pdf: PdfPages? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val pages = PdfPages(binding.applicationContext)
        pdf = pages
        channel = MethodChannel(binding.binaryMessenger, "workday_continuity/pdf").also {
            it.setMethodCallHandler(pages::handle)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        pdf?.closeAll()
        pdf = null
    }
}

/**
 * PdfRenderer only reads from a seekable file, so the bytes are written to the
 * app's private no-backup directory and the file is deleted as soon as it is
 * opened; the open descriptor keeps it readable. Pages are only drawn as
 * bitmaps: no scripts, links or forms run. One background thread does all work.
 */
private class PdfPages(private val context: Context) {
    companion object {
        const val MAX_BYTES = 20 * 1024 * 1024
        const val MAX_PAGES = 500
        const val MAX_WIDTH_PX = 2400
        const val MAX_OPEN = 4
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val documents = LinkedHashMap<Int, PdfRenderer>()
    private var nextHandle = 1

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        worker.execute {
            try {
                val reply: Any? = when (call.method) {
                    "open" -> open(call.argument<ByteArray>("bytes"))
                    "render" -> render(
                        call.argument<Int>("handle"),
                        call.argument<Int>("page"),
                        call.argument<Int>("width"),
                    )
                    "close" -> {
                        call.argument<Int>("handle")?.let { documents.remove(it)?.close() }
                        null
                    }
                    else -> {
                        main.post { result.notImplemented() }
                        return@execute
                    }
                }
                main.post { result.success(reply) }
            } catch (e: PdfFailure) {
                main.post { result.error(e.code, e.message, null) }
            } catch (e: SecurityException) {
                main.post { result.error("LOCKED", "This PDF is protected by a password.", null) }
            } catch (e: Exception) {
                main.post { result.error("INVALID_PDF", "This file is not a readable PDF.", null) }
            }
        }
    }

    private class PdfFailure(val code: String, message: String) : Exception(message)

    private fun open(bytes: ByteArray?): Map<String, Any> {
        if (bytes == null) throw PdfFailure("INVALID_ARGUMENT", "PDF bytes are required.")
        if (bytes.size > MAX_BYTES) throw PdfFailure("TOO_LARGE", "This PDF is too large to preview.")
        val file = File.createTempFile("preview", ".pdf", context.noBackupFilesDir)
        val descriptor: ParcelFileDescriptor
        try {
            file.writeBytes(bytes)
            descriptor = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        } finally {
            file.delete()
        }
        val renderer = try {
            PdfRenderer(descriptor)
        } catch (e: Exception) {
            descriptor.close()
            throw e
        }
        if (documents.size >= MAX_OPEN) {
            val oldest = documents.keys.first()
            documents.remove(oldest)?.close()
        }
        val handle = nextHandle++
        documents[handle] = renderer
        val count = minOf(renderer.pageCount, MAX_PAGES)
        val sizes = ArrayList<Double>(count * 2)
        for (i in 0 until count) {
            renderer.openPage(i).use { page ->
                sizes.add(maxOf(page.width, 1).toDouble())
                sizes.add(maxOf(page.height, 1).toDouble())
            }
        }
        return mapOf("handle" to handle, "pageCount" to renderer.pageCount, "sizes" to sizes)
    }

    private fun render(handle: Int?, index: Int?, requested: Int?): ByteArray {
        val renderer = handle?.let { documents[it] }
            ?: throw PdfFailure("INVALID_ARGUMENT", "Unknown document.")
        if (index == null || index < 0 || index >= minOf(renderer.pageCount, MAX_PAGES)) {
            throw PdfFailure("INVALID_ARGUMENT", "Unknown page.")
        }
        renderer.openPage(index).use { page ->
            val width = (requested ?: 800).coerceIn(64, MAX_WIDTH_PX)
            val height = (width.toLong() * page.height / maxOf(page.width, 1))
                .coerceIn(1, MAX_WIDTH_PX * 3L).toInt()
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            try {
                bitmap.eraseColor(Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                val out = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                return out.toByteArray()
            } finally {
                bitmap.recycle()
            }
        }
    }

    fun closeAll() {
        worker.execute {
            documents.values.forEach { it.close() }
            documents.clear()
        }
        worker.shutdown()
    }
}
