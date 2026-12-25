package com.edgelink.app

import com.edgelink.core.PhoneRelayMediaBody
import com.edgelink.core.PhoneRelayPcm
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Callbacks the engine delivers (from binder threads in production). */
interface CallAudioEngineCallbacks {
    fun onDownlinkFrame(pcm: ByteArray)
    fun onEvent(event: String)
}

/** The privileged audio engine (root Shizuku service in production). */
interface CallAudioEngine {
    /** Returns null when capture started, otherwise a short failure reason. */
    suspend fun start(callbacks: CallAudioEngineCallbacks): String?
    fun writeUplink(pcm: ByteArray)
    fun resetUplink(epoch: Int)
    suspend fun stop(reason: String)
}

/**
 * Lifecycle of the generic AOSP call-audio backend, independent of Android
 * so it can be unit-tested.
 *
 * Audio runs only while BOTH gates hold:
 * - armed: the paired Mac started a relay session (dial/answer
 *   `phone.action` carrying relaySessionId) and the backend is AOSP;
 * - call active: [EdgeLinkInCallService] reports a SIM call (per
 *   [PhoneCallReportPolicy]) in STATE_ACTIVE.
 *
 * Losing either gate stops the engine. Losing the secure channel disarms
 * immediately: the uplink stops and the call itself is left to the user
 * (nothing here ever hangs up).
 */
class GenericCallAudioSession(
    private val engine: CallAudioEngine,
    private val scope: CoroutineScope,
    private val sendMedia: suspend (PhoneRelayMediaBody) -> Unit,
    private val log: (String) -> Unit,
    private val clock: () -> Long = System::currentTimeMillis
) {
    private val mutex = Mutex()
    private var armedSessionId: String? = null
    private var callActive = false
    @Volatile private var runningSessionId: String? = null
    private var agentEpoch = 0
    private var lastControl = 0
    private var runningToken: Any? = null
    private var downlinkJob: Job? = null
    private var downlinkQueue: Channel<ByteArray>? = null
    private var downlinkSequence = 0
    private var uplinkFrames = 0
    private var uplinkRejected = 0

    val isRunning: Boolean
        get() = runningSessionId != null

    suspend fun arm(sessionId: String, reason: String) {
        mutex.withLock {
            if (armedSessionId == sessionId) {
                return@withLock
            }
            if (runningSessionId != null && runningSessionId != sessionId) {
                stopEngineLocked("rearmed")
            }
            armedSessionId = sessionId
            log("callaudio.android.armed sessionId=$sessionId reason=$reason callActive=$callActive")
            reconcileLocked("armed")
        }
    }

    suspend fun disarm(reason: String) {
        mutex.withLock {
            if (armedSessionId == null && runningSessionId == null) {
                return@withLock
            }
            log("callaudio.android.disarmed sessionId=${armedSessionId ?: "none"} reason=$reason")
            armedSessionId = null
            stopEngineLocked(reason)
        }
    }

    /**
     * The secure channel to the Mac is gone: stop the uplink (and capture)
     * right away. The call keeps running on the phone for the user.
     */
    suspend fun onSecureChannelLost(reason: String) {
        mutex.withLock {
            if (armedSessionId == null && runningSessionId == null) {
                return@withLock
            }
            log(
                "callaudio.android.uplink_stop reason=secure_channel_lost detail=$reason " +
                    "sessionId=${runningSessionId ?: armedSessionId ?: "none"} call_left_to_user=true"
            )
            armedSessionId = null
            stopEngineLocked("secure_channel_lost")
        }
    }

    suspend fun onCallActiveChanged(active: Boolean) {
        mutex.withLock {
            if (callActive == active) {
                return@withLock
            }
            callActive = active
            reconcileLocked(if (active) "call_active" else "call_inactive")
        }
    }

    // 只接受本次通話中遞增的控制序號，避免延遲抵達的暖機要求重新開啟音軌。
    suspend fun onAgentControl(body: PhoneRelayMediaBody, mutedForAgent: Boolean) {
        mutex.withLock {
            val seq = body.sequence ?: return
            if (seq <= lastControl || runningSessionId != body.sessionId ||
                body.kind != "status" || body.direction != PhoneRelayPcm.MAC_TO_ANDROID) return
            agentEpoch = when (body.event) {
                PhoneRelayPcm.EVENT_AGENT_RESET -> if (mutedForAgent) seq else return
                PhoneRelayPcm.EVENT_AGENT_STOP -> 0
                else -> return
            }
            lastControl = seq
            engine.resetUplink(agentEpoch)
        }
    }

    /** Uplink frame from the Mac. Never blocks; invalid or stale frames are dropped. */
    fun onUplinkMedia(body: PhoneRelayMediaBody) {
        val session = runningSessionId
        if (session == null || body.sessionId != session || body.direction != PhoneRelayPcm.MAC_TO_ANDROID) {
            return
        }
        val pcm = PhoneRelayPcm.decode(body)
        if (pcm == null) {
            uplinkRejected += 1
            if (uplinkRejected == 1 || uplinkRejected % 100 == 0) {
                log("callaudio.android.uplink_frame_rejected count=$uplinkRejected")
            }
            return
        }
        uplinkFrames += 1
        if (uplinkFrames == 1 || uplinkFrames % 250 == 0) {
            log("callaudio.android.uplink_in sessionId=$session frames=$uplinkFrames bytes=${pcm.size}")
        }
        engine.writeUplink(pcm)
    }

    private suspend fun reconcileLocked(trigger: String) {
        val armed = armedSessionId
        val shouldRun = armed != null && callActive
        if (shouldRun && runningSessionId == null) {
            startEngineLocked(armed!!, trigger)
        } else if (!shouldRun && runningSessionId != null) {
            stopEngineLocked(trigger)
        }
    }

    private suspend fun startEngineLocked(sessionId: String, trigger: String) {
        val token = Any()
        val queue = Channel<ByteArray>(capacity = 8, onBufferOverflow = BufferOverflow.DROP_OLDEST)
        val callbacks = object : CallAudioEngineCallbacks {
            override fun onDownlinkFrame(pcm: ByteArray) {
                if (runningToken === token) {
                    queue.trySend(pcm)
                }
            }

            override fun onEvent(event: String) {
                scope.launch { handleEngineEvent(token, sessionId, event) }
            }
        }
        lastControl = 0
        agentEpoch = 0
        runningSessionId = sessionId
        runningToken = token
        downlinkQueue = queue
        downlinkSequence = 0
        uplinkFrames = 0
        uplinkRejected = 0
        val failure = runCatching { engine.start(callbacks) }.getOrElse { error ->
            "engine_exception ${error.javaClass.simpleName}"
        }
        if (failure != null) {
            runningSessionId = null
            runningToken = null
            downlinkQueue = null
            queue.close()
            log("callaudio.android.start_failed sessionId=$sessionId trigger=$trigger reason=$failure")
            send(PhoneRelayPcm.status(sessionId, PhoneRelayPcm.EVENT_AUDIO_FAILED, failure.take(96), clock()))
            return
        }
        downlinkJob = scope.launch {
            for (pcm in queue) {
                downlinkSequence += 1
                if (downlinkSequence == 1 || downlinkSequence % 250 == 0) {
                    log("callaudio.android.downlink_out sessionId=$sessionId frames=$downlinkSequence bytes=${pcm.size}")
                }
                send(
                    PhoneRelayPcm.encode(
                        sessionId = sessionId,
                        direction = PhoneRelayPcm.ANDROID_TO_MAC,
                        pcm = pcm,
                        sequence = downlinkSequence,
                        ts = clock()
                    )
                )
            }
        }
        log("callaudio.android.started sessionId=$sessionId trigger=$trigger backend=aosp_telephony")
        send(PhoneRelayPcm.status(sessionId, PhoneRelayPcm.EVENT_DOWNLINK_STARTED, ts = clock()))
        send(PhoneRelayPcm.status(sessionId, PhoneRelayPcm.EVENT_UPLINK_READY, ts = clock()))
    }

    private suspend fun stopEngineLocked(reason: String) {
        val sessionId = runningSessionId ?: return
        runningSessionId = null
        runningToken = null
        downlinkQueue?.close()
        downlinkQueue = null
        downlinkJob?.cancel()
        downlinkJob = null
        runCatching { engine.stop(reason) }.onFailure { error ->
            log("callaudio.android.stop_failed reason=$reason error=${error.javaClass.simpleName}")
        }
        log(
            "callaudio.android.stopped sessionId=$sessionId reason=$reason " +
                "downlinkFrames=$downlinkSequence uplinkFrames=$uplinkFrames"
        )
        send(PhoneRelayPcm.status(sessionId, PhoneRelayPcm.EVENT_AUDIO_STOPPED, reason.take(96), clock()))
    }

    private suspend fun handleEngineEvent(token: Any, sessionId: String, event: String) {
        mutex.withLock {
            if (runningToken !== token) {
                // The engine's final report arrives after we already let go
                // of it; keep it for the record (counters only, no audio).
                if (event.startsWith("stopped:")) {
                    log("callaudio.android.engine_stopped sessionId=$sessionId event=$event")
                }
                return@withLock
            }
            log("callaudio.android.engine_event sessionId=$sessionId event=$event")
            when {
                event.startsWith("uplink_warm:") -> {
                    val epoch = event.substringAfter(':').toIntOrNull()
                    if (agentEpoch > 0 && epoch == agentEpoch) {
                        send(PhoneRelayPcm.status(sessionId, PhoneRelayPcm.EVENT_AGENT_WARM,
                            epoch.toString(), clock()))
                    }
                }
                event.startsWith("failed:") -> {
                    // The engine already tore itself down (fail-closed).
                    runningSessionId = null
                    runningToken = null
                    downlinkQueue?.close()
                    downlinkQueue = null
                    downlinkJob?.cancel()
                    downlinkJob = null
                    send(
                        PhoneRelayPcm.status(
                            sessionId,
                            PhoneRelayPcm.EVENT_AUDIO_FAILED,
                            event.removePrefix("failed:").take(96),
                            clock()
                        )
                    )
                }
                event.startsWith("uplink_failed:") -> send(
                    PhoneRelayPcm.status(
                        sessionId,
                        PhoneRelayPcm.EVENT_UPLINK_FAILED,
                        event.removePrefix("uplink_failed:").take(96),
                        clock()
                    )
                )
                else -> Unit
            }
        }
    }

    private suspend fun send(body: PhoneRelayMediaBody) {
        runCatching { sendMedia(body) }.onFailure { error ->
            log("callaudio.android.media_send_failed kind=${body.kind} error=${error.javaClass.simpleName}")
        }
    }
}
