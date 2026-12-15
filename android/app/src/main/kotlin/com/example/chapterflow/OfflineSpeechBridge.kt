package com.example.chapterflow

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.speech.tts.Voice
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

/** Restrict synthesis to installed English voices that explicitly work offline. */
class OfflineSpeechBridge(private val activity: Activity) {
    private val main = Handler(Looper.getMainLooper())
    private var engine: TextToSpeech? = null
    private var ready = false
    private var closed = false
    private data class Waiting(
        val result: MethodChannel.Result,
        val callback: (TextToSpeech?) -> Unit
    )
    private val waiting = linkedMapOf<Long, Waiting>()
    private var engineGeneration = 0
    private data class Pending(val id: String, val request: Long, val result: MethodChannel.Result)
    private var pending: Pending? = null

    private fun ensureEngine(
        request: Long,
        result: MethodChannel.Result,
        callback: (TextToSpeech?) -> Unit
    ) {
        if (closed) {
            callback(null)
            return
        }
        if (ready) {
            callback(engine)
            return
        }
        waiting[request] = Waiting(result, callback)
        if (engine != null) return
        val generation = ++engineGeneration
        engine = TextToSpeech(activity.applicationContext) { status ->
            main.post {
                if (closed || generation != engineGeneration) return@post
                val current = engine
                ready = status == TextToSpeech.SUCCESS && current != null
                if (ready) {
                    current?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                        override fun onStart(utteranceId: String) {}
                        override fun onDone(utteranceId: String) {
                            main.post { finish(utteranceId, null) }
                        }
                        @Deprecated("Deprecated in Java")
                        override fun onError(utteranceId: String) {
                            main.post { finish(utteranceId, "Speech engine failed") }
                        }
                        override fun onError(utteranceId: String, errorCode: Int) {
                            main.post { finish(utteranceId, "Speech engine error $errorCode") }
                        }
                        override fun onStop(utteranceId: String, interrupted: Boolean) {
                            main.post { finish(utteranceId, "Speech cancelled") }
                        }
                    })
                } else {
                    current?.shutdown()
                    engine = null
                }
                val callbacks = waiting.values.toList()
                waiting.clear()
                callbacks.forEach { it.callback(if (ready) engine else null) }
            }
        }
    }

    private fun offlineVoices(tts: TextToSpeech): List<Voice> =
        (tts.voices ?: emptySet()).filter {
            it.locale.language == "en" &&
                !it.isNetworkConnectionRequired &&
                it.features?.contains(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED) != true
        }.sortedWith(compareByDescending<Voice> { it.quality }.thenBy { it.name })

    private fun finish(id: String, error: String?) {
        val request = pending ?: return
        if (request.id != id) return
        pending = null
        if (error == null) request.result.success(true)
        else request.result.error("TTS_FAILED", error, null)
    }

    private fun cancel(request: Long) {
        waiting.remove(request)?.result?.error("CANCELLED", "Speech cancelled", null)
        val playing = pending
        if (playing?.request == request) {
            pending = null
            engine?.stop()
            playing.result.error("CANCELLED", "Speech cancelled", null)
        }
        if (!ready && waiting.isEmpty()) {
            ++engineGeneration
            engine?.shutdown()
            engine = null
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "cancel" -> {
                (call.arguments as? Number)?.toLong()?.let { cancel(it) }
                result.success(null)
                return
            }
            "settings" -> {
                try {
                    activity.startActivity(Intent("com.android.settings.TTS_SETTINGS"))
                    result.success(true)
                } catch (_: Exception) {
                    try {
                        activity.startActivity(Intent(TextToSpeech.Engine.ACTION_INSTALL_TTS_DATA))
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                return
            }
            "voices", "synthesize", "preview" -> Unit
            else -> {
                result.notImplemented()
                return
            }
        }
        val request = call.argument<Number>("request")?.toLong()
        if (request == null) {
            result.error("BAD_REQUEST", "Missing speech request", null)
            return
        }
        // Refresh the system-selected engine after a user installs or changes voices.
        if (call.method == "voices" && ready && pending == null) {
            engine?.shutdown()
            engine = null
            ready = false
        }
        ensureEngine(request, result) { tts ->
            if (tts == null) {
                result.error("NO_ENGINE", "No working Android speech engine. Install an English offline voice in Android settings.", null)
                return@ensureEngine
            }
            try {
                val voices = offlineVoices(tts)
                if (call.method == "voices") {
                    result.success(mapOf(
                        "engine" to tts.defaultEngine,
                        "voices" to voices.map { voice ->
                            mapOf(
                                "id" to voice.name,
                                "locale" to voice.locale.toLanguageTag(),
                                "label" to voice.locale.getDisplayName(java.util.Locale.ENGLISH),
                                "quality" to voice.quality,
                                "default" to (tts.defaultVoice?.name == voice.name)
                            )
                        }
                    ))
                    return@ensureEngine
                }
                if (pending != null) {
                    result.error("BUSY", "Speech generation is already running", null)
                    return@ensureEngine
                }
                val selected = voices.firstOrNull { it.name == call.argument<String>("voice") }
                if (selected == null || tts.setVoice(selected) != TextToSpeech.SUCCESS ||
                    tts.voice?.name != selected.name || tts.voice?.isNetworkConnectionRequired != false) {
                    result.error("NO_VOICE", "Selected offline voice is unavailable. Choose an installed English voice.", null)
                    return@ensureEngine
                }
                tts.setSpeechRate(1.0f)
                tts.setPitch(1.0f)
                val id = UUID.randomUUID().toString()
                val status: Int
                if (call.method == "preview") {
                    pending = Pending(id, request, result)
                    status = tts.speak(
                        "Welcome to ChapterFlow. This is a sample of your audiobook narration.",
                        TextToSpeech.QUEUE_FLUSH, Bundle(), id
                    )
                } else {
                    val text = call.argument<String>("text") ?: ""
                    val path = call.argument<String>("path")
                    if (path == null || text.isBlank() || text.length > TextToSpeech.getMaxSpeechInputLength()) {
                        result.error("BAD_INPUT", "Invalid speech segment", null)
                        return@ensureEngine
                    }
                    val file = File(path).canonicalFile
                    val root = File(activity.cacheDir, "chapterflow_narration").canonicalFile
                    if (!file.path.startsWith(root.path + File.separator) || file.extension != "wav") {
                        result.error("BAD_PATH", "Speech file must be in the private narration cache", null)
                        return@ensureEngine
                    }
                    pending = Pending(id, request, result)
                    status = tts.synthesizeToFile(text, Bundle(), file, id)
                }
                if (status != TextToSpeech.SUCCESS) finish(id, "Could not start offline speech")
            } catch (error: Exception) {
                val request = pending
                if (request != null && request.result === result) {
                    pending = null
                }
                result.error("TTS_FAILED", error.message ?: "Offline speech unavailable", null)
            }
        }
    }

    fun shutdown() {
        closed = true
        ++engineGeneration
        pending?.result?.error("CANCELLED", "Speech cancelled", null)
        pending = null
        waiting.values.toList().forEach { it.result.error("CANCELLED", "Speech cancelled", null) }
        waiting.clear()
        engine?.stop()
        engine?.shutdown()
        engine = null
        ready = false
    }
}
