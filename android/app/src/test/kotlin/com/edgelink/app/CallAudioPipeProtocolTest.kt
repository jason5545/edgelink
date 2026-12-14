package com.edgelink.app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream

class CallAudioPipeProtocolTest {
    @Test
    fun roundTripsFramesInOrder() {
        val buffer = ByteArrayOutputStream()
        val out = DataOutputStream(buffer)
        val pcm = ByteArray(1_280) { it.toByte() }
        CallAudioPipeProtocol.write(out, CallAudioPipeProtocol.TYPE_EVENT, "start:ok".encodeToByteArray())
        CallAudioPipeProtocol.write(out, CallAudioPipeProtocol.TYPE_PCM, pcm)
        CallAudioPipeProtocol.write(out, CallAudioPipeProtocol.TYPE_STOP, ByteArray(0))
        val input = DataInputStream(ByteArrayInputStream(buffer.toByteArray()))
        val first = CallAudioPipeProtocol.read(input)!!
        assertEquals(CallAudioPipeProtocol.TYPE_EVENT, first.type)
        assertEquals("start:ok", first.payload.decodeToString())
        val second = CallAudioPipeProtocol.read(input)!!
        assertEquals(CallAudioPipeProtocol.TYPE_PCM, second.type)
        assertArrayEquals(pcm, second.payload)
        assertEquals(CallAudioPipeProtocol.TYPE_STOP, CallAudioPipeProtocol.read(input)!!.type)
        assertNull("clean EOF", CallAudioPipeProtocol.read(input))
    }

    @Test(expected = IllegalStateException::class)
    fun rejectsOversizedFrame() {
        val bytes = byteArrayOf(CallAudioPipeProtocol.TYPE_PCM.toByte(), 0xff.toByte(), 0xff.toByte())
        CallAudioPipeProtocol.read(DataInputStream(ByteArrayInputStream(bytes)))
    }

    @Test(expected = IllegalArgumentException::class)
    fun refusesToWriteOversizedFrame() {
        CallAudioPipeProtocol.write(
            DataOutputStream(ByteArrayOutputStream()),
            CallAudioPipeProtocol.TYPE_PCM,
            ByteArray(CallAudioPipeProtocol.MAX_PAYLOAD + 1)
        )
    }
}
