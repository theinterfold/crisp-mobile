package com.theinterfold.crisp

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.usage.UsageStatsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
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

    /** Doze and battery-saver changes while an action runs: a freeze that follows one of them is explained in the trace. */
    private val powerReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            log("power event ${intent?.action?.substringAfterLast('.')}: ${powerState()}")
        }
    }
    private var powerReceiverRegistered = false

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
                requestBatteryExemption()
                try {
                    BackgroundWorkService.start(activity, title(call), text(call), progress(call))
                    keepAlive.start()
                    watchPower(true)
                    result.success(true)
                } catch (e: Exception) {
                    // e.g. ForegroundServiceStartNotAllowedException when not in the foreground.
                    log("the foreground service did not start: $e")
                    result.success(false)
                }
            }
            "progress" -> {
                BackgroundWorkService.update(activity, title(call), text(call), progress(call))
                result.success(null)
            }
            "state" -> result.success(state())
            "moveToBack" -> {
                activity.moveTaskToBack(true)
                result.success(true)
            }
            "end" -> {
                watchPower(false)
                keepAlive.stop()
                BackgroundWorkService.stop(activity)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** A line for the app's trace (Copy details). */
    fun log(line: String) {
        activity.runOnUiThread { channel.invokeMethod("log", line) }
    }

    private fun watchPower(on: Boolean) {
        if (on == powerReceiverRegistered) return
        if (on) {
            activity.registerReceiver(
                powerReceiver,
                IntentFilter().apply {
                    addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
                    addAction(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)
                },
            )
        } else {
            try { activity.unregisterReceiver(powerReceiver) } catch (_: IllegalArgumentException) {}
        }
        powerReceiverRegistered = on
    }

    private fun powerState(): String {
        val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        return "batteryOptimisationExempt=${pm.isIgnoringBatteryOptimizations(activity.packageName)}, " +
            "doze=${pm.isDeviceIdleMode}, powerSave=${pm.isPowerSaveMode}, interactive=${pm.isInteractive}"
    }

    /** What the system says about this app's right to run: the service, the exemption, Doze, the standby bucket and the process importance. */
    private fun state(): String {
        val bucket = try {
            val usage = activity.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
            when (val b = usage.appStandbyBucket) {
                UsageStatsManager.STANDBY_BUCKET_ACTIVE -> "active"
                UsageStatsManager.STANDBY_BUCKET_WORKING_SET -> "working_set"
                UsageStatsManager.STANDBY_BUCKET_FREQUENT -> "frequent"
                UsageStatsManager.STANDBY_BUCKET_RARE -> "rare"
                UsageStatsManager.STANDBY_BUCKET_RESTRICTED -> "restricted"
                else -> b.toString()
            }
        } catch (e: Exception) {
            "unknown"
        }
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        return "service=${BackgroundWorkService.running}, ${powerState()}, standbyBucket=$bucket, importance=${info.importance}, " +
            "backgroundRestricted=${(activity.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).isBackgroundRestricted}"
    }

    /**
     * Doze ignores wake locks and holds back the CPU and the network of an app that is not exempt from battery optimisation, whatever it
     * runs in the foreground: a vote that was left running froze for most of an hour. The system's own dialog asks once (a refusal is
     * remembered, and the trace line of every action shows it).
     */
    private fun requestBatteryExemption() {
        val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
        if (pm.isIgnoringBatteryOptimizations(activity.packageName)) return
        val prefs = activity.getSharedPreferences("crisp_background", Context.MODE_PRIVATE)
        if (prefs.getBoolean("asked_battery_exemption", false)) return
        prefs.edit().putBoolean("asked_battery_exemption", true).apply()
        try {
            activity.startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${activity.packageName}")),
            )
            log("asked for the battery-optimisation exemption")
        } catch (e: Exception) {
            log("could not ask for the battery-optimisation exemption: $e")
        }
    }

    fun dispose() {
        watchPower(false)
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
