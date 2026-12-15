package com.example.chapterflow

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import android.view.WindowInsets
import android.view.WindowInsetsController
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var narration: OfflineSpeechBridge? = null
    private var processingChannel: MethodChannel? = null
    private var displayChannel: MethodChannel? = null
    private var ownedSession: Long? = null
    private var pendingStart: Pair<Long, MethodChannel.Result>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        processingChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/background_processing").also { channel ->
            ChapterProcessingService.onInterrupted = { session ->
                if (ownedSession == session) ownedSession = null
                channel.invokeMethod("interrupted", session)
            }
            ChapterProcessingService.onStarted = { session, started ->
                if (pendingStart?.first == session) {
                    val pending = pendingStart
                    pendingStart = null
                    if (!started && ownedSession == session) ownedSession = null
                    pending?.second?.success(started)
                }
            }
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val session = (call.arguments as? Number)?.toLong()
                        if (session == null) {
                            result.error("BAD_SESSION", "Missing processing session", null)
                        } else {
                            pendingStart?.second?.success(false)
                            pendingStart = session to result
                            ownedSession = session
                            ChapterProcessingService.requestedSession = session
                            val intent = Intent(this, ChapterProcessingService::class.java)
                                .putExtra(ChapterProcessingService.SESSION, session)
                            try {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent)
                                else startService(intent)
                            } catch (_: Exception) {
                                stopProcessing(session)
                            }
                        }
                    }
                    "stop" -> {
                        val session = (call.arguments as? Number)?.toLong()
                        if (session != null) stopProcessing(session)
                        result.success(null)
                    }
                    "requestNotifications" -> {
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4512)
                        }
                        result.success(null)
                    }
                    "notificationSettings" -> {
                        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        } else {
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                .setData(android.net.Uri.fromParts("package", packageName, null))
                        }
                        try {
                            startActivity(intent)
                            result.success(null)
                        } catch (_: Exception) {
                            result.error("SETTINGS", "Could not open notification settings", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        displayChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/reader_display").also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method != "immersive") {
                    result.notImplemented()
                } else if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
                    result.success(false)
                } else {
                    val controller = window.insetsController
                    if (controller == null) {
                        result.success(false)
                    } else {
                        if (call.arguments == true) {
                            controller.systemBarsBehavior =
                                WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                            controller.hide(WindowInsets.Type.systemBars())
                        } else {
                            controller.show(WindowInsets.Type.systemBars())
                        }
                        result.success(true)
                    }
                }
            }
        }
        narration = OfflineSpeechBridge(this).also { bridge ->
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "chapterflow/offline_speech"
            ).setMethodCallHandler(bridge::handle)
        }
    }

    private fun stopProcessing(session: Long) {
        if (pendingStart?.first == session) {
            val pending = pendingStart
            pendingStart = null
            pending?.second?.success(false)
        }
        if (ownedSession == session) ownedSession = null
        if (ChapterProcessingService.requestedSession != session) return
        ChapterProcessingService.requestedSession = null
        stopService(Intent(this, ChapterProcessingService::class.java))
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ownedSession?.let { session ->
            processingChannel?.invokeMethod("interrupted", session)
            stopProcessing(session)
        }
        processingChannel?.setMethodCallHandler(null)
        processingChannel = null
        displayChannel?.setMethodCallHandler(null)
        displayChannel = null
        ChapterProcessingService.onInterrupted = null
        ChapterProcessingService.onStarted = null
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/offline_speech"
        ).setMethodCallHandler(null)
        narration?.shutdown()
        narration = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
