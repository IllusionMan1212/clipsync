package dev.clipsync

import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.service.quicksettings.TileService
import android.widget.Toast

/**
 * Sends something once, on request: shared content, selected text, or the
 * clipboard. It draws nothing, and exists because only a focused app may read
 * the clipboard.
 */
class SendActivity : Activity() {
    private var done = false

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || done) return
        done = true
        val clipboard = (application as App).clipboard
        val sent = when (intent.action) {
            Intent.ACTION_SEND ->
                clipboard.send(intent.getCharSequenceExtra(Intent.EXTRA_TEXT), sharedImage(), sensitive = false, force = true)
            Intent.ACTION_PROCESS_TEXT ->
                clipboard.send(intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT), null, sensitive = false, force = true)
            else -> clipboard.sendCurrent(force = true)
        }
        val online = (application as App).hub.pcs.any { it.connected }
        val message = when {
            !sent -> "Nothing to send"
            online -> "Sent to your PCs"
            else -> "No PC is connected right now"
        }
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
        finish()
    }

    @Suppress("DEPRECATION")
    private fun sharedImage(): Uri? =
        if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else intent.getParcelableExtra(Intent.EXTRA_STREAM)
}

/** The quick settings tile. */
class SendTile : TileService() {
    @SuppressLint("StartActivityAndCollapseDeprecated")
    override fun onClick() {
        val intent = Intent(this, SendActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 1, intent, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION") startActivityAndCollapse(intent)
        }
    }
}
