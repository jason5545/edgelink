package com.edgelink.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** docs/test-vectors/phone-relay-pcm-v1.json — keep in sync with the Swift test. */
class PhoneRelayPcmTest {
    private val vectorJson = """
        {"t":"phone.relay.media","b":{"sessionId":"s-1","direction":"android_to_mac","kind":"pcm","codec":"pcm_s16le","sampleRate":16000,"channels":1,"dataBase64":"AAABAP///38=","bytes":8,"sequence":1,"ts":1765700000000}}
    """.trimIndent()
    private val vectorPcm = byteArrayOf(0x00, 0x00, 0x01, 0x00, 0xff.toByte(), 0xff.toByte(), 0xff.toByte(), 0x7f)

    private fun vectorBody(): PhoneRelayMediaBody =
        EnvelopeCodec.decode<PhoneRelayMediaBody>(vectorJson.encodeToByteArray()).b

    @Test
    fun decodesTestVector() {
        assertArrayEquals(vectorPcm, PhoneRelayPcm.decode(vectorBody()))
    }

    @Test
    fun encodeMatchesTestVectorFields() {
        val body = PhoneRelayPcm.encode("s-1", PhoneRelayPcm.ANDROID_TO_MAC, vectorPcm, 1, 1_765_700_000_000)
        val expected = vectorBody()
        assertEquals(expected.dataBase64, body.dataBase64)
        assertEquals(expected.codec, body.codec)
        assertEquals(expected.sampleRate, body.sampleRate)
        assertEquals(expected.channels, body.channels)
        assertEquals(expected.bytes, body.bytes)
        assertEquals(expected.kind, body.kind)
        // Round trip through the real envelope codec.
        val bytes = EnvelopeCodec.encode(EnvelopeTypes.PHONE_RELAY_MEDIA, body)
        assertArrayEquals(vectorPcm, PhoneRelayPcm.decode(EnvelopeCodec.decode<PhoneRelayMediaBody>(bytes).b))
    }

    @Test
    fun rejectsMalformedFrames() {
        val base = vectorBody()
        assertNull(PhoneRelayPcm.decode(base.copy(sampleRate = 8_000)))
        assertNull(PhoneRelayPcm.decode(base.copy(dataBase64 = "AAAB", bytes = 3)))
        assertNull(PhoneRelayPcm.decode(base.copy(bytes = 6)))
        assertNull(PhoneRelayPcm.decode(base.copy(codec = "opus")))
        assertNull(PhoneRelayPcm.decode(base.copy(channels = 2)))
        assertNull(PhoneRelayPcm.decode(base.copy(kind = "rtp")))
        assertNull(PhoneRelayPcm.decode(base.copy(dataBase64 = "!!notbase64!!")))
        val oversized = ByteArray(PhoneRelayPcm.MAX_FRAME_BYTES + 2)
        val encoded = java.util.Base64.getEncoder().encodeToString(oversized)
        assertNull(PhoneRelayPcm.decode(base.copy(dataBase64 = encoded, bytes = oversized.size)))
    }

    @Test
    fun nominalFrameIsFortyMilliseconds() {
        assertEquals(640, PhoneRelayPcm.FRAME_SAMPLES)
        assertEquals(1_280, PhoneRelayPcm.FRAME_BYTES)
        val frame = ByteArray(PhoneRelayPcm.FRAME_BYTES) { it.toByte() }
        val body = PhoneRelayPcm.encode("s", PhoneRelayPcm.MAC_TO_ANDROID, frame, 7, 0)
        assertArrayEquals(frame, PhoneRelayPcm.decode(body))
    }

    @Test(expected = IllegalArgumentException::class)
    fun encodeRefusesOddLength() {
        PhoneRelayPcm.encode("s", PhoneRelayPcm.ANDROID_TO_MAC, ByteArray(3), 1, 0)
    }
}
