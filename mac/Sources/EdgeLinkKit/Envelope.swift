import Foundation

public struct Envelope<Body: Codable & Sendable>: Codable, Sendable {
    public let t: String
    public let b: Body

    public init(t: String, b: Body) {
        self.t = t
        self.b = b
    }
}

public struct EmptyBody: Codable, Sendable {
    public init() {}
}

public struct StatusPingBody: Codable, Sendable {
    public let t0: Int64?

    public init(t0: Int64? = nil) {
        self.t0 = t0
    }
}

public struct StatusPongBody: Codable, Sendable {
    public let t0: Int64?
    public let ta: Int64?
    public let tb: Int64?

    public init(t0: Int64? = nil, ta: Int64? = nil, tb: Int64? = nil) {
        self.t0 = t0
        self.ta = ta
        self.tb = tb
    }
}

public enum EnvelopeType {
    public static let statusPing = "status.ping"
    public static let statusPong = "status.pong"
    public static let statusCaps = "status.caps"
    public static let inputPointer = "input.pointer"
    public static let inputKey = "input.key"
    public static let inputText = "input.text"
    public static let screenStart = "screen.start"
    public static let screenStop = "screen.stop"
    public static let screenMeta = "screen.meta"
    public static let screenViewerVisibility = "screen.viewerVisibility"
    public static let ctrlPointer = "ctrl.pointer"
    public static let ctrlKey = "ctrl.key"
    public static let ctrlText = "ctrl.text"
    public static let ctrlGlobal = "ctrl.global"
    public static let rtcOffer = "rtc.offer"
    public static let rtcAnswer = "rtc.answer"
    public static let rtcIce = "rtc.ice"
    public static let miLinkMirrorRtcOffer = "milink.mirror.rtc.offer"
    public static let miLinkMirrorRtcAnswer = "milink.mirror.rtc.answer"
    public static let miLinkMirrorRtcIce = "milink.mirror.rtc.ice"
    public static let clipboardSet = "clipboard.set"
    public static let clipboardHistoryRequest = "clipboard.history.request"
    public static let clipboardHistoryResponse = "clipboard.history.response"
    public static let clipboardBlobRequest = "clipboard.blob.request"
    public static let clipboardBlobChunk = "clipboard.blob.chunk"
    public static let notificationPost = "notification.post"
    public static let notificationRemove = "notification.remove"
    public static let smsMessage = "sms.message"
    public static let smsSend = "sms.send"
    public static let smsSendResult = "sms.send.result"
    public static let phoneAction = "phone.action"
    public static let phoneActionResult = "phone.action.result"
    public static let phoneRelayStart = "phone.relay.start"
    public static let phoneRelayEndpoint = "phone.relay.endpoint"
    public static let phoneRelayMedia = "phone.relay.media"
    public static let phoneCallStatus = "phone.call.status"
    public static let phoneLockState = "phone.lockState"
    public static let miLinkStatus = "milink.status"
    public static let miLinkFrame = "milink.frame"
    public static let miLinkMirrorMedia = "milink.mirror.media"
    public static let miLinkCommand = "milink.command"
    public static let miLinkCommandResult = "milink.command.result"
    public static let androidMicStatus = "android.mic.status"
    public static let macSleep = "mac.sleep"
    public static let macAwake = "mac.awake"
    public static let tunnelOpen = "tunnel.open"
    public static let tunnelOpenResult = "tunnel.open.result"
    public static let tunnelData = "tunnel.data"
    public static let tunnelClose = "tunnel.close"
    public static let tunnelError = "tunnel.error"
    public static let tunnelFlow = "tunnel.flow"
    public static let relayMeshDatagram = "relay.mesh.datagram"
    public static let relayChannelDatagram = "relay.channel.datagram"
    public static let relayChannelListen = "relay.channel.listen"
    public static let batteryStatus = "battery.status"
    public static let photoManifest = "photo.manifest"
    public static let photoRequest = "photo.request"
    public static let photoBegin = "photo.begin"
    public static let photoChunk = "photo.chunk"
    public static let photoAck = "photo.ack"
    public static let photoSyncRequest = "photo.sync.request"
    public static let photoStatus = "photo.status"
    public static let xiaomiTrustStatus = "xiaomi.trustStatus"
    public static let xiaomiTrustBind = "xiaomi.trustBind"
    public static let xiaomiLyraSeed = "xiaomi.lyraSeed"
    public static let xiaomiLyraSeedResult = "xiaomi.lyraSeedResult"
}

public struct InputPointerBody: Codable, Equatable, Sendable {
    public let dx: Double
    public let dy: Double
    public let scrollX: Double?
    public let scrollY: Double?
    public let btn: String?

    public init(dx: Double = 0, dy: Double = 0, scrollX: Double? = nil, scrollY: Double? = nil, btn: String? = nil) {
        self.dx = dx
        self.dy = dy
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.btn = btn
    }
}

public struct InputKeyBody: Codable, Equatable, Sendable {
    public let key: String
    public let mods: [String]

    public init(key: String, mods: [String] = []) {
        self.key = key
        self.mods = mods
    }
}

public struct InputTextBody: Codable, Equatable, Sendable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct ScreenMetaBody: Codable, Equatable, Sendable {
    public let w: Int
    public let h: Int
    public let scale: Double
    public let dpi: Int

    public init(w: Int, h: Int, scale: Double, dpi: Int) {
        self.w = w
        self.h = h
        self.scale = scale
        self.dpi = dpi
    }
}

public struct ScreenViewerVisibilityBody: Codable, Equatable, Sendable {
    public let visible: Bool

    public init(visible: Bool) {
        self.visible = visible
    }
}

public struct CtrlPointerBody: Codable, Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let action: String
    public let wheelDy: Int?

    public init(x: Int, y: Int, action: String, wheelDy: Int? = nil) {
        self.x = x
        self.y = y
        self.action = action
        self.wheelDy = wheelDy
    }
}

public struct CtrlKeyBody: Codable, Equatable, Sendable {
    public let key: String
    public let down: Bool
    public let mods: [String]

    public init(key: String, down: Bool, mods: [String] = []) {
        self.key = key
        self.down = down
        self.mods = mods
    }
}

public struct CtrlTextBody: Codable, Equatable, Sendable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct CtrlGlobalBody: Codable, Equatable, Sendable {
    public let action: String

    public init(action: String) {
        self.action = action
    }
}

public struct RtcSdpBody: Codable, Equatable, Sendable {
    public let sdp: String

    public init(sdp: String) {
        self.sdp = sdp
    }
}

public struct RtcIceBody: Codable, Equatable, Sendable {
    public let mid: String
    public let index: Int
    public let candidate: String

    public init(mid: String, index: Int, candidate: String) {
        self.mid = mid
        self.index = index
        self.candidate = candidate
    }
}

public struct MiLinkMirrorRtcOfferBody: Codable, Equatable, Sendable {
    public let sessionId: String
    public let sdp: String

    public init(sessionId: String, sdp: String) {
        self.sessionId = sessionId
        self.sdp = sdp
    }
}

public struct MiLinkMirrorRtcAnswerBody: Codable, Equatable, Sendable {
    public let sessionId: String
    public let sdp: String

    public init(sessionId: String, sdp: String) {
        self.sessionId = sessionId
        self.sdp = sdp
    }
}

public struct MiLinkMirrorRtcIceBody: Codable, Equatable, Sendable {
    public let sessionId: String
    public let mid: String
    public let index: Int
    public let candidate: String

    public init(sessionId: String, mid: String, index: Int, candidate: String) {
        self.sessionId = sessionId
        self.mid = mid
        self.index = index
        self.candidate = candidate
    }
}

public struct ClipboardSetBody: Codable, Equatable, Sendable {
    public let text: String
    public let ts: Int64
    public let hash: String
    public let kind: String?
    public let thumbnailBase64: String?
    public let sourceDeviceId: String?

    public init(text: String, ts: Int64, hash: String, kind: String? = nil, thumbnailBase64: String? = nil, sourceDeviceId: String? = nil) {
        self.text = text
        self.ts = ts
        self.hash = hash
        self.kind = kind
        self.thumbnailBase64 = thumbnailBase64
        self.sourceDeviceId = sourceDeviceId
    }
}

public enum ClipboardKind: String, Codable, Equatable, Sendable {
    case text
    case image
    case html
    case file

    public init?(intValue value: Int) {
        switch value {
        case 0: self = .text
        case 1: self = .image
        case 2: self = .html
        case 3: self = .file
        default: return nil
        }
    }

    public var intValue: Int {
        switch self {
        case .text: return 0
        case .image: return 1
        case .html: return 2
        case .file: return 3
        }
    }
}

public struct StatusCapsBody: Codable, Equatable, Sendable {
    public let clipboardHistory: Bool
    public let clipboardThumbnail: Bool
    public let clipboardBlob: Bool
    public let photoSync: Bool
    public let mirrorTurnDataChannel: Bool
    public let deviceName: String?
    /// Phone's call-audio backend: "xiaomi_milink" | "aosp_telephony" | "none"; nil from older phones.
    public let callAudioBackend: String?

    public init(clipboardHistory: Bool = true, clipboardThumbnail: Bool = true, clipboardBlob: Bool = true, photoSync: Bool = false, mirrorTurnDataChannel: Bool = false, deviceName: String? = nil, callAudioBackend: String? = nil) {
        self.clipboardHistory = clipboardHistory
        self.clipboardThumbnail = clipboardThumbnail
        self.clipboardBlob = clipboardBlob
        self.photoSync = photoSync
        self.mirrorTurnDataChannel = mirrorTurnDataChannel
        self.deviceName = deviceName
        self.callAudioBackend = callAudioBackend
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clipboardHistory = try container.decodeIfPresent(Bool.self, forKey: .clipboardHistory) ?? false
        clipboardThumbnail = try container.decodeIfPresent(Bool.self, forKey: .clipboardThumbnail) ?? false
        clipboardBlob = try container.decodeIfPresent(Bool.self, forKey: .clipboardBlob) ?? false
        photoSync = try container.decodeIfPresent(Bool.self, forKey: .photoSync) ?? false
        mirrorTurnDataChannel = try container.decodeIfPresent(Bool.self, forKey: .mirrorTurnDataChannel) ?? false
        deviceName = try container.decodeIfPresent(String.self, forKey: .deviceName)
        callAudioBackend = try container.decodeIfPresent(String.self, forKey: .callAudioBackend)
    }
}

public struct ClipboardHistoryRequestBody: Codable, Equatable, Sendable {
    public let sinceTs: Int64?
    public let limit: Int?

    public init(sinceTs: Int64? = nil, limit: Int? = nil) {
        self.sinceTs = sinceTs
        self.limit = limit
    }
}

public struct ClipboardHistoryItemBody: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let ts: Int64
    public let hash: String
    public let text: String?
    public let thumbnailBase64: String?
    public let sourceDeviceId: String?

    public init(
        id: String,
        kind: String,
        ts: Int64,
        hash: String,
        text: String? = nil,
        thumbnailBase64: String? = nil,
        sourceDeviceId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.ts = ts
        self.hash = hash
        self.text = text
        self.thumbnailBase64 = thumbnailBase64
        self.sourceDeviceId = sourceDeviceId
    }
}

public struct ClipboardHistoryResponseBody: Codable, Equatable, Sendable {
    public let items: [ClipboardHistoryItemBody]

    public init(items: [ClipboardHistoryItemBody]) {
        self.items = items
    }
}

public struct ClipboardBlobRequestBody: Codable, Equatable, Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

public struct ClipboardBlobChunkBody: Codable, Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let fin: Bool
    public let hash: String?
    public let mime: String?
    public let payloadBase64: String

    public init(id: String, seq: Int, fin: Bool, hash: String? = nil, mime: String? = nil, payloadBase64: String) {
        self.id = id
        self.seq = seq
        self.fin = fin
        self.hash = hash
        self.mime = mime
        self.payloadBase64 = payloadBase64
    }
}

public struct NotificationPostBody: Codable, Equatable, Sendable {
    public let id: String
    public let sourceDeviceId: String?
    public let sourcePlatform: String?
    public let app: String
    public let bundle: String?
    public let iconPngBase64: String?
    public let title: String
    public let text: String
    public let subtitle: String?
    public let ts: Int64

    public init(
        id: String,
        sourceDeviceId: String? = nil,
        sourcePlatform: String? = nil,
        app: String,
        bundle: String? = nil,
        iconPngBase64: String? = nil,
        title: String,
        text: String,
        subtitle: String? = nil,
        ts: Int64
    ) {
        self.id = id
        self.sourceDeviceId = sourceDeviceId
        self.sourcePlatform = sourcePlatform
        self.app = app
        self.bundle = bundle
        self.iconPngBase64 = iconPngBase64
        self.title = title
        self.text = text
        self.subtitle = subtitle
        self.ts = ts
    }
}

public struct NotificationRemoveBody: Codable, Equatable, Sendable {
    public let id: String
    public let sourceDeviceId: String?

    public init(id: String, sourceDeviceId: String? = nil) {
        self.id = id
        self.sourceDeviceId = sourceDeviceId
    }
}

public struct SmsMessageBody: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let sourceDeviceId: String?
    public let sourcePlatform: String?
    public let address: String
    public let text: String
    public let direction: String
    public let isBackfill: Bool
    public let ts: Int64

    public init(
        id: String,
        sourceDeviceId: String? = nil,
        sourcePlatform: String? = nil,
        address: String,
        text: String,
        direction: String,
        isBackfill: Bool = false,
        ts: Int64
    ) {
        self.id = id
        self.sourceDeviceId = sourceDeviceId
        self.sourcePlatform = sourcePlatform
        self.address = address
        self.text = text
        self.direction = direction
        self.isBackfill = isBackfill
        self.ts = ts
    }
}

public struct SmsSendBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let to: String
    public let text: String

    public init(requestId: String, to: String, text: String) {
        self.requestId = requestId
        self.to = to
        self.text = text
    }
}

public struct SmsSendResultBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let to: String
    public let success: Bool
    public let error: String?
    public let ts: Int64

    public init(requestId: String, to: String, success: Bool, error: String? = nil, ts: Int64) {
        self.requestId = requestId
        self.to = to
        self.success = success
        self.error = error
        self.ts = ts
    }
}

public struct PhoneActionBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let action: String
    public let number: String?
    public let relayHost: String?
    public let relayPort: Int?
    public let relaySessionId: String?
    public let relayControlPort: Int?
    public let lanHost: String?
    public let lanPort: Int?
    public let lanProbePort: Int?
    // Native Xiaomi relay dial already placed the call — attach the audio
    // bridge without placing a second call.
    public let skipDial: Bool?
    // The Mac's lyra device id, forwarded so the Android fallback dial can
    // write the official handleRelayDialRequest OUTGOING_CALL_EXTRAS
    // (telecomm.EXTRA_CALL_RELAYED / EXTRA_RELAY_ANSWERED /
    // EXTRA_RELAY_DEVICE_ID). Without them the bridge-dialed call looks
    // like a plain local call: no relay connection registration, InCallUI
    // keeps the EARPIECE route and the local mic/speaker live (live
    // 2026-09-05 19:04: "兩邊都出聲" — the phone played the call out loud
    // while the MirrorCall media ran in parallel).
    public let peerDeviceId: String?

    public init(
        requestId: String,
        action: String,
        number: String? = nil,
        relayHost: String? = nil,
        relayPort: Int? = nil,
        relaySessionId: String? = nil,
        relayControlPort: Int? = nil,
        lanHost: String? = nil,
        lanPort: Int? = nil,
        lanProbePort: Int? = nil,
        skipDial: Bool? = nil,
        peerDeviceId: String? = nil
    ) {
        self.requestId = requestId
        self.action = action
        self.number = number
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.relaySessionId = relaySessionId
        self.relayControlPort = relayControlPort
        self.lanHost = lanHost
        self.lanPort = lanPort
        self.lanProbePort = lanProbePort
        self.skipDial = skipDial
        self.peerDeviceId = peerDeviceId
    }
}

public struct PhoneActionResultBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let action: String
    public let success: Bool
    public let error: String?
    public let ts: Int64

    public init(requestId: String, action: String, success: Bool, error: String? = nil, ts: Int64) {
        self.requestId = requestId
        self.action = action
        self.success = success
        self.error = error
        self.ts = ts
    }
}

public struct PhoneRelayStartRequestBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let reason: String
    public let ts: Int64

    public init(requestId: String, reason: String, ts: Int64) {
        self.requestId = requestId
        self.reason = reason
        self.ts = ts
    }
}

public struct PhoneRelayEndpointBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let relayHost: String?
    public let relayPort: Int?
    public let relaySessionId: String?
    public let relayControlPort: Int?
    public let lanHost: String?
    public let lanPort: Int?
    public let lanProbePort: Int?
    public let success: Bool
    public let error: String?
    public let ts: Int64

    public init(
        requestId: String,
        relayHost: String? = nil,
        relayPort: Int? = nil,
        relaySessionId: String? = nil,
        relayControlPort: Int? = nil,
        lanHost: String? = nil,
        lanPort: Int? = nil,
        lanProbePort: Int? = nil,
        success: Bool = true,
        error: String? = nil,
        ts: Int64
    ) {
        self.requestId = requestId
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.relaySessionId = relaySessionId
        self.relayControlPort = relayControlPort
        self.lanHost = lanHost
        self.lanPort = lanPort
        self.lanProbePort = lanProbePort
        self.success = success
        self.error = error
        self.ts = ts
    }
}

public struct PhoneRelayMediaBody: Codable, Equatable, Sendable {
    public let sessionId: String
    public let direction: String
    public let kind: String
    public let dataBase64: String?
    public let bytes: Int?
    public let sequence: Int?
    public let event: String?
    public let ts: Int64
    /// kind=pcm only: "pcm_s16le" (docs/protocol.md「通用 AOSP 通話音訊」).
    public let codec: String?
    /// kind=pcm only: 16000.
    public let sampleRate: Int?
    /// kind=pcm only: 1.
    public let channels: Int?
    /// kind=status only: short machine-readable reason (never audio or numbers).
    public let detail: String?

    public init(
        sessionId: String,
        direction: String,
        kind: String,
        dataBase64: String? = nil,
        bytes: Int? = nil,
        sequence: Int? = nil,
        event: String? = nil,
        ts: Int64,
        codec: String? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        detail: String? = nil
    ) {
        self.sessionId = sessionId
        self.direction = direction
        self.kind = kind
        self.dataBase64 = dataBase64
        self.bytes = bytes
        self.sequence = sequence
        self.event = event
        self.ts = ts
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.detail = detail
    }
}

public struct MiLinkMirrorMediaBody: Codable, Equatable, Sendable {
    public let sessionId: String
    public let direction: String
    public let kind: String
    public let dataBase64: String?
    public let bytes: Int?
    public let sequence: Int?
    public let event: String?
    public let ts: Int64

    public init(
        sessionId: String,
        direction: String,
        kind: String,
        dataBase64: String? = nil,
        bytes: Int? = nil,
        sequence: Int? = nil,
        event: String? = nil,
        ts: Int64
    ) {
        self.sessionId = sessionId
        self.direction = direction
        self.kind = kind
        self.dataBase64 = dataBase64
        self.bytes = bytes
        self.sequence = sequence
        self.event = event
        self.ts = ts
    }
}

public struct PhoneCallStatusBody: Codable, Equatable, Sendable {
    public let callId: String
    public let state: String
    public let handle: String?
    public let displayName: String?
    public let direction: String?
    public let canAnswer: Bool
    public let canHangUp: Bool
    public let isActive: Bool
    public let reason: String
    public let ts: Int64

    public init(
        callId: String,
        state: String,
        handle: String? = nil,
        displayName: String? = nil,
        direction: String? = nil,
        canAnswer: Bool = false,
        canHangUp: Bool = false,
        isActive: Bool = false,
        reason: String,
        ts: Int64
    ) {
        self.callId = callId
        self.state = state
        self.handle = handle
        self.displayName = displayName
        self.direction = direction
        self.canAnswer = canAnswer
        self.canHangUp = canHangUp
        self.isActive = isActive
        self.reason = reason
        self.ts = ts
    }
}

public struct AndroidMicStatusBody: Codable, Equatable, Sendable {
    public let active: Bool
    public let source: Int?
    public let sourceName: String?
    public let sessionId: Int?
    public let silenced: Bool?
    public let activeRecordingCount: Int
    public let reason: String
    public let ts: Int64

    public init(
        active: Bool,
        source: Int? = nil,
        sourceName: String? = nil,
        sessionId: Int? = nil,
        silenced: Bool? = nil,
        activeRecordingCount: Int = 0,
        reason: String,
        ts: Int64
    ) {
        self.active = active
        self.source = source
        self.sourceName = sourceName
        self.sessionId = sessionId
        self.silenced = silenced
        self.activeRecordingCount = activeRecordingCount
        self.reason = reason
        self.ts = ts
    }
}

public struct MiLinkServiceCapabilityBody: Codable, Equatable, Sendable {
    public let id: String
    public let packageName: String
    public let appName: String
    public let serviceName: String
    public let category: String
    public let route: String
    public let available: Bool
    public let preferred: Bool
    public let bindAction: String?
    public let evidence: String

    public init(
        id: String,
        packageName: String,
        appName: String,
        serviceName: String,
        category: String,
        route: String,
        available: Bool,
        preferred: Bool = false,
        bindAction: String? = nil,
        evidence: String
    ) {
        self.id = id
        self.packageName = packageName
        self.appName = appName
        self.serviceName = serviceName
        self.category = category
        self.route = route
        self.available = available
        self.preferred = preferred
        self.bindAction = bindAction
        self.evidence = evidence
    }
}

public struct MiLinkStatusBody: Codable, Equatable, Sendable {
    public let sourceDeviceId: String?
    public let sourcePlatform: String
    public let route: String
    public let officialDiscoveryRequired: Bool
    public let available: Bool
    public let rootProbeOk: Bool
    public let attributionProbeOk: Bool
    public let messengerTransportOk: Bool
    public let castServiceOk: Bool
    public let phoneContinuityOk: Bool?
    public let phoneCallRelayServiceOk: Bool?
    public let phoneMediaRelayCallbackOk: Bool?
    public let phoneRemoteDeviceCount: Int?
    public let phoneMediaRelayCandidateCount: Int?
    public let services: [MiLinkServiceCapabilityBody]?
    public let preferredRoutes: [String: String]?
    public let mirrorScreenRemoteActive: Bool?
    public let lyraMeshPorts: [Int]?
    public let summary: String
    public let ts: Int64

    public init(
        sourceDeviceId: String? = nil,
        sourcePlatform: String = "android",
        route: String = "edgelink.secure",
        officialDiscoveryRequired: Bool = false,
        available: Bool,
        rootProbeOk: Bool,
        attributionProbeOk: Bool,
        messengerTransportOk: Bool,
        castServiceOk: Bool,
        phoneContinuityOk: Bool? = nil,
        phoneCallRelayServiceOk: Bool? = nil,
        phoneMediaRelayCallbackOk: Bool? = nil,
        phoneRemoteDeviceCount: Int? = nil,
        phoneMediaRelayCandidateCount: Int? = nil,
        services: [MiLinkServiceCapabilityBody]? = nil,
        preferredRoutes: [String: String]? = nil,
        mirrorScreenRemoteActive: Bool? = nil,
        lyraMeshPorts: [Int]? = nil,
        summary: String,
        ts: Int64
    ) {
        self.sourceDeviceId = sourceDeviceId
        self.sourcePlatform = sourcePlatform
        self.route = route
        self.officialDiscoveryRequired = officialDiscoveryRequired
        self.available = available
        self.rootProbeOk = rootProbeOk
        self.attributionProbeOk = attributionProbeOk
        self.messengerTransportOk = messengerTransportOk
        self.castServiceOk = castServiceOk
        self.phoneContinuityOk = phoneContinuityOk
        self.phoneCallRelayServiceOk = phoneCallRelayServiceOk
        self.phoneMediaRelayCallbackOk = phoneMediaRelayCallbackOk
        self.phoneRemoteDeviceCount = phoneRemoteDeviceCount
        self.phoneMediaRelayCandidateCount = phoneMediaRelayCandidateCount
        self.services = services
        self.preferredRoutes = preferredRoutes
        self.mirrorScreenRemoteActive = mirrorScreenRemoteActive
        self.lyraMeshPorts = lyraMeshPorts
        self.summary = summary
        self.ts = ts
    }
}

public struct MiLinkFrameBody: Codable, Equatable, Sendable {
    public let sourceDeviceId: String?
    public let sourcePlatform: String
    public let route: String
    public let clientNo: String
    public let sequence: Int
    public let dataBase64: String
    public let bytes: Int
    public let hasNext: Bool
    public let ts: Int64

    public init(
        sourceDeviceId: String? = nil,
        sourcePlatform: String = "android",
        route: String = "edgelink.secure",
        clientNo: String,
        sequence: Int,
        dataBase64: String,
        bytes: Int,
        hasNext: Bool,
        ts: Int64
    ) {
        self.sourceDeviceId = sourceDeviceId
        self.sourcePlatform = sourcePlatform
        self.route = route
        self.clientNo = clientNo
        self.sequence = sequence
        self.dataBase64 = dataBase64
        self.bytes = bytes
        self.hasNext = hasNext
        self.ts = ts
    }
}

public struct PhotoManifestItemBody: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mime: String
    public let bytes: Int64
    public let dateTakenMs: Int64
    public let isVideo: Bool

    public init(id: String, name: String, mime: String, bytes: Int64, dateTakenMs: Int64, isVideo: Bool = false) {
        self.id = id
        self.name = name
        self.mime = mime
        self.bytes = bytes
        self.dateTakenMs = dateTakenMs
        self.isVideo = isVideo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        mime = try container.decode(String.self, forKey: .mime)
        bytes = try container.decode(Int64.self, forKey: .bytes)
        dateTakenMs = try container.decode(Int64.self, forKey: .dateTakenMs)
        isVideo = try container.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
    }
}

public struct PhotoManifestBody: Codable, Equatable, Sendable {
    public let items: [PhotoManifestItemBody]

    public init(items: [PhotoManifestItemBody]) {
        self.items = items
    }
}

public struct PhotoRequestBody: Codable, Equatable, Sendable {
    public let ids: [String]

    public init(ids: [String]) {
        self.ids = ids
    }
}

public struct PhotoBeginBody: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mime: String
    public let bytes: Int64
    public let dateTakenMs: Int64
    public let isVideo: Bool

    public init(id: String, name: String, mime: String, bytes: Int64, dateTakenMs: Int64, isVideo: Bool = false) {
        self.id = id
        self.name = name
        self.mime = mime
        self.bytes = bytes
        self.dateTakenMs = dateTakenMs
        self.isVideo = isVideo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        mime = try container.decode(String.self, forKey: .mime)
        bytes = try container.decode(Int64.self, forKey: .bytes)
        dateTakenMs = try container.decode(Int64.self, forKey: .dateTakenMs)
        isVideo = try container.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
    }
}

public struct PhotoChunkBody: Codable, Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let fin: Bool
    public let hash: String?
    public let payloadBase64: String

    public init(id: String, seq: Int, fin: Bool, hash: String? = nil, payloadBase64: String) {
        self.id = id
        self.seq = seq
        self.fin = fin
        self.hash = hash
        self.payloadBase64 = payloadBase64
    }
}

public struct PhotoAckBody: Codable, Equatable, Sendable {
    public let ids: [String]
    public let failedIds: [String]

    public init(ids: [String], failedIds: [String] = []) {
        self.ids = ids
        self.failedIds = failedIds
    }
}

public struct PhotoStatusBody: Codable, Equatable, Sendable {
    public let state: String
    public let total: Int
    public let done: Int
    public let ts: Int64

    public init(state: String, total: Int = 0, done: Int = 0, ts: Int64) {
        self.state = state
        self.total = total
        self.done = done
        self.ts = ts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(String.self, forKey: .state)
        total = try container.decodeIfPresent(Int.self, forKey: .total) ?? 0
        done = try container.decodeIfPresent(Int.self, forKey: .done) ?? 0
        ts = try container.decode(Int64.self, forKey: .ts)
    }
}

public struct BatteryStatusBody: Codable, Equatable, Sendable {
    public let level: Int
    public let charging: Bool
    public let plugged: String?
    public let temperature: Double?
    public let ts: Int64

    public init(level: Int, charging: Bool, plugged: String? = nil, temperature: Double? = nil, ts: Int64) {
        self.level = level
        self.charging = charging
        self.plugged = plugged
        self.temperature = temperature
        self.ts = ts
    }
}

// Truthful keyguard state reported by the EdgeLink Android app itself
// (KeyguardManager.isDeviceLocked), pushed on lock/unlock transitions and on
// session connect. duo.screen status polls on om1 are unreliable (they return
// enable=0 placeholders that default to "unlocked"), so the mirror lock mask
// falls back to this signal.
public struct PhoneLockStateBody: Codable, Equatable, Sendable {
    public let locked: Bool
    public let ts: Int64

    public init(locked: Bool, ts: Int64) {
        self.locked = locked
        self.ts = ts
    }
}

// TDIF (小米互聯) pairing state pushed to the phone: the phone cannot
// cheaply query its own TA bind slot, so the Mac — which receives the
// truthful duo.screen bindStatus — is the source of truth.
public struct XiaomiTrustStatusBody: Codable, Equatable, Sendable {
    public let paired: Bool
    public let ts: Int64

    public init(paired: Bool, ts: Int64) {
        self.paired = paired
        self.ts = ts
    }
}

// Lyra identity-store seeding (route C): the Mac owns the identity material
// (P-256 pubkey + 32B ticket in MiTrustTicketStore) and asks the phone to
// write identity-cred/identity-ticket into mi_connect's storage.lyra via its
// Shizuku executor. action: "status" (read-only check) or "seed".
public struct XiaomiLyraSeedBody: Codable, Equatable, Sendable {
    public let action: String
    public let deviceId: String
    public let cred: String?
    public let ticket: String?

    public init(action: String, deviceId: String, cred: String? = nil, ticket: String? = nil) {
        self.action = action
        self.deviceId = deviceId
        self.cred = cred
        self.ticket = ticket
    }
}

public struct XiaomiLyraSeedResultBody: Codable, Equatable, Sendable {
    public let action: String
    public let deviceId: String
    public let ok: Bool
    public let hasCred: Bool
    public let hasTicket: Bool
    public let credNotAfter: Int64?
    public let output: String

    public init(
        action: String,
        deviceId: String,
        ok: Bool,
        hasCred: Bool = false,
        hasTicket: Bool = false,
        credNotAfter: Int64? = nil,
        output: String = ""
    ) {
        self.action = action
        self.deviceId = deviceId
        self.ok = ok
        self.hasCred = hasCred
        self.hasTicket = hasTicket
        self.credNotAfter = credNotAfter
        self.output = output
    }
}

public struct MiLinkCommandBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let command: String
    public let args: [String: String]
    public let ts: Int64

    public init(
        requestId: String,
        command: String,
        args: [String: String] = [:],
        ts: Int64
    ) {
        self.requestId = requestId
        self.command = command
        self.args = args
        self.ts = ts
    }
}

public struct MiLinkCommandResultBody: Codable, Equatable, Sendable {
    public let requestId: String
    public let command: String
    public let success: Bool
    public let route: String
    public let message: String
    public let data: [String: String]
    public let ts: Int64

    public init(
        requestId: String,
        command: String,
        success: Bool,
        route: String,
        message: String,
        data: [String: String] = [:],
        ts: Int64
    ) {
        self.requestId = requestId
        self.command = command
        self.success = success
        self.route = route
        self.message = message
        self.data = data
        self.ts = ts
    }
}
