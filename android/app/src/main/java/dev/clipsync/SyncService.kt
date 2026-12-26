package dev.clipsync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.drawable.Icon
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.IBinder
import android.util.Log

/** Keeps the process, and with it the connections, alive in the background. */
class SyncService : Service() {
    private val app get() = application as App
    private val notifications by lazy { getSystemService(NotificationManager::class.java) }
    private val onChange: () -> Unit = { notifications.notify(NOTIFICATION, notification()) }

    private val screenOn = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = app.hub.nudge()
    }
    private inner class Nudge : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = app.hub.nudge()
    }
    private val network = Nudge()
    private val wifi = Nudge() // With a VPN on, joining a Wi-Fi network doesn't change the default network.

    override fun onCreate() {
        super.onCreate()
        notifications.createNotificationChannel(
            NotificationChannel(CHANNEL, "Connection", NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) }
        )
        startForeground(NOTIFICATION, notification())
        app.listeners += onChange
        registerReceiver(screenOn, IntentFilter(Intent.ACTION_SCREEN_ON))
        getSystemService(ConnectivityManager::class.java).run {
            registerDefaultNetworkCallback(network)
            registerNetworkCallback(NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), wifi)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_STICKY

    override fun onDestroy() {
        app.listeners -= onChange
        unregisterReceiver(screenOn)
        getSystemService(ConnectivityManager::class.java).run {
            unregisterNetworkCallback(network)
            unregisterNetworkCallback(wifi)
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun notification(): Notification {
        val connected = app.hub.pcs.filter { it.connected }.map { it.pc.name }
        fun open(activity: Class<*>) = PendingIntent.getActivity(
            this, 0, Intent(this, activity).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_status)
            .setContentTitle(if (connected.isEmpty()) "Looking for your PCs" else "Synced with ${connected.joinToString()}")
            .setContentIntent(open(MainActivity::class.java))
            .addAction(Notification.Action.Builder(
                Icon.createWithResource(this, R.drawable.ic_status), "Send clipboard", open(SendActivity::class.java),
            ).build())
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val CHANNEL = "connection"
        private const val NOTIFICATION = 1

        /** Runs the service exactly while at least one PC is paired. */
        fun update(app: App) {
            val intent = Intent(app, SyncService::class.java)
            try {
                if (app.hub.pcs.isEmpty()) app.stopService(intent) else app.startForegroundService(intent)
            } catch (e: IllegalStateException) {
                // Not allowed from the background right now. Opening the app or a reboot starts it.
                Log.w("ClipSync", "Can't start the service yet", e)
            }
        }
    }
}

/** Starting the process is enough: App.onCreate starts the service. */
class StartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = SyncService.update(context.applicationContext as App)
}
