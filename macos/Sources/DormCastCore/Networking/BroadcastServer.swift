import Foundation

/// Hosts the DormCast LAN HTTP + WebSocket broadcast server, mDNS stable `.local` address publisher,
/// WebRTC `/signal` peers, native `/stream` peers, and multi-device synchronization fan-out.
public final class BroadcastServer: BroadcastServerProtocol, @unchecked Sendable {
    public let options: BroadcastOptions
    public let synchronization: SyncCoordinatorProtocol
    public let interface: LanInterfaceInfo

    private let audio: AudioEngineProtocol
    private let controller: HostControllerProtocol
    private let ownsController: Bool
    private let identity: JoinIdentity
    private let tokenBytes: [UInt8]
    private let publisher = StableAddressPublisher()

    private let lock = NSLock()
    private var clientsDict: [String: ClientSessionProtocol] = [:]
    private var tasksDict: [String: Task<Void, Never>] = [:]
    private var httpServer: HttpWebSocketServer?
    private var stopped = false

    public var nowMs: Double { audio.nowMs }
    public var audioSnapshot: AudioEngineSnapshot { audio.snapshot() }
    public var nowPlaying: NowPlayingInfo { controller.nowPlaying }
    public var hostControl: HostControlState { controller.controlState }
    public var addressStatus: String { publisher.status }
    public var fixedAddressAvailable: Bool { publisher.isAvailable }
    internal var joinToken: String { identity.token }

    public var baseURL: String {
        "http://\(interface.address):\(options.port)"
    }

    public var joinURL: String {
        "http://\(identity.hostName):\(options.port)/#join=\(identity.token)"
    }

    public var ipJoinURL: String {
        "\(baseURL)/#join=\(identity.token)"
    }

    public var connectedCount: Int {
        lock.lock()
        let sessions = Array(clientsDict.values)
        lock.unlock()
        return sessions.reduce(0) { $0 + ($1.connected ? 1 : 0) }
    }

    public var clients: [ClientSnapshot] {
        lock.lock()
        let sessions = Array(clientsDict.values)
        lock.unlock()
        return sessions.map { $0.snapshot() }
    }

    public init(
        options: BroadcastOptions,
        interface: LanInterfaceInfo,
        audio: AudioEngineProtocol,
        synchronization: SyncCoordinatorProtocol,
        controller: HostControllerProtocol,
        ownsController: Bool = true,
        identity: JoinIdentity = JoinIdentityStore.persistent
    ) {
        self.options = options
        self.interface = interface
        self.audio = audio
        self.synchronization = synchronization
        self.controller = controller
        self.ownsController = ownsController
        self.identity = identity
        self.tokenBytes = Self.decodeHex(identity.token) ?? []
    }

    public func authenticate(_ token: String?) -> Bool {
        guard let token, token.count == 64,
              let candidate = Self.decodeHex(token),
              candidate.count == tokenBytes.count,
              !tokenBytes.isEmpty else {
            return false
        }
        var diff: UInt8 = 0
        for (a, b) in zip(candidate, tokenBytes) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    public func control(
        action: String,
        level: Float?,
        delta: Float?,
        muted: Bool?,
        position: Double? = nil
    ) async -> HostControlResult {
        await controller.execute(action: action, level: level, delta: delta, muted: muted, position: position)
    }

    public func notifyHostStateChanged(excludingSessionId: String? = nil) {
        lock.lock()
        let sessions = Array(clientsDict.values)
        lock.unlock()
        for session in sessions where session.id != excludingSessionId {
            session.pushHostState()
        }
    }

    public func start() async throws {
        try options.validate()

        let context = HttpWebSocketServer.RequestHandlerContext(
            authenticate: { [weak self] token in
                self?.authenticate(token) ?? false
            },
            coverProvider: { [weak self] revision in
                self?.controller.cover(revision: revision)
            },
            onSignalWebSocket: { [weak self] ws in
                await self?.runSignalSession(ws)
            },
            onStreamWebSocket: { [weak self] ws in
                await self?.runStreamSession(ws)
            }
        )

        let server = HttpWebSocketServer(
            nic: interface,
            port: options.port,
            identityHostName: identity.hostName,
            handlers: context
        )
        try server.start()

        lock.withLock {
            self.httpServer = server
            self.stopped = false
        }

        _ = await publisher.startAndVerify(
            nic: interface,
            identity: identity,
            port: options.port,
            roomName: options.name
        )

        controller.onStateChanged = { [weak self] in
            self?.notifyHostStateChanged(excludingSessionId: nil)
        }
        controller.start()
        audio.onFrameReady = { [weak self] frame in
            self?.fanOut(frame)
        }
    }

    public func stop() async {
        let stopState: (sessions: [ClientSessionProtocol], tasks: [Task<Void, Never>], server: HttpWebSocketServer?)? = lock.withLock {
            if stopped { return nil }
            stopped = true
            let s = Array(clientsDict.values)
            let t = Array(tasksDict.values)
            let srv = httpServer
            httpServer = nil
            return (s, t, srv)
        }
        guard let stopState else { return }
        let sessions = stopState.sessions
        let tasks = stopState.tasks
        let server = stopState.server

        audio.onFrameReady = nil
        controller.onStateChanged = nil
        if ownsController {
            await controller.stop()
        }
        publisher.dispose()

        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask { await session.end() }
            }
        }

        // Wait up to 800 ms for session writers to deliver the ended notice, then cancel remaining tasks.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for t in tasks { await t.value }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }

        for t in tasks {
            t.cancel()
        }
        server?.stop()
    }

    // MARK: - Internal Session Lifecycle & Audio Fan-Out

    private func fanOut(_ frame: EncodedFrame) {
        lock.lock()
        let sessions = Array(clientsDict.values)
        lock.unlock()
        for session in sessions {
            session.enqueue(frame)
        }
    }

    private func runSignalSession(_ ws: WebSocketConnection) async {
        let session = ClientSession(socket: ws, server: self)
        let task = Task {
            await session.run()
        }
        registerSession(session, task: task)
        await task.value
        unregisterSession(id: session.id)
    }

    private func runStreamSession(_ ws: WebSocketConnection) async {
        let session = TimelineSession(socket: ws, server: self)
        let task = Task {
            await session.run()
        }
        registerSession(session, task: task)
        await task.value
        unregisterSession(id: session.id)
    }

    private func registerSession(_ session: ClientSessionProtocol, task: Task<Void, Never>) {
        lock.lock()
        clientsDict[session.id] = session
        tasksDict[session.id] = task
        lock.unlock()
    }

    private func unregisterSession(id: String) {
        lock.lock()
        clientsDict.removeValue(forKey: id)
        tasksDict.removeValue(forKey: id)
        lock.unlock()
        synchronization.remove(id: id)
    }

    private static func decodeHex(_ hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let hi = hexVal(chars[i]), let lo = hexVal(chars[i + 1]) else {
                return nil
            }
            bytes.append((hi << 4) | lo)
        }
        return bytes
    }

    private static func hexVal(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }
}
