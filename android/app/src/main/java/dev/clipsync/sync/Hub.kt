package dev.clipsync.sync

import java.util.concurrent.Executors

/**
 * Connects the phone's clipboard with every paired PC. Because all PCs are
 * linked to the phone, a copy on one PC also reaches the others through here.
 */
class Hub(
    private val me: Identity,
    private val applyToPhone: (Copied) -> Unit,
    private val onChange: () -> Unit,
) {
    private val worker = Executors.newSingleThreadExecutor()
    private val links = LinkedHashMap<String, Link>()

    // Digest of the newest copy, which may still wait for the worker. A long
    // transfer of anything else stops when it sees that.
    @Volatile private var latest = ""

    // What every clipboard should hold now. Only touched on the worker.
    private var current: String? = null

    // The phone's latest copy, kept briefly for PCs that were just reconnecting.
    private var recent: Copied? = null
    private var recentAt = 0L
    private val delivered = mutableSetOf<String>()

    val pcs: List<Link> get() = synchronized(links) { links.values.toList() }

    fun setPcs(pcs: List<Pc>) = synchronized(links) {
        val wanted = pcs.associateBy { it.key }
        links.keys.filter { it !in wanted }.forEach { links.remove(it)!!.stop() }
        for (pc in pcs) links.getOrPut(pc.key) {
            Link(me, pc, onReady = ::catchUp, onCopied = ::received, onChange = { onChange() })
        }
    }

    fun nudge() = pcs.forEach { it.nudge() }

    fun stop() {
        setPcs(emptyList())
        worker.shutdown()
    }

    /** Offers what the phone's clipboard holds. Does nothing if it isn't new. */
    fun copied(copied: Copied, force: Boolean = false) {
        if (copied is Clip && copied.data.size > MAX_CLIP) return
        latest = copied.digest
        worker.execute {
            if (copied.digest == current && !force) return@execute
            current = copied.digest
            recent = copied
            recentAt = System.nanoTime()
            delivered.clear()
            for (link in pcs) if (send(link, copied)) delivered += link.pc.key
        }
    }

    private fun received(from: Link, copied: Copied) {
        latest = copied.digest
        worker.execute {
            if (copied.digest == current) return@execute
            current = copied.digest
            recent = null
            applyToPhone(copied)
            for (link in pcs) if (link !== from) send(link, copied)
        }
    }

    private fun catchUp(link: Link) = worker.execute {
        val copied = recent ?: return@execute
        if (System.nanoTime() - recentAt > 120_000_000_000L) recent = null
        else if (link.pc.key !in delivered && send(link, copied)) delivered += link.pc.key
    }

    private fun send(link: Link, copied: Copied) = link.send(copied) { latest == copied.digest }
}
