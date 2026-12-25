package dev.clipsync.sync

import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

/**
 * A file on this device that is part of a [Batch]. A [rendition] is a PNG version
 * of the batch's one picture, for pasting into editors, and not a file of its own.
 */
class BatchFile(val name: String, val file: File, val rendition: Boolean = false) {
    val size: Long = file.length()
}

/** Files that were copied together. */
class Batch(val files: List<BatchFile>) : Copied {
    val visible get() = files.filter { !it.rendition }

    override val digest: String by lazy {
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        for (f in visible) {
            hash.update("${f.name}/${f.size}/".toByteArray())
            f.file.inputStream().use { input ->
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    hash.update(buffer, 0, n)
                }
            }
        }
        hash.digest().joinToString("") { "%02x".format(it) }
    }

    /** See core/files.odin for the format. */
    fun manifest(): ByteArray = ByteArrayOutputStream().also { bytes ->
        val out = DataOutputStream(bytes)
        out.writeShort(files.size)
        for (f in files) {
            var name = f.name
            while (name.toByteArray().size > 200) name = name.drop(1) // Keeps the extension.
            out.writeByte(if (f.rendition) 1 else 0)
            out.writeLong(f.size)
            out.writeByte(name.toByteArray().size)
            out.write(name.toByteArray())
        }
    }.toByteArray()
}

/**
 * Makes a new folder for a batch. The clipboard and notifications refer to
 * recent batches, so only older ones are deleted.
 */
@Synchronized
fun newBatchFolder(inbox: File): File {
    val old = inbox.listFiles()?.sortedBy { it.name } ?: emptyList()
    old.dropLast(3).forEach { it.deleteRecursively() }
    return File(inbox, System.currentTimeMillis().toString() + "-" + System.nanoTime()).apply { mkdirs() }
}

/** Writes an incoming batch to disk as its events come in. */
class BatchReceiver(private val inbox: File) {
    private class Expected(val name: String, val size: Long, val rendition: Boolean)

    private var folder: File? = null
    private var expected = emptyList<Expected>()
    private val done = mutableListOf<BatchFile>()
    private var output: OutputStream? = null
    private var left = 0L
    private var failed = false

    fun begin(event: ByteArray) {
        abort()
        val input = DataInputStream(event.inputStream().apply { skip(1) } as InputStream)
        expected = List(input.readUnsignedShort()) {
            val rendition = input.readByte().toInt() != 0
            val size = input.readLong()
            Expected(String(ByteArray(input.readUnsignedByte()).also(input::readFully)), size, rendition)
        }
        folder = newBatchFolder(inbox)
        attempt { openNext() }
    }

    fun data(event: ByteArray) = attempt {
        var at = 1
        while (at < event.size) {
            val out = output ?: throw IOException("more data than announced")
            val n = minOf(left, (event.size - at).toLong()).toInt()
            out.write(event, at, n)
            at += n
            left -= n
            if (left == 0L) { finishFile(); openNext() }
        }
    }

    fun end(event: ByteArray): Batch? {
        if (event[1].toInt() == 0 || failed || done.size != expected.size || done.isEmpty()) {
            abort()
            return null
        }
        return Batch(done.toList()).also { reset() }
    }

    fun abort() {
        try { output?.close() } catch (_: IOException) {}
        folder?.deleteRecursively()
        reset()
    }

    /** A full disk loses this batch, but not the connection. */
    private fun attempt(step: () -> Unit) {
        if (failed || folder == null) return
        try { step() } catch (_: IOException) { failed = true }
    }

    private fun path(f: Expected): File =
        if (f.rendition) File(folder, ".rendition/${f.name}").apply { parentFile!!.mkdirs() } else File(folder, f.name)

    private fun openNext() {
        while (done.size < expected.size) {
            val next = expected[done.size]
            output = path(next).outputStream()
            left = next.size
            if (left > 0) return
            finishFile()
        }
    }

    private fun finishFile() {
        output?.close()
        output = null
        val f = expected[done.size]
        done += BatchFile(f.name, path(f), f.rendition)
    }

    private fun reset() {
        folder = null
        expected = emptyList()
        done.clear()
        output = null
        left = 0
        failed = false
    }
}
