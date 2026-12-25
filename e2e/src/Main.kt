import com.google.zxing.BinaryBitmap
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import dev.clipsync.Core
import dev.clipsync.sync.*
import java.io.File
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

// Args: the output of `clipsync pair`, and the X display the daemon watches.
fun main(args: Array<String>) {
    val output = File(args[0]).readText()
    val display = args[1]

    val code = output.lines().first { it.startsWith("clipsync:") }
    check(scan(output) == code) { "the QR code doesn't decode to the printed code" }
    println("ok  QR code scans")

    val me = Identity(Core.generateKey()!!, "Test phone")
    val stranger = Identity(Core.generateKey()!!, "Stranger")
    val invitation = Invitation.parse(code)!!
    check(Link.pair(stranger, Invitation(invitation.pc, ByteArray(16) { 7 })) == null)
    println("ok  a wrong pairing secret is refused")
    val pc = Link.pair(me, invitation) ?: error("pairing failed")
    println("ok  paired with ${pc.name}")
    check(Link.pair(stranger, invitation) == null)
    println("ok  the pairing code works only once")

    val arrived = LinkedBlockingQueue<Clip>()
    val up = LinkedBlockingQueue<Unit>()
    val hub = Hub(me, { arrived.put(it) }, { up.put(Unit) })
    hub.setPcs(listOf(pc))
    checkNotNull(up.poll(10, TimeUnit.SECONDS)) { "no connection" }

    val hello = "héllo from the phone 👋\nsecond line"
    hub.copied(Clip.text(hello))
    waitFor("phone to PC text") { paste(display, "UTF8_STRING").contentEquals(hello.toByteArray()) }

    copy(display, "from the PC", null)
    check(arrived.poll(5, TimeUnit.SECONDS)?.data?.decodeToString() == "from the PC")
    println("ok  PC to phone text")

    val image = ByteArray(3_000_000).also { java.util.Random(1).nextBytes(it) }
    hub.copied(Clip("image/png", image))
    waitFor("phone to PC image, 3 MB") { paste(display, "image/png").contentEquals(image) }

    check(arrived.poll(1, TimeUnit.SECONDS) == null)
    println("ok  nothing echoes back")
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
