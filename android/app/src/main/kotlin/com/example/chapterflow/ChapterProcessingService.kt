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
        const val SESSION = "processingSession"
        var onInterrupted: ((Long) -> Unit)? = null
        var onStarted: ((Long, Boolean) -> Unit)? = null
        var requestedSession: Long? = null
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var activeSession: Long? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val session = intent?.getLongExtra(SESSION, -1L) ?: -1L
        if (intent?.action == STOP) {
            if (activeSession == session && requestedSession == session) {
                interruptSession()
                stopSelf()
            }
            return START_NOT_STICKY
        }
        if (session < 0 || requestedSession != session) {
            if (requestedSession == null) stopSelfResult(startId)
            return START_NOT_STICKY
        }
        activeSession = session
        try {
            startForeground(NOTIFICATION, notification(session))
            if (wakeLock?.isHeld != true) {
                val manager = getSystemService(POWER_SERVICE) as PowerManager
                wakeLock = manager.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK, "ChapterFlow:processing"
                ).apply {
                    setReferenceCounted(false)
                    acquire(6L * 60L * 60L * 1000L)
                }
            }
            onStarted?.invoke(session, true)
        } catch (_: Exception) {
            interruptSession()
            onStarted?.invoke(session, false)
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun notification(session: Long): Notification {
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
            this, session.hashCode(), Intent(this, ChapterProcessingService::class.java)
                .setAction(STOP).putExtra(SESSION, session), flags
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

    private fun interruptSession() {
        val session = activeSession ?: return
        activeSession = null
        if (requestedSession == session) {
            requestedSession = null
            onInterrupted?.invoke(session)
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        interruptSession()
        stopSelf()
    }

    override fun onDestroy() {
        if (wakeLock?.isHeld == true) wakeLock?.release()
        wakeLock = null
        interruptSession()
        super.onDestroy()
    }
}
