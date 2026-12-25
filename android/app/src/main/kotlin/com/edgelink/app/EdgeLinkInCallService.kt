package com.edgelink.app

import android.os.Build
import android.telecom.Call
import android.telecom.InCallService
import android.telecom.TelecomManager
import com.edgelink.core.PhoneCallStatusBody
import java.time.Instant
import java.util.IdentityHashMap

private const val PHONE_DTMF_TONE_DURATION_MS = 180L
private const val PHONE_DTMF_TONE_GAP_MS = 120L
private const val PHONE_DTMF_SEQUENCE_PAUSE_MS = 650L
private const val EXTRA_CALL_RELAYED = "telecomm.EXTRA_CALL_RELAYED"
private const val EXTRA_RELAY_DEVICE_ID = "telecomm.EXTRA_RELAY_DEVICE_ID"

class EdgeLinkInCallService : InCallService() {
    override fun onCreate() {
        super.onCreate()
        activeService = this
    }

    override fun onCallAdded(call: Call) {
        super.onCallAdded(call)
        activeService = this
        EdgeLinkLog.configure(applicationContext)
        DistAudioConnector.appContext = applicationContext
        EdgeLinkInCallCallStore.telecomManager =
            applicationContext.getSystemService(TelecomManager::class.java)
        // After a reboot MIUI keeps com.milink.service dead and TeleService
        // never sees the Mac as a relay device; re-register the route with
        // root on every call so the first dial after a reboot can relay too.
        RelayRouteRegistrar.ensureRegistered(applicationContext)
        runCatching {
            EdgeLinkForegroundService.ensureStarted(applicationContext)
        }.onFailure { error ->
            EdgeLinkLog.warn("phone.android.incall_service_start_foreground_failed", error)
        }
        EdgeLinkInCallCallStore.add(call)
    }

    override fun onCallRemoved(call: Call) {
        EdgeLinkInCallCallStore.remove(call, "removed")
        super.onCallRemoved(call)
    }

    override fun onDestroy() {
        if (activeService === this) {
            activeService = null
        }
        agentMuted = false
        EdgeLinkInCallCallStore.clear()
        super.onDestroy()
    }

    companion object {
        @Volatile
        private var callsIdleListener: ((String) -> Unit)? = null
        @Volatile
        private var callStatusListener: ((PhoneCallStatusBody) -> Unit)? = null
        @Volatile
        private var activeService: EdgeLinkInCallService? = null
        /** The phone mic was muted for an agent-driven call (Mac agent bridge). */
        @Volatile
        private var agentMuted = false

        fun isMutedForAgent(): Boolean = agentMuted

        fun setCallsIdleListener(listener: ((String) -> Unit)?) {
            callsIdleListener = listener
        }

        fun setCallStatusListener(listener: ((PhoneCallStatusBody) -> Unit)?) {
            callStatusListener = listener
        }

        internal fun notifyCallsIdle(reason: String) {
            callsIdleListener?.invoke(reason)
        }

        internal fun notifyCallStatus(status: PhoneCallStatusBody) {
            callStatusListener?.invoke(status)
        }

        fun sendDtmfSequence(sequence: String): ShizukuOperationResult =
            EdgeLinkInCallCallStore.sendDtmfSequence(sequence)

        fun diagnosticState(): String =
            EdgeLinkInCallCallStore.diagnosticState()

        fun hasOngoingCall(): Boolean =
            EdgeLinkInCallCallStore.hasOngoingCall()

        /**
         * Mutes/unmutes the phone microphone through Telecom while an agent
         * speaks for the user, so room sound does not mix into the uplink.
         * Only for an ongoing call; Telecom resets mute when calls end.
         */
        fun setAgentMute(muted: Boolean): ShizukuOperationResult {
            val service = activeService
                ?: return ShizukuOperationResult(false, "phone:mute no_incall_service")
            if (!EdgeLinkInCallCallStore.hasOngoingCall()) {
                return ShizukuOperationResult(false, "phone:mute no_active_call")
            }
            return runCatching {
                service.setMuted(muted)
                agentMuted = muted
                ShizukuOperationResult(true, "phone:mute muted=$muted")
            }.getOrElse { error ->
                ShizukuOperationResult(false, "phone:mute failed=${error.javaClass.simpleName}")
            }
        }

        /** Gives the mic back to the user if an agent had muted it. */
        fun clearAgentMute(reason: String) {
            if (!agentMuted) {
                return
            }
            val result = setAgentMute(false)
            agentMuted = false
            EdgeLinkLog.info("phone.android.agent_mute_cleared reason=$reason success=${result.success}")
        }

        /** A SIM call (per [PhoneCallReportPolicy]) is in STATE_ACTIVE. */
        fun hasActiveCall(): Boolean =
            EdgeLinkInCallCallStore.hasActiveReportableCall()
    }
}

private object EdgeLinkInCallCallStore {
    private val lock = Any()

    /** 連續 dtmf action 共用這把鎖，確保依序播放、不會同時 playDtmfTone。 */
    private val dtmfLock = Any()

    @Volatile
    var telecomManager: TelecomManager? = null

    private class TrackedCall(
        val callback: Call.Callback,
        var reportable: Boolean
    )

    private val calls = IdentityHashMap<Call, TrackedCall>()

    fun add(call: Call) {
        val tracked = TrackedCall(
            callback = object : Call.Callback() {
                override fun onStateChanged(call: Call, state: Int) {
                    EdgeLinkLog.info("phone.android.incall_service state=$state calls=${callStatesSummary()}")
                    val reportable = refreshReportable(call)
                    if (reportable) {
                        EdgeLinkInCallService.notifyCallStatus(callStatusBody(call, "state_changed"))
                    }
                    if (state == Call.STATE_ACTIVE && reportable) {
                        val extras = call.details?.extras
                        if (extras?.getBoolean(EXTRA_CALL_RELAYED) == true) {
                            val deviceId = extras.getString(EXTRA_RELAY_DEVICE_ID).orEmpty()
                            if (deviceId.isNotEmpty()) {
                                DistAudioConnector.appContext?.let { context ->
                                    DistAudioConnector.onRelayedCallActive(context, deviceId)
                                }
                            }
                        }
                    }
                    if (state == Call.STATE_DISCONNECTED) {
                        val deviceId = call.details?.extras?.getString(EXTRA_RELAY_DEVICE_ID)
                        DistAudioConnector.onCallEnded(deviceId)
                        remove(call, "disconnected")
                    }
                }

                override fun onDetailsChanged(call: Call, details: Call.Details) {
                    EdgeLinkLog.info("phone.android.incall_service details state=${call.state} calls=${callStatesSummary()}")
                    if (refreshReportable(call)) {
                        EdgeLinkInCallService.notifyCallStatus(callStatusBody(call, "details_changed"))
                    }
                }
            },
            reportable = false
        )
        synchronized(lock) {
            calls[call] = tracked
        }
        call.registerCallback(tracked.callback)
        EdgeLinkLog.info("phone.android.incall_service call_added state=${call.state} calls=${callStatesSummary()}")
        if (refreshReportable(call)) {
            EdgeLinkInCallService.notifyCallStatus(callStatusBody(call, "added"))
        }
    }

    // A call becomes reportable once Telecom exposes SIM/account details that
    // classify it as telephony; never downgrade (details can transiently be
    // incomplete on later callbacks).
    private fun refreshReportable(call: Call): Boolean {
        val tracked = synchronized(lock) { calls[call] } ?: return false
        if (!tracked.reportable && PhoneCallReportPolicy.shouldReport(call.details, telecomManager)) {
            tracked.reportable = true
        }
        if (!tracked.reportable) {
            val accountPackage = call.details?.accountHandle?.componentName?.packageName ?: "unknown"
            EdgeLinkLog.info("phone.android.incall_service_suppressed state=${call.state} account=$accountPackage")
        }
        return tracked.reportable
    }

    fun remove(call: Call, reason: String) {
        val (tracked, reportableRemaining) = synchronized(lock) {
            calls.remove(call) to calls.values.any { it.reportable }
        }
        tracked?.let { runCatching { call.unregisterCallback(it.callback) } }
        EdgeLinkLog.info("phone.android.incall_service call_removed reason=$reason calls=${callStatesSummary()}")
        if (tracked?.reportable == true) {
            EdgeLinkInCallService.notifyCallStatus(callStatusBody(call, reason, removed = true))
            if (!reportableRemaining) {
                EdgeLinkInCallService.notifyCallsIdle(reason)
            }
        }
    }

    fun clear() {
        val snapshot = synchronized(lock) {
            val entries = calls.entries.map { it.key to it.value }
            calls.clear()
            entries
        }
        snapshot.forEach { (call, tracked) ->
            runCatching { call.unregisterCallback(tracked.callback) }
        }
        EdgeLinkLog.info("phone.android.incall_service cleared")
        if (snapshot.any { it.second.reportable }) {
            EdgeLinkInCallService.notifyCallStatus(
                PhoneCallStatusBody(
                    callId = "all",
                    state = "ended",
                    reason = "cleared",
                    ts = Instant.now().epochSecond
                )
            )
        }
    }

    fun sendDtmfSequence(sequence: String): ShizukuOperationResult {
        val call = activeCall()
            ?: return ShizukuOperationResult(
                success = false,
                message = "phone:dtmf no_active_call ${diagnosticState()}"
            )
        return runCatching {
            // 整個播放迴圈共用 dtmfLock，連續 dtmf action 依序播完才放行下一個。
            synchronized(dtmfLock) {
                var sent = 0
                for ((index, tone) in sequence.withIndex()) {
                    if (tone == ',') {
                        Thread.sleep(PHONE_DTMF_SEQUENCE_PAUSE_MS)
                        continue
                    }
                    if (!PhoneDtmfKeyMapper.isTone(tone)) {
                        return@runCatching ShizukuOperationResult(
                            success = false,
                            message = "phone:dtmf invalid_tone"
                        )
                    }
                    call.playDtmfTone(tone)
                    Thread.sleep(PHONE_DTMF_TONE_DURATION_MS)
                    call.stopDtmfTone()
                    sent += 1
                    if (index < sequence.lastIndex) {
                        Thread.sleep(PHONE_DTMF_TONE_GAP_MS)
                    }
                }
                if (sent == 0) {
                    ShizukuOperationResult(success = false, message = "phone:dtmf empty")
                } else {
                    ShizukuOperationResult(success = true, message = "phone:dtmf incall_service count=$sent")
                }
            }
        }.getOrElse { error ->
            runCatching { call.stopDtmfTone() }
            ShizukuOperationResult(
                success = false,
                message = "phone:dtmf incall_service_failed=${error.javaClass.simpleName}:${error.message.orEmpty()}"
            )
        }
    }

    fun diagnosticState(): String = "states=${callStatesSummary()}"

    fun hasOngoingCall(): Boolean {
        val snapshot = synchronized(lock) {
            calls.entries.filter { it.value.reportable }.map { it.key }
        }
        return snapshot.any { call ->
            when (call.state) {
                Call.STATE_ACTIVE,
                Call.STATE_DIALING,
                Call.STATE_CONNECTING,
                Call.STATE_RINGING,
                Call.STATE_HOLDING -> true
                else -> false
            }
        }
    }

    fun hasActiveReportableCall(): Boolean {
        val snapshot = synchronized(lock) {
            calls.entries.filter { it.value.reportable }.map { it.key }
        }
        return snapshot.any { it.state == Call.STATE_ACTIVE }
    }

    private fun activeCall(): Call? {
        val snapshot = synchronized(lock) {
            calls.entries.filter { it.value.reportable }.map { it.key }
        }
        return snapshot.firstOrNull { it.state == Call.STATE_ACTIVE }
            ?: snapshot.firstOrNull { it.state == Call.STATE_DIALING || it.state == Call.STATE_CONNECTING }
    }

    private fun callStatusBody(call: Call, reason: String, removed: Boolean = false): PhoneCallStatusBody {
        val state = if (removed) "ended" else call.state.callStateName()
        val details = call.details
        val handle = details?.handle?.schemeSpecificPart
            ?: details?.handle?.toString()?.takeIf { it.isNotBlank() }
        val displayName = details?.callerDisplayName?.takeIf { it.isNotBlank() }
        return PhoneCallStatusBody(
            callId = "call-${System.identityHashCode(call).toString(16)}",
            state = state,
            handle = handle?.takeIf { it.length <= MAX_CALL_HANDLE_CHARS },
            displayName = displayName?.takeIf { it.length <= MAX_CALL_DISPLAY_NAME_CHARS },
            direction = details.callDirectionName(),
            canAnswer = call.state == Call.STATE_RINGING,
            canHangUp = !removed && call.state != Call.STATE_DISCONNECTED,
            isActive = call.state == Call.STATE_ACTIVE,
            reason = reason,
            ts = Instant.now().epochSecond
        )
    }

    private fun Int.callStateName(): String =
        when (this) {
            Call.STATE_NEW -> "new"
            Call.STATE_RINGING -> "ringing"
            Call.STATE_DIALING -> "dialing"
            Call.STATE_CONNECTING -> "connecting"
            Call.STATE_ACTIVE -> "active"
            Call.STATE_HOLDING -> "held"
            Call.STATE_DISCONNECTED -> "disconnected"
            Call.STATE_DISCONNECTING -> "disconnecting"
            Call.STATE_SELECT_PHONE_ACCOUNT -> "select_phone_account"
            else -> "unknown_$this"
        }

    private fun Call.Details?.callDirectionName(): String? {
        if (this == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return null
        }
        return when (callDirection) {
            Call.Details.DIRECTION_INCOMING -> "incoming"
            Call.Details.DIRECTION_OUTGOING -> "outgoing"
            Call.Details.DIRECTION_UNKNOWN -> "unknown"
            else -> "unknown_$callDirection"
        }
    }

    private fun callStatesSummary(): String {
        val states = synchronized(lock) { calls.keys.map { it.state } }
        return if (states.isEmpty()) {
            "none"
        } else {
            states.joinToString(",")
        }
    }

    private const val MAX_CALL_HANDLE_CHARS = 80
    private const val MAX_CALL_DISPLAY_NAME_CHARS = 120
}
