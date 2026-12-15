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
        let frame = AgentBridgeFraming.encode(.uplinkPCM, speech)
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
}
