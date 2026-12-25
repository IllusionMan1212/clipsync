package dev.clipsync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import android.widget.Toast
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException

/**
 * Files from a PC. Few Android apps paste files, so besides being on the
 * clipboard they come with a notification that opens, shares or saves them.
 */
object ReceivedFiles {
    private const val CHANNEL = "files"
    private const val NOTIFICATION = 2
    const val EXTRA_PATHS = "paths"

    fun announce(app: App, files: List<File>) {
        val notifications = app.getSystemService(NotificationManager::class.java)
        if (!notifications.areNotificationsEnabled()) { // Without one, they'd be out of reach.
            save(app, files)
            return
        }
        notifications.createNotificationChannel(
            NotificationChannel(CHANNEL, "Files from your PCs", NotificationManager.IMPORTANCE_DEFAULT))

        val uris = files.map(app.clipboard::uriOf)
        val share = Intent(Intent.ACTION_SEND_MULTIPLE)
            .setType(files.map(::typeOf).distinct().singleOrNull() ?: "*/*")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        share.clipData = android.content.ClipData.newRawUri(null, uris[0]).apply {
            uris.drop(1).forEach { addItem(android.content.ClipData.Item(it)) }
        }
        val chooser = Intent.createChooser(share, null)
        val open = if (files.size == 1) Intent(Intent.ACTION_VIEW)
            .setDataAndType(uris[0], typeOf(files[0]))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) else chooser
        val saveIntent = Intent(app, SaveReceiver::class.java)
            .putExtra(EXTRA_PATHS, files.map { it.path }.toTypedArray())

        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val icon = Icon.createWithResource(app, R.drawable.ic_status)
        notifications.notify(NOTIFICATION, Notification.Builder(app, CHANNEL)
            .setSmallIcon(R.drawable.ic_status)
            .setContentTitle(if (files.size == 1) files[0].name else "${files.size} files")
            .setContentText("Copied on your PC")
            .setContentIntent(PendingIntent.getActivity(app, 2, open, flags))
            .addAction(Notification.Action.Builder(icon, "Save to Downloads",
                PendingIntent.getBroadcast(app, 3, saveIntent, flags)).build())
            .addAction(Notification.Action.Builder(icon, "Share", PendingIntent.getActivity(app, 4, chooser, flags)).build())
            .setAutoCancel(true)
            .build())
    }

    /** Copies files to Downloads/ClipSync. Android renames any that clash. */
    fun save(context: Context, files: List<File>): Boolean = try {
        for (file in files) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
                put(MediaStore.MediaColumns.MIME_TYPE, typeOf(file))
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/ClipSync")
            }
            val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IOException("no place for ${file.name}")
            context.contentResolver.openOutputStream(uri)!!.use { out -> file.inputStream().use { it.copyTo(out) } }
        }
        true
    } catch (e: Exception) {
        Log.w("ClipSync", "Can't save to Downloads", e)
        false
    }

    fun dismiss(context: Context) = context.getSystemService(NotificationManager::class.java).cancel(NOTIFICATION)

    private fun typeOf(file: File) =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"
}

/** The notification's "Save to Downloads". */
class SaveReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val files = intent.getStringArrayExtra(ReceivedFiles.EXTRA_PATHS)?.map(::File) ?: return
        val pending = goAsync()
        Thread {
            val saved = ReceivedFiles.save(context, files)
            if (saved) ReceivedFiles.dismiss(context)
            Handler(Looper.getMainLooper()).post {
                Toast.makeText(context, if (saved) "Saved to Downloads/ClipSync" else "Couldn't save. Copy it on the PC again.",
                    Toast.LENGTH_LONG).show()
            }
            pending.finish()
        }.start()
    }
}
