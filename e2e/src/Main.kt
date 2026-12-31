import com.google.zxing.BinaryBitmap
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import dev.clipsync.Core
import dev.clipsync.sync.*
import java.io.File
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

// Args: the output of `clipsync pair`, the X display the daemon watches, and a scratch folder.
fun main(args: Array<String>) {
    val output = File(args[0]).readText()
    val display = args[1]

    val code = output.lines().first { it.startsWith("clipsync:") }
    check(scan(output) == code) { "the QR code doesn't decode to the printed code" }
    println("ok  QR code scans")

    val me = Identity(Core.generateKey()!!, "Test phone", File(args[2], "phone"))
    val stranger = Identity(Core.generateKey()!!, "Stranger", File(args[2], "stranger"))
    val invitation = Invitation.parse(code)!!
    check(Link.pair(stranger, Invitation(invitation.pc, ByteArray(16) { 7 })) == null)
    println("ok  a wrong pairing secret is refused")
    val pc = Link.pair(me, invitation) ?: error("pairing failed")
    println("ok  paired with ${pc.name}")
    check(Link.pair(stranger, invitation) == null)
    println("ok  the pairing code works only once")

    val arrived = LinkedBlockingQueue<Copied>()
    val up = LinkedBlockingQueue<Unit>()
    val hub = Hub(me, { arrived.put(it) }, { up.put(Unit) })
    hub.setPcs(listOf(pc))
    checkNotNull(up.poll(10, TimeUnit.SECONDS)) { "no connection" }

    val hello = "héllo from the phone 👋\nsecond line"
    hub.copied(Clip.text(hello))
    waitFor("phone to PC text") { paste(display, "UTF8_STRING").contentEquals(hello.toByteArray()) }
    check(paste(display, "STRING").isEmpty()) { "UTF-8 went out as Latin-1" }
    val long = "plain text ".repeat(100_000)
    hub.copied(Clip.text(long))
    waitFor("phone to PC text for a program that only reads Latin-1, 1 MB") {
        paste(display, "STRING").contentEquals(long.toByteArray())
    }

    copy(display, "from the PC", null)
    check((arrived.poll(5, TimeUnit.SECONDS) as? Clip)?.data?.decodeToString() == "from the PC")
    println("ok  PC to phone text")

    val image = ByteArray(3_000_000).also { java.util.Random(1).nextBytes(it) }
    hub.copied(Clip("image/png", image))
    waitFor("phone to PC image, 3 MB") { paste(display, "image/png").contentEquals(image) }

    waitFor("the same image as a file for Thunar") { pastedFiles(display).singleOrNull()?.readBytes().contentEquals(image) }

    // What sharing a photo sends: the original, plus a PNG version for editors.
    val photo = File(args[2], "photo").apply { writeBytes(image.copyOf(2_000_000)) }
    val png = File(args[2], "png").apply { writeBytes(image.copyOf(400_000)) }
    hub.copied(Batch(listOf(BatchFile("../härd name%.jpg", photo), BatchFile("image.png", png, rendition = true))))
    waitFor("shared photo pastes as a file") {
        pastedFiles(display).singleOrNull()?.takeIf { it.name == "_härd name%.jpg" }?.readBytes().contentEquals(photo.readBytes())
    }
    check(paste(display, "image/png").contentEquals(png.readBytes()))
    println("ok  shared photo pastes as an image")

    val folder = File(args[2], "pc files").apply { mkdirs() }
    val big = File(folder, "big ü.bin").apply { writeBytes(ByteArray(20_000_000).also { java.util.Random(2).nextBytes(it) }) }
    val empty = File(folder, "empty.txt").apply { writeText("") }
    val uris = listOf(big, empty).joinToString("\n") { it.toURI().toASCIIString().replace("file:/", "file:///") }
    copy(display, "copy\n$uris", "x-special/gnome-copied-files")
    val batch = arrived.poll(10, TimeUnit.SECONDS) as Batch
    check(batch.files.map { it.name } == listOf(big.name, empty.name))
    check(batch.files[0].file.readBytes().contentEquals(big.readBytes()) && batch.files[1].size == 0L)
    println("ok  PC to phone files, 20 MB")
    copy(display, "cut\n$uris", "x-special/gnome-copied-files")

    check(arrived.poll(1, TimeUnit.SECONDS) == null)
    println("ok  nothing echoes back, and files being moved stay put")
    hub.stop()
    System.exit(0)
}

fun waitFor(what: String, test: () -> Boolean) {
    val end = System.nanoTime() + 5_000_000_000
    while (!test()) {
        check(System.nanoTime() < end) { "$what failed" }
        Thread.sleep(50)
    }
    println("ok  $what")
}

fun xclip(display: String, vararg args: String) =
    ProcessBuilder("xclip", "-display", display, "-selection", "clipboard", *args)
        .redirectError(ProcessBuilder.Redirect.DISCARD)

fun paste(display: String, type: String): ByteArray =
    xclip(display, "-o", "-t", type).start().inputStream.readBytes()

/** Reads the clipboard the way Thunar does. */
fun pastedFiles(display: String): List<File> =
    paste(display, "x-special/gnome-copied-files").decodeToString().lines()
        .filter { it.startsWith("file://") }.map { File(java.net.URI(it)) }

fun copy(display: String, text: String, type: String?) {
    val p = xclip(display, *(if (type != null) arrayOf("-t", type) else emptyArray()))
        .redirectOutput(ProcessBuilder.Redirect.DISCARD).start()
    p.outputStream.use { it.write(text.toByteArray()) }
    p.waitFor()
}

/** Decodes the half-block QR code from the terminal output, as a camera would. */
fun scan(output: String): String {
    val rows = output.lines().filter { it.startsWith("\u001b[30;107m") }
        .map { it.removePrefix("\u001b[30;107m").removeSuffix("\u001b[0m") }
    val scale = 4
    val pad = 4
    val w = (rows[0].length + 2 * pad) * scale
    val h = (rows.size * 2 + 2 * pad) * scale
    val pixels = IntArray(w * h) { i ->
        val x = i % w / scale - pad
        val y = i / w / scale - pad
        val c = if (y < 0) ' ' else rows.getOrNull(y / 2)?.getOrNull(x) ?: ' '
        val dark = c == '█' || c == (if (y % 2 == 0) '▀' else '▄')
        if (dark) 0xff000000.toInt() else -1
    }
    return QRCodeReader().decode(BinaryBitmap(HybridBinarizer(RGBLuminanceSource(w, h, pixels)))).text
}
