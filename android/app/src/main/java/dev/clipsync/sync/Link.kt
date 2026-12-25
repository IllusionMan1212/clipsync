package dev.clipsync.sync

import dev.clipsync.Core
import java.io.File
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.SocketTimeoutException

/** This phone, as PCs see it. Files that arrive are kept in [inbox]. */
class Identity(val key: ByteArray, val name: String, val inbox: File)

/** One encrypted connection. Reading happens on the thread that calls [run]. */
class Connection(private val me: Identity, pc: Pc, secret: ByteArray, address: String) {
    private val socket = Socket()
    private var handle = 0L
    private var awaitingPong = false

    init {
        try {
            socket.connect(InetSocketAddress(address, pc.port), 3000)
            socket.tcpNoDelay = true
            socket.soTimeout = HANDSHAKE_TIMEOUT
            handle = Core.connect(me.key, pc.keyBytes, secret, me.name.toByteArray())
            if (handle == 0L) throw IOException("bad key")
            flush()
        } catch (e: IOException) {
            close()
            release()
            throw e
        }
    }

    /** Returns when the connection ends, for whatever reason. */
    fun run(onReady: (name: String) -> Unit, onCopied: (Copied) -> Unit) {
        val receiver = BatchReceiver(me.inbox)
        val buffer = ByteArray(64 * 1024)
        try {
            while (true) {
                val n = try {
                    socket.getInputStream().read(buffer)
                } catch (e: SocketTimeoutException) {
                    if (!probe()) return
                    continue
                }
                if (n < 0) return

                val events = mutableListOf<ByteArray>()
                val healthy = synchronized(this) {
                    val result = Core.feed(handle, buffer.copyOf(n))
                    flush()
                    while (true) events += Core.nextEvent(handle) ?: break
                    result == 0
                }
                for (event in events) when (event[0].toInt()) {
                    Core.EVENT_READY -> {
                        socket.soTimeout = IDLE_PROBE
                        onReady(synchronized(this) { String(Core.peerName(handle)) })
                    }
                    Core.EVENT_PONG -> synchronized(this) { awaitingPong = false }
                    Core.EVENT_CLIP -> onCopied(Clip.fromEvent(event))
                    Core.EVENT_FILES_BEGIN -> receiver.begin(event)
                    Core.EVENT_FILES_DATA -> receiver.data(event)
                    Core.EVENT_FILES_END -> receiver.end(event)?.let(onCopied)
                }
                if (!healthy) return
            }
        } catch (_: IOException) {
        } finally {
            receiver.abort()
            close()
            release()
        }
    }

    /**
     * Sends files in pieces, so that other traffic can pass in between. Stops
     * early if [wanted] turns false, which counts as sent.
     */
    fun send(batch: Batch, wanted: () -> Boolean): Boolean {
        if (!transmit { Core.filesBegin(handle, batch.manifest()) }) return false
        val buffer = ByteArray(256 * 1024)
        var complete = true
        try {
            for (file in batch.files) file.file.inputStream().use { input ->
                var left = file.size
                while (left > 0) {
                    val n = input.read(buffer, 0, minOf(left, buffer.size.toLong()).toInt())
                    if (n <= 0) throw IOException("${file.name} changed while it was sent")
                    if (!wanted()) throw IOException("replaced by a newer copy")
                    left -= n
                    if (!transmit { Core.filesData(handle, buffer.copyOf(n)) }) return false
                }
            }
        } catch (_: IOException) {
            complete = false
        }
        return transmit { Core.filesEnd(handle, complete) }
    }

    private fun transmit(encode: () -> Int): Boolean = synchronized(this) {
        if (handle == 0L) return false
        try {
            encode() == 0 && flush()
        } catch (_: IOException) {
            close()
            false
        }
    }

    fun send(clip: Clip): Boolean =
        transmit { Core.sendClip(handle, clip.sensitive, clip.mime.toByteArray(), clip.data) }

    /** Asks the PC for a sign of life. False if it still owes us the previous one. */
    fun probe(): Boolean = synchronized(this) {
        if (handle == 0L || awaitingPong) return false
        try {
            awaitingPong = true
            Core.ping(handle) == 0 && flush()
        } catch (_: IOException) {
            false
        }
    }

    val isAwaitingPong get() = synchronized(this) { awaitingPong }

    fun close() = try { socket.close() } catch (_: IOException) {}

    private fun flush(): Boolean {
        socket.getOutputStream().write(Core.output(handle))
        return true
    }

    private fun release() = synchronized(this) {
        if (handle != 0L) Core.destroy(handle)
        handle = 0L
    }

    private companion object {
        const val HANDSHAKE_TIMEOUT = 5_000
        const val IDLE_PROBE = 4 * 60_000
    }
}

/** Keeps one PC connected for as long as it is paired. */
class Link(
    private val me: Identity,
    pc: Pc,
    private val onReady: (Link) -> Unit,
    private val onCopied: (Link, Copied) -> Unit,
    private val onChange: (Link) -> Unit,
) {
    @Volatile var pc = pc; private set
    @Volatile var connected = false; private set
    @Volatile private var connection: Connection? = null
    @Volatile private var running = true
    private val alarm = Object()
    private var woken = false

    private val thread = Thread({ loop() }, "link-${pc.name}").apply { isDaemon = true; start() }

    fun send(copied: Copied, wanted: () -> Boolean): Boolean {
        val c = connection?.takeIf { connected } ?: return false
        return when (copied) {
            is Clip -> c.send(copied)
            is Batch -> c.send(copied, wanted)
        }
    }

    /**
     * Call when the odds of a connection improved, such as a new network or the
     * screen turning on. Retries now, or verifies a connection that looks alive.
     */
    fun nudge() {
        val current = connection
        if (current != null && connected) {
            Thread {
                current.probe()
                Thread.sleep(4000)
                if (current.isAwaitingPong) current.close()
            }.start()
        }
        synchronized(alarm) { woken = true; alarm.notifyAll() }
    }

    fun stop() {
        running = false
        connection?.close()
        synchronized(alarm) { woken = true; alarm.notifyAll() }
    }

    private fun loop() {
        var failures = 0
        while (running) {
            synchronized(alarm) { woken = false }
            if (attempt()) failures = 0 else failures++
            if (!running) return
            val pause = BACKOFF[failures.coerceAtMost(BACKOFF.size - 1)]
            synchronized(alarm) {
                if (!woken) alarm.wait(pause)
                if (woken) failures = 0
            }
        }
    }

    /** Connects and stays until the connection ends. True if it ever worked. */
    private fun attempt(): Boolean {
        for (address in Discovery.find(pc) + pc.addresses) {
            if (!running) return false
            val c = try { Connection(me, pc, ByteArray(16), address) } catch (_: IOException) { continue }
            connection = c
            if (!running) c.close()
            var worked = false
            c.run(onReady = { name ->
                worked = true
                pc = pc.copy(name = name, addresses = (listOf(address) + pc.addresses).distinct().take(4))
                connected = true
                onReady(this)
                onChange(this)
            }, onCopied = { onCopied(this, it) })
            connection = null
            if (worked) {
                connected = false
                onChange(this)
                return true
            }
        }
        return false
    }

    companion object {
        private val BACKOFF = longArrayOf(500, 2_000, 5_000, 15_000, 30_000, 60_000)

        /** Redeems an invitation. Returns the PC to remember, or null if none answered. */
        fun pair(me: Identity, invitation: Invitation): Pc? {
            var paired: Pc? = null
            for (address in (Discovery.find(invitation.pc) + invitation.pc.addresses).distinct()) {
                val c = try {
                    Connection(me, invitation.pc, invitation.secret, address)
                } catch (_: IOException) { continue }
                c.run(onReady = { name ->
                    val others = invitation.pc.addresses - address
                    paired = invitation.pc.copy(name = name, addresses = listOf(address) + others)
                    c.close()
                }, onCopied = {})
                if (paired != null) break
            }
            return paired
        }
    }
}

object Discovery {
    /** Broadcasts for a PC and returns the addresses that answered, usually one. */
    fun find(pc: Pc): List<String> = try {
        DatagramSocket().use { socket ->
            socket.broadcast = true
            socket.soTimeout = 600
            val probe = Core.discoveryPacket(pc.keyBytes, false)
            val expected = Core.discoveryPacket(pc.keyBytes, true)
            for (target in broadcastAddresses()) {
                try { socket.send(DatagramPacket(probe, probe.size, target, pc.port)) } catch (_: IOException) {}
            }
            val packet = DatagramPacket(ByteArray(64), 64)
            while (true) {
                socket.receive(packet)
                if (packet.data.copyOf(packet.length).contentEquals(expected)) break
            }
            listOf(packet.address.hostAddress!!)
        }
    } catch (_: IOException) {
        emptyList()
    }

    private fun broadcastAddresses(): List<InetAddress> =
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { it.interfaceAddresses }
            .mapNotNull { it.broadcast }
            .ifEmpty { listOf(InetAddress.getByName("255.255.255.255")) }
}
