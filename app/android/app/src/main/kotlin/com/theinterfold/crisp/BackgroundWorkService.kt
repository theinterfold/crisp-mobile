package com.theinterfold.crisp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * Foreground service that keeps the process (and its CPU) alive while a vote, mask or registration
 * runs. Without it Android freezes/kills the app shortly after the user switches apps or locks the
 * screen. The service itself does no work; it only owns the ongoing progress notification and a
 * partial wake lock.
 */
class BackgroundWorkService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopForegroundAndSelf()
            return START_NOT_STICKY
        }
        // Progress that arrived between `begin` and this callback is newer than the start intent.
        val latest = latest ?: Payload(
            intent?.getStringExtra(EXTRA_TITLE) ?: DEFAULT_TITLE,
            intent?.getStringExtra(EXTRA_TEXT) ?: "",
            intent?.getIntExtra(EXTRA_PROGRESS, 0) ?: 0,
        )
        val notification = buildNotification(this, latest.title, latest.text, latest.progress)
        // minSdk is 30, so the typed overload (API 29) is always available.
        startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        // `end` can arrive before the system has started the service: the foreground contract is kept (startForeground above), then it stops.
        if (stopRequested) {
            stopForegroundAndSelf()
            return START_NOT_STICKY
        }
        acquireWakeLock()
        running = true
        // The vote state lives in the Dart isolate; a restarted empty service would be meaningless.
        return START_NOT_STICKY
    }

    /** Android 15+ ends dataSync services after a time budget; tell Dart, then stop. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        expiredListener?.invoke()
        stopForegroundAndSelf()
    }

    override fun onDestroy() {
        running = false
        releaseWakeLock()
        super.onDestroy()
    }

    private fun stopForegroundAndSelf() {
        running = false
        releaseWakeLock()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        // Held with a 2 h cap so a missed `end` can never drain the battery forever.
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "crisp:background_work").apply {
            setReferenceCounted(false)
            acquire(WAKE_LOCK_TIMEOUT_MS)
        }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    companion object {
        const val CHANNEL_ID = "crisp_background_work"
        const val NOTIFICATION_ID = 4101
        private const val ACTION_STOP = "com.theinterfold.crisp.action.STOP_BACKGROUND_WORK"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_PROGRESS = "progress"
        private const val DEFAULT_TITLE = "CRISP"
        private const val WAKE_LOCK_TIMEOUT_MS = 2L * 60 * 60 * 1000

        /** True between a successful onStartCommand and the service stopping. */
        @Volatile
        var running = false
            private set

        /** `end` was called and the service may not have started yet. Cleared by the next `begin`. */
        @Volatile
        private var stopRequested = false

        private class Payload(val title: String, val text: String, val progress: Int)

        /** Newest notification payload; the service shows it when it enters the foreground. */
        @Volatile
        private var latest: Payload? = null

        /** Set by the channel handler; called when the system times the service out. */
        @Volatile
        var expiredListener: (() -> Unit)? = null

        fun start(context: Context, title: String, text: String, progress: Int) {
            stopRequested = false
            latest = Payload(title, text, progress)
            val intent = Intent(context, BackgroundWorkService::class.java)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_TEXT, text)
                .putExtra(EXTRA_PROGRESS, progress)
            context.startForegroundService(intent)
        }

        fun stop(context: Context) {
            // Plain stopService: no startForegroundService contract is created by stopping.
            stopRequested = true
            latest = null
            context.stopService(Intent(context, BackgroundWorkService::class.java))
            context.getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
            running = false
        }

        /** Replaces the notification in place; a no-op unless the service is running. */
        fun update(context: Context, title: String, text: String, progress: Int) {
            latest = Payload(title, text, progress)
            if (!running) return
            context.getSystemService(NotificationManager::class.java)
                ?.notify(NOTIFICATION_ID, buildNotification(context, title, text, progress))
        }

        private fun ensureChannel(context: Context) {
            val nm = context.getSystemService(NotificationManager::class.java) ?: return
            if (nm.getNotificationChannel(CHANNEL_ID) != null) return
            val channel = NotificationChannel(CHANNEL_ID, "Vote progress", NotificationManager.IMPORTANCE_LOW)
            channel.description = "Shown while CRISP is submitting your vote"
            channel.setSound(null, null)
            channel.enableVibration(false)
            nm.createNotificationChannel(channel)
        }

        private fun buildNotification(context: Context, title: String, text: String, progress: Int): Notification {
            ensureChannel(context)
            val open = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val builder = Notification.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_crisp)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_PROGRESS)
                .setProgress(100, progress.coerceIn(0, 100), false)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }
            return builder.build()
        }
    }
}
