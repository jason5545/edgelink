package com.edgelink.app

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import com.edgelink.core.PhoneRelayPcm
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Pure fail-closed checks for the generic call-audio engine, split out so the
 * decisions are unit-testable without AudioFlinger.
 *
 * Both directions must be routed at TYPE_TELEPHONY (18): a VOICE_DOWNLINK
 * record that lands on another input, or an uplink track that the policy put
 * on the speaker, would either capture the wrong thing or play the far end's
 * audio out loud. The uplink also has to make progress: a playback head that
 * does not move while we keep writing means the modem path is not consuming
 * the stream, so it is stopped and reported instead of silently buffering.
 */
internal object CallAudioRouteGuard {
    const val TELEPHONY_DEVICE_TYPE = 18 // AudioDeviceInfo.TYPE_TELEPHONY

    enum class Verdict { OK, NOT_TELEPHONY, NOT_RECORDING, HEAD_STALLED }

    fun downlink(routedDeviceType: Int?, recordingState: Int): Verdict = when {
        recordingState != AudioRecord.RECORDSTATE_RECORDING -> Verdict.NOT_RECORDING
        routedDeviceType != TELEPHONY_DEVICE_TYPE -> Verdict.NOT_TELEPHONY
        else -> Verdict.OK
    }

    /**
     * [samplesWrittenSinceCheck] is how much PCM the engine handed the track
     * since the previous check; only a head that stayed put despite real
     * writes counts as stalled.
     */
    fun uplink(
        routedDeviceType: Int?,
        headNow: Long,
        headAtLastCheck: Long,
        samplesWrittenSinceCheck: Long
    ): Verdict = when {
        routedDeviceType != TELEPHONY_DEVICE_TYPE -> Verdict.NOT_TELEPHONY
        samplesWrittenSinceCheck > 0 && headNow <= headAtLastCheck -> Verdict.HEAD_STALLED
        else -> Verdict.OK
    }

    fun reason(direction: String, verdict: Verdict): String =
        "${direction}_${verdict.name.lowercase()}"
}

// 暖機只屬於目前這輪代理通話。確認音軌已正確路由並持續播放，才可省略冷啟動保護。
internal class AgentUplinkWarmup {
    private var epoch = 0
    private var confirmed = false
    val enabled get() = epoch > 0

    fun reset(value: Int) {
        epoch = value
        confirmed = false
    }

    fun needsSilence(written: Long, head: Long): Boolean =
        enabled && written - head < 3L * PhoneRelayPcm.FRAME_SAMPLES

    fun confirmProgress(head: Long, previous: Long): Int? {
        if (!enabled || confirmed || head <= previous) return null
        confirmed = true
        return epoch
    }
}

// 非阻塞寫入可能只接受半個音框。最多等半個音框，不長時間阻塞取消或切換指令。
internal fun writeCallFrame(frame: ByteArray, write: (Int, Int) -> Int): Int {
    var offset = 0
    repeat(6) { attempt ->
        if (attempt > 0) Thread.sleep(4)
        val count = write(offset, frame.size - offset)
        if (count < 0) return count
        offset += count
        if (offset == frame.size) return offset
    }
    return offset
}

/** Where [RootCallAudioEngine] delivers downlink frames and events. */
internal interface CallAudioOutput {
    fun onDownlinkFrame(pcm: ByteArray)
    fun onEvent(event: String)
}

/**
 * Generic AOSP call-audio engine. Runs as root (uid 0) inside
 * [CallAudioHelperMain] — a plain `app_process` child of the Shizuku user
 * service — never in the app process. (Inside the Shizuku user service
 * itself AudioFlinger refuses the VOICE_DOWNLINK record, "Cannot create
 * AudioRecord", while a plain root app_process gets it; OnePlus 13 / OOS 16,
 * 2026-12-14.)
 *
 * - downlink: AudioRecord(VOICE_DOWNLINK) 16 kHz mono s16 → 40 ms frames →
 *   [CallAudioOutput.onDownlinkFrame];
 * - uplink: frames from [writeUplink] → AudioTrack(USAGE_MEDIA/SPEECH) with
 *   setPreferredDevice(TYPE_TELEPHONY), which the audio policy routes to the
 *   `in_call_music` mix port (verified on OnePlus 13 / OOS 16, 2026-12-14).
 *
 * Safety properties:
 * - start is refused unless the audio mode is MODE_IN_CALL;
 * - capture stops by itself when the mode leaves IN_CALL;
 * - nothing is written to disk; logs carry counters only, never audio;
 * - 一般通話逾時釋放音軌。代理期間只在手機端補靜音，交回、結束或連線中斷即清除。
 * - the helper exits when its stdin closes, so the death of the Shizuku
 *   service (or of the app, which the service watches) stops everything.
 */
internal class RootCallAudioEngine {
    private companion object {
        const val TAG = "EdgeLinkShizuku"
        const val UPLINK_QUEUE_FRAMES = 10 // 400 ms
        const val UPLINK_STARVE_MS = 600L
        const val DOWNLINK_ROUTE_CHECK_FRAME = 5 // first check after ~200 ms
        const val PERIODIC_CHECK_FRAMES = 25 // ~1 s
        const val UPLINK_FIRST_CHECK_MS = 1_000L
        const val UPLINK_CHECK_INTERVAL_MS = 1_000L
        // Jitter buffer for the uplink: frames cross the relay with jitter
        // (secure RTT ~600 ms on 2026-12-14), so playback starts only after
        // PREBUFFER_MS is queued, inside a track buffer of TRACK_BUFFER_MS.
        const val UPLINK_PREBUFFER_MS = 200
        const val UPLINK_TRACK_BUFFER_MS = 600
        const val RECORD_BUILD_ATTEMPTS = 6
        const val RECORD_BUILD_RETRY_MS = 500L
    }

    private val lock = Any()
    private var generation = 0L
    private var listener: CallAudioOutput? = null
    private var record: AudioRecord? = null
    private var downlinkThread: Thread? = null
    private var uplinkThread: Thread? = null
    private var uplinkQueue: CallUplinkQueue? = null

    private val downlinkFrames = AtomicLong(0)
    private val uplinkFramesIn = AtomicLong(0)
    private val uplinkFramesDropped = AtomicLong(0)
    private val uplinkSamplesWritten = AtomicLong(0)

    @Volatile
    private var uplinkState = "idle"

    @Volatile
    private var uplinkUnderruns = 0

    fun start(newListener: CallAudioOutput): String {
        stop("replaced")
        val context = resolveRootServiceContext()
        val audioManager = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return refuse("no_audio_manager")
        val mode = audioManager.mode
        if (mode != AudioManager.MODE_IN_CALL) {
            return refuse("not_in_call mode=$mode")
        }
        val inputs = telephonyDevices(audioManager, AudioManager.GET_DEVICES_INPUTS)
        if (inputs == null) {
            return refuse("no_telephony_input")
        }
        val minBuffer = AudioRecord.getMinBufferSize(
            PhoneRelayPcm.SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        // The telephony capture path can lag the Telecom ACTIVE transition by
        // a moment; retry a bounded number of times before failing closed.
        var newRecord: AudioRecord? = null
        var lastFailure = "unknown"
        for (attempt in 1..RECORD_BUILD_ATTEMPTS) {
            if (audioManager.mode != AudioManager.MODE_IN_CALL) {
                return refuse("not_in_call mode=${audioManager.mode} attempt=$attempt")
            }
            newRecord = runCatching {
                AudioRecord.Builder()
                    .setAudioSource(MediaRecorder.AudioSource.VOICE_DOWNLINK)
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(PhoneRelayPcm.SAMPLE_RATE)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(maxOf(minBuffer, PhoneRelayPcm.FRAME_BYTES * 4))
                    .build()
            }.getOrElse { error ->
                lastFailure = "${error.javaClass.simpleName}:${error.message.orEmpty().take(60)}"
                null
            }
            if (newRecord != null) {
                android.util.Log.i(TAG, "callaudio record built attempt=$attempt")
                break
            }
            android.util.Log.w(TAG, "callaudio record build attempt=$attempt failed: $lastFailure")
            Thread.sleep(RECORD_BUILD_RETRY_MS)
        }
        if (newRecord == null) {
            return refuse("record_build_failed attempts=$RECORD_BUILD_ATTEMPTS $lastFailure")
        }
        if (newRecord.state != AudioRecord.STATE_INITIALIZED) {
            newRecord.release()
            return refuse("record_not_initialized")
        }
        runCatching { newRecord.startRecording() }.onFailure { error ->
            newRecord.release()
            return refuse("record_start_failed ${error.javaClass.simpleName}")
        }
        if (newRecord.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            newRecord.release()
            return refuse("record_not_recording")
        }

        val myGeneration: Long
        val queue = CallUplinkQueue(UPLINK_QUEUE_FRAMES)
        synchronized(lock) {
            generation += 1
            myGeneration = generation
            listener = newListener
            record = newRecord
            uplinkQueue = queue
            downlinkFrames.set(0)
            uplinkFramesIn.set(0)
            uplinkFramesDropped.set(0)
            uplinkSamplesWritten.set(0)
            uplinkState = "waiting"
            downlinkThread = thread(name = "edgelink-call-downlink", isDaemon = true) {
                runDownlink(myGeneration, newRecord, audioManager)
            }
            uplinkThread = thread(name = "edgelink-call-uplink", isDaemon = true) {
                runUplink(myGeneration, queue)
            }
        }
        android.util.Log.i(TAG, "callaudio started gen=$myGeneration uid=${android.os.Process.myUid()}")
        return "ok"
    }

    fun writeUplink(pcm: ByteArray) {
        if (!PhoneRelayPcm.isValidPcmLength(pcm.size)) {
            return
        }
        val queue = synchronized(lock) { uplinkQueue } ?: return
        uplinkFramesIn.incrementAndGet()
        if (!queue.offer(pcm)) uplinkFramesDropped.incrementAndGet()
    }

    fun resetUplink(epoch: Int) {
        synchronized(lock) { uplinkQueue }?.reset(epoch)
    }

    fun stop(reason: String) {
        val stoppedRecord: AudioRecord?
        val stoppedListener: CallAudioOutput?
        val downlink: Thread?
        val uplink: Thread?
        val stoppedGeneration: Long
        synchronized(lock) {
            if (record == null && listener == null) {
                return
            }
            stoppedGeneration = generation
            generation += 1 // invalidates the worker loops
            stoppedRecord = record
            stoppedListener = listener
            downlink = downlinkThread
            uplink = uplinkThread
            record = null
            listener = null
            downlinkThread = null
            uplinkThread = null
            uplinkQueue = null
        }
        runCatching { stoppedRecord?.stop() }
        uplink?.interrupt()
        downlink?.join(1_000)
        uplink?.join(1_000)
        runCatching { stoppedRecord?.release() }
        uplinkState = "idle"
        android.util.Log.i(
            TAG,
            "callaudio stopped gen=$stoppedGeneration reason=$reason downlinkFrames=${downlinkFrames.get()} " +
                "uplinkIn=${uplinkFramesIn.get()} uplinkDropped=${uplinkFramesDropped.get()} " +
                "uplinkSamples=${uplinkSamplesWritten.get()} recordReleased=true trackReleased=true"
        )
        runCatching {
            stoppedListener?.onEvent(
                "stopped:$reason downlinkFrames=${downlinkFrames.get()} uplinkIn=${uplinkFramesIn.get()} " +
                    "uplinkDropped=${uplinkFramesDropped.get()} uplinkUnderruns=$uplinkUnderruns " +
                    "recordReleased=true trackReleased=true"
            )
        }
    }

    fun status(): String = synchronized(lock) {
        "state=${if (record != null) "running" else "idle"} gen=$generation uplink=$uplinkState " +
            "downlinkFrames=${downlinkFrames.get()} uplinkIn=${uplinkFramesIn.get()} " +
            "uplinkDropped=${uplinkFramesDropped.get()} uplinkSamples=${uplinkSamplesWritten.get()} " +
            "uplinkUnderruns=$uplinkUnderruns"
    }

    private fun isCurrent(myGeneration: Long): Boolean = synchronized(lock) { generation == myGeneration }

    private fun emit(myGeneration: Long, event: String) {
        val target = synchronized(lock) { listener.takeIf { generation == myGeneration } } ?: return
        runCatching { target.onEvent(event) }
    }

    private fun failAndStop(myGeneration: Long, reason: String) {
        if (!isCurrent(myGeneration)) {
            return
        }
        android.util.Log.w(TAG, "callaudio fail-closed gen=$myGeneration reason=$reason")
        emit(myGeneration, "failed:$reason")
        // stop() joins the worker threads; never join from inside one.
        thread(name = "edgelink-call-stop", isDaemon = true) { stop(reason) }
    }

    private fun runDownlink(myGeneration: Long, activeRecord: AudioRecord, audioManager: AudioManager) {
        val frame = ByteArray(PhoneRelayPcm.FRAME_BYTES)
        var frames = 0L
        while (isCurrent(myGeneration)) {
            var filled = 0
            while (filled < frame.size) {
                val read = runCatching {
                    activeRecord.read(frame, filled, frame.size - filled, AudioRecord.READ_BLOCKING)
                }.getOrDefault(-1)
                if (read <= 0) {
                    if (isCurrent(myGeneration)) {
                        failAndStop(myGeneration, "downlink_read_failed result=$read")
                    }
                    return
                }
                filled += read
            }
            frames += 1
            downlinkFrames.set(frames)
            if (frames == DOWNLINK_ROUTE_CHECK_FRAME.toLong() || frames % (PERIODIC_CHECK_FRAMES * 2) == 0L) {
                val verdict = CallAudioRouteGuard.downlink(
                    routedDeviceType = runCatching { activeRecord.routedDevice?.type }.getOrNull(),
                    recordingState = activeRecord.recordingState
                )
                if (verdict != CallAudioRouteGuard.Verdict.OK) {
                    failAndStop(myGeneration, CallAudioRouteGuard.reason("downlink", verdict))
                    return
                }
                if (frames == DOWNLINK_ROUTE_CHECK_FRAME.toLong()) {
                    emit(myGeneration, "downlink_routed:telephony")
                }
            }
            if (frames % PERIODIC_CHECK_FRAMES == 0L) {
                val mode = runCatching { audioManager.mode }.getOrDefault(-1)
                if (mode != AudioManager.MODE_IN_CALL) {
                    failAndStop(myGeneration, "call_mode_left mode=$mode")
                    return
                }
            }
            val target = synchronized(lock) { listener.takeIf { generation == myGeneration } } ?: return
            runCatching { target.onDownlinkFrame(frame.copyOf()) }.onFailure {
                failAndStop(myGeneration, "listener_unreachable")
                return
            }
        }
    }

    private fun runUplink(myGeneration: Long, queue: CallUplinkQueue) {
        var track: AudioTrack? = null
        var refused = false
        var headAtLastCheck = 0L
        var samplesSinceCheck = 0L
        var nextCheckAt = 0L
        var playing = false
        var prebufferedSamples = 0L
        val prebufferTarget = (PhoneRelayPcm.SAMPLE_RATE * UPLINK_PREBUFFER_MS / 1_000).toLong()
        val warm = AgentUplinkWarmup()
        val silence = ByteArray(PhoneRelayPcm.FRAME_BYTES)
        var trackSamples = 0L
        try {
            while (isCurrent(myGeneration)) {
                val packet = try {
                    val timeout = when {
                        refused || !warm.enabled -> UPLINK_STARVE_MS
                        playing -> 20L
                        else -> 0L
                    }
                    queue.poll(timeout)
                } catch (_: InterruptedException) {
                    return
                }
                if (packet?.type == CallAudioPipeProtocol.TYPE_RESET) {
                    val epoch = packet.payload.decodeToString().toIntOrNull() ?: continue
                    // 所有 AudioTrack 操作都在本執行緒，清除和寫入不會交錯。
                    releaseTrack(track)
                    track = null
                    playing = false
                    warm.reset(epoch)
                    uplinkState = if (refused) "refused" else "waiting"
                    continue
                }
                if (packet == null && (!warm.enabled || refused)) {
                    if (track != null) {
                        uplinkUnderruns = runCatching { track.underrunCount }.getOrDefault(-1)
                        releaseTrack(track)
                        track = null
                        uplinkState = "starved"
                        android.util.Log.i(
                            TAG,
                            "callaudio uplink stopped gen=$myGeneration reason=starved underruns=$uplinkUnderruns"
                        )
                        emit(myGeneration, "uplink_stopped:starved underruns=$uplinkUnderruns")
                    }
                    continue
                }
                if (refused) {
                    uplinkFramesDropped.incrementAndGet()
                    continue
                }
                if (track == null) {
                    track = buildTelephonyTrack()
                    if (track == null) {
                        refused = true
                        uplinkState = "refused"
                        failUplink(myGeneration, "uplink_route_refused")
                        continue
                    }
                    headAtLastCheck = 0L
                    samplesSinceCheck = 0L
                    trackSamples = 0L
                    playing = false
                    prebufferedSamples = 0L
                    uplinkState = "prebuffering"
                }
                val activeTrack = track
                // 靜音只補足短緩衝，不讓整段靜音排在第一個字之前。即使播放頭停住也要繼續做路由檢查。
                val frame = packet?.payload ?: silence
                val needsFrame = packet != null || !playing ||
                    warm.needsSilence(trackSamples, activeTrack.playbackHeadPosition.toLong() and 0xffff_ffffL)
                val written = if (!needsFrame) 0 else runCatching {
                    writeCallFrame(frame) { offset, size ->
                        activeTrack.write(frame, offset, size, AudioTrack.WRITE_NON_BLOCKING)
                    }
                }.getOrDefault(-1)
                if (written < 0) {
                    releaseTrack(activeTrack)
                    track = null
                    refused = true
                    uplinkState = "refused"
                    failUplink(myGeneration, "uplink_write_failed result=$written")
                    continue
                }
                if (packet != null && written < frame.size) uplinkFramesDropped.incrementAndGet()
                val samples = (written / 2).toLong()
                trackSamples += samples
                if (packet != null) uplinkSamplesWritten.addAndGet(samples)
                if (!playing) {
                    prebufferedSamples += samples
                    if (prebufferedSamples < prebufferTarget) {
                        continue
                    }
                    val started = runCatching { activeTrack.play() }.isSuccess
                    if (!started) {
                        releaseTrack(activeTrack)
                        track = null
                        refused = true
                        uplinkState = "refused"
                        failUplink(myGeneration, "uplink_play_failed")
                        continue
                    }
                    playing = true
                    uplinkState = "playing"
                    headAtLastCheck = 0L
                    samplesSinceCheck = prebufferedSamples
                    nextCheckAt = System.nanoTime() / 1_000_000 + UPLINK_FIRST_CHECK_MS
                    emit(myGeneration, "uplink_started prebufferMs=$UPLINK_PREBUFFER_MS")
                    continue
                }
                samplesSinceCheck += samples
                val now = System.nanoTime() / 1_000_000
                if (now >= nextCheckAt) {
                    uplinkUnderruns = runCatching { activeTrack.underrunCount }.getOrDefault(-1)
                    val headNow = activeTrack.playbackHeadPosition.toLong() and 0xffff_ffffL
                    val verdict = CallAudioRouteGuard.uplink(
                        routedDeviceType = runCatching { activeTrack.routedDevice?.type }.getOrNull(),
                        headNow = headNow,
                        headAtLastCheck = headAtLastCheck,
                        samplesWrittenSinceCheck = samplesSinceCheck
                    )
                    if (verdict != CallAudioRouteGuard.Verdict.OK) {
                        releaseTrack(activeTrack)
                        track = null
                        refused = true
                        uplinkState = "refused"
                        failUplink(myGeneration, CallAudioRouteGuard.reason("uplink", verdict))
                        continue
                    }
                    warm.confirmProgress(headNow, headAtLastCheck)?.let { emit(myGeneration, "uplink_warm:$it") }
                    headAtLastCheck = headNow
                    samplesSinceCheck = 0L
                    nextCheckAt = now + UPLINK_CHECK_INTERVAL_MS
                }
            }
        } finally {
            releaseTrack(track)
        }
    }

    // A refused / stalled uplink must not leave the call half-working without
    // anyone noticing, but the downlink is still useful: stop only the uplink
    // and report; the app forwards the event to the Mac.
    private fun failUplink(myGeneration: Long, reason: String) {
        android.util.Log.w(TAG, "callaudio uplink fail-closed gen=$myGeneration reason=$reason")
        emit(myGeneration, "uplink_failed:$reason")
    }

    private fun buildTelephonyTrack(): AudioTrack? {
        val context = resolveRootServiceContext()
        val audioManager = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        val telephony = telephonyDevices(audioManager, AudioManager.GET_DEVICES_OUTPUTS) ?: run {
            android.util.Log.w(TAG, "callaudio uplink no TYPE_TELEPHONY output")
            return null
        }
        val minBuffer = AudioTrack.getMinBufferSize(
            PhoneRelayPcm.SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        val track = runCatching {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(PhoneRelayPcm.SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build()
                )
                .setBufferSizeInBytes(maxOf(minBuffer, PhoneRelayPcm.SAMPLE_RATE * 2 * UPLINK_TRACK_BUFFER_MS / 1_000))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        }.getOrElse { error ->
            android.util.Log.w(TAG, "callaudio uplink track build failed: ${error.javaClass.simpleName}")
            return null
        }
        if (track.state != AudioTrack.STATE_INITIALIZED) {
            releaseTrack(track)
            return null
        }
        val routed = runCatching { track.setPreferredDevice(telephony) }.getOrDefault(false)
        android.util.Log.i(TAG, "callaudio uplink setPreferredDevice=$routed")
        if (!routed) {
            releaseTrack(track)
            return null
        }
        // play() happens after the jitter prebuffer (runUplink).
        return track
    }

    private fun releaseTrack(track: AudioTrack?) {
        if (track == null) {
            return
        }
        runCatching { track.pause() }
        runCatching { track.flush() }
        runCatching { track.stop() }
        runCatching { track.release() }
    }

    private fun telephonyDevices(audioManager: AudioManager, flags: Int): AudioDeviceInfo? =
        runCatching { audioManager.getDevices(flags) }.getOrDefault(emptyArray())
            .firstOrNull { it.type == CallAudioRouteGuard.TELEPHONY_DEVICE_TYPE }

    private fun refuse(reason: String): String {
        android.util.Log.w(TAG, "callaudio start refused: $reason")
        return "error:$reason"
    }
}

// The root Shizuku service process has no injected Context; pull one out of
// the activity thread the same way the framework's system services do.
internal fun resolveRootServiceContext(): Context? {
    val current = runCatching {
        Class.forName("android.app.ActivityThread")
            .getMethod("currentApplication")
            .invoke(null) as? Context
    }.getOrNull()
    if (current != null) {
        return current
    }
    return runCatching {
        val activityThread = Class.forName("android.app.ActivityThread")
            .getMethod("systemMain")
            .invoke(null)
        activityThread.javaClass.getMethod("getSystemContext").invoke(activityThread) as? Context
    }.getOrNull()
}
