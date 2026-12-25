import EdgeLinkKit
import Foundation

// Generic AOSP call audio, Mac side (docs/protocol.md「通用 AOSP 通話音訊」).
//
// The phone streams the SIM call downlink as PCM s16le 16 kHz mono frames
// (phone.relay.media kind=pcm) and accepts the uplink in the same shape.
// Where the audio goes and where the uplink comes from are pluggable:
// speaker/microphone in the product, WAV files in the isolated test instance,
// or a local call agent (downlink to ASR, reply on the uplink).

/// Destination of the downlink (far end → Mac). PCM s16le, 16 kHz, mono.
protocol PhoneCallDownlinkSink: AnyObject {
    var routeName: String { get }
    func start() throws
    func write(_ pcm: Data)
    func stop()
}

/// Producer of the uplink (Mac → far end). Must deliver PCM s16le, 16 kHz,
/// mono; frame size is free (the session re-frames to 40 ms).
protocol PhoneCallUplinkSource: AnyObject {
    var routeName: String { get }
    func start(onPCM: @escaping (Data) -> Void) throws
    func stop()
}

/// 代理發話時才啟用手機端的暖機與中止控制。
protocol AgentUplinkControl: PhoneCallUplinkSource {
    var turn: String { get }
    func discardSpeech()
    func phoneReady()
}

/// Chooses the sink/source pair for one call.
protocol PhoneCallAudioRouteFactory {
    func makeDownlinkSink() -> PhoneCallDownlinkSink
    func makeUplinkSource() -> PhoneCallUplinkSource?
    /// Releases anything shared between the sink and the source (the
    /// voice-processing engine) once both have stopped.
    func finish()
}

extension PhoneCallAudioRouteFactory {
    func finish() {}
}

/// Fans one downlink out to several sinks (e.g. speaker + test WAV).
final class TeePhoneCallDownlinkSink: PhoneCallDownlinkSink {
    private let sinks: [PhoneCallDownlinkSink]

    init(_ sinks: [PhoneCallDownlinkSink]) {
        self.sinks = sinks
    }

    var routeName: String { sinks.map(\.routeName).joined(separator: "+") }

    func start() throws {
        var started: [PhoneCallDownlinkSink] = []
        do {
            for sink in sinks {
                try sink.start()
                started.append(sink)
            }
        } catch {
            started.forEach { $0.stop() }
            throw error
        }
    }

    func write(_ pcm: Data) {
        sinks.forEach { $0.write(pcm) }
    }

    func stop() {
        sinks.forEach { $0.stop() }
    }
}

/// One generic call-audio session on the Mac. Not thread-safe by itself; the
/// runtime drives it from one serial queue.
final class GenericPhoneCallAudioSession: @unchecked Sendable {
    enum State: String {
        case idle
        case downlink
        case duplex
        case stopped
    }

    let sessionId: String
    private var factory: PhoneCallAudioRouteFactory?
    private var downlinkReady = false
    private var uplinkReady = false
    private let discardPending: () -> Void
    private let send: (PhoneRelayMediaBody) -> Void
    private let clock: () -> Int64
    private(set) var state = State.idle
    private var sink: PhoneCallDownlinkSink?
    private var source: PhoneCallUplinkSource?
    private var framer = PhoneRelayPCMFramer()
    private var uplinkSequence = 0
    private var controlEpoch = 0
    private var downlinkFrames = 0
    private var rejectedFrames = 0
    private var uplinkFailed = false
    /// Guarded by uplinkQueue: frames produced after stop are dropped.
    private var sourceGeneration: UInt64 = 0
    /// Serializes uplink frames produced on the source's thread.
    private let uplinkQueue = DispatchQueue(label: "EdgeLink.GenericPhoneCallAudio.uplink")

    init(
        sessionId: String,
        factory: PhoneCallAudioRouteFactory?,
        discardPending: @escaping () -> Void = {},
        send: @escaping (PhoneRelayMediaBody) -> Void,
        clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    ) {
        self.sessionId = sessionId
        self.factory = factory
        self.discardPending = discardPending
        self.send = send
        self.clock = clock
    }

    var downlinkFrameCount: Int { downlinkFrames }
    var uplinkFrameCount: Int { uplinkQueue.sync { uplinkSequence } }

    /// Feeds one android_to_mac envelope (kind=pcm or kind=status).
    func handle(_ body: PhoneRelayMediaBody) {
        guard state != .stopped,
              body.sessionId == sessionId,
              body.direction == PhoneRelayPCMFrame.androidToMac else {
            return
        }
        if body.kind == PhoneRelayPCMFrame.kind {
            handleDownlink(body)
            return
        }
        guard body.kind == "status", let event = body.event else {
            return
        }
        DiagnosticsLog.info(
            "callaudio.mac.status sessionId=\(sessionId) event=\(event) detail=\(body.detail ?? "none")"
        )
        switch event {
        case PhoneRelayPCMFrame.Event.downlinkStarted:
            startSinkIfNeeded()
        case PhoneRelayPCMFrame.Event.uplinkReady:
            startSinkIfNeeded()
            startSourceIfNeeded()
        case PhoneRelayPCMFrame.Event.agentWarm:
            if controlEpoch > 0, body.detail == String(controlEpoch) {
                (source as? AgentUplinkControl)?.phoneReady()
            }
        case PhoneRelayPCMFrame.Event.uplinkFailed:
            uplinkFailed = true
            stopSource(reason: "phone_uplink_failed")
        case PhoneRelayPCMFrame.Event.audioStopped, PhoneRelayPCMFrame.Event.audioFailed:
            stop(reason: "phone_\(event)")
        default:
            break
        }
    }

    // Keep the SIM call, sender, readiness and sequence across speaker changes.
    // A nil route suspends both directions while the phone confirms mute.
    @discardableResult
    func replaceRoute(with next: PhoneCallAudioRouteFactory?) -> Bool {
        guard state != .stopped else { return false }
        releaseRoute(reason: "handoff")
        state = .idle
        factory = next
        guard next != nil else { return true }
        if downlinkReady { startSinkIfNeeded() }
        if uplinkReady { startSourceIfNeeded() }
        return (!downlinkReady || sink != nil) && (!uplinkReady || source != nil)
    }

    private func releaseRoute(reason: String) {
        stopSource(reason: reason)
        sink?.stop()
        sink = nil
        factory?.finish()
        factory = nil
    }

    func stop(reason: String) {
        guard state != .stopped else {
            return
        }
        releaseRoute(reason: reason)
        state = .stopped
        DiagnosticsLog.info(
            "callaudio.mac.stopped sessionId=\(sessionId) reason=\(reason) " +
                "downlinkFrames=\(downlinkFrames) uplinkFrames=\(uplinkFrameCount) rejected=\(rejectedFrames)"
        )
    }

    private func handleDownlink(_ body: PhoneRelayMediaBody) {
        guard let pcm = PhoneRelayPCMFrame.decode(body) else {
            rejectedFrames += 1
            if rejectedFrames == 1 || rejectedFrames % 100 == 0 {
                DiagnosticsLog.warn("callaudio.mac.downlink_frame_rejected count=\(rejectedFrames)")
            }
            return
        }
        startSinkIfNeeded()
        downlinkFrames += 1
        if downlinkFrames == 1 || downlinkFrames % 250 == 0 {
            DiagnosticsLog.info(
                "callaudio.mac.downlink_in sessionId=\(sessionId) frames=\(downlinkFrames) bytes=\(pcm.count) " +
                    "route=\(sink?.routeName ?? "none")"
            )
        }
        sink?.write(pcm)
    }

    private func startSinkIfNeeded() {
        downlinkReady = true
        guard let factory, sink == nil, state != .stopped else {
            return
        }
        let newSink = factory.makeDownlinkSink()
        do {
            try newSink.start()
            sink = newSink
            if state == .idle {
                state = .downlink
            }
            DiagnosticsLog.info("callaudio.mac.downlink_started sessionId=\(sessionId) route=\(newSink.routeName)")
        } catch {
            DiagnosticsLog.error("callaudio.mac.downlink_start_failed sessionId=\(sessionId)", error)
        }
    }

    private func startSourceIfNeeded() {
        uplinkReady = true
        guard let factory, source == nil, !uplinkFailed, state != .stopped else {
            return
        }
        guard let newSource = factory.makeUplinkSource() else {
            DiagnosticsLog.warn("callaudio.mac.uplink_unavailable sessionId=\(sessionId)")
            return
        }
        let generation = uplinkQueue.sync {
            framer.reset()
            sourceGeneration &+= 1
            return sourceGeneration
        }
        do {
            try newSource.start { [weak self] pcm in
                self?.enqueueUplink(pcm, generation: generation)
            }
            source = newSource
            if newSource is AgentUplinkControl {
                signalAgentUplink(PhoneRelayPCMFrame.Event.agentReset)
            }
            state = .duplex
            DiagnosticsLog.info("callaudio.mac.uplink_started sessionId=\(sessionId) route=\(newSource.routeName)")
        } catch {
            uplinkQueue.sync { sourceGeneration &+= 1 }
            newSource.stop()
            DiagnosticsLog.error("callaudio.mac.uplink_start_failed sessionId=\(sessionId)", error)
        }
    }

    private func stopSource(reason: String) {
        guard let activeSource = source else {
            return
        }
        source = nil
        uplinkQueue.sync {
            sourceGeneration &+= 1
            framer.reset()
        }
        discardPending()
        activeSource.stop()
        if activeSource is AgentUplinkControl {
            signalAgentUplink(PhoneRelayPCMFrame.Event.agentStop)
        }
        if state == .duplex {
            state = .downlink
        }
        DiagnosticsLog.info(
            "callaudio.mac.uplink_stopped sessionId=\(sessionId) reason=\(reason) frames=\(uplinkFrameCount)"
        )
    }

    // 控制訊息與語音共用同一個有序傳送佇列。舊的暖機回覆不能套用到下一句。
    private func signalAgentUplink(_ event: String) {
        controlEpoch += 1
        send(PhoneRelayMediaBody(
            sessionId: sessionId, direction: PhoneRelayPCMFrame.macToAndroid, kind: "status",
            sequence: controlEpoch, event: event, ts: clock()
        ))
    }

    @discardableResult
    func interruptAgent(turn: String) -> Bool {
        guard let agent = source as? AgentUplinkControl, agent.turn == turn else { return false }
        agent.discardSpeech()
        uplinkQueue.sync {
            framer.reset()
            discardPending()
            signalAgentUplink(PhoneRelayPCMFrame.Event.agentReset)
        }
        return true
    }

    private func enqueueUplink(_ pcm: Data, generation: UInt64) {
        uplinkQueue.async { [weak self] in
            guard let self, generation == self.sourceGeneration else { return }
            for frame in self.framer.append(pcm) {
                self.uplinkSequence += 1
                guard let body = PhoneRelayPCMFrame.encode(
                    sessionId: self.sessionId,
                    direction: PhoneRelayPCMFrame.macToAndroid,
                    pcm: frame,
                    sequence: self.uplinkSequence,
                    ts: self.clock()
                ) else {
                    continue
                }
                if self.uplinkSequence == 1 || self.uplinkSequence % 250 == 0 {
                    DiagnosticsLog.info(
                        "callaudio.mac.uplink_out sessionId=\(self.sessionId) frames=\(self.uplinkSequence) bytes=\(frame.count)"
                    )
                }
                self.send(body)
            }
        }
    }

    /// Test helper: wait until queued uplink work has been sent.
    func drainUplinkForTesting() {
        uplinkQueue.sync {}
    }
}
