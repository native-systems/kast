package io.nativesystems.kast

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import java.io.File

/**
 * Voice messages: recording one to a file, and playing one back. One
 * recording and one playback at most exist at a time.
 */
object VoiceNote {
    /** The longest message, after which the recording ends by itself */
    const val MAX_MS = 5 * 60 * 1000

    private var recorder: MediaRecorder? = null
    private var recording: File? = null
    private var startedAt = 0L
    private var endedAt = 0L

    private var player: MediaPlayer? = null
    private var playing: String? = null
    private var finished = false

    /** Start recording. Returns what prevents it, or null. */
    @Synchronized
    fun start(context: Context): String? {
        if (recorder != null) return Texts.get(context, R.string.voice_already)
        stopPlaying()
        // Opus is half the size of AAC for speech; it needs Android 10
        val opus = Build.VERSION.SDK_INT >= 29
        val dir = File(context.cacheDir, "voice").apply { mkdirs() }
        dir.listFiles()?.forEach { it.delete() }
        val file = File(dir, "voice-${System.currentTimeMillis()}.${if (opus) "ogg" else "m4a"}")
        @Suppress("DEPRECATION")
        val made = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(context) else MediaRecorder()
        try {
            made.setAudioSource(MediaRecorder.AudioSource.MIC)
            if (opus) {
                made.setOutputFormat(MediaRecorder.OutputFormat.OGG)
                made.setAudioEncoder(MediaRecorder.AudioEncoder.OPUS)
                made.setAudioSamplingRate(16000)
                made.setAudioEncodingBitRate(16000)
            } else {
                made.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                made.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                made.setAudioSamplingRate(16000)
                made.setAudioEncodingBitRate(24000)
            }
            made.setAudioChannels(1)
            made.setMaxDuration(MAX_MS)
            made.setOutputFile(file.path)
            made.setOnInfoListener { _, what, _ ->
                if (what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED) {
                    synchronized(this) {
                        if (endedAt == 0L) endedAt = SystemClock.elapsedRealtime()
                    }
                }
            }
            made.prepare()
            made.start()
        } catch (e: Exception) {
            try { made.release() } catch (_: Exception) {}
            file.delete()
            return Texts.get(context, R.string.microphone_failed)
        }
        recorder = made
        recording = file
        startedAt = SystemClock.elapsedRealtime()
        endedAt = 0L
        return null
    }

    /** How long the recording has run and how loud it is now, 0 to 1 */
    @Synchronized
    fun level(): Map<String, Any>? {
        val active = recorder ?: return null
        val now = if (endedAt != 0L) endedAt else SystemClock.elapsedRealtime()
        val loud = try { active.maxAmplitude / 32767.0 } catch (_: Exception) { 0.0 }
        return mapOf("ms" to (now - startedAt).toInt(), "level" to loud, "full" to (endedAt != 0L))
    }

    /** End the recording. Returns the file and its length, or null if nothing usable was recorded. */
    @Synchronized
    fun stop(): Map<String, Any>? {
        val active = recorder ?: return null
        val file = recording
        val now = if (endedAt != 0L) endedAt else SystemClock.elapsedRealtime()
        recorder = null
        recording = null
        val ok = try { active.stop(); true } catch (_: Exception) { false }
        try { active.release() } catch (_: Exception) {}
        if (!ok || file == null || file.length() == 0L) {
            file?.delete()
            return null
        }
        return mapOf("path" to file.path, "ms" to (now - startedAt).toInt())
    }

    /** End the recording and throw it away */
    @Synchronized
    fun cancel() {
        val file = stop()?.get("path") as String?
        if (file != null) File(file).delete()
    }

    /** Play a file from the start, or from [fromMs]. Returns whether it started. */
    @Synchronized
    fun play(path: String, fromMs: Int): Boolean {
        if (recorder != null || CallAudio.active()) return false
        stopPlaying()
        val made = MediaPlayer()
        try {
            made.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            made.setDataSource(path)
            made.prepare()
            if (fromMs > 0 && fromMs < made.duration) made.seekTo(fromMs)
            made.setOnCompletionListener {
                synchronized(this) { if (player === it) finished = true }
            }
            made.start()
        } catch (e: Exception) {
            try { made.release() } catch (_: Exception) {}
            return false
        }
        player = made
        playing = path
        finished = false
        return true
    }

    /** Pause or carry on. Returns whether it is playing afterwards. */
    @Synchronized
    fun pause(on: Boolean): Boolean {
        val active = player ?: return false
        return try {
            if (on) active.pause() else active.start()
            active.isPlaying
        } catch (_: Exception) {
            false
        }
    }

    /** What is being played and how far it is; null when nothing is */
    @Synchronized
    fun state(): Map<String, Any>? {
        val active = player ?: return null
        val path = playing ?: return null
        if (finished) {
            stopPlaying()
            return null
        }
        return try {
            mapOf(
                "path" to path,
                "pos" to active.currentPosition,
                "dur" to active.duration,
                "playing" to active.isPlaying,
            )
        } catch (_: Exception) {
            stopPlaying()
            null
        }
    }

    @Synchronized
    fun stopPlaying() {
        val active = player
        player = null
        playing = null
        finished = false
        if (active != null) {
            try { active.stop() } catch (_: Exception) {}
            try { active.release() } catch (_: Exception) {}
        }
    }

    /** Before a call, or when the app leaves the screen while recording */
    @Synchronized
    fun stopAll() {
        cancel()
        stopPlaying()
    }
}
