import Foundation

public struct EncodedFrame: Sendable {
    public let payload: Data
    public let rtpTimestamp: UInt32
    public let duration: UInt32
    public let capturedAtNs: UInt64
    public let monitorPayload: Data?

    public init(
        payload: Data,
        rtpTimestamp: UInt32,
        duration: UInt32,
        capturedAtNs: UInt64,
        monitorPayload: Data? = nil
    ) {
        self.payload = payload
        self.rtpTimestamp = rtpTimestamp
        self.duration = duration
        self.capturedAtNs = capturedAtNs
        self.monitorPayload = monitorPayload
    }
}

public enum PeerSignalEvent: Sendable {
    case answer(sdp: String)
    case peerState(state: String)
    case candidate(candidate: String, sdpMid: String?, sdpMLineIndex: UInt16)
}

public protocol AudioEngineProtocol: AnyObject, Sendable {
    var encodeLocalMonitor: Bool { get set }
    var nowMs: Double { get }
    var deviceName: String { get }
    var captureStatus: String { get }
    var peak: Double { get }
    var failure: Error? { get }
    var onFrameReady: (@Sendable (EncodedFrame) -> Void)? { get set }

    func setMasterGain(_ gain: Float)
    func snapshot() -> AudioEngineSnapshot
    func start() throws
    func stop()
}

public protocol SyncCoordinatorProtocol: AnyObject, Sendable {
    func report(id: String, name: String, naturalMs: Double, uncertaintyMs: Double, playing: Bool, nowMs: Double) -> Bool
    func baseline(id: String) -> Double?
    func samples(id: String) -> Int
    func remove(id: String)
    func setBackground(id: String, hidden: Bool)
    func setHostLatency(_ valueMs: Double)
    func state(nowMs: Double) -> SyncState
}

public protocol ClientSessionProtocol: AnyObject, Sendable {
    var id: String { get }
    var connected: Bool { get }

    func snapshot() -> ClientSnapshot
    func pushHostState()
    func enqueue(_ frame: EncodedFrame)
    func run() async
    func end() async
}

public protocol ListenerPeerProtocol: AnyObject, Sendable {
    var state: String { get }
    var connected: Bool { get }
    var sentFrames: Int64 { get }
    var droppedFrames: Int64 { get }
    var sendDelayMs: Double { get }
    var plannedSendDelayMs: Double { get }
    var onSignal: (@Sendable (PeerSignalEvent) -> Void)? { get set }

    func setCompensation(_ milliseconds: Double)
    func answer(offerSDP: String) async throws
    func addCandidate(_ candidate: String, sdpMid: String?, sdpMLineIndex: UInt16) throws
    func enqueue(_ frame: EncodedFrame)
    func dispose() async
}

public protocol BroadcastServerProtocol: AnyObject, Sendable {
    var options: BroadcastOptions { get }
    var synchronization: SyncCoordinatorProtocol { get }
    var interface: LanInterfaceInfo { get }
    var nowMs: Double { get }
    var audioSnapshot: AudioEngineSnapshot { get }
    var connectedCount: Int { get }
    var clients: [ClientSnapshot] { get }
    var nowPlaying: NowPlayingInfo { get }
    var hostControl: HostControlState { get }
    var addressStatus: String { get }
    var fixedAddressAvailable: Bool { get }
    var baseURL: String { get }
    var joinURL: String { get }
    var ipJoinURL: String { get }
    var tailnetJoinURL: String? { get }
    var tailnetAvailable: Bool { get }

    func authenticate(_ token: String?) -> Bool
    func control(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double?) async -> HostControlResult
    func notifyHostStateChanged(excludingSessionId: String?)
    func start() async throws
    func stop() async
}

public protocol HostControllerProtocol: AnyObject, Sendable {
    var nowPlaying: NowPlayingInfo { get }
    var controlState: HostControlState { get }
    var onStateChanged: (@Sendable () -> Void)? { get set }

    func cover(revision: String) -> CoverImage?
    func start()
    func stop() async
    func execute(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double?) async -> HostControlResult
}

public protocol NowPlayingProviderProtocol: AnyObject, Sendable {
    var current: NowPlayingInfo { get }
    var onChanged: (@Sendable (NowPlayingInfo) -> Void)? { get set }

    func cover(revision: String) -> CoverImage?
    func start()
    func stop() async
    func triggerRefresh()
    func control(action: String, positionSeconds: Double?) async -> HostControlResult
}

public protocol HostMonitorProtocol: AnyObject, Sendable {
    var status: String { get }

    func snapshot() -> HostMonitorSnapshot
    func receive(_ frame: EncodedFrame)
    func setSoftwareGain(_ gain: Float)
    func setHardwareCorrectionMs(_ ms: Int)
    func setHasRemoteListenersProvider(_ provider: (@Sendable () -> Bool)?)
    func start()
    func stop()
}

public extension HostMonitorProtocol {
    func setSoftwareGain(_ gain: Float) {}
    func setHardwareCorrectionMs(_ ms: Int) {}
    func setHasRemoteListenersProvider(_ provider: (@Sendable () -> Bool)?) {}
}

public protocol TimelineReceiverProtocol: AnyObject, Sendable {
    var room: SavedReceiverRoom { get }

    func start()
    func stop() async
    func setPaused(_ paused: Bool)
    func setOutputDevice(_ deviceId: String?)
    func setHardwareCorrectionMs(_ ms: Int)
    func snapshot() -> ReceiverSnapshot
    func sendControl(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double?) async
    func fetchCover(revision: String) async -> Data?
}

public protocol LanHostDiscoveryProtocol: AnyObject, Sendable {
    var hosts: [DiscoveredLanHost] { get }
    var onChanged: (@Sendable ([DiscoveredLanHost]) -> Void)? { get set }

    func start()
    func refresh()
    func stop()
}

public protocol SpeakerVolumeControllerProtocol: AnyObject, Sendable {
    var current: SpeakerVolumeState? { get }
    var onChanged: (@Sendable (SpeakerVolumeState) -> Void)? { get set }

    func configure(preferredDeviceId: String?)
    func requestLevel(_ level: Float)
    func requestMute(_ muted: Bool)
    func requestToggleMute()
    func stop()
}
