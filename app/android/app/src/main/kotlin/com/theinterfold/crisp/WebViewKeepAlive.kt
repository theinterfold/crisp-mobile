package com.theinterfold.crisp

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView

/**
 * Keeps the hidden engine WebView (Aztec + its Web Worker) running while the Activity is stopped
 * or the screen is off. A foreground service keeps the process alive, but Chromium additionally
 * treats a WebView whose window is invisible as background: its renderer drops to low priority and
 * timers can be throttled/paused. Defences, all active only between [start] and [stop]:
 *  - renderer priority policy IMPORTANT, not waived when invisible (supported API);
 *  - resumeTimers()/onResume() re-issued after the Activity pauses/stops and on a 5 s tick, in
 *    case anything paused the WebView.
 * webview_flutter_android itself never calls onPause/pauseTimers (verified in 4.14.1), so this is
 * belt and braces against the platform-level visibility handling.
 */
class WebViewKeepAlive(private val activity: Activity) {
    private val handler = Handler(Looper.getMainLooper())
    private var active = false

    private val tick = object : Runnable {
        override fun run() {
            if (!active) return
            apply()
            handler.postDelayed(this, TICK_MS)
        }
    }

    fun start() {
        apply()
        if (active) return
        active = true
        handler.postDelayed(tick, TICK_MS)
    }

    fun stop() {
        active = false
        handler.removeCallbacks(tick)
    }

    /** Call from Activity.onPause/onStop (after super); no-op unless an action is running. */
    fun reapplyIfActive() {
        if (active) apply()
    }

    private fun apply() {
        val root = activity.window?.decorView ?: return
        forEachWebView(root) { webView ->
            webView.setRendererPriorityPolicy(WebView.RENDERER_PRIORITY_IMPORTANT, false)
            webView.onResume()
            webView.resumeTimers()
        }
    }

    private fun forEachWebView(view: View, action: (WebView) -> Unit) {
        if (view is WebView) {
            action(view)
            return
        }
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) forEachWebView(view.getChildAt(i), action)
        }
    }

    private companion object {
        const val TICK_MS = 5_000L
    }
}
