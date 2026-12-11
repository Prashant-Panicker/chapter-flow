package com.example.chapterflow

import android.content.Intent
import android.os.Build
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var narration: OfflineSpeechBridge? = null
    private var processingChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        processingChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/background_processing").also { channel ->
            ChapterProcessingService.onInterrupted = { channel.invokeMethod("interrupted", null) }
            channel.setMethodCallHandler { call, result ->
                val intent = Intent(this, ChapterProcessingService::class.java)
                when (call.method) {
                    "start" -> {
                        ChapterProcessingService.requested = true
                        ChapterProcessingService.onStarted = { success -> result.success(success) }
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(intent)
                            else startService(intent)
                        } catch (_: Exception) {
                            ChapterProcessingService.requested = false
                            ChapterProcessingService.onStarted = null
                            result.success(false)
                        }
                    }
                    "stop" -> {
                        ChapterProcessingService.requested = false
                        stopService(intent)
                        result.success(null)
                    }
                    else -> result.notImplemented()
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        processingChannel?.setMethodCallHandler(null)
        processingChannel = null
        ChapterProcessingService.onInterrupted = null
        ChapterProcessingService.onStarted = null
        ChapterProcessingService.requested = false
        stopService(Intent(this, ChapterProcessingService::class.java))
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/offline_speech"
        ).setMethodCallHandler(null)
        narration?.shutdown()
        narration = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
