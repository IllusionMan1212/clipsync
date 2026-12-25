package dev.clipsync

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.provider.OpenableColumns
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import dev.clipsync.sync.Batch
import dev.clipsync.sync.BatchFile
import dev.clipsync.sync.Clip
import dev.clipsync.sync.Copied
import dev.clipsync.sync.MAX_CLIP
import dev.clipsync.sync.newBatchFolder
import java.io.File
import java.util.concurrent.Executors

class PhoneClipboard(private val app: App) {
    private val manager = app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    private val worker = Executors.newSingleThreadExecutor()
    private val authority = "${app.packageName}.clips"

    /**
     * Sends what the clipboard holds now. Must be called while a window of ours
     * has focus, otherwise Android pretends that the clipboard is empty.
     * [force] sends it even if the PCs should already have it. [onDone] gets
     * whether there was anything to send, on any thread.
     */
    fun sendCurrent(force: Boolean = false, onDone: (Boolean) -> Unit = {}) {
        val data = try { manager.primaryClip } catch (e: RuntimeException) { null }
        val sensitive = data?.description?.extras?.getBoolean(SENSITIVE) == true
        if (data == null || data.itemCount == 0 || sensitive && app.skipSecrets && !force) return onDone(false)
        val items = (0 until data.itemCount).map { data.getItemAt(it) }
        send(items[0].text, items.mapNotNull { it.uri }, sensitive, force, keep = false, onDone)
    }

    /**
     * Sends [text], or what [uris] point to if there is no text. With [keep] it
     * also becomes the phone's own clipboard, as a copy would.
     */
    fun send(text: CharSequence?, uris: List<Uri>, sensitive: Boolean, force: Boolean, keep: Boolean, onDone: (Boolean) -> Unit) {
        if (!text.isNullOrEmpty()) {
            val clip = Clip.text(text.toString(), sensitive)
            app.hub.copied(clip, force)
            if (keep) write(clip)
            return onDone(true)
        }
        // Only "content" addresses: a "file" one could trick us into sharing our own files.
        // Without [force], what a PC put on the clipboard isn't sent back.
        val foreign = uris.filter { it.scheme == "content" && (force || it.authority != authority) }
        if (foreign.isEmpty()) return onDone(false)
        worker.execute {
            val copied = try {
                read(foreign, sensitive)
            } catch (e: Exception) { // Other apps' providers can throw anything.
                Log.w("ClipSync", "Can't read what was copied", e)
                null
            }
            if (copied != null) {
                app.hub.copied(copied, force)
                if (keep) write(copied)
            }
            onDone(copied != null)
        }
    }

    private fun read(uris: List<Uri>, sensitive: Boolean): Copied? {
        val folder = newBatchFolder(File(app.cacheDir, "sent"))
        val files = uris.mapIndexed { i, uri ->
            val name = nameOf(uri)
            // Apps that paste it tell the type by the extension.
            val file = File(folder, "$i/${name.replace('/', '_').takeLast(80)}").apply { parentFile!!.mkdirs() }
            app.contentResolver.openInputStream(uri)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
            BatchFile(name, file)
        }
        val only = files.singleOrNull() ?: return Batch(files)
        val type = app.contentResolver.getType(uris[0]) ?: ""
        if (type == "image/png" && only.size <= MAX_CLIP) return Clip("image/png", only.file.readBytes(), sensitive)
        if (!type.startsWith("image/")) return Batch(files)
        return Batch(files + listOfNotNull(render(only.file, File(folder, "rendition"))))
    }

    /** Linux editors reliably paste only PNG, and it needn't be larger than a screen can show. */
    private fun render(image: File, png: File): BatchFile? = try {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(image)) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val scale = 2560f / maxOf(info.size.width, info.size.height)
            if (scale < 1) decoder.setTargetSize(
                (info.size.width * scale).toInt().coerceAtLeast(1), (info.size.height * scale).toInt().coerceAtLeast(1))
        }
        png.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        BatchFile("image.png", png, rendition = true)
    } catch (e: Exception) { // Not a format that Android knows. The file itself still goes.
        null
    }

    private fun nameOf(uri: Uri): String {
        val name = app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }
        val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(app.contentResolver.getType(uri))
        return when {
            name.isNullOrBlank() -> "From phone" + if (extension != null) ".$extension" else ""
            '.' !in name && extension != null -> "$name.$extension"
            else -> name
        }
    }

    /** Takes over a PC's copy. */
    fun receive(copied: Copied) {
        write(copied)
        if (copied is Batch) copied.visible.map { it.file }.ifEmpty { null }?.let { ReceivedFiles.announce(app, it) }
    }

    /** Sets the phone's clipboard, which Android allows from the background. */
    private fun write(copied: Copied) {
        val data = when (copied) {
            is Clip -> clipData(copied) ?: return
            is Batch -> {
                val files = copied.visible.map { it.file }
                if (files.isEmpty()) return
                ClipData.newUri(app.contentResolver, "ClipSync", uriOf(files[0])).apply {
                    files.drop(1).forEach { addItem(app.contentResolver, ClipData.Item(uriOf(it))) }
                }
            }
        }
        try {
            manager.setPrimaryClip(data)
        } catch (e: RuntimeException) { // Very long text exceeds what a system call can carry.
            Log.w("ClipSync", "Can't set the clipboard", e)
        }
    }

    fun uriOf(file: File): Uri = FileProvider.getUriForFile(app, authority, file)

    private fun clipData(clip: Clip): ClipData? {
        val data = when (clip.mime) {
            "text/plain" -> ClipData.newPlainText("ClipSync", clip.data.decodeToString())
            "image/png" -> {
                val dir = File(app.cacheDir, "clips").apply { mkdirs() }
                dir.listFiles()?.forEach { it.delete() }
                val file = File(dir, "${clip.digest.take(16)}.png").apply { writeBytes(clip.data) }
                ClipData.newUri(app.contentResolver, "ClipSync", uriOf(file))
            }
            else -> return null
        }
        if (clip.sensitive) data.description.extras = PersistableBundle().apply { putBoolean(SENSITIVE, true) }
        return data
    }

    private companion object {
        // The constant is public since Android 13, and earlier versions ignore it.
        val SENSITIVE = if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else "android.content.extra.IS_SENSITIVE"
    }
}
