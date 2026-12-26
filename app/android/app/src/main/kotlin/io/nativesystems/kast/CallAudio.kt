package io.nativesystems.kast

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaRecorder
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.sqrt

/**
 * The sound of a voice call: the microphone is encoded with Opus in 20 ms
 * frames, which go to the Dart side to be encrypted and sent; frames that
 * arrive are decoded and played. Nothing is written to storage.
 *
 * The frames have a constant size, because the size of variable ones gives
 * away what is being said even when they are encrypted.
 */
object CallAudio {
    private const val RATE = 16000
    private const val FRAME_BYTES = 640 // 20 ms of 16-bit mono
    private const val BITRATE = 24000
    private const val PRE_SKIP = 312 // samples at 48 kHz, as Opus encoders use

    @Volatile private var running = false
    @Volatile private var muted = false
    private var capture: Thread? = null
    private var playback: Thread? = null
    private val arrived = ArrayBlockingQueue<ByteArray>(50)
    private var ringtone: Ringtone? = null
    private var tone: ToneGenerator? = null
    private var proximity: PowerManager.WakeLock? = null

    private val sent = AtomicLong()
    private val received = AtomicLong()
    private val played = AtomicLong()
    @Volatile private var micLevel = 0
    @Volatile private var heardLevel = 0
    @Volatile private var problem: String? = null

    /** What the call has done so far; the levels are loudness, 0 to 32767. */
    /** Whether a call's sound is running */
    fun active(): Boolean = running

    fun stats(): Map<String, Any?> = mapOf(
        "sent" to sent.get(),
        "received" to received.get(),
        "played" to played.get(),
        "mic" to micLevel,
        "heard" to heardLevel,
        "problem" to problem,
    )

    private fun level(pcm: ByteArray, length: Int): Int {
        val samples = ByteBuffer.wrap(pcm, 0, length).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        if (!samples.hasRemaining()) return 0
        var sum = 0.0
        val n = samples.remaining()
        while (samples.hasRemaining()) {
            val s = samples.get().toDouble()
            sum += s * s
        }
        return sqrt(sum / n).toInt()
    }

    /** Start capturing and playing. Returns what went wrong, or null. */
    fun start(app: Context, channel: MethodChannel): String? {
        if (running) return null
        if (Build.VERSION.SDK_INT < 29) return Texts.get(app, R.string.call_needs_android_10)
        val audio = app.getSystemService(AudioManager::class.java)
        val encoder: MediaCodec
        val decoder: MediaCodec
        val recorder: AudioRecord
        try {
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, 1)
            format.setInteger(MediaFormat.KEY_BIT_RATE, BITRATE)
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, FRAME_BYTES)
            format.setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                android.media.MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR,
            )
            try {
                encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            } catch (e: Exception) {
                return Texts.get(app, R.string.call_no_constant_rate)
            }
            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            val head = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
            head.put("OpusHead".toByteArray()).put(1).put(1)
                .putShort(PRE_SKIP.toShort()).putInt(RATE).putShort(0).put(0)
            head.flip()
            fun nanos(value: Long) =
                ByteBuffer.allocate(8).order(ByteOrder.nativeOrder()).putLong(value).apply { flip() }
            val playFormat = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, 1)
            playFormat.setByteBuffer("csd-0", head)
            playFormat.setByteBuffer("csd-1", nanos(PRE_SKIP * 1_000_000_000L / 48000))
            playFormat.setByteBuffer("csd-2", nanos(80_000_000L))
            decoder.configure(playFormat, null, null, 0)
            val min = AudioRecord.getMinBufferSize(
                RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
            )
            recorder = AudioRecord(
                MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE,
                AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT,
                maxOf(min, FRAME_BYTES * 4),
            )
            if (recorder.state != AudioRecord.STATE_INITIALIZED) {
                return Texts.get(app, R.string.microphone_unavailable)
            }
        } catch (e: SecurityException) {
            return Texts.get(app, R.string.microphone_denied)
        } catch (e: Exception) {
            return Texts.get(app, R.string.call_cannot, e.message ?: "")
        }
        // The phone's own echo canceller and noise filter, where it has them
        val session = recorder.audioSessionId
        if (AcousticEchoCanceler.isAvailable()) AcousticEchoCanceler.create(session)?.enabled = true
        if (NoiseSuppressor.isAvailable()) NoiseSuppressor.create(session)?.enabled = true
        if (AutomaticGainControl.isAvailable()) AutomaticGainControl.create(session)?.enabled = true

        audio.mode = AudioManager.MODE_IN_COMMUNICATION
        sent.set(0); received.set(0); played.set(0)
        micLevel = 0; heardLevel = 0; problem = null
        muted = false
        arrived.clear()
        running = true
        speaker(app, false)
        val main = Handler(Looper.getMainLooper())

        capture = Thread {
            try {
                encoder.start()
                recorder.startRecording()
                val pcm = ByteArray(FRAME_BYTES)
                val info = MediaCodec.BufferInfo()
                var time = 0L
                while (running) {
                    var filled = 0
                    while (filled < pcm.size && running) {
                        val n = recorder.read(pcm, filled, pcm.size - filled)
                        if (n <= 0) break
                        filled += n
                    }
                    if (filled < pcm.size) continue
                    if (muted) pcm.fill(0)
                    micLevel = level(pcm, pcm.size)
                    val slot = encoder.dequeueInputBuffer(10_000)
                    if (slot >= 0) {
                        encoder.getInputBuffer(slot)!!.apply { clear(); put(pcm) }
                        encoder.queueInputBuffer(slot, 0, pcm.size, time, 0)
                        time += 20_000
                    }
                    while (true) {
                        val out = encoder.dequeueOutputBuffer(info, 0)
                        if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
                        if (out < 0) break
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && info.size > 0) {
                            val frame = ByteArray(info.size)
                            encoder.getOutputBuffer(out)!!.apply {
                                position(info.offset)
                                get(frame)
                            }
                            sent.incrementAndGet()
                            main.post { if (running) channel.invokeMethod("callAudio", frame) }
                        }
                        encoder.releaseOutputBuffer(out, false)
                    }
                }
            } catch (e: Exception) {
                problem = "microphone: ${e.message}"
            } finally {
                try { recorder.stop() } catch (_: Exception) {}
                recorder.release()
                try { encoder.stop() } catch (_: Exception) {}
                encoder.release()
            }
        }.apply { name = "kast-call-capture"; start() }

        playback = Thread {
            var track: AudioTrack? = null
            try {
                decoder.start()
                val info = MediaCodec.BufferInfo()
                var time = 0L
                while (running) {
                    // Sound that is late is skipped, not played late
                    while (arrived.size > 10) arrived.poll()
                    val frame = arrived.poll(20, TimeUnit.MILLISECONDS)
                    if (frame != null) {
                        val slot = decoder.dequeueInputBuffer(10_000)
                        if (slot >= 0) {
                            decoder.getInputBuffer(slot)!!.apply { clear(); put(frame) }
                            decoder.queueInputBuffer(slot, 0, frame.size, time, 0)
                            time += 20_000
                        }
                    }
                    while (true) {
                        val out = decoder.dequeueOutputBuffer(info, 0)
                        if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
                        if (out < 0) break
                        if (info.size > 0) {
                            if (track == null) {
                                // The decoder decides the rate it plays at
                                val made = decoder.outputFormat
                                val rate = made.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                                val mask = if (made.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == 2) {
                                    AudioFormat.CHANNEL_OUT_STEREO
                                } else {
                                    AudioFormat.CHANNEL_OUT_MONO
                                }
                                val size = AudioTrack.getMinBufferSize(
                                    rate, mask, AudioFormat.ENCODING_PCM_16BIT,
                                )
                                track = AudioTrack.Builder()
                                    .setAudioAttributes(
                                        AudioAttributes.Builder()
                                            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                            .build()
                                    )
                                    .setAudioFormat(
                                        AudioFormat.Builder()
                                            .setSampleRate(rate)
                                            .setChannelMask(mask)
                                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                            .build()
                                    )
                                    .setBufferSizeInBytes(size * 2)
                                    .setTransferMode(AudioTrack.MODE_STREAM)
                                    .build()
                                    .apply { play() }
                            }
                            val pcm = ByteArray(info.size)
                            decoder.getOutputBuffer(out)!!.apply {
                                position(info.offset)
                                get(pcm)
                            }
                            heardLevel = level(pcm, pcm.size)
                            track.write(pcm, 0, pcm.size)
                            played.incrementAndGet()
                        }
                        decoder.releaseOutputBuffer(out, false)
                    }
                }
            } catch (e: Exception) {
                problem = "speaker: ${e.message}"
            } finally {
                try { track?.stop() } catch (_: Exception) {}
                track?.release()
                try { decoder.stop() } catch (_: Exception) {}
                decoder.release()
            }
        }.apply { name = "kast-call-playback"; start() }
        return null
    }

    /** A frame from the other side, already decrypted. */
    fun frame(bytes: ByteArray) {
        if (!running) return
        received.incrementAndGet()
        if (!arrived.offer(bytes)) {
            arrived.poll()
            arrived.offer(bytes)
        }
    }

    fun mute(on: Boolean) {
        muted = on
    }

    /** Play through the loudspeaker, or through the earpiece or a headset. */
    fun speaker(app: Context, on: Boolean) {
        val audio = app.getSystemService(AudioManager::class.java)
        if (Build.VERSION.SDK_INT >= 31) {
            val loud = audio.availableCommunicationDevices
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            if (on && loud != null) audio.setCommunicationDevice(loud) else audio.clearCommunicationDevice()
        } else {
            @Suppress("DEPRECATION")
            audio.isSpeakerphoneOn = on
        }
        // Against the ear, the screen goes dark and ignores touches
        val power = app.getSystemService(PowerManager::class.java)
        if (!on && running) {
            if (proximity == null &&
                power.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)
            ) {
                proximity = power
                    .newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "kast:call")
                    .apply { acquire(4 * 60 * 60 * 1000L) }
            }
        } else {
            proximity?.let { if (it.isHeld) it.release() }
            proximity = null
        }
    }

    fun stop(app: Context) {
        if (!running) return
        running = false
        capture?.join(1500)
        playback?.join(1500)
        capture = null
        playback = null
        arrived.clear()
        speaker(app, false)
        val audio = app.getSystemService(AudioManager::class.java)
        if (Build.VERSION.SDK_INT >= 31) audio.clearCommunicationDevice()
        audio.mode = AudioManager.MODE_NORMAL
    }

    /** Ring for a call coming in, or play the waiting tone for one going out. */
    fun ring(app: Context, incoming: Boolean) {
        silence()
        try {
            if (incoming) {
                val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                ringtone = RingtoneManager.getRingtone(app, uri)?.apply {
                    audioAttributes = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                    isLooping = true
                    play()
                }
            } else {
                tone = ToneGenerator(AudioManager.STREAM_VOICE_CALL, 50)
                    .apply { startTone(ToneGenerator.TONE_SUP_RINGTONE) }
            }
        } catch (_: Exception) {
            // A call without its ring is still a call
        }
    }

    fun silence() {
        try { ringtone?.stop() } catch (_: Exception) {}
        ringtone = null
        try { tone?.stopTone(); tone?.release() } catch (_: Exception) {}
        tone = null
    }
}
