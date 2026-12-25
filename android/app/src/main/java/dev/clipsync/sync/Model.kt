package dev.clipsync.sync

import dev.clipsync.Core
import java.net.InetAddress
import java.security.MessageDigest

const val MAX_CLIP = 16 * 1024 * 1024

/** Something that was copied: a [Clip] or a [Batch] of files. */
sealed interface Copied {
    /** Equal for equal contents, so that nothing is sent in circles. */
    val digest: String
}

class Clip(val mime: String, val data: ByteArray, val sensitive: Boolean = false) : Copied {
    override val digest: String by lazy {
        MessageDigest.getInstance("SHA-256").run {
            update(mime.toByteArray())
            digest(data).joinToString("") { "%02x".format(it) }
        }
    }

    companion object {
        fun text(text: String, sensitive: Boolean = false) = Clip("text/plain", text.toByteArray(), sensitive)

        /** Parses a clip event from [Core.nextEvent]. */
        fun fromEvent(e: ByteArray): Clip {
            val data = 3 + (e[2].toInt() and 0xff)
            return Clip(String(e, 3, data - 3), e.copyOfRange(data, e.size), e[1].toInt() != 0)
        }
    }
}

/** A paired PC. [addresses] are only hints for when discovery finds nothing. */
data class Pc(val key: String, val name: String, val port: Int, val addresses: List<String>) {
    val keyBytes: ByteArray get() = key.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
}

/** The contents of a pairing QR code. */
class Invitation(val pc: Pc, val secret: ByteArray) {
    companion object {
        fun parse(code: String): Invitation? {
            val raw = Core.decodePairing(code.toByteArray()) ?: return null
            val addresses = (50 until raw.size step 4).map {
                InetAddress.getByAddress(raw.copyOfRange(it, it + 4)).hostAddress!!
            }
            val port = (raw[48].toInt() and 0xff shl 8) or (raw[49].toInt() and 0xff)
            val key = raw.take(32).joinToString("") { "%02x".format(it) }
            return Invitation(Pc(key, "PC", port, addresses), raw.copyOfRange(32, 48))
        }
    }
}
