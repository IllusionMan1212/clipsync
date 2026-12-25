package dev.clipsync

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import com.google.zxing.integration.android.IntentIntegrator
import dev.clipsync.sync.Invitation
import dev.clipsync.sync.Link

class MainActivity : Activity() {
    private val app get() = application as App
    private lateinit var content: LinearLayout
    private val refresh: () -> Unit = { runOnUiThread { if (!isDestroyed) render() } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(12), dp(20), dp(24))
        }
        setContentView(ScrollView(this).apply {
            fitsSystemWindows = true
            addView(content)
        })
    }

    override fun onResume() {
        super.onResume()
        app.listeners += refresh
        SyncService.update(app)
        app.hub.nudge()
        render()
    }

    override fun onPause() {
        app.listeners -= refresh
        super.onPause()
    }

    private fun render() {
        content.removeAllViews()

        heading("Your PCs")
        val pcs = app.hub.pcs
        if (pcs.isEmpty()) body("On your PC, run “clipsync pair”, then scan the code it shows.")
        for (link in pcs) {
            row(link.pc.name, if (link.connected) "Connected" else "Not reachable. It must be on and on the same network.", "Remove") {
                confirmRemoval(link)
            }
        }
        button("Scan a pairing code") {
            IntentIntegrator(this).setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
                .setPrompt("Point at the code on your PC").setBeepEnabled(false).setOrientationLocked(false)
                .initiateScan()
        }
        button("Type or paste a code") { askForCode() }
        if (pcs.isEmpty()) return

        heading("Automatic copy")
        if (watcherEnabled()) {
            row("On", "What you copy in any app goes to your PCs.", "Settings", ::openAccessibility)
        } else {
            row("Off", "Without it, send with the tile, the share menu or the notification. " +
                "If Android calls the setting restricted, open the app's info page, tap the menu, and allow restricted settings.",
                "Turn on", ::explainWatcher)
        }

        if (!getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)) {
            heading("Stay connected")
            row("Battery saving is on", "Android may cut the connection while the screen is off.", "Allow", ::askForBattery)
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            heading("Notification")
            row("Hidden", "It shows which PCs are connected and has a send button.", "Show") {
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
            }
        }

        heading("Privacy")
        content.addView(Switch(this).apply {
            text = "Don't sync passwords and codes that apps mark as sensitive"
            textSize = 16f
            isChecked = app.skipSecrets
            setPadding(0, dp(8), 0, dp(8))
            setOnCheckedChangeListener { _, on -> app.skipSecrets = on }
        })
    }

    @Deprecated("The scanner library's plain-Activity API needs it")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val result = IntentIntegrator.parseActivityResult(requestCode, resultCode, data)
        if (result != null) result.contents?.let(::pair)
        else @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, results: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        render()
    }

    private fun askForCode() {
        val input = EditText(this).apply { hint = "clipsync:…" }
        AlertDialog.Builder(this).setTitle("Pairing code").setView(input)
            .setPositiveButton("Pair") { _, _ -> pair(input.text.toString()) }
            .setNegativeButton("Cancel", null).show()
    }

    private fun pair(code: String) {
        val invitation = Invitation.parse(code)
        if (invitation == null) {
            toast("That isn't a ClipSync pairing code")
            return
        }
        toast("Pairing…")
        Thread {
            val pc = Link.pair(app.me, invitation)
            if (pc != null) app.addPc(pc)
            runOnUiThread {
                toast(if (pc != null) "Paired with ${pc.name}"
                    else "Couldn't reach the PC. Check that both are on the same network, that the PC's firewall allows port ${invitation.pc.port}, and that the code is fresh.")
            }
        }.start()
    }

    private fun confirmRemoval(link: Link) {
        AlertDialog.Builder(this).setTitle("Stop syncing with ${link.pc.name}?")
            .setPositiveButton("Remove") { _, _ -> app.removePc(link.pc.key) }
            .setNegativeButton("Cancel", null).show()
    }

    private fun explainWatcher() {
        AlertDialog.Builder(this).setTitle("Send copies automatically")
            .setMessage(getString(R.string.watcher_description))
            .setPositiveButton("Open settings") { _, _ -> openAccessibility() }
            .setNegativeButton("Not now", null).show()
    }

    private fun openAccessibility() = startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))

    @SuppressLint("BatteryLife") // This app isn't bound by the Play Store's rules on asking for this.
    private fun askForBattery() =
        startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))

    private fun watcherEnabled(): Boolean {
        val enabled = Settings.Secure.getString(contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES) ?: return false
        val watcher = ComponentName(this, CopyWatcher::class.java)
        return enabled.split(':').any { ComponentName.unflattenFromString(it) == watcher }
    }

    private fun heading(text: String) = content.addView(TextView(this).apply {
        this.text = text
        textSize = 20f
        isAccessibilityHeading = true
        setPadding(0, dp(24), 0, dp(4))
    })

    private fun body(text: String) = content.addView(TextView(this).apply {
        this.text = text
        textSize = 16f
        setPadding(0, dp(4), 0, dp(12))
    })

    private fun row(title: String, detail: String, action: String, onClick: () -> Unit) {
        content.addView(LinearLayout(this).apply {
            setPadding(0, dp(8), 0, dp(8))
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.VERTICAL
                addView(TextView(context).apply { text = title; textSize = 16f })
                addView(TextView(context).apply { text = detail; textSize = 14f; alpha = 0.75f })
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            addView(textButton(action, onClick))
        })
    }

    private fun textButton(text: String, onClick: () -> Unit): View =
        Button(this, null, android.R.attr.borderlessButtonStyle).apply {
            this.text = text
            setOnClickListener { onClick() }
        }

    private fun button(text: String, onClick: () -> Unit) = content.addView(Button(this).apply {
        this.text = text
        setOnClickListener { onClick() }
    })

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_LONG).show()

    private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()
}
