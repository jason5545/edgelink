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
