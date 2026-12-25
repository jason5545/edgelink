package com.edgelink.core

import java.util.Base64

/**
 * Generic AOSP call-audio frames carried in `phone.relay.media` (kind=pcm).
 *
 * Wire format (docs/protocol.md「通用 AOSP 通話音訊」): raw PCM s16le, 16 kHz,
 * mono, 40 ms per envelope (640 samples / 1280 bytes), base64 in dataBase64.
 * Both directions use the same shape; direction tells who produced it.
 *
 * 40 ms rather than 20 ms halves the per-message overhead on the relay
 * Durable Object (25 envelopes/s per direction instead of 50) for 20 ms of
 * extra framing latency; raw PCM (32 KB/s) is far below every transport
 * limit, so no codec is needed.
 */
object PhoneRelayPcm {
    const val KIND = "pcm"
    const val CODEC = "pcm_s16le"
    const val SAMPLE_RATE = 16_000
    const val CHANNELS = 1
    const val FRAME_MS = 40
    const val FRAME_SAMPLES = SAMPLE_RATE * FRAME_MS / 1_000
    const val FRAME_BYTES = FRAME_SAMPLES * 2

    /** Upper bound for one decoded frame (150 ms) — anything bigger is rejected. */
    const val MAX_FRAME_BYTES = SAMPLE_RATE * 150 / 1_000 * 2

    const val ANDROID_TO_MAC = "android_to_mac"
    const val MAC_TO_ANDROID = "mac_to_android"

    // kind=status events emitted by the Android generic backend.
    const val EVENT_DOWNLINK_STARTED = "pcm_downlink_started"
    const val EVENT_UPLINK_READY = "pcm_uplink_ready"
    const val EVENT_AGENT_RESET = "pcm_agent_reset"
    const val EVENT_AGENT_STOP = "pcm_agent_stop"
    const val EVENT_AGENT_WARM = "pcm_agent_warm"
    const val EVENT_AUDIO_STOPPED = "pcm_audio_stopped"
    const val EVENT_AUDIO_FAILED = "pcm_audio_failed"
    /** Uplink refused or stalled (fail-closed); downlink keeps running. */
    const val EVENT_UPLINK_FAILED = "pcm_uplink_failed"

    fun encode(
        sessionId: String,
        direction: String,
        pcm: ByteArray,
        sequence: Int,
        ts: Long
    ): PhoneRelayMediaBody {
        require(isValidPcmLength(pcm.size)) { "invalid pcm frame length ${pcm.size}" }
        return PhoneRelayMediaBody(
            sessionId = sessionId,
            direction = direction,
            kind = KIND,
            dataBase64 = Base64.getEncoder().encodeToString(pcm),
            bytes = pcm.size,
            sequence = sequence,
            ts = ts,
            codec = CODEC,
            sampleRate = SAMPLE_RATE,
            channels = CHANNELS
        )
    }

    /** Returns the PCM payload, or null when the body is not a valid pcm frame. */
    fun decode(body: PhoneRelayMediaBody): ByteArray? {
        if (body.kind != KIND ||
            body.codec != CODEC ||
            body.sampleRate != SAMPLE_RATE ||
            body.channels != CHANNELS
        ) {
            return null
        }
        val encoded = body.dataBase64 ?: return null
        // Reject before decoding so an oversized frame never allocates.
        if (encoded.length > (MAX_FRAME_BYTES + 2) / 3 * 4) {
            return null
        }
        val pcm = runCatching { Base64.getDecoder().decode(encoded) }.getOrNull() ?: return null
        if (!isValidPcmLength(pcm.size)) {
            return null
        }
        if (body.bytes != null && body.bytes != pcm.size) {
            return null
        }
        return pcm
    }

    fun status(sessionId: String, event: String, detail: String? = null, ts: Long): PhoneRelayMediaBody =
        PhoneRelayMediaBody(
            sessionId = sessionId,
            direction = ANDROID_TO_MAC,
            kind = "status",
            event = event,
            ts = ts,
            detail = detail
        )

    fun isValidPcmLength(length: Int): Boolean =
        length in 2..MAX_FRAME_BYTES && length % 2 == 0
}
