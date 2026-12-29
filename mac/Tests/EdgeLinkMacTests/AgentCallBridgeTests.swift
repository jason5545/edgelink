import Darwin
import XCTest
import EdgeLinkKit

final class AgentCallBridgeFramingTests: XCTestCase {
    func testRoundTripAcrossPartialReads() {
        let control = Data(#"{"op":"status"}"#.utf8)
        let pcm = Data([1, 0, 2, 0])
        var wire = AgentBridgeFraming.encode(.control, control) + AgentBridgeFraming.encode(.uplinkPCM, pcm)
        let tail = wire.suffix(3)
        wire.removeLast(3)
        var buffer = wire
        let first = AgentBridgeFraming.drain(&buffer)
        XCTAssertEqual(first?.count, 1)
        XCTAssertEqual(first?.first?.0, .control)
        XCTAssertEqual(first?.first?.1, control)
        buffer.append(tail)
        let second = AgentBridgeFraming.drain(&buffer)
        XCTAssertEqual(second?.first?.0, .uplinkPCM)
        XCTAssertEqual(second?.first?.1, pcm)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testRejectsUnknownTypeAndOversize() {
        var unknown = Data([9, 0, 0, 0, 0])
        XCTAssertNil(AgentBridgeFraming.drain(&unknown))
        var oversize = Data([1, 0x7f, 0xff, 0xff, 0xff])
        XCTAssertNil(AgentBridgeFraming.drain(&oversize))
    }
}

final class AgentDialAllowlistTests: XCTestCase {
    func testOnlyAllowlistedNumbersPass() {
        let list = ["0800080123"]
        XCTAssertTrue(AgentDialAllowlist.allows("0800-080-123", list: list))
        XCTAssertTrue(AgentDialAllowlist.allows(" 0800 080 123 ", list: list))
        XCTAssertFalse(AgentDialAllowlist.allows("0800080124", list: list))
        XCTAssertFalse(AgentDialAllowlist.allows("", list: list))
        XCTAssertFalse(AgentDialAllowlist.allows("abc", list: list))
    }

    func testBuiltInListIsTheTestNumberOnly() {
        let defaults = UserDefaults(suiteName: "AgentDialAllowlistTests")!
        defaults.removePersistentDomain(forName: "AgentDialAllowlistTests")
        XCTAssertEqual(AgentDialAllowlist.current(defaults: defaults), ["0800080123"])
    }
}

final class AgentCallBridgeSocketTests: XCTestCase {
    private func makePath() -> String {
        // sun_path is short: keep the socket in /tmp.
        "/tmp/elab-\(UUID().uuidString.prefix(8)).sock"
    }

    private func connect(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(result, 0)
        return fd
    }

    func testSocketIsOwnerOnlyAndUplinkSendsOnlyAgentAudio() throws {
        let path = makePath()
        let bridge = AgentCallBridge(socketPath: path)
        try bridge.start()
        defer { bridge.stop() }
        var info = stat()
        XCTAssertEqual(stat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)

        let fd = connect(path)
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(2)
        while !bridge.hasClient, Date() < deadline { usleep(10_000) }
        XCTAssertTrue(bridge.hasClient)

        // 1.5 frames of agent speech.
        let speech = Data(repeating: 0x11, count: 1920)
        let turn = UUID().uuidString
        bridge.setAudioTurn(turn)
        let frame = AgentBridgeFraming.encode(.turnUplink, Data(turn.utf8) + speech)
        _ = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        while bridge.queuedUplinkMs == 0, Date() < deadline { usleep(5_000) }
        XCTAssertEqual(bridge.queuedUplinkMs, 60)

        let first = try XCTUnwrap(bridge.takeUplinkFrame(bytes: 1280))
        XCTAssertEqual(first.frame, Data(repeating: 0x11, count: 1280))
        XCTAssertFalse(first.drained)
        let second = try XCTUnwrap(bridge.takeUplinkFrame(bytes: 1280))
        XCTAssertEqual(second.frame.prefix(640), Data(repeating: 0x11, count: 640))
        XCTAssertEqual(second.frame.suffix(640), Data(count: 640))
        XCTAssertTrue(second.drained)
        // Nothing queued: nothing to send (no silence stream over the relay).
        XCTAssertNil(bridge.takeUplinkFrame(bytes: 1280))
    }

    func testTurnBoundaryDropsQueuedAndDelayedSpeechOverRealSocket() throws {
        let bridge = AgentCallBridge(socketPath: makePath())
        try bridge.start()
        defer { bridge.stop() }
        let fd = connect(bridge.socketPath)
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(2)
        while !bridge.hasClient, Date() < deadline { usleep(5_000) }
        let old = UUID().uuidString
        let current = UUID().uuidString
        func send(_ turn: String, sample: UInt8) {
            let payload = Data(turn.utf8) + Data(repeating: sample, count: 1280)
            let frame = AgentBridgeFraming.encode(.turnUplink, payload)
            XCTAssertEqual(frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }, frame.count)
        }
        bridge.setAudioTurn(old)
        send(old, sample: 1)
        while bridge.queuedUplinkMs == 0, Date() < deadline { usleep(5_000) }
        XCTAssertEqual(bridge.queuedUplinkMs, 40)
        bridge.setAudioTurn(nil)
        XCTAssertEqual(bridge.queuedUplinkMs, 0)
        send(old, sample: 2)
        bridge.setAudioTurn(current)
        send(old, sample: 3)
        send(current, sample: 4)
        while bridge.queuedUplinkMs == 0, Date() < deadline { usleep(5_000) }
        XCTAssertEqual(bridge.queuedUplinkMs, 40)
        XCTAssertEqual(bridge.takeUplinkFrame(bytes: 1280)?.frame, Data(repeating: 4, count: 1280))
    }
}

final class AgentCallHandoffTests: XCTestCase {
    func testPersonalHandoffRequiresRegisteredAgentWaitingAfterWarmup() {
        var state = AgentCallHandoff()
        XCTAssertFalse(state.canHandOff(registered: false, waiting: true))
        XCTAssertFalse(state.canHandOff(registered: true, waiting: false))
        XCTAssertTrue(state.canHandOff(registered: true, waiting: true))
        state.request(.handoff)
        XCTAssertFalse(state.canHandOff(registered: true, waiting: true))
        state.takeBack(unmuteRequest: "restore")
        XCTAssertFalse(state.canHandOff(registered: true, waiting: true))
        state.takeBack(unmuteRequest: nil)
        XCTAssertFalse(state.canHandOff(registered: true, waiting: false))
        XCTAssertNotNil(state.request(.direct))
    }

    func testSwitchRequiresExplicitRequestAndMatchingMuteAck() throws {
        var state = AgentCallHandoff()
        XCTAssertEqual(state.phase, .person)
        XCTAssertFalse(state.owns(nil))
        XCTAssertFalse(state.confirmMute("unknown"))
        let first = try XCTUnwrap(state.request(.handoff))
        XCTAssertNil(state.request(.handoff))
        XCTAssertFalse(state.isAgent)
        state.awaitMute("a")
        XCTAssertFalse(state.confirmMute("late"))
        XCTAssertTrue(state.confirmMute("a"))
        XCTAssertTrue(state.isAgent)
        state.takeBack(unmuteRequest: "b")
        XCTAssertFalse(state.owns(first))
        XCTAssertNil(state.request(.handoff))
        state.takeBack(unmuteRequest: nil)
        let next = try XCTUnwrap(state.request(.handoff))
        XCTAssertNotEqual(first, next)
        XCTAssertFalse(state.owns(first))
        XCTAssertTrue(state.owns(next))
    }

    func testDirectAgentCallRequiresNoPriorPersonalTurn() throws {
        var state = AgentCallHandoff()
        XCTAssertEqual(state.mode, .person)
        let direct = try XCTUnwrap(state.request(.direct))
        XCTAssertEqual(state.mode, .direct)
        XCTAssertEqual(state.phase, .waitingForAudio)
        state.awaitMute("ready")
        XCTAssertTrue(state.confirmMute("ready"))
        XCTAssertTrue(state.owns(direct))
        XCTAssertNil(state.request(.handoff))
        XCTAssertEqual(state.mode, .direct)
        state.takeBack(unmuteRequest: nil)
        XCTAssertEqual(state.mode, .person)
        XCTAssertFalse(state.owns(direct))
        XCTAssertNotNil(state.request(.handoff))
        XCTAssertEqual(state.mode, .handoff)
        XCTAssertFalse(state.owns(direct))
    }

    func testCancelledHandoffCannotBeReactivatedByOldMuteReply() {
        var state = AgentCallHandoff()
        state.request(.handoff)
        state.awaitMute("a")
        state.takeBack(unmuteRequest: nil)
        state.request(.handoff)
        state.awaitMute("b")
        XCTAssertFalse(state.confirmMute("a"))
        XCTAssertFalse(state.isAgent)
        XCTAssertTrue(state.confirmMute("b"))
    }
}
