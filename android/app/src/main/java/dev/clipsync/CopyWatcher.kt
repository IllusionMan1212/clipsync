package dev.clipsync

import android.accessibilityservice.AccessibilityService
import android.graphics.PixelFormat
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent

/**
 * Makes copying on the phone automatic. Android doesn't tell background apps
 * about copies, so this looks for their two visible signs: a tap on something
 * labelled "Copy", and the popup that Android 13 and later show after a copy.
 * It then takes focus for a moment, which is what allows reading the clipboard.
 */
class CopyWatcher : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())
    private val labels by lazy {
        listOf(android.R.string.copy, android.R.string.cut, android.R.string.copyUrl).map { getString(it) }
    }
    private var probe: View? = null
    private val read = Runnable { takeFocusAndRead() }
    private val giveUp = Runnable { removeProbe() }

    override fun onAccessibilityEvent(event: AccessibilityEvent) {
        val copied = when (event.eventType) {
            AccessibilityEvent.TYPE_VIEW_CLICKED ->
                (event.text + event.contentDescription).any { it != null && isCopyLabel(it) }
            AccessibilityEvent.TYPE_WINDOWS_CHANGED ->
                event.windowChanges and AccessibilityEvent.WINDOWS_CHANGE_ADDED != 0 && isCopyPopup(event.windowId)
            else -> false
        }
        if (!copied) return
        // The app needs a moment to fill the clipboard, and both signs may come for one copy.
        main.removeCallbacks(read)
        main.postDelayed(read, 150)
    }

    /** Short enough to be a button, such as "Copy", "Copy link" or "Copy code". */
    private fun isCopyLabel(text: CharSequence) =
        text.length <= 40 && labels.any { text.contains(it, ignoreCase = true) }

    private fun isCopyPopup(windowId: Int): Boolean {
        val root = windows.firstOrNull { it.id == windowId }?.root ?: return false
        return root.packageName == SYSTEM_UI && POPUP_IDS.any {
            root.findAccessibilityNodeInfosByViewId("$SYSTEM_UI:id/$it").isNotEmpty()
        }
    }

    private fun takeFocusAndRead() {
        removeProbe()
        val view = object : View(this) {
            override fun onWindowFocusChanged(hasFocus: Boolean) {
                if (!hasFocus) return
                (application as App).clipboard.sendCurrent()
                main.post(giveUp)
            }
        }
        val params = WindowManager.LayoutParams(
            1, 1,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            // Touches and the keyboard stay with the app underneath.
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM,
            PixelFormat.TRANSLUCENT,
        ).apply { gravity = Gravity.TOP or Gravity.START }
        getSystemService(WindowManager::class.java).addView(view, params)
        probe = view
        main.postDelayed(giveUp, 700)
    }

    private fun removeProbe() {
        main.removeCallbacks(giveUp)
        probe?.let { getSystemService(WindowManager::class.java).removeViewImmediate(it) }
        probe = null
    }

    override fun onInterrupt() {}

    override fun onDestroy() {
        main.removeCallbacks(read)
        removeProbe()
        super.onDestroy()
    }

    private companion object {
        const val SYSTEM_UI = "com.android.systemui"
        val POPUP_IDS = listOf("clipboard_ui", "clipboard_preview")
    }
}
