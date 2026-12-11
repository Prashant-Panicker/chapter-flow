package com.example.chapterflow

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * User-visible, bounded foreground processing for chapter translation and
 * offline audio synthesis. The existing Flutter engine performs the jobs.
 * This service never starts jobs from boot or silently restarts them.
 */
class ChapterProcessingService : Service() {
    companion object {
        private const val CHANNEL = "chapterflow.processing"
        private const val NOTIFICATION = 4512
        private const val STOP = "chapterflow.STOP_PROCESSING"
        var onInterrupted: (() -> Unit)? = null
        var onStarted: ((Boolean) -> Unit)? = null
        var requested = false
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            requested = false
            onInterrupted?.invoke()
            stopSelf()
            return START_NOT_STICKY
        }
        if (!requested) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForeground(NOTIFICATION, notification())
            if (wakeLock?.isHeld != true) {
                val manager = getSystemService(POWER_SERVICE) as PowerManager
                wakeLock = manager.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK, "ChapterFlow:processing"
                ).apply {
                    setReferenceCounted(false)
                    acquire(6L * 60L * 60L * 1000L)
                }
            }
            onStarted?.invoke(true)
            onStarted = null
        } catch (_: Exception) {
            onStarted?.invoke(false)
            onStarted = null
            requested = false
            onInterrupted?.invoke()
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun notification(): Notification {
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL, "Chapter preparation", NotificationManager.IMPORTANCE_LOW
            ))
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }, flags
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, ChapterProcessingService::class.java).setAction(STOP), flags
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            Notification.Builder(this, CHANNEL) else Notification.Builder(this)
        return builder.setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("ChapterFlow")
            .setContentText("Preparing chapters and offline audio")
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(Notification.Action.Builder(
                android.R.drawable.ic_menu_close_clear_cancel, "Stop preparation", stop
            ).build())
            .build()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        requested = false
        onInterrupted?.invoke()
        stopSelf()
    }

    override fun onDestroy() {
        if (wakeLock?.isHeld == true) wakeLock?.release()
        wakeLock = null
        if (requested) {
            requested = false
            onInterrupted?.invoke()
        }
        super.onDestroy()
    }
}
