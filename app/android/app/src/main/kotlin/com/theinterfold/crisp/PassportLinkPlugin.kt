package com.theinterfold.crisp

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Opens a ZKPassport request link in the ZKPassport app by an explicit intent to its package. An https link opens an app only when the link
 * is verified for it, and a launch through a browser shows the web page ("Get ZKPassport") even when the app is installed; an explicit
 * intent needs neither. Answers false when the package is not installed or has no activity for the link, and the caller falls back.
 */
class PassportLinkPlugin(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "openInPackage") {
            result.notImplemented()
            return
        }
        val url = call.argument<String>("url")
        val pkg = call.argument<String>("package")
        if (url == null || pkg == null) {
            result.success(false)
            return
        }
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
            .addCategory(Intent.CATEGORY_BROWSABLE)
            .setPackage(pkg)
        try {
            activity.startActivity(intent)
            result.success(true)
        } catch (e: ActivityNotFoundException) {
            result.success(false)
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    private companion object {
        const val CHANNEL = "com.theinterfold.crisp/passport_link"
    }
}
