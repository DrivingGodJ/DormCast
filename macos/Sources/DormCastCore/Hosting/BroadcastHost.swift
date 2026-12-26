import Foundation

public struct BroadcastHostDependencies: Sendable {
    public var makeAudioEngine: @Sendable (BroadcastOptions) throws -> AudioEngineProtocol
    public var makeBroadcastServer: @Sendable (BroadcastOptions, LanInterfaceInfo, AudioEngineProtocol, HostControllerProtocol) throws -> BroadcastServerProtocol
    public var makeHostMonitor: @Sendable (AudioEngineProtocol, String, SyncCoordinatorProtocol, Int) -> HostMonitorProtocol
    public var makeHostController: @Sendable (BroadcastOptions) -> HostControllerProtocol
    public var setupCaptureRouting: (@Sendable (BroadcastOptions, AudioEngineProtocol, HostMonitorProtocol?) -> (@Sendable () -> Void))?
    public var validateRoute: @Sendable (BroadcastOptions) throws -> BroadcastOptions
    public var isInterfaceAvailable: @Sendable (LanInterfaceInfo) -> Bool
    public var fixedHostName: @Sendable () -> String

    public init(
        makeAudioEngine: @escaping @Sendable (BroadcastOptions) throws -> AudioEngineProtocol,
        makeBroadcastServer: @escaping @Sendable (BroadcastOptions, LanInterfaceInfo, AudioEngineProtocol, HostControllerProtocol) throws -> BroadcastServerProtocol,
        makeHostMonitor: @escaping @Sendable (AudioEngineProtocol, String, SyncCoordinatorProtocol, Int) -> HostMonitorProtocol,
        makeHostController: @escaping @Sendable (BroadcastOptions) -> HostControllerProtocol = { options in
            HostControlService(options: options)
        },
        setupCaptureRouting: (@Sendable (BroadcastOptions, AudioEngineProtocol, HostMonitorProtocol?) -> (@Sendable () -> Void))? = nil,
        validateRoute: @escaping @Sendable (BroadcastOptions) throws -> BroadcastOptions = { options in
            try options.validate()
            return options
        },
        isInterfaceAvailable: @escaping @Sendable (LanInterfaceInfo) -> Bool = { _ in true },
        fixedHostName: @escaping @Sendable () -> String = { "dormcast.local" }
    ) {
        self.makeAudioEngine = makeAudioEngine
        self.makeBroadcastServer = makeBroadcastServer
        self.makeHostMonitor = makeHostMonitor
        self.makeHostController = makeHostController
        self.setupCaptureRouting = setupCaptureRouting
        self.validateRoute = validateRoute
        self.isInterfaceAvailable = isInterfaceAvailable
        self.fixedHostName = fixedHostName
    }
}

public enum BroadcastHostError: LocalizedError, Sendable {
    case interfaceUnavailable
    case missingOutputDevice

    public var errorDescription: String? {
        switch self {
        case .interfaceUnavailable:
            return "所选局域网地址已不可用，请刷新网卡列表。"
        case .missingOutputDevice:
            return "电脑发声时需要选择本机真实输出设备。"
        }
    }
}

public final class BroadcastHost: @unchecked Sendable {
    private let dependencies: BroadcastHostDependencies
    private let lifecycleLock = AsyncLifecycleLock()
    private let stateLock = NSLock()

    private var _audio: AudioEngineProtocol?
    private var _server: BroadcastServerProtocol?
    private var _monitor: HostMonitorProtocol?
    private var _controller: HostControllerProtocol?
    private var _routingTeardown: (@Sendable () -> Void)?
    private var _ownsController: Bool = false

    public init(dependencies: BroadcastHostDependencies) {
        self.dependencies = dependencies
    }

    public static var appVersion: String {
        let info = Bundle.main.infoDictionary
        if let short = info?["CFBundleShortVersionString"] as? String, !short.isEmpty {
            return short
        }
        if let build = info?["CFBundleVersion"] as? String, !build.isEmpty {
            return build
        }
        return "1.0.0"
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _server != nil
    }

    public var connectedCount: Int {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.connectedCount ?? 0
    }

    public var joinURL: String? {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.joinURL
    }

    public var ipJoinURL: String? {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.ipJoinURL
    }

    public var tailnetJoinURL: String? {
        stateLock.withLock { _server }?.tailnetJoinURL
    }

    public var tailnetAvailable: Bool {
        stateLock.withLock { _server }?.tailnetAvailable ?? true
    }

    public var addressStatus: String {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.addressStatus ?? "尚未广播"
    }

    public var fixedAddressAvailable: Bool {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.fixedAddressAvailable ?? false
    }

    public var nowPlaying: NowPlayingInfo {
        stateLock.lock()
        let server = _server
        let controller = _controller
        stateLock.unlock()
        return server?.nowPlaying ?? controller?.nowPlaying ?? .empty
    }

    public var hostControl: HostControlState? {
        stateLock.lock()
        let server = _server
        let controller = _controller
        stateLock.unlock()
        return server?.hostControl ?? controller?.controlState
    }

    public var deviceName: String {
        stateLock.lock()
        let audio = _audio
        stateLock.unlock()
        return audio?.deviceName ?? "开始广播后连接默认输出设备"
    }

    public var captureStatus: String {
        stateLock.lock()
        let audio = _audio
        stateLock.unlock()
        return audio?.captureStatus ?? "尚未采集"
    }

    public var peak: Double {
        stateLock.lock()
        let audio = _audio
        stateLock.unlock()
        return audio?.peak ?? 0
    }

    public var networkAvailable: Bool {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        guard let server else { return true }
        return dependencies.isInterfaceAvailable(server.interface)
    }

    public var audioFailure: Error? {
        stateLock.lock()
        let audio = _audio
        stateLock.unlock()
        return audio?.failure
    }

    public var clients: [ClientSnapshot] {
        stateLock.lock()
        let server = _server
        stateLock.unlock()
        return server?.clients ?? []
    }

    public var syncState: SyncState? {
        stateLock.lock()
        let server = _server
        let audio = _audio
        stateLock.unlock()
        guard let server else { return nil }
        return server.synchronization.state(nowMs: audio?.nowMs ?? server.nowMs)
    }

    public var monitorStatus: String {
        stateLock.lock()
        let monitor = _monitor
        stateLock.unlock()
        return monitor?.status ?? "电脑当前仅广播不发声"
    }

    public var audioSnapshot: AudioEngineSnapshot {
        stateLock.lock()
        let audio = _audio
        stateLock.unlock()
        return audio?.snapshot() ?? .idle
    }

    public func start(
        options rawOptions: BroadcastOptions,
        interface: LanInterfaceInfo,
        controller externalController: HostControllerProtocol? = nil
    ) async throws {
        try await lifecycleLock.withLock {
            if isRunning {
                return
            }

            var options = try dependencies.validateRoute(rawOptions)
            if options.hostPlayback {
                options.syncEnabled = true
            }
            try options.validate()

            guard dependencies.isInterfaceAvailable(interface) else {
                throw BroadcastHostError.interfaceUnavailable
            }

            let audio = try dependencies.makeAudioEngine(options)
            audio.encodeLocalMonitor = options.hostPlayback

            let ownsController = (externalController == nil)
            let controller = externalController ?? dependencies.makeHostController(options)
            if ownsController {
                controller.start()
            }

            let server = try dependencies.makeBroadcastServer(options, interface, audio, controller)
            var monitor: HostMonitorProtocol?
            var routingTeardown: (@Sendable () -> Void)?

            do {
                try audio.start()
                try await server.start()

                if options.hostPlayback {
                    guard let outputId = options.outputDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !outputId.isEmpty else {
                        throw BroadcastHostError.missingOutputDevice
                    }
                    let createdMonitor = dependencies.makeHostMonitor(
                        audio,
                        outputId,
                        server.synchronization,
                        options.hostHardwareCorrectionMs
                    )
                    createdMonitor.setHasRemoteListenersProvider { [weak server] in
                        (server?.connectedCount ?? 0) > 0
                    }
                    createdMonitor.start()
                    let existingFrameHandler = audio.onFrameReady
                    audio.onFrameReady = { frame in
                        existingFrameHandler?(frame)
                        createdMonitor.receive(frame)
                    }
                    monitor = createdMonitor
                }

                if let setupRouting = dependencies.setupCaptureRouting {
                    routingTeardown = setupRouting(options, audio, monitor)
                }

                stateLock.withLock {
                    _audio = audio
                    _server = server
                    _monitor = monitor
                    _controller = controller
                    _routingTeardown = routingTeardown
                    _ownsController = ownsController
                }

                AppLog.write("Broadcast started on \(interface.address):\(options.port)", category: "BroadcastHost")
            } catch {
                routingTeardown?()
                monitor?.stop()
                audio.stop()
                await server.stop()
                if ownsController {
                    await controller.stop()
                }
                AppLog.write("Broadcast start failed", error: error, level: .error, category: "BroadcastHost")
                throw error
            }
        }
    }

    public func stop() async {
        await lifecycleLock.withLock {
            let captured: (
                audio: AudioEngineProtocol?,
                server: BroadcastServerProtocol?,
                monitor: HostMonitorProtocol?,
                controller: HostControllerProtocol?,
                routingTeardown: (@Sendable () -> Void)?,
                ownsController: Bool
            ) = stateLock.withLock {
                let value = (_audio, _server, _monitor, _controller, _routingTeardown, _ownsController)
                _audio = nil
                _server = nil
                _monitor = nil
                _controller = nil
                _routingTeardown = nil
                _ownsController = false
                return value
            }

            captured.routingTeardown?()
            captured.monitor?.stop()
            captured.audio?.stop()
            if let server = captured.server {
                await server.stop()
            }
            if captured.ownsController, let controller = captured.controller {
                await controller.stop()
            }
            if captured.server != nil {
                AppLog.write("Broadcast stopped; capture, peers and listener released", category: "BroadcastHost")
            }
        }
    }

    public func setHostHardwareCorrectionMs(_ ms: Int) {
        let monitor = stateLock.withLock { _monitor }
        monitor?.setHardwareCorrectionMs(ms)
    }

    public func diagnosticsJSON() -> String {
        stateLock.lock()
        let audio = _audio
        let server = _server
        let monitor = _monitor
        let controller = _controller
        stateLock.unlock()

        let syncStateValue: SyncState? = server.map {
            $0.synchronization.state(nowMs: audio?.nowMs ?? $0.nowMs)
        }

        let payload = DiagnosticsPayload(
            version: Self.appVersion,
            utc: ISO8601DateFormatter().string(from: Date()),
            running: server != nil,
            endpoint: server?.baseURL,
            tailnetActive: server?.tailnetJoinURL != nil,
            fixedHost: dependencies.fixedHostName(),
            fixedAddressAvailable: server?.fixedAddressAvailable ?? false,
            addressStatus: server?.addressStatus ?? "尚未广播",
            nowPlaying: server?.nowPlaying ?? controller?.nowPlaying ?? .empty,
            hostControl: server?.hostControl ?? controller?.controlState,
            audio: audio?.snapshot(),
            clients: server?.clients ?? [],
            synchronization: syncStateValue,
            hostPlayback: monitor?.snapshot(),
            latencyNote: "RTT / jitter / jitterBuffer are not measured acoustic end-to-end latency."
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return "{}"
    }
}

private struct DiagnosticsPayload: Encodable {
    var version: String
    var utc: String
    var running: Bool
    var endpoint: String?
    var tailnetActive: Bool
    var fixedHost: String
    var fixedAddressAvailable: Bool
    var addressStatus: String
    var nowPlaying: NowPlayingInfo
    var hostControl: HostControlState?
    var audio: AudioEngineSnapshot?
    var clients: [ClientSnapshot]
    var synchronization: SyncState?
    var hostPlayback: HostMonitorSnapshot?
    var latencyNote: String
}

private actor AsyncLifecycleLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await lock()
        do {
            let value = try await body()
            unlock()
            return value
        } catch {
            unlock()
            throw error
        }
    }

    private func lock() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func unlock() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            locked = false
        }
    }
}
