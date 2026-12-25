package dev.clipsync

/** The Odin core, see jni/jni.odin. A handle must only be used by one thread at a time. */
object Core {
    init { System.loadLibrary("clipsync") }

    const val EVENT_READY = 1
    const val EVENT_PONG = 2
    const val EVENT_CLIP = 3
    const val EVENT_FILES_BEGIN = 4
    const val EVENT_FILES_DATA = 5
    const val EVENT_FILES_END = 6

    external fun generateKey(): ByteArray?
    external fun decodePairing(text: ByteArray): ByteArray?
    external fun discoveryPacket(pc: ByteArray, reply: Boolean): ByteArray

    external fun connect(key: ByteArray, peer: ByteArray, secret: ByteArray, name: ByteArray): Long
    external fun destroy(handle: Long)
    external fun feed(handle: Long, bytes: ByteArray): Int
    external fun ping(handle: Long): Int
    external fun sendClip(handle: Long, sensitive: Boolean, mime: ByteArray, data: ByteArray): Int
    external fun filesBegin(handle: Long, manifest: ByteArray): Int
    external fun filesData(handle: Long, data: ByteArray): Int
    external fun filesEnd(handle: Long, complete: Boolean): Int
    external fun output(handle: Long): ByteArray
    external fun peerName(handle: Long): ByteArray
    external fun nextEvent(handle: Long): ByteArray?
}
