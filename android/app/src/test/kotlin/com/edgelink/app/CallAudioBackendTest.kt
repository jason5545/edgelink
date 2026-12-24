package com.edgelink.app

import android.media.AudioRecord
import com.edgelink.XiaomiOnly
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.experimental.categories.Category

class CallAudioBackendTest {
    @Category(XiaomiOnly::class)
    @Test
    fun xiaomiMirrorKeepsTheMiLinkPath() {
        assertEquals(CallAudioBackend.XIAOMI_MILINK, CallAudioBackend.select(hasXiaomiMirror = true, shizukuUid = 0))
        assertEquals(CallAudioBackend.XIAOMI_MILINK, CallAudioBackend.select(hasXiaomiMirror = true, shizukuUid = null))
    }

    @Test
    fun nonXiaomiWithRootShizukuUsesAosp() {
        assertEquals(CallAudioBackend.AOSP_TELEPHONY, CallAudioBackend.select(hasXiaomiMirror = false, shizukuUid = 0))
    }

    @Test
    fun withoutRootThereIsNoAudioBackend() {
        // Shizuku as shell (uid 2000) lacks CAPTURE_AUDIO_OUTPUT for VOICE_DOWNLINK.
        assertEquals(CallAudioBackend.NONE, CallAudioBackend.select(hasXiaomiMirror = false, shizukuUid = 2_000))
        assertEquals(CallAudioBackend.NONE, CallAudioBackend.select(hasXiaomiMirror = false, shizukuUid = null))
    }
}

class CallAudioRouteGuardTest {
    private val telephony = CallAudioRouteGuard.TELEPHONY_DEVICE_TYPE

    @Test
    fun downlinkMustRecordFromTelephony() {
        assertEquals(
            CallAudioRouteGuard.Verdict.OK,
            CallAudioRouteGuard.downlink(telephony, AudioRecord.RECORDSTATE_RECORDING)
        )
        assertEquals(
            CallAudioRouteGuard.Verdict.NOT_TELEPHONY,
            CallAudioRouteGuard.downlink(15, AudioRecord.RECORDSTATE_RECORDING) // built-in mic
        )
        assertEquals(
            CallAudioRouteGuard.Verdict.NOT_TELEPHONY,
            CallAudioRouteGuard.downlink(null, AudioRecord.RECORDSTATE_RECORDING)
        )
        assertEquals(
            CallAudioRouteGuard.Verdict.NOT_RECORDING,
            CallAudioRouteGuard.downlink(telephony, AudioRecord.RECORDSTATE_STOPPED)
        )
    }

    @Test
    fun uplinkMustRouteToTelephonyAndAdvance() {
        assertEquals(CallAudioRouteGuard.Verdict.OK, CallAudioRouteGuard.uplink(telephony, 16_000, 0, 16_000))
        assertEquals(
            CallAudioRouteGuard.Verdict.NOT_TELEPHONY,
            CallAudioRouteGuard.uplink(2, 16_000, 0, 16_000) // built-in speaker
        )
        assertEquals(
            CallAudioRouteGuard.Verdict.HEAD_STALLED,
            CallAudioRouteGuard.uplink(telephony, 16_000, 16_000, 640)
        )
        // Nothing written since the last check: an idle head is not a stall.
        assertEquals(CallAudioRouteGuard.Verdict.OK, CallAudioRouteGuard.uplink(telephony, 16_000, 16_000, 0))
        assertEquals("uplink_head_stalled", CallAudioRouteGuard.reason("uplink", CallAudioRouteGuard.Verdict.HEAD_STALLED))
    }
}
