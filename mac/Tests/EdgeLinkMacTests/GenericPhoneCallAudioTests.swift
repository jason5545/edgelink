import EdgeLinkKit
import XCTest

/// docs/test-vectors/phone-relay-pcm-v1.json — keep in sync with Android's PhoneRelayPcmTest.
final class PhoneRelayPCMFrameTests: XCTestCase {
    private let vectorJSON = """
    {"t":"phone.relay.media","b":{"sessionId":"s-1","direction":"android_to_mac","kind":"pcm","codec":"pcm_s16le","sampleRate":16000,"channels":1,"dataBase64":"AAABAP///38=","bytes":8,"sequence":1,"ts":1765700000000}}
    """
    private let vectorPCM = Data([0x00, 0x00, 0x01, 0x00, 0xff, 0xff, 0xff, 0x7f])

    private func vectorBody() throws -> PhoneRelayMediaBody {
        try JSONDecoder().decode(Envelope<PhoneRelayMediaBody>.self, from: Data(vectorJSON.utf8)).b
    }

    private func patched(
        _ body: PhoneRelayMediaBody,
        kind: String? = nil,
        dataBase64: String? = nil,
        bytes: Int?? = nil,
        codec: String? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil
    ) -> PhoneRelayMediaBody {
        PhoneRelayMediaBody(
            sessionId: body.sessionId,
            direction: body.direction,
            kind: kind ?? body.kind,
            dataBase64: dataBase64 ?? body.dataBase64,
            bytes: bytes ?? body.bytes,
            sequence: body.sequence,
            ts: body.ts,
            codec: codec ?? body.codec,
            sampleRate: sampleRate ?? body.sampleRate,
            channels: channels ?? body.channels
        )
    }

    func testDecodesSharedVector() throws {
        XCTAssertEqual(PhoneRelayPCMFrame.decode(try vectorBody()), vectorPCM)
    }

    func testEncodeMatchesSharedVectorAndRoundTrips() throws {
        let body = try XCTUnwrap(PhoneRelayPCMFrame.encode(
            sessionId: "s-1",
            direction: PhoneRelayPCMFrame.androidToMac,
            pcm: vectorPCM,
            sequence: 1,
            ts: 1_765_700_000_000
        ))
        XCTAssertEqual(body, try vectorBody())
        let data = try JSONEncoder().encode(Envelope(t: EnvelopeType.phoneRelayMedia, b: body))
        let decoded = try JSONDecoder().decode(Envelope<PhoneRelayMediaBody>.self, from: data).b
        XCTAssertEqual(PhoneRelayPCMFrame.decode(decoded), vectorPCM)
    }

    func testRejectsMalformedFrames() throws {
        let base = try vectorBody()
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, sampleRate: 8_000)))
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, dataBase64: "AAAB", bytes: .some(3))))
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, bytes: .some(6))))
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, codec: "opus")))
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, channels: 2)))
        XCTAssertNil(PhoneRelayPCMFrame.decode(patched(base, kind: "rtp")))
        let oversized = Data(count: PhoneRelayPCMFrame.maxFrameBytes + 2)
        XCTAssertNil(PhoneRelayPCMFrame.decode(
            patched(base, dataBase64: oversized.base64EncodedString(), bytes: .some(oversized.count))
        ))
        XCTAssertNil(PhoneRelayPCMFrame.encode(
            sessionId: "s", direction: PhoneRelayPCMFrame.macToAndroid, pcm: Data(count: 3), sequence: 1, ts: 0
        ))
    }

    func testFramerSplitsIntoFortyMillisecondFrames() {
        XCTAssertEqual(PhoneRelayPCMFrame.frameBytes, 1_280)
        var framer = PhoneRelayPCMFramer()
        XCTAssertTrue(framer.append(Data(count: 1_000)).isEmpty)
        let frames = framer.append(Data(count: 2_000))
        XCTAssertEqual(frames.map(\.count), [1_280, 1_280])
        XCTAssertEqual(framer.pendingByteCount, 440)
        framer.reset()
        XCTAssertEqual(framer.pendingByteCount, 0)
    }
}

final class StatusCapsCallAudioBackendTests: XCTestCase {
    func testDecodesCallAudioBackendAndToleratesOlderPhones() throws {
        let newer = try JSONDecoder().decode(
            StatusCapsBody.self,
            from: Data(#"{"clipboardBlob":true,"callAudioBackend":"aosp_telephony"}"#.utf8)
        )
        XCTAssertEqual(newer.callAudioBackend, "aosp_telephony")
        let older = try JSONDecoder().decode(StatusCapsBody.self, from: Data(#"{"clipboardBlob":true}"#.utf8))
        XCTAssertNil(older.callAudioBackend)
    }
}

final class EdgeLinkInstanceTests: XCTestCase {
    func testInstalledAppKeepsOriginalStorage() {
        XCTAssertNil(EdgeLinkInstance.isolationSuffix(bundleIdentifier: "com.edgelink.mac"))
        XCTAssertNil(EdgeLinkInstance.isolationSuffix(bundleIdentifier: nil))
        XCTAssertNil(EdgeLinkInstance.isolationSuffix(bundleIdentifier: "com.edgelink.macx"))
        XCTAssertNil(EdgeLinkInstance.isolationSuffix(bundleIdentifier: "com.edgelink.mac."))
        XCTAssertEqual(EdgeLinkInstance.applicationSupportDirectoryName(suffix: nil), "EdgeLink")
        XCTAssertEqual(EdgeLinkInstance.identityKeychainService(suffix: nil), "com.edgelink.identity")
    }

    func testSuffixedBuildGetsItsOwnIdentityAndStorage() {
        let suffix = EdgeLinkInstance.isolationSuffix(bundleIdentifier: "com.edgelink.mac.calltest")
        XCTAssertEqual(suffix, "calltest")
        XCTAssertEqual(EdgeLinkInstance.applicationSupportDirectoryName(suffix: suffix), "EdgeLink-calltest")
        XCTAssertEqual(EdgeLinkInstance.identityKeychainService(suffix: suffix), "com.edgelink.identity.calltest")
        XCTAssertEqual(EdgeLinkInstance.isolationSuffix(bundleIdentifier: "com.edgelink.mac.a/b"), "a-b")
    }

    func testTestHooksAreOffInDefaultBuilds() {
        // The test suite is built without EDGELINK_TEST_INSTANCE, exactly
        // like the installed app.
        XCTAssertFalse(EdgeLinkInstance.callAudioTestHooksEnabled)
    }
}

final class GenericPhoneCallAudioSessionTests: XCTestCase {
    private final class FakeSink: PhoneCallDownlinkSink {
        var routeName: String { "fake-sink" }
        var starts = 0
        var stops = 0
        var written: [Data] = []
        func start() throws { starts += 1 }
        func write(_ pcm: Data) { written.append(pcm) }
        func stop() { stops += 1 }
    }

    private final class FakeSource: PhoneCallUplinkSource {
        var routeName: String { "fake-source" }
        var starts = 0
        var stops = 0
        var onPCM: ((Data) -> Void)?
        func start(onPCM: @escaping (Data) -> Void) throws {
            starts += 1
            self.onPCM = onPCM
        }
        func stop() {
            stops += 1
            onPCM = nil
        }
    }

    private final class FakeFactory: PhoneCallAudioRouteFactory {
        let sink = FakeSink()
        let source = FakeSource()
        var sinkRequests = 0
        var sourceRequests = 0
        var finished = 0
        func makeDownlinkSink() -> PhoneCallDownlinkSink {
            sinkRequests += 1
            return sink
        }
        func makeUplinkSource() -> PhoneCallUplinkSource? {
            sourceRequests += 1
            return source
        }
        func finish() { finished += 1 }
    }

    private var factory: FakeFactory!
    private var sent: [PhoneRelayMediaBody] = []
    private let sentLock = NSLock()
    private var session: GenericPhoneCallAudioSession!

    override func setUp() {
        super.setUp()
        factory = FakeFactory()
        sent = []
        session = GenericPhoneCallAudioSession(sessionId: "s1", factory: factory, send: { [weak self] body in
            guard let self else { return }
            self.sentLock.lock()
            self.sent.append(body)
            self.sentLock.unlock()
        }, clock: { 0 })
    }

    private func status(_ event: String, session sessionId: String = "s1") -> PhoneRelayMediaBody {
        PhoneRelayMediaBody(
            sessionId: sessionId,
            direction: PhoneRelayPCMFrame.androidToMac,
            kind: "status",
            event: event,
            ts: 0
        )
    }

    private func downlink(_ pcm: Data, session sessionId: String = "s1") -> PhoneRelayMediaBody {
        PhoneRelayPCMFrame.encode(
            sessionId: sessionId,
            direction: PhoneRelayPCMFrame.androidToMac,
            pcm: pcm,
            sequence: 1,
            ts: 0
        )!
    }

    func testDownlinkFramesReachTheSink() {
        let pcm = Data(repeating: 7, count: PhoneRelayPCMFrame.frameBytes)
        session.handle(downlink(pcm))
        session.handle(downlink(pcm, session: "other"))
        XCTAssertEqual(factory.sink.starts, 1)
        XCTAssertEqual(factory.sink.written, [pcm])
        XCTAssertEqual(session.state, .downlink)
    }

    func testUplinkStartsOnReadyAndIsReframedToFortyMilliseconds() {
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        XCTAssertEqual(factory.source.starts, 1)
        XCTAssertEqual(session.state, .duplex)
        factory.source.onPCM?(Data(repeating: 1, count: 1_000))
        factory.source.onPCM?(Data(repeating: 2, count: 2_000))
        session.drainUplinkForTesting()
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy { $0.direction == PhoneRelayPCMFrame.macToAndroid && $0.sessionId == "s1" })
        XCTAssertEqual(sent.map(\.sequence), [1, 2])
        XCTAssertEqual(sent.compactMap { PhoneRelayPCMFrame.decode($0)?.count }, [1_280, 1_280])
    }

    func testRepeatedReadyDoesNotStartTwice() {
        session.handle(status(PhoneRelayPCMFrame.Event.downlinkStarted))
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        XCTAssertEqual(factory.sinkRequests, 1)
        XCTAssertEqual(factory.sourceRequests, 1)
    }

    func testPhoneStopEndsEverythingOnce() {
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        session.handle(status(PhoneRelayPCMFrame.Event.audioStopped))
        session.stop(reason: "call_ended")
        XCTAssertEqual(factory.source.stops, 1)
        XCTAssertEqual(factory.sink.stops, 1)
        XCTAssertEqual(factory.finished, 1)
        XCTAssertEqual(session.state, .stopped)
        // Nothing restarts after stop.
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        session.handle(downlink(Data(count: 640)))
        XCTAssertEqual(factory.source.starts, 1)
        XCTAssertTrue(factory.sink.written.isEmpty)
    }

    func testUplinkFramesAfterStopAreDropped() {
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        let callback = factory.source.onPCM
        session.stop(reason: "transport_interrupted")
        callback?(Data(count: PhoneRelayPCMFrame.frameBytes))
        session.drainUplinkForTesting()
        XCTAssertTrue(sent.isEmpty)
    }

    func testRoundTripHandoffKeepsOneCallAndNeverMixesMicrophones() throws {
        let ready = status(PhoneRelayPCMFrame.Event.uplinkReady)
        let frame = PhoneRelayPCMFrame.frameBytes
        session.handle(ready)
        let mic = try XCTUnwrap(factory.source.onPCM)
        mic(Data(repeating: 1, count: frame + 10))
        let agent = FakeFactory()
        session.replaceRoute(with: nil)
        session.handle(downlink(Data(count: frame)))
        XCTAssertTrue(session.replaceRoute(with: agent))
        XCTAssertEqual(factory.finished, 1)
        XCTAssertTrue(factory.sink.written.isEmpty)
        session.handle(downlink(Data(repeating: 2, count: frame)))
        XCTAssertEqual(agent.sink.written.count, 1)
        let speech = try XCTUnwrap(agent.source.onPCM)
        mic(Data(repeating: 55, count: frame))
        speech(Data(repeating: 2, count: frame + 12))
        let person = FakeFactory()
        XCTAssertTrue(session.replaceRoute(with: person))
        session.handle(ready)
        speech(Data(repeating: 77, count: frame))
        person.source.onPCM?(Data(repeating: 3, count: frame))
        session.handle(downlink(Data(count: frame)))
        session.drainUplinkForTesting()
        XCTAssertEqual(agent.sink.written.count, 1)
        XCTAssertEqual(agent.source.stops, 1)
        XCTAssertEqual(person.source.starts, 1)
        XCTAssertEqual(person.sink.written.count, 1)
        XCTAssertEqual(sent.map(\.sessionId), ["s1", "s1", "s1"])
        XCTAssertEqual(sent.compactMap(\.sequence), [1, 2, 3])
        XCTAssertEqual(sent.compactMap(PhoneRelayPCMFrame.decode), [1, 2, 3].map { Data(repeating: $0, count: frame) })
        session.stop(reason: "ended")
        XCTAssertFalse(session.replaceRoute(with: agent))
        XCTAssertEqual(agent.source.starts, 1)
    }

    func testAgentWarmupRequiresCurrentAckAndInterruptionDiscardsOldFrames() throws {
        final class AgentSource: AgentUplinkControl {
            let turn = "agent-a"
            let routeName = "test-agent"
            var readyCount = 0
            var discards = 0
            var push: ((Data) -> Void)?
            func start(onPCM: @escaping (Data) -> Void) { push = onPCM }
            func stop() { push = nil }
            func phoneReady() { readyCount += 1 }
            func discardSpeech() { discards += 1 }
        }
        struct AgentFactory: PhoneCallAudioRouteFactory {
            let source: AgentSource
            let speaker: PhoneCallDownlinkSink
            func makeDownlinkSink() -> PhoneCallDownlinkSink { speaker }
            func makeUplinkSource() -> PhoneCallUplinkSource? { source }
        }
        let agent = AgentSource()
        func ack(_ epoch: Int) {
            session.handle(PhoneRelayMediaBody(sessionId: "s1", direction: PhoneRelayPCMFrame.androidToMac,
                kind: "status", event: PhoneRelayPCMFrame.Event.agentWarm, ts: 0, detail: String(epoch)))
        }
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        XCTAssertTrue(sent.isEmpty)
        session.replaceRoute(with: AgentFactory(source: agent, speaker: FakeSink()))
        XCTAssertEqual(sent.last?.event, "pcm_agent_reset")
        XCTAssertEqual(sent.last?.sequence, 1)
        ack(1)
        XCTAssertEqual(agent.readyCount, 1)
        agent.push?(Data(repeating: 10, count: 400))
        XCTAssertFalse(session.interruptAgent(turn: "old"))
        XCTAssertTrue(session.interruptAgent(turn: "agent-a"))
        XCTAssertEqual(agent.discards, 1)
        XCTAssertEqual(sent.last?.sequence, 2)
        ack(1)
        XCTAssertEqual(agent.readyCount, 1)
        ack(2)
        XCTAssertEqual(agent.readyCount, 2)
        let data = Data(repeating: 30, count: PhoneRelayPCMFrame.frameBytes)
        agent.push?(data)
        session.drainUplinkForTesting()
        XCTAssertEqual(sent.compactMap(PhoneRelayPCMFrame.decode), [data])
        session.replaceRoute(with: FakeFactory())
        XCTAssertEqual(sent.last?.event, "pcm_agent_stop")
        XCTAssertEqual(sent.last?.sequence, 3)
        XCTAssertFalse(session.interruptAgent(turn: "agent-a"))
        ack(2)
        XCTAssertEqual(agent.readyCount, 2)
    }

    func testHandoffBeforeUplinkReadyDoesNotStartEitherMicrophoneEarly() {
        let agent = FakeFactory()
        session.handle(status(PhoneRelayPCMFrame.Event.downlinkStarted))
        session.replaceRoute(with: agent)
        XCTAssertEqual(factory.source.starts, 0)
        XCTAssertEqual(agent.source.starts, 0)
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        XCTAssertEqual(agent.source.starts, 1)
        XCTAssertEqual(session.state, .duplex)
    }

    func testPhoneUplinkFailureStopsOnlyTheSource() {
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkFailed))
        XCTAssertEqual(factory.source.stops, 1)
        XCTAssertEqual(factory.sink.stops, 0)
        XCTAssertEqual(session.state, .downlink)
        session.handle(status(PhoneRelayPCMFrame.Event.uplinkReady))
        XCTAssertEqual(factory.source.starts, 1, "a failed uplink is not restarted within the session")
    }

    func testPhoneFailureStopsTheSession() {
        session.handle(downlink(Data(count: 640)))
        session.handle(status(PhoneRelayPCMFrame.Event.audioFailed))
        XCTAssertEqual(session.state, .stopped)
        XCTAssertEqual(factory.sink.stops, 1)
    }

    func testIgnoresMacToAndroidEcho() {
        let echo = PhoneRelayPCMFrame.encode(
            sessionId: "s1",
            direction: PhoneRelayPCMFrame.macToAndroid,
            pcm: Data(count: 640),
            sequence: 1,
            ts: 0
        )!
        session.handle(echo)
        XCTAssertEqual(factory.sinkRequests, 0)
    }
}
