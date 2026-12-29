import Darwin
import EdgeLinkKit
import Foundation

// Local bridge between EdgeLinkMac and a call agent process on the same Mac
// (docs/protocol.md「代理通話橋接」).
//
// A Unix domain socket in the instance's Application Support folder (0700
// folder, 0600 socket): only processes of this macOS user can connect. One
// client at a time; a new client replaces the old one.
//
// Frames: u8 type || u32be length || payload.
//   1 control: UTF-8 JSON object, both directions.
//   2 downlink PCM (app → agent): s16le 16 kHz mono, as the phone sent it.
//   3 legacy unscoped uplink (ignored).
//   4 uplink: 36 ASCII bytes of the current turn UUID, then s16le mono PCM.
// The UUID makes late speech from an earlier turn distinguishable even if
// the user switches back to the agent immediately.
enum AgentBridgeFrameType: UInt8 {
    case control = 1
    case downlinkPCM = 2
    case uplinkPCM = 3
    case turnUplink = 4
}

enum AgentBridgeFraming {
    static let maxPayload = 4 * 1024 * 1024
    static let headerSize = 5

    static func encode(_ type: AgentBridgeFrameType, _ payload: Data) -> Data {
        var data = Data(capacity: headerSize + payload.count)
        data.append(type.rawValue)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    /// Pulls complete frames off the front of `buffer`. Returns nil on a
    /// malformed frame (unknown type or oversized), after which the
    /// connection should be dropped.
    static func drain(_ buffer: inout Data) -> [(AgentBridgeFrameType, Data)]? {
        var frames: [(AgentBridgeFrameType, Data)] = []
        while buffer.count >= headerSize {
            let start = buffer.startIndex
            guard let type = AgentBridgeFrameType(rawValue: buffer[start]) else {
                return nil
            }
            let length = buffer[(start + 1)..<(start + 5)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length <= maxPayload else {
                return nil
            }
            let total = headerSize + Int(length)
            guard buffer.count >= total else {
                break
            }
            frames.append((type, Data(buffer[(start + headerSize)..<(start + total)])))
            buffer.removeFirst(total)
        }
        return frames
    }
}

/// Digits-only normalisation for the agent dial allowlist.
enum AgentDialAllowlist {
    static let defaultsKey = "agentCallDialAllowlist"
    /// Only the test number until Jason adds others.
    static let builtIn = ["0800080123"]

    static func normalize(_ number: String) -> String {
        number.filter(\.isNumber)
    }

    static func current(defaults: UserDefaults = .standard) -> [String] {
        let extra = defaults.stringArray(forKey: defaultsKey) ?? []
        return Array(Set((builtIn + extra).map(normalize).filter { !$0.isEmpty })).sorted()
    }

    static func allows(_ number: String, list: [String]) -> Bool {
        let digits = normalize(number)
        return !digits.isEmpty && list.contains(digits)
    }
}

/// One explicit grant per turn. Connecting the service never grants a turn.
/// The phone must acknowledge mute before either direction is opened.
struct AgentCallHandoff: Equatable {
    enum Phase: Equatable {
        case person, waitingForAudio, muting(String), agent, unmuting(String)
    }

    // Only an explicit MCP dial/answer starts a call in direct mode.
    // A later handoff on the same call must not inherit that authorization.
    enum Mode: String { case person, direct, handoff }

    private(set) var mode: Mode = .person
    private(set) var phase: Phase = .person
    private(set) var turn: String?
    var isAgent: Bool { phase == .agent }

    // 代理常駐時只註冊橋接，語音模型暖機完成並開始待命後才能接手。
    func canHandOff(registered: Bool, waiting: Bool) -> Bool {
        phase == .person && registered && waiting
    }

    @discardableResult
    mutating func request(_ requestedMode: Mode) -> String? {
        guard phase == .person, requestedMode != .person else { return nil }
        mode = requestedMode
        let id = UUID().uuidString
        turn = id
        phase = .waitingForAudio
        return id
    }

    mutating func awaitMute(_ request: String) {
        guard phase == .waitingForAudio else { return }
        phase = .muting(request)
    }

    mutating func confirmMute(_ request: String) -> Bool {
        guard phase == .muting(request) else { return false }
        phase = .agent
        return true
    }

    mutating func takeBack(unmuteRequest: String?) {
        mode = .person
        turn = nil
        phase = unmuteRequest.map(Phase.unmuting) ?? .person
    }

    func owns(_ id: String?) -> Bool {
        turn != nil && turn == id
    }
}

protocol AgentCallBridgeDelegate: AnyObject {
    /// Called on the main queue.
    func agentBridge(_ bridge: AgentCallBridge, didReceive control: [String: Any])
    /// Called on the main queue.
    func agentBridgeClientChanged(_ bridge: AgentCallBridge, connected: Bool)
}

final class AgentCallBridge: @unchecked Sendable {
    let socketPath: String
    weak var delegate: AgentCallBridgeDelegate?

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var clientGeneration = 0
    private let writeQueue = DispatchQueue(label: "EdgeLink.AgentCallBridge.write")
    /// Uplink PCM pushed by the agent, drained by AgentPhoneCallUplinkSource.
    private var uplinkBuffer = Data()
    private var uplinkHadAudio = false
    private var audioTurn: String?

    func setAudioTurn(_ turn: String?) {
        lock.lock(); defer { lock.unlock() }
        audioTurn = turn
        uplinkBuffer.removeAll()
        uplinkHadAudio = false
    }

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    static func defaultSocketPath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(EdgeLinkInstance.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("agent-bridge.sock").path
    }

    var hasClient: Bool {
        lock.lock(); defer { lock.unlock() }
        return clientFD >= 0
    }

    func start() throws {
        let directory = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(directory, 0o700)
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let previousMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousMask)
        guard bound == 0, listen(fd, 2) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        chmod(socketPath, 0o600)
        lock.lock()
        listenFD = fd
        lock.unlock()
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "EdgeLink.AgentCallBridge.accept"
        thread.start()
        DiagnosticsLog.info("agent.mac.bridge_listening")
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        let client = clientFD
        clientFD = -1
        clientGeneration += 1
        lock.unlock()
        if fd >= 0 { close(fd) }
        if client >= 0 { shutdown(client, SHUT_RDWR); close(client) }
        unlink(socketPath)
    }

    // MARK: Outgoing

    func sendControl(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            return
        }
        send(.control, data)
    }

    func sendDownlink(_ pcm: Data, turn: String) {
        send(.downlinkPCM, pcm, turn: turn)
    }

    private func send(_ type: AgentBridgeFrameType, _ payload: Data, turn: String? = nil) {
        lock.lock()
        let generation = clientGeneration
        lock.unlock()
        let frame = AgentBridgeFraming.encode(type, payload)
        writeQueue.async { [weak self] in
            guard let self else { return }
            // Do not write a queued frame to a replacement client on a reused fd.
            self.lock.lock()
            guard self.clientFD >= 0, self.clientGeneration == generation,
                  turn == nil || self.audioTurn == turn else {
                self.lock.unlock()
                return
            }
            let fd = dup(self.clientFD)
            self.lock.unlock()
            if fd >= 0 {
                defer { close(fd) }
                if self.writeAll(fd, frame) { return }
            }
            self.dropClient(generation: generation, reason: "write_failed")
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
            return true
        }
    }

    // MARK: Uplink buffer (agent speech)

    /// Takes one frame worth of agent audio, padded with silence. Returns
    /// nil when no agent audio is queued, and whether the buffer just ran
    /// dry after holding audio.
    func takeUplinkFrame(bytes: Int) -> (frame: Data, drained: Bool)? {
        lock.lock(); defer { lock.unlock() }
        guard !uplinkBuffer.isEmpty else {
            return nil
        }
        let take = min(bytes, uplinkBuffer.count)
        var frame = Data(uplinkBuffer.prefix(take))
        uplinkBuffer.removeFirst(take)
        if frame.count < bytes {
            frame.append(Data(count: bytes - frame.count))
        }
        let drained = uplinkBuffer.isEmpty && uplinkHadAudio
        if drained { uplinkHadAudio = false }
        return (frame, drained)
    }

    func clearUplink() -> Int {
        lock.lock(); defer { lock.unlock() }
        let dropped = uplinkBuffer.count
        uplinkBuffer.removeAll()
        uplinkHadAudio = false
        return dropped
    }

    var queuedUplinkMs: Int {
        lock.lock(); defer { lock.unlock() }
        return uplinkBuffer.count / 32
    }

    private func appendUplink(_ payload: Data, generation: Int) {
        guard payload.count > 36, payload.count % 2 == 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard generation == clientGeneration, let audioTurn,
              payload.prefix(36).elementsEqual(audioTurn.utf8) else { return }
        let pcm = payload.dropFirst(36)
        // Cap at 60 s of queued speech.
        if uplinkBuffer.count + pcm.count <= 16_000 * 2 * 60 {
            uplinkBuffer.append(pcm)
            uplinkHadAudio = true
        }
    }

    // MARK: Accept / read

    private func acceptLoop(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            guard Self.peerIsSameUser(client) else {
                close(client)
                DiagnosticsLog.warn("agent.mac.bridge_refused other_user")
                continue
            }
            lock.lock()
            let old = clientFD
            clientFD = client
            clientGeneration += 1
            let generation = clientGeneration
            audioTurn = nil
            uplinkBuffer.removeAll()
            uplinkHadAudio = false
            lock.unlock()
            if old >= 0 { shutdown(old, SHUT_RDWR); close(old) }
            DiagnosticsLog.info("agent.mac.bridge_client_connected replacedPrevious=\(old >= 0)")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.agentBridgeClientChanged(self, connected: true)
            }
            let reader = Thread { [weak self] in self?.readLoop(client, generation: generation) }
            reader.name = "EdgeLink.AgentCallBridge.read"
            reader.start()
        }
    }

    private static func peerIsSameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    private func readLoop(_ fd: Int32, generation: Int) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            guard let frames = AgentBridgeFraming.drain(&buffer) else {
                DiagnosticsLog.warn("agent.mac.bridge_bad_frame")
                break
            }
            for (type, payload) in frames {
                switch type {
                case .turnUplink:
                    appendUplink(payload, generation: generation)
                case .uplinkPCM:
                    continue
                case .control:
                    guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
                        continue
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isCurrent(generation) else { return }
                        self.delegate?.agentBridge(self, didReceive: object)
                    }
                case .downlinkPCM:
                    continue
                }
            }
        }
        dropClient(generation: generation, reason: "closed")
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == clientGeneration && clientFD >= 0
    }

    private func dropClient(generation: Int, reason: String) {
        lock.lock()
        guard generation == clientGeneration, clientFD >= 0 else {
            lock.unlock()
            return
        }
        let fd = clientFD
        clientFD = -1
        clientGeneration += 1
        audioTurn = nil
        uplinkBuffer.removeAll()
        uplinkHadAudio = false
        lock.unlock()
        shutdown(fd, SHUT_RDWR)
        close(fd)
        DiagnosticsLog.info("agent.mac.bridge_client_disconnected reason=\(reason)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.agentBridgeClientChanged(self, connected: false)
        }
    }
}

// MARK: - Call audio route for the agent

/// Downlink goes to the agent (and, optionally, the Mac speaker so Jason can
/// listen in).
final class AgentPhoneCallDownlinkSink: PhoneCallDownlinkSink {
    private let bridge: AgentCallBridge
    private let turn: String
    init(bridge: AgentCallBridge, turn: String) {
        self.bridge = bridge
        self.turn = turn
    }
    var routeName: String { "agent" }
    func start() throws {}
    func write(_ pcm: Data) { bridge.sendDownlink(pcm, turn: turn) }
    func stop() {}
}

/// Plays the agent's queued speech out in real time, 40 ms per tick. While
/// the agent is silent nothing is sent (2026-12-15: a constant 25 msg/s of
/// silence over the cellular relay made the call's downlink back up); the
/// phone maintains its own silent buffer during an agent turn. A short
/// silence tail lets older phones play the last frames out.
final class AgentPhoneCallUplinkSource: AgentUplinkControl {
    static let silenceTailFrames = 5

    private let bridge: AgentCallBridge
    private let onDrained: () -> Void
    private var timer: DispatchSourceTimer?
    private var tailFramesLeft = 0
    private let queue = DispatchQueue(label: "EdgeLink.AgentUplink", qos: .userInteractive)

    let turn: String

    init(bridge: AgentCallBridge, turn: String, onDrained: @escaping () -> Void) {
        self.turn = turn
        self.bridge = bridge
        self.onDrained = onDrained
    }

    var routeName: String { "agent" }

    func start(onPCM: @escaping (Data) -> Void) throws {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let frameBytes = PhoneRelayPCMFrame.frameBytes
        let interval = DispatchTimeInterval.milliseconds(PhoneRelayPCMFrame.frameMilliseconds)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if let (frame, drained) = self.bridge.takeUplinkFrame(bytes: frameBytes) {
                onPCM(frame)
                self.tailFramesLeft = Self.silenceTailFrames
                if drained {
                    self.onDrained()
                }
            } else if self.tailFramesLeft > 0 {
                self.tailFramesLeft -= 1
                onPCM(Data(count: frameBytes))
            }
        }
        self.timer = timer
        timer.resume()
    }

    func phoneReady() {
        bridge.sendControl(["event": "uplink_warm", "turn": turn])
    }

    func discardSpeech() {
        queue.sync {
            tailFramesLeft = 0
            _ = bridge.clearUplink()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        discardSpeech()
    }
}

struct AgentPhoneCallAudioRouteFactory: PhoneCallAudioRouteFactory {
    let bridge: AgentCallBridge
    let turn: String
    /// Optional listen-in sink (the Mac speaker) next to the agent.
    let makeMonitorSink: (() -> PhoneCallDownlinkSink)?
    let onDrained: () -> Void

    func makeDownlinkSink() -> PhoneCallDownlinkSink {
        let agent = AgentPhoneCallDownlinkSink(bridge: bridge, turn: turn)
        guard let makeMonitorSink else { return agent }
        return TeePhoneCallDownlinkSink([agent, makeMonitorSink()])
    }

    func makeUplinkSource() -> PhoneCallUplinkSource? {
        AgentPhoneCallUplinkSource(bridge: bridge, turn: turn, onDrained: onDrained)
    }
}
