import AppKit
import DormCastCore
import Foundation

// MARK: - Runtime Snapshot

public struct BroadcastRuntimeStatus: Sendable {
    public var isRunning: Bool
    public var networkAvailable: Bool
    public var audioFailureMessage: String?
    public var connectedCount: Int
    public var syncState: SyncState
    public var audioSnapshot: AudioEngineSnapshot
    public var clients: [ClientSnapshot]
    public var nowPlaying: NowPlayingInfo
    public var hostControl: HostControlState
    public var addressStatus: String
    public var fixedAddressAvailable: Bool
    public var joinURL: String
    public var ipJoinURL: String
    public var tailnetJoinURL: String?
    public var tailnetAvailable: Bool = true
    public var conflictingAudioMixers: [String]

    public static let idle = BroadcastRuntimeStatus(
        isRunning: false,
        networkAvailable: true,
        audioFailureMessage: nil,
        connectedCount: 0,
        syncState: .initial,
        audioSnapshot: .idle,
        clients: [],
        nowPlaying: .empty,
        hostControl: .disabled,
        addressStatus: "未广播",
        fixedAddressAvailable: false,
        joinURL: "",
        ipJoinURL: "",
        conflictingAudioMixers: []
    )
}

public struct AudioEnvironmentSnapshot: Sendable {
    public var interfaces: [LanInterfaceInfo]
    public var tailnetAddress: String?
    public var captureDevices: [AudioDeviceChoice]
    public var outputDevices: [AudioDeviceChoice]
    public var defaultOutputDeviceId: String?
    public var conflictingAudioMixers: [String]

    public init(
        interfaces: [LanInterfaceInfo],
        tailnetAddress: String? = nil,
        captureDevices: [AudioDeviceChoice],
        outputDevices: [AudioDeviceChoice],
        defaultOutputDeviceId: String?,
        conflictingAudioMixers: [String] = []
    ) {
        self.interfaces = interfaces
        self.tailnetAddress = tailnetAddress
        self.captureDevices = captureDevices
        self.outputDevices = outputDevices
        self.defaultOutputDeviceId = defaultOutputDeviceId
        self.conflictingAudioMixers = conflictingAudioMixers
    }
}

/// Protocol bridging `DormCastApp` SwiftUI layer to `DormCastCore`.
@MainActor
public protocol DormCastBackend: AnyObject {
    var currentVersion: String { get }

    func discoverEnvironment() async -> AudioEnvironmentSnapshot
    func startBroadcast(options: BroadcastOptions, interface: LanInterfaceInfo) async throws
    func stopBroadcast() async
    func broadcastStatus() async -> BroadcastRuntimeStatus
    func broadcastCover(revision: String) async -> CoverImage?
    func executeHostControl(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double?) async -> HostControlResult

    func configureVolumeDevice(_ deviceId: String?)
    func currentVolume() -> SpeakerVolumeState?
    func requestVolumeLevel(_ level: Float)
    func requestVolumeMute(_ muted: Bool)
    func requestVolumeToggleMute()
    func setHostHardwareCorrectionMs(_ ms: Int)

    func startDiscovery(onChanged: @escaping @MainActor ([DiscoveredLanHost]) -> Void)
    func refreshDiscovery()
    func stopDiscovery()

    func startReceiving(room: SavedReceiverRoom, outputDeviceId: String?, hardwareCorrectionMs: Int) async throws
    func stopReceiving() async
    func setReceiverPaused(_ paused: Bool)
    func setReceiverOutputDevice(_ deviceId: String?)
    func setReceiverHardwareCorrectionMs(_ ms: Int)
    func receiverSnapshot() -> ReceiverSnapshot
    func fetchReceiverCover(revision: String) async -> Data?
    func sendReceiverControl(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double?) async

    func loadSavedRooms() -> [SavedReceiverRoom]
    func saveRoom(_ room: SavedReceiverRoom) -> [SavedReceiverRoom]
    func removeRoom(id: String) -> [SavedReceiverRoom]

    func checkForUpdates(currentVersion: String) async throws -> ReleaseUpdateInfo?
    func exportDiagnosticsData(status: BroadcastRuntimeStatus, options: BroadcastOptions) throws -> Data
    func shutdown() async
}

// MARK: - Live DormCastCore Backend

@MainActor
public final class SystemDormCastBackend: DormCastBackend {
    public let currentVersion: String

    private let nowPlayingService: NowPlayingService
    private let volumeController: SpeakerVolumeController
    private let broadcastHost: BroadcastHost

    private var activeController: HostControlService?
    private var lanDiscovery: LanHostDiscovery?
    private var activeReceiver: NativeTimelineReceiver?
    private var receiverMediaSession: ReceiverMediaSession?
    private var lastRxCoverRevision: String?
    private var lastRxCoverData: Data?

    public init(
        currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.9.4"
    ) {
        self.currentVersion = currentVersion
        let np = NowPlayingService()
        let vol = SpeakerVolumeController()
        self.nowPlayingService = np
        self.volumeController = vol

        let deps = BroadcastHostDependencies(
            makeAudioEngine: { options in
                AudioEngine(
                    frameMs: options.frameMs,
                    captureDeviceId: options.captureDeviceId,
                    outputDeviceId: options.hostPlayback ? options.outputDeviceId : nil,
                    hostPlayback: options.hostPlayback,
                    encodeLocalMonitor: options.hostPlayback
                )
            },
            makeBroadcastServer: { options, interface, audio, controller in
                BroadcastServer(
                    options: options,
                    interface: interface,
                    audio: audio,
                    synchronization: SyncCoordinator(),
                    controller: controller,
                    ownsController: false,
                    identity: JoinIdentityStore.persistent
                )
            },
            makeHostMonitor: { audio, outputDeviceId, sync, hwCorrectionMs in
                HostMonitor(
                    engine: audio,
                    outputDeviceId: outputDeviceId,
                    sync: sync,
                    hardwareCorrectionMs: hwCorrectionMs
                )
            },
            makeHostController: { options in
                HostControlService(
                    options: options,
                    nowPlayingProvider: np,
                    volumeControllerFactory: { _ in vol },
                    ownsVolumeController: false
                )
            },
            setupCaptureRouting: { options, audio, monitor in
                let link = BroadcastVolumeLink(
                    audio: audio,
                    preferredOutputDeviceId: options.outputDeviceId,
                    volumeController: vol,
                    onSoftwareMonitorGainChanged: { [weak monitor] gain in
                        monitor?.setSoftwareGain(gain)
                    }
                )
                link.start()
                return {
                    link.stop()
                }
            },
            validateRoute: { options in
                var resolved = options
                let chosen = try CoreAudioDevices.validateRoute(
                    captureId: options.captureDeviceId,
                    outputId: options.outputDeviceId,
                    hostPlayback: options.hostPlayback
                )
                resolved.captureDeviceId = chosen.id
                return resolved
            },
            isInterfaceAvailable: { nic in
                LanInterface.isAvailable(nic)
            },
            fixedHostName: {
                JoinIdentityStore.persistent.hostName
            }
        )

        self.broadcastHost = BroadcastHost(dependencies: deps)
        np.start()
    }

    public func discoverEnvironment() async -> AudioEnvironmentSnapshot {
        await Task.detached(priority: .userInitiated) {
            let interfaces = LanInterface.discover()
            let captureDevices = CoreAudioDevices.captureDevices()
            let outputDevices = CoreAudioDevices.physicalOutputDevices()
            let defaultOutputId = CoreAudioDevices.defaultOutputDeviceId()
            let mixers = Self.conflictingMixerNames()
            return AudioEnvironmentSnapshot(
                interfaces: interfaces,
                tailnetAddress: LanInterface.discoverTailnet()?.address,
                captureDevices: captureDevices,
                outputDevices: outputDevices,
                defaultOutputDeviceId: defaultOutputId,
                conflictingAudioMixers: mixers
            )
        }.value
    }

    public func startBroadcast(options: BroadcastOptions, interface: LanInterfaceInfo) async throws {
        let controller = HostControlService(
            options: options,
            nowPlayingProvider: nowPlayingService,
            volumeControllerFactory: { [volumeController] _ in volumeController },
            ownsVolumeController: false
        )
        controller.start()
        activeController = controller
        do {
            try await broadcastHost.start(options: options, interface: interface, controller: controller)
        } catch {
            activeController = nil
            await controller.stop()
            throw error
        }
    }

    public func stopBroadcast() async {
        await broadcastHost.stop()
        if let controller = activeController {
            activeController = nil
            await controller.stop()
        }
    }

    public func broadcastStatus() async -> BroadcastRuntimeStatus {
        let running = broadcastHost.isRunning
        let vol = volumeController.current
        let fallbackHostVol = vol.map {
            HostVolumeState(available: true, level: $0.level, muted: $0.muted, deviceName: $0.name)
        } ?? .unavailable

        return BroadcastRuntimeStatus(
            isRunning: running,
            networkAvailable: broadcastHost.networkAvailable,
            audioFailureMessage: broadcastHost.audioFailure?.localizedDescription,
            connectedCount: broadcastHost.connectedCount,
            syncState: broadcastHost.syncState ?? .initial,
            audioSnapshot: running ? broadcastHost.audioSnapshot : .idle,
            clients: broadcastHost.clients,
            nowPlaying: running ? broadcastHost.nowPlaying : nowPlayingService.current,
            hostControl: broadcastHost.hostControl ?? HostControlState(enabled: true, volume: fallbackHostVol),
            addressStatus: running ? broadcastHost.addressStatus : "未广播",
            fixedAddressAvailable: broadcastHost.fixedAddressAvailable,
            joinURL: broadcastHost.joinURL ?? "",
            ipJoinURL: broadcastHost.ipJoinURL ?? "",
            tailnetJoinURL: broadcastHost.tailnetJoinURL,
            tailnetAvailable: broadcastHost.tailnetAvailable,
            conflictingAudioMixers: Self.conflictingMixerNames()
        )
    }

    private static nonisolated func conflictingMixerNames() -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for mixer in CoreAudioDevices.detectConflictingAudioMixers() {
            if seen.insert(mixer.name).inserted {
                names.append(mixer.name)
            }
        }
        return names
    }

    public func broadcastCover(revision: String) async -> CoverImage? {
        if let active = activeController?.cover(revision: revision) {
            return active
        }
        return nowPlayingService.cover(revision: revision)
    }

    public func executeHostControl(
        action: String,
        level: Float?,
        delta: Float?,
        muted: Bool?,
        position: Double? = nil
    ) async -> HostControlResult {
        if let activeController {
            return await activeController.execute(action: action, level: level, delta: delta, muted: muted, position: position)
        }
        return await nowPlayingService.control(action: action, positionSeconds: position)
    }

    // MARK: Volume

    public func configureVolumeDevice(_ deviceId: String?) {
        volumeController.configure(preferredDeviceId: deviceId)
    }

    public func currentVolume() -> SpeakerVolumeState? {
        volumeController.current
    }

    public func requestVolumeLevel(_ level: Float) {
        volumeController.requestLevel(level)
    }

    public func requestVolumeMute(_ muted: Bool) {
        volumeController.requestMute(muted)
    }

    public func requestVolumeToggleMute() {
        volumeController.requestToggleMute()
    }

    public func setHostHardwareCorrectionMs(_ ms: Int) {
        broadcastHost.setHostHardwareCorrectionMs(ms)
    }

    // MARK: Discovery

    public func startDiscovery(onChanged: @escaping @MainActor ([DiscoveredLanHost]) -> Void) {
        if lanDiscovery == nil {
            let discovery = LanHostDiscovery()
            discovery.onChanged = { hosts in
                Task { @MainActor in
                    onChanged(hosts)
                }
            }
            lanDiscovery = discovery
            discovery.start()
            onChanged(discovery.hosts)
        } else {
            lanDiscovery?.refresh()
        }
    }

    public func refreshDiscovery() {
        lanDiscovery?.refresh()
    }

    public func stopDiscovery() {
        lanDiscovery?.stop()
        lanDiscovery = nil
    }

    // MARK: Receiving

    public func startReceiving(room: SavedReceiverRoom, outputDeviceId: String?, hardwareCorrectionMs: Int) async throws {
        await stopReceiving()
        let clampedMs = min(max(hardwareCorrectionMs, 0), 1000)
        let rx = NativeTimelineReceiver(
            room: room,
            outputDeviceId: outputDeviceId,
            hardwareCorrectionMs: clampedMs
        )
        let mediaSession = ReceiverMediaSession()
        mediaSession.bind(receiver: rx)
        rx.onSnapshotChanged = { [weak self, weak rx] snap in
            Task { @MainActor [weak self, weak rx] in
                guard let self, let rx, self.activeReceiver === rx else { return }
                self.receiverMediaSession?.update(
                    snapshot: snap,
                    receiver: rx,
                    coverData: snap.nowPlaying.coverRevision == self.lastRxCoverRevision ? self.lastRxCoverData : nil
                )
            }
        }
        activeReceiver = rx
        receiverMediaSession = mediaSession
        lastRxCoverRevision = nil
        lastRxCoverData = nil
        rx.start()
    }

    public func stopReceiving() async {
        activeReceiver?.onSnapshotChanged = nil
        receiverMediaSession?.clear()
        receiverMediaSession = nil
        lastRxCoverRevision = nil
        lastRxCoverData = nil
        if let rx = activeReceiver {
            activeReceiver = nil
            await rx.stop()
        }
    }

    public func setReceiverPaused(_ paused: Bool) {
        activeReceiver?.setPaused(paused)
    }

    public func setReceiverOutputDevice(_ deviceId: String?) {
        activeReceiver?.setOutputDevice(deviceId)
    }

    public func setReceiverHardwareCorrectionMs(_ ms: Int) {
        activeReceiver?.setHardwareCorrectionMs(min(max(ms, 0), 1000))
    }

    public func receiverSnapshot() -> ReceiverSnapshot {
        guard let rx = activeReceiver else { return .idle }
        let snap = rx.snapshot()
        receiverMediaSession?.update(
            snapshot: snap,
            receiver: rx,
            coverData: snap.nowPlaying.coverRevision == lastRxCoverRevision ? lastRxCoverData : nil
        )
        return snap
    }

    public func fetchReceiverCover(revision: String) async -> Data? {
        guard let rx = activeReceiver else { return nil }
        let data = await rx.fetchCover(revision: revision)
        lastRxCoverRevision = revision
        lastRxCoverData = data
        let snap = rx.snapshot()
        receiverMediaSession?.update(snapshot: snap, receiver: rx, coverData: data)
        return data
    }

    public func sendReceiverControl(
        action: String,
        level: Float?,
        delta: Float?,
        muted: Bool?,
        position: Double? = nil
    ) async {
        await activeReceiver?.sendControl(action: action, level: level, delta: delta, muted: muted, position: position)
    }

    // MARK: Saved Receiver Rooms

    public func loadSavedRooms() -> [SavedReceiverRoom] {
        ReceiverRoomStore.load()
    }

    public func saveRoom(_ room: SavedReceiverRoom) -> [SavedReceiverRoom] {
        ReceiverRoomStore.upsert(room)
        return ReceiverRoomStore.load()
    }

    public func removeRoom(id: String) -> [SavedReceiverRoom] {
        ReceiverRoomStore.remove(roomId: id)
        return ReceiverRoomStore.load()
    }

    // MARK: GitHub Release Update Checker

    public func checkForUpdates(currentVersion: String) async throws -> ReleaseUpdateInfo? {
        let client = GitHubReleaseClient()
        return try await client.check(currentVersion: currentVersion)
    }

    // MARK: Diagnostics Export

    public func exportDiagnosticsData(status: BroadcastRuntimeStatus, options: BroadcastOptions) throws -> Data {
        if broadcastHost.isRunning {
            return Data(broadcastHost.diagnosticsJSON().utf8)
        }
        struct IdleDiagnosticsPayload: Encodable {
            let version: String
            let utc: String
            let running: Bool
            let options: BroadcastOptions
            let nowPlaying: NowPlayingInfo
        }
        let payload = IdleDiagnosticsPayload(
            version: currentVersion,
            utc: ISO8601DateFormatter().string(from: Date()),
            running: false,
            options: options,
            nowPlaying: status.nowPlaying
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    public func shutdown() async {
        stopDiscovery()
        await stopReceiving()
        await stopBroadcast()
        volumeController.stop()
        await nowPlayingService.stop()
    }
}
