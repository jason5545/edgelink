import AppKit
import Combine
import CryptoKit
import EdgeLinkKit
import Foundation
import IOKit.pwr_mgt

enum XiaomiTrustPairing {
    case unknown
    case paired
    case unpaired
}

@MainActor
final class EdgeLinkRuntime: ObservableObject {
    private static let secureKeepaliveIntervalNanoseconds: UInt64 = 5_000_000_000
    private static let wheelDragStepIntervalSeconds: TimeInterval = 0.025
    private static let wheelDragEndDelaySeconds: TimeInterval = 0.12
    private static let securePongTimeoutSeconds: TimeInterval = 15
    private static let disconnectStopFlushTimeoutNanoseconds: UInt64 = 1_500_000_000
    private static let androidMetaAltLeft = 0x10
    private static let androidMetaAltRight = 0x20
    private static let androidMetaShiftLeft = 0x40
    private static let androidMetaShiftRight = 0x80
    private static let androidMetaCtrlLeft = 0x2_000
    private static let androidMetaCtrlRight = 0x4_000
    private static let androidMetaWinLeft = 0x2_0000
    private static let androidMetaWinRight = 0x4_0000
    private static var allowXiaomiScreenPrimaryRoute: Bool {
        UserDefaults.standard.object(forKey: xiaomiScreenPrimaryRouteDefaultsKey) as? Bool ?? true
    }

    @Published private(set) var localDeviceId = "Registering..."
    @Published private(set) var peerName = "No paired Android"
    @Published private(set) var peerDeviceId = ""
    @Published private(set) var connectionStatus = "Starting"
    @Published private(set) var isConnected = false {
        didSet {
            guard isConnected != oldValue else { return }
            handleConnectionStateChanged(connected: isConnected)
        }
    }
    @Published private(set) var canDisconnect = false
    @Published private(set) var tunnelAdbPort: Int?
    @Published private(set) var tunnelStatusText = ""
    @Published private(set) var pairingSAS = ""
    @Published private(set) var pairingPeerName = ""
    @Published private(set) var pairingStatus = ""
    @Published private(set) var isPairing = false
    @Published private(set) var canAcceptPairing = false
    @Published private(set) var macNotificationSyncEnabled: Bool
    @Published private(set) var verificationCodeSystemBridgeEnabled: Bool
    @Published private(set) var verificationCodeAutoCopyEnabled: Bool
    @Published private(set) var latestVerificationCode: VerificationCodeCandidate?
    @Published private(set) var smsMessages: [SmsMessageBody] = []
    @Published private(set) var smsSendStatus = ""
    @Published private(set) var phoneCallStatus = ""
    @Published private(set) var incomingPhoneCallLabel = ""
    @Published private(set) var lastDialedPhoneNumber: String
    @Published private(set) var isPhoneCallActive = false
    @Published private(set) var phoneRelayEchoCancellationEnabled: Bool
    @Published private(set) var latestMiLinkStatus: MiLinkStatusBody?
    @Published private(set) var xiaomiTrustPairing: XiaomiTrustPairing = .unknown
    @Published private(set) var latestMiLinkFrame: MiLinkFrameBody?
    @Published private(set) var xiaomiMiLinkCommandStatus = ""
    @Published private(set) var xiaomiHyperConnectAvailable = XiaomiHyperConnectBridge.isInstalled
    @Published private(set) var xiaomiMiShareDiscoveryStatus = String(localized: "小米快傳 discovery：準備中")
    @Published private(set) var xiaomiMiSharePublishedDeviceId = ""
    @Published private(set) var xiaomiMiShareDiscoveredPeers: [XiaomiMiShareDiscoveredPeer] = []
    @Published private(set) var isPhoneScreenSessionActive = false
    @Published private(set) var isPhoneScreenViewerVisible = false
    @Published private(set) var hasViewedPhoneScreen = false
    @Published private(set) var phoneBatteryLevel: Int?
    @Published private(set) var phoneBatteryCharging = false
    @Published private(set) var phoneBatterySource = ""
    @Published private(set) var photoSyncEnabled: Bool
    @Published private(set) var photoSyncStatus = ""

    private let identityStore = KeychainIdentityStore()
    private let pairingStore: ApplicationSupportPairingStore?
    private let registrar: WorkerDeviceRegistrar
    private let relayTransport: RelayTransport
    private let pairingTransport: PairingTransport
    private let lanTransport = LANTransport()
    private let clipboardSync = ClipboardSync()
    private let clipboardHistoryStore: ClipboardHistoryStore? = {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return ClipboardHistoryStore(directory: base.appendingPathComponent(EdgeLinkInstance.applicationSupportDirectoryName, isDirectory: true))
    }()
    private var peerCapabilityHistory = false
    private var peerCapabilityThumbnail = false
    private var peerCapabilityBlob = false
    private var clipboardBlobReassembler = ClipboardBlobReassembler()
    private var pendingClipboardBlobId: String?
    private var pendingClipboardBlobCompletion: ((Bool) -> Void)?
    private var pendingClipboardBlobTimeout: Task<Void, Never>?
    private var pendingClipboardBlobUserInitiated = false
    @Published private(set) var clipboardHistoryItems: [ClipboardHistoryItemBody] = []
    @Published private(set) var clipboardHistoryStatus = ""
    @Published private(set) var fetchingClipboardBlobId: String?
    @Published private(set) var peerClipboardBlobSupported = false
    private let notificationPresenter = MacNotificationPresenter()
    private lazy var photoSyncService: MacPhotoSyncService? = {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return MacPhotoSyncService(
            directory: base.appendingPathComponent("\(EdgeLinkInstance.applicationSupportDirectoryName)/photo-sync", isDirectory: true),
            onImportDone: { [weak self] acked, failed in
                Task { @MainActor in
                    self?.sendPhotoAck(acked: acked, failed: failed)
                }
            },
            onStatus: { [weak self] text in
                Task { @MainActor in
                    self?.photoSyncStatus = text
                }
            }
        )
    }()
    private let incomingCallPresenter = MacIncomingCallPresenter()
    private let verificationCodeBridge = MacVerificationCodeBridge()
    private let macNotificationSource = MacNotificationDatabaseSource()
    private let screenSession = MacScreenSession()
    private let turnCredentialClient: TurnCredentialClient
    private let presenceClient: PresenceClient
    private let phoneRelayAudioController = PhoneRelayAudioController()
    private let callRelayCloudflareBridge: CallRelayCloudflareBridge
    private let phoneRelaySession = MacPhoneRelaySession()
    private let phoneRelayProbe = MiLinkPhoneRelayProbe()
    private let mirrorCallTrigger = MirrorCallTriggerDriver()
    private let xiaomiMirrorRTSPDiagnosticSource = XiaomiMirrorRTSPDiagnosticSource()
    private let xiaomiMiShareDiscovery = XiaomiMiShareDiscovery()
    private var lyraFileSendSession: LyraFileSendSession?
    let macTrustManager = MacTrustManager()
    private var lyraCastTrustSession: LyraCastTrustSession?
    private let tunnelManager = TunnelManager()
    private let encoder = JSONEncoder()
    private var currentSession: SecureSessionHost?
    private var localIdentity: LocalIdentity?
    private var pairingTask: Task<Void, Never>?
    private var pendingPairing: MacPendingPairing?
    private var task: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var currentPeer: PinnedPeer?
    private var currentConnectionGeneration: UUID?
    private var currentChannel: ByteChannel?
    private var currentChannelGeneration: UUID?
    private var currentChannelTransport: String?
    private var lanSessionListener: LANSessionListener?
    private var lanSessionTask: Task<Void, Never>?
    private var lanSessionListenerRestartTask: Task<Void, Never>?
    private var hostSessionDidConnect = false
    private var lastSecurePongAt = Date.distantPast
    private var relaySecureRttMs: Int64?
    private var relayClockOffsetMs: Int64?
    private let relayClockSyncBox = RelayClockSyncBox()
    private var pendingAwakeNotification = false
    private var resumeConnectionAfterWake = false
    private lazy var xiaomiMirrorFlow = XiaomiMirrorFlowController(trustManager: macTrustManager)
    private var systemSleepWakeCancellables = Set<AnyCancellable>()
    private var pendingSmsSends: [String: SmsSendBody] = [:]
    private var pendingPhoneActions: [String: PhoneActionBody] = [:]
    /// 即時 DTMF 等「成功不更新 phoneCallStatus」的 action；失敗仍照常更新。
    private var quietPhoneActionRequestIds = Set<String>()
    private var activePhoneRelaySessionId: String?
    // Generic AOSP call audio (non-Xiaomi phones): see GenericPhoneCallAudio.swift.
    private var genericCallAudioSession: GenericPhoneCallAudioSession?
    private var genericCallAudioSender: SerialEnvelopeSender?
    private let genericCallAudioQueue = DispatchQueue(label: "EdgeLink.GenericCallAudio")
    // Local call-agent bridge (AgentCallBridge.swift).
    private var agentBridge: AgentCallBridge?
    private var agentBridgeDelegateBox: AgentBridgeDelegateBox?
    @Published private(set) var callHandoff = AgentCallHandoff()
    @Published private(set) var agentServiceReady = false
    @Published private(set) var agentWaiting = false
    @Published private(set) var callAudioReady = false
    @Published private(set) var handoffNotice = ""
    private var agentMuteTimeout: Task<Void, Never>?
    private var monitorAgentCall = false
    private var phoneRelaySourceSequence = 0
    private var phoneRelaySourceSendFailed = false
    private var phoneCallStatuses: [String: PhoneCallStatusBody] = [:]
    private var androidMicRelayArmed = false
    private var phoneRelayProbeRunning = false
    private var phoneRelaySessionRunning = false
    private var phoneRelayDebugTask: Task<Void, Never>?
    private var phoneRelayDebugSessionID: UUID?
    private var phoneRelayDebugDialRequestID: String?
    private var phoneRelayDebugDialError: String?
    private var phoneRelayDebugLastStats: MiLinkPhoneRelayPCMStats?
    private var phoneRelayDebugValidStats: MiLinkPhoneRelayPCMStats?
    private var phoneRelayDebugLastGatewayStats: CallRelayGatewayPlaybackStats?
    private var phoneRelayDebugValidGatewayStats: CallRelayGatewayPlaybackStats?
    private var latestTurnCredential: TurnCredentialSnapshot?
    private var turnCredentialTask: Task<TurnCredentialSnapshot?, Never>?
    private var pendingXiaomiScreenFallback: PendingXiaomiScreenFallback?
    private var pendingXiaomiScreenFallbackTask: Task<Void, Never>?
    private var deferredViewPhoneScreenTask: Task<Void, Never>?
    private var xiaomiScreenRecoveryTask: Task<Void, Never>?
    private var xiaomiScreenRecoveryAttempt = 0
    private var xiaomiScreenLastSessionRebuildAt = Date.distantPast
    private var xiaomiScreenLastSessionRebuildSourceSessionID: UUID?
    private var xiaomiScreenLastSessionRebuildRequestID: String?
    private var xiaomiScreenLastSourceRecoveryAt = Date.distantPast
    private var xiaomiScreenLastSourceRecoverySessionID: UUID?
    private var xiaomiScreenLastSourceRecoveryRequestID: String?
    private var xiaomiScreenLastSourceRecoveryDecodedFrames: UInt64?
    private var xiaomiScreenIneffectiveSourceRecoveryStreak = 0
    private var xiaomiScreenLastIneffectiveRecoveryEvaluationAt = Date.distantPast
    private var xiaomiScreenUserStopped = false
    private var xiaomiScreenStartGeneration: UInt64 = 0
    private var xiaomiScreenLastUserStopAt: Date = .distantPast
    private var xiaomiScreenSourceIdleSuppressionLastLogAt = Date.distantPast
    private var xiaomiMirrorActiveMediaTransport: String?
    // True when the ACTIVE mirror media session rides the cloud bridge
    // (TURN/WS). The recovery and close paths key off this — not off the
    // relay bridge's mere existence: with the phone on the LAN the mirror
    // media is LAN-direct even while the secure session rides the relay
    // (live 2026-08-13).
    private var xiaomiMirrorMediaOnCloudBridge: Bool {
        xiaomiMirrorActiveMediaTransport == "turn" || xiaomiMirrorActiveMediaTransport == "cloudflare"
    }
    private var xiaomiMirrorLanDirectFailureStreak = 0
    private var xiaomiMirrorLanDirectPenaltyUntil = Date.distantPast
    private var orphanXiaomiMirrorStopPending = false
    private var activeXiaomiMirrorCloudflareSessionId: String?
    private var xiaomiMirrorCloudflareDatagramsSent: UInt64 = 0
    private let xiaomiMirrorTurnSession = MacMirrorTurnSession()
    private var peerCapabilityMirrorTurn = false
    /// From status.caps: "aosp_telephony" means a non-Xiaomi phone — skip the
    /// native Xiaomi relay dial and the Xiaomi audio pipeline.
    private var peerCallAudioBackend: String?
    private var peerUsesGenericCallAudio: Bool { peerCallAudioBackend == "aosp_telephony" }
    private var didAutoBindXiaomiDistAudio = false
    private var didAutoQueryXiaomiMirrorDevices = false
    private var phoneBatteryLatestTs: Int64 = 0

    // Native Xiaomi transport over the cloud relay: when the paired phone is
    // only reachable through the relay session (no LAN), the announce/cast
    // mesh datagrams and the relayCall/cast channel datagrams ride the E2EE
    // session as relay.mesh.datagram / relay.channel.datagram envelopes.
    private var lyraRelayBridge: LyraRelayTransportBridge?
    private var lyraRelayAnnouncer: LyraMeshAnnouncer?

    private struct PendingXiaomiScreenFallback {
        let requestId: String
        let command: String
        let route: String
        let startedAt: Date
        let timeoutMs: Int
        let officialDiscoveryRequired: Bool
        let phoneDevices: Int
        let hyperConnectInstalled: Bool
        var fallbackStarted: Bool

        var elapsedMs: Int {
            Int(Date().timeIntervalSince(startedAt) * 1_000)
        }
    }

    init(
        workerBaseURL: URL = EdgeLinkConfig.workerBaseURL,
        relayURL: URL = EdgeLinkConfig.relayURL,
        pairingWebSocketURL: URL = EdgeLinkConfig.pairingWebSocketURL
    ) {
        macNotificationSyncEnabled = UserDefaults.standard.object(forKey: Self.macNotificationSyncDefaultsKey) as? Bool ?? true
        verificationCodeSystemBridgeEnabled = UserDefaults.standard.object(forKey: Self.verificationCodeSystemBridgeDefaultsKey) as? Bool ?? true
        verificationCodeAutoCopyEnabled = UserDefaults.standard.object(forKey: Self.verificationCodeAutoCopyDefaultsKey) as? Bool ?? true
        phoneRelayEchoCancellationEnabled = UserDefaults.standard.object(forKey: Self.phoneRelayEchoCancellationDefaultsKey) as? Bool ?? true
        lastDialedPhoneNumber = UserDefaults.standard.string(forKey: Self.lastDialedPhoneNumberDefaultsKey) ?? ""
        photoSyncEnabled = UserDefaults.standard.object(forKey: Self.photoSyncEnabledDefaultsKey) as? Bool ?? true
        pairingStore = try? ApplicationSupportPairingStore()
        registrar = WorkerDeviceRegistrar(baseURL: workerBaseURL)
        relayTransport = RelayTransport(endpoint: relayURL)
        // Warm the LAN-interface directory before any phone dial needs it:
        // LAN-bound egress (Tailscale exit-node survival) reads this cache.
        LANEgressInterface.warmUp()
        pairingTransport = PairingTransport(baseURL: workerBaseURL, webSocketURL: pairingWebSocketURL)
        turnCredentialClient = TurnCredentialClient(baseURL: workerBaseURL)
        presenceClient = PresenceClient(baseURL: workerBaseURL)
        callRelayCloudflareBridge = CallRelayCloudflareBridge(downlinkPlayer: phoneRelayAudioController.downlinkPlayer)
        phoneRelayAudioController.echoCancellationEnabled = phoneRelayEchoCancellationEnabled
        startAgentBridge()
        notificationPresenter.onCopyVerificationCode = { [weak self] code in
            Task { @MainActor in
                self?.copyVerificationCode(code, reason: "notification_action")
            }
        }
        incomingCallPresenter.onAnswerPhoneCall = { [weak self] callId in
            Task { @MainActor in
                self?.handleIncomingCallUIAnswer(callId: callId)
            }
        }
        incomingCallPresenter.onHangUpPhoneCall = { [weak self] callId in
            Task { @MainActor in
                self?.handleIncomingCallUIHangUp(callId: callId)
            }
        }
        screenSession.onWindowVisibilityChanged = { [weak self] visible in
            Task { @MainActor in
                self?.isPhoneScreenViewerVisible = visible
            }
        }
        xiaomiMirrorFlow.sessionProvider = { [weak self] in
            self?.lyraCastTrustSession
        }
        xiaomiMirrorFlow.sessionFactory = { [weak self] reason in
            guard let self else { return }
            _ = self.ensureCastTrustChannel(reason: reason)
        }
        xiaomiMirrorFlow.sessionInvalidator = { [weak self] in
            self?.lyraCastTrustSession?.cancel()
            self?.lyraCastTrustSession = nil
        }
        xiaomiMirrorFlow.biometricEvaluate = {
            try await BiometricAuthManager.shared.evaluate(reason: "解鎖手機鎖定螢幕")
        }
        xiaomiMirrorFlow.openMirrorScreen = { [weak self] _ in
            guard let self else { return }
            self.sendXiaomiMirrorOpenScreenViaCastChannel(startGeneration: self.xiaomiScreenStartGeneration)
        }
        xiaomiMirrorFlow.stopMirrorMedia = { [weak self] in
            self?.xiaomiMirrorWFDClient?.stop(reason: "retry")
            self?.xiaomiMirrorWFDClient = nil
        }
        xiaomiMirrorFlow.activateUI = { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.screenSession.showActiveWindow()
        }
        xiaomiMirrorFlow.hasRemoteVideo = { [weak self] in
            self?.screenSession.hasRemoteVideo ?? false
        }
        xiaomiMirrorFlow.hasRemoteMedia = { [weak self] in
            self?.xiaomiMirrorRTSPDiagnosticSource.hasReceivedMPTMedia ?? false
        }
        // Mirror-call relay trigger: EdgeLink's own phone.call_status drives
        // the phone's PHONERELAY machinery (events 23/24/31/25 on the cast
        // trust channel) now that TeleService's update_call_state
        // back-channel filters this deviceType out (live 2026-09-02).
        mirrorCallTrigger.hasCastSession = { [weak self] in
            self?.lyraCastTrustSession != nil
        }
        mirrorCallTrigger.castChannelNeedsRedial = { [weak self] in
            guard let session = self?.lyraCastTrustSession else { return false }
            return session.channelWasEstablishedBefore && !session.isChannelReady
        }
        mirrorCallTrigger.isMirrorFlowBusy = { [weak self] in
            (self?.xiaomiMirrorFlow.stage ?? .idle) != .idle
        }
        mirrorCallTrigger.ensureChannel = { [weak self] reason in
            _ = self?.ensureCastTrustChannel(reason: reason)
        }
        mirrorCallTrigger.setCallActive = { active, callId in
            // Pending state first: a session built after this drive (the
            // cast channel was still dialing when the call went active)
            // applies it in start(). The callId feeds the orphan-stop gate:
            // a same-call channel rebuild must skip the stop-first resync
            // (live 2026-09-05), a stale engagement from a previous call
            // must keep it (live 2026-09-03).
            LyraMirrorCallRelaySession.pendingCallActive = active
            LyraMirrorCallRelaySession.pendingCallId = active ? callId : nil
            LyraMirrorCallRelaySession.activeSession?.setCallActive(active)
        }
        mirrorCallTrigger.redialChannel = { [weak self] in
            self?.lyraCastTrustSession?.redialCastChannel()
        }
        mirrorCallTrigger.lanPhoneReachable = { [weak self] in
            self?.xiaomiMiShareDiscovery.isLANPhoneReachable() ?? false
        }
        mirrorCallTrigger.setRelayAdvertisePreferred = { preferRelay in
            LyraMirrorCallRelaySession.preferRelayAdvertise = preferRelay
            LyraMirrorCallRelaySession.activeSession?.setAdvertiseEndpoint(
                preferRelay ? ("127.0.0.1", LyraMirrorCallRelaySession.relaySinkAdvertisePort) : nil
            )
        }
        mirrorCallTrigger.clearPendingState = {
            LyraMirrorCallRelaySession.resetPendingCallState()
        }
        // The session evaluates this on its own queue via a main-thread hop
        // (phoneOnLAN()): the discovery peer table is main-mutated.
        LyraMirrorCallRelaySession.lanPhoneReachable = { [weak self] in
            MainActor.assumeIsolated {
                self?.xiaomiMiShareDiscovery.isLANPhoneReachable() ?? false
            }
        }
        // Relay-mode call uplink (the phone sink's AESPART ff02 LPCM
        // dialect) rides the same phone.relay.media envelope chain.
        LyraMirrorCallRelaySession.onRelayUplinkPacket = { [weak self] packet in
            Task { @MainActor in
                self?.routePhoneRelayUplinkPacket(packet)
            }
        }
        LyraMirrorCallRelaySession.onPhoneSourceEndpointChanged = { [weak self] host, port in
            Task { @MainActor in
                self?.handlePhoneMirrorCallSourceEndpoint(host: host, port: port)
            }
        }
        xiaomiMirrorFlow.onChanged = { [weak self] _, mask in
            self?.screenSession.xiaomiMirrorMask = mask
        }
        xiaomiMirrorFlow.onTrustState = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready:
                    self?.xiaomiTrustPairing = .paired
                case .needsBind, .binding:
                    self?.xiaomiTrustPairing = .unpaired
                default:
                    break
                }
                self?.sendXiaomiTrustStatusToPhone()
                if state == .needsBind {
                    // Distinguish "TA slot unbound" (official bind fixes it)
                    // from "phone lyra store lost our cred" (needs reseed):
                    // ask the phone's seed executor for a store-level check.
                    self?.requestXiaomiLyraSeedStatus()
                }
            }
        }
        xiaomiMirrorFlow.log = { message in
            DiagnosticsLog.info(message)
        }
        LyraCastTrustSession.isExpectedPhoneHost = LyraMeshResponder.isExpectedPhoneHost
        LyraCastTrustSession.recordPhoneEndpoint = LyraMeshResponder.recordPhoneEndpoint
        // Read live at adoption time: the bridge object is replaced on every
        // secure-session rebuild, so a captured reference would go stale.
        LyraCastTrustSession.activeRelayBridge = { [weak self] in self?.lyraRelayBridge }
        LyraCastTrustSession.onPasskeyCompare = { code in
            LyraPairingPresenter.showPasskey(code)
        }
        screenSession.onXiaomiMirrorUnlockRequest = { [weak self] in
            Task { @MainActor in
                self?.xiaomiMirrorFlow.unlockRequested()
            }
        }
        screenSession.onXiaomiMirrorRetryRequest = { [weak self] in
            Task { @MainActor in
                self?.xiaomiMirrorFlow.retryRequested()
            }
        }
        screenSession.onXiaomiMirrorBindRequest = { [weak self] in
            Task { @MainActor in
                self?.xiaomiMirrorFlow.bindRequested()
            }
        }
        screenSession.onXiaomiMirrorExit = { [weak self] in
            Task { @MainActor in
                self?.stopPhoneScreen()
            }
        }
        screenSession.onSessionActivityChanged = { [weak self] active in
            Task { @MainActor in
                self?.isPhoneScreenSessionActive = active
            }
        }
        screenSession.onXiaomiMirrorKey = { [weak self] event, isDown in
            self?.sendXiaomiMirrorKeyboardEvent(event, isDown: isDown) ?? false
        }
        screenSession.onXiaomiMirrorText = { [weak self] text in
            self?.sendXiaomiMirrorKeyboardText(text) ?? false
        }
        screenSession.onXiaomiMirrorPointer = { [weak self] body in
            self?.sendXiaomiMirrorPointer(body) ?? false
        }
        screenSession.onXiaomiMirrorGlobal = { [weak self] action in
            self?.sendXiaomiMirrorGlobal(action) ?? false
        }
        xiaomiMirrorRTSPDiagnosticSource.onDecodedFrame = { [weak self, screenSession] pixelBuffer, width, height in
            Task { @MainActor in
                self?.xiaomiScreenRecoveryAttempt = 0
                self?.xiaomiScreenLastSourceRecoveryDecodedFrames = nil
                self?.xiaomiScreenZeroPacketRecoveryBypassedForRebuild = false
                self?.xiaomiMirrorFlow.notifyVideoFrame()
                screenSession.renderXiaomiMirrorFrame(pixelBuffer, width: width, height: height)
            }
        }
        xiaomiMirrorRTSPDiagnosticSource.onOfficialMirrorFirstFrame = { [weak self] in
            self?.xiaomiMirrorWFDClient?.sendFirstRender()
        }
        xiaomiMirrorRTSPDiagnosticSource.onRecoveryRequired = { [weak self] event in
            Task { @MainActor in
                self?.handleXiaomiMirrorRTSPRecoveryRequired(event)
            }
        }
        xiaomiMirrorRTSPDiagnosticSource.onPeerStop = { [weak self] reason, sessionID, generation in
            Task { @MainActor in
                self?.handleXiaomiMirrorPeerStop(
                    reason: reason,
                    sessionID: sessionID,
                    generation: generation
                )
            }
        }
        xiaomiMirrorRTSPDiagnosticSource.onCloudflareMirrorOutboundDatagram = { [weak self] packet, sessionId in
            Task { @MainActor in
                self?.sendXiaomiMirrorCloudflareDatagram(packet, sessionId: sessionId)
            }
        }
        xiaomiMirrorRTSPDiagnosticSource.onCloudflareMirrorOutboundDatagramBatch = { [weak self] packets, sessionId in
            Task { @MainActor in
                self?.sendXiaomiMirrorCloudflareDatagramBatch(packets, sessionId: sessionId)
            }
        }
        xiaomiMirrorRTSPDiagnosticSource.relayClockSyncProvider = { [relayClockSyncBox] in
            relayClockSyncBox.snapshot()
        }
        xiaomiMirrorTurnSession.onDatagram = { [weak self] data, sessionId in
            self?.xiaomiMirrorRTSPDiagnosticSource.handleTurnMirrorMedia(data, sessionId: sessionId)
        }
        xiaomiMirrorTurnSession.onOpenTimeout = { [weak self] sessionId in
            Task { @MainActor in
                self?.handleXiaomiMirrorTurnFallbackToWebSocket(sessionId: sessionId, reason: "open_timeout")
            }
        }
        xiaomiMirrorTurnSession.onFailed = { [weak self] sessionId, reason in
            Task { @MainActor in
                self?.handleXiaomiMirrorTurnFallbackToWebSocket(sessionId: sessionId, reason: reason)
            }
        }
        startCastChannelSupervisor()
        phoneRelayProbe.onSinkPCMStats = { [weak self] stats in
            Task { @MainActor in
                self?.handlePhoneRelayPCMStats(stats)
            }
        }
        phoneRelaySession.onDownlinkRTPPacket = { [weak self] packet in
            guard let self else {
                return
            }
            if let stats = self.phoneRelayAudioController.downlinkPlayer.writeRTPPacket(packet) {
                Task { @MainActor in
                    self.handleCallRelayGatewayPlaybackStats(stats)
                }
            }
        }
        xiaomiMiShareDiscovery.onSnapshotChanged = { [weak self] snapshot in
            Task { @MainActor in
                self?.handleXiaomiMiShareDiscoverySnapshot(snapshot)
            }
        }
        callRelayCloudflareBridge.onPlaybackStats = { [weak self] stats in
            Task { @MainActor in
                self?.handleCallRelayGatewayPlaybackStats(stats)
            }
        }
        EdgeLinkURLRouter.shared.setHandler { [weak self] url in
            Task { @MainActor in
                self?.handleExternalURL(url)
            }
        }
        observeSystemSleepWake()
        verificationCodeBridge.warmObservers()
        lanTransport.startReachabilityProbe()
        task = Task { await run() }
        startXiaomiMirrorRTSPDiagnosticSourceOnLaunchIfNeeded()
    }

    deinit {
        task?.cancel()
        pairingTask?.cancel()
        connectionTask?.cancel()
        phoneRelayDebugTask?.cancel()
        turnCredentialTask?.cancel()
        pendingXiaomiScreenFallbackTask?.cancel()
        xiaomiScreenRecoveryTask?.cancel()
        currentChannel?.close()
        lanTransport.stopReachabilityProbe()
        phoneRelayProbe.stop()
        xiaomiMirrorRTSPDiagnosticSource.stop(reason: "runtime_deinit")
        xiaomiMiShareDiscovery.stop()
        callRelayCloudflareBridge.stop(reason: "runtime_deinit")
        screenSession.closeWindow(sendRemoteStop: false)
    }

    func startPairing() {
        guard let identity = localIdentity else {
            DiagnosticsLog.warn("pair.mac.start requested before identity ready")
            pairingStatus = "Registering"
            return
        }
        DiagnosticsLog.info("pair.mac.start requested hostId=\(identity.deviceId)")
        pairingTask?.cancel()
        pairingTask = Task { await runPairing(identity: identity) }
    }

    func acceptPairing() {
        guard let pendingPairing else {
            DiagnosticsLog.warn("pair.mac.accept ignored no_pending_pairing")
            return
        }
        DiagnosticsLog.info("pair.mac.accept click hostId=\(pendingPairing.hostId) clientId=\(pendingPairing.clientId)")
        canAcceptPairing = false
        pairingStatus = "Waiting for Android"
        Task {
            do {
                try await pairingTransport.confirm(pendingPairing.confirmRequest())
                DiagnosticsLog.info("pair.mac.confirm sent hostId=\(pendingPairing.hostId) clientId=\(pendingPairing.clientId)")
            } catch {
                DiagnosticsLog.error("pair.mac.confirm failed hostId=\(pendingPairing.hostId) clientId=\(pendingPairing.clientId)", error)
                await MainActor.run {
                    self.pairingStatus = "Pairing failed"
                    self.isPairing = false
                }
            }
        }
    }

    func setMacNotificationSyncEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.macNotificationSyncDefaultsKey)
        macNotificationSyncEnabled = enabled
        DiagnosticsLog.info("notification.mac.sync_enabled enabled=\(enabled)")
        if enabled {
            Task { await macNotificationSource.resetBaseline() }
        }
    }

    func setVerificationCodeSystemBridgeEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.verificationCodeSystemBridgeDefaultsKey)
        verificationCodeSystemBridgeEnabled = enabled
        DiagnosticsLog.info("verification.mac.system_bridge_enabled enabled=\(enabled)")
        if enabled {
            verificationCodeBridge.warmObservers()
        }
    }

    func setPhoneRelayEchoCancellationEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.phoneRelayEchoCancellationDefaultsKey)
        phoneRelayEchoCancellationEnabled = enabled
        phoneRelayAudioController.echoCancellationEnabled = enabled
        DiagnosticsLog.info("phonerelay.mac.echo_cancellation_enabled enabled=\(enabled)")
    }

    func setVerificationCodeAutoCopyEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.verificationCodeAutoCopyDefaultsKey)
        verificationCodeAutoCopyEnabled = enabled
        DiagnosticsLog.info("verification.mac.auto_copy_enabled enabled=\(enabled)")
    }

    func setPhotoSyncEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.photoSyncEnabledDefaultsKey)
        photoSyncEnabled = enabled
        DiagnosticsLog.info("photo.mac.sync_enabled enabled=\(enabled)")
        if enabled {
            requestPhotoSyncNow()
        }
    }

    private func requestPhotoSyncNow() {
        guard let session = currentSession, isConnected else {
            photoSyncStatus = String(localized: "尚未連線")
            return
        }
        guard let data = try? encoder.encode(Envelope(t: EnvelopeType.photoSyncRequest, b: EmptyBody())) else {
            return
        }
        photoSyncStatus = String(localized: "已要求手機掃描新照片…")
        Task {
            do {
                try await session.sendPlaintext(data)
                DiagnosticsLog.info("photo.mac.sync_request_sent")
            } catch {
                DiagnosticsLog.error("photo.mac.sync_request_failed", error)
            }
        }
    }

    private func sendPhotoAck(acked: [String], failed: [String]) {
        guard !acked.isEmpty || !failed.isEmpty else {
            return
        }
        guard let session = currentSession, isConnected,
              let data = try? encoder.encode(
                Envelope(t: EnvelopeType.photoAck, b: PhotoAckBody(ids: acked, failedIds: failed))
              ) else {
            return
        }
        Task {
            try? await session.sendPlaintext(data)
        }
    }

    private func handlePhotoStatus(_ status: PhotoStatusBody) {
        switch status.state {
        case "idle":
            photoSyncStatus = String(localized: "手機沒有新照片")
        case "manifest":
            photoSyncStatus = String(localized: "手機回報 \(status.total) 個新項目")
        case "sending":
            photoSyncStatus = String(localized: "接收中 \(status.done)/\(status.total)")
        case "acked":
            photoSyncStatus = String(localized: "同步完成")
        default:
            break
        }
    }

    func copyLatestVerificationCode() {
        guard let latestVerificationCode else {
            return
        }
        copyVerificationCode(latestVerificationCode.code, reason: "menu")
    }

    func viewPhoneScreen() {
        viewPhoneScreen(allowRouteDeferral: true)
    }

    private func viewPhoneScreen(allowRouteDeferral: Bool) {
        guard isConnected else {
            DiagnosticsLog.warn("screen.mac.start_ignored not_connected")
            return
        }
        let preferredScreenRoute = latestMiLinkStatus?.preferredRoutes?["screen"]
        let xiaomiScreenRoute = Self.xiaomiScreenRouteCandidate(
            from: latestMiLinkStatus,
            preferredRoute: preferredScreenRoute
        )
        if xiaomiScreenRoute?.hasPrefix("xiaomi.") != true,
           !screenSession.isUsingXiaomiMirrorRoute,
           allowRouteDeferral,
           latestMiLinkStatus == nil,
           !isPhoneScreenSessionActive {
            scheduleDeferredViewPhoneScreen()
            return
        }
        deferredViewPhoneScreenTask?.cancel()
        deferredViewPhoneScreenTask = nil
        if xiaomiScreenRoute?.hasPrefix("xiaomi.") == true || screenSession.isUsingXiaomiMirrorRoute {
            guard Self.allowXiaomiScreenPrimaryRoute else {
                screenSession.setXiaomiMirrorRouteActive(false)
                xiaomiMiLinkCommandStatus = String(localized: "小米鏡像已停用")
                DiagnosticsLog.warn(
                    "xiaomi.mac.screen_no_fallback route=\(xiaomiScreenRoute ?? "unknown") " +
                        "preferredRoute=\(preferredScreenRoute ?? "unknown") " +
                        "reason=disabled_by_user_default " +
                        "officialDiscoveryRequired=\(latestMiLinkStatus?.officialDiscoveryRequired ?? false) " +
                        "phoneDevices=\(latestMiLinkStatus?.phoneRemoteDeviceCount ?? 0) " +
                        "hyperConnectInstalled=\(xiaomiHyperConnectAvailable) " +
                        "xiaomiMirrorDeviceIdSource=hyperconnect_cache"
                )
                return
            }
            if let pending = pendingXiaomiScreenFallback {
                screenSession.setXiaomiMirrorRouteActive(true)
                xiaomiMiLinkCommandStatus = String(localized: "小米鏡像啟動中")
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_start_gate reason=pending requestId=\(pending.requestId) " +
                        "route=\(pending.route) elapsedMs=\(pending.elapsedMs)"
                )
                return
            }
            if xiaomiScreenRecoveryTask != nil {
                screenSession.setXiaomiMirrorRouteActive(true)
                xiaomiMiLinkCommandStatus = String(localized: "小米鏡像恢復中")
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_start_gate reason=recovering " +
                        "attempt=\(xiaomiScreenRecoveryAttempt)"
                )
                return
            }
            if isPhoneScreenSessionActive {
                if screenSession.isUsingXiaomiMirrorRoute {
                    screenSession.setXiaomiMirrorRouteActive(true)
                    screenSession.showActiveWindow()
                    isPhoneScreenViewerVisible = true
                    hasViewedPhoneScreen = true
                    xiaomiScreenUserStopped = false
                    DiagnosticsLog.info(
                        "xiaomi.mac.screen_start_gate reason=active_show_existing " +
                            "route=\(xiaomiScreenRoute ?? "xiaomi.mirror.active")"
                    )
                    return
                }
                DiagnosticsLog.warn(
                    "xiaomi.mac.screen_webrtc_session_replaced route=\(xiaomiScreenRoute ?? "xiaomi.mirror.active") " +
                        "reason=xiaomi_route_no_webrtc_fallback"
                )
                screenSession.hideWindowAndStop(sendRemoteStop: isConnected)
                isPhoneScreenSessionActive = false
                isPhoneScreenViewerVisible = false
            }
            screenSession.setXiaomiMirrorRouteActive(true)
            screenSession.showConnectingWindow()
            xiaomiScreenUserStopped = false
            xiaomiScreenStartGeneration &+= 1
            let startGeneration = xiaomiScreenStartGeneration
            resetXiaomiScreenRecoveryState(reason: "manual_start")
            if UserDefaults.standard.bool(forKey: "xiaomiMirrorRealRemote") {
                if xiaomiMirrorRTSPDiagnosticSource.hasActiveSession() {
                    stopXiaomiMirrorRTSPDiagnosticSource(reason: "screen_route_recall")
                    DiagnosticsLog.info("xiaomi.mac.screen_recall_previous_session_stopped")
                }
                xiaomiMirrorFlow.start()
                return
            }
            let timeoutMs = 12_000
            let peerHost = Self.xiaomiMirrorAdvertisedHost()
            let peerPort = Self.xiaomiMirrorRTSPDiagnosticPort
            if xiaomiMirrorRTSPDiagnosticSource.hasActiveSession() {
                stopXiaomiMirrorRTSPDiagnosticSource(reason: "screen_route_recall")
                DiagnosticsLog.info("xiaomi.mac.screen_recall_previous_session_stopped")
            }
            let cloudflareMirrorSessionId = startNewXiaomiMirrorCloudflareSessionIfEnabled(reason: "manual_start")
            startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(peerHost: peerHost, reason: "screen_route")
            // MirrorControl unwinds the previous share asynchronously after a
            // user stop (RTSP disconnect → source teardown). A startShare that
            // arrives mid-teardown hangs the provider's serialized lifecycle
            // (~15s) and wedges every later call. Give the teardown a bounded
            // settle window before issuing the next start.
            let userStopSettleRemainingMs: Int = {
                guard xiaomiScreenLastUserStopAt > .distantPast else {
                    return 0
                }
                let elapsedMs = Int(Date().timeIntervalSince(xiaomiScreenLastUserStopAt) * 1_000)
                return max(0, Int(Self.xiaomiScreenUserStopSettleSeconds * 1_000) - elapsedMs)
            }()
            if userStopSettleRemainingMs > 0 {
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_start_settle reason=user_stop_teardown " +
                        "settleMs=\(userStopSettleRemainingMs) generation=\(startGeneration)"
                )
                Task { @MainActor [weak self] in
                    guard let self else {
                        return
                    }
                    try? await Task.sleep(nanoseconds: UInt64(userStopSettleRemainingMs) * 1_000_000)
                    guard startGeneration == self.xiaomiScreenStartGeneration,
                          !self.xiaomiScreenUserStopped,
                          self.pendingXiaomiScreenFallback == nil else {
                        DiagnosticsLog.info(
                            "xiaomi.mac.screen_start_settle_cancelled generation=\(startGeneration) " +
                                "userStopped=\(self.xiaomiScreenUserStopped) " +
                                "pending=\(self.pendingXiaomiScreenFallback != nil)"
                        )
                        return
                    }
                    self.sendXiaomiMirrorStartMainDisplayWhenListenerReady(
                        route: xiaomiScreenRoute,
                        peerHost: peerHost,
                        peerPort: peerPort,
                        cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                        timeoutMs: timeoutMs,
                        startGeneration: startGeneration
                    )
                }
                return
            }
            sendXiaomiMirrorStartMainDisplayWhenListenerReady(
                route: xiaomiScreenRoute,
                peerHost: peerHost,
                peerPort: peerPort,
                cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                timeoutMs: timeoutMs,
                startGeneration: startGeneration
            )
            return
        }
        screenSession.setXiaomiMirrorRouteActive(false)
        startEdgeLinkPhoneScreen(reason: "generic")
    }

    private func sendXiaomiMirrorStartMainDisplayWhenListenerReady(
        route xiaomiScreenRoute: String?,
        peerHost: String?,
        peerPort: UInt16,
        cloudflareMirrorSessionId: String?,
        timeoutMs: Int,
        startGeneration: UInt64
    ) {
            let channelReady = ensureCastTrustChannel(reason: "screen_start")
            if !channelReady, lyraCastTrustSession != nil {
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_start_await_cast_channel generation=\(startGeneration)"
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let deadline = Date().addingTimeInterval(Self.xiaomiScreenCastChannelWaitSeconds)
                    while Date() < deadline {
                        if self.lyraCastTrustSession?.isChannelReady == true { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    let ready = self.lyraCastTrustSession?.isChannelReady == true
                    DiagnosticsLog.info(
                        "xiaomi.mac.screen_start_cast_channel_wait ready=\(ready) generation=\(startGeneration)"
                    )
                    guard startGeneration == self.xiaomiScreenStartGeneration,
                          !self.xiaomiScreenUserStopped,
                          self.pendingXiaomiScreenFallback == nil else {
                        return
                    }
                    self.sendXiaomiMirrorStartMainDisplayWhenListenerReady(
                        route: xiaomiScreenRoute,
                        peerHost: peerHost,
                        peerPort: peerPort,
                        cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                        timeoutMs: timeoutMs,
                        startGeneration: startGeneration
                    )
                }
                return
            }
            if xiaomiMirrorRTSPDiagnosticSource.isListenerReady() {
                sendXiaomiMirrorStartMainDisplayCommand(
                    route: xiaomiScreenRoute,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                    timeoutMs: timeoutMs
                )
                return
            }
            // The listener restarts asynchronously after a previous session's
            // teardown. Send without waiting and the LAN probe args are dropped,
            // which locks the phone into the cloud relay for the whole session
            // (recovery cannot switch transports). Wait briefly so restarts on
            // LAN keep the direct path the official app always uses.
            DiagnosticsLog.info(
                "xiaomi.mac.screen_start_await_listener port=\(peerPort) generation=\(startGeneration)"
            )
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                _ = await self.waitForXiaomiMirrorRTSPListenerReady(
                    timeoutSeconds: Self.xiaomiScreenStartListenerReadyWaitSeconds,
                    context: "screen_start"
                )
                guard startGeneration == self.xiaomiScreenStartGeneration,
                      !self.xiaomiScreenUserStopped,
                      self.pendingXiaomiScreenFallback == nil else {
                    DiagnosticsLog.info(
                        "xiaomi.mac.screen_start_send_cancelled generation=\(startGeneration) " +
                            "userStopped=\(self.xiaomiScreenUserStopped) " +
                            "pending=\(self.pendingXiaomiScreenFallback != nil)"
                    )
                    return
                }
                self.sendXiaomiMirrorStartMainDisplayCommand(
                    route: xiaomiScreenRoute,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                    timeoutMs: timeoutMs
                )
            }
    }

    // Official PC-client mirror start: instead of the milink startMainDisplay
    // command (fake-pad route), ask the phone to open its mirror screen over
    // the cast channel, exactly like the official Mac client does. The phone
    // then brings up MirrorSourceCmdManager + the WFD source and waits for
    // the RTSP session (Task 2 wires that side up).
    private func sendXiaomiMirrorOpenScreenViaCastChannel(startGeneration: UInt64) {
        guard let session = lyraCastTrustSession, session.isChannelReady else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_open_cast_channel_not_ready generation=\(startGeneration)"
            )
            return
        }
        let sessionId = UInt64(Date().timeIntervalSince1970 * 1000)
        xiaomiMirrorCastSessionId = sessionId
        let lanPhoneEndpoints = xiaomiMiShareDiscovery.currentPhoneMeshEndpoints()
        if LyraRelayTransportGlue.preferRelayMirrorTransport(
            relayBridgeAvailable: lyraRelayBridge != nil,
            lanPhoneReachable: !lanPhoneEndpoints.isEmpty
        ) {
            // Relay-connected and the phone is not on the LAN: OPEN rides
            // the relay-carried cast channel. The phone's WFD source cannot
            // reach the Mac directly, so the media rides the TURN/WS cloud
            // bridge (§6): the Android app dials the phone's own RTSP source
            // locally and carries the KCP media over milink.mirror.rtc.*.
            // Negotiate that transport now.
            session.sendScreenAction(.openMirrorScreen(sessionId: sessionId))
            startXiaomiMirrorRelayCloudMedia(reason: "screen_open_relay")
            DiagnosticsLog.info(
                "xiaomi.mac.screen_open_sent sessionId=\(sessionId) generation=\(startGeneration) route=relay media=cloud"
            )
            return
        }
        guard let phoneHost = lanPhoneEndpoints.first?.host else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_open_no_phone_host generation=\(startGeneration)"
            )
            return
        }
        session.sendScreenAction(.openMirrorScreen(sessionId: sessionId))
        xiaomiMirrorActiveMediaTransport = "lan_direct"
        startXiaomiMirrorWFDClient(phoneHost: phoneHost)
        DiagnosticsLog.info(
            "xiaomi.mac.screen_open_sent sessionId=\(sessionId) generation=\(startGeneration)"
        )
    }

    // Relay-carried mirror media (§6): the phone's WFD source cannot reach
    // the Mac without LAN, so the Android app dials the phone's own RTSP
    // source locally and carries the KCP media over the TURN/WS cloud bridge.
    // Reuses the startMainDisplay route selection: with no LAN probe args the
    // probe cannot succeed; with both sides advertising mirrorTurnDataChannel
    // the bridge picks TURN (WS/TCP fallback otherwise). The command result
    // (mediaTransport=turn/cloudflare) arms the TURN session + KCP receiver.
    private func startXiaomiMirrorRelayCloudMedia(reason: String) {
        let command = "xiaomi.mirror.startMainDisplay"
        guard let cloudSessionId = startNewXiaomiMirrorCloudflareSessionIfEnabled(reason: reason) else {
            DiagnosticsLog.warn("xiaomi.mac.relay_media_disabled reason=\(reason)")
            return
        }
        // peerPort = the phone's WFD RTSP port the OPEN just brought up; the
        // Android bridge dials it on loopback (falling back to the fake-pad
        // source port). mediaBridgeOnly routes straight to the media bridge:
        // the relay announcer registers this Mac as a real mirror remote, and
        // the native start route would otherwise hijack the command into a
        // phone-side mirror attempt against the Mac.
        var args: [String: String] = ["peerPort": "7236", "mediaBridgeOnly": "1"]
        addXiaomiMirrorCloudflareArgs(to: &args, sessionId: cloudSessionId)
        guard let requestId = sendMiLinkCommand(command: command, args: args) else {
            activeXiaomiMirrorCloudflareSessionId = nil
            DiagnosticsLog.warn("xiaomi.mac.relay_media_command_failed reason=\(reason)")
            return
        }
        xiaomiMirrorRTSPDiagnosticSource.startCloudflareMirrorRTPReceiver(
            sessionId: cloudSessionId,
            lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds,
            reason: "relay_media_start"
        )
        armPendingXiaomiScreenCommand(
            requestId: requestId,
            command: command,
            route: "xiaomi.mirror.active",
            timeoutMs: 12_000
        )
        DiagnosticsLog.info(
            "xiaomi.mac.relay_media_negotiate reason=\(reason) sessionId=\(cloudSessionId) requestId=\(requestId)"
        )
    }

    // The phone's source is already torn down by closeScreen; a startMainDisplay
    // without cloud args resolves to a direct transport on the phone, which
    // stops the cloud bridge. Fire-and-forget: the result is not tracked.
    private func stopXiaomiMirrorRelayCloudMedia(reason: String) {
        _ = sendMiLinkCommand(
            command: "xiaomi.mirror.startMainDisplay",
            args: ["mediaStop": reason, "mediaBridgeOnly": "1"]
        )
        DiagnosticsLog.info("xiaomi.mac.relay_media_stop_sent reason=\(reason)")
    }

    // Official PC-client route step 2: dial the phone's WFD RTSP server
    // (created in response to OPEN_MIRROR_SCREEN) and run the M1-M8 dialog.
    // When SETUP/PLAY completes the phone dials UDP MPT video to us.
    private func startXiaomiMirrorWFDClient(phoneHost: String) {
        startXiaomiMirrorWFDClient(host: phoneHost, rtspPort: 7236)
    }

    private func startXiaomiMirrorWFDClient(host: String, rtspPort: UInt16) {
        xiaomiMirrorWFDClient?.stop(reason: "replace")
        let client = XiaomiMirrorWFDClient()
        client.onSessionEstablished = { [weak self] serverPort in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.xiaomiMirrorRTSPDiagnosticSource.startOfficialMirrorMediaReceiver(
                    peerHost: host,
                    clientPort: Self.xiaomiMirrorOfficialClientPort,
                    serverPort: serverPort > 0 ? serverPort : 1
                )
                DiagnosticsLog.info(
                    "xiaomi.mac.wfd_session_established host=\(host) serverPort=\(serverPort)"
                )
            }
        }
        client.onTeardown = { [weak self] in
            Task { @MainActor [weak self] in
                self?.xiaomiMirrorRTSPDiagnosticSource.stopOfficialMirrorMediaReceiver(reason: "peer_teardown")
            }
        }
        client.onClosed = { reason in
            DiagnosticsLog.info("xiaomi.mac.wfd_client_closed reason=\(reason)")
        }
        xiaomiMirrorWFDClient = client
        client.start(host: host, rtspPort: rtspPort, clientRTPPort: Self.xiaomiMirrorOfficialClientPort)
    }

    private static let xiaomiMirrorOfficialClientPort: UInt16 = 15_550

    private func sendXiaomiMirrorStartMainDisplayCommand(
        route xiaomiScreenRoute: String?,
        peerHost: String?,
        peerPort: UInt16,
        cloudflareMirrorSessionId: String?,
        timeoutMs: Int
    ) {
        let command = "xiaomi.mirror.startMainDisplay"
        let preferredScreenRoute = latestMiLinkStatus?.preferredRoutes?["screen"]
        DiagnosticsLog.info(
            "xiaomi.mac.screen_route_selected command=\(command) route=\(xiaomiScreenRoute ?? "xiaomi.mirror.active") " +
                "preferredRoute=\(preferredScreenRoute ?? "unknown") " +
                "officialDiscoveryRequired=\(latestMiLinkStatus?.officialDiscoveryRequired ?? false) " +
                "phoneDevices=\(latestMiLinkStatus?.phoneRemoteDeviceCount ?? 0) " +
                "hyperConnectInstalled=\(xiaomiHyperConnectAvailable) gatedByOfficialApp=false " +
                "peerHost=\(peerHost ?? "default") peerPort=\(peerPort) fakeRemote=true " +
                "xiaomiMirrorDeviceId=none timeoutMs=\(timeoutMs) " +
                "mediaTransport=\(cloudflareMirrorSessionId == nil ? "direct" : "cloudflare") " +
                "cloudSessionId=\(cloudflareMirrorSessionId ?? "none")"
        )
        var args: [String: String] = [:]
        if let peerHost {
            args["peerHost"] = peerHost
        }
        args["peerPort"] = String(peerPort)
        applyXiaomiMirrorRemoteArgs(to: &args)
        addXiaomiMirrorLANProbeArgs(to: &args, peerHost: peerHost)
        addXiaomiMirrorCloudflareArgs(to: &args, sessionId: cloudflareMirrorSessionId)
        let requestId = sendMiLinkCommand(
            command: command,
            args: args
        )
        if let requestId {
            if let cloudflareMirrorSessionId {
                xiaomiMirrorRTSPDiagnosticSource.startCloudflareMirrorRTPReceiver(
                    sessionId: cloudflareMirrorSessionId,
                    lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds,
                    reason: "screen_route_start"
                )
            }
            armPendingXiaomiScreenCommand(
                requestId: requestId,
                command: command,
                route: xiaomiScreenRoute ?? "xiaomi.mirror.active",
                timeoutMs: timeoutMs
            )
            return
        }
        screenSession.setXiaomiMirrorRouteActive(false)
        activeXiaomiMirrorCloudflareSessionId = nil
        xiaomiMirrorRTSPDiagnosticSource.stopCloudflareMirrorRTPReceiver(reason: "screen_command_failed")
        DiagnosticsLog.warn("xiaomi.mac.screen_command_failed_before_send route=\(xiaomiScreenRoute ?? "xiaomi.mirror.active")")
        xiaomiMiLinkCommandStatus = String(localized: "小米鏡像指令未送出")
    }

    private func scheduleDeferredViewPhoneScreen() {
        guard deferredViewPhoneScreenTask == nil else {
            return
        }
        xiaomiMiLinkCommandStatus = String(localized: "等待小米鏡像路由…")
        screenSession.showConnectingWindow()
        DiagnosticsLog.info("xiaomi.mac.screen_route_deferred reason=awaiting_milink_status")
        deferredViewPhoneScreenTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                guard let self else {
                    return
                }
                self.deferredViewPhoneScreenTask = nil
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_route_deferred_timeout hasStatus=\(self.latestMiLinkStatus != nil)"
                )
                self.viewPhoneScreen(allowRouteDeferral: false)
            }
        }
    }

    private func armPendingXiaomiScreenCommand(
        requestId: String,
        command: String,
        route: String,
        timeoutMs: Int
    ) {
        pendingXiaomiScreenFallback = PendingXiaomiScreenFallback(
            requestId: requestId,
            command: command,
            route: route,
            startedAt: Date(),
            timeoutMs: timeoutMs,
            officialDiscoveryRequired: latestMiLinkStatus?.officialDiscoveryRequired ?? false,
            phoneDevices: latestMiLinkStatus?.phoneRemoteDeviceCount ?? 0,
            hyperConnectInstalled: xiaomiHyperConnectAvailable,
            fallbackStarted: false
        )
        pendingXiaomiScreenFallbackTask?.cancel()
        pendingXiaomiScreenFallbackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
            await MainActor.run {
                guard let self,
                      let pending = self.pendingXiaomiScreenFallback,
                      pending.requestId == requestId,
                      !pending.fallbackStarted else {
                    return
                }
                self.pendingXiaomiScreenFallbackTask = nil
                self.pendingXiaomiScreenFallback = nil
                self.xiaomiMiLinkCommandStatus = String(localized: "小米鏡像未回應")
                DiagnosticsLog.warn(
                    "xiaomi.mac.screen_no_fallback requestId=\(requestId) command=\(pending.command) " +
                        "route=\(pending.route) reason=timeout timeoutMs=\(pending.timeoutMs) " +
                        "elapsedMs=\(pending.elapsedMs) officialDiscoveryRequired=\(pending.officialDiscoveryRequired) " +
                        "phoneDevices=\(pending.phoneDevices) hyperConnectInstalled=\(pending.hyperConnectInstalled)"
                )
            }
        }
    }

    private func startEdgeLinkPhoneScreen(reason: String) {
        let preferredScreenRoute = latestMiLinkStatus?.preferredRoutes?["screen"]
        if Self.xiaomiScreenRouteCandidate(
            from: latestMiLinkStatus,
            preferredRoute: preferredScreenRoute
        )?.hasPrefix("xiaomi.") == true || screenSession.isUsingXiaomiMirrorRoute {
            screenSession.setXiaomiMirrorRouteActive(true)
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像路由中")
            DiagnosticsLog.warn(
                "screen.mac.webrtc_start_blocked reason=xiaomi_route_no_webrtc_fallback " +
                    "requestedReason=\(reason) preferredRoute=\(preferredScreenRoute ?? "unknown")"
            )
            return
        }
        screenSession.setXiaomiMirrorRouteActive(false)
        Task { [weak self] in
            guard let self else {
                return
            }
            _ = await self.ensureTurnCredentials(reason: "screen_start_\(reason)")
            if self.isPhoneScreenSessionActive {
                self.screenSession.showActiveWindow()
                self.isPhoneScreenViewerVisible = true
                self.hasViewedPhoneScreen = true
                DiagnosticsLog.info("screen.mac.show_existing reason=\(reason)")
                return
            }
            self.screenSession.openAndStart()
            self.isPhoneScreenSessionActive = true
            self.isPhoneScreenViewerVisible = true
            self.hasViewedPhoneScreen = true
            DiagnosticsLog.info("screen.mac.started reason=\(reason)")
        }
    }

    func showPhoneScreen() {
        guard isPhoneScreenSessionActive else {
            viewPhoneScreen()
            return
        }
        screenSession.showActiveWindow()
        isPhoneScreenViewerVisible = true
    }

    func stopPhoneScreen() {
        stopXiaomiScreenRouteForUser(reason: "user_stop")
        screenSession.hideWindowAndStop(sendRemoteStop: isConnected)
        isPhoneScreenSessionActive = false
        isPhoneScreenViewerVisible = false
    }

    func disconnect(completion: (() -> Void)? = nil) {
        DiagnosticsLog.info("relay.mac.disconnect_requested")
        let session = currentSession
        let wasConnected = isConnected
        let shouldSendRemoteStop = wasConnected && isPhoneScreenSessionActive
        let connectionTaskToCancel = connectionTask
        let lanSessionTaskToCancel = lanSessionTask
        let channelToClose = currentChannel

        currentConnectionGeneration = nil
        canDisconnect = false
        connectionTask = nil
        lanSessionTask = nil
        turnCredentialTask?.cancel()
        turnCredentialTask = nil
        latestTurnCredential = nil
        pendingXiaomiScreenFallbackTask?.cancel()
        pendingXiaomiScreenFallbackTask = nil
        pendingXiaomiScreenFallback = nil
        xiaomiScreenRecoveryTask?.cancel()
        xiaomiScreenRecoveryTask = nil
        xiaomiScreenRecoveryAttempt = 0
        resetXiaomiScreenRecoveryState(reason: "disconnect")
        xiaomiScreenUserStopped = false
        orphanXiaomiMirrorStopPending = false
        activeXiaomiMirrorCloudflareSessionId = nil
        stopXiaomiMirrorRTSPDiagnosticSource(reason: "disconnect")
        didAutoBindXiaomiDistAudio = false
        didAutoQueryXiaomiMirrorDevices = false

        screenSession.hideWindowAndStop(sendRemoteStop: false)
        currentChannel = nil
        currentChannelGeneration = nil
        currentChannelTransport = nil
        currentSession = nil
        stopLyraRelayNativeTransport()
        lyraRelayBridge = nil
        screenSession.clearSender()
        screenSession.setIceServerConfigs([])
        screenSession.setMicrophoneRelayEnabled(false)
        stopPhoneRelayProbe(reason: "disconnect")
        callRelayCloudflareBridge.stop(reason: "disconnect")
        activePhoneRelaySessionId = nil
        incomingCallPresenter.endAll(reason: .failed)
        phoneCallStatuses.removeAll()
        incomingPhoneCallLabel = ""
        androidMicRelayArmed = false
        isPhoneCallActive = false
        isConnected = false
        isPhoneScreenSessionActive = false
        isPhoneScreenViewerVisible = false
        connectionStatus = peerDeviceId.isEmpty ? "No paired Android" : "Disconnected"

        let finishTeardown = {
            connectionTaskToCancel?.cancel()
            lanSessionTaskToCancel?.cancel()
            channelToClose?.close()
            completion?()
        }

        guard let session, wasConnected else {
            finishTeardown()
            return
        }

        var stopEnvelopes: [Data] = []
        if shouldSendRemoteStop,
           let data = try? encoder.encode(Envelope(t: EnvelopeType.screenStop, b: EmptyBody())) {
            stopEnvelopes.append(data)
        }
        DiagnosticsLog.info(
            "relay.mac.disconnect_stop_flush envelopes=\(stopEnvelopes.count) screenActive=\(shouldSendRemoteStop)"
        )
        Task {
            await Self.flushDisconnectStopEnvelopes(stopEnvelopes, session: session)
            await MainActor.run {
                finishTeardown()
            }
        }
    }

    private static func flushDisconnectStopEnvelopes(_ envelopes: [Data], session: SecureSessionHost) async {
        guard !envelopes.isEmpty else {
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for (index, data) in envelopes.enumerated() {
                    do {
                        try await session.sendPlaintext(data)
                        DiagnosticsLog.info("relay.mac.disconnect_stop_sent index=\(index) bytes=\(data.count)")
                    } catch {
                        DiagnosticsLog.error("relay.mac.disconnect_stop_failed index=\(index)", error)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: disconnectStopFlushTimeoutNanoseconds)
            }
            await group.next()
            group.cancelAll()
        }
    }

    func reconnect() {
        guard let identity = localIdentity else {
            DiagnosticsLog.warn("relay.mac.reconnect_requested before_identity_ready")
            connectionStatus = "Registering"
            task?.cancel()
            task = Task { await run() }
            return
        }
        let storedPeer: PinnedPeer?
        do {
            storedPeer = try loadPreferredPeer()
        } catch {
            DiagnosticsLog.error("relay.mac.reconnect_peer_load_failed", error)
            storedPeer = nil
        }
        guard let peer = currentPeer ?? storedPeer else {
            DiagnosticsLog.warn("relay.mac.reconnect_requested no_paired_peer")
            isConnected = false
            canDisconnect = false
            connectionStatus = "No paired Android"
            return
        }

        DiagnosticsLog.info("relay.mac.reconnect_requested hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
        peerName = peer.name
        incomingCallPresenter.phoneDisplayName = peer.name
        peerDeviceId = DeviceID.display(peer.deviceId)
        startConnection(identity: identity, peer: peer, reason: "manual")
    }

    func quit() {
        DiagnosticsLog.info("runtime.mac.quit_requested")
        disconnect {
            NSApplication.shared.terminate(nil)
        }
    }

    func sendSms(to rawRecipient: String, text rawText: String) {
        let recipient = rawRecipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty, !text.isEmpty else {
            smsSendStatus = String(localized: "請填收件人與訊息")
            return
        }
        guard let session = currentSession, isConnected else {
            smsSendStatus = String(localized: "SMS 目前不可用")
            DiagnosticsLog.warn("sms.mac.send_ignored not_connected")
            return
        }

        let requestId = UUID().uuidString
        let body = SmsSendBody(requestId: requestId, to: recipient, text: text)
        pendingSmsSends[requestId] = body
        smsSendStatus = String(localized: "正在送出 SMS")

        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.smsSend, b: body))
                try await session.sendPlaintext(data)
                DiagnosticsLog.info("sms.mac.send_requested requestId=\(requestId) toFp=\(Self.fingerprint(recipient))")
            } catch {
                await MainActor.run {
                    self.pendingSmsSends.removeValue(forKey: requestId)
                    self.smsSendStatus = String(localized: "SMS 送出失敗")
                }
                DiagnosticsLog.error("sms.mac.send_request_failed requestId=\(requestId)", error)
            }
        }
    }

    @discardableResult
    func dialPhone(number rawNumber: String) -> String? {
        let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else {
            phoneCallStatus = String(localized: "請輸入電話號碼")
            return nil
        }
        rememberDialedPhoneNumber(number)
        // Native relay dial first; the bridge dial is deferred so the two
        // don't race (a bridge call already DIALING makes the phone drop the
        // relayed placeCall). If the native path reports failure, fall back
        // to the bridge dial.
        if UserDefaults.standard.bool(forKey: "xiaomiRelayCallNativeDial"), !peerUsesGenericCallAudio {
            let placeholderRequestId = UUID().uuidString
            phoneCallStatus = Self.localizedPhoneActionInProgress("dial")
            startNativeRelayDial(number: number) { [weak self] nativeSent in
                guard let self else { return }
                if nativeSent {
                    // Native relay placed the call; attach the audio bridge
                    // without letting the phone place a second call.
                    LyraRelayCallSession.pendingBridgeDialAddress = nil
                    _ = self.sendPhoneAction(action: "dial", number: number, skipDial: true)
                    DiagnosticsLog.info("phone.mac.bridge_dial_skip_dial native_relay_ok")
                    return
                }
                // The bridge dial carries the relay extras but cannot run
                // handleRelayDialRequest, so the phone never setDeviceInRelay;
                // the relayCall session completes the setup with operate(0)
                // on the first update_call_state for this number.
                LyraRelayCallSession.pendingBridgeDialAddress = number
                DiagnosticsLog.info("phone.mac.bridge_dial_fallback native_relay_failed")
                _ = self.sendPhoneAction(action: "dial", number: number)
            }
            return placeholderRequestId
        }
        return sendPhoneAction(action: "dial", number: number)
    }

    // Native Xiaomi relay dial (pad-style DIAL request to the phone's
    // relayPhoneCall service) — runs alongside our own bridge dial.
    // Returns true when the native relay dial was started; the caller should
    // defer the bridge dial and let the outcome callback decide.
    private var relayCallDialer: LyraRelayCallDialer?
    private func startNativeRelayDial(number: String, onOutcome: @escaping (Bool) -> Void) {
        guard UserDefaults.standard.bool(forKey: "xiaomiRelayCallNativeDial") else {
            onOutcome(false)
            return
        }
        var host: String?
        var ports: [UInt16] = []
        var meshTransport: LyraMeshDatagramPipe?
        var channelTransport: LyraChannelDatagramPipe?
        // Relay-routed dial: the secure session rides the cloud relay and the
        // phone has no live LAN presence (mDNS). The dialer's handshake then
        // rides its own relay mesh/channel flows — fresh flow indexes per
        // dial, like the cast dial: the phone bridge binds each index to its
        // own UDP socket, and the mesh service only answers phys sync from a
        // fresh peer. Cached LAN endpoints are NOT a reachability signal —
        // after a WiFi→hotspot move they black-hole phys sync silently (live
        // 2026-09-02: phys_sync to the stale WiFi IP, 20s timeout, no call).
        if let bridge = lyraRelayBridge, let phoneMeshPort = Self.reportedPhoneMeshPort(),
           LyraRelayTransportGlue.preferRelayMirrorTransport(
               relayBridgeAvailable: true,
               lanPhoneReachable: xiaomiMiShareDiscovery.isLANPhoneReachable()
           )
        {
            let dialMesh = bridge.meshFlow(
                index: Int.random(in: LyraRelayTransportBridge.dialFlowIndexFloor...2_000_000_000)
            )
            dialMesh.peerPort = phoneMeshPort
            meshTransport = dialMesh
            channelTransport = bridge.channelFlow(
                index: Int.random(in: LyraRelayTransportBridge.dialFlowIndexFloor...2_000_000_000)
            )
            host = "127.0.0.1"
            ports = [phoneMeshPort]
            DiagnosticsLog.info("xiaomi.relaydial.route transport=relay port=\(phoneMeshPort)")
        } else {
            // Live discovery first: it pins the phone's current IP (mDNS
            // sighting). Endpoint history survives DHCP moves — entries keep
            // the phone's old IP with its current ports, and the overwrite
            // order below decides the dial target (live 2026-09-06 08:31:
            // history tail 10.0.0.125 won over live 10.0.0.238, phys sync
            // black-holed for the full 20s timeout → cloud fallback →
            // TeleService never ran handleRelayDialRequest → no relay audio).
            for endpoint in xiaomiMiShareDiscovery.currentPhoneMeshEndpoints() {
                if host == nil { host = endpoint.host }
                guard endpoint.host == host, !ports.contains(endpoint.port) else { continue }
                ports.append(endpoint.port)
            }
            var candidates = UserDefaults.standard.stringArray(forKey: "lyraPhoneMeshEndpointHistory") ?? []
            if let live = UserDefaults.standard.string(forKey: "lyraLastPhoneMeshEndpoint") {
                candidates.insert(live, at: 0)
            }
            for description in candidates {
                guard let parsed = LyraMeshResponder.parseEndpoint(description) else { continue }
                if host == nil { host = parsed.host }
                guard parsed.host == host, !ports.contains(parsed.port) else { continue }
                ports.append(parsed.port)
            }
        }
        guard let host, !ports.isEmpty else {
            onOutcome(false)
            return
        }
        if relayCallDialer == nil {
            relayCallDialer = LyraRelayCallDialer(
                deviceIdHexProvider: { [weak self] in
                    let cloneId = UserDefaults.standard.string(forKey: "xiaomiTrustCloneDeviceId")?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let cloneId, !cloneId.isEmpty { return cloneId }
                    return self?.xiaomiMiShareDiscovery.localDeviceIdHex
                },
                displayNameProvider: { [weak self] in
                    self?.xiaomiMiShareDiscovery.localDisplayName ?? "EdgeLink Mac"
                }
            )
        }
        relayCallDialer?.onDialOutcome = onOutcome
        relayCallDialer?.dial(
            number: number, host: host, ports: ports,
            meshTransport: meshTransport, channelTransport: channelTransport
        )
    }

    @discardableResult
    func redialLastPhoneNumber() -> String? {
        dialPhone(number: lastDialedPhoneNumber)
    }

    @discardableResult
    func answerPhoneCall() -> String? {
        sendPhoneAction(action: "answer")
    }

    @discardableResult
    func hangUpPhoneCall() -> String? {
        relayCallDialer?.cancelPendingDial()
        return sendPhoneAction(action: "hangup")
    }

    /// 通話中即時送鍵（IVR）的唯一入口：每個按鍵各自一個 dtmf action。
    /// 成功時不覆寫 `phoneCallStatus`（避免單鍵洗掉通話狀態），失敗仍更新。
    @discardableResult
    func sendPhoneDTMF(sequence rawSequence: String) -> String? {
        guard isPhoneCallActive else {
            phoneCallStatus = String(localized: "僅限通話期間傳送按鍵音")
            return nil
        }
        guard let sequence = LiveDTMF.sanitizeDTMFSequence(rawSequence) else {
            phoneCallStatus = String(localized: "請輸入數字、星號或井字號")
            return nil
        }
        return sendPhoneAction(action: "dtmf", number: sequence, quietOnSuccess: true)
    }

    func sendFilesWithXiaomiHyperConnect() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.title = String(localized: "小米快傳")
        panel.prompt = String(localized: "傳送")
        guard panel.runModal() == .OK else {
            return
        }

        guard let endpoint = xiaomiMiShareDiscovery.currentPhoneMeshEndpoint(),
              let deviceIdHex = xiaomiMiShareDiscovery.localDeviceIdHex
        else {
            xiaomiMiLinkCommandStatus = String(localized: "看不到手機，請確認手機已開啟小米快傳")
            DiagnosticsLog.warn("xiaomi.mishare.send_no_phone_endpoint")
            if XiaomiHyperConnectBridge.isInstalled {
                do {
                    try XiaomiHyperConnectBridge.openTransfer(fileURLs: panel.urls)
                    xiaomiMiLinkCommandStatus = String(localized: "已交給小米快傳")
                } catch {
                    xiaomiMiLinkCommandStatus = String(localized: "小米快傳開啟失敗")
                }
            }
            return
        }

        let files = LyraFileSendSession.makeFiles(from: panel.urls)
        let session = LyraFileSendSession(
            host: endpoint.host,
            port: endpoint.port,
            deviceIdHex: deviceIdHex,
            displayName: xiaomiMiShareDiscovery.localDisplayName,
            files: files
        )
        session.onStatus = { [weak self] status in
            DispatchQueue.main.async {
                self?.xiaomiMiLinkCommandStatus = String(localized: "小米快傳：\(status)")
            }
        }
        lyraFileSendSession = session
        session.start()
        xiaomiMiLinkCommandStatus = String(localized: "小米快傳：連接手機…")
        DiagnosticsLog.info(
            "xiaomi.mishare.send_started to=\(endpoint.host):\(endpoint.port) files=\(files.count)"
        )
    }

    @discardableResult
    func openPhoneMiShare() -> String? {
        sendMiLinkCommand(command: "xiaomi.mishare.openSettings")
    }

    // Keeps a persistent cast channel to the phone so mirror starts skip the
    // ~5s channel setup. Rebuilds when the session dies, stalls without a
    // channel, or goes silent (network change, phone restart, conn timeout).
    private var castChannelSupervisorTimer: Timer?

    private func startCastChannelSupervisor() {
        guard EdgeLinkInstance.xiaomiIntegrationsEnabled else {
            return
        }
        castChannelSupervisorTimer?.invalidate()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runCastChannelSupervisorTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        castChannelSupervisorTimer = timer
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self?.runCastChannelSupervisorTick()
        }
    }

    private func runCastChannelSupervisorTick() {
        // The official client builds the cast channel on demand; there is no
        // idle pre-build. Supervise the channel a live mirror rides on, and
        // also the one an in-flight mirror attempt waits on: a channel that
        // died while "ready" (network switch) otherwise leaves the flow
        // stuck in 正在連線, sending OPENs into a dead pipe.
        switch xiaomiMirrorFlow.stage {
        case .streaming, .connecting, .opening, .unlocking:
            break
        default:
            // No live mirror: the supervisor's only job is the InterLink
            // pairing status query after connect. It retries until the
            // query resolves or the connection drops (endpoints may not be
            // discovered yet at the moment the session connects).
            guard isConnected, xiaomiTrustPairing == .unknown else { return }
            queryXiaomiTrustPairing(reason: "status_query")
            return
        }
        // An active (not yet streaming) attempt gets a much tighter silence
        // budget: the user is staring at the connecting mask, and a dead
        // channel there is never legitimate.
        let streaming = xiaomiMirrorFlow.stage == .streaming
        let probeAfterMs: Double = streaming ? 45_000 : 8_000
        let rebuildAfterMs: Double = streaming ? 75_000 : 16_000
        switch macTrustManager.state {
        case .authenticating, .binding, .queryingStatus:
            return
        default:
            break
        }
        if let session = lyraCastTrustSession {
            // No stuckBuilding rebuild here: a session that lost its channel
            // is owned by the mirror flow's own recovery (redial with a 6s
            // response timeout → fast fail → flow rebuild; wedged fresh
            // dials hit the flow's channelReadyTimeout auto-retry and the
            // session's 30s watchdog). Killing a mid-redial session from
            // here also kills the mitrust server channel the phone still
            // considers alive — the next 562 goes into the phone's zombie
            // channel and comes back code=1 (live 2026-08-13: supervisor
            // cancelled a session 2s into its redial, the phone's phys
            // heartbeat timed out at 17s, and the in-flight unlock failed).
            guard session.isChannelReady else { return }
            let quietMs = Date().timeIntervalSince(session.lastInboundAt) * 1000
            if quietMs > probeAfterMs {
                if quietMs > rebuildAfterMs, castChannelProbeSentAt != .distantPast,
                   Date().timeIntervalSince(castChannelProbeSentAt) > 15 {
                    // Probe sent and still no inbound — the conn is dead.
                    DiagnosticsLog.info("xiaomi.cast.channel_supervisor_rebuild silent=\(Int(quietMs))ms")
                    castChannelProbeSentAt = .distantPast
                    stopPhoneTrustUnlock()
                } else if castChannelProbeSentAt == .distantPast {
                    // Quiet channel may be normal (the phone stops
                    // keepalives after setup); probe before rebuilding.
                    castChannelProbeSentAt = Date()
                    session.probeLiveness()
                    DiagnosticsLog.info("xiaomi.cast.channel_supervisor_probe quietMs=\(Int(quietMs))")
                }
            }
            return
        }
        _ = ensureCastTrustChannel(reason: "supervisor")
    }

    private var castChannelProbeSentAt = Date.distantPast
    private var lastCastSessionCreatedAt = Date.distantPast
    // Mirror session id from the official PC-client route: epochMs sent in
    // ScreenActionMessage{OPEN_MIRROR_SCREEN} on the cast channel. Non-nil
    // while a cast-channel mirror is active (xiaomiMirrorRealRemote route).
    private var xiaomiMirrorCastSessionId: UInt64?
    private var xiaomiMirrorWFDClient: XiaomiMirrorWFDClient?

    private static func logCastChannelMessage(type: UInt8, payload: Data) {
        switch type {
        case LyraCastMessageType.capabilities:
            let caps = (try? LyraCastCapabilities.decode(payload))?.entries
                .map { "\($0.key)=\($0.value)" }.joined(separator: ",") ?? "undecodable"
            DiagnosticsLog.info("xiaomi.cast.message_rx type=capabilities \(caps)")
        case LyraCastMessageType.simpleEvent:
            if let event = try? LyraCastSimpleEvent.decode(payload) {
                let summary: String
                switch event.event {
                case LyraCastSimpleEvent.eventDeviceInfo:
                    summary = event.stringValue ?? ""
                case LyraCastSimpleEvent.eventMirrorCallKey:
                    summary = "keyBytes=\(event.stringValue?.count ?? 0)chars"
                case LyraCastSimpleEvent.eventMirrorCallStop:
                    summary = "call_stop"
                default:
                    summary = "event=\(event.event) bytes=\(payload.count)"
                }
                DiagnosticsLog.info("xiaomi.cast.message_rx type=simple_event \(summary)")
            }
        case LyraCastMessageType.screenAction:
            if let action = try? LyraCastScreenAction.decode(payload) {
                DiagnosticsLog.info(
                    "xiaomi.cast.message_rx type=screen_action action=\(action.action) sessionId=\(action.sessionId)"
                )
            }
        default:
            // Unknown types are candidates for the phone's DeviceStatusMessage
            // pushes (keyguardLock / screenOff) — dump the payload hex so the
            // format can be pinned against lock/unlock transitions.
            DiagnosticsLog.info(
                "xiaomi.cast.message_rx type=\(type) bytes=\(payload.count) hex=\(payload.map { String(format: "%02x", $0) }.joined())"
            )
        }
    }

    // Creates (or reuses) a trust session purely for its cast channel: the
    // phone-side stock share flow silently no-ops startShare while the cast
    // channel is missing, so the mirror start must hold startShare until the
    // channel is negotiated. No biometric or unlock action is involved here.
    @discardableResult
    func ensureCastTrustChannel(reason: String) -> Bool {
        if let existing = lyraCastTrustSession {
            DiagnosticsLog.info(
                "xiaomi.cast.channel_ensure reason=\(reason) existing=true ready=\(existing.isChannelReady)"
            )
            return existing.isChannelReady
        }
        let endpoints: [(host: String, port: UInt16)]
        let relayBridge: LyraRelayTransportBridge?
        let relayCastMesh: LyraVirtualMeshPipe?
        var relayCastFlowIndex = 0
        // Single-flight: every new cast dial makes the phone release the
        // channel it just built, so overlapping sessions steal it from each
        // other in a loop (live 2026-08-08: supervisor + mirror_flow_rebuild
        // created concurrent sessions; each ready was followed instantly by
        // trust_channel_released_by_peer). All creation paths (mirror flow,
        // rebuild poll, supervisor) funnel through here — refuse a second
        // session within a few seconds of the last attempt; callers retry.
        if Date().timeIntervalSince(lastCastSessionCreatedAt) < 3 {
            DiagnosticsLog.info("xiaomi.cast.channel_ensure_throttled reason=\(reason)")
            return false
        }
        let lanPhoneEndpoints = xiaomiMiShareDiscovery.currentPhoneMeshEndpoints()
        if let bridge = lyraRelayBridge, let phoneMeshPort = Self.reportedPhoneMeshPort(),
           LyraRelayTransportGlue.preferRelayMirrorTransport(
               relayBridgeAvailable: true,
               // Same rule as the call dialer (startNativeRelayDial): a
               // fresh mDNS sighting OR recent LAN mesh traffic proves the
               // phone answers on the LAN.
               // currentPhoneMeshEndpoints merges pinned/persisted entries
               // that survive a network switch and black-hole phys sync
               // silently (live 2026-09-03 relay call: 8 stale WiFi
               // endpoints, 30s physSync stalls, channel never came up
               // during the call).
               lanPhoneReachable: xiaomiMiShareDiscovery.isLANPhoneReachable()
           )
        {
            // Relay-connected and the phone is not on the LAN: the cast dial
            // rides its own relay mesh
            // flow so the phone sees a fresh peer and answers phys sync —
            // the Xiaomi mesh service ignores phys sync from the peer the
            // announcer already authenticated (flow 0). The flow index must
            // be fresh PER DIAL: the phone bridge binds each index to its
            // own UDP socket, and the mesh service also ignores phys sync from a
            // source endpoint it has seen before — a reused index redials
            // from the same socket and gets only KCP ACKs back (live
            // 2026-08-08: first relay cast dial worked, every redial on
            // flow 1 timed out in physSync).
            let flowIndex = Int.random(in: 1...1_000_000_000)
            relayCastFlowIndex = flowIndex
            let castMesh = bridge.meshFlow(index: flowIndex)
            castMesh.peerPort = phoneMeshPort
            relayBridge = bridge
            relayCastMesh = castMesh
            endpoints = [("127.0.0.1", phoneMeshPort)]
        } else {
            relayBridge = nil
            relayCastMesh = nil
            endpoints = lanPhoneEndpoints
        }
        guard !endpoints.isEmpty,
              let discoveredDeviceId = xiaomiMiShareDiscovery.localDeviceIdHex
        else {
            DiagnosticsLog.warn("xiaomi.cast.channel_ensure_no_endpoint reason=\(reason)")
            return false
        }
        let cloneId = UserDefaults.standard.string(forKey: "xiaomiTrustCloneDeviceId")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceIdHex = cloneId?.isEmpty == false ? cloneId! : discoveredDeviceId
        let session = LyraCastTrustSession(
            endpoints: endpoints,
            deviceIdHex: deviceIdHex,
            displayName: xiaomiMiShareDiscovery.localDisplayName,
            trustManager: macTrustManager,
            meshTransport: relayCastMesh,
            channelTransport: relayBridge?.channel,
            relayBridge: relayBridge
        )
        session.retainPhysAfterAuth = true
        session.duoScreenStatusEnabled = true
        session.onCastMessage = { type, payload in
            Self.logCastChannelMessage(type: type, payload: payload)
        }
        session.onChannelReady = { [weak self] in
            Task { @MainActor in
                // Channel (re)negotiated while a mirror flow is waiting:
                // open the screen immediately, like the official client.
                self?.xiaomiMirrorFlow.notifyChannelReady()
            }
        }
        session.onChannelReleased = { [weak self] in
            Task { @MainActor in
                // Phone released the cast channel mid-stream (e.g. reboot):
                // restart the mirror flow so it redials and re-OPENs.
                self?.xiaomiMirrorFlow.notifyChannelReleased()
                self?.mirrorCallTrigger.handleChannelReleased(callOngoing: self?.isPhoneCallActive == true)
            }
        }
        session.onFinish = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.lyraCastTrustSession === session else { return }
                self.lyraCastTrustSession = nil
                // A session that dies while a call is ongoing must be
                // replaced immediately — call_status is not a heartbeat and
                // may not deliver another state for the driver to act on.
                self.mirrorCallTrigger.handleSessionFinished(callOngoing: self.isPhoneCallActive)
                // The announcer kept running on mesh flow 0 while the cast
                // session owned its own flow; only re-arm if it was torn
                // down in the meantime (disconnect / transport switch).
                if self.lyraRelayAnnouncer == nil {
                    self.startXiaomiRelayAnnouncerIfEnabled()
                }
            }
        }
        lyraCastTrustSession = session
        lastCastSessionCreatedAt = Date()
        session.start()
        DiagnosticsLog.info(
            "xiaomi.cast.channel_ensure reason=\(reason) existing=false endpoints=\(endpoints.count) " +
                "relay=\(relayBridge != nil) flow=\(relayCastFlowIndex)"
        )
        return false
    }

    func stopPhoneTrustUnlock() {
        lyraCastTrustSession?.cancel()
        lyraCastTrustSession = nil
        macTrustManager.stop()
    }

    func requestPhoneTrustBind() {
        macTrustManager.requestBind()
    }

    // InterLink (duo.screen) pairing is a live status queried on connect —
    // not on mirror start — so the menu bar shows it as text and the phone
    // gets fresh xiaomi.trust.status pushes from the same state.
    private func handleConnectionStateChanged(connected: Bool) {
        xiaomiTrustPairing = .unknown
        guard connected else {
            stopGenericCallAudio(reason: "disconnect")
            return
        }
        queryXiaomiTrustPairing(reason: "connected")
    }

    private func queryXiaomiTrustPairing(reason: String) {
        if let session = lyraCastTrustSession {
            if session.isChannelReady {
                // The channel survived the reconnect (the LAN mesh is
                // independent of the EdgeLink session): re-query over it
                // directly. The status event feeds xiaomiTrustPairing via
                // the mirror flow's onTrustState passthrough.
                macTrustManager.start()
            } else if session.channelWasEstablishedBefore {
                // Phone released the channel; the in-place redial is never
                // answered (live 2026-09-03), so this fails the session fast
                // and the reconnect path rebuilds it — the fresh session's
                // ready callback runs the query.
                session.redialCastChannel()
            }
            // A mid-dial session runs the query from its own ready callback.
            return
        }
        _ = ensureCastTrustChannel(reason: reason)
    }

    // Phone-initiated pair request (xiaomi.trustBind): arm auto-bind so the
    // next truthful notBound status immediately starts the official bind
    // flow, then make sure the trust channel + status query are running.
    private func handleXiaomiTrustBindRequest() {
        DiagnosticsLog.info("xiaomi.trust.bind_request_rx")
        macTrustManager.autoBindOnNeedsBind = true
        if macTrustManager.state == .needsBind {
            macTrustManager.requestBind()
        } else {
            _ = ensureCastTrustChannel(reason: "phone_bind_request")
        }
    }

    private func sendXiaomiTrustStatusToPhone() {
        guard let session = currentSession, isConnected,
              xiaomiTrustPairing != .unknown else { return }
        let body = XiaomiTrustStatusBody(
            paired: xiaomiTrustPairing == .paired,
            ts: Int64(Date().timeIntervalSince1970)
        )
        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.xiaomiTrustStatus, b: body))
                try await session.sendPlaintext(data)
                DiagnosticsLog.info("xiaomi.trust.status_tx paired=\(body.paired)")
            } catch {
                DiagnosticsLog.warn("xiaomi.trust.status_tx_failed error=\(error.localizedDescription)")
            }
        }
    }

    // Route-C lyra identity-store seeding, executed on the phone by its
    // Shizuku service (root → su 1000 → app_process dex). The Mac owns the
    // material (MiTrustTicketStore); the phone only performs the local write.
    @Published private(set) var xiaomiLyraSeedLastResult: XiaomiLyraSeedResultBody?

    func requestXiaomiLyraSeedStatus() {
        sendXiaomiLyraSeedRequest(action: "status")
    }

    func requestXiaomiLyraSeedReseed() {
        sendXiaomiLyraSeedRequest(action: "seed")
    }

    private func sendXiaomiLyraSeedRequest(action: String) {
        guard let session = currentSession, isConnected else {
            DiagnosticsLog.warn("xiaomi.lyra.seed_tx_skipped action=\(action) reason=not_connected")
            return
        }
        guard let deviceId = xiaomiMiShareDiscovery.localDeviceIdHex, !deviceId.isEmpty else {
            DiagnosticsLog.warn("xiaomi.lyra.seed_tx_skipped action=\(action) reason=no_device_id")
            return
        }
        var body = XiaomiLyraSeedBody(action: action, deviceId: deviceId)
        if action == "seed" {
            guard let payload = MiTrustTicketStore.current().lyraSeedPayload(deviceIdHex: deviceId) else {
                DiagnosticsLog.warn("xiaomi.lyra.seed_tx_skipped reason=no_material")
                return
            }
            body = XiaomiLyraSeedBody(
                action: action,
                deviceId: deviceId,
                cred: payload.cred,
                ticket: payload.ticket
            )
        }
        DiagnosticsLog.info("xiaomi.lyra.seed_tx action=\(action) deviceId=\(deviceId)")
        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.xiaomiLyraSeed, b: body))
                try await session.sendPlaintext(data)
            } catch {
                DiagnosticsLog.warn("xiaomi.lyra.seed_tx_failed action=\(action) error=\(error.localizedDescription)")
            }
        }
    }

    private func handleXiaomiLyraSeedResult(_ body: XiaomiLyraSeedResultBody) {
        xiaomiLyraSeedLastResult = body
        DiagnosticsLog.info(
            "xiaomi.lyra.seed_result action=\(body.action) ok=\(body.ok) " +
                "hasCred=\(body.hasCred) hasTicket=\(body.hasTicket) " +
                "credNotAfter=\(body.credNotAfter ?? 0)"
        )
    }

    func requestPhoneUnlock() async {
        await macTrustManager.requestUnlock()
    }

    @discardableResult
    func probePhoneMiShareDiscovery(timeoutMs: Int = 5_000) -> String? {
        sendMiLinkCommand(
            command: "xiaomi.mishare.discover",
            args: ["timeoutMs": String(timeoutMs)]
        )
    }

    @discardableResult
    func probePhoneMiShareNsdDiscovery(timeoutMs: Int = 5_000) -> String? {
        sendMiLinkCommand(
            command: "xiaomi.mishare.nsdDiscover",
            args: ["timeoutMs": String(timeoutMs)]
        )
    }

    @discardableResult
    func probePhoneMiConnectNetworking(args: [String: String] = [:]) -> String? {
        sendMiLinkCommand(
            command: "xiaomi.mi_connect.networkingProbe",
            args: args
        )
    }

    @discardableResult
    func registerPhoneMiConnectLyraService(args: [String: String] = [:]) -> String? {
        sendMiLinkCommand(
            command: "xiaomi.mi_connect.registerLyraService",
            args: args
        )
    }

    func restartXiaomiMiShareDiscovery() {
        guard let localIdentity else {
            xiaomiMiShareDiscoveryStatus = String(localized: "小米快傳 discovery：identity 尚未就緒")
            DiagnosticsLog.warn("xiaomi.mishare.discovery_restart_ignored identity_missing")
            return
        }
        startXiaomiMiShareDiscovery(identity: localIdentity, reason: "manual_restart")
    }

    private func startXiaomiMiShareDiscovery(identity: LocalIdentity, reason: String) {
        guard EdgeLinkInstance.xiaomiIntegrationsEnabled else {
            DiagnosticsLog.info("xiaomi.mishare.discovery_skipped reason=\(reason) isolated_instance=true")
            return
        }
        let displayName = Host.current().localizedName ?? "EdgeLink Mac"
        xiaomiMiShareDiscovery.start(identitySeed: identity.deviceId, displayName: displayName)
        DiagnosticsLog.info(
            "xiaomi.mishare.discovery_started reason=\(reason) localDeviceId=\(identity.deviceId) displayName=\(displayName)"
        )
        Task.detached(priority: .utility) {
            await MijiaCertEnrollment.refreshIfNeeded(devName: displayName)
        }
    }

    private func handleXiaomiMiShareDiscoverySnapshot(_ snapshot: XiaomiMiShareDiscoverySnapshot) {
        xiaomiMiShareDiscoveredPeers = snapshot.peers
        xiaomiMiSharePublishedDeviceId = snapshot.publishedDeviceIdHex ?? ""

        // The call media route follows live phone-peer reachability: a phone
        // moving on/off the LAN mid-call flips the advertise between
        // LAN-direct and the cloud bridge's phone-local sink endpoint.
        mirrorCallTrigger.handlePhonePeerReachabilityChanged()

        let publishText: String
        if snapshot.isPublishing, let deviceId = snapshot.publishedDeviceIdHex {
            publishText = String(localized: "Mac 已廣播 \(deviceId)")
        } else if snapshot.isBrowsing {
            publishText = String(localized: "Mac 廣播準備中")
        } else {
            publishText = String(localized: "Mac 尚未開始")
        }

        let peerText: String
        if snapshot.peers.isEmpty {
            peerText = String(localized: "未看到手機")
        } else {
            let names = snapshot.peers.prefix(2).map(\.displayLabel).joined(separator: "、")
            let suffix = snapshot.peers.count > 2 ? String(localized: " 等 \(snapshot.peers.count) 台") : ""
            peerText = String(localized: "看到 \(names)\(suffix)")
        }

        if let error = snapshot.lastError {
            xiaomiMiShareDiscoveryStatus = String(localized: "小米快傳 discovery：\(publishText)，\(peerText)；\(error)")
        } else {
            xiaomiMiShareDiscoveryStatus = String(localized: "小米快傳 discovery：\(publishText)，\(peerText)")
        }
    }

    func runPhoneRelayDebugCall(
        number rawNumber: String = "800",
        timeoutSeconds rawTimeout: TimeInterval = 30,
        minimumHoldSeconds rawMinimumHold: TimeInterval = 0
    ) {
        let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.phoneRelayDebugDefaultNumber
            : rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutSeconds = min(max(rawTimeout, 1), Self.phoneRelayDebugMaxTimeoutSeconds)
        let minimumHoldSeconds = min(max(rawMinimumHold, 0), timeoutSeconds)
        phoneRelayDebugTask?.cancel()
        phoneRelayDebugTask = Task { [weak self] in
            await self?.runPhoneRelayDebugCallTask(
                number: number,
                timeoutSeconds: timeoutSeconds,
                minimumHoldSeconds: minimumHoldSeconds
            )
        }
    }

    private func runPhoneRelayDebugCallTask(
        number: String,
        timeoutSeconds: TimeInterval,
        minimumHoldSeconds: TimeInterval
    ) async {
        guard isConnected else {
            DiagnosticsLog.warn("phonerelay.mac.debug_call_ignored numberFp=\(Self.fingerprint(number)) not_connected")
            phoneRelayDebugTask = nil
            return
        }

        let sessionID = phoneRelayProbe.resetSinkPCMValidation(reason: "debug_call_start")
        phoneRelayDebugSessionID = sessionID
        phoneRelayDebugDialRequestID = nil
        phoneRelayDebugDialError = nil
        phoneRelayDebugLastStats = nil
        phoneRelayDebugValidStats = nil
        phoneRelayDebugLastGatewayStats = nil
        phoneRelayDebugValidGatewayStats = nil
        DiagnosticsLog.info(
            "phonerelay.mac.debug_call_start session=\(sessionID.uuidString) " +
                "numberFp=\(Self.fingerprint(number)) timeoutMs=\(Int(timeoutSeconds * 1000)) " +
                "minimumHoldMs=\(Int(minimumHoldSeconds * 1000))"
        )

        guard let dialRequestID = dialPhone(number: number) else {
            DiagnosticsLog.warn("phonerelay.mac.debug_call_dial_not_sent session=\(sessionID.uuidString)")
            phoneRelayDebugTask = nil
            return
        }
        phoneRelayDebugDialRequestID = dialRequestID

        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(timeoutSeconds)
        while !Task.isCancelled && Date() < deadline {
            if let dialError = phoneRelayDebugDialError {
                DiagnosticsLog.warn(
                    "phonerelay.mac.debug_call_dial_failed session=\(sessionID.uuidString) " +
                        "requestId=\(dialRequestID) error=\(dialError)"
                )
                phoneRelayDebugTask = nil
                return
            }
            let heldLongEnough = Date().timeIntervalSince(startedAt) >= minimumHoldSeconds
            if let gatewayStats = phoneRelayDebugValidGatewayStats,
               gatewayStats.hasValidStream,
               heldLongEnough {
                DiagnosticsLog.info("phonerelay.mac.debug_call_valid_gateway_stream \(gatewayStats.diagnosticSummary)")
                hangUpPhoneCall()
                phoneRelayDebugTask = nil
                return
            }
            if let stats = phoneRelayDebugValidStats,
               stats.sessionID == sessionID,
               stats.hasValidStream,
               heldLongEnough {
                DiagnosticsLog.info("phonerelay.mac.debug_call_valid_stream \(stats.diagnosticSummary)")
                hangUpPhoneCall()
                phoneRelayDebugTask = nil
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        if Task.isCancelled {
            DiagnosticsLog.info("phonerelay.mac.debug_call_cancelled session=\(sessionID.uuidString)")
        } else {
            let lastStats = phoneRelayDebugLastStats?.diagnosticSummary ?? "none"
            let lastGatewayStats = phoneRelayDebugLastGatewayStats?.diagnosticSummary ?? "none"
            DiagnosticsLog.warn(
                "phonerelay.mac.debug_call_timeout session=\(sessionID.uuidString) " +
                    "timeoutMs=\(Int(timeoutSeconds * 1000)) lastStats=\(lastStats) " +
                    "lastGatewayStats=\(lastGatewayStats)"
            )
            hangUpPhoneCall()
        }
        phoneRelayDebugTask = nil
    }

    private func handlePhoneRelayPCMStats(_ stats: MiLinkPhoneRelayPCMStats) {
        guard stats.sessionID == phoneRelayDebugSessionID else {
            return
        }
        phoneRelayDebugLastStats = stats
        if stats.hasValidStream {
            phoneRelayDebugValidStats = stats
        }
    }

    private func handleCallRelayGatewayPlaybackStats(_ stats: CallRelayGatewayPlaybackStats) {
        guard phoneRelayDebugSessionID != nil else {
            return
        }
        phoneRelayDebugLastGatewayStats = stats
        if stats.hasValidStream {
            phoneRelayDebugValidGatewayStats = stats
        }
    }

    private func handleExternalURL(_ url: URL) {
        guard url.scheme?.lowercased() == Self.registeredURLScheme else {
            DiagnosticsLog.warn("runtime.mac.url_ignored scheme=\(url.scheme ?? "none")")
            return
        }
        let command = Self.externalURLCommand(url)
        switch command {
        case "pair-start", "pair-accept":
            // Test-hooks builds only. pair-accept requires the SAS read
            // off the phone and only confirms when it equals the SAS this Mac
            // computed — the same comparison a person makes in PairingView.
            guard EdgeLinkInstance.callAudioTestHooksEnabled else {
                DiagnosticsLog.warn("runtime.mac.url_pair_refused not_test_instance")
                return
            }
            if command == "pair-start" {
                startPairing()
                return
            }
            let typed = (Self.externalURLQueryArgs(url)["sas"] ?? "").filter(\.isNumber)
            let shown = pairingSAS.filter(\.isNumber)
            guard !shown.isEmpty, typed == shown else {
                DiagnosticsLog.warn("runtime.mac.url_pair_accept_refused sas_mismatch_or_missing")
                return
            }
            DiagnosticsLog.info("runtime.mac.url_pair_accept sas_match=true")
            acceptPairing()
        case "call-audio-test":
            // Test-hooks builds only: dial, hold, hang up (docs/protocol.md
            // 「通用 AOSP 通話音訊」 test hooks). Absent from default builds.
            guard EdgeLinkInstance.callAudioTestHooksEnabled else {
                DiagnosticsLog.warn("runtime.mac.url_call_audio_test_refused not_test_instance")
                return
            }
            let args = Self.externalURLQueryArgs(url)
            guard let number = args["number"], !number.isEmpty else {
                DiagnosticsLog.warn("runtime.mac.url_call_audio_test_refused missing_number")
                return
            }
            let holdSeconds = min(max(args["seconds"].flatMap(TimeInterval.init) ?? 30, 5), 60)
            runCallAudioTestCall(number: number, holdSeconds: holdSeconds)
        case "debug-phone-relay", "phone-relay-debug":
            // Dials an arbitrary number on the paired phone, so any local
            // process (or a clicked link) could place calls through it.
            // Test-hooks builds only, like call-audio-test.
            guard EdgeLinkInstance.callAudioTestHooksEnabled else {
                DiagnosticsLog.warn("runtime.mac.url_debug_phone_relay_refused not_test_instance")
                return
            }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let queryItems = components?.queryItems ?? []
            let number = queryItems.first { $0.name == "number" }?.value ?? Self.phoneRelayDebugDefaultNumber
            let timeout = queryItems.first { $0.name == "timeout" || $0.name == "timeoutSeconds" }?.value
                .flatMap(TimeInterval.init) ?? Self.phoneRelayDebugMaxTimeoutSeconds
            let minimumHold = queryItems.first { $0.name == "hold" || $0.name == "holdSeconds" }?.value
                .flatMap(TimeInterval.init) ?? 0
            DiagnosticsLog.info(
                "runtime.mac.url_debug_phone_relay numberFp=\(Self.fingerprint(number)) " +
                    "timeoutMs=\(Int(min(max(timeout, 1), Self.phoneRelayDebugMaxTimeoutSeconds) * 1000)) " +
                    "minimumHoldMs=\(Int(min(max(minimumHold, 0), timeout) * 1000))"
            )
            runPhoneRelayDebugCall(
                number: number,
                timeoutSeconds: timeout,
                minimumHoldSeconds: minimumHold
            )
        case "view-phone-screen", "phone-screen", "screen":
            DiagnosticsLog.info("runtime.mac.url_view_phone_screen")
            viewPhoneScreen()
        case "xiaomi-mirror-rtsp", "xiaomi-mirror-rtsp-listener", "mirror-rtsp":
            let args = Self.externalURLQueryArgs(url)
            let requestedPeerHost = args["peerHost"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let peerHost = requestedPeerHost?.isEmpty == false ? requestedPeerHost : Self.xiaomiMirrorAdvertisedHost()
            DiagnosticsLog.info(
                "runtime.mac.url_xiaomi_mirror_rtsp_listener peerHost=\(peerHost ?? "none") args=\(args)"
            )
            startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(peerHost: peerHost, reason: "url")
        case "xiaomi-mirror-rtsp-client", "mirror-rtsp-client":
            let args = Self.externalURLQueryArgs(url)
            guard let host = args["host"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.isEmpty,
                  let rawPort = args["port"],
                  let port = UInt16(rawPort) else {
                DiagnosticsLog.warn("runtime.mac.url_xiaomi_mirror_rtsp_client_invalid args=\(args)")
                return
            }
            DiagnosticsLog.info(
                "runtime.mac.url_xiaomi_mirror_rtsp_client host=\(host) port=\(port) args=\(args)"
            )
            connectXiaomiMirrorRTSPDiagnosticSource(host: host, port: port, reason: "url")
        case "xiaomi-mishare", "mishare":
            DiagnosticsLog.info("runtime.mac.url_xiaomi_mishare")
            openPhoneMiShare()
        case "xiaomi-mishare-discover", "mishare-discover":
            DiagnosticsLog.info("runtime.mac.url_xiaomi_mishare_discover")
            probePhoneMiShareDiscovery()
        case "xiaomi-mishare-nsd-discover", "mishare-nsd-discover":
            DiagnosticsLog.info("runtime.mac.url_xiaomi_mishare_nsd_discover")
            probePhoneMiShareNsdDiscovery()
        case "xiaomi-networking-probe", "mi-connect-networking-probe", "miconnect-networking-probe":
            let args = Self.externalURLQueryArgs(url)
            DiagnosticsLog.info("runtime.mac.url_xiaomi_networking_probe args=\(args)")
            probePhoneMiConnectNetworking(args: args)
        case "xiaomi-networking-register", "mi-connect-networking-register", "miconnect-networking-register":
            let args = Self.externalURLQueryArgs(url)
            DiagnosticsLog.info("runtime.mac.url_xiaomi_networking_register args=\(args)")
            registerPhoneMiConnectLyraService(args: args)
        default:
            DiagnosticsLog.warn("runtime.mac.url_ignored command=\(command)")
        }
    }

    /// The scheme this build registered (EDGELINK_URL_SCHEME, "edgelink" for
    /// the installed app).
    private static let registeredURLScheme: String = {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let scheme = (types?.first?["CFBundleURLSchemes"] as? [String])?.first
        return (scheme?.isEmpty == false ? scheme! : "edgelink").lowercased()
    }()

    private var callAudioTestTask: Task<Void, Never>?

    /// Test instance only: places a call through the normal phone.action
    /// path, keeps it up for holdSeconds (≤ 60), then hangs up.
    private func runCallAudioTestCall(number: String, holdSeconds: TimeInterval) {
        callAudioTestTask?.cancel()
        callAudioTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.isConnected else {
                DiagnosticsLog.warn("callaudio.mac.test_call_refused not_connected")
                return
            }
            DiagnosticsLog.info(
                "callaudio.mac.test_call_start numberFp=\(Self.fingerprint(number)) holdMs=\(Int(holdSeconds * 1_000))"
            )
            guard self.dialPhone(number: number) != nil else {
                DiagnosticsLog.warn("callaudio.mac.test_call_dial_not_sent")
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(holdSeconds * 1_000_000_000))
            if Task.isCancelled { return }
            DiagnosticsLog.info("callaudio.mac.test_call_hangup")
            _ = self.hangUpPhoneCall()
        }
    }

    private static func externalURLCommand(_ url: URL) -> String {
        if let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            return host.lowercased()
        }
        return url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }

    private static func externalURLQueryArgs(_ url: URL) -> [String: String] {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        var args: [String: String] = [:]
        for item in items {
            guard let value = item.value else {
                continue
            }
            args[item.name] = value
        }
        return args
    }

    private func rememberDialedPhoneNumber(_ number: String) {
        guard lastDialedPhoneNumber != number else {
            return
        }
        lastDialedPhoneNumber = number
        UserDefaults.standard.set(number, forKey: Self.lastDialedPhoneNumberDefaultsKey)
    }

    private func ensurePhoneRelayProbeEnabled(reason: String) {
        guard !phoneRelayProbeRunning else {
            return
        }
        DiagnosticsLog.info("phonerelay.mac.probe_auto_start reason=\(reason)")
        startPhoneRelayProbe()
    }

    private func startPhoneRelayProbe() {
        do {
            let peerHost = UserDefaults.standard.string(forKey: Self.phoneRelayProbePeerHostDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let peerPort = Self.phoneRelayProbePeerPort()
            try phoneRelayProbe.start(
                port: Self.phoneRelayProbePort,
                peerHost: peerHost?.isEmpty == false ? peerHost : nil,
                peerPort: peerPort
            )
            phoneRelayProbeRunning = true
            let peerDescription: String
            if let peerHost, !peerHost.isEmpty {
                peerDescription = "\(peerHost):\(peerPort)"
            } else {
                peerDescription = "none"
            }
            DiagnosticsLog.info(
                "phonerelay.mac.probe_auto_started port=\(Self.phoneRelayProbePort) " +
                    "peer=\(peerDescription)"
            )
        } catch {
            phoneRelayProbeRunning = false
            DiagnosticsLog.error("phonerelay.mac.probe_start_failed port=\(Self.phoneRelayProbePort)", error)
        }
    }

    private func stopPhoneRelayProbe(reason: String) {
        guard phoneRelayProbeRunning else {
            return
        }
        phoneRelayProbeRunning = false
        phoneRelayProbe.stop()
        DiagnosticsLog.info("phonerelay.mac.probe_auto_stopped reason=\(reason)")
    }

    private func startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(peerHost: String?, reason: String) {
        guard Self.xiaomiMirrorRTSPDiagnosticEnabled() else {
            DiagnosticsLog.info(
                "xiaomi.mirror.rtsp.listener_start_skipped reason=\(reason) disabled=true " +
                    "defaultsKey=\(Self.xiaomiMirrorRTSPDiagnosticEnabledDefaultsKey)"
            )
            return
        }
        guard !phoneRelayProbeRunning else {
            DiagnosticsLog.warn(
                "xiaomi.mirror.rtsp.listener_start_skipped reason=\(reason) phoneRelayProbeRunning=true " +
                    "port=\(Self.xiaomiMirrorRTSPDiagnosticPort)"
            )
            return
        }
        // A phone call owns TCP 7102 while it runs (startPhoneRelaySession
        // stops this listener); never snatch the port back mid-call.
        guard !phoneRelaySessionRunning else {
            DiagnosticsLog.warn(
                "xiaomi.mirror.rtsp.listener_start_skipped reason=\(reason) phoneRelaySessionRunning=true " +
                    "port=\(Self.xiaomiMirrorRTSPDiagnosticPort)"
            )
            return
        }
        do {
            try xiaomiMirrorRTSPDiagnosticSource.start(
                port: Self.xiaomiMirrorRTSPDiagnosticPort,
                advertisedHost: peerHost,
                lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds
            )
            DiagnosticsLog.info(
                "xiaomi.mirror.rtsp.listener_auto_started reason=\(reason) " +
                    "port=\(Self.xiaomiMirrorRTSPDiagnosticPort) advertisedHost=\(peerHost ?? "none")"
            )
        } catch {
            DiagnosticsLog.error(
                "xiaomi.mirror.rtsp.listener_start_failed reason=\(reason) port=\(Self.xiaomiMirrorRTSPDiagnosticPort)",
                error
            )
        }
    }

    private func stopXiaomiMirrorRTSPDiagnosticSource(reason: String) {
        xiaomiMirrorRTSPDiagnosticSource.stop(reason: reason)
    }

    private func connectXiaomiMirrorRTSPDiagnosticSource(host: String, port: UInt16, reason: String) {
        guard Self.xiaomiMirrorRTSPDiagnosticEnabled() else {
            DiagnosticsLog.info(
                "xiaomi.mirror.rtsp.active_client_start_skipped reason=\(reason) disabled=true " +
                    "defaultsKey=\(Self.xiaomiMirrorRTSPDiagnosticEnabledDefaultsKey)"
            )
            return
        }
        do {
            try xiaomiMirrorRTSPDiagnosticSource.connect(
                host: host,
                port: port,
                advertisedHost: Self.xiaomiMirrorAdvertisedHost(),
                lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds
            )
            DiagnosticsLog.info(
                "xiaomi.mirror.rtsp.active_client_auto_started reason=\(reason) " +
                    "host=\(host) port=\(port)"
            )
        } catch {
            DiagnosticsLog.error(
                "xiaomi.mirror.rtsp.active_client_start_failed reason=\(reason) host=\(host) port=\(port)",
                error
            )
        }
    }

    private func startNewXiaomiMirrorCloudflareSessionIfEnabled(reason: String) -> String? {
        guard Self.xiaomiMirrorCloudflareMediaEnabled() else {
            activeXiaomiMirrorCloudflareSessionId = nil
            xiaomiMirrorRTSPDiagnosticSource.stopCloudflareMirrorRTPReceiver(reason: "\(reason)_disabled")
            return nil
        }
        let sessionId = UUID().uuidString
        activeXiaomiMirrorCloudflareSessionId = sessionId
        DiagnosticsLog.info(
            "xiaomi.mirror.cloudflare.session_created reason=\(reason) sessionId=\(sessionId)"
        )
        return sessionId
    }

    private func addXiaomiMirrorCloudflareArgs(to args: inout [String: String], sessionId: String?) {
        guard let sessionId else {
            return
        }
        args["mediaTransport"] = "cloudflare"
        args["mirrorSessionId"] = sessionId
        args["rtpEnvelope"] = EnvelopeType.miLinkMirrorMedia
        if peerCapabilityMirrorTurn {
            args["mirrorTurn"] = "1"
        }
    }

    // Mirror remote-device selection. Default keeps the fake pad route
    // (forceFakeRemote). With `xiaomiMirrorRealRemote` defaults flag on, we
    // instead hand the phone our real lyra device id so the Android bridge
    // uses the native mirror route against the real trusted device — viable
    // now that the official trust path (TDIF bind + DuoScreen unlock) works.
    private func applyXiaomiMirrorRemoteArgs(to args: inout [String: String]) {
        guard UserDefaults.standard.bool(forKey: "xiaomiMirrorRealRemote") else {
            args["forceFakeRemote"] = "true"
            return
        }
        if let deviceId = xiaomiMiShareDiscovery.localDeviceIdHex, !deviceId.isEmpty {
            args["remoteDeviceId"] = deviceId
        }
    }

    private func addXiaomiMirrorLANProbeArgs(to args: inout [String: String], peerHost: String?) {
        if isXiaomiMirrorLanDirectPenalized {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_lan_probe_suppressed reason=lan_direct_penalty " +
                    "penaltyRemainingMs=\(max(0, Int(xiaomiMirrorLanDirectPenaltyUntil.timeIntervalSinceNow * 1_000)))"
            )
            return
        }
        guard Self.xiaomiMirrorRTSPDiagnosticEnabled(),
              peerHost?.isEmpty == false,
              lanTransport.isReachabilityProbeReady,
              xiaomiMirrorRTSPDiagnosticSource.isListenerReady() else {
            return
        }
        args["lanProbePort"] = String(LANTransport.reachabilityProbePort)
    }

    private func xiaomiMirrorCloudflareSessionIdForRecovery(rebuildSession: Bool, reason: String) -> String? {
        guard Self.xiaomiMirrorCloudflareMediaEnabled() else {
            activeXiaomiMirrorCloudflareSessionId = nil
            return nil
        }
        if rebuildSession || activeXiaomiMirrorCloudflareSessionId == nil {
            return startNewXiaomiMirrorCloudflareSessionIfEnabled(reason: reason)
        }
        return activeXiaomiMirrorCloudflareSessionId
    }

    private var isXiaomiMirrorLanDirectPenalized: Bool {
        xiaomiMirrorLanDirectPenaltyUntil > Date()
    }

    private func updateXiaomiMirrorMediaTransportHealth(event: XiaomiMirrorRTSPRecoveryEvent) {
        guard let transport = xiaomiMirrorActiveMediaTransport else {
            return
        }
        if event.decodedFrames > 0 {
            if transport == "lan_direct" {
                if xiaomiMirrorLanDirectFailureStreak > 0 || isXiaomiMirrorLanDirectPenalized {
                    DiagnosticsLog.info(
                        "xiaomi.mac.screen_media_transport_recovered transport=lan_direct " +
                            "rtspSession=\(event.sessionID.uuidString) decodedFrames=\(event.decodedFrames)"
                    )
                }
                xiaomiMirrorLanDirectFailureStreak = 0
                xiaomiMirrorLanDirectPenaltyUntil = .distantPast
            }
            return
        }
        guard transport == "lan_direct" else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_media_transport_no_media transport=\(transport) " +
                    "rtspSession=\(event.sessionID.uuidString) reason=\(event.reason) " +
                    "datagrams=\(event.datagramsReceived) pushReceived=\(event.pushReceived) " +
                    "inboundRTP=\(event.inboundRTP)"
            )
            return
        }
        guard event.datagramsReceived == 0 || event.pushReceived == 0 else {
            return
        }
        xiaomiMirrorLanDirectFailureStreak += 1
        if xiaomiMirrorLanDirectFailureStreak >= Self.xiaomiMirrorLanDirectMaxFailureStreak {
            xiaomiMirrorLanDirectPenaltyUntil = Date().addingTimeInterval(Self.xiaomiMirrorLanDirectPenaltySeconds)
            xiaomiMirrorLanDirectFailureStreak = 0
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_media_transport_penalty transport=lan_direct action=force_cloudflare " +
                    "rtspSession=\(event.sessionID.uuidString) reason=\(event.reason) " +
                    "penaltySeconds=\(Int(Self.xiaomiMirrorLanDirectPenaltySeconds)) " +
                    "datagrams=\(event.datagramsReceived) pushReceived=\(event.pushReceived)"
            )
        } else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_media_transport_unhealthy transport=lan_direct " +
                    "rtspSession=\(event.sessionID.uuidString) reason=\(event.reason) " +
                    "streak=\(xiaomiMirrorLanDirectFailureStreak) " +
                    "datagrams=\(event.datagramsReceived) pushReceived=\(event.pushReceived)"
            )
        }
    }

    private func handleXiaomiMirrorRTSPRecoveryRequired(_ event: XiaomiMirrorRTSPRecoveryEvent) {
        guard !xiaomiScreenUserStopped else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=user_stopped " +
                    "rtspSession=\(event.sessionID.uuidString) trigger=\(event.trigger) stallReason=\(event.reason)"
            )
            return
        }
        guard isConnected else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_skipped reason=not_connected " +
                    "rtspSession=\(event.sessionID.uuidString) trigger=\(event.trigger)"
            )
            return
        }
        // Static phone screen: the Xiaomi encoder legitimately stops emitting
        // packets (official behavior — the official Mac client simply waits).
        // When the RTSP control channel is still being acked and media has been
        // frozen for a while, the source is idle, not broken: recovery churns
        // uselessly and static-screen zero-packet events must not feed the
        // lan_direct penalty streak. Decoder stalls with media still flowing
        // (small elapsedMediaSeconds) and dead transports (control unhealthy)
        // keep the normal recovery path.
        if event.elapsedMediaSeconds >= Self.xiaomiScreenSourceIdleMinMediaStaleSeconds,
           xiaomiMirrorRTSPDiagnosticSource.isControlChannelHealthy(
               id: event.sessionID,
               maxAgeSeconds: Self.xiaomiScreenControlHealthyMaxAgeSeconds
           ) {
            let now = Date()
            if now.timeIntervalSince(xiaomiScreenSourceIdleSuppressionLastLogAt) >=
                Self.xiaomiScreenSourceIdleSuppressionLogIntervalSeconds {
                xiaomiScreenSourceIdleSuppressionLastLogAt = now
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_recovery_suppressed reason=control_healthy_source_idle " +
                        "rtspSession=\(event.sessionID.uuidString) trigger=\(event.trigger) " +
                        "stallReason=\(event.reason) " +
                        "lastMediaSeconds=\(Self.formatSeconds(event.elapsedMediaSeconds)) " +
                        "decodedFrames=\(event.decodedFrames)"
                )
            }
            return
        }
        updateXiaomiMirrorMediaTransportHealth(event: event)
        if let pending = pendingXiaomiScreenFallback {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=already_pending phase=event " +
                    "rtspSession=\(event.sessionID.uuidString) pendingRequestId=\(pending.requestId) " +
                    "pendingElapsedMs=\(pending.elapsedMs)"
            )
            return
        }
        guard xiaomiScreenRecoveryTask == nil else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=already_recovering phase=event " +
                    "rtspSession=\(event.sessionID.uuidString) attempt=\(xiaomiScreenRecoveryAttempt)"
            )
            return
        }
        if shouldSuppressXiaomiScreenRecoveryForCooldown(event: event, phase: "event") {
            return
        }
        if Self.isXiaomiScreenFrameStall(event.reason),
           !Self.shouldEscalateXiaomiScreenFrameStallToSessionRebuild(event),
           shouldSuppressXiaomiScreenSourceRecoveryForCooldown(event: event, phase: "event_before_attempt") {
            return
        }
        let attempt = xiaomiScreenRecoveryAttempt + 1
        xiaomiScreenRecoveryAttempt = attempt
        let recoveryWillRebuildSession = Self.shouldRebuildXiaomiScreenSession(event: event, attempt: attempt)
        if recoveryWillRebuildSession || !isPhoneScreenSessionActive {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像恢復中")
        }
        if attempt > Self.xiaomiScreenRecoveryHighAttemptWarningThreshold {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_continuing rtspSession=\(event.sessionID.uuidString) " +
                    "trigger=\(event.trigger) reason=\(event.reason) attempt=\(attempt) " +
                    "lastMediaSeconds=\(Self.formatSeconds(event.elapsedMediaSeconds)) " +
                    "lastFrameSeconds=\(Self.formatOptionalSeconds(event.elapsedFrameSeconds)) " +
                    "pushReceived=\(event.pushReceived) inboundRTP=\(event.inboundRTP) decodedFrames=\(event.decodedFrames)"
            )
        }
        DiagnosticsLog.warn(
            "xiaomi.mac.screen_recovery_requested rtspSession=\(event.sessionID.uuidString) " +
                "trigger=\(event.trigger) reason=\(event.reason) attempt=\(attempt) " +
                "sourceEndpoint=\(event.host ?? "none"):\(event.port.map(String.init) ?? "none") " +
                "lastMediaSeconds=\(Self.formatSeconds(event.elapsedMediaSeconds)) " +
                "lastFrameSeconds=\(Self.formatOptionalSeconds(event.elapsedFrameSeconds)) " +
                "datagrams=\(event.datagramsReceived) pushReceived=\(event.pushReceived) " +
                "inboundRTP=\(event.inboundRTP) decodedFrames=\(event.decodedFrames)"
        )
        xiaomiScreenRecoveryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.xiaomiScreenRecoveryDelayNanoseconds)
            await MainActor.run {
                guard let self else {
                    return
                }
                self.xiaomiScreenRecoveryTask = nil
                self.startXiaomiMirrorRecoveryCommand(event: event, attempt: attempt)
            }
        }
    }

    private func startXiaomiMirrorRecoveryCommand(event: XiaomiMirrorRTSPRecoveryEvent, attempt: Int) {
        guard !xiaomiScreenUserStopped else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=user_stopped_after_delay " +
                    "rtspSession=\(event.sessionID.uuidString) attempt=\(attempt) stallReason=\(event.reason)"
            )
            return
        }
        if let pending = pendingXiaomiScreenFallback {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=already_pending phase=after_delay " +
                    "rtspSession=\(event.sessionID.uuidString) pendingRequestId=\(pending.requestId) " +
                    "pendingElapsedMs=\(pending.elapsedMs)"
            )
            return
        }
        if shouldSuppressXiaomiScreenRecoveryForCooldown(event: event, phase: "after_delay") {
            return
        }
        let preferredScreenRoute = latestMiLinkStatus?.preferredRoutes?["screen"]
        guard let xiaomiScreenRoute = Self.xiaomiScreenRouteCandidate(
            from: latestMiLinkStatus,
            preferredRoute: preferredScreenRoute
        ), xiaomiScreenRoute.hasPrefix("xiaomi.") else {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_skipped reason=xiaomi_route_missing " +
                    "rtspSession=\(event.sessionID.uuidString) preferredRoute=\(preferredScreenRoute ?? "unknown")"
            )
            return
        }
        guard Self.allowXiaomiScreenPrimaryRoute else {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像已停用")
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_skipped reason=disabled_by_user_default " +
                    "rtspSession=\(event.sessionID.uuidString) route=\(xiaomiScreenRoute)"
            )
            return
        }

        let peerHost = Self.xiaomiMirrorAdvertisedHost()
        let peerPort = Self.xiaomiMirrorRTSPDiagnosticPort
        var forceRebuildForIneffectiveRecovery = false
        if event.reason == "no_packets_beyond_6s",
           xiaomiScreenLastSourceRecoverySessionID == event.sessionID,
           let lastSourceDecodedFrames = xiaomiScreenLastSourceRecoveryDecodedFrames,
           xiaomiScreenLastSourceRecoveryAt > xiaomiScreenLastIneffectiveRecoveryEvaluationAt {
            xiaomiScreenLastIneffectiveRecoveryEvaluationAt = Date()
            let decodedProgress = event.decodedFrames >= lastSourceDecodedFrames
                ? event.decodedFrames - lastSourceDecodedFrames
                : 0
            if decodedProgress >= Self.xiaomiScreenSourceRecoveryMinDecodedFrameProgress {
                xiaomiScreenIneffectiveSourceRecoveryStreak = 0
            } else {
                xiaomiScreenIneffectiveSourceRecoveryStreak += 1
                DiagnosticsLog.warn(
                    "xiaomi.mac.screen_recovery_source_ineffective rtspSession=\(event.sessionID.uuidString) " +
                        "streak=\(xiaomiScreenIneffectiveSourceRecoveryStreak) " +
                        "decodedProgress=\(decodedProgress) decodedFrames=\(event.decodedFrames) " +
                        "lastSourceDecodedFrames=\(lastSourceDecodedFrames) " +
                        "lastSourceRequestId=\(xiaomiScreenLastSourceRecoveryRequestID ?? "none")"
                )
                if xiaomiScreenIneffectiveSourceRecoveryStreak >= Self.xiaomiScreenIneffectiveSourceRecoveryMaxStreak {
                    forceRebuildForIneffectiveRecovery = true
                    xiaomiScreenIneffectiveSourceRecoveryStreak = 0
                    DiagnosticsLog.warn(
                        "xiaomi.mac.screen_recovery_escalated reason=ineffective_source_recovery " +
                            "rtspSession=\(event.sessionID.uuidString) attempt=\(attempt) action=session_rebuild"
                    )
                }
            }
        }
        let shouldRebuildSession = forceRebuildForIneffectiveRecovery ||
            Self.shouldRebuildXiaomiScreenSession(event: event, attempt: attempt)
        let cloudflareMirrorSessionId = xiaomiMirrorCloudflareSessionIdForRecovery(
            rebuildSession: shouldRebuildSession,
            reason: shouldRebuildSession ? "session_rebuild" : "source_recovery"
        )
        if shouldRebuildSession {
            let timeoutMs = Self.xiaomiScreenSessionRebuildTimeoutMs
            stopXiaomiMirrorRTSPDiagnosticSource(reason: "screen_recovery_session_rebuild")
            startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(peerHost: peerHost, reason: "screen_recovery_session_rebuild")
            // The listener restart above completes asynchronously and can hit
            // a bind race (Address already in use) that the retry clears about
            // a second later. Wait briefly for readiness so the LAN probe args
            // survive; otherwise the phone permanently falls back to the
            // cloud relay for the rebuilt session.
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                let listenerReady = await self.waitForXiaomiMirrorRTSPListenerReady(
                    timeoutSeconds: Self.xiaomiScreenRebuildListenerReadyWaitSeconds,
                    context: "session_rebuild"
                )
                self.sendXiaomiMirrorSessionRebuildCommand(
                    event: event,
                    attempt: attempt,
                    route: xiaomiScreenRoute,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    cloudflareMirrorSessionId: cloudflareMirrorSessionId,
                    timeoutMs: timeoutMs,
                    listenerReadyForLANProbe: listenerReady
                )
            }
            return
        }
        if shouldSuppressXiaomiScreenSourceRecoveryForCooldown(event: event, phase: "after_rebuild_decision") {
            return
        }

        if !xiaomiMirrorRTSPDiagnosticSource.isListenerReady() {
            startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(peerHost: peerHost, reason: "screen_recovery_source")
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                _ = await self.waitForXiaomiMirrorRTSPListenerReady(
                    timeoutSeconds: Self.xiaomiScreenRebuildListenerReadyWaitSeconds,
                    context: "source_recovery"
                )
                self.sendXiaomiMirrorSourceRecoveryCommand(
                    event: event,
                    attempt: attempt,
                    route: xiaomiScreenRoute,
                    peerHost: peerHost,
                    peerPort: peerPort,
                    cloudflareMirrorSessionId: cloudflareMirrorSessionId
                )
            }
            return
        }
        sendXiaomiMirrorSourceRecoveryCommand(
            event: event,
            attempt: attempt,
            route: xiaomiScreenRoute,
            peerHost: peerHost,
            peerPort: peerPort,
            cloudflareMirrorSessionId: cloudflareMirrorSessionId
        )
    }

    private func sendXiaomiMirrorSourceRecoveryCommand(
        event: XiaomiMirrorRTSPRecoveryEvent,
        attempt: Int,
        route xiaomiScreenRoute: String,
        peerHost: String?,
        peerPort: UInt16,
        cloudflareMirrorSessionId: String?
    ) {
        let command = "xiaomi.mirror.requestSourceRecovery"
        // Cloud-bridge sessions: the Android bridge interprets peerPort as
        // the LOCAL WFD source port to dial (same as the initial relay
        // start, which sends 7236). Passing the Mac-side diagnostic listener
        // port here made the bridge loop on ECONNREFUSED :7102 forever and
        // churn recovery attempts against the phone (live 2026-08-08).
        let effectivePeerPort: UInt16 = xiaomiMirrorMediaOnCloudBridge ? 7236 : peerPort
        var args: [String: String] = [
            "peerPort": String(effectivePeerPort),
            "recovery": "true",
            "sourceRecoveryOnly": "true",
            "recoveryAttempt": String(attempt),
            "recoveryReason": event.reason
        ]
        if xiaomiMirrorMediaOnCloudBridge {
            // Cloud-bridge session: keep the recovery on the media-bridge
            // route (same as the session rebuild) so the Android bridge
            // re-arms the cloud session instead of the native remote-device
            // start pulling the phone's own cross-screen UI to the
            // foreground.
            args["mediaBridgeOnly"] = "1"
        }
        applyXiaomiMirrorRemoteArgs(to: &args)
        if let peerHost {
            args["peerHost"] = peerHost
        }
        addXiaomiMirrorLANProbeArgs(to: &args, peerHost: peerHost)
        addXiaomiMirrorCloudflareArgs(to: &args, sessionId: cloudflareMirrorSessionId)
        DiagnosticsLog.warn(
            "xiaomi.mac.screen_recovery_command_start command=\(command) route=\(xiaomiScreenRoute) " +
                "attempt=\(attempt) trigger=\(event.trigger) reason=\(event.reason) " +
                "peerHost=\(peerHost ?? "default") peerPort=\(peerPort) fakeRemote=true " +
                "action=source_only_keep_rtsp " +
                "mediaTransport=\(cloudflareMirrorSessionId == nil ? "direct" : "cloudflare") " +
                "cloudSessionId=\(cloudflareMirrorSessionId ?? "none")"
        )
        guard let requestId = sendMiLinkCommand(command: command, args: args) else {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像恢復指令未送出")
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_command_failed_before_send route=\(xiaomiScreenRoute) " +
                    "attempt=\(attempt) reason=\(event.reason)"
            )
            return
        }
        markXiaomiScreenSourceRecoveryStarted(
            requestId: requestId,
            sourceSessionID: event.sessionID,
            reason: event.reason,
            decodedFrames: event.decodedFrames
        )
        if !isPhoneScreenSessionActive {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像要求來源刷新")
        }
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_command_sent requestId=\(requestId) " +
                "command=\(command) attempt=\(attempt) action=source_only_keep_rtsp"
        )
    }

    private func waitForXiaomiMirrorRTSPListenerReady(timeoutSeconds: Double, context: String) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if xiaomiMirrorRTSPDiagnosticSource.isListenerReady() {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let ready = xiaomiMirrorRTSPDiagnosticSource.isListenerReady()
        if !ready {
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_listener_ready_timeout context=\(context) waitSeconds=\(timeoutSeconds)"
            )
        }
        return ready
    }

    private func sendXiaomiMirrorSessionRebuildCommand(
        event: XiaomiMirrorRTSPRecoveryEvent,
        attempt: Int,
        route xiaomiScreenRoute: String,
        peerHost: String?,
        peerPort: UInt16,
        cloudflareMirrorSessionId: String?,
        timeoutMs: Int,
        listenerReadyForLANProbe: Bool
    ) {
        guard !xiaomiScreenUserStopped else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=user_stopped_before_rebuild_send " +
                    "rtspSession=\(event.sessionID.uuidString) attempt=\(attempt)"
            )
            return
        }
        guard pendingXiaomiScreenFallback == nil else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=already_pending phase=rebuild_send " +
                    "rtspSession=\(event.sessionID.uuidString)"
            )
            return
        }
        let command = "xiaomi.mirror.startMainDisplay"
        // Cloud-bridge sessions: peerPort is the phone-local WFD source
        // port the bridge dials (7236), not the Mac-side listener — see the
        // source recovery command for the :7102 black-hole this caused.
        let effectivePeerPort: UInt16 = xiaomiMirrorMediaOnCloudBridge ? 7236 : peerPort
        var args: [String: String] = [
            "peerPort": String(effectivePeerPort),
            "recovery": "true",
            "sessionRecovery": "true",
            "recoveryAttempt": String(attempt),
            "recoveryReason": event.reason
        ]
        if xiaomiMirrorMediaOnCloudBridge {
            // Cloud-bridge session: keep the rebuild on the media-bridge
            // route so the Android bridge retargets to the new cloud
            // session instead of the native remote-device start hijacking
            // the command.
            args["mediaBridgeOnly"] = "1"
        }
        applyXiaomiMirrorRemoteArgs(to: &args)
        if let peerHost {
            args["peerHost"] = peerHost
        }
        addXiaomiMirrorLANProbeArgs(to: &args, peerHost: peerHost)
        addXiaomiMirrorCloudflareArgs(to: &args, sessionId: cloudflareMirrorSessionId)
        DiagnosticsLog.warn(
            "xiaomi.mac.screen_recovery_command_start command=\(command) route=\(xiaomiScreenRoute) " +
                "attempt=\(attempt) trigger=\(event.trigger) reason=\(event.reason) " +
                "peerHost=\(peerHost ?? "default") peerPort=\(peerPort) fakeRemote=true " +
                "action=session_rebuild timeoutMs=\(timeoutMs) listenerReady=\(listenerReadyForLANProbe) " +
                "mediaTransport=\(cloudflareMirrorSessionId == nil ? "direct" : "cloudflare") " +
                "cloudSessionId=\(cloudflareMirrorSessionId ?? "none")"
        )
        guard let requestId = sendMiLinkCommand(command: command, args: args) else {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像重建指令未送出")
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_command_failed_before_send route=\(xiaomiScreenRoute) " +
                    "attempt=\(attempt) reason=\(event.reason) action=session_rebuild"
            )
            return
        }
        markXiaomiScreenSessionRebuildStarted(
            requestId: requestId,
            sourceSessionID: event.sessionID,
            reason: event.reason
        )
        if let cloudflareMirrorSessionId {
            xiaomiMirrorRTSPDiagnosticSource.startCloudflareMirrorRTPReceiver(
                sessionId: cloudflareMirrorSessionId,
                lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds,
                reason: "screen_recovery_session_rebuild"
            )
        }
        armPendingXiaomiScreenCommand(
            requestId: requestId,
            command: command,
            route: xiaomiScreenRoute,
            timeoutMs: timeoutMs
        )
        xiaomiMiLinkCommandStatus = String(localized: "小米鏡像重建連線中")
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_command_sent requestId=\(requestId) " +
                "command=\(command) attempt=\(attempt) action=session_rebuild"
        )
    }

    private func handleXiaomiMirrorPeerStop(reason: String, sessionID: UUID, generation: UInt64) {
        guard xiaomiMirrorRTSPDiagnosticSource.shouldHonorPeerStop(generation: generation) else {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_peer_stop_ignored session=\(sessionID.uuidString) reason=\(reason) " +
                    "generation=\(generation) cause=stale_or_replaced_session"
            )
            return
        }
        stopXiaomiScreenRouteForUser(reason: reason)
        screenSession.hideWindowAndStop(sendRemoteStop: false)
        isPhoneScreenSessionActive = false
        isPhoneScreenViewerVisible = false
        DiagnosticsLog.info(
            "xiaomi.mac.screen_peer_stop session=\(sessionID.uuidString) reason=\(reason) recoverySuppressed=true"
        )
    }

    private func stopXiaomiScreenRouteForUser(reason: String) {
        xiaomiScreenUserStopped = true
        xiaomiScreenLastUserStopAt = Date()
        xiaomiScreenStartGeneration &+= 1
        xiaomiMirrorFlow.stop()
        if let castSessionId = xiaomiMirrorCastSessionId {
            xiaomiMirrorCastSessionId = nil
            if let session = lyraCastTrustSession, session.isChannelReady {
                session.sendScreenAction(.closeScreen(sessionId: castSessionId))
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_close_sent sessionId=\(castSessionId) reason=\(reason)"
                )
            }
        }
        xiaomiMirrorWFDClient?.stop(reason: reason)
        xiaomiMirrorWFDClient = nil
        if xiaomiMirrorMediaOnCloudBridge {
            // Cloud-bridge mirror media rides the Android cloud bridge;
            // tell it to stand down (the phone's source was just closed
            // above).
            stopXiaomiMirrorRelayCloudMedia(reason: reason)
        }
        pendingXiaomiScreenFallbackTask?.cancel()
        pendingXiaomiScreenFallbackTask = nil
        pendingXiaomiScreenFallback = nil
        xiaomiScreenRecoveryTask?.cancel()
        xiaomiScreenRecoveryTask = nil
        xiaomiScreenRecoveryAttempt = 0
        resetXiaomiScreenRecoveryState(reason: reason)
        activeXiaomiMirrorCloudflareSessionId = nil
        xiaomiMirrorTurnSession.stop(reason: reason)
        stopXiaomiMirrorRTSPDiagnosticSource(reason: reason)
        DiagnosticsLog.info(
            "xiaomi.mac.screen_stop_cleanup reason=\(reason) recoverySuppressed=true"
        )
    }

    private func shouldSuppressXiaomiScreenRecoveryForCooldown(
        event: XiaomiMirrorRTSPRecoveryEvent,
        phase: String
    ) -> Bool {
        let now = Date()
        let elapsed = now.timeIntervalSince(xiaomiScreenLastSessionRebuildAt)
        guard elapsed >= 0,
              elapsed < Self.xiaomiScreenSessionRebuildCooldownSeconds else {
            return false
        }
        // The session built by the last rebuild never delivered a single
        // packet (live 2026-08-10: the relay rebuild produced a dead
        // session and the 45s cooldown then suppressed every recovery,
        // leaving the screen frozen until the user intervened). A
        // zero-packet stall on a session OTHER than the rebuild's source
        // means the rebuild itself failed — allow one immediate retry per
        // rebuild instead of waiting out the cooldown.
        if event.datagramsReceived == 0,
           event.pushReceived == 0,
           event.sessionID != xiaomiScreenLastSessionRebuildSourceSessionID,
           !xiaomiScreenZeroPacketRecoveryBypassedForRebuild {
            xiaomiScreenZeroPacketRecoveryBypassedForRebuild = true
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_recovery_cooldown_bypassed reason=zero_packets_after_rebuild " +
                    "phase=\(phase) rtspSession=\(event.sessionID.uuidString) " +
                    "lastRebuildSession=\(xiaomiScreenLastSessionRebuildSourceSessionID?.uuidString ?? "none") " +
                    "lastRebuildRequestId=\(xiaomiScreenLastSessionRebuildRequestID ?? "none") " +
                    "trigger=\(event.trigger) stallReason=\(event.reason)"
            )
            return false
        }
        let remainingMs = Int((Self.xiaomiScreenSessionRebuildCooldownSeconds - elapsed) * 1_000)
        let reason = xiaomiScreenLastSessionRebuildSourceSessionID == event.sessionID ? "stale_session" : "cooldown"
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_suppressed reason=\(reason) phase=\(phase) " +
                "rtspSession=\(event.sessionID.uuidString) " +
                "lastRebuildSession=\(xiaomiScreenLastSessionRebuildSourceSessionID?.uuidString ?? "none") " +
                "lastRebuildRequestId=\(xiaomiScreenLastSessionRebuildRequestID ?? "none") " +
                "trigger=\(event.trigger) stallReason=\(event.reason) " +
                "cooldownRemainingMs=\(max(0, remainingMs))"
        )
        return true
    }

    private var xiaomiScreenZeroPacketRecoveryBypassedForRebuild = false

    private func markXiaomiScreenSessionRebuildStarted(
        requestId: String,
        sourceSessionID: UUID,
        reason: String
    ) {
        xiaomiScreenLastSessionRebuildAt = Date()
        xiaomiScreenLastSessionRebuildSourceSessionID = sourceSessionID
        xiaomiScreenLastSessionRebuildRequestID = requestId
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_rebuild_cooldown_started requestId=\(requestId) " +
                "sourceSession=\(sourceSessionID.uuidString) reason=\(reason) " +
                "cooldownMs=\(Int(Self.xiaomiScreenSessionRebuildCooldownSeconds * 1_000))"
        )
    }

    private func resetXiaomiScreenRecoveryState(reason: String) {
        xiaomiScreenLastSessionRebuildAt = .distantPast
        xiaomiScreenLastSessionRebuildSourceSessionID = nil
        xiaomiScreenLastSessionRebuildRequestID = nil
        xiaomiScreenZeroPacketRecoveryBypassedForRebuild = false
        xiaomiScreenLastSourceRecoveryAt = .distantPast
        xiaomiScreenLastSourceRecoverySessionID = nil
        xiaomiScreenLastSourceRecoveryRequestID = nil
        xiaomiScreenLastSourceRecoveryDecodedFrames = nil
        xiaomiScreenIneffectiveSourceRecoveryStreak = 0
        xiaomiScreenLastIneffectiveRecoveryEvaluationAt = .distantPast
        xiaomiMirrorActiveMediaTransport = nil
        xiaomiMirrorLanDirectFailureStreak = 0
        xiaomiMirrorLanDirectPenaltyUntil = .distantPast
        DiagnosticsLog.info("xiaomi.mac.screen_recovery_state_reset reason=\(reason)")
    }

    private static func xiaomiScreenSourceRecoveryCooldown(forDecodedFrames decodedFrames: UInt64?) -> TimeInterval {
        guard let decodedFrames, decodedFrames >= xiaomiScreenStartupDecodedFrameThreshold else {
            return xiaomiScreenSourceRecoveryStartupCooldownSeconds
        }
        return xiaomiScreenSourceRecoveryCooldownSeconds
    }

    private func shouldSuppressXiaomiScreenSourceRecoveryForCooldown(
        event: XiaomiMirrorRTSPRecoveryEvent,
        phase: String
    ) -> Bool {
        if Self.isXiaomiScreenFrameStall(event.reason),
           xiaomiScreenLastSourceRecoverySessionID == event.sessionID,
           let lastDecodedFrames = xiaomiScreenLastSourceRecoveryDecodedFrames,
           event.decodedFrames < lastDecodedFrames {
            xiaomiScreenLastSourceRecoveryDecodedFrames = nil
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_source_counter_reset phase=\(phase) " +
                    "rtspSession=\(event.sessionID.uuidString) " +
                    "lastSourceRequestId=\(xiaomiScreenLastSourceRecoveryRequestID ?? "none") " +
                    "trigger=\(event.trigger) stallReason=\(event.reason) " +
                    "decodedFrames=\(event.decodedFrames) lastSourceDecodedFrames=\(lastDecodedFrames)"
            )
        } else if Self.isXiaomiScreenFrameStall(event.reason),
                  xiaomiScreenLastSourceRecoverySessionID == event.sessionID,
                  let lastDecodedFrames = xiaomiScreenLastSourceRecoveryDecodedFrames,
                  event.decodedFrames == lastDecodedFrames {
            DiagnosticsLog.info(
                "xiaomi.mac.screen_recovery_suppressed reason=source_recovery_no_decode_progress " +
                    "phase=\(phase) rtspSession=\(event.sessionID.uuidString) " +
                    "lastSourceRequestId=\(xiaomiScreenLastSourceRecoveryRequestID ?? "none") " +
                    "trigger=\(event.trigger) stallReason=\(event.reason) " +
                    "decodedFrames=\(event.decodedFrames) lastSourceDecodedFrames=\(lastDecodedFrames)"
            )
            return true
        }
        let now = Date()
        let cooldownSeconds = Self.xiaomiScreenSourceRecoveryCooldown(forDecodedFrames: event.decodedFrames)
        let elapsed = now.timeIntervalSince(xiaomiScreenLastSourceRecoveryAt)
        guard elapsed >= 0,
              elapsed < cooldownSeconds else {
            return false
        }
        let remainingMs = Int((cooldownSeconds - elapsed) * 1_000)
        let reason = xiaomiScreenLastSourceRecoverySessionID == event.sessionID ? "source_cooldown_same_session" : "source_cooldown"
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_suppressed reason=\(reason) phase=\(phase) " +
                "rtspSession=\(event.sessionID.uuidString) " +
                "lastSourceSession=\(xiaomiScreenLastSourceRecoverySessionID?.uuidString ?? "none") " +
                "lastSourceRequestId=\(xiaomiScreenLastSourceRecoveryRequestID ?? "none") " +
                "trigger=\(event.trigger) stallReason=\(event.reason) " +
                "cooldownRemainingMs=\(max(0, remainingMs))"
        )
        return true
    }

    private func markXiaomiScreenSourceRecoveryStarted(
        requestId: String,
        sourceSessionID: UUID,
        reason: String,
        decodedFrames: UInt64
    ) {
        xiaomiScreenLastSourceRecoveryAt = Date()
        xiaomiScreenLastSourceRecoverySessionID = sourceSessionID
        xiaomiScreenLastSourceRecoveryRequestID = requestId
        xiaomiScreenLastSourceRecoveryDecodedFrames = decodedFrames
        DiagnosticsLog.info(
            "xiaomi.mac.screen_recovery_source_cooldown_started requestId=\(requestId) " +
                "sourceSession=\(sourceSessionID.uuidString) reason=\(reason) " +
                "decodedFrames=\(decodedFrames) " +
                "cooldownMs=\(Int(Self.xiaomiScreenSourceRecoveryCooldown(forDecodedFrames: decodedFrames) * 1_000))"
        )
    }

    private static func shouldRebuildXiaomiScreenSession(
        event: XiaomiMirrorRTSPRecoveryEvent,
        attempt: Int
    ) -> Bool {
        // The source paused its video elementary stream (static/dimmed screen
        // or a suspended encoder): media packets keep flowing but no video PES
        // arrives. Rebuilding the session cannot fix that and only churns the
        // RTSP listener/KCP state, so stick to source-recovery IDR kicks.
        if event.reason == "video_es_absent" {
            return false
        }
        if event.reason == "rtsp_keepalive_missed" {
            return true
        }
        if event.reason == "no_packets_beyond_6s" {
            let mediaGate = event.decodedFrames < Self.xiaomiScreenStartupDecodedFrameThreshold
                ? Self.xiaomiScreenSessionRebuildStartupNoPacketSeconds
                : Self.xiaomiScreenSessionRebuildAfterNoPacketSeconds
            return attempt > xiaomiScreenSourceRecoveryMaxAttempts &&
                event.elapsedMediaSeconds >= mediaGate
        }
        if Self.isXiaomiScreenFrameStall(event.reason) {
            return shouldEscalateXiaomiScreenFrameStallToSessionRebuild(event)
        }
        if attempt > xiaomiScreenSourceRecoveryMaxAttempts {
            return true
        }
        if let elapsedFrameSeconds = event.elapsedFrameSeconds,
           elapsedFrameSeconds >= xiaomiScreenSessionRebuildAfterNoFrameSeconds {
            return true
        }
        return false
    }

    private static func isXiaomiScreenFrameStall(_ reason: String) -> Bool {
        reason == "video_es_absent" ||
            reason == "decoded_frame_stalled_beyond_threshold" ||
            reason.hasPrefix("decoded_frame_stalled")
    }

    private static func shouldEscalateXiaomiScreenFrameStallToSessionRebuild(
        _ event: XiaomiMirrorRTSPRecoveryEvent
    ) -> Bool {
        guard let elapsedFrameSeconds = event.elapsedFrameSeconds else {
            return false
        }
        return elapsedFrameSeconds >= xiaomiScreenSessionRebuildAfterNoFrameSeconds
    }

    private func startXiaomiMirrorRTSPDiagnosticSourceOnLaunchIfNeeded() {
        guard Self.allowXiaomiScreenPrimaryRoute, EdgeLinkInstance.xiaomiIntegrationsEnabled else {
            return
        }
        startXiaomiMirrorRTSPDiagnosticSourceIfNeeded(
            peerHost: Self.xiaomiMirrorAdvertisedHost(),
            reason: "runtime_launch"
        )
    }

    private func freshTurnCredential() -> TurnCredentialSnapshot? {
        guard let latestTurnCredential, latestTurnCredential.isFresh() else {
            return nil
        }
        screenSession.setIceServerConfigs(latestTurnCredential.iceServers)
        return latestTurnCredential
    }

    @discardableResult
    private func ensureTurnCredentials(reason: String) async -> TurnCredentialSnapshot? {
        if let credential = freshTurnCredential() {
            DiagnosticsLog.info("turn.mac.credentials_reuse reason=\(reason) \(credential.diagnosticSummary)")
            return credential
        }
        guard let identity = localIdentity else {
            DiagnosticsLog.warn("turn.mac.credentials_ignored reason=\(reason) no_identity")
            return nil
        }
        let connectionGeneration = currentConnectionGeneration
        let hostId = identity.deviceId

        if let turnCredentialTask {
            DiagnosticsLog.info("turn.mac.credentials_join_inflight reason=\(reason) hostId=\(hostId)")
            let credential = await turnCredentialTask.value
            if let credential, currentConnectionGeneration == connectionGeneration {
                latestTurnCredential = credential
                screenSession.setIceServerConfigs(credential.iceServers)
            }
            return credential
        }

        DiagnosticsLog.info("turn.mac.credentials_fetch_start reason=\(reason) hostId=\(hostId)")
        let client = turnCredentialClient
        let task = Task { () -> TurnCredentialSnapshot? in
            do {
                return try await client.fetch(hostId: hostId, identity: identity)
            } catch {
                DiagnosticsLog.error("turn.mac.credentials_fetch_failed reason=\(reason) hostId=\(hostId)", error)
                return nil
            }
        }
        turnCredentialTask = task
        let credential = await task.value
        turnCredentialTask = nil

        guard currentConnectionGeneration == connectionGeneration else {
            DiagnosticsLog.warn("turn.mac.credentials_discarded_stale reason=\(reason) hostId=\(hostId)")
            return nil
        }
        guard let credential else {
            screenSession.setIceServerConfigs([])
            return nil
        }
        latestTurnCredential = credential
        screenSession.setIceServerConfigs(credential.iceServers)
        DiagnosticsLog.info("turn.mac.credentials_ready reason=\(reason) hostId=\(hostId) \(credential.diagnosticSummary)")
        return credential
    }

    @discardableResult
    private func sendMiLinkCommand(
        command: String,
        args: [String: String] = [:],
        updatesStatus: Bool = true
    ) -> String? {
        guard let session = currentSession, isConnected else {
            if updatesStatus {
                xiaomiMiLinkCommandStatus = String(localized: "小米服務目前未連線")
            }
            DiagnosticsLog.warn("xiaomi.mac.command_ignored command=\(command) not_connected")
            return nil
        }

        let requestId = UUID().uuidString
        let body = MiLinkCommandBody(
            requestId: requestId,
            command: command,
            args: args,
            ts: Int64(Date().timeIntervalSince1970)
        )
        if updatesStatus {
            xiaomiMiLinkCommandStatus = String(localized: "小米服務執行中")
        }
        Task { @MainActor [weak self] in
            await self?.sendMiLinkCommandBody(body, session: session)
        }
        return requestId
    }

    @discardableResult
    private func sendXiaomiMirrorKeyboardEvent(_ event: NSEvent, isDown: Bool) -> Bool {
        // Official route: ProtoKeyboard on the cast channel, exactly like the
        // official Mac client (wire type 4). Only special keys arrive here
        // (DEL/ENTER/arrows/modifiers); printable text is committed through
        // the macOS text input system and sent via
        // sendXiaomiMirrorKeyboardText — verified against the official
        // client on 2026-08-02: letters as key_event get swallowed whenever
        // the phone's IME window is suppressed, text goes through commitText.
        guard let session = lyraCastTrustSession, session.isChannelReady,
              let sessionId = xiaomiMirrorCastSessionId else {
            DiagnosticsLog.warn(
                "xiaomi.mac.keyboard_ignored reason=no_cast_channel macKeyCode=\(event.keyCode) down=\(isDown)"
            )
            return false
        }
        guard let androidKeyCode = Self.androidKeyCode(forMacKeyCode: event.keyCode, characters: event.charactersIgnoringModifiers) else {
            DiagnosticsLog.warn(
                "xiaomi.mac.keyboard_ignored reason=unmapped macKeyCode=\(event.keyCode) down=\(isDown)"
            )
            return false
        }
        let meta = Self.androidMetaState(
            from: event.modifierFlags,
            macKeyCode: event.keyCode,
            isDown: isDown
        )
        session.sendKeyboard(.key(
            sessionId: sessionId,
            androidKeyCode: UInt32(androidKeyCode),
            metaInfo: UInt32(clamping: meta),
            down: isDown
        ))
        DiagnosticsLog.info(
            "xiaomi.mac.keyboard_sent macKeyCode=\(event.keyCode) androidKeyCode=\(androidKeyCode) " +
                "down=\(isDown) modifiers=\(meta)"
        )
        return true
    }

    @discardableResult
    private func sendXiaomiMirrorKeyboardText(_ text: String) -> Bool {
        guard let session = lyraCastTrustSession, session.isChannelReady,
              let sessionId = xiaomiMirrorCastSessionId else {
            return false
        }
        session.sendKeyboard(.committedText(sessionId: sessionId, text: text))
        DiagnosticsLog.info("xiaomi.mac.keyboard_text len=\(text.count)")
        return true
    }

    @discardableResult
    private func sendXiaomiMirrorPointer(_ body: CtrlPointerBody) -> Bool {
        // Official route: ProtoMouse on the cast channel (wire type 3). The
        // phone injects these natively as deviceId=-100 MotionEvents, which
        // is also what maintains mSynergyStatus=1 (IME suppressed) — hover
        // moves included, exactly like the official Mac client.
        guard let session = lyraCastTrustSession, session.isChannelReady,
              let sessionId = xiaomiMirrorCastSessionId else {
            DiagnosticsLog.warn(
                "xiaomi.mac.pointer_ignored reason=no_cast_channel action=\(body.action) x=\(body.x) y=\(body.y)"
            )
            return false
        }
        var messages: [LyraCastMouse] = []
        switch body.action {
        case "down":
            // A real press must first close any held wheel drag, otherwise
            // its pending moves/up would corrupt this gesture.
            if let wheelPosition = xiaomiMirrorWheelDragPosition {
                xiaomiMirrorWheelDragEndWorkItem?.cancel()
                xiaomiMirrorWheelDragEndWorkItem = nil
                for step in xiaomiMirrorWheelDragPendingSteps { step.cancel() }
                xiaomiMirrorWheelDragPendingSteps.removeAll()
                var wheelUp = xiaomiMirrorMouseMessage(
                    sessionId: sessionId,
                    body: CtrlPointerBody(x: wheelPosition.x, y: wheelPosition.y, action: "up", wheelDy: nil)
                )
                wheelUp.action = .leftUp
                messages.append(wheelUp)
                xiaomiMirrorWheelDragPosition = nil
                xiaomiMirrorWheelDragBusyUntil = nil
            }
            xiaomiMirrorPointerLeftHeld = true
            var message = xiaomiMirrorMouseMessage(sessionId: sessionId, body: body)
            message.action = .leftDown
            messages.append(message)
        case "up":
            xiaomiMirrorPointerLeftHeld = false
            var message = xiaomiMirrorMouseMessage(sessionId: sessionId, body: body)
            message.action = .leftUp
            messages.append(message)
        case "move":
            var message = xiaomiMirrorMouseMessage(sessionId: sessionId, body: body)
            message.action = .move
            messages.append(message)
        case "rightUp":
            xiaomiMirrorPointerRightHeld = true
            var down = xiaomiMirrorMouseMessage(sessionId: sessionId, body: body)
            down.action = .rightDown
            xiaomiMirrorPointerRightHeld = false
            var up = xiaomiMirrorMouseMessage(sessionId: sessionId, body: body)
            up.action = .rightUp
            messages.append(down)
            messages.append(up)
        case "wheel":
            guard let wheelDy = body.wheelDy, wheelDy != 0 else { return true }
            // The phone drops ProtoMouse wheel actions, so scroll rides the
            // cast channel as a synthetic drag. While wheel flushes keep
            // arriving (~50 ms coalescing) the touch stays held and moves
            // stream in — discrete down/up per flush made scrolling
            // stair-step. The touch lifts shortly after flushes stop. Steps
            // stay paced and serialized: back-to-back or overlapping
            // gestures read as taps on the phone.
            let signedDistance = MirrorPointerRouting.wheelDragSignedDistance(wheelDy: wheelDy)
            guard signedDistance != 0 else { return true }
            let now = DispatchTime.now()
            var cursor = max(now, xiaomiMirrorWheelDragBusyUntil ?? now)

            func stageWheelStep(action: LyraCastMouse.Action, x: Int, y: Int) {
                var message = xiaomiMirrorMouseMessage(
                    sessionId: sessionId,
                    body: CtrlPointerBody(x: x, y: y, action: "wheelStep", wheelDy: nil)
                )
                message.action = action
                if action != .leftUp {
                    message.state |= LyraCastMouse.stateLeftHold
                }
                if cursor <= now {
                    session.sendMouse(message)
                } else {
                    let deadline = cursor
                    let workItem = DispatchWorkItem {
                        session.sendMouse(message)
                    }
                    xiaomiMirrorWheelDragPendingSteps.append(workItem)
                    DispatchQueue.main.asyncAfter(deadline: deadline, execute: workItem)
                }
                cursor = cursor + Self.wheelDragStepIntervalSeconds
            }

            let dragX = xiaomiMirrorWheelDragPosition?.x ?? body.x
            let fromY = xiaomiMirrorWheelDragPosition?.y ?? body.y
            if xiaomiMirrorWheelDragPosition == nil {
                stageWheelStep(action: .leftDown, x: dragX, y: fromY)
            }
            let toY = max(0, fromY + signedDistance)
            for step in MirrorPointerRouting.wheelDragMoveSteps(x: dragX, fromY: fromY, toY: toY) {
                stageWheelStep(action: .move, x: step.x, y: step.y)
            }
            xiaomiMirrorWheelDragPosition = (x: dragX, y: toY)
            xiaomiMirrorWheelDragBusyUntil = cursor

            // Lift the touch shortly after the last flush; the next flush
            // replaces this work item and the drag continues instead.
            xiaomiMirrorWheelDragEndWorkItem?.cancel()
            let endPosition = xiaomiMirrorWheelDragPosition
            let endWorkItem = DispatchWorkItem { [weak self] in
                guard let self, let endPosition else { return }
                var up = self.xiaomiMirrorMouseMessage(
                    sessionId: sessionId,
                    body: CtrlPointerBody(x: endPosition.x, y: endPosition.y, action: "up", wheelDy: nil)
                )
                up.action = .leftUp
                session.sendMouse(up)
                self.xiaomiMirrorWheelDragPosition = nil
                self.xiaomiMirrorWheelDragBusyUntil = nil
                self.xiaomiMirrorWheelDragPendingSteps.removeAll()
                self.xiaomiMirrorWheelDragEndWorkItem = nil
            }
            xiaomiMirrorWheelDragEndWorkItem = endWorkItem
            DispatchQueue.main.asyncAfter(
                deadline: cursor + Self.wheelDragEndDelaySeconds,
                execute: endWorkItem
            )
        default:
            DiagnosticsLog.warn("xiaomi.mac.pointer_ignored reason=unknown_action action=\(body.action)")
            return false
        }
        for message in messages {
            session.sendMouse(message)
        }
        DiagnosticsLog.info(
            "xiaomi.mac.pointer_sent action=\(body.action) x=\(body.x) y=\(body.y) wheelDy=\(body.wheelDy ?? 0)"
        )
        return true
    }

    private var xiaomiMirrorPointerLeftHeld = false
    private var xiaomiMirrorWheelDragPosition: (x: Int, y: Int)?
    private var xiaomiMirrorWheelDragBusyUntil: DispatchTime?
    private var xiaomiMirrorWheelDragPendingSteps: [DispatchWorkItem] = []
    private var xiaomiMirrorWheelDragEndWorkItem: DispatchWorkItem?
    private var xiaomiMirrorPointerRightHeld = false

    private func xiaomiMirrorMouseMessage(sessionId: UInt64, body: CtrlPointerBody) -> LyraCastMouse {
        var message = LyraCastMouse()
        message.sessionId = sessionId
        message.screenId = 0
        message.x = Int32(clamping: body.x)
        message.y = Int32(clamping: body.y)
        var state: UInt32 = 0
        if xiaomiMirrorPointerLeftHeld { state |= LyraCastMouse.stateLeftHold }
        if xiaomiMirrorPointerRightHeld { state |= LyraCastMouse.stateRightHold }
        message.state = state
        return message
    }

    @discardableResult
    private func sendXiaomiMirrorGlobal(_ action: String) -> Bool {
        // Official route: ProtoCommand on the cast channel (wire type 9),
        // exactly like the official Mac client — the phone maps it to
        // Android keyCode 3/4/82 and injects it like any other key event.
        // Recents has no ProtoCommand enum value, so it goes through the
        // official keyboard path as Android KEYCODE_APP_SWITCH (the official
        // client also sends non-home/back/menu keys as ProtoKeyboard).
        guard let session = lyraCastTrustSession, session.isChannelReady,
              let sessionId = xiaomiMirrorCastSessionId else {
            DiagnosticsLog.warn("xiaomi.mac.global_ignored action=\(action) reason=no_cast_channel")
            return false
        }
        switch action {
        case "home", "back":
            let commandType: LyraCastCommand.CommandType = action == "home" ? .home : .back
            for message in LyraCastCommand.tap(commandType) {
                session.sendCommand(message)
            }
        case "recents":
            for isDown in [true, false] {
                session.sendKeyboard(.key(
                    sessionId: sessionId,
                    androidKeyCode: 187,
                    metaInfo: 0,
                    down: isDown
                ))
            }
        default:
            DiagnosticsLog.warn("xiaomi.mac.global_ignored action=\(action) reason=unsupported")
            return false
        }
        DiagnosticsLog.info("xiaomi.mac.global_sent action=\(action)")
        return true
    }

    private static func androidMetaState(
        from flags: NSEvent.ModifierFlags,
        macKeyCode: UInt16,
        isDown: Bool
    ) -> Int {
        let normalized = flags.intersection(.deviceIndependentFlagsMask)
        var meta = 0
        if normalized.contains(.shift) {
            meta |= androidMetaShiftLeft
        }
        if normalized.contains(.option) {
            meta |= androidMetaAltLeft
        }
        if normalized.contains(.control) {
            meta |= androidMetaCtrlLeft
        }
        if normalized.contains(.command) {
            meta |= androidMetaWinLeft
        }

        switch macKeyCode {
        case 60:
            meta = (meta & ~androidMetaShiftLeft) | (isDown ? androidMetaShiftRight : 0)
        case 61:
            meta = (meta & ~androidMetaAltLeft) | (isDown ? androidMetaAltRight : 0)
        case 62:
            meta = (meta & ~androidMetaCtrlLeft) | (isDown ? androidMetaCtrlRight : 0)
        case 54:
            meta = (meta & ~androidMetaWinLeft) | (isDown ? androidMetaWinRight : 0)
        default:
            break
        }
        return meta
    }

    private static func androidKeyCode(forMacKeyCode keyCode: UInt16, characters: String?) -> Int? {
        switch keyCode {
        case 0: return 29
        case 1: return 47
        case 2: return 32
        case 3: return 34
        case 4: return 36
        case 5: return 35
        case 6: return 54
        case 7: return 52
        case 8: return 31
        case 9: return 50
        case 11: return 30
        case 12: return 45
        case 13: return 51
        case 14: return 33
        case 15: return 46
        case 16: return 53
        case 17: return 48
        case 18: return 8
        case 19: return 9
        case 20: return 10
        case 21: return 11
        case 22: return 13
        case 23: return 12
        case 24: return 70
        case 25: return 16
        case 26: return 14
        case 27: return 69
        case 28: return 15
        case 29: return 7
        case 30: return 72
        case 31: return 43
        case 32: return 49
        case 33: return 71
        case 34: return 37
        case 35: return 44
        case 36, 76: return 66
        case 37: return 40
        case 38: return 38
        case 39: return 75
        case 40: return 39
        case 41: return 74
        case 42: return 73
        case 43: return 55
        case 44: return 76
        case 45: return 42
        case 46: return 41
        case 47: return 56
        case 48: return 61
        case 49: return 62
        case 50: return 68
        case 51: return 67
        case 53: return 111
        case 54: return 118
        case 55: return 117
        case 56: return 59
        case 57: return 115
        case 58: return 57
        case 59: return 113
        case 60: return 60
        case 61: return 58
        case 62: return 114
        case 96: return 135
        case 97: return 136
        case 98: return 137
        case 99: return 133
        case 100: return 138
        case 101: return 139
        case 103: return 141
        case 109: return 140
        case 111: return 142
        case 114: return 124
        case 115: return 122
        case 116: return 92
        case 117: return 112
        case 118: return 134
        case 119: return 123
        case 120: return 132
        case 121: return 93
        case 122: return 131
        case 123: return 21
        case 124: return 22
        case 125: return 20
        case 126: return 19
        default:
            return androidKeyCode(forCharacter: characters)
        }
    }

    private static func androidKeyCode(forCharacter characters: String?) -> Int? {
        guard let normalized = characters?.lowercased(), normalized.unicodeScalars.count == 1,
              let scalar = normalized.unicodeScalars.first else {
            return nil
        }
        let value = scalar.value
        if value >= 97 && value <= 122 {
            return Int(value - 97) + 29
        }
        if value >= 49 && value <= 57 {
            return Int(value - 49) + 8
        }
        if value == 48 {
            return 7
        }
        switch scalar {
        case " ": return 62
        case "\t": return 61
        case "\r", "\n": return 66
        case "\u{7F}": return 67
        case "`": return 68
        case "-": return 69
        case "=": return 70
        case "[": return 71
        case "]": return 72
        case "\\": return 73
        case ";": return 74
        case "'": return 75
        case "/": return 76
        case ",": return 55
        case ".": return 56
        default:
            return nil
        }
    }

    private func sendMiLinkCommandBody(_ body: MiLinkCommandBody, session: SecureSessionHost) async {
        do {
            let data = try encoder.encode(Envelope(t: EnvelopeType.miLinkCommand, b: body))
            try await session.sendPlaintext(data)
            DiagnosticsLog.info(
                "xiaomi.mac.command_sent requestId=\(body.requestId) command=\(body.command) args=\(body.args)"
            )
        } catch {
            if pendingXiaomiScreenFallback?.requestId == body.requestId {
                pendingXiaomiScreenFallback = nil
                pendingXiaomiScreenFallbackTask?.cancel()
                pendingXiaomiScreenFallbackTask = nil
                DiagnosticsLog.warn(
                    "xiaomi.mac.screen_no_fallback requestId=\(body.requestId) " +
                        "command=\(body.command) reason=send_failed"
                )
            }
            xiaomiMiLinkCommandStatus = String(localized: "小米服務送出失敗")
            DiagnosticsLog.error("xiaomi.mac.command_send_failed requestId=\(body.requestId) command=\(body.command)", error)
        }
    }

    @discardableResult
    private func sendPhoneAction(action: String, number: String? = nil, skipDial: Bool = false, quietOnSuccess: Bool = false) -> String? {
        guard let session = currentSession, isConnected else {
            phoneCallStatus = String(localized: "暫時無法使用通話功能")
            DiagnosticsLog.warn("phone.mac.action_ignored action=\(action) not_connected")
            return nil
        }

        let requestId = UUID().uuidString
        if quietOnSuccess {
            quietPhoneActionRequestIds.insert(requestId)
        } else {
            phoneCallStatus = Self.localizedPhoneActionInProgress(action)
        }
        if action == "dial" || action == "answer" {
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                let endpoint = await self.preparePhoneRelayEndpoint(action: action)
                let body = PhoneActionBody(
                    requestId: requestId,
                    action: action,
                    number: number,
                    relayHost: endpoint.host,
                    relayPort: endpoint.port,
                    relaySessionId: endpoint.sessionId,
                    relayControlPort: endpoint.controlPort,
                    lanHost: endpoint.lanHost,
                    lanPort: endpoint.lanPort,
                    lanProbePort: endpoint.lanProbePort,
                    skipDial: skipDial ? true : nil,
                    // The bridge-dialed call must carry the official relay
                    // dial extras (handleRelayDialRequest's
                    // OUTGOING_CALL_EXTRAS shape) or the phone treats it as
                    // a local call: EARPIECE route + live local mic/speaker
                    // while our MirrorCall media runs in parallel (live
                    // 2026-09-05 19:04, "兩邊都出聲").
                    peerDeviceId: action == "dial" ? LyraRelayCallDialer.currentDeviceIdHex() : nil
                )
                self.pendingPhoneActions[requestId] = body
                await self.sendPhoneActionBody(body, session: session)
            }
            return requestId
        }

        let body = PhoneActionBody(
            requestId: requestId,
            action: action,
            number: number,
            relayHost: nil,
            relayPort: nil
        )
        pendingPhoneActions[requestId] = body
        if action == "hangup" {
            stopPhoneCallRelayAudio(reason: "phone_action_hangup")
        }

        Task { @MainActor [weak self] in
            await self?.sendPhoneActionBody(body, session: session)
        }
        return requestId
    }

    private func preparePhoneRelayEndpoint(action: String) async -> PhoneRelayEndpoint {
        let sessionId = UUID().uuidString
        activePhoneRelaySessionId = sessionId
        phoneRelaySourceSequence = 0
        phoneRelaySourceSendFailed = false
        callRelayCloudflareBridge.start(sessionId: sessionId)
        if EdgeLinkInstance.xiaomiIntegrationsEnabled, !peerUsesGenericCallAudio {
            phoneRelayAudioController.echoCancellationEnabled = phoneRelayEchoCancellationEnabled
            phoneRelayAudioController.startDownlink()
            startPhoneRelaySession(reason: "phone_action_\(action)")
        }
        let lanCandidateReady = await waitForPhoneRelayLANCandidateReady()
        let lanHost = lanCandidateReady
            ? Self.phoneRelayAdvertisedHost()
            : nil
        DiagnosticsLog.info(
            "phone.mac.relay_endpoint action=\(action) mode=secure_channel " +
                "phoneLocal=127.0.0.1:\(Self.phoneRelayProbePort) sessionId=\(sessionId) " +
                "lanCandidate=\(lanHost ?? "none"):\(Self.phoneRelayProbePort) " +
                "lanProbePort=\(lanHost == nil ? 0 : Int(LANTransport.reachabilityProbePort)) " +
                "aec=\(phoneRelayEchoCancellationEnabled)"
        )
        return PhoneRelayEndpoint(
            host: "127.0.0.1",
            port: Int(Self.phoneRelayProbePort),
            sessionId: sessionId,
            lanHost: lanHost,
            lanPort: lanHost == nil ? nil : Int(Self.phoneRelayProbePort),
            lanProbePort: lanHost == nil ? nil : Int(LANTransport.reachabilityProbePort)
        )
    }

    private func startPhoneRelaySession(reason: String) {
        guard !phoneRelaySessionRunning else {
            return
        }
        guard !phoneRelayProbeRunning else {
            DiagnosticsLog.warn(
                "phonerelay.mac.session_start_skipped reason=\(reason) probe_running=true port=\(Self.phoneRelayProbePort)"
            )
            return
        }
        // The mirror RTSP diagnostic source holds TCP 7102 from app launch
        // (xiaomiMirrorRTSPDiagnosticEnabled defaults to true), so every call
        // used to fail its listener bind with "Address already in use" and
        // the LAN-direct media path was structurally dead (live 2026-09-02).
        // The call takes the port; the mirror listener restarts on the next
        // mirror action once the call ends.
        if xiaomiMirrorRTSPDiagnosticSource.isListenerReady() {
            stopXiaomiMirrorRTSPDiagnosticSource(reason: "phone_relay_session")
            DiagnosticsLog.info(
                "phonerelay.mac.diagnostic_source_stopped reason=\(reason) port=\(Self.xiaomiMirrorRTSPDiagnosticPort)"
            )
        }
        do {
            try phoneRelaySession.start(port: Self.phoneRelayProbePort)
            phoneRelaySessionRunning = true
            DiagnosticsLog.info("phonerelay.mac.session_started reason=\(reason) port=\(Self.phoneRelayProbePort)")
        } catch {
            phoneRelaySessionRunning = false
            DiagnosticsLog.error("phonerelay.mac.session_start_failed reason=\(reason)", error)
        }
    }

    private func stopPhoneRelaySession(reason: String) {
        guard phoneRelaySessionRunning else {
            return
        }
        phoneRelaySessionRunning = false
        phoneRelaySession.stop(reason: reason)
        DiagnosticsLog.info("phonerelay.mac.session_stopped reason=\(reason)")
    }

    // Mac mic → phone for an ongoing relay call: the mirror-call relay
    // session's relay-media producer (LyraMirrorCallAudioSource speaking
    // the phone sink's AESPART ff02 LPCM dialect) hands packets here, and
    // they ride the phone.relay.media envelope chain to the Android
    // bridge's phone-local sink server (enqueueSourceRTP there buffers
    // until the sink's RTSP PLAY). On the LAN route the uplink instead
    // flows direct from the audio source's own RTSP listener and never
    // passes through here.
    private func routePhoneRelayUplinkPacket(_ packet: Data) {
        Task {
            await sendPhoneRelaySourcePacket(packet)
        }
    }

    private func waitForPhoneRelayLANCandidateReady() async -> Bool {
        for attempt in 0...12 {
            let listenerReady = phoneRelaySessionRunning
                ? phoneRelaySession.isTCPListenerReady()
                : (phoneRelayProbeRunning && phoneRelayProbe.isTCPListenerReady())
            if listenerReady, lanTransport.isReachabilityProbeReady {
                return true
            }
            guard attempt < 12, !Task.isCancelled else {
                return false
            }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                return false
            }
        }
        return false
    }

    private func sendPhoneActionBody(_ body: PhoneActionBody, session: SecureSessionHost) async {
        do {
            let data = try encoder.encode(Envelope(t: EnvelopeType.phoneAction, b: body))
            try await session.sendPlaintext(data)
            DiagnosticsLog.info(
                "phone.mac.action_requested requestId=\(body.requestId) action=\(body.action) " +
                    "numberFp=\(body.number.map(Self.fingerprint) ?? "none") " +
                    "relay=\(body.relayHost ?? "none"):\(body.relayPort.map(String.init) ?? "none")"
            )
        } catch {
            pendingPhoneActions.removeValue(forKey: body.requestId)
            quietPhoneActionRequestIds.remove(body.requestId)
            if finishHandoffRequest(body.requestId, success: false) { return }
            if body.action == "dial" || body.action == "answer" {
                stopPhoneCallRelayAudio(reason: "phone_action_send_failed_\(body.action)")
            }
            phoneCallStatus = Self.localizedPhoneActionFailed(body.action)
            DiagnosticsLog.error("phone.mac.action_request_failed requestId=\(body.requestId) action=\(body.action)", error)
        }
    }

    private func handlePhoneRelayStartRequest(_ request: PhoneRelayStartRequestBody) {
        guard let session = currentSession, isConnected else {
            DiagnosticsLog.warn("phone.mac.relay_start_ignored requestId=\(request.requestId) reason=\(request.reason) not_connected")
            return
        }

        phoneCallStatus = String(localized: "正在將通話轉至 Mac")
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let endpoint = await self.preparePhoneRelayEndpoint(action: "phone_relay_start")
            let success = endpoint.host != nil
            let body = PhoneRelayEndpointBody(
                requestId: request.requestId,
                relayHost: endpoint.host,
                relayPort: endpoint.port,
                relaySessionId: endpoint.sessionId,
                relayControlPort: endpoint.controlPort,
                lanHost: endpoint.lanHost,
                lanPort: endpoint.lanPort,
                lanProbePort: endpoint.lanProbePort,
                success: success,
                error: success ? nil : "relay_endpoint_unavailable",
                ts: Int64(Date().timeIntervalSince1970)
            )
            if success {
                self.isPhoneCallActive = true
                self.phoneCallStatus = String(localized: "通話已轉至 Mac")
            } else {
                self.stopPhoneCallRelayAudio(reason: "phone_relay_endpoint_unavailable")
                self.phoneCallStatus = String(localized: "無法將通話轉至 Mac")
            }
            await self.sendPhoneRelayEndpoint(body, session: session)
        }
    }

    private func sendPhoneRelayEndpoint(_ body: PhoneRelayEndpointBody, session: SecureSessionHost) async {
        do {
            let data = try encoder.encode(Envelope(t: EnvelopeType.phoneRelayEndpoint, b: body))
            try await session.sendPlaintext(data)
            DiagnosticsLog.info(
                "phone.mac.relay_endpoint_sent requestId=\(body.requestId) success=\(body.success) " +
                    "relay=\(body.relayHost ?? "none"):\(body.relayPort.map(String.init) ?? "none") " +
                    "sessionId=\(body.relaySessionId ?? "none") " +
                    "lan=\(body.lanHost ?? "none"):\(body.lanPort.map(String.init) ?? "none") " +
                    "lanProbePort=\(body.lanProbePort.map(String.init) ?? "none")"
            )
        } catch {
            stopPhoneCallRelayAudio(reason: "phone_relay_endpoint_send_failed")
            isPhoneCallActive = false
            phoneCallStatus = String(localized: "無法將通話轉至 Mac")
            DiagnosticsLog.error("phone.mac.relay_endpoint_send_failed requestId=\(body.requestId)", error)
        }
    }

    private func handlePhoneRelayMedia(_ body: PhoneRelayMediaBody) {
        guard body.sessionId == activePhoneRelaySessionId else {
            DiagnosticsLog.info(
                "callrelay.mac.cloudflare_media_ignored sessionId=\(body.sessionId) " +
                    "active=\(activePhoneRelaySessionId ?? "none") kind=\(body.kind)"
            )
            return
        }

        if body.kind == PhoneRelayPCMFrame.kind ||
            (body.kind == "status" && (body.event?.hasPrefix("pcm_") ?? false)) {
            handleGenericCallAudioMedia(body)
            return
        }

        if body.kind == "rtp" {
            callRelayCloudflareBridge.handle(body)
            return
        }
        guard body.kind == "status", let event = body.event else {
            return
        }
        DiagnosticsLog.info("callrelay.mac.cloudflare_status sessionId=\(body.sessionId) event=\(event)")
        switch event {
        case "source_start":
            // The Mac mic uplink is owned by the mirror-call relay session's
            // relay-media producer (the phone sink's AESPART ff02 LPCM
            // dialect); the 48kHz AAC plaintext uplink this used to start
            // was never audible — the sink always decrypts with the event-23
            // ECDH key (live 2026-09-05).
            break
        case "source_stop", "bridge_failed", "bridge_stopped":
            LyraMirrorCallRelaySession.activeSession?.setRelayMediaActive(false)
            phoneRelayProbe.stopExternalSourceRTP(reason: "cloudflare_\(event)")
        case "sink_ready", "sink_rtsp_connected":
            // The phone's MirrorCallService sink reached the bridge's
            // phone-local sink server: start the relay-media uplink (a no-op
            // unless the session is in relay-advertise mode with an active
            // call — a LAN-advertised call's media never touches the bridge).
            LyraMirrorCallRelaySession.activeSession?.setRelayMediaActive(true)
        case "sink_rtsp_disconnected":
            LyraMirrorCallRelaySession.activeSession?.setRelayMediaActive(false)
        case "sink_rtsp_listening":
            // The Android cloud bridge's phone-local RTSP sink server
            // (LocalMiLinkRTSPSinkServer, 127.0.0.1:15550) is up: over the
            // relay the Mac mic uplink reaches the phone's
            // MirrorCallService sink through it, so the mirror-call
            // KeyData must advertise that endpoint instead of the Mac's
            // LAN address.
            mirrorCallTrigger.handleCloudBridgeEngaged()
            // The bridge's source pull may predate the cast channel (and
            // thus the phone's KeyData); if we already know the phone's
            // real source port, re-send the hint now that a bridge exists.
            sendPhoneMirrorCallSourceHintIfNeeded()
        default:
            break
        }
    }

    // Generic AOSP backend: the phone records the SIM call downlink with
    // VOICE_DOWNLINK and plays our uplink into a TYPE_TELEPHONY track; both
    // ride phone.relay.media kind=pcm. One GenericPhoneCallAudioSession per
    // relay session, driven on genericCallAudioQueue; uplink envelopes go
    // out through one serial sender so frames stay in order.
    private func handleGenericCallAudioMedia(_ body: PhoneRelayMediaBody) {
        if genericCallAudioSession?.sessionId != body.sessionId {
            guard let secure = currentSession, isConnected else {
                return
            }
            if genericCallAudioSession != nil {
                stopGenericCallAudio(reason: "replaced")
            }
            phoneRelayAudioController.stopDownlink(reason: "generic_backend")
            stopPhoneRelaySession(reason: "generic_backend")
            let sender = SerialEnvelopeSender(session: secure, label: "callaudio.mac.uplink")
            let encoder = JSONEncoder()
            // A service that is merely running must never hear a personal call.
            // For an MCP-originated call, wait for the phone's mute acknowledgement
            // without briefly opening the Mac mic.
            let factory = callHandoff.turn == nil ? personalAudioRoute() : nil
            let session = GenericPhoneCallAudioSession(
                sessionId: body.sessionId, factory: factory, discardPending: { sender.discardPending() }
            ) { media in
                guard let data = try? encoder.encode(Envelope(t: EnvelopeType.phoneRelayMedia, b: media)) else {
                    return
                }
                sender.send(data)
            }
            genericCallAudioSession = session
            genericCallAudioSender = sender
            DiagnosticsLog.info("callaudio.mac.session_created sessionId=\(body.sessionId) backend=aosp_telephony")
        }
        guard let session = genericCallAudioSession else { return }
        genericCallAudioQueue.async { session.handle(body) }
        guard body.kind == "status", body.direction == PhoneRelayPCMFrame.androidToMac else { return }
        switch body.event {
        case PhoneRelayPCMFrame.Event.uplinkReady:
            callAudioReady = true
            if callHandoff.phase == .waitingForAudio { muteForHandoff() }
        case PhoneRelayPCMFrame.Event.uplinkFailed:
            if callHandoff.turn != nil { takeBackCall() }
            callAudioReady = false
            handoffNotice = String(localized: "通話音訊異常。請使用手機通話。")
        case PhoneRelayPCMFrame.Event.audioStopped, PhoneRelayPCMFrame.Event.audioFailed:
            stopGenericCallAudio(reason: "phone_audio_stopped")
        default:
            break
        }
    }

    private func stopGenericCallAudio(reason: String) {
        agentMuteTimeout?.cancel()
        if callHandoff.turn != nil {
            agentBridge?.setAudioTurn(nil)
            agentBridge?.sendControl(["event": "audio", "state": "stopped"])
            if isConnected, callHandoff.phase != .waitingForAudio {
                _ = sendPhoneAction(action: "unmute", quietOnSuccess: true)
            }
        }
        callHandoff = AgentCallHandoff()
        callAudioReady = false
        handoffNotice = ""
        monitorAgentCall = false
        guard let session = genericCallAudioSession else { return }
        genericCallAudioSession = nil
        let sender = genericCallAudioSender
        genericCallAudioSender = nil
        genericCallAudioQueue.async {
            session.stop(reason: reason)
            sender?.finish()
        }
    }

    // The phone's MirrorCallService source endpoint as learned from its
    // event-23 KeyData (its getUnUsedPort walk means it is NOT always 7102).
    private var lastPhoneMirrorCallSourceEndpoint: (host: String, port: Int)?

    private func handlePhoneMirrorCallSourceEndpoint(host: String, port: Int) {
        guard port > 0 else { return }
        if lastPhoneMirrorCallSourceEndpoint?.host == host,
           lastPhoneMirrorCallSourceEndpoint?.port == port {
            return
        }
        lastPhoneMirrorCallSourceEndpoint = (host, port)
        DiagnosticsLog.info("callrelay.mac.source_endpoint_rx host=\(host) port=\(port)")
        sendPhoneMirrorCallSourceHintIfNeeded()
    }

    // Tells the Android bridge where the phone's MirrorCallService source
    // actually listens (kind=source_rtsp, "host:port" in dataBase64) so its
    // connect retry loop dials the right port instead of burning 30s on a
    // dead 7102 (live 2026-09-03).
    private func sendPhoneMirrorCallSourceHintIfNeeded() {
        guard let endpoint = lastPhoneMirrorCallSourceEndpoint,
              let session = currentSession, isConnected,
              let sessionId = activePhoneRelaySessionId else {
            return
        }
        let body = PhoneRelayMediaBody(
            sessionId: sessionId,
            direction: "mac_to_android",
            kind: "source_rtsp",
            dataBase64: Data("\(endpoint.host):\(endpoint.port)".utf8).base64EncodedString(),
            ts: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        Task { @MainActor [weak self] in
            do {
                let data = try self?.encoder.encode(Envelope(t: EnvelopeType.phoneRelayMedia, b: body))
                if let data { try await session.sendPlaintext(data) }
                DiagnosticsLog.info(
                    "callrelay.mac.source_hint_tx host=\(endpoint.host) port=\(endpoint.port)"
                )
            } catch {
                DiagnosticsLog.error("callrelay.mac.source_hint_failed", error)
            }
        }
    }

    private func sendPhoneRelaySourcePacket(_ packet: Data) async {
        guard !phoneRelaySourceSendFailed,
              let session = currentSession,
              let sessionId = activePhoneRelaySessionId else {
            return
        }
        phoneRelaySourceSequence += 1
        let sequence = phoneRelaySourceSequence
        let body = PhoneRelayMediaBody(
            sessionId: sessionId,
            direction: "mac_to_android",
            kind: "rtp",
            dataBase64: packet.base64EncodedString(),
            bytes: packet.count,
            sequence: sequence,
            ts: Int64(Date().timeIntervalSince1970 * 1_000)
        )
        do {
            let data = try encoder.encode(Envelope(t: EnvelopeType.phoneRelayMedia, b: body))
            try await session.sendPlaintext(data)
            if sequence == 1 || sequence % 100 == 0 {
                DiagnosticsLog.info(
                    "callrelay.mac.cloudflare_rtp_out sessionId=\(sessionId) " +
                        "count=\(sequence) bytes=\(packet.count)"
                )
            }
        } catch {
            guard activePhoneRelaySessionId == sessionId, !phoneRelaySourceSendFailed else {
                return
            }
            phoneRelaySourceSendFailed = true
            DiagnosticsLog.error(
                "callrelay.mac.cloudflare_rtp_send_failed sessionId=\(sessionId) " +
                    "count=\(sequence)",
                error
            )
            phoneRelayProbe.stopExternalSourceRTP(reason: "cloudflare_send_failed")
        }
    }

    private func run() async {
        do {
            connectionStatus = "Registering"
            let identity = try await loadOrRegisterIdentity()
            localIdentity = identity
            localDeviceId = DeviceID.display(identity.deviceId)
            DiagnosticsLog.info("runtime.mac.identity deviceId=\(identity.deviceId) pkfp=\(DiagnosticsLog.fingerprint(identity.publicKey))")
            startXiaomiMiShareDiscovery(identity: identity, reason: "identity_ready")

            guard let peer = try loadPreferredPeer() else {
                DiagnosticsLog.info("runtime.mac.no_paired_peer")
                connectionStatus = "No paired Android"
                canDisconnect = false
                return
            }

            DiagnosticsLog.info("runtime.mac.loaded_peer clientId=\(peer.deviceId) pkfp=\(DiagnosticsLog.fingerprint(peer.publicKey))")
            peerName = peer.name
            incomingCallPresenter.phoneDisplayName = peer.name
            peerDeviceId = DeviceID.display(peer.deviceId)
            currentPeer = peer
            startConnection(identity: identity, peer: peer, reason: "startup")
        } catch {
            DiagnosticsLog.error("runtime.mac.setup_failed", error)
            isConnected = false
            canDisconnect = false
            connectionStatus = "Setup failed"
        }
    }

    private func loadPreferredPeer() throws -> PinnedPeer? {
        let peers = try pairingStore?.loadPeers() ?? []
        let peer = peers.max { lhs, rhs in
            lhs.pairedAt < rhs.pairedAt
        }
        if peers.count > 1, let peer {
            DiagnosticsLog.info("runtime.mac.preferred_peer clientId=\(peer.deviceId) peerCount=\(peers.count)")
        }
        return peer
    }

    private func runPairing(identity: LocalIdentity) async {
        do {
            guard let pairingStore else {
                throw LocalStoreError.missingApplicationSupportDirectory
            }

            isPairing = true
            canAcceptPairing = false
            pairingSAS = ""
            pairingPeerName = ""
            pairingStatus = "Opening pairing"
            DiagnosticsLog.info("pair.mac.open hostId=\(identity.deviceId) hostPkFp=\(DiagnosticsLog.fingerprint(identity.publicKey))")

            try await pairingTransport.start(identity: identity)
            DiagnosticsLog.info("pair.mac.start_ok hostId=\(identity.deviceId)")
            let channel = try await pairingTransport.connect(hostId: identity.deviceId)
            DiagnosticsLog.info("pair.mac.ws_connected hostId=\(identity.deviceId)")
            defer { channel.close() }

            let hostNonce = HandshakeSession.randomNonce()
            let commitment = Pairing.commitment(hostPublicKey: identity.publicKey, hostNonce: hostNonce)
            DiagnosticsLog.info("pair.mac.commitment_ready hostId=\(identity.deviceId) commitFp=\(DiagnosticsLog.fingerprint(commitment))")
            var pairedPeer: PinnedPeer?

            pairingLoop: while let text = try await channel.receive() {
                let type = try PairingWire.type(text)
                DiagnosticsLog.info("pair.mac.message type=\(type) hostId=\(identity.deviceId)")
                switch type {
                case PairingType.ready:
                    try await channel.send(PairingWire.encodeCommit(commitment))
                    DiagnosticsLog.info("pair.mac.commit_sent hostId=\(identity.deviceId)")
                case PairingType.revealClient:
                    let reveal = try PairingWire.decodeRevealClient(text)
                    guard
                        let clientPublicKey = Data(base64Encoded: reveal.clientPk),
                        let clientNonce = Data(base64Encoded: reveal.nonceC)
                    else {
                        throw PairingRuntimeError.invalidPeerMessage
                    }
                    DiagnosticsLog.info("pair.mac.reveal_client clientId=\(reveal.clientId) clientPkFp=\(DiagnosticsLog.fingerprint(clientPublicKey))")

                    let sas = Pairing.sas(
                        hostPublicKey: identity.publicKey,
                        clientPublicKey: clientPublicKey,
                        hostNonce: hostNonce,
                        clientNonce: clientNonce
                    )
                    DiagnosticsLog.info("pair.mac.sas hostId=\(identity.deviceId) clientId=\(reveal.clientId) sas=\(sas.display)")
                    let pending = MacPendingPairing(
                        hostId: identity.deviceId,
                        clientId: reveal.clientId,
                        hostPkBase64: identity.publicKey.base64EncodedString(),
                        clientPkBase64: reveal.clientPk,
                        hostName: identity.name,
                        clientName: reveal.name,
                        clientPublicKey: clientPublicKey
                    )
                    pendingPairing = pending
                    pairingSAS = sas.display
                    pairingPeerName = reveal.name
                    pairingStatus = "Compare code"
                    canAcceptPairing = true
                    try await channel.send(PairingWire.encodeRevealHost(identity: identity, nonce: hostNonce))
                    DiagnosticsLog.info("pair.mac.reveal_host_sent hostId=\(identity.deviceId) clientId=\(reveal.clientId)")
                case PairingType.complete:
                    let complete = try PairingWire.decodeComplete(text)
                    DiagnosticsLog.info("pair.mac.complete_received hostId=\(complete.hostId) clientId=\(complete.clientId)")
                    if let pending = pendingPairing, complete.hostId == pending.hostId, complete.clientId == pending.clientId {
                        let peer = PinnedPeer(
                            deviceId: pending.clientId,
                            name: pending.clientName,
                            publicKey: pending.clientPublicKey,
                            pairedAt: Date()
                        )
                        pairedPeer = peer
                        try pairingStore.savePeer(peer)
                        DiagnosticsLog.info("pair.mac.peer_saved clientId=\(peer.deviceId) pkfp=\(DiagnosticsLog.fingerprint(peer.publicKey))")
                        break pairingLoop
                    } else {
                        DiagnosticsLog.warn("pair.mac.complete_mismatch expected=\(pendingPairing?.hostId ?? "nil")/\(pendingPairing?.clientId ?? "nil") got=\(complete.hostId)/\(complete.clientId)")
                    }
                default:
                    continue
                }
            }

            guard let peer = pairedPeer else {
                DiagnosticsLog.warn("pair.mac.no_paired_peer_after_loop hostId=\(identity.deviceId)")
                return
            }
            pendingPairing = nil
            peerName = peer.name
            incomingCallPresenter.phoneDisplayName = peer.name
            peerDeviceId = DeviceID.display(peer.deviceId)
            pairingSAS = ""
            pairingPeerName = ""
            pairingStatus = "Paired"
            isPairing = false
            canAcceptPairing = false
            DiagnosticsLog.info("pair.mac.done hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
            startConnection(identity: identity, peer: peer, reason: "pairing")
        } catch {
            DiagnosticsLog.error("pair.mac.failed hostId=\(identity.deviceId)", error)
            pairingStatus = "Pairing failed"
            isPairing = false
            canAcceptPairing = false
        }
    }

    private func loadOrRegisterIdentity() async throws -> LocalIdentity {
        if let identity = try identityStore.loadIdentity() {
            DiagnosticsLog.info("runtime.mac.identity_loaded deviceId=\(identity.deviceId)")
            return identity
        }

        let name = Host.current().localizedName ?? "Jason's Mac"
        let signingKey = Curve25519.Signing.PrivateKey()
        let deviceId = try await registrar.register(
            pubkey: signingKey.publicKey.rawRepresentation,
            name: name,
            platform: "macos"
        )
        DiagnosticsLog.info("runtime.mac.identity_registered deviceId=\(deviceId) name=\(name) pkfp=\(DiagnosticsLog.fingerprint(signingKey.publicKey.rawRepresentation))")
        let identity = LocalIdentity(deviceId: deviceId, name: name, signingKey: signingKey)
        try identityStore.saveIdentity(identity)
        return identity
    }

    private func startConnection(identity: LocalIdentity, peer: PinnedPeer, reason: String) {
        let connectionGeneration = UUID()
        currentPeer = peer
        currentConnectionGeneration = connectionGeneration
        canDisconnect = true

        startLANSessionListenerIfNeeded(identity: identity)
        lanSessionTask?.cancel()
        lanSessionTask = nil

        connectionTask?.cancel()
        currentChannel?.close()
        currentChannel = nil
        currentChannelGeneration = nil
        currentChannelTransport = nil
        currentSession = nil
        screenSession.clearSender()
        stopPhoneRelayProbe(reason: "start_connection")
        stopGenericCallAudio(reason: "start_connection")
        androidMicRelayArmed = false
        isPhoneCallActive = false
        if reason == "manual" {
            connectionStatus = "Reconnecting"
        }

        connectionTask = Task { [weak self] in
            guard let self else {
                return
            }
            await self.connectLoop(
                identity: identity,
                peer: peer,
                connectionGeneration: connectionGeneration
            )
        }
    }

    private func connectLoop(identity: LocalIdentity, peer: PinnedPeer, connectionGeneration: UUID) async {
        var retryDelay: UInt64 = 1_000_000_000

        while !Task.isCancelled && currentConnectionGeneration == connectionGeneration {
            var channel: ByteChannel?
            let channelGeneration = UUID()

            do {
                defer {
                    channel?.close()
                    if currentChannelGeneration == channelGeneration {
                        currentChannel = nil
                        currentChannelGeneration = nil
                        currentChannelTransport = nil
                    }
                }

                DiagnosticsLog.info("relay.mac.connect_start hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
                hostSessionDidConnect = false
                if currentChannelGeneration == nil {
                    isConnected = false
                    canDisconnect = true
                    connectionStatus = "Connecting relay"
                }
                let connectedChannel = try await relayTransport.connect(hostId: identity.deviceId, identity: identity)
                guard currentConnectionGeneration == connectionGeneration else {
                    connectedChannel.close()
                    return
                }
                channel = connectedChannel
                try await runHostSession(
                    channel: connectedChannel,
                    identity: identity,
                    peer: peer,
                    connectionGeneration: connectionGeneration,
                    channelGeneration: channelGeneration,
                    transport: "relay"
                )
            } catch {
                if Task.isCancelled || currentConnectionGeneration != connectionGeneration {
                    DiagnosticsLog.info("relay.mac.connect_cancelled hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
                    return
                }
                DiagnosticsLog.error("relay.mac.disconnected hostId=\(identity.deviceId) clientId=\(peer.deviceId)", error)
                if currentChannelGeneration == nil {
                    isConnected = false
                    currentSession = nil
                    stopLyraRelayNativeTransport()
                    lyraRelayBridge = nil
                    screenSession.clearSender()
                    screenSession.handleTransportInterrupted()
                    stopPhoneCallRelayAudio(reason: "transport_interrupted")
                    androidMicRelayArmed = false
                    isPhoneCallActive = false
                    connectionStatus = "Disconnected"
                }
                if hostSessionDidConnect {
                    retryDelay = 1_000_000_000
                }
                try? await Task.sleep(nanoseconds: retryDelay)
                retryDelay = min(retryDelay * 2, 30_000_000_000)
            }
        }
    }

    private func runHostSession(
        channel: ByteChannel,
        identity: LocalIdentity,
        peer: PinnedPeer,
        connectionGeneration: UUID,
        channelGeneration: UUID,
        transport: String
    ) async throws {
        if currentChannelGeneration == nil {
            currentChannel = channel
            currentChannelGeneration = channelGeneration
            currentChannelTransport = transport
        }

        let callRelayCloudflareBridge = callRelayCloudflareBridge
        let xiaomiMirrorRTSPDiagnosticSource = xiaomiMirrorRTSPDiagnosticSource
                let dispatcher = CommandDispatcher(
                    clipboardSync: clipboardSync,
                    notificationPresenter: notificationPresenter,
                    screenSession: screenSession,
                    clipboardHistoryStore: clipboardHistoryStore,
                    onStatusPong: { [weak self] pong in
                        Task { @MainActor in
                            self?.recordSecurePong(generation: channelGeneration, pong: pong)
                        }
                    },
                    onSmsMessage: { [weak self] message in
                        Task { @MainActor in
                            self?.handleSmsMessage(message)
                        }
                    },
                    onSmsSendResult: { [weak self] result in
                        Task { @MainActor in
                            self?.handleSmsSendResult(result)
                        }
                    },
                    onPhoneActionResult: { [weak self] result in
                        Task { @MainActor in
                            self?.handlePhoneActionResult(result)
                        }
                    },
                    onPhoneRelayStartRequest: { [weak self] request in
                        Task { @MainActor in
                            self?.handlePhoneRelayStartRequest(request)
                        }
                    },
                    onPhoneRelayMedia: { [weak self] media in
                        guard let self else {
                            return
                        }
                        if media.kind == "rtp" {
                            callRelayCloudflareBridge.handle(media)
                            return
                        }
                        Task { @MainActor in
                            self.handlePhoneRelayMedia(media)
                        }
                    },
                    onPhoneCallStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.handlePhoneCallStatus(status)
                        }
                    },
                    onAndroidMicStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.handleAndroidMicStatus(status)
                        }
                    },
                    onMiLinkStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.handleMiLinkStatus(status)
                        }
                    },
                    onMiLinkFrame: { [weak self] frame in
                        Task { @MainActor in
                            self?.handleMiLinkFrame(frame)
                        }
                    },
                    onMiLinkMirrorMedia: { [weak self] media in
                        guard let self else {
                            return
                        }
                        if media.kind == "rtp" || media.kind == "rtp_batch" {
                            xiaomiMirrorRTSPDiagnosticSource.handleCloudflareMirrorMedia(media)
                            return
                        }
                        Task { @MainActor in
                            self.handleMiLinkMirrorMedia(media)
                        }
                    },
                    onMiLinkMirrorRtcOffer: { offer in
                        DiagnosticsLog.info(
                            "mirror.turn.offer_ignored sessionId=\(offer.sessionId) reason=mac_is_offerer"
                        )
                    },
                    onMiLinkMirrorRtcAnswer: { [weak self] answer in
                        self?.xiaomiMirrorTurnSession.handleAnswer(answer)
                    },
                    onMiLinkMirrorRtcIce: { [weak self] ice in
                        self?.xiaomiMirrorTurnSession.handleIce(ice)
                    },
                    onMiLinkCommandResult: { [weak self] result in
                        Task { @MainActor in
                            self?.handleMiLinkCommandResult(result)
                        }
                    },
                    onBatteryStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.handleBatteryStatus(status, source: "edgelink")
                        }
                    },
                    onPhoneLockState: { [weak self] body in
                        Task { @MainActor in
                            self?.handlePhoneLockState(body)
                        }
                    },
                    onXiaomiTrustBind: { [weak self] in
                        Task { @MainActor in
                            self?.handleXiaomiTrustBindRequest()
                        }
                    },
                    onXiaomiLyraSeedResult: { [weak self] body in
                        Task { @MainActor in
                            self?.handleXiaomiLyraSeedResult(body)
                        }
                    },
                    onTunnelEnvelope: { [weak self] type, plaintext in
                        Task { @MainActor in
                            self?.handleTunnelEnvelope(type: type, plaintext: plaintext)
                        }
                    },
                    onLyraRelayDatagram: { [weak self] type, plaintext in
                        Task { @MainActor in
                            self?.lyraRelayBridge?.handleEnvelope(type: type, plaintext: plaintext)
                        }
                    },
                    onStatusCaps: { [weak self] caps in
                        Task { @MainActor in
                            self?.handleStatusCaps(caps)
                        }
                    },
                    onClipboardHistoryResponse: { [weak self] response in
                        Task { @MainActor in
                            self?.handleClipboardHistoryResponse(response)
                        }
                    },
                    onClipboardBlobRequest: { [weak self] request in
                        Task { @MainActor in
                            self?.handleClipboardBlobRequest(request)
                        }
                    },
                    onClipboardBlobChunk: { [weak self] chunk in
                        Task { @MainActor in
                            self?.handleClipboardBlobChunk(chunk)
                        }
                    },
                    onClipboardSetApplied: { [weak self] in
                        Task { @MainActor in
                            self?.refreshClipboardHistory()
                        }
                    },
                    onClipboardImage: { [weak self] body in
                        Task { @MainActor in
                            self?.handleRemoteClipboardImage(body)
                        }
                    },
                    photoSyncService: photoSyncService,
                    onPhotoStatus: { [weak self] status in
                        Task { @MainActor in
                            self?.handlePhotoStatus(status)
                        }
                    }
                )
                let session = SecureSessionHost(
                    channel: channel,
                    identity: identity,
                    peer: peer,
                    dispatcher: dispatcher
                )

                if currentChannelGeneration == channelGeneration {
                    connectionStatus = "Handshaking"
                }
                try await session.connect()
                guard currentConnectionGeneration == connectionGeneration else {
                    channel.close()
                    return
                }
                if currentChannelGeneration != channelGeneration {
                    if currentChannelGeneration == nil || transport == "lan" {
                        if currentChannelGeneration != nil {
                            DiagnosticsLog.info("\(transport).mac.preempt_active_session hostId=\(identity.deviceId) clientId=\(peer.deviceId) replacedTransport=\(currentChannelTransport ?? "unknown")")
                            currentChannel?.close()
                        }
                        currentChannel = channel
                        currentChannelGeneration = channelGeneration
                        currentChannelTransport = transport
                    } else {
                        DiagnosticsLog.info("relay.mac.redundant_session_closed hostId=\(identity.deviceId) clientId=\(peer.deviceId) activeTransport=\(currentChannelTransport ?? "unknown")")
                        channel.close()
                        throw SecureKeepaliveError.redundantSession
                    }
                }
                DiagnosticsLog.info("\(transport).mac.handshake_ok hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
                currentSession = session
                lastSecurePongAt = Date()
                configureLyraRelayBridge(session: session, transport: transport)
                Task { [weak self] in
                    _ = await self?.ensureTurnCredentials(reason: "relay_connected")
                }
                screenSession.setSender { data in
                    Task {
                        do {
                            try await session.sendPlaintext(data)
                        } catch {
                            DiagnosticsLog.error("screen.mac.send_failed", error)
                        }
                    }
                }
                isConnected = true
                connectionStatus = "Connected"
                hostSessionDidConnect = true
                resumeXiaomiMirrorAfterReconnectIfNeeded()
                reportPresence(.awake, reason: "connected")
                sendXiaomiTrustStatusToPhone()
                if pendingAwakeNotification {
                    pendingAwakeNotification = false
                    if let data = try? encoder.encode(Envelope(t: EnvelopeType.macAwake, b: EmptyBody())) {
                        DiagnosticsLog.info("runtime.mac.awake_notify hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
                        try? await session.sendPlaintext(data)
                    }
                }

                peerCapabilityHistory = false
                peerCapabilityThumbnail = false
                peerCapabilityBlob = false
                peerClipboardBlobSupported = false
                peerCapabilityMirrorTurn = false
                peerCallAudioBackend = nil
                cancelPendingClipboardBlob(success: false, reason: "new_session")
                photoSyncService?.resetTransfers(reason: "new_session")
                xiaomiMirrorTurnSession.stop(reason: "new_session")
                if let capsData = try? encoder.encode(Envelope(t: EnvelopeType.statusCaps, b: StatusCapsBody(photoSync: photoSyncEnabled, mirrorTurnDataChannel: true))) {
                    try? await session.sendPlaintext(capsData)
                    DiagnosticsLog.info("clipboard.mac.caps_sent hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
                }
                if let reqData = try? encoder.encode(
                    Envelope(t: EnvelopeType.clipboardHistoryRequest, b: ClipboardHistoryRequestBody(limit: 50))
                ) {
                    try? await session.sendPlaintext(reqData)
                    DiagnosticsLog.info("clipboard.mac.history_request_sent clientId=\(peer.deviceId)")
                }

                let clipboardTask = Task { await clipboardLoop(session: session, identity: identity) }
                let notificationTask = Task { await macNotificationLoop(identity: identity, session: session) }
                defer {
                    clipboardTask.cancel()
                    notificationTask.cancel()
                    photoSyncService?.resetTransfers(reason: "session_end")
                    if currentSession === session {
                        currentSession = nil
                        screenSession.clearSender()
                    }
                }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await session.receiveLoop()
                    }
                    group.addTask { [weak self] in
                        guard let self else {
                            return
                        }
                        try await self.secureKeepaliveLoop(
                            session: session,
                            generation: channelGeneration,
                            hostId: identity.deviceId,
                            clientId: peer.deviceId
                        )
                    }
                    _ = try await group.next()
                    group.cancelAll()
                }
                throw SecureKeepaliveError.receiveLoopEnded
    }

    private func startLANSessionListenerIfNeeded(identity: LocalIdentity) {
        guard lanSessionListener == nil else {
            return
        }
        let listener = LANSessionListener { [weak self] channel in
            if let channel = channel as? LANTCPByteChannel {
                channel.start()
            }
            Task { @MainActor in
                self?.handleLANAcceptedChannel(channel)
            }
        }
        lanSessionListener = listener
        listener.onFailure = { [weak self, weak listener] in
            Task { @MainActor in
                self?.scheduleLANSessionListenerRestart(listener: listener, identity: identity)
            }
        }
        listener.start(serviceName: identity.name)
    }

    private func scheduleLANSessionListenerRestart(listener: LANSessionListener?, identity: LocalIdentity) {
        guard lanSessionListener === listener else {
            return
        }
        lanSessionListenerRestartTask?.cancel()
        lanSessionListenerRestartTask = Task { @MainActor [weak self, weak listener] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, let listener, !Task.isCancelled else {
                return
            }
            DiagnosticsLog.info("lan.mac.session_listen_retry")
            listener.start(serviceName: identity.name)
        }
    }

    private func handleLANAcceptedChannel(_ channel: ByteChannel) {
        guard let identity = localIdentity,
              let peer = currentPeer,
              let generation = currentConnectionGeneration else {
            DiagnosticsLog.warn("lan.mac.session_rejected reason=no_pairing_context")
            channel.close()
            return
        }
        let channelGeneration = UUID()
        DiagnosticsLog.info("lan.mac.session_start hostId=\(identity.deviceId) clientId=\(peer.deviceId)")
        lanSessionTask?.cancel()
        lanSessionTask = Task { [weak self] in
            guard let self else {
                channel.close()
                return
            }
            defer {
                channel.close()
                Task { @MainActor in
                    if self.currentChannelGeneration == channelGeneration {
                        self.currentChannel = nil
                        self.currentChannelGeneration = nil
                        self.currentChannelTransport = nil
                    }
                }
            }
            do {
                try await self.runHostSession(
                    channel: channel,
                    identity: identity,
                    peer: peer,
                    connectionGeneration: generation,
                    channelGeneration: channelGeneration,
                    transport: "lan"
                )
            } catch {
                DiagnosticsLog.error("lan.mac.session_ended hostId=\(identity.deviceId) clientId=\(peer.deviceId)", error)
                if self.currentChannelGeneration == channelGeneration {
                    self.isConnected = false
                    self.connectionStatus = "Disconnected"
                }
            }
        }
    }

    private func recordSecurePong(generation: UUID, pong: StatusPongBody? = nil) {
        guard currentChannelGeneration == generation else {
            return
        }
        lastSecurePongAt = Date()
        if let pong, let t0 = pong.t0, let ta = pong.ta, let tb = pong.tb {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let rttMs = nowMs - t0
            let offsetMs = (ta + tb) / 2 - (t0 + rttMs / 2)
            relaySecureRttMs = rttMs
            relayClockOffsetMs = offsetMs
            relayClockSyncBox.update(offsetMs: offsetMs, rttMs: rttMs)
            DiagnosticsLog.info(
                "relay.mac.secure_rtt rttMs=\(rttMs) offsetMs=\(offsetMs) peerTa=\(ta) peerTb=\(tb)"
            )
        }
        if isConnected {
            connectionStatus = "Connected"
        }
    }

    private func resumeXiaomiMirrorAfterReconnectIfNeeded() {
        guard isPhoneScreenSessionActive, !xiaomiScreenUserStopped else {
            return
        }
        DiagnosticsLog.info("xiaomi.mac.screen_resume_after_reconnect")
        xiaomiScreenRecoveryTask?.cancel()
        xiaomiScreenRecoveryTask = nil
        isPhoneScreenSessionActive = false
        isPhoneScreenViewerVisible = false
        viewPhoneScreen(allowRouteDeferral: false)
    }

    private func secureKeepaliveLoop(
        session: SecureSessionHost,
        generation: UUID,
        hostId: String,
        clientId: String
    ) async throws {
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: Self.secureKeepaliveIntervalNanoseconds)
            try Task.checkCancellation()

            guard currentChannelGeneration == generation, currentSession === session else {
                return
            }

            let now = Date()
            let pongAgeSeconds = now.timeIntervalSince(lastSecurePongAt)
            let inboundAgeSeconds = await session.inboundIdleDuration(at: now)
            let livenessAgeSeconds = min(pongAgeSeconds, inboundAgeSeconds)
            if livenessAgeSeconds >= Self.securePongTimeoutSeconds {
                DiagnosticsLog.warn(
                    "relay.mac.pong_timeout hostId=\(hostId) clientId=\(clientId) " +
                        "ageMs=\(Int(livenessAgeSeconds * 1000)) pongAgeMs=\(Int(pongAgeSeconds * 1000)) " +
                        "inboundAgeMs=\(Int(inboundAgeSeconds * 1000)) timeoutMs=\(Int(Self.securePongTimeoutSeconds * 1000))"
                )
                currentChannel?.close()
                throw SecureKeepaliveError.pongTimedOut
            }

            let data = try encoder.encode(Envelope(
                t: EnvelopeType.statusPing,
                b: StatusPingBody(t0: Int64(Date().timeIntervalSince1970 * 1000))
            ))
            try await session.sendPlaintext(data)
        }
    }

    private func observeSystemSleepWake() {
        let notificationCenter = NSWorkspace.shared.notificationCenter

        notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.handleSystemSleep()
                }
            }
            .store(in: &systemSleepWakeCancellables)

        notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handleSystemWake()
                }
            }
            .store(in: &systemSleepWakeCancellables)
    }

    private func handleSystemSleep() async {
        DiagnosticsLog.info("runtime.mac.system_sleep")
        resumeConnectionAfterWake = currentConnectionGeneration != nil
        var sleepAssertion = IOPMAssertionID(0)
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoIdleSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "EdgeLink sleep teardown" as CFString,
            &sleepAssertion
        )
        defer { IOPMAssertionRelease(sleepAssertion) }
        if let session = currentSession,
           let data = try? encoder.encode(Envelope(t: EnvelopeType.macSleep, b: EmptyBody())) {
            try? await session.sendPlaintext(data)
            pendingAwakeNotification = true
        }
        reportPresence(.sleeping, reason: "system_sleep")
        try? await Task.sleep(nanoseconds: 200_000_000)
        currentConnectionGeneration = nil
        connectionTask?.cancel()
        connectionTask = nil
        lanSessionTask?.cancel()
        lanSessionTask = nil
        currentChannel?.close()
        currentChannel = nil
        currentChannelGeneration = nil
        currentChannelTransport = nil
        currentSession = nil
        screenSession.clearSender()
        isConnected = false
        connectionStatus = "Sleeping"
    }

    private func handleSystemWake() {
        DiagnosticsLog.info("runtime.mac.system_wake")
        currentChannel?.close()
        reportPresence(.awake, reason: "system_wake")
        guard resumeConnectionAfterWake else {
            return
        }
        resumeConnectionAfterWake = false
        reconnect()
    }

    private func reportPresence(_ state: MacPowerPresence, reason: String) {
        guard let identity = localIdentity else {
            return
        }
        Task {
            for attempt in 1...3 {
                do {
                    try await presenceClient.report(hostId: identity.deviceId, identity: identity, state: state)
                    DiagnosticsLog.info("presence.mac.reported state=\(state.rawValue) reason=\(reason)")
                    return
                } catch {
                    DiagnosticsLog.warn("presence.mac.report_failed state=\(state.rawValue) attempt=\(attempt) error=\(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    private func clipboardLoop(session: SecureSessionHost, identity: LocalIdentity) async {
        while !Task.isCancelled && currentSession === session {
            if let snapshot = clipboardSync.pollLocalClip() {
                let deviceId = identity.deviceId
                let historyId = "\(deviceId)#\(snapshot.timestampSeconds)-0"
                if let blobData = snapshot.blobData {
                    clipboardHistoryStore?.saveBlob(id: historyId, mime: snapshot.blobMime, data: blobData)
                }
                clipboardHistoryStore?.append(
                    ClipboardHistoryItemBody(
                        id: historyId,
                        kind: snapshot.kind.rawValue,
                        ts: snapshot.timestampSeconds,
                        hash: snapshot.hash,
                        text: snapshot.text.isEmpty ? nil : snapshot.text,
                        thumbnailBase64: snapshot.thumbnailBase64,
                        sourceDeviceId: deviceId
                    )
                )
                clipboardHistoryStore?.prune()
                refreshClipboardHistory()

                let shouldSend: Bool
                var thumbnailForWire: String? = nil
                switch snapshot.kind {
                case .text, .html:
                    shouldSend = true
                case .image:
                    shouldSend = peerCapabilityThumbnail
                    thumbnailForWire = peerCapabilityThumbnail ? snapshot.thumbnailBase64 : nil
                case .file:
                    shouldSend = peerCapabilityHistory
                }
                if shouldSend {
                    let body = ClipboardSetBody(
                        text: snapshot.text,
                        ts: snapshot.timestampSeconds,
                        hash: snapshot.hash,
                        kind: snapshot.kind.rawValue,
                        thumbnailBase64: thumbnailForWire,
                        sourceDeviceId: deviceId
                    )
                    if let data = try? encoder.encode(Envelope(t: EnvelopeType.clipboardSet, b: body)) {
                        try? await session.sendPlaintext(data)
                        DiagnosticsLog.info("clipboard.mac.sent kind=\(snapshot.kind.rawValue) hashFp=\(Self.fingerprint(snapshot.hash))")
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
    }

    private func sendScreenPlaintext(_ plaintext: Data) async {
        guard let session = currentSession else {
            DiagnosticsLog.warn("screen.mac.send_ignored no_current_session")
            return
        }
        do {
            try await session.sendPlaintext(plaintext)
        } catch {
            DiagnosticsLog.error("screen.mac.send_failed", error)
        }
    }

    private func handleStatusCaps(_ caps: StatusCapsBody) {
        peerCapabilityHistory = caps.clipboardHistory
        peerCapabilityThumbnail = caps.clipboardThumbnail
        peerCapabilityBlob = caps.clipboardBlob
        peerClipboardBlobSupported = caps.clipboardBlob
        peerCapabilityMirrorTurn = caps.mirrorTurnDataChannel
        peerCallAudioBackend = caps.callAudioBackend
        DiagnosticsLog.info("callaudio.mac.peer_backend backend=\(caps.callAudioBackend ?? "unknown")")
        if let deviceName = caps.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !deviceName.isEmpty,
           let peer = currentPeer,
           peer.name != deviceName {
            let renamed = PinnedPeer(deviceId: peer.deviceId, name: deviceName, publicKey: peer.publicKey, pairedAt: peer.pairedAt)
            try? pairingStore?.savePeer(renamed)
            currentPeer = renamed
            peerName = deviceName
            incomingCallPresenter.phoneDisplayName = deviceName
            DiagnosticsLog.info("pair.mac.peer_renamed from=\(peer.name) to=\(deviceName)")
        }
        DiagnosticsLog.info("clipboard.mac.caps_received history=\(caps.clipboardHistory) thumbnail=\(caps.clipboardThumbnail) blob=\(caps.clipboardBlob) mirrorTurn=\(caps.mirrorTurnDataChannel)")
        // Answer with our own caps. The phone sends its caps every time its
        // process reconnects; if our session lived through that restart we
        // never re-announce, and the phone's view of mirrorTurnDataChannel
        // stays false — its mirror route then degrades from TURN to the
        // WS/cloudflare fallback (live 2026-08-09: phone restart left every
        // startMainDisplay on cloudflare and the mirror stalled mid-stream).
        // The phone never replies to caps, so there is no ping-pong.
        if let session = currentSession,
           let capsData = try? encoder.encode(Envelope(t: EnvelopeType.statusCaps, b: StatusCapsBody(photoSync: photoSyncEnabled, mirrorTurnDataChannel: true))) {
            Task {
                try? await session.sendPlaintext(capsData)
                DiagnosticsLog.info("clipboard.mac.caps_reply_sent")
            }
        }
    }

    private func handleClipboardHistoryResponse(_ response: ClipboardHistoryResponseBody) {
        let inserted = clipboardHistoryStore?.importRemote(response.items) ?? 0
        clipboardHistoryStore?.prune()
        DiagnosticsLog.info("clipboard.mac.history_imported count=\(response.items.count) inserted=\(inserted)")
        refreshClipboardHistory()
    }

    func refreshClipboardHistory() {
        clipboardHistoryItems = clipboardHistoryStore?.recent(limit: 50) ?? []
    }

    func handleClipboardHistoryItemClick(_ item: ClipboardHistoryItemBody) {
        let kind = ClipboardKind(rawValue: item.kind) ?? .text
        switch kind {
        case .text, .html:
            guard let text = item.text, !text.isEmpty else { return }
            clipboardSync.setLocalTextWithoutPublishing(text)
            clipboardHistoryStatus = String(localized: "已複製到剪貼簿")
        case .image:
            if let blob = clipboardHistoryStore?.loadBlob(id: item.id), !blob.data.isEmpty {
                clipboardSync.applyRemoteImage(blob.data, mime: blob.mime)
                clipboardHistoryStatus = String(localized: "已貼上原圖")
            } else {
                guard peerCapabilityBlob else {
                    clipboardHistoryStatus = String(localized: "對端不支援原圖拉取")
                    return
                }
                clipboardHistoryStatus = String(localized: "正在從對端拉取原圖…")
                requestClipboardBlob(id: item.id) { [weak self] success in
                    self?.clipboardHistoryStatus = success
                        ? String(localized: "已貼上原圖")
                        : String(localized: "原圖拉取失敗")
                }
            }
        case .file:
            break
        }
    }

    // Inbound image clipboards are applied automatically (Universal Clipboard
    // semantics): the wire clipboardSet carries only the thumbnail, so fetch
    // the original blob on arrival; handleClipboardBlobChunk applies it.
    private func handleRemoteClipboardImage(_ body: ClipboardSetBody) {
        let source = body.sourceDeviceId ?? "remote"
        let id = "\(source)#\(body.ts)-0"
        if let blob = clipboardHistoryStore?.loadBlob(id: id), !blob.data.isEmpty {
            DiagnosticsLog.info("clipboard.mac.remote_image_apply_local id=\(id)")
            clipboardSync.applyRemoteImage(blob.data, mime: blob.mime)
            return
        }
        guard peerCapabilityBlob else {
            DiagnosticsLog.info("clipboard.mac.remote_image_no_blob_capability id=\(id)")
            return
        }
        DiagnosticsLog.info("clipboard.mac.remote_image_autofetch id=\(id)")
        requestClipboardBlob(id: id, userInitiated: false) { _ in }
    }

    func requestClipboardBlob(id: String, userInitiated: Bool = true, completion: @escaping (Bool) -> Void) {
        guard peerCapabilityBlob, let session = currentSession else {
            DiagnosticsLog.info("clipboard.mac.blob_request_unsupported id=\(id)")
            completion(false)
            return
        }
        // An auto-fetch never preempts a fetch the user explicitly asked for.
        if pendingClipboardBlobId != nil, pendingClipboardBlobUserInitiated, !userInitiated {
            DiagnosticsLog.info("clipboard.mac.blob_autofetch_deferred id=\(id)")
            completion(false)
            return
        }
        cancelPendingClipboardBlob(success: false, reason: "superseded")
        clipboardBlobReassembler.reset()
        pendingClipboardBlobId = id
        pendingClipboardBlobUserInitiated = userInitiated
        fetchingClipboardBlobId = id
        pendingClipboardBlobCompletion = completion
        let body = ClipboardBlobRequestBody(id: id)
        guard let data = try? encoder.encode(Envelope(t: EnvelopeType.clipboardBlobRequest, b: body)) else {
            cancelPendingClipboardBlob(success: false, reason: "encode_failed")
            return
        }
        Task {
            do {
                try await session.sendPlaintext(data)
                DiagnosticsLog.info("clipboard.mac.blob_request_sent id=\(id)")
            } catch {
                DiagnosticsLog.warn("clipboard.mac.blob_request_send_failed id=\(id)")
                cancelPendingClipboardBlob(success: false, reason: "send_failed")
            }
        }
        pendingClipboardBlobTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ClipboardBlobTransfer.receiveTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.cancelPendingClipboardBlob(success: false, reason: "timeout")
        }
    }

    private func handleClipboardBlobRequest(_ request: ClipboardBlobRequestBody) {
        guard let session = currentSession else { return }
        let blob = clipboardHistoryStore?.loadBlob(id: request.id)
        Task {
            if let blob, blob.data.count <= ClipboardBlobTransfer.maxBlobBytes {
                let chunks = ClipboardBlobTransfer.chunk(blob.data)
                for chunk in chunks {
                    let body = ClipboardBlobChunkBody(
                        id: request.id,
                        seq: chunk.seq,
                        fin: chunk.fin,
                        hash: chunk.seq == 0 ? blob.hash : nil,
                        mime: chunk.seq == 0 ? blob.mime : nil,
                        payloadBase64: chunk.payloadBase64
                    )
                    guard let data = try? encoder.encode(Envelope(t: EnvelopeType.clipboardBlobChunk, b: body)) else {
                        return
                    }
                    try? await session.sendPlaintext(data)
                }
                DiagnosticsLog.info("clipboard.mac.blob_served id=\(request.id) chunks=\(chunks.count) bytes=\(blob.data.count)")
            } else {
                let body = ClipboardBlobChunkBody(id: request.id, seq: 0, fin: true, payloadBase64: "")
                if let data = try? encoder.encode(Envelope(t: EnvelopeType.clipboardBlobChunk, b: body)) {
                    try? await session.sendPlaintext(data)
                }
                DiagnosticsLog.info("clipboard.mac.blob_not_available id=\(request.id)")
            }
        }
    }

    private func handleClipboardBlobChunk(_ chunk: ClipboardBlobChunkBody) {
        guard chunk.id == pendingClipboardBlobId else { return }
        let outcome = clipboardBlobReassembler.append(
            id: chunk.id,
            seq: chunk.seq,
            fin: chunk.fin,
            hash: chunk.hash,
            mime: chunk.mime,
            payloadBase64: chunk.payloadBase64
        )
        switch outcome {
        case .pending:
            return
        case .complete(let result):
            clipboardHistoryStore?.saveBlob(id: chunk.id, mime: result.mime, data: result.data)
            if let mime = result.mime, mime.hasPrefix("image/") {
                clipboardSync.applyRemoteImage(result.data, mime: mime)
            } else if let text = String(data: result.data, encoding: .utf8) {
                clipboardSync.applyRemoteText(text, hash: ClipboardBlobTransfer.sha256Hex(result.data))
            }
            DiagnosticsLog.info("clipboard.mac.blob_received id=\(chunk.id) bytes=\(result.data.count)")
            cancelPendingClipboardBlob(success: true, reason: "complete")
        case .notAvailable:
            DiagnosticsLog.info("clipboard.mac.blob_not_available id=\(chunk.id)")
            cancelPendingClipboardBlob(success: false, reason: "not_available")
        case .hashMismatch:
            DiagnosticsLog.warn("clipboard.mac.blob_hash_mismatch id=\(chunk.id)")
            cancelPendingClipboardBlob(success: false, reason: "hash_mismatch")
        case .invalidChunk:
            DiagnosticsLog.warn("clipboard.mac.blob_invalid_chunk id=\(chunk.id)")
            cancelPendingClipboardBlob(success: false, reason: "invalid_chunk")
        }
    }

    private func cancelPendingClipboardBlob(success: Bool, reason: String) {
        pendingClipboardBlobTimeout?.cancel()
        pendingClipboardBlobTimeout = nil
        guard pendingClipboardBlobId != nil else { return }
        if !success {
            DiagnosticsLog.info("clipboard.mac.blob_request_failed reason=\(reason)")
        }
        pendingClipboardBlobId = nil
        fetchingClipboardBlobId = nil
        pendingClipboardBlobUserInitiated = false
        clipboardBlobReassembler.reset()
        let completion = pendingClipboardBlobCompletion
        pendingClipboardBlobCompletion = nil
        completion?(success)
    }

    private func macNotificationLoop(identity: LocalIdentity, session: SecureSessionHost) async {
        await macNotificationSource.resetBaseline()
        while !Task.isCancelled && currentSession === session {
            if macNotificationSyncEnabled {
                let bodies = await macNotificationSource.poll(sourceDeviceId: identity.deviceId)
                for body in bodies {
                    if let data = try? encoder.encode(Envelope(t: EnvelopeType.notificationPost, b: body)) {
                        do {
                            try await session.sendPlaintext(data)
                            DiagnosticsLog.info("notification.mac.db.sent id=\(body.id) app=\(body.app)")
                        } catch {
                            DiagnosticsLog.error("notification.mac.db.send_failed id=\(body.id)", error)
                        }
                    }
                }
            } else {
                await macNotificationSource.resetBaseline()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func handleSmsMessage(_ message: SmsMessageBody) {
        smsMessages.removeAll { existing in
            existing.id == message.id ||
                (existing.address == message.address &&
                    existing.text == message.text &&
                    existing.direction == message.direction &&
                    abs(existing.ts - message.ts) <= 300)
        }
        smsMessages.insert(message, at: 0)

        DiagnosticsLog.info("sms.mac.message_received id=\(message.id) addressFp=\(Self.fingerprint(message.address)) backfill=\(message.isBackfill)")
        if !message.isBackfill && message.direction == "inbound" {
            if let candidate = VerificationCodeExtractor.extract(
                from: message.text,
                sourceAddress: message.address,
                sourceMessageId: message.id,
                timestamp: message.ts
            ) {
                handleVerificationCode(candidate, message: message)
            } else {
                notificationPresenter.show(
                    NotificationPostBody(
                        id: message.id,
                        sourceDeviceId: message.sourceDeviceId,
                        sourcePlatform: message.sourcePlatform,
                        app: "SMS",
                        bundle: "sms",
                        title: message.address,
                        text: message.text,
                        ts: message.ts
                    )
                )
            }
        }
    }

    private func handleTunnelEnvelope(type: String, plaintext: Data) {
        Task {
            await tunnelManager.handleEnvelope(type: type, plaintext: plaintext)
        }
    }

    // MARK: - Native Xiaomi relay transport (cloud relay)

    // Binds the relay-datagram bridge to this session's send path when the
    // phone is only reachable through the cloud relay. The LAN UDP announcer /
    // cast session stay intact as the fallback; the bridge is only populated on
    // the relay transport. Decision logic lives in LyraRelayTransportGlue
    // (unit-tested); this wires the runtime's state into it.
    private func configureLyraRelayBridge(session: SecureSessionHost, transport: String) {
        guard EdgeLinkInstance.xiaomiIntegrationsEnabled else {
            return
        }
        LyraRelayTransportGlue.configureRelayBridge(
            transport: transport,
            context: relayBridgeGlueContext(sendPlaintext: { try await session.sendPlaintext($0) })
        )
    }

    private func relayBridgeGlueContext(
        sendPlaintext: ((_ data: Data) async throws -> Void)? = nil
    ) -> LyraRelayTransportGlue.Context {
        LyraRelayTransportGlue.Context(
            hasExistingCastSession: { [weak self] in self?.lyraCastTrustSession != nil },
            existingCastSessionIsRelayRouted: { [weak self] in
                self?.lyraCastTrustSession?.isRelayRouted ?? false
            },
            invalidateCastSession: { [weak self] in
                guard let self, let existing = self.lyraCastTrustSession else { return }
                DiagnosticsLog.info("xiaomi.cast.session_invalidated reason=relay_bridge_reconfigured")
                existing.cancel()
                self.lyraCastTrustSession = nil
                self.xiaomiMirrorFlow.notifyChannelReleased()
            },
            stopAnnouncer: { [weak self] in self?.stopLyraRelayNativeTransport() },
            setBridge: { [weak self] in self?.lyraRelayBridge = $0 },
            currentBridge: { [weak self] in self?.lyraRelayBridge },
            setAnnouncer: { [weak self] in self?.lyraRelayAnnouncer = $0 },
            currentAnnouncer: { [weak self] in self?.lyraRelayAnnouncer },
            sendPlaintext: sendPlaintext ?? { _ in },
            relayCallAdvertiseEnabled: {
                UserDefaults.standard.object(forKey: "xiaomiRelayCallAdvertise") as? Bool ?? true
            },
            reportedPhoneMeshPort: { Self.reportedPhoneMeshPort() },
            deviceIdHex: { [weak self] in self?.xiaomiMiShareDiscovery.localDeviceIdHex },
            displayName: { [weak self] in self?.xiaomiMiShareDiscovery.localDisplayName ?? "EdgeLink Mac" },
            log: { DiagnosticsLog.info("xiaomi.relayglue.\($0)") }
        )
    }

    private func stopLyraRelayNativeTransport() {
        lyraRelayAnnouncer?.stop()
        lyraRelayAnnouncer = nil
    }

    // Reproduces the LAN announce dial over the relay-carried mesh pipe so the
    // phone registers this Mac as an online relayCall device (gated the same way
    // as the LAN announcer).
    private func startXiaomiRelayAnnouncerIfEnabled() {
        guard EdgeLinkInstance.xiaomiIntegrationsEnabled else {
            return
        }
        LyraRelayTransportGlue.startRelayAnnouncerIfEnabled(context: relayBridgeGlueContext())
    }

    private static func reportedPhoneMeshPort() -> UInt16? {
        let reported = (UserDefaults.standard.array(forKey: "lyraReportedPhoneMeshPorts") as? [Int]) ?? []
        let ports = reported.compactMap { UInt16(exactly: $0) }
        let ordered = ports.contains(43495) ? [43495] : ports
        return ordered.first
    }

    func enableAdbTunnel() {
        Task {
            do {
                await tunnelManager.setSendHandler { [weak self] data in
                    guard let self else { return }
                    try await self.currentSession?.sendPlaintext(data)
                }
                let port = try await tunnelManager.startLocalForward(
                    targetHost: "127.0.0.1",
                    targetPort: 5555,
                    label: "adb"
                )
                tunnelAdbPort = port
                tunnelStatusText = "隧道已建立，Mac 端 listen port \(port)"
                DiagnosticsLog.info("tunnel.mac.adb_enabled port=\(port)")
            } catch {
                tunnelStatusText = "隧道建立失敗：\(error.localizedDescription)"
                DiagnosticsLog.warn("tunnel.mac.adb_failed error=\(error)")
            }
        }
    }

    func disableAdbTunnel() {
        Task {
            if let port = tunnelAdbPort {
                let tunnels = await tunnelManager.activeTunnels()
                for tunnel in tunnels where tunnel.label == "adb" {
                    await tunnelManager.removeTunnel(tunnelId: tunnel.tunnelId)
                }
            }
            tunnelAdbPort = nil
            tunnelStatusText = ""
            DiagnosticsLog.info("tunnel.mac.adb_disabled")
        }
    }

    private func handleMiLinkStatus(_ status: MiLinkStatusBody) {
        latestMiLinkStatus = status
        if let ports = status.lyraMeshPorts, !ports.isEmpty {
            UserDefaults.standard.set(ports, forKey: "lyraReportedPhoneMeshPorts")
            DiagnosticsLog.info("milink.mac.lyra_mesh_ports ports=\(ports)")
            xiaomiMiShareDiscovery.startMeshAnnouncerOnKnownPhoneEndpoint()
            // Relay-connected: the phone's mesh port may land after the bridge
            // was configured; (re)arm the relay-carried announce dial now.
            startXiaomiRelayAnnouncerIfEnabled()
        }
        autoWarmXiaomiServicesIfNeeded(status)
        reconcileOrphanXiaomiMirrorIfNeeded(status)
        if deferredViewPhoneScreenTask != nil {
            deferredViewPhoneScreenTask?.cancel()
            deferredViewPhoneScreenTask = nil
            DiagnosticsLog.info("xiaomi.mac.screen_route_deferred_resolved reason=milink_status")
            viewPhoneScreen(allowRouteDeferral: false)
        }
        DiagnosticsLog.info(
            "milink.mac.status available=\(status.available) route=\(status.route) " +
                "officialDiscoveryRequired=\(status.officialDiscoveryRequired) " +
                "root=\(status.rootProbeOk) attribution=\(status.attributionProbeOk) " +
                "messenger=\(status.messengerTransportOk) cast=\(status.castServiceOk) " +
                "services=\(status.services?.filter(\.available).count ?? 0)/\(status.services?.count ?? 0) " +
                "preferredRoutes=\(status.preferredRoutes ?? [:]) " +
                "phoneContinuity=\(status.phoneContinuityOk ?? false) " +
                "callRelay=\(status.phoneCallRelayServiceOk ?? false) " +
                "mediaRelayCallback=\(status.phoneMediaRelayCallbackOk ?? false) " +
                "phoneDevices=\(status.phoneRemoteDeviceCount ?? 0) " +
                "mediaRelayCandidates=\(status.phoneMediaRelayCandidateCount ?? 0) " +
                "mirrorScreenRemoteActive=\(status.mirrorScreenRemoteActive ?? false)"
        )
    }

    private func reconcileOrphanXiaomiMirrorIfNeeded(_ status: MiLinkStatusBody) {
        guard status.mirrorScreenRemoteActive == true else {
            orphanXiaomiMirrorStopPending = false
            return
        }
        guard isConnected,
              !isPhoneScreenSessionActive,
              !xiaomiScreenUserStopped,
              !orphanXiaomiMirrorStopPending,
              let session = currentSession else {
            return
        }
        orphanXiaomiMirrorStopPending = true
        DiagnosticsLog.warn(
            "xiaomi.mac.screen_orphan_stop preferredRoute=\(status.preferredRoutes?["screen"] ?? "unknown") " +
                "reason=phone_mirror_active_without_local_session"
        )
        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.screenStop, b: EmptyBody()))
                try await session.sendPlaintext(data)
                DiagnosticsLog.info("xiaomi.mac.screen_orphan_stop_sent")
                await MainActor.run {
                    self.xiaomiMiLinkCommandStatus = String(localized: "小米鏡像已停止")
                }
            } catch {
                DiagnosticsLog.error("xiaomi.mac.screen_orphan_stop_failed", error)
                await MainActor.run {
                    self.orphanXiaomiMirrorStopPending = false
                }
            }
        }
    }

    private func handleMiLinkFrame(_ frame: MiLinkFrameBody) {
        latestMiLinkFrame = frame
        if frame.route == "xiaomi.mirror.cast" {
            do {
                guard let data = Data(base64Encoded: frame.dataBase64) else {
                    throw XiaomiMirrorCastFrameError.invalidBase64
                }
                let configuration = try XiaomiMirrorScreenConfiguration.decodeOfficialFrame(data)
                screenSession.handleXiaomiMirrorScreenConfiguration(configuration)
            } catch {
                DiagnosticsLog.error("milink.mac.xiaomi_cast_frame_decode_failed", error)
            }
        }
        DiagnosticsLog.info(
            "milink.mac.frame_received clientNo=\(frame.clientNo) seq=\(frame.sequence) " +
                "bytes=\(frame.bytes) hasNext=\(frame.hasNext) route=\(frame.route)"
        )
    }

    private func sendXiaomiMirrorCloudflareDatagram(_ packet: Data, sessionId: String) {
        if xiaomiMirrorTurnSession.isActive(for: sessionId) {
            xiaomiMirrorTurnSession.send(packet)
            return
        }
        guard let session = currentSession, isConnected else {
            return
        }
        xiaomiMirrorCloudflareDatagramsSent += 1
        let sentCount = xiaomiMirrorCloudflareDatagramsSent
        let body = MiLinkMirrorMediaBody(
            sessionId: sessionId,
            direction: "mac_to_android",
            kind: "rtp",
            dataBase64: packet.base64EncodedString(),
            bytes: packet.count,
            ts: Int64(Date().timeIntervalSince1970)
        )
        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.miLinkMirrorMedia, b: body))
                try await session.sendPlaintext(data)
                if sentCount == 1 || sentCount % 500 == 0 {
                    DiagnosticsLog.info(
                        "xiaomi.mirror.cloudflare.datagram_out sessionId=\(sessionId) " +
                            "count=\(sentCount) bytes=\(packet.count)"
                    )
                }
            } catch {
                DiagnosticsLog.warn(
                    "xiaomi.mirror.cloudflare.datagram_send_failed sessionId=\(sessionId) count=\(sentCount)"
                )
            }
        }
    }

    private func sendXiaomiMirrorCloudflareDatagramBatch(_ packets: [Data], sessionId: String) {
        if xiaomiMirrorTurnSession.isActive(for: sessionId) {
            for packet in packets {
                xiaomiMirrorTurnSession.send(packet)
            }
            return
        }
        guard let session = currentSession, isConnected, !packets.isEmpty else {
            return
        }
        if packets.count == 1, let packet = packets.first {
            sendXiaomiMirrorCloudflareDatagram(packet, sessionId: sessionId)
            return
        }
        var packed = Data()
        packed.reserveCapacity(packets.reduce(0) { $0 + $1.count + 2 })
        for packet in packets {
            packed.append(UInt8(packet.count >> 8 & 0xFF))
            packed.append(UInt8(packet.count & 0xFF))
            packed.append(packet)
        }
        xiaomiMirrorCloudflareDatagramsSent += UInt64(packets.count)
        let sentCount = xiaomiMirrorCloudflareDatagramsSent
        let body = MiLinkMirrorMediaBody(
            sessionId: sessionId,
            direction: "mac_to_android",
            kind: "rtp_batch",
            dataBase64: packed.base64EncodedString(),
            bytes: packed.count,
            ts: Int64(Date().timeIntervalSince1970)
        )
        Task {
            do {
                let data = try encoder.encode(Envelope(t: EnvelopeType.miLinkMirrorMedia, b: body))
                try await session.sendPlaintext(data)
                if sentCount % 500 < packets.count {
                    DiagnosticsLog.info(
                        "xiaomi.mirror.cloudflare.datagram_out sessionId=\(sessionId) " +
                            "count=\(sentCount) bytes=\(packed.count) batch=\(packets.count)"
                    )
                }
            } catch {
                DiagnosticsLog.warn(
                    "xiaomi.mirror.cloudflare.datagram_send_failed sessionId=\(sessionId) count=\(sentCount)"
                )
            }
        }
    }

    private func handleMiLinkMirrorMedia(_ body: MiLinkMirrorMediaBody) {
        xiaomiMirrorRTSPDiagnosticSource.handleCloudflareMirrorMedia(body)
        guard body.kind == "status", let event = body.event else {
            return
        }
        DiagnosticsLog.info("xiaomi.mirror.cloudflare.status_ui sessionId=\(body.sessionId) event=\(event)")
        switch event {
        case "bridge_starting", "local_rtsp_connected":
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像連線中")
        case "bridge_ready":
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像串流準備中")
        case "source_start":
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像串流中")
        case "bridge_failed":
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像橋接失敗")
        case "bridge_stopped", "source_stop":
            if !xiaomiScreenUserStopped {
                xiaomiMiLinkCommandStatus = String(localized: "小米鏡像已停止")
            }
        default:
            break
        }
    }

    private enum XiaomiMirrorCastFrameError: Error {
        case invalidBase64
    }

    private func handleMiLinkCommandResult(_ result: MiLinkCommandResultBody) {
        // Route (a): intercept Xiaomi power topic results carrying battery data
        if result.data["electricQuantity"] != nil {
            handleMiLinkPowerTopic(data: result.data)
        } else if result.command.lowercased().contains("power") {
            DiagnosticsLog.info("battery.mac.milink_power_probe command=\(result.command) data=\(result.data)")
        }
        let isMirrorPending = Self.isPendingMiMirrorCommandResult(result)
        if result.command == "xiaomi.mirror.requestSourceRecovery" {
            if !isPhoneScreenSessionActive {
                xiaomiMiLinkCommandStatus = result.success ? String(localized: "小米鏡像來源已刷新") : String(localized: "小米鏡像來源刷新失敗")
            }
        } else if isMirrorPending {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像啟動中")
        } else {
            xiaomiMiLinkCommandStatus = result.success ? String(localized: "小米服務已接手") : String(localized: "小米服務失敗：\(result.message)")
        }
        let pending = pendingXiaomiScreenFallback
        let elapsedMs = pending?.requestId == result.requestId ? pending?.elapsedMs : nil
        DiagnosticsLog.info(
            "xiaomi.mac.command_result requestId=\(result.requestId) command=\(result.command) " +
                "success=\(result.success) route=\(result.route) " +
                "elapsedMs=\(elapsedMs.map(String.init) ?? "unknown") " +
                "message=\(result.message) data=\(Self.formatDiagnosticsData(result.data))"
        )

        guard let pending, pending.requestId == result.requestId else {
            if result.command == "xiaomi.mirror.startMainDisplay" {
                DiagnosticsLog.warn(
                    "xiaomi.mac.command_result_unmatched requestId=\(result.requestId) command=\(result.command) " +
                        "success=\(result.success) route=\(result.route) data=\(Self.formatDiagnosticsData(result.data))"
                )
                DiagnosticsLog.info(
                    "xiaomi.mac.screen_recovery_suppressed reason=late_result phase=command_result " +
                        "requestId=\(result.requestId) command=\(result.command) route=\(result.route)"
                )
            }
            return
        }

        if pending.fallbackStarted {
            pendingXiaomiScreenFallback = nil
            DiagnosticsLog.warn(
                "xiaomi.mac.command_result_late requestId=\(result.requestId) command=\(result.command) " +
                    "success=\(result.success) route=\(result.route) elapsedMs=\(pending.elapsedMs) " +
                    "message=\(result.message) data=\(Self.formatDiagnosticsData(result.data))"
            )
            return
        }

        pendingXiaomiScreenFallback = nil
        pendingXiaomiScreenFallbackTask?.cancel()
        pendingXiaomiScreenFallbackTask = nil

        if let cloudSessionId = Self.xiaomiMirrorTurnSessionId(from: result) {
            activeXiaomiMirrorCloudflareSessionId = cloudSessionId
            xiaomiMirrorActiveMediaTransport = "turn"
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像連線中")
            xiaomiMirrorRTSPDiagnosticSource.startCloudflareMirrorRTPReceiver(
                sessionId: cloudSessionId,
                lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds,
                reason: "xiaomi_command_result_turn"
            )
            startXiaomiMirrorTurnSession(sessionId: cloudSessionId, reason: "command_result")
            DiagnosticsLog.info(
                "xiaomi.mac.screen_transport_selected transport=turn requestId=\(result.requestId) " +
                    "command=\(pending.command) route=\(pending.route) elapsedMs=\(pending.elapsedMs) " +
                    "sessionId=\(cloudSessionId) data=\(Self.formatDiagnosticsData(result.data))"
            )
            if isMirrorPending {
                return
            }
        } else if let cloudSessionId = Self.xiaomiMirrorCloudflareSessionId(from: result) {
            activeXiaomiMirrorCloudflareSessionId = cloudSessionId
            xiaomiMirrorActiveMediaTransport = "cloudflare"
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像連線中")
            xiaomiMirrorRTSPDiagnosticSource.startCloudflareMirrorRTPReceiver(
                sessionId: cloudSessionId,
                lifetime: Self.xiaomiMirrorRTSPDiagnosticLifetimeSeconds,
                reason: "xiaomi_command_result"
            )
            DiagnosticsLog.info(
                "xiaomi.mac.screen_pending_cloudflare requestId=\(result.requestId) command=\(pending.command) " +
                    "route=\(pending.route) elapsedMs=\(pending.elapsedMs) sessionId=\(cloudSessionId) " +
                    "data=\(Self.formatDiagnosticsData(result.data))"
            )
            if isMirrorPending {
                return
            }
        }

        if Self.xiaomiMirrorLanDirectSelected(from: result) {
            activeXiaomiMirrorCloudflareSessionId = nil
            xiaomiMirrorActiveMediaTransport = "lan_direct"
            xiaomiMirrorTurnSession.stop(reason: "lan_direct_selected")
            xiaomiMirrorRTSPDiagnosticSource.stopCloudflareMirrorRTPReceiver(reason: "lan_direct_selected")
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像連線中")
            DiagnosticsLog.info(
                "xiaomi.mac.screen_transport_selected transport=lan_direct requestId=\(result.requestId) " +
                    "command=\(pending.command) route=\(pending.route) elapsedMs=\(pending.elapsedMs) " +
                    "data=\(Self.formatDiagnosticsData(result.data))"
            )
            if let sourceEndpoint = Self.xiaomiMirrorLanDirectSourceEndpoint(from: result) {
                connectXiaomiMirrorRTSPDiagnosticSource(
                    host: sourceEndpoint.host,
                    port: sourceEndpoint.port,
                    reason: "lan_direct"
                )
            }
            if isMirrorPending {
                return
            }
        }

        if isMirrorPending, let sourceEndpoint = Self.xiaomiMirrorAndroidSourceEndpoint(from: result) {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像連線中")
            DiagnosticsLog.info(
                "xiaomi.mac.screen_pending_active_client requestId=\(result.requestId) command=\(pending.command) " +
                    "route=\(pending.route) elapsedMs=\(pending.elapsedMs) " +
                    "source=\(sourceEndpoint.host):\(sourceEndpoint.port) data=\(Self.formatDiagnosticsData(result.data))"
            )
            connectXiaomiMirrorRTSPDiagnosticSource(
                host: sourceEndpoint.host,
                port: sourceEndpoint.port,
                reason: "xiaomi_pending_android_server"
            )
            return
        }

        if isMirrorPending {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像未完成")
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_no_fallback requestId=\(result.requestId) command=\(pending.command) " +
                    "route=\(pending.route) reason=pending elapsedMs=\(pending.elapsedMs) " +
                    "message=\(result.message) data=\(Self.formatDiagnosticsData(result.data))"
            )
            return
        }

        if result.success {
            hasViewedPhoneScreen = true
            DiagnosticsLog.info(
                "xiaomi.mac.screen_started requestId=\(result.requestId) route=\(result.route) " +
                    "elapsedMs=\(pending.elapsedMs) data=\(Self.formatDiagnosticsData(result.data))"
            )
        } else {
            xiaomiMiLinkCommandStatus = String(localized: "小米鏡像失敗")
            activeXiaomiMirrorCloudflareSessionId = nil
            xiaomiMirrorTurnSession.stop(reason: "command_result_failed")
            xiaomiMirrorRTSPDiagnosticSource.stopCloudflareMirrorRTPReceiver(reason: "command_result_failed")
            DiagnosticsLog.warn(
                "xiaomi.mac.screen_no_fallback requestId=\(result.requestId) command=\(pending.command) " +
                    "route=\(pending.route) reason=result_failed elapsedMs=\(pending.elapsedMs) " +
                    "message=\(result.message) data=\(Self.formatDiagnosticsData(result.data))"
            )
        }
    }

    private static func isPendingMiMirrorCommandResult(_ result: MiLinkCommandResultBody) -> Bool {
        guard result.command == "xiaomi.mirror.startMainDisplay" else {
            return false
        }
        if result.route == "xiaomi.mirror.pending" {
            return true
        }
        guard result.route.hasPrefix("xiaomi.mirror"),
              result.data["fallback"] != "edgelink.screen" else {
            return false
        }
        return result.data["state"] == "pending" ||
            result.data["pending"] == "true" ||
            result.data["providerValue"] == "pending"
    }

    private static func xiaomiMirrorAndroidSourceEndpoint(
        from result: MiLinkCommandResultBody
    ) -> (host: String, port: UInt16)? {
        guard result.command == "xiaomi.mirror.startMainDisplay",
              result.route == "xiaomi.mirror.pending",
              result.data["sourceRole"] == "android_server",
              let rawHost = result.data["sourceListenHost"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty,
              rawHost != "0.0.0.0",
              let rawPort = result.data["sourceListenPort"],
              let portValue = UInt16(rawPort) else {
            return nil
        }
        return (rawHost, portValue)
    }

    private static func xiaomiMirrorCloudflareSessionId(from result: MiLinkCommandResultBody) -> String? {
        guard result.command == "xiaomi.mirror.startMainDisplay",
              result.data["mediaTransport"] == "cloudflare",
              result.data["sourceRole"] == "android_cloud_bridge" || result.data["cloudBridge"] == "true",
              let sessionId = result.data["mirrorSessionId"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionId.isEmpty else {
            return nil
        }
        return sessionId
    }

    private static func xiaomiMirrorTurnSessionId(from result: MiLinkCommandResultBody) -> String? {
        guard result.command == "xiaomi.mirror.startMainDisplay",
              result.data["mediaTransport"] == "turn",
              result.data["sourceRole"] == "android_cloud_bridge" || result.data["cloudBridge"] == "true",
              let sessionId = result.data["mirrorSessionId"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionId.isEmpty else {
            return nil
        }
        return sessionId
    }

    private func startXiaomiMirrorTurnSession(sessionId: String, reason: String) {
        Task { [weak self] in
            guard let self else {
                return
            }
            guard let credential = await self.ensureTurnCredentials(reason: "mirror_turn_\(reason)"),
                  credential.isFresh() else {
                DiagnosticsLog.warn("mirror.turn.dc_failed sessionId=\(sessionId) reason=no_turn_credentials")
                await MainActor.run {
                    self.handleXiaomiMirrorTurnFallbackToWebSocket(sessionId: sessionId, reason: "no_turn_credentials")
                }
                return
            }
            let session = self.currentSession
            self.xiaomiMirrorTurnSession.start(
                sessionId: sessionId,
                iceServers: credential.iceServers,
                sendPlaintext: { data in
                    Task {
                        do {
                            try await session?.sendPlaintext(data)
                        } catch {
                            DiagnosticsLog.warn("mirror.turn.signal_send_failed sessionId=\(sessionId)")
                        }
                    }
                }
            )
        }
    }

    private func handleXiaomiMirrorTurnFallbackToWebSocket(sessionId: String, reason: String) {
        guard activeXiaomiMirrorCloudflareSessionId == sessionId,
              xiaomiMirrorActiveMediaTransport == "turn" else {
            return
        }
        xiaomiMirrorActiveMediaTransport = "cloudflare"
        DiagnosticsLog.warn(
            "xiaomi.mac.screen_media_transport_fallback from=turn to=cloudflare sessionId=\(sessionId) reason=\(reason)"
        )
    }

    private static func xiaomiMirrorLanDirectSelected(from result: MiLinkCommandResultBody) -> Bool {
        result.command == "xiaomi.mirror.startMainDisplay" &&
            result.data["mediaTransport"] == "lan_direct"
    }

    private static func xiaomiMirrorLanDirectSourceEndpoint(
        from result: MiLinkCommandResultBody
    ) -> (host: String, port: UInt16)? {
        guard xiaomiMirrorLanDirectSelected(from: result),
              result.data["sourceRole"] == "android_server",
              let rawHost = result.data["sourceListenHost"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty,
              rawHost != "0.0.0.0",
              let rawPort = result.data["sourceListenPort"],
              let portValue = UInt16(rawPort) else {
            return nil
        }
        return (rawHost, portValue)
    }

    private static func xiaomiScreenRouteCandidate(
        from status: MiLinkStatusBody?,
        preferredRoute: String?
    ) -> String? {
        if preferredRoute?.hasPrefix("xiaomi.") == true {
            return preferredRoute
        }
        return status?.services?.first { service in
            service.category == "screen" &&
                service.available &&
                service.route.hasPrefix("xiaomi.")
        }?.id
    }

    private func autoWarmXiaomiServicesIfNeeded(_ status: MiLinkStatusBody) {
        guard isConnected else {
            return
        }
        let prefersXiaomiMirror =
            Self.xiaomiScreenRouteCandidate(
                from: status,
                preferredRoute: status.preferredRoutes?["screen"]
            )?.hasPrefix("xiaomi.") == true ||
            status.preferredRoutes?["recentApps"]?.hasPrefix("xiaomi.") == true
        if !didAutoQueryXiaomiMirrorDevices, prefersXiaomiMirror {
            didAutoQueryXiaomiMirrorDevices = true
            sendMiLinkCommand(command: "xiaomi.mirror.queryRemoteDevices")
        }
        if !didAutoBindXiaomiDistAudio,
           status.preferredRoutes?["audio"] == "xiaomi.audiomonitor.DistAudioService" {
            didAutoBindXiaomiDistAudio = true
            sendMiLinkCommand(command: "xiaomi.distaudio.bind")
        }
    }

    private func handleVerificationCode(_ candidate: VerificationCodeCandidate, message: SmsMessageBody) {
        latestVerificationCode = candidate
        DiagnosticsLog.info(
            "verification.mac.detected id=\(candidate.id) codeFp=\(Self.fingerprint(candidate.code)) domain=\(candidate.domain ?? "none") addressFp=\(Self.fingerprint(message.address))"
        )

        if verificationCodeAutoCopyEnabled {
            copyVerificationCode(candidate.code, reason: "auto")
        }
        if verificationCodeSystemBridgeEnabled {
            verificationCodeBridge.deliver(candidate)
        }
        notificationPresenter.showVerificationCode(candidate, message: message)
    }

    private func copyVerificationCode(_ code: String, reason: String) {
        clipboardSync.setLocalTextWithoutPublishing(code)
        DiagnosticsLog.info("verification.mac.copied reason=\(reason) codeFp=\(Self.fingerprint(code))")
    }

    private func handleSmsSendResult(_ result: SmsSendResultBody) {
        let pending = pendingSmsSends.removeValue(forKey: result.requestId)
        if result.success {
            smsSendStatus = String(localized: "SMS 已送出佇列")
            if let pending {
                handleSmsMessage(
                    SmsMessageBody(
                        id: "sms:local:\(result.requestId)",
                        sourceDeviceId: localIdentity?.deviceId,
                        sourcePlatform: "macos",
                        address: result.to,
                        text: pending.text,
                        direction: "outbound",
                        isBackfill: false,
                        ts: result.ts
                    )
                )
            }
            DiagnosticsLog.info("sms.mac.send_result requestId=\(result.requestId) success=true toFp=\(Self.fingerprint(result.to))")
        } else {
            let smsErrorMessage = result.error ?? String(localized: "未知錯誤")
            smsSendStatus = String(localized: "SMS 失敗：\(smsErrorMessage)")
            DiagnosticsLog.warn("sms.mac.send_result requestId=\(result.requestId) success=false error=\(result.error ?? "unknown")")
        }
    }

    private func handlePhoneCallStatus(_ status: PhoneCallStatusBody) {
        forwardCallStatusToAgent(status)
        if status.callId == "all" {
            incomingCallPresenter.endAll(reason: .remoteEnded)
            phoneCallStatuses.removeAll()
            incomingPhoneCallLabel = ""
            if isPhoneCallActive || callHandoff.turn != nil || genericCallAudioSession != nil {
                stopPhoneCallRelayAudio(reason: "phone_call_status_all_ended")
            }
            isPhoneCallActive = false
            phoneCallStatus = String(localized: "通話已結束")
            DiagnosticsLog.info("phone.mac.call_status_all reason=\(status.reason) state=\(status.state)")
            mirrorCallTrigger.handleCallStatus(state: "all", ongoingCallCount: 0, callId: nil)
            return
        }

        let caller = Self.phoneCallCallerLabel(status)
        switch status.state {
        case "ringing":
            phoneCallStatuses[status.callId] = status
            incomingPhoneCallLabel = caller
            phoneCallStatus = String(localized: "手機來電：\(caller)")
            incomingCallPresenter.reportIncomingCall(status)
        case "active", "dialing", "connecting", "held":
            phoneCallStatuses[status.callId] = status
            if status.state == "active", !incomingCallPresenter.wasAnsweredByIncomingUI(callId: status.callId) {
                incomingCallPresenter.endCall(status, reason: .answeredElsewhere)
            }
            incomingPhoneCallLabel = ""
            isPhoneCallActive = true
            phoneCallStatus = Self.localizedPhoneCallStatus(status, caller: caller)
        case "disconnected", "disconnecting", "ended":
            phoneCallStatuses.removeValue(forKey: status.callId)
            incomingCallPresenter.endCall(status, reason: .remoteEnded)
            if incomingPhoneCallLabel == caller {
                incomingPhoneCallLabel = ""
            }
            if phoneCallStatuses.isEmpty {
                if isPhoneCallActive || callHandoff.turn != nil || genericCallAudioSession != nil {
                    stopPhoneCallRelayAudio(reason: "phone_call_status_\(status.state)")
                }
                isPhoneCallActive = false
                phoneCallStatus = String(localized: "通話已結束")
            }
        default:
            phoneCallStatuses[status.callId] = status
        }
        DiagnosticsLog.info(
            "phone.mac.call_status callId=\(status.callId) state=\(status.state) " +
                "direction=\(status.direction ?? "unknown") canAnswer=\(status.canAnswer) reason=\(status.reason)"
        )
        mirrorCallTrigger.handleCallStatus(
            state: status.state, ongoingCallCount: phoneCallStatuses.count, callId: status.callId
        )
    }

    private func handleIncomingCallUIAnswer(callId: String) {
        incomingPhoneCallLabel = ""
        phoneCallStatus = String(localized: "接聽手機來電中")
        _ = answerPhoneCall()
        // Official relay semantics: answering on this Mac sends
        // relay://operate(0) so the phone marks the call RELAY_ANSWERED
        // (audio routing) and pins us via saveDeviceAnswered — the only
        // exemption from its 2/4/11 relay type filter (2026-09-05).
        if let handle = phoneCallStatuses[callId]?.handle, !handle.isEmpty {
            LyraRelayCallSession.noteIncomingCallAnswered(address: handle)
        }
        DiagnosticsLog.info("phone.mac.incoming_ui_answer callId=\(callId)")
    }

    private func handleIncomingCallUIHangUp(callId: String) {
        incomingPhoneCallLabel = ""
        phoneCallStatus = String(localized: "拒接手機來電中")
        _ = hangUpPhoneCall()
        DiagnosticsLog.info("phone.mac.incoming_ui_hangup callId=\(callId)")
    }

    private func handlePhoneActionResult(_ result: PhoneActionResultBody) {
        agentBridge?.sendControl([
            "event": "action_result",
            "action": result.action,
            "ok": result.success,
            "error": result.error ?? NSNull()
        ])
        let pendingAction = pendingPhoneActions.removeValue(forKey: result.requestId)
        let quietOnSuccess = quietPhoneActionRequestIds.remove(result.requestId) != nil
        if finishHandoffRequest(result.requestId, success: result.success) { return }
        if result.requestId == phoneRelayDebugDialRequestID && !result.success {
            phoneRelayDebugDialError = result.error ?? "unknown"
        }
        if result.success {
            if result.action == "dial" || result.action == "answer" {
                isPhoneCallActive = true
            }
            if result.action == "hangup" {
                let isRemoteHangup = pendingAction == nil
                stopPhoneCallRelayAudio(reason: isRemoteHangup ? "remote_phone_hangup" : "phone_action_result_hangup")
                isPhoneCallActive = false
                phoneCallStatus = isRemoteHangup
                    ? String(localized: "通話已結束")
                    : Self.localizedPhoneActionSent(result.action)
                DiagnosticsLog.info(
                    "phone.mac.action_result requestId=\(result.requestId) action=\(result.action) " +
                        "success=true remoteHangup=\(isRemoteHangup)"
                )
                return
            }
            if !quietOnSuccess {
                phoneCallStatus = Self.localizedPhoneActionSent(result.action)
            }
            DiagnosticsLog.info("phone.mac.action_result requestId=\(result.requestId) action=\(result.action) success=true")
        } else {
            if result.action == "dial" || result.action == "answer" {
                stopPhoneCallRelayAudio(reason: "phone_action_failed_\(result.action)")
                isPhoneCallActive = false
            }
            let phoneActionError = result.error ?? String(localized: "未知錯誤")
            phoneCallStatus = Self.localizedPhoneActionFailureMessage(result.action, error: phoneActionError)
            DiagnosticsLog.warn(
                "phone.mac.action_result requestId=\(result.requestId) action=\(result.action) success=false error=\(result.error ?? "unknown")"
            )
        }
    }

    private func stopPhoneCallRelayAudio(reason: String) {
        stopGenericCallAudio(reason: reason)
        phoneRelayAudioController.stopDownlink(reason: reason)
        stopPhoneRelaySession(reason: reason)
        stopPhoneRelayProbe(reason: reason)
        phoneRelayProbe.stopExternalSourceRTP(reason: reason)
        callRelayCloudflareBridge.stop(reason: reason)
        activePhoneRelaySessionId = nil
        phoneRelaySourceSequence = 0
        phoneRelaySourceSendFailed = false
        // Reset the driver's throttle/flags only: event 25 (call stop) is
        // owned by the driver's terminal-status path, and this also runs on
        // transport_interrupted mid-call, where the secure session is gone
        // and the phone couldn't receive a stop event anyway.
        mirrorCallTrigger.reset()
    }

    private func handleAndroidMicStatus(_ status: AndroidMicStatusBody) {
        let source = status.sourceName ?? status.source.map(String.init) ?? "unknown"
        if status.active {
            androidMicRelayArmed = true
            if phoneRelaySessionRunning {
                DiagnosticsLog.info(
                    "mic.mac.android_probe_skipped source=\(source) reason=phone_relay_session_running"
                )
            } else {
                ensurePhoneRelayProbeEnabled(reason: "android_mic_\(source)")
                phoneRelayProbe.armSourceRTP(reason: "android_mic_\(source)")
            }
            DiagnosticsLog.info(
                "mic.mac.android_active source=\(source) count=\(status.activeRecordingCount) " +
                    "session=\(status.sessionId.map(String.init) ?? "none") reason=\(status.reason)"
            )
        } else {
            if androidMicRelayArmed {
                stopPhoneRelayProbe(reason: "android_mic_inactive")
            }
            androidMicRelayArmed = false
            DiagnosticsLog.info("mic.mac.android_inactive reason=\(status.reason)")
        }
    }

    private func handleBatteryStatus(_ status: BatteryStatusBody, source: String) {
        guard status.ts >= phoneBatteryLatestTs else { return }
        phoneBatteryLatestTs = status.ts
        phoneBatteryLevel = status.level
        phoneBatteryCharging = status.charging
        phoneBatterySource = source
    }

    // Truthful keyguard state pushed by the EdgeLink Android app
    // (KeyguardManager) — duo.screen status polls lie on om1, so the mirror
    // lock mask falls back to this. Freshness-gated: a stale report must not
    // outvote the live duo.screen flow.
    private var phoneLockStateReport: (locked: Bool, at: Date)?

    private func handlePhoneLockState(_ body: PhoneLockStateBody) {
        phoneLockStateReport = (body.locked, Date())
        macTrustManager.externalLockState = { [weak self] in
            guard let report = self?.phoneLockStateReport,
                  Date().timeIntervalSince(report.at) < 120 else { return nil }
            return (locked: report.locked, at: report.at)
        }
        macTrustManager.notifyExternalLockState(locked: body.locked)
        DiagnosticsLog.info("phone.mac.lock_state_rx locked=\(body.locked)")
    }

    private func handleMiLinkPowerTopic(data: [String: String]) {
        guard let levelStr = data["electricQuantity"], let level = Int(levelStr) else { return }
        let chargeStatus = data["chargeStatus"] ?? ""
        let charging = chargeStatus == "charging" || chargeStatus == "full"
        let ts = Int64(Date().timeIntervalSince1970)
        let status = BatteryStatusBody(level: level, charging: charging, plugged: nil, temperature: nil, ts: ts)
        handleBatteryStatus(status, source: "milink")
        DiagnosticsLog.info("battery.mac.milink_power level=\(level) chargeStatus=\(chargeStatus)")
    }

    private static func localizedPhoneActionInProgress(_ action: String) -> String {
        switch action {
        case "dial":
            return String(localized: "撥號中")
        case "answer":
            return String(localized: "接聽中")
        case "hangup":
            return String(localized: "掛斷中")
        case "dtmf":
            return String(localized: "正在傳送按鍵音")
        default:
            return String(localized: "電話操作中")
        }
    }

    private static func localizedPhoneActionFailed(_ action: String) -> String {
        switch action {
        case "dial":
            return String(localized: "撥號失敗")
        case "answer":
            return String(localized: "接聽失敗")
        case "hangup":
            return String(localized: "掛斷失敗")
        case "dtmf":
            return String(localized: "按鍵音傳送失敗")
        default:
            return String(localized: "電話操作失敗")
        }
    }

    private static func localizedPhoneActionSent(_ action: String) -> String {
        switch action {
        case "dial":
            return String(localized: "已送出撥號要求")
        case "answer":
            return String(localized: "已送出接聽要求")
        case "hangup":
            return String(localized: "已送出掛斷要求")
        case "dtmf":
            return String(localized: "已傳送按鍵音")
        default:
            return String(localized: "已送出通話操作要求")
        }
    }

    private static func localizedPhoneActionFailureMessage(_ action: String, error: String) -> String {
        switch action {
        case "dial":
            return String(localized: "撥號失敗：\(error)")
        case "answer":
            return String(localized: "接聽失敗：\(error)")
        case "hangup":
            return String(localized: "掛斷失敗：\(error)")
        case "dtmf":
            return String(localized: "按鍵音傳送失敗：\(error)")
        default:
            return String(localized: "電話操作失敗：\(error)")
        }
    }

    private static func phoneCallCallerLabel(_ status: PhoneCallStatusBody) -> String {
        if let displayName = status.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !displayName.isEmpty {
            return displayName
        }
        if let handle = status.handle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !handle.isEmpty {
            return handle
        }
        return String(localized: "未知號碼")
    }

    private static func localizedPhoneCallStatus(_ status: PhoneCallStatusBody, caller: String) -> String {
        switch status.state {
        case "dialing":
            return String(localized: "手機撥號中：\(caller)")
        case "connecting":
            return String(localized: "手機通話連線中：\(caller)")
        case "held":
            return String(localized: "手機通話保留中：\(caller)")
        case "active":
            return String(localized: "手機通話中：\(caller)")
        default:
            return String(localized: "手機通話：\(caller)")
        }
    }

    private static func fingerprint(_ value: String) -> String {
        DiagnosticsLog.fingerprint(Data(value.utf8))
    }

    private static func formatDiagnosticsData(_ data: [String: String]) -> String {
        if data.isEmpty {
            return "{}"
        }
        return data
            .sorted { lhs, rhs in lhs.key < rhs.key }
            .map { key, value in "\(key)=\(value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " "))" }
            .joined(separator: "|")
    }

    private static func formatSeconds(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private static func formatOptionalSeconds(_ value: Double?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "none"
    }

    private static let macNotificationSyncDefaultsKey = "macNotificationSyncEnabled"
    private static let verificationCodeSystemBridgeDefaultsKey = "verificationCodeSystemBridgeEnabled"
    private static let verificationCodeAutoCopyDefaultsKey = "verificationCodeAutoCopyEnabled"
    private static let lastDialedPhoneNumberDefaultsKey = "lastDialedPhoneNumber"
    private static let phoneRelayEchoCancellationDefaultsKey = "phoneRelayEchoCancellationEnabled"
    private static let photoSyncEnabledDefaultsKey = "photoSyncEnabled"
    private static let phoneRelayProbePeerHostDefaultsKey = "phoneRelayProbePeerHost"
    private static let phoneRelayProbePeerPortDefaultsKey = "phoneRelayProbePeerPort"
    private static let phoneRelayProbePort: UInt16 = 7102
    private static let xiaomiScreenPrimaryRouteDefaultsKey = "xiaomiScreenPrimaryRouteEnabled"
    private static let xiaomiMirrorCloudflareMediaDefaultsKey = "xiaomiMirrorCloudflareMediaEnabled"
    private static let xiaomiMirrorRTSPDiagnosticEnabledDefaultsKey = "xiaomiMirrorRTSPDiagnosticEnabled"
    private static let xiaomiMirrorRTSPDiagnosticPort: UInt16 = 7102
    private static let xiaomiMirrorRTSPDiagnosticLifetimeSeconds: TimeInterval = 1800
    private static let xiaomiScreenRecoveryDelayNanoseconds: UInt64 = 150_000_000
    private static let xiaomiScreenRecoveryHighAttemptWarningThreshold = 3
    private static let xiaomiScreenSourceRecoveryMaxAttempts = 2
    private static let xiaomiScreenSessionRebuildAfterNoFrameSeconds: Double = 18
    private static let xiaomiScreenSessionRebuildAfterNoPacketSeconds: Double = 30
    private static let xiaomiScreenSessionRebuildStartupNoPacketSeconds: Double = 10
    private static let xiaomiScreenSourceRecoveryCooldownSeconds: TimeInterval = 10
    private static let xiaomiScreenSourceRecoveryStartupCooldownSeconds: TimeInterval = 3
    private static let xiaomiScreenSourceRecoveryMinDecodedFrameProgress: UInt64 = 30
    private static let xiaomiScreenIneffectiveSourceRecoveryMaxStreak = 3
    private static let xiaomiScreenStartupDecodedFrameThreshold: UInt64 = 300
    private static let xiaomiScreenSessionRebuildCooldownSeconds: TimeInterval = 45
    private static let xiaomiScreenSessionRebuildTimeoutMs = 12_000
    private static let xiaomiScreenRebuildListenerReadyWaitSeconds: Double = 4
    private static let xiaomiScreenStartListenerReadyWaitSeconds: Double = 2
    private static let xiaomiScreenCastChannelWaitSeconds: Double = 12
    private static let xiaomiScreenUserStopSettleSeconds: TimeInterval = 2
    private static let xiaomiScreenSourceIdleMinMediaStaleSeconds: Double = 5
    private static let xiaomiScreenControlHealthyMaxAgeSeconds: TimeInterval = 15
    private static let xiaomiScreenSourceIdleSuppressionLogIntervalSeconds: TimeInterval = 30
    private static let xiaomiMirrorLanDirectMaxFailureStreak = 2
    private static let xiaomiMirrorLanDirectPenaltySeconds: TimeInterval = 600
    private static let phoneRelayDebugDefaultNumber = "800"
    private static let phoneRelayDebugMaxTimeoutSeconds: TimeInterval = 30

    private static func xiaomiMirrorRTSPDiagnosticEnabled() -> Bool {
        UserDefaults.standard.object(forKey: xiaomiMirrorRTSPDiagnosticEnabledDefaultsKey) as? Bool ?? true
    }

    private static func xiaomiMirrorCloudflareMediaEnabled() -> Bool {
        UserDefaults.standard.object(forKey: xiaomiMirrorCloudflareMediaDefaultsKey) as? Bool ?? true
    }

    private static func phoneRelayProbePeerPort() -> UInt16 {
        let value = UserDefaults.standard.integer(forKey: phoneRelayProbePeerPortDefaultsKey)
        guard value > 0, value <= Int(UInt16.max) else {
            return phoneRelayProbePort
        }
        return UInt16(value)
    }

    private static func phoneRelayAdvertisedHost() -> String? {
        // Same staleness rule as xiaomiMirrorAdvertisedHost: the debug
        // override only applies while it still matches a live interface —
        // a hotspot-era value outlives the hotspot and pushes the phone to
        // a dead LAN candidate (live 2026-09-06 08:31: advertised
        // 10.49.162.116 from an old hotspot while en0 was 10.0.0.191;
        // the phone's probe failed and the downlink fell back to TURN).
        let current = MiLinkPhoneRelayProbe.preferredLocalIPv4Address()
        let override = UserDefaults.standard.string(forKey: "phoneRelayProbeSourceHost")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let current, !current.isEmpty {
            if let override, !override.isEmpty, override != current {
                DiagnosticsLog.info(
                    "phone.mac.relay.advertised_host_override_ignored " +
                        "override=\(override) current=\(current)"
                )
            }
            return current
        }
        return override?.isEmpty == false ? override : nil
    }

    private static func xiaomiMirrorAdvertisedHost() -> String? {
        let current = MiLinkPhoneRelayProbe.preferredLocalIPv4Address()
        let override = UserDefaults.standard.string(forKey: "phoneRelayProbeSourceHost")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let current, !current.isEmpty {
            if let override, !override.isEmpty, override != current {
                DiagnosticsLog.info(
                    "xiaomi.mirror.rtsp.advertised_host_override_ignored " +
                        "override=\(override) current=\(current)"
                )
            }
            return current
        }
        return override?.isEmpty == false ? override : nil
    }
}

enum EdgeLinkConfig {
    static let workerBaseURL = URL(string: "https://edgelink-worker.black-hill-f944.workers.dev")!
    static let relayURL = URL(string: "wss://edgelink-worker.black-hill-f944.workers.dev/v1/connect")!
    static let pairingWebSocketURL = URL(string: "wss://edgelink-worker.black-hill-f944.workers.dev/v1/pair/ws")!
}

private struct PhoneRelayEndpoint {
    let host: String?
    let port: Int
    let sessionId: String?
    let controlPort: Int?
    let lanHost: String?
    let lanPort: Int?
    let lanProbePort: Int?

    init(
        host: String?,
        port: Int,
        sessionId: String? = nil,
        controlPort: Int? = nil,
        lanHost: String? = nil,
        lanPort: Int? = nil,
        lanProbePort: Int? = nil
    ) {
        self.host = host
        self.port = port
        self.sessionId = sessionId
        self.controlPort = controlPort
        self.lanHost = lanHost
        self.lanPort = lanPort
        self.lanProbePort = lanProbePort
    }
}

private struct MacPendingPairing {
    let hostId: String
    let clientId: String
    let hostPkBase64: String
    let clientPkBase64: String
    let hostName: String
    let clientName: String
    let clientPublicKey: Data

    func confirmRequest() -> PairConfirmRequest {
        PairConfirmRequest(
            role: "host",
            hostId: hostId,
            clientId: clientId,
            hostPk: hostPkBase64,
            clientPk: clientPkBase64,
            hostName: hostName,
            clientName: clientName
        )
    }
}

private enum PairingRuntimeError: Error {
    case invalidPeerMessage
}

private enum SecureKeepaliveError: Error {
    case receiveLoopEnded
    case pongTimedOut
    case redundantSession
}

final class RelayClockSyncBox: @unchecked Sendable {
    private let lock = NSLock()
    private var offsetMs: Int64?
    private var rttMs: Int64?

    func update(offsetMs: Int64, rttMs: Int64) {
        lock.lock()
        self.offsetMs = offsetMs
        self.rttMs = rttMs
        lock.unlock()
    }

    func snapshot() -> (offsetMs: Int64, rttMs: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        guard let offsetMs, let rttMs else {
            return nil
        }
        return (offsetMs, rttMs)
    }
}


/// Sends envelopes through a secure session strictly in order, from any
/// thread. Bounded: when the session stalls, the oldest queued envelopes are
/// dropped (real-time audio is useless late).
final class SerialEnvelopeSender: @unchecked Sendable {
    private typealias Packet = (revision: UInt64, data: Data)
    private let continuation: AsyncStream<Packet>.Continuation
    private let lock = NSLock()
    private var revision: UInt64 = 0

    init(session: SecureSessionHost, label: String, bufferLimit: Int = 32) {
        var captured: AsyncStream<Packet>.Continuation?
        let stream = AsyncStream<Packet>(bufferingPolicy: .bufferingNewest(bufferLimit)) { captured = $0 }
        continuation = captured!
        Task.detached(priority: .userInitiated) { [weak self] in
            var failures = 0
            for await packet in stream {
                guard let self, packet.revision == self.lock.withLock({ self.revision }) else { continue }
                do {
                    try await session.sendPlaintext(packet.data)
                } catch {
                    failures += 1
                    if failures == 1 || failures % 100 == 0 {
                        DiagnosticsLog.warn("\(label).send_failed count=\(failures) error=\(error)")
                    }
                }
            }
        }
    }

    func send(_ data: Data) {
        continuation.yield((lock.withLock { revision }, data))
    }

    func discardPending() {
        lock.withLock { revision &+= 1 }
    }

    func finish() {
        discardPending()
        continuation.finish()
    }
}


// MARK: - Call agent bridge

/// Forwards AgentCallBridge callbacks (main queue) to the main-actor runtime.
final class AgentBridgeDelegateBox: AgentCallBridgeDelegate {
    weak var runtime: EdgeLinkRuntime?

    init(runtime: EdgeLinkRuntime) {
        self.runtime = runtime
    }

    func agentBridge(_ bridge: AgentCallBridge, didReceive control: [String: Any]) {
        MainActor.assumeIsolated {
            runtime?.handleAgentControl(control)
        }
    }

    func agentBridgeClientChanged(_ bridge: AgentCallBridge, connected: Bool) {
        MainActor.assumeIsolated {
            runtime?.handleAgentClientChanged(connected: connected)
        }
    }
}

extension EdgeLinkRuntime {
    static let agentCallMonitorSpeakerDefaultsKey = "agentCallMonitorSpeaker"

    private func personalAudioRoute() -> DefaultPhoneCallAudioRouteFactory {
        DefaultPhoneCallAudioRouteFactory(echoCancellation: phoneRelayEchoCancellationEnabled)
    }

    var canHandCallToAgent: Bool {
        callHandoff.canHandOff(registered: agentServiceReady, waiting: agentWaiting)
            && callAudioReady && isPhoneCallActive && isConnected
            && agentBridge?.hasClient == true && genericCallAudioSession != nil
    }

    /// Only the local UI can grant the agent an existing personal call.
    func handCallToAgent() {
        guard canHandCallToAgent, callHandoff.request(.handoff) != nil else { return }
        monitorAgentCall = true
        handoffNotice = ""
        muteForHandoff()
    }

    private func muteForHandoff() {
        guard let session = genericCallAudioSession else { return }
        genericCallAudioQueue.async { session.replaceRoute(with: nil) }
        guard let id = sendPhoneAction(action: "mute", quietOnSuccess: true) else {
            takeBackCall()
            return
        }
        callHandoff.awaitMute(id)
        watchHandoffRequest(id)
    }

    /// Revoke the turn before any asynchronous work. In particular, an old
    /// timer or an almost-finished synthesis must not affect a personal call.
    func takeBackCall() {
        guard callHandoff.turn != nil else { return }
        agentMuteTimeout?.cancel()
        agentBridge?.setAudioTurn(nil)
        let restoreMic = callHandoff.phase != .waitingForAudio
        let id = restoreMic && isConnected ? sendPhoneAction(action: "unmute", quietOnSuccess: true) : nil
        callHandoff.takeBack(unmuteRequest: id)
        if let id { watchHandoffRequest(id) }
        agentBridge?.sendControl(["event": "handoff", "owner": "person"])
        if let session = genericCallAudioSession {
            replaceCallRoute(session, factory: personalAudioRoute(), turn: nil)
        }
    }

    private func replaceCallRoute(
        _ session: GenericPhoneCallAudioSession, factory: PhoneCallAudioRouteFactory, turn: String?
    ) {
        genericCallAudioQueue.async { [weak self] in
            let ok = session.replaceRoute(with: factory)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.genericCallAudioSession === session,
                      self.callHandoff.turn == turn else { return }
                if !ok {
                    if turn != nil { self.takeBackCall() }
                    self.handoffNotice = String(localized: "無法啟用 Mac 通話音訊。請使用手機通話。")
                } else if let turn, self.callHandoff.isAgent {
                    self.agentBridge?.sendControl([
                        "event": "handoff", "owner": "agent", "turn": turn,
                        "session": session.sessionId, "mode": self.callHandoff.mode.rawValue
                    ])
                }
            }
        }
    }

    private func watchHandoffRequest(_ id: String) {
        agentMuteTimeout?.cancel()
        agentMuteTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            _ = self?.finishHandoffRequest(id, success: false)
        }
    }

    private func finishHandoffRequest(_ id: String, success: Bool) -> Bool {
        if callHandoff.phase == .unmuting(id) {
            agentMuteTimeout?.cancel()
            callHandoff.takeBack(unmuteRequest: nil)
            if !success {
                handoffNotice = String(localized: "無法確認手機麥克風狀態。請使用 Mac 麥克風。")
            }
            return true
        }
        guard callHandoff.phase == .muting(id) else { return false }
        agentMuteTimeout?.cancel()
        guard success, let session = genericCallAudioSession, let bridge = agentBridge,
              bridge.hasClient, agentServiceReady, let turn = callHandoff.turn,
              callHandoff.confirmMute(id) else {
            takeBackCall()
            handoffNotice = String(localized: "無法確認手機是否已靜音。已恢復本人通話。")
            return true
        }
        bridge.setAudioTurn(turn)
        let route = AgentPhoneCallAudioRouteFactory(
            bridge: bridge, turn: turn,
            makeMonitorSink: monitorAgentCall ? { SpeakerPhoneCallDownlinkSink(sharedEngine: nil) } : nil,
            onDrained: { [weak bridge] in bridge?.sendControl(["event": "uplink_drained", "turn": turn]) }
        )
        replaceCallRoute(session, factory: route, turn: turn)
        return true
    }

    fileprivate func startAgentBridge() {
        let bridge = AgentCallBridge(socketPath: AgentCallBridge.defaultSocketPath())
        let box = AgentBridgeDelegateBox(runtime: self)
        bridge.delegate = box
        do {
            try bridge.start()
            agentBridge = bridge
            agentBridgeDelegateBox = box
        } catch {
            DiagnosticsLog.error("agent.mac.bridge_start_failed", error)
        }
    }

    fileprivate func handleAgentClientChanged(connected: Bool) {
        // A replacement process has no claim to the previous process's call.
        agentServiceReady = false
        agentWaiting = false
        if callHandoff.turn != nil {
            takeBackCall()
            handoffNotice = String(localized: "代理連線中斷。已恢復本人通話。")
        }
        if connected {
            agentBridge?.sendControl(agentStatusObject(event: "hello"))
        }
    }

    fileprivate func agentStatusObject(event: String) -> [String: Any] {
        [
            "event": event,
            "connected": isConnected,
            "callActive": isPhoneCallActive,
            "peerBackend": peerCallAudioBackend ?? "unknown",
            "handoffVersion": 1,
            "agentRegistered": agentServiceReady,
            "agentWaiting": agentWaiting,
            "agentAudio": callHandoff.isAgent,
            "callMode": callHandoff.mode.rawValue,
            "queuedUplinkMs": agentBridge?.queuedUplinkMs ?? 0,
            "dialAllowlistCount": AgentDialAllowlist.current().count
        ]
    }

    fileprivate func forwardCallStatusToAgent(_ status: PhoneCallStatusBody) {
        guard let bridge = agentBridge, bridge.hasClient else { return }
        // No phone number: a fingerprint is enough to tell calls apart.
        bridge.sendControl([
            "event": "call_status",
            "callId": status.callId,
            "state": status.state,
            "direction": status.direction ?? "unknown",
            "handleFp": status.handle.map { Self.fingerprint($0) } ?? NSNull(),
            "reason": status.reason
        ])
    }

    fileprivate func handleAgentControl(_ control: [String: Any]) {
        guard let bridge = agentBridge else { return }
        let op = control["op"] as? String ?? ""
        let id = control["id"] ?? NSNull()
        func reply(_ ok: Bool, _ extra: [String: Any] = [:]) {
            var object: [String: Any] = ["event": "reply", "id": id, "op": op, "ok": ok]
            extra.forEach { object[$0.key] = $0.value }
            bridge.sendControl(object)
        }
        switch op {
        case "status":
            var object = agentStatusObject(event: "reply")
            object["id"] = id
            object["op"] = op
            object["ok"] = true
            bridge.sendControl(object)
        case "register":
            agentServiceReady = control["handoffVersion"] as? Int == 1
            reply(agentServiceReady)
        case "waiting":
            agentWaiting = agentServiceReady && control["ready"] as? Bool == true
            reply(true)
        case "dial", "answer":
            guard agentServiceReady, isConnected, peerUsesGenericCallAudio else {
                reply(false, ["error": "bridge_or_phone_not_ready"])
                return
            }
            guard !isPhoneCallActive, genericCallAudioSession == nil,
                  activePhoneRelaySessionId == nil, callHandoff.phase == .person else {
                reply(false, ["error": "call_in_progress"])
                return
            }
            let number = control["number"] as? String ?? ""
            if op == "dial" && !AgentDialAllowlist.allows(number, list: AgentDialAllowlist.current()) {
                reply(false, ["error": "number_not_allowlisted"])
                return
            }
            guard op == "dial" || phoneCallStatuses.values.contains(where: { $0.state == "ringing" }) else {
                reply(false, ["error": "no_ringing_call"])
                return
            }
            let request = op == "dial" ? dialPhone(number: number) : answerPhoneCall()
            guard request != nil, let turn = callHandoff.request(.direct) else {
                reply(false, ["error": "phone_action_failed"])
                return
            }
            monitorAgentCall = UserDefaults.standard.bool(forKey: Self.agentCallMonitorSpeakerDefaultsKey)
            reply(true, ["turn": turn, "mode": callHandoff.mode.rawValue])
        case "hangup", "dtmf", "clear_uplink", "yield":
            guard callHandoff.owns(control["turn"] as? String) else {
                reply(false, ["error": "not_agent_turn"])
                return
            }
            switch op {
            case "hangup":
                reply(hangUpPhoneCall() != nil)
            case "dtmf":
                let digits = control["digits"] as? String ?? ""
                reply(callHandoff.isAgent && sendPhoneDTMF(sequence: digits) != nil)
            case "yield":
                takeBackCall()
                reply(true)
            default:
                guard let session = genericCallAudioSession, let turn = callHandoff.turn else {
                    reply(false, ["error": "audio_not_ready"])
                    return
                }
                let dropped = bridge.clearUplink()
                genericCallAudioQueue.async {
                    let cleared = session.interruptAgent(turn: turn)
                    DispatchQueue.main.async {
                        reply(cleared, ["droppedMs": dropped / 32])
                    }
                }
            }
        default:
            reply(false, ["error": "unknown_op"])
        }
    }
}
