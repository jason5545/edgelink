import AVFoundation
import EdgeLinkKit
import Foundation

// AVFoundation sinks/sources for GenericPhoneCallAudioSession.

private enum PhoneCallAudioFormats {
    static let sampleRate = Double(PhoneRelayPCMFrame.sampleRate)

    /// What the player node renders (float, the mixer's native type).
    static let playback = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!

    /// What the wire carries.
    static let wire = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: true
    )!
}

enum PhoneCallAudioDeviceError: Error {
    case converterUnavailable
    case unreadableFile(String)
}

/// Downlink → Mac speaker (default output) through an AVAudioPlayerNode.
final class SpeakerPhoneCallDownlinkSink: PhoneCallDownlinkSink {
    /// Cap on scheduled-but-unplayed audio; bursts beyond it are dropped so
    /// latency cannot grow without bound when the relay delivers in clumps.
    private static let maxQueuedFrames = 10

    private let engine: AVAudioEngine
    private let ownsEngine: Bool
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var queuedFrames = 0
    private var droppedFrames = 0
    private var running = false

    init(sharedEngine: AVAudioEngine?) {
        engine = sharedEngine ?? AVAudioEngine()
        ownsEngine = sharedEngine == nil
    }

    var routeName: String { ownsEngine ? "speaker" : "speaker(aec)" }

    func start() throws {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: PhoneCallAudioFormats.playback)
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        player.play()
        lock.lock()
        running = true
        lock.unlock()
    }

    func write(_ pcm: Data) {
        let samples = pcm.count / 2
        guard samples > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: PhoneCallAudioFormats.playback,
                  frameCapacity: AVAudioFrameCount(samples)
              ),
              let channel = buffer.floatChannelData?[0] else {
            return
        }
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        if queuedFrames >= Self.maxQueuedFrames {
            droppedFrames += 1
            let dropped = droppedFrames
            lock.unlock()
            if dropped == 1 || dropped % 100 == 0 {
                DiagnosticsLog.warn("callaudio.mac.speaker_frames_dropped count=\(dropped)")
            }
            return
        }
        queuedFrames += 1
        lock.unlock()
        buffer.frameLength = AVAudioFrameCount(samples)
        pcm.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: Int16.self)
            for index in 0..<samples {
                channel[index] = Float(Int16(littleEndian: source[index])) / 32_768
            }
        }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedFrames = max(0, self.queuedFrames - 1)
            self.lock.unlock()
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        guard wasRunning else { return }
        player.stop()
        if ownsEngine {
            engine.stop()
        }
        // Never detach from a shared engine here (see PhoneRelayDownlinkPlayer:
        // detaching while the engine tears down throws an NSException).
    }
}

/// Uplink ← Mac microphone. With echo cancellation the engine is shared with
/// the speaker sink and has Apple voice processing enabled.
final class MicrophonePhoneCallUplinkSource: PhoneCallUplinkSource {
    private let engine: AVAudioEngine
    private let ownsEngine: Bool
    private var converter: AVAudioConverter?
    private var tapInstalled = false

    init(sharedEngine: AVAudioEngine?) {
        engine = sharedEngine ?? AVAudioEngine()
        ownsEngine = sharedEngine == nil
    }

    var routeName: String { ownsEngine ? "microphone" : "microphone(aec)" }

    func start(onPCM: @escaping (Data) -> Void) throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: PhoneCallAudioFormats.wire) else {
            throw PhoneCallAudioDeviceError.converterUnavailable
        }
        converter.downmix = true
        self.converter = converter
        let ratio = PhoneCallAudioFormats.sampleRate / inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: PhoneCallAudioFormats.wire, frameCapacity: capacity) else {
                return
            }
            var consumed = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData?[0] else {
                return
            }
            onPCM(Data(bytes: samples, count: Int(output.frameLength) * 2))
        }
        tapInstalled = true
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        converter = nil
        if ownsEngine {
            engine.stop()
        }
    }
}

/// Speaker + microphone, sharing one voice-processing engine when the
/// 「通話回音消除」 toggle is on (same switch as the Xiaomi path).
final class DefaultPhoneCallAudioRouteFactory: PhoneCallAudioRouteFactory {
    private let echoCancellation: Bool
    private var sharedEngine: AVAudioEngine?
    private var sharedEngineResolved = false
    #if EDGELINK_TEST_INSTANCE
    private let test: PhoneCallAudioTestConfig?
    #endif

    init(echoCancellation: Bool) {
        self.echoCancellation = echoCancellation
        #if EDGELINK_TEST_INSTANCE
        test = EdgeLinkInstance.callAudioTestHooksEnabled ? PhoneCallAudioTestConfig.load() : nil
        #endif
    }

    private var usesMicrophone: Bool {
        #if EDGELINK_TEST_INSTANCE
        if test?.uplinkWAVPath != nil { return false }
        #endif
        return true
    }

    /// Voice processing only makes sense (and only touches the microphone)
    /// when the uplink really is the microphone.
    private func voiceProcessingEngine() -> AVAudioEngine? {
        if sharedEngineResolved {
            return sharedEngine
        }
        sharedEngineResolved = true
        guard echoCancellation, usesMicrophone else {
            return nil
        }
        let engine = AVAudioEngine()
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            if #available(macOS 14.0, *) {
                engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                        enableAdvancedDucking: true,
                        duckingLevel: .min
                    )
            }
        } catch {
            DiagnosticsLog.error("callaudio.mac.voice_processing_failed", error)
            return nil
        }
        sharedEngine = engine
        return engine
    }

    func makeDownlinkSink() -> PhoneCallDownlinkSink {
        #if EDGELINK_TEST_INSTANCE
        if let test {
            var sinks: [PhoneCallDownlinkSink] = []
            if !test.muteSpeaker {
                sinks.append(SpeakerPhoneCallDownlinkSink(sharedEngine: voiceProcessingEngine()))
            }
            if let path = test.downlinkWAVPath {
                sinks.append(WAVFilePhoneCallDownlinkSink(path: path))
            }
            if !sinks.isEmpty {
                return sinks.count == 1 ? sinks[0] : TeePhoneCallDownlinkSink(sinks)
            }
        }
        #endif
        return SpeakerPhoneCallDownlinkSink(sharedEngine: voiceProcessingEngine())
    }

    func makeUplinkSource() -> PhoneCallUplinkSource? {
        #if EDGELINK_TEST_INSTANCE
        if let path = test?.uplinkWAVPath {
            return WAVFilePhoneCallUplinkSource(path: path, delayMs: test?.uplinkDelayMs ?? 0)
        }
        #endif
        return MicrophonePhoneCallUplinkSource(sharedEngine: voiceProcessingEngine())
    }

    func finish() {
        sharedEngine?.stop()
        sharedEngine = nil
    }
}

#if EDGELINK_TEST_INSTANCE
/// Test-build-only call-audio hooks, read from the app's UserDefaults
/// domain (`defaults write <bundle id> callAudioTest… …`). Compiled only
/// with EDGELINK_TEST_INSTANCE (EdgeLinkInstance.callAudioTestHooksEnabled).
struct PhoneCallAudioTestConfig {
    static let downlinkWAVPathKey = "callAudioTestDownlinkWAVPath"
    static let uplinkWAVPathKey = "callAudioTestUplinkWAVPath"
    static let muteSpeakerKey = "callAudioTestMuteSpeaker"
    static let uplinkDelayMsKey = "callAudioTestUplinkDelayMs"

    let downlinkWAVPath: String?
    let uplinkWAVPath: String?
    let muteSpeaker: Bool
    let uplinkDelayMs: Int

    static func load(defaults: UserDefaults = .standard) -> PhoneCallAudioTestConfig {
        func path(_ key: String) -> String? {
            defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        return PhoneCallAudioTestConfig(
            downlinkWAVPath: path(downlinkWAVPathKey),
            uplinkWAVPath: path(uplinkWAVPathKey),
            muteSpeaker: defaults.bool(forKey: muteSpeakerKey),
            uplinkDelayMs: min(max(defaults.integer(forKey: uplinkDelayMsKey), 0), 10_000)
        )
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Downlink → 16 kHz mono s16 WAV file (test instance only).
final class WAVFilePhoneCallDownlinkSink: PhoneCallDownlinkSink {
    private let path: String
    private var handle: FileHandle?
    private var dataBytes = 0

    init(path: String) {
        self.path = path
    }

    var routeName: String { "wav" }

    func start() throws {
        FileManager.default.createFile(atPath: path, contents: Self.header(dataBytes: 0))
        guard let handle = FileHandle(forWritingAtPath: path) else {
            throw PhoneCallAudioDeviceError.unreadableFile(path)
        }
        try handle.seekToEnd()
        self.handle = handle
        dataBytes = 0
        DiagnosticsLog.info("callaudio.mac.test_downlink_wav_open path=\(path)")
    }

    func write(_ pcm: Data) {
        guard let handle else { return }
        do {
            try handle.write(contentsOf: pcm)
            dataBytes += pcm.count
        } catch {
            DiagnosticsLog.error("callaudio.mac.test_downlink_wav_write_failed", error)
        }
    }

    func stop() {
        guard let handle else { return }
        self.handle = nil
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: Self.header(dataBytes: dataBytes))
        try? handle.close()
        DiagnosticsLog.info("callaudio.mac.test_downlink_wav_closed path=\(path) bytes=\(dataBytes)")
    }

    static func header(dataBytes: Int) -> Data {
        var data = Data()
        func le32(_ value: Int) { var v = UInt32(value).littleEndian; data.append(Data(bytes: &v, count: 4)) }
        func le16(_ value: Int) { var v = UInt16(value).littleEndian; data.append(Data(bytes: &v, count: 2)) }
        let rate = PhoneRelayPCMFrame.sampleRate
        data.append(contentsOf: Array("RIFF".utf8)); le32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); le32(16); le16(1); le16(1); le32(rate); le32(rate * 2); le16(2); le16(16)
        data.append(contentsOf: Array("data".utf8)); le32(dataBytes)
        return data
    }
}

/// Uplink ← WAV file played in real time, 40 ms per tick (test instance only).
/// Stops emitting at end of file (the phone then releases its uplink track).
final class WAVFilePhoneCallUplinkSource: PhoneCallUplinkSource {
    private let path: String
    private let delayMs: Int
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "EdgeLink.WAVFilePhoneCallUplinkSource")

    init(path: String, delayMs: Int = 0) {
        self.path = path
        self.delayMs = delayMs
    }

    var routeName: String { "wav" }

    func start(onPCM: @escaping (Data) -> Void) throws {
        let pcm = try Self.loadPCM16kMono(path: path)
        var offset = 0
        let chunk = PhoneRelayPCMFrame.frameBytes
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(delayMs),
            repeating: .milliseconds(PhoneRelayPCMFrame.frameMilliseconds),
            leeway: .milliseconds(2)
        )
        timer.setEventHandler { [weak self] in
            guard offset < pcm.count else {
                DiagnosticsLog.info("callaudio.mac.test_uplink_wav_eof bytes=\(pcm.count)")
                self?.timer?.cancel()
                self?.timer = nil
                return
            }
            let end = min(offset + chunk, pcm.count)
            onPCM(pcm.subdata(in: offset..<end))
            offset = end
        }
        self.timer = timer
        DiagnosticsLog.info("callaudio.mac.test_uplink_wav_start path=\(path) bytes=\(pcm.count) delayMs=\(delayMs)")
        timer.resume()
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    static func loadPCM16kMono(path: String) throws -> Data {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let source = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw PhoneCallAudioDeviceError.unreadableFile(path)
        }
        try file.read(into: input)
        guard let converter = AVAudioConverter(from: source, to: PhoneCallAudioFormats.wire) else {
            throw PhoneCallAudioDeviceError.converterUnavailable
        }
        converter.downmix = true
        let ratio = PhoneCallAudioFormats.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: PhoneCallAudioFormats.wire, frameCapacity: capacity) else {
            throw PhoneCallAudioDeviceError.converterUnavailable
        }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .endOfStream
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if let error {
            throw error
        }
        guard let samples = output.int16ChannelData?[0] else {
            throw PhoneCallAudioDeviceError.converterUnavailable
        }
        return Data(bytes: samples, count: Int(output.frameLength) * 2)
    }
}
#endif
