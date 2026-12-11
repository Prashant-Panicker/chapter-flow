package com.example.chapterflow

import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var narration: OfflineSpeechBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        narration = OfflineSpeechBridge(this).also { bridge ->
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "chapterflow/offline_speech"
            ).setMethodCallHandler(bridge::handle)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "chapterflow/offline_speech"
        ).setMethodCallHandler(null)
        narration?.shutdown()
        narration = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
