package com.theinterfold.crisp

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Channel handler: begin/progress/end drive [BackgroundWorkService] and [WebViewKeepAlive]. */
class BackgroundWorkPlugin(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val keepAlive: WebViewKeepAlive,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }

    init {
        BackgroundWorkService.expiredListener = {
            activity.runOnUiThread {
                keepAlive.stop()
                channel.invokeMethod("expired", null)
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "begin" -> {
                requestNotificationPermission()
                try {
                    BackgroundWorkService.start(activity, title(call), text(call), progress(call))
                    keepAlive.start()
                    result.success(true)
                } catch (e: Exception) {
                    // e.g. ForegroundServiceStartNotAllowedException when not in the foreground.
                    result.success(false)
                }
            }
            "progress" -> {
                BackgroundWorkService.update(activity, title(call), text(call), progress(call))
                result.success(null)
            }
            "end" -> {
                keepAlive.stop()
                BackgroundWorkService.stop(activity)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        BackgroundWorkService.expiredListener = null
        channel.setMethodCallHandler(null)
    }

    private fun title(call: MethodCall) = call.argument<String>("title") ?: "CRISP"
    private fun text(call: MethodCall) = call.argument<String>("text") ?: ""
    private fun progress(call: MethodCall) = call.argument<Int>("progress") ?: 0

    /** Fire and forget: the service runs regardless, the notification just stays hidden if denied. */
    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) return
        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_CODE)
    }

    private companion object {
        const val CHANNEL = "com.theinterfold.crisp/background_work"
        const val REQUEST_CODE = 4101
    }
}
