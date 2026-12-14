package com.edgelink.app

import android.content.Context
import android.content.pm.PackageManager

/**
 * Which call-audio path carries a relayed SIM call between the phone and the
 * Mac.
 *
 * - [XIAOMI_MILINK]: the original path — MirrorCallService / MiLink RTSP/RTP
 *   bridged by [AndroidCallRelayBridge]. Behaviour is unchanged.
 * - [AOSP_TELEPHONY]: generic AOSP path used when the Xiaomi stack is absent:
 *   the root Shizuku service records `VOICE_DOWNLINK` and plays the uplink
 *   into an AudioTrack pinned at the TYPE_TELEPHONY output
 *   ([RootCallAudioEngine]); PCM rides `phone.relay.media` kind=pcm.
 * - [NONE]: neither is available; calls stay control-only (dial/answer/
 *   hangup/DTMF still work).
 */
enum class CallAudioBackend(val wireName: String) {
    XIAOMI_MILINK("xiaomi_milink"),
    AOSP_TELEPHONY("aosp_telephony"),
    NONE("none");

    companion object {
        /** Xiaomi Mirror (hosts MirrorCallService) — the MiLink call path needs it. */
        const val XIAOMI_MIRROR_PACKAGE = "com.xiaomi.mirror"

        /** Shizuku running as root (uid 0): CAPTURE_AUDIO_OUTPUT / MODIFY_PHONE_STATE pass. */
        private const val ROOT_UID = 0

        fun select(hasXiaomiMirror: Boolean, shizukuUid: Int?): CallAudioBackend =
            when {
                hasXiaomiMirror -> XIAOMI_MILINK
                shizukuUid == ROOT_UID -> AOSP_TELEPHONY
                else -> NONE
            }

        fun detect(context: Context): CallAudioBackend {
            val hasXiaomiMirror = runCatching {
                context.packageManager.getPackageInfo(XIAOMI_MIRROR_PACKAGE, 0)
                true
            }.getOrElse { error ->
                if (error !is PackageManager.NameNotFoundException) {
                    EdgeLinkLog.warn("callaudio.android.backend_probe_failed", error)
                }
                false
            }
            val shizukuUid = AndroidShizukuSupport.currentState().takeIf { it.canUse }?.uid
            return select(hasXiaomiMirror, shizukuUid)
        }
    }
}
