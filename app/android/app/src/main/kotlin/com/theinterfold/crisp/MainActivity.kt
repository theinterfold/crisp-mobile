package com.theinterfold.crisp

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private val keepAlive = WebViewKeepAlive(this)
    private var backgroundWork: BackgroundWorkPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        backgroundWork?.dispose()
        backgroundWork = BackgroundWorkPlugin(this, flutterEngine.dartExecutor.binaryMessenger, keepAlive)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        backgroundWork?.dispose()
        backgroundWork = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onPause() {
        super.onPause()
        keepAlive.reapplyIfActive()
    }

    override fun onStop() {
        super.onStop()
        keepAlive.reapplyIfActive()
    }

    override fun onDestroy() {
        keepAlive.stop()
        super.onDestroy()
    }
}
