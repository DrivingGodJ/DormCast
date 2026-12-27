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
    private let tailnetTokenBytes: [UInt8]
    private let tailnetNotices = TailnetDiscovery()
    private let artworkKey = JoinIdentity.randomToken()
    private var tailnetInterface: LanInterfaceInfo?
    private var tailnetServer: HttpWebSocketServer?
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
    public var tailnetJoinURL: String? {
        guard let nic = lock.withLock({ tailnetInterface }) else { return nil }
        return "http://\(nic.address):\(options.port)/"
    }

    public var tailnetAvailable: Bool {
        guard let nic = lock.withLock({ tailnetInterface }) else { return true }
        return LanInterface.discoverTailnet() == nic
    }

    func coverToken(tailnet: Bool) -> String {
        tailnet ? artworkKey : identity.token
    }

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
        self.tailnetTokenBytes = identity.tailnetToken.flatMap(Self.decodeHex) ?? []
    }

    public func authenticate(_ token: String?) -> Bool {
        authenticate(token, tailnet: false)
    }

    func authenticate(_ token: String?, tailnet: Bool) -> Bool {
        if tailnet && options.tailnetEnabled != true { return false }
        let tokenBytes = tailnet ? tailnetTokenBytes : self.tokenBytes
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

    private func makeListener(on nic: LanInterfaceInfo, tailnet: Bool) -> HttpWebSocketServer {
        let context = HttpWebSocketServer.RequestHandlerContext(
            authenticate: { [weak self] token in
                guard let self else { return false }
                return (tailnet && token == self.artworkKey) || self.authenticate(token, tailnet: tailnet)
            },
            coverProvider: { [weak self] revision in
                self?.controller.cover(revision: revision)
            },
            onSignalWebSocket: { [weak self] ws in
                await self?.runSignalSession(ws, nic: nic, tailnet: tailnet)
            },
            onStreamWebSocket: { [weak self] ws in
                await self?.runStreamSession(ws, tailnet: tailnet)
            }
        )

        return HttpWebSocketServer(
            nic: nic,
            port: options.port,
            identityHostName: identity.hostName,
            handlers: context,
            isTailnet: tailnet
        )
    }

    public func start() async throws {
        try options.validate()
        let server = makeListener(on: interface, tailnet: false)
        var tunnel: LanInterfaceInfo?
        if options.tailnetEnabled == true {
            guard let nic = LanInterface.discoverTailnet(), tailnetTokenBytes.count == 32,
                  tailnetTokenBytes != tokenBytes else {
                throw NSError(domain: "DormCast.Tailnet", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "无法确认 Tailscale 网卡，请连接 Tailscale 后刷新，或关闭跨网接收。"
                ])
            }
            tunnel = nic
        }
        let remote = tunnel.map { makeListener(on: $0, tailnet: true) }
        do {
            try server.start()
            try remote?.start()
        } catch {
            server.stop()
            remote?.stop()
            throw error
        }

        lock.withLock {
            self.httpServer = server
            self.tailnetServer = remote
            self.tailnetInterface = tunnel
            self.stopped = false
        }

        if let tunnel {
            tailnetNotices.publish(on: tunnel, host: identity.hostName, port: options.port, name: options.name)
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
        let stopState: (sessions: [ClientSessionProtocol], tasks: [Task<Void, Never>], servers: [HttpWebSocketServer])? = lock.withLock {
            if stopped { return nil }
            stopped = true
            let s = Array(clientsDict.values)
            let t = Array(tasksDict.values)
            let servers = [httpServer, tailnetServer].compactMap { $0 }
            httpServer = nil
            tailnetServer = nil
            tailnetInterface = nil
            return (s, t, servers)
        }
        guard let stopState else { return }
        tailnetNotices.stop()
        let sessions = stopState.sessions
        let tasks = stopState.tasks
        for server in stopState.servers { server.stop() }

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

        // Awaiting task.value in a cancelled task group still waits for a client
        // stuck before hello. Give established sessions time to flush, then cancel.
        for _ in 0..<40 {
            if lock.withLock({ tasksDict.isEmpty }) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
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

    private func runSignalSession(_ ws: WebSocketConnection, nic: LanInterfaceInfo, tailnet: Bool) async {
        await runSession(ClientSession(socket: ws, server: self, nic: nic, tailnet: tailnet), socket: ws)
    }

    private func runStreamSession(_ ws: WebSocketConnection, tailnet: Bool) async {
        await runSession(TimelineSession(socket: ws, server: self, tailnet: tailnet), socket: ws)
    }

    private func runSession(_ session: ClientSessionProtocol, socket: WebSocketConnection) async {
        let task: Task<Void, Never>? = lock.withLock {
            guard !stopped, clientsDict.count < HttpWebSocketServer.maxWebSocketSlots else { return nil }
            let task = Task { await session.run() }
            clientsDict[session.id] = session
            tasksDict[session.id] = task
            return task
        }
        guard let task else {
            await socket.close(code: 1013, reason: "Broadcast unavailable")
            return
        }
        await task.value
        unregisterSession(id: session.id)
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
