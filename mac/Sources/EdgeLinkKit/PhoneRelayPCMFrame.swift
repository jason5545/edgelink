import Foundation

/// Generic AOSP call-audio frames carried in `phone.relay.media` (kind=pcm).
///
/// Wire format (docs/protocol.md「通用 AOSP 通話音訊」): raw PCM s16le, 16 kHz,
/// mono, 40 ms per envelope (640 samples / 1280 bytes), base64 in
/// `dataBase64`. Mirrors Android's `PhoneRelayPcm`; both sides are pinned to
/// docs/test-vectors/phone-relay-pcm-v1.json.
public enum PhoneRelayPCMFrame {
    public static let kind = "pcm"
    public static let codec = "pcm_s16le"
    public static let sampleRate = 16_000
    public static let channels = 1
    public static let frameMilliseconds = 40
    public static let frameSamples = sampleRate * frameMilliseconds / 1_000
    public static let frameBytes = frameSamples * 2
    /// Upper bound for one decoded frame (150 ms).
    public static let maxFrameBytes = sampleRate * 150 / 1_000 * 2

    public static let androidToMac = "android_to_mac"
    public static let macToAndroid = "mac_to_android"

    public enum Event {
        public static let downlinkStarted = "pcm_downlink_started"
        public static let uplinkReady = "pcm_uplink_ready"
        public static let agentReset = "pcm_agent_reset"
        public static let agentStop = "pcm_agent_stop"
        public static let agentWarm = "pcm_agent_warm"
        public static let audioStopped = "pcm_audio_stopped"
        public static let audioFailed = "pcm_audio_failed"
        public static let uplinkFailed = "pcm_uplink_failed"
    }

    public static func isValidPCMLength(_ length: Int) -> Bool {
        length >= 2 && length <= maxFrameBytes && length % 2 == 0
    }

    public static func encode(
        sessionId: String,
        direction: String,
        pcm: Data,
        sequence: Int,
        ts: Int64
    ) -> PhoneRelayMediaBody? {
        guard isValidPCMLength(pcm.count) else {
            return nil
        }
        return PhoneRelayMediaBody(
            sessionId: sessionId,
            direction: direction,
            kind: kind,
            dataBase64: pcm.base64EncodedString(),
            bytes: pcm.count,
            sequence: sequence,
            ts: ts,
            codec: codec,
            sampleRate: sampleRate,
            channels: channels
        )
    }

    /// The PCM payload, or nil when the body is not a valid pcm frame.
    public static func decode(_ body: PhoneRelayMediaBody) -> Data? {
        guard body.kind == kind,
              body.codec == codec,
              body.sampleRate == sampleRate,
              body.channels == channels,
              let encoded = body.dataBase64,
              encoded.utf8.count <= (maxFrameBytes + 2) / 3 * 4,
              let pcm = Data(base64Encoded: encoded),
              isValidPCMLength(pcm.count) else {
            return nil
        }
        if let bytes = body.bytes, bytes != pcm.count {
            return nil
        }
        return pcm
    }
}

/// Splits an arbitrary PCM s16le byte stream into fixed-size frames.
public struct PhoneRelayPCMFramer: Sendable {
    public let frameBytes: Int
    private var pending = Data()

    public init(frameBytes: Int = PhoneRelayPCMFrame.frameBytes) {
        precondition(frameBytes > 0 && frameBytes % 2 == 0)
        self.frameBytes = frameBytes
    }

    public mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var frames: [Data] = []
        while pending.count >= frameBytes {
            frames.append(Data(pending.prefix(frameBytes)))
            pending.removeFirst(frameBytes)
        }
        return frames
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
    }

    public var pendingByteCount: Int { pending.count }
}
