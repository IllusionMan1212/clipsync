package dev.clipsync

import android.app.Application
import android.os.Build
import android.provider.Settings
import dev.clipsync.sync.Hub
import dev.clipsync.sync.Identity
import dev.clipsync.sync.Pc
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.CopyOnWriteArraySet

/** Owns what outlives any one screen or service: identity, paired PCs, and the hub. */
class App : Application() {
    private val prefs by lazy { getSharedPreferences("clipsync", MODE_PRIVATE) }

    /** Called on any thread when a PC connects or disconnects. */
    val listeners = CopyOnWriteArraySet<() -> Unit>()

    lateinit var me: Identity private set
    lateinit var hub: Hub private set
    lateinit var clipboard: PhoneClipboard private set

    override fun onCreate() {
        super.onCreate()
        me = Identity(loadKey(), Settings.Global.getString(contentResolver, "device_name") ?: Build.MODEL,
            File(cacheDir, "received"))
        clipboard = PhoneClipboard(this)
        hub = Hub(me, clipboard::receive) {
            // Links learn better names and addresses as they connect.
            val known = hub.pcs.associate { it.pc.key to it.pc }
            synchronized(this) { save(load().map { known[it.key] ?: it }) }
            listeners.forEach { it() }
        }
        hub.setPcs(load())
        SyncService.update(this)
    }

    var skipSecrets: Boolean
        get() = prefs.getBoolean("skip_secrets", false)
        set(value) = prefs.edit().putBoolean("skip_secrets", value).apply()

    @Synchronized
    fun addPc(pc: Pc) = replacePcs(load().filter { it.key != pc.key } + pc)

    @Synchronized
    fun removePc(key: String) = replacePcs(load().filter { it.key != key })

    private fun replacePcs(pcs: List<Pc>) {
        save(pcs)
        hub.setPcs(pcs)
        SyncService.update(this)
        listeners.forEach { it() }
    }

    private fun loadKey(): ByteArray {
        prefs.getString("key", null)?.let { return Pc(it, "", 0, emptyList()).keyBytes }
        val key = checkNotNull(Core.generateKey())
        prefs.edit().putString("key", key.joinToString("") { "%02x".format(it) }).commit()
        return key
    }

    private fun load(): List<Pc> {
        val array = JSONArray(prefs.getString("pcs", "[]"))
        return (0 until array.length()).map { i ->
            val o = array.getJSONObject(i)
            val addresses = o.getJSONArray("addresses")
            Pc(o.getString("key"), o.getString("name"), o.getInt("port"),
                (0 until addresses.length()).map { addresses.getString(it) })
        }
    }

    private fun save(pcs: List<Pc>) {
        val array = JSONArray(pcs.map {
            JSONObject().put("key", it.key).put("name", it.name).put("port", it.port)
                .put("addresses", JSONArray(it.addresses))
        })
        prefs.edit().putString("pcs", array.toString()).apply()
    }
}
