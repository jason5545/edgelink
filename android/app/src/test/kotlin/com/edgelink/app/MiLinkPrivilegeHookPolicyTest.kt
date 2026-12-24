package com.edgelink.app

import com.edgelink.XiaomiOnly
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.experimental.categories.Category

@Category(XiaomiOnly::class)
class MiLinkPrivilegeHookPolicyTest {
    @Test
    fun hooksOnlyMiLinkRuntimeProcess() {
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.milink.service",
                processName = "com.milink.runtime"
            )
        )

        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.milink.service",
                processName = "com.milink.service:audio"
            )
        )
        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.edgelink.app",
                processName = "com.edgelink.app"
            )
        )
    }

    @Test
    fun hooksMiLinkMainProcessForCastService() {
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.milink.service",
                processName = "com.milink.service"
            )
        )
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHookMainService(
                packageName = "com.milink.service",
                processName = "com.milink.service"
            )
        )

        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHookMainService(
                packageName = "com.milink.service",
                processName = "com.milink.runtime"
            )
        )
    }

    @Test
    fun hooksXiaomiMirrorMainProcessForPhoneContinuity() {
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.xiaomi.mirror",
                processName = "com.xiaomi.mirror"
            )
        )
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHookXiaomiMirror(
                packageName = "com.xiaomi.mirror",
                processName = "com.xiaomi.mirror"
            )
        )

        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHookXiaomiMirror(
                packageName = "com.xiaomi.mirror",
                processName = "com.xiaomi.mirror:remote"
            )
        )
        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHookXiaomiMirror(
                packageName = "com.milink.service",
                processName = "com.milink.service"
            )
        )
    }

    @Test
    fun noLongerHooksMiConnectService() {
        // The mi_connect permission hook existed only for the networking
        // metadata probe, which now runs through the root Shizuku service
        // instead, so the module must not load there anymore.
        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.xiaomi.mi_connect_service",
                processName = "com.xiaomi.mi_connect_service"
            )
        )
    }

    @Test
    fun hooksAudioMonitorForDistRpcRetry() {
        // The DAS lives in the audiomonitor process and drops
        // openSpeaker/openMicrophone RPCs when the channel to the remote
        // device is not up yet (setServiceForDevice → mRpcInt=null, no
        // retry); the replay hook must load there (live 2026-09-06 15:28:
        // whole call silent both ways on this race).
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.miui.audiomonitor",
                processName = "com.miui.audiomonitor"
            )
        )
        assertTrue(MiLinkPrivilegeHookPolicy.shouldHookAudioMonitor("com.miui.audiomonitor"))
        assertFalse(MiLinkPrivilegeHookPolicy.shouldHookAudioMonitor("com.miui.audioservice"))
    }

    @Test
    fun allowsOnlyKnownMirrorPhoneProviderMethods() {
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("getCallRelayService"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("queryRemoteDevices"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("openRemoteDeviceMirror"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("openRemoteDeviceMirrorByBtMac"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("performMirrorDeviceIconClick"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("startRemoteMainMirrorDisplay"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("showRelayData"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("syncRelayData"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("cancelRelayData"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("startMediaRelay"))
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("stopMediaRelay"))

        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("sendRemoteBroadcast"))
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("stopShare"))
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod(null))
    }

    @Test
    fun allowsOnlyEdgeLinkCallerPackage() {
        assertTrue(MiLinkPrivilegeHookPolicy.isAllowedCallerPackage("com.edgelink.app"))
        assertTrue(MiLinkPrivilegeHookPolicy.hasAllowedCallerPackage(arrayOf("com.edgelink.app")))

        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedCallerPackage("com.android.shell"))
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedCallerPackage("com.milink.service"))
        assertFalse(MiLinkPrivilegeHookPolicy.hasAllowedCallerPackage(arrayOf("com.android.shell")))
        assertFalse(MiLinkPrivilegeHookPolicy.hasAllowedCallerPackage(null))
    }

    @Test
    fun hooksMiShareConnectivityPackage() {
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHook(
                packageName = "com.miui.mishare.connectivity",
                processName = "com.miui.mishare.connectivity"
            )
        )
        assertTrue(
            MiLinkPrivilegeHookPolicy.shouldHookMiShare(
                packageName = "com.miui.mishare.connectivity",
                processName = "com.miui.mishare.connectivity"
            )
        )
        assertFalse(
            MiLinkPrivilegeHookPolicy.shouldHookMiShare(
                packageName = "com.miui.mishare",
                processName = "com.miui.mishare"
            )
        )
    }

    @Test
    fun keyboardPointerAndGlobalProviderStackIsGone() {
        // Mirror keyboard, pointer, and global keys all moved to the
        // official cast-channel route (ProtoKeyboard/ProtoMouse/
        // ProtoCommand), so the hook-side provider must not answer them
        // anymore.
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("edgeLinkKeyboard"))
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("edgeLinkPointer"))
        assertFalse(MiLinkPrivilegeHookPolicy.isAllowedMirrorPhoneProviderMethod("edgeLinkGlobal"))
    }

    @Test
    fun distAudioDirectFeedPortMatchesMacSide() {
        // LyraDistAudioUplink.directFeedPort on the Mac must carry the same
        // value — pinned there by LyraDistAudioWFDTests.
        assertEquals(45671, MiLinkPrivilegeHookPolicy.DIST_AUDIO_DIRECT_FEED_PORT)
    }

    @Test
    fun distAudioFeedFrameSizeAcceptsOnlyCipherBlocks() {
        // One datagram = one 20ms 16kHz mono PCM16 frame (640B) encrypted
        // as AES-128-ECB/PKCS7 → 656B.
        assertTrue(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(656))
        assertTrue(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(16))
        assertFalse(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(0))
        assertFalse(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(8))
        // The Mac's phys-sync sweep frames (141B and 140B Lyra mesh
        // packets) land on the port too and must be dropped.
        assertFalse(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(141))
        assertFalse(MiLinkPrivilegeHookPolicy.isDistAudioFeedFrameSize(140))
    }
}
