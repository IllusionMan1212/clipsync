package dev.clipsync

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.BitmapFactory
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.util.Log
import androidx.core.content.FileProvider
import dev.clipsync.sync.Clip
import dev.clipsync.sync.MAX_CLIP
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

class PhoneClipboard(private val app: App) {
    private val manager = app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    private val worker = Executors.newSingleThreadExecutor()

    /**
     * Sends what the clipboard holds now. Must be called while a window of ours
     * has focus, otherwise Android pretends that the clipboard is empty.
     * [force] sends it even if the PCs should already have it.
     */
    fun sendCurrent(force: Boolean = false): Boolean {
        val data = try { manager.primaryClip } catch (e: RuntimeException) { null } ?: return false
        if (data.itemCount == 0) return false
        val sensitive = data.description.extras?.getBoolean(SENSITIVE) == true
        if (sensitive && app.skipSecrets && !force) return false
        return send(data.getItemAt(0).text, data.getItemAt(0).uri, sensitive, force)
    }

    /** Sends [text], or the image at [uri] if there is no text. */
    fun send(text: CharSequence?, uri: Uri?, sensitive: Boolean, force: Boolean): Boolean {
        if (!text.isNullOrEmpty()) {
            app.hub.copied(Clip.text(text.toString(), sensitive), force)
            return true
        }
        if (uri == null || app.contentResolver.getType(uri)?.startsWith("image/") != true) return false
        worker.execute { readImage(uri)?.let { app.hub.copied(Clip("image/png", it, sensitive), force) } }
        return true
    }

    private fun readImage(uri: Uri): ByteArray? = try {
        val bytes = app.contentResolver.openInputStream(uri)?.use { it.readBytes() }
        when {
            bytes == null -> null
            app.contentResolver.getType(uri) == "image/png" -> bytes
            // PNG is what Linux apps reliably accept from the clipboard.
            else -> BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let { bitmap ->
                ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
            }
        }?.takeIf { it.size <= MAX_CLIP }
    } catch (e: Exception) {
        Log.w("ClipSync", "Can't read the copied image", e)
        null
    }

    /** Puts a PC's copy on the phone's clipboard, which Android allows from the background. */
    fun write(clip: Clip) {
        val data = when (clip.mime) {
            "text/plain" -> ClipData.newPlainText("ClipSync", clip.data.decodeToString())
            "image/png" -> {
                val dir = File(app.cacheDir, "clips").apply { mkdirs() }
                dir.listFiles()?.forEach { it.delete() }
                val file = File(dir, "${clip.digest.take(16)}.png").apply { writeBytes(clip.data) }
                ClipData.newUri(app.contentResolver, "ClipSync", FileProvider.getUriForFile(app, "${app.packageName}.clips", file))
            }
            else -> return
        }
        if (clip.sensitive) data.description.extras = PersistableBundle().apply { putBoolean(SENSITIVE, true) }
        try {
            manager.setPrimaryClip(data)
        } catch (e: RuntimeException) { // Very long text exceeds what a system call can carry.
            Log.w("ClipSync", "Can't set the clipboard", e)
        }
    }

    private companion object {
        // The constant is public since Android 13, and earlier versions ignore it.
        val SENSITIVE = if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else "android.content.extra.IS_SENSITIVE"
    }
}
