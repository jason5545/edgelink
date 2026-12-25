package com.edgelink.app

import com.edgelink.core.PhoneRelayMediaBody
import com.edgelink.core.PhoneRelayPcm
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

class GenericCallAudioSessionTest {
    private class FakeEngine(var startFailure: String? = null) : CallAudioEngine {
        var starts = 0
        val epochs = mutableListOf<Int>()
        override fun resetUplink(epoch: Int) { epochs.add(epoch) }
        val stops = CopyOnWriteArrayList<String>()
        val uplink = CopyOnWriteArrayList<ByteArray>()
        var callbacks: CallAudioEngineCallbacks? = null

        override suspend fun start(callbacks: CallAudioEngineCallbacks): String? {
            starts += 1
            if (startFailure != null) {
                return startFailure
            }
            this.callbacks = callbacks
            return null
        }

        override fun writeUplink(pcm: ByteArray) {
            uplink += pcm
        }

        override suspend fun stop(reason: String) {
            stops += reason
            callbacks = null
        }
    }

    private val sent = CopyOnWriteArrayList<PhoneRelayMediaBody>()
    private val logs = CopyOnWriteArrayList<String>()
    private val engine = FakeEngine()
    private val session = GenericCallAudioSession(
        engine = engine,
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined),
        sendMedia = { sent += it },
        log = { logs += it },
        clock = { 1L }
    )

    private fun statusEvents(): List<String> = sent.filter { it.kind == "status" }.map { it.event.orEmpty() }

    private fun uplinkBody(sessionId: String, pcm: ByteArray = ByteArray(PhoneRelayPcm.FRAME_BYTES)) =
        PhoneRelayPcm.encode(sessionId, PhoneRelayPcm.MAC_TO_ANDROID, pcm, 1, 0)

    @Test
    fun startsOnlyWhenArmedAndCallActive() = runBlocking {
        session.onCallActiveChanged(true)
        assertEquals("a SIM call alone must not start capture", 0, engine.starts)
        session.arm("s1", "dial")
        assertEquals(1, engine.starts)
        assertTrue(session.isRunning)
        assertEquals(listOf(PhoneRelayPcm.EVENT_DOWNLINK_STARTED, PhoneRelayPcm.EVENT_UPLINK_READY), statusEvents())
    }

    @Test
    fun armWithoutActiveCallWaits() = runBlocking {
        session.arm("s1", "dial")
        assertEquals(0, engine.starts)
        session.onCallActiveChanged(true)
        assertEquals(1, engine.starts)
    }

    @Test
    fun repeatedStartAndStopAreIdempotent() = runBlocking {
        session.arm("s1", "dial")
        session.arm("s1", "dial_result")
        session.onCallActiveChanged(true)
        session.onCallActiveChanged(true)
        assertEquals(1, engine.starts)
        session.disarm("hangup")
        session.disarm("hangup_result")
        assertEquals(listOf("hangup"), engine.stops.toList())
        assertFalse(session.isRunning)
    }

    @Test
    fun callEndStopsEngine() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        session.onCallActiveChanged(false)
        assertEquals(listOf("call_inactive"), engine.stops.toList())
        assertEquals(PhoneRelayPcm.EVENT_AUDIO_STOPPED, statusEvents().last())
    }

    @Test
    fun secureChannelLossStopsUplinkAndDoesNotRestart() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        session.onSecureChannelLost("relay_disconnected")
        assertEquals(listOf("secure_channel_lost"), engine.stops.toList())
        assertTrue(logs.any { it.startsWith("callaudio.android.uplink_stop reason=secure_channel_lost") })
        // Uplink frames that straggle in afterwards are dropped.
        session.onUplinkMedia(uplinkBody("s1"))
        assertTrue(engine.uplink.isEmpty())
        // The call is still active, but without a new Mac relay start nothing resumes.
        session.onCallActiveChanged(false)
        session.onCallActiveChanged(true)
        assertEquals(1, engine.starts)
    }

    @Test
    fun rearmWithNewSessionRestarts() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        session.arm("s2", "answer")
        assertEquals(listOf("rearmed"), engine.stops.toList())
        assertEquals(2, engine.starts)
    }

    @Test
    fun uplinkOnlyAcceptsValidFramesForTheRunningSession() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        val pcm = ByteArray(PhoneRelayPcm.FRAME_BYTES) { 3 }
        session.onUplinkMedia(uplinkBody("s1", pcm))
        session.onUplinkMedia(uplinkBody("other", pcm))
        session.onUplinkMedia(uplinkBody("s1", pcm).copy(direction = PhoneRelayPcm.ANDROID_TO_MAC))
        session.onUplinkMedia(uplinkBody("s1", pcm).copy(sampleRate = 8_000))
        assertEquals(1, engine.uplink.size)
        assertArrayEquals(pcm, engine.uplink.single())
    }

    @Test
    fun downlinkFramesBecomePcmEnvelopes() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        val frame = ByteArray(PhoneRelayPcm.FRAME_BYTES) { 9 }
        engine.callbacks!!.onDownlinkFrame(frame)
        val media = sent.filter { it.kind == PhoneRelayPcm.KIND }
        assertEquals(1, media.size)
        assertEquals(PhoneRelayPcm.ANDROID_TO_MAC, media.single().direction)
        assertEquals("s1", media.single().sessionId)
        assertArrayEquals(frame, PhoneRelayPcm.decode(media.single()))
    }

    @Test
    fun engineFailClosedIsReportedAndClearsRunningState() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        engine.callbacks!!.onEvent("failed:downlink_not_telephony")
        assertFalse(session.isRunning)
        val failure = sent.last()
        assertEquals(PhoneRelayPcm.EVENT_AUDIO_FAILED, failure.event)
        assertEquals("downlink_not_telephony", failure.detail)
    }

    @Test
    fun uplinkFailureKeepsDownlinkRunning() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        engine.callbacks!!.onEvent("uplink_failed:uplink_head_stalled")
        assertTrue(session.isRunning)
        assertEquals(PhoneRelayPcm.EVENT_UPLINK_FAILED, sent.last().event)
        assertEquals("uplink_head_stalled", sent.last().detail)
    }

    @Test
    fun staleEventsFromAPreviousEngineAreIgnored() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        val oldCallbacks = engine.callbacks!!
        session.arm("s2", "answer")
        oldCallbacks.onEvent("failed:downlink_read_failed")
        assertTrue(session.isRunning)
    }

    @Test
    fun startFailureIsReportedWithoutRunning() = runBlocking {
        engine.startFailure = "not_in_call mode=0"
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        assertFalse(session.isRunning)
        assertEquals(PhoneRelayPcm.EVENT_AUDIO_FAILED, sent.last().event)
        assertEquals("not_in_call mode=0", sent.last().detail)
    }

    @Test
    fun onlyCurrentMutedAgentCanWarmAndOnlyCurrentEpochCanAcknowledge() = runBlocking {
        session.arm("s1", "dial")
        session.onCallActiveChanged(true)
        val start = PhoneRelayMediaBody(sessionId = "s1", direction = PhoneRelayPcm.MAC_TO_ANDROID,
            kind = "status", sequence = 1, event = PhoneRelayPcm.EVENT_AGENT_RESET, ts = 0)
        session.onAgentControl(start, false)
        session.onAgentControl(start.copy(sessionId = "old"), true)
        session.onAgentControl(start.copy(direction = PhoneRelayPcm.ANDROID_TO_MAC), true)
        assertTrue(engine.epochs.isEmpty())
        session.onAgentControl(start, true)
        session.onAgentControl(start.copy(sequence = 2), true)
        engine.callbacks!!.onEvent("uplink_warm:1")
        engine.callbacks!!.onEvent("uplink_warm:2")
        session.onAgentControl(start.copy(sequence = 3, event = PhoneRelayPcm.EVENT_AGENT_STOP), false)
        engine.callbacks!!.onEvent("uplink_warm:2")
        session.onAgentControl(start, true)
        session.onSecureChannelLost("test")
        session.onAgentControl(start.copy(sequence = 4), true)
        assertEquals(listOf(1, 2, 0), engine.epochs)
        assertEquals(listOf("2"), sent.filter { it.event == PhoneRelayPcm.EVENT_AGENT_WARM }.map { it.detail })
    }
}
