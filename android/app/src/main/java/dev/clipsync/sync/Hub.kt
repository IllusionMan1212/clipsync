package dev.clipsync.sync

import java.util.concurrent.Executors

/**
 * Connects the phone's clipboard with every paired PC. Because all PCs are
 * linked to the phone, a copy on one PC also reaches the others through here.
 */
class Hub(
    private val me: Identity,
    private val applyToPhone: (Clip) -> Unit,
    private val onChange: () -> Unit,
) {
    private val worker = Executors.newSingleThreadExecutor()
    private val links = LinkedHashMap<String, Link>()

    // What every clipboard should hold now. Only touched on the worker.
    private var current: String? = null

    // The phone's latest copy, kept briefly for PCs that were just reconnecting.
    private var recent: Clip? = null
    private var recentAt = 0L
    private val delivered = mutableSetOf<String>()

    val pcs: List<Link> get() = synchronized(links) { links.values.toList() }

    fun setPcs(pcs: List<Pc>) = synchronized(links) {
        val wanted = pcs.associateBy { it.key }
        links.keys.filter { it !in wanted }.forEach { links.remove(it)!!.stop() }
        for (pc in pcs) links.getOrPut(pc.key) {
            Link(me, pc, onReady = ::catchUp, onClip = ::received, onChange = { onChange() })
        }
    }

    fun nudge() = pcs.forEach { it.nudge() }

    fun stop() {
        setPcs(emptyList())
        worker.shutdown()
    }

    /** Offers what the phone's clipboard holds. Does nothing if it isn't new. */
    fun copied(clip: Clip, force: Boolean = false) = worker.execute {
        if (clip.data.size > MAX_CLIP || clip.digest == current && !force) return@execute
        current = clip.digest
        recent = clip
        recentAt = System.nanoTime()
        delivered.clear()
        for (link in pcs) if (link.send(clip)) delivered += link.pc.key
    }

    private fun received(from: Link, clip: Clip) = worker.execute {
        if (clip.digest == current) return@execute
        current = clip.digest
        recent = null
        applyToPhone(clip)
        for (link in pcs) if (link !== from) link.send(clip)
    }

    private fun catchUp(link: Link) = worker.execute {
        val clip = recent ?: return@execute
        if (System.nanoTime() - recentAt > 120_000_000_000L) recent = null
        else if (link.pc.key !in delivered && link.send(clip)) delivered += link.pc.key
    }
}
