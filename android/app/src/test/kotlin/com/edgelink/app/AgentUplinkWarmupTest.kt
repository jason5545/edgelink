package com.edgelink.app

import com.edgelink.core.PhoneRelayPcm
import org.junit.Assert.*
import org.junit.Test

class AgentUplinkWarmupTest {
    @Test
    fun noSilenceOutsideAgentTurnAndAckRequiresPlaybackProgress() {
        val w = AgentUplinkWarmup()
        assertFalse(w.needsSilence(0, 0))
        w.reset(1)
        assertTrue(w.needsSilence(0, 0))
        assertFalse(w.needsSilence(3L * PhoneRelayPcm.FRAME_SAMPLES, 0))
        assertNull(w.confirmProgress(0, 0))
        assertEquals(1, w.confirmProgress(100, 0))
        assertNull(w.confirmProgress(200, 100))
        w.reset(2)
        assertEquals(2, w.confirmProgress(100, 0))
        w.reset(0)
        assertFalse(w.needsSilence(0, 0))
        assertNull(w.confirmProgress(300, 200))
    }

    @Test
    fun resetDropsOldSpeechAndSurvivesOverflow() {
        val q = CallUplinkQueue(2)
        q.offer(byteArrayOf(1))
        q.reset(3)
        q.offer(byteArrayOf(2))
        q.offer(byteArrayOf(3))
        assertFalse(q.offer(byteArrayOf(4)))
        val control = q.poll(0)!!
        assertEquals(CallAudioPipeProtocol.TYPE_RESET, control.type)
        assertEquals("3", control.payload.decodeToString())
        assertArrayEquals(byteArrayOf(3), q.poll(0)!!.payload)
        q.reset(0)
        assertEquals("0", q.poll(0)!!.payload.decodeToString())
        assertNull(q.poll(0))
    }

    @Test
    fun partialWriteResumesAtCorrectByteAndStallIsBounded() {
        val frame = ByteArray(1280)
        val offsets = mutableListOf<Int>()
        assertEquals(frame.size, writeCallFrame(frame) { offset, remaining ->
            offsets.add(offset)
            minOf(remaining, 640)
        })
        assertEquals(listOf(0,640), offsets)
        var attempts = 0
        assertEquals(0, writeCallFrame(frame) { _, _ -> attempts++; 0 })
        assertEquals(6, attempts)
        assertEquals(-1, writeCallFrame(frame) { _, _ -> -1 })
    }
}
