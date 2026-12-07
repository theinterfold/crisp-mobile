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
        // The engine that owns the action is going away and can no longer send `end`; backgrounding
        // the activity does not reach this point.
        keepAlive.stop()
        BackgroundWorkService.stop(this)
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
