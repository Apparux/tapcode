package com.tapcode.client

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * 朗讀一段文字（設定「连接方式」的「朗读指纹」，Dart 那邊見 lib/platform/speech.dart），平台通道 `tap-code/speech`，跟
 * iOS、macOS 的 Speech 同一套：`speak` 帶 `{text, language, id}`，先停掉正在念的再念；`stop` 停下。念完或被停下時呼叫
 * Dart 的 `done`（參數是那一次的 id）。
 *
 * 用系統的文字轉語音引擎，第一次朗讀時才建立；建立要等引擎回報，這段期間要念的只留最後一段，引擎好了才念、才回覆。引擎建不起來，
 * 或沒有這個語言的語音時 `speak` 回錯誤，Dart 傳回 false，畫面寫無法朗讀；建不起來的下一次再試。
 * 聲音走媒體音量；念的期間把其他 App 的聲音調小（iOS 的 duckOthers），念完交還。
 */
internal class Speech(context: Context, messenger: BinaryMessenger) {
    private val context = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL)
    private val main = Handler(Looper.getMainLooper())
    private val audio = this.context.getSystemService(AudioManager::class.java)
    private val attributes =
        AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
    private val focus =
        AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK).setAudioAttributes(attributes).build()

    private var engine: TextToSpeech? = null
    private var ready = false

    /** 引擎設好的語言（Dart 每次都帶；換了才重設）。 */
    private var language: String? = null

    /** 引擎還在建立時要念的那一段（只留最後一段），與等著回覆的呼叫。 */
    private var pending: Request? = null
    private val waiting = mutableListOf<MethodChannel.Result>()

    /** 正在念的那一段的 id：它念完、被停下時才交還音訊焦點（換念下一段時，上一段被停下的回報不算）。 */
    private var current: Int? = null
    private var released = false

    private data class Request(val text: String, val language: String, val id: Int)

    private val progress =
        object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {}

            override fun onDone(utteranceId: String?) = finished(utteranceId)

            override fun onStop(utteranceId: String?, interrupted: Boolean) = finished(utteranceId)

            override fun onError(utteranceId: String?, errorCode: Int) = finished(utteranceId)

            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) = finished(utteranceId)
        }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "speak" -> {
                    val map = call.arguments as? Map<*, *>
                    val text = map?.get("text") as? String
                    if (text == null) {
                        result.error("invalid_request", null, null)
                        return@setMethodCallHandler
                    }
                    val id = (map["id"] as? Number)?.toInt() ?: 0
                    speak(Request(text, map["language"] as? String ?: "zh-CN", id), result)
                }
                "stop" -> {
                    stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun speak(request: Request, result: MethodChannel.Result) {
        val tts = engine
        if (tts != null && ready) {
            reply(result, say(tts, request))
            return
        }
        pending = request
        waiting.add(result)
        if (tts == null) engine = create()
    }

    private fun create(): TextToSpeech {
        lateinit var created: TextToSpeech
        // 沒有任何引擎時建構子裡就同步回報失敗：排到主執行緒之後再處理，那時 created 已經有值。
        created = TextToSpeech(context) { status -> main.post { initialized(created, status) } }
        created.setOnUtteranceProgressListener(progress)
        return created
    }

    private fun initialized(tts: TextToSpeech, status: Int) {
        if (released || tts !== engine) return
        val results = waiting.toList()
        waiting.clear()
        val request = pending
        pending = null
        if (status != TextToSpeech.SUCCESS) {
            tts.shutdown()
            engine = null
            results.forEach { reply(it, "unavailable") }
            return
        }
        ready = true
        tts.setAudioAttributes(attributes)
        // 慢一點：逐字核對時跟得上（iOS、macOS 一樣是預設的 0.85 倍）。
        tts.setSpeechRate(0.85f)
        // 等引擎時按了停下：不念，照常回覆。
        val failure = request?.let { say(tts, it) }
        results.forEach { reply(it, failure) }
    }

    /** 用 [tts] 念 [request]（先停掉正在念的）；念不了時傳回錯誤碼。 */
    private fun say(tts: TextToSpeech, request: Request): String? {
        if (request.language != language) {
            val set = tts.setLanguage(Locale.forLanguageTag(request.language))
            if (set == TextToSpeech.LANG_MISSING_DATA || set == TextToSpeech.LANG_NOT_SUPPORTED) return "no_voice"
            language = request.language
        }
        current = request.id
        audio.requestAudioFocus(focus)
        if (tts.speak(request.text, TextToSpeech.QUEUE_FLUSH, null, request.id.toString()) != TextToSpeech.SUCCESS) {
            current = null
            audio.abandonAudioFocusRequest(focus)
            return "speak_failed"
        }
        return null
    }

    private fun stop() {
        pending = null
        if (ready) engine?.stop()
        current = null
        audio.abandonAudioFocusRequest(focus)
    }

    /** 一段念完、被停下或出錯：告訴 Dart（Dart 只認正在念的那一段的 id）。引擎在自己的執行緒回報，平台通道要在主執行緒呼叫。 */
    private fun finished(utteranceId: String?) {
        val id = utteranceId?.toIntOrNull() ?: return
        main.post {
            if (released) return@post
            if (id == current) {
                current = null
                audio.abandonAudioFocusRequest(focus)
            }
            channel.invokeMethod("done", id)
        }
    }

    private fun reply(result: MethodChannel.Result, failure: String?) {
        if (failure == null) result.success(null) else result.error(failure, "无法朗读", null)
    }

    /** 引擎要拆掉了（Activity 結束）：停下、釋放文字轉語音引擎，交還音訊焦點。 */
    fun release() {
        released = true
        channel.setMethodCallHandler(null)
        pending = null
        waiting.clear()
        current = null
        audio.abandonAudioFocusRequest(focus)
        engine?.shutdown()
        engine = null
        ready = false
    }

    companion object {
        const val CHANNEL = "tap-code/speech"
    }
}
