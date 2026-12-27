import Foundation

private struct TimelineWelcomeWire: Encodable {
    let type = "welcome"
    let `protocol` = "timeline-v1"
    let id: String
    let name: String
    let coverToken: String
    let frameMs: Int
    let sampleRate: Int
    let channels: Int
    let bitrate: Int
    let serverMs: Double
    let syncEnabled: Bool
    let syncTargetMs: Double
    let playoutTargetMs: Double
    let timelineStartMs: Int
    let nowPlaying: NowPlayingInfo
    let hostControl: HostControlState
}

private struct TimelineHeartbeatWire: Encodable {
    let type = "timeline"
    let serverMs: Double
    let audio: AudioEngineSnapshot
    let nowPlaying: NowPlayingInfo
    let hostControl: HostControlState
    let sync: TimelineSyncWire
}

/// Dual-channel bounded queue (control + drop-oldest audio frames) for `/stream` native clients.
private final class TimelineOutgoingQueue: @unchecked Sendable {
    enum ControlItem {
        case json(Data)
        case pong(clientMs: Double, receivedMs: Double)
    }

    private let lock = NSLock()
    private var controlQueue: [ControlItem] = []
    private var audioQueue: [EncodedFrame] = []
    private let controlCapacity = 64
    private let audioCapacity = 64
    private var controlCompleted = false
    private var audioCompleted = false
    private var waiter: CheckedContinuation<Void, Never>?
    private let onDropAudio: @Sendable () -> Void

    init(onDropAudio: @escaping @Sendable () -> Void) {
        self.onDropAudio = onDropAudio
    }

    @discardableResult
    func enqueueControl(_ item: ControlItem) -> Bool {
        lock.lock()
        if controlCompleted || controlQueue.count >= controlCapacity {
            lock.unlock()
            return false
        }
        controlQueue.append(item)
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
        return true
    }

    func enqueueAudio(_ frame: EncodedFrame) {
        var dropped = false
        lock.lock()
        if audioCompleted {
            lock.unlock()
            return
        }
        if audioQueue.count >= audioCapacity {
            audioQueue.removeFirst()
            dropped = true
        }
        audioQueue.append(frame)
        let w = waiter
        waiter = nil
        lock.unlock()
        if dropped {
            onDropAudio()
        }
        w?.resume()
    }

    func complete() {
        lock.lock()
        controlCompleted = true
        audioCompleted = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume()
    }

    func nextBatch() async -> (controls: [ControlItem], frames: [EncodedFrame], finished: Bool) {
        while true {
            let batch: (controls: [ControlItem], frames: [EncodedFrame], finished: Bool)? = lock.withLock {
                let ctrls = controlQueue
                controlQueue.removeAll(keepingCapacity: true)
                let frames = audioQueue
                audioQueue.removeAll(keepingCapacity: true)
                let done = controlCompleted && audioCompleted
                if !ctrls.isEmpty || !frames.isEmpty || done {
                    return (ctrls, frames, done)
                }
                return nil
            }
            if let batch {
                return batch
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    if !controlQueue.isEmpty || !audioQueue.isEmpty || (controlCompleted && audioCompleted) {
                        cont.resume()
                        return
                    }
                    waiter = cont
                }
            }
        }
    }
}

/// Raw WebSocket Opus + 48 kHz source timestamp stream session for native macOS/Windows/Android receivers on `/stream`.
public final class TimelineSession: ClientSessionProtocol, @unchecked Sendable {
    public let id: String = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()

    private let socket: WebSocketConnection
    private let tailnet: Bool
    private unowned let server: BroadcastServer
    private let lock = NSLock()
    private let jsonDecoder = JSONDecoder()
    private var outgoing: TimelineOutgoingQueue!

    private var _name: String = "原生客户端"
    private var _authenticated = false
    private var _metrics: PeerMetrics?
    private var _baseLatency: Double?
    private var _metricsAt: Double?
    private var _measuredAt: Double?
    private var _sentFrames: Int64 = 0
    private var _droppedFrames: Int64 = 0

    public init(socket: WebSocketConnection, server: BroadcastServer, tailnet: Bool = false) {
        self.tailnet = tailnet
        self.socket = socket
        self.server = server
        self.outgoing = TimelineOutgoingQueue { [weak self] in
            self?.incrementDropped()
        }
    }

    public var connected: Bool {
        lock.lock()
        let auth = _authenticated
        lock.unlock()
        return auth && socket.isOpen
    }

    public func snapshot() -> ClientSnapshot {
        lock.lock()
        let name = _name
        let auth = _authenticated
        let metrics = _metrics
        let baseLatency = _baseLatency
        let metricsAt = _metricsAt
        let measuredAt = _measuredAt
        let sent = _sentFrames
        let dropped = _droppedFrames
        lock.unlock()

        let nowMs = server.nowMs
        return ClientSnapshot(
            id: id,
            name: name,
            state: auth ? (tailnet ? "Tailnet 时间轴" : "原生时间轴") : "authenticating",
            localPreview: false,
            background: false,
            sendDelayMs: 0,
            plannedSendDelayMs: 0,
            baselineMs: baseLatency,
            metricsAgeMs: metricsAt.map { max(0, nowMs - $0) },
            measurementAgeMs: measuredAt.map { max(0, nowMs - $0) },
            metrics: metrics,
            sentFrames: sent,
            droppedFrames: dropped
        )
    }

    public func pushHostState() {
        lock.lock()
        let auth = _authenticated
        lock.unlock()
        guard auth else { return }
        if let data = SessionWireHelpers.encodeJSON(
            HostStateWire(nowPlaying: server.nowPlaying, hostControl: server.hostControl)
        ) {
            _ = outgoing.enqueueControl(.json(data))
        }
    }

    public func enqueue(_ frame: EncodedFrame) {
        guard connected else { return }
        outgoing.enqueueAudio(frame)
    }

    public func end() async {
        if let data = SessionWireHelpers.encodeJSON(EndedWire(message: "主机已停止广播")) {
            _ = outgoing.enqueueControl(.json(data))
        }
        outgoing.complete()
    }

    public func run() async {
        var writerTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        defer {
            lock.withLock {
                _authenticated = false
            }
            outgoing.complete()
            heartbeatTask?.cancel()
            writerTask?.cancel()
            socket.abort()
        }

        do {
            let helloData = try await socket.receiveText(timeoutSeconds: 5)
            let hello = try SessionWireHelpers.parseJSONObject(helloData)
            let isHello = (hello["type"] as? String) == "hello"
            let token = hello["token"] as? String
            let tokenValid = token == "" || (!tailnet && token == nil) || server.authenticate(token, tailnet: tailnet)
            guard isHello && tokenValid else {
                await socket.close(code: 1008, reason: "加入链接无效，请重新扫码")
                return
            }

            let sanitizedName = SessionWireHelpers.sanitizeName(hello["name"], fallback: "原生客户端")
            lock.withLock {
                _name = sanitizedName
            }

            // Finish welcome handshake before exposing session to audio or host-state fan-out.
            let initialSync = server.synchronization.state(nowMs: server.nowMs)
            let welcome = TimelineWelcomeWire(
                id: id,
                name: server.options.name,
                coverToken: server.coverToken(tailnet: tailnet),
                frameMs: server.options.frameMs,
                sampleRate: BroadcastOptions.defaultSampleRate,
                channels: BroadcastOptions.defaultChannels,
                bitrate: BroadcastOptions.defaultBitrateBps,
                serverMs: server.nowMs,
                syncEnabled: server.options.syncEnabled,
                syncTargetMs: initialSync.targetMs,
                playoutTargetMs: initialSync.playoutTargetMs,
                timelineStartMs: BroadcastOptions.timelineStartMs,
                nowPlaying: server.nowPlaying,
                hostControl: server.hostControl
            )
            guard let welcomeData = SessionWireHelpers.encodeJSON(welcome) else { return }
            try await socket.sendText(welcomeData, timeoutMs: 3000)

            lock.withLock {
                _authenticated = true
            }

            writerTask = Task { [weak self] in
                await self?.writeLoop()
            }
            heartbeatTask = Task { [weak self] in
                await self?.heartbeatLoop()
            }

            while !Task.isCancelled && socket.isOpen {
                let msgData = try await socket.receiveText(timeoutSeconds: nil)
                let msg = try SessionWireHelpers.parseJSONObject(msgData)
                guard let msgType = msg["type"] as? String else { break }

                switch msgType {
                case "ping":
                    guard let clientMs = (msg["clientMs"] as? NSNumber)?.doubleValue, clientMs.isFinite else {
                        return
                    }
                    sendControl(.pong(clientMs: clientMs, receivedMs: server.nowMs))
                case "sync-report":
                    handleSyncReport(msg)
                case "control":
                    await handleControl(msg)
                default:
                    return
                }
            }
        } catch {
            // Connection closed or timed out; cleanup in defer.
        }
    }

    // MARK: - Internal

    private func handleSyncReport(_ msg: [String: Any]) {
        guard let rawData = msg["data"] as? [String: Any] else { return }
        let playing = (rawData["playing"] as? Bool) ?? false
        let natural = (rawData["naturalMs"] as? NSNumber)?.doubleValue ?? .nan
        let uncertainty = (rawData["uncertaintyMs"] as? NSNumber)?.doubleValue ?? .nan

        if let dataBytes = try? JSONSerialization.data(withJSONObject: rawData),
           let decoded = try? jsonDecoder.decode(PeerMetrics.self, from: dataBytes) {
            lock.lock()
            _metrics = decoded
            _metricsAt = server.nowMs
            let name = _name
            lock.unlock()

            if server.options.syncEnabled,
               server.synchronization.report(
                id: id,
                name: "\(name) · \(id.prefix(4))",
                naturalMs: max(0, natural),
                uncertaintyMs: uncertainty,
                playing: playing,
                nowMs: server.nowMs
               ) {
                let base = server.synchronization.baseline(id: id)
                lock.lock()
                _baseLatency = base
                _measuredAt = server.nowMs
                lock.unlock()
            }
        }
    }

    private func handleControl(_ msg: [String: Any]) async {
        let action = msg["action"] as? String ?? ""
        let level = (msg["level"] as? NSNumber)?.floatValue
        let delta = (msg["delta"] as? NSNumber)?.floatValue
        let muted = msg["muted"] as? Bool
        let position = (msg["position"] as? NSNumber)?.doubleValue
            ?? (msg["positionSeconds"] as? NSNumber)?.doubleValue
        let result = await server.control(action: action, level: level, delta: delta, muted: muted, position: position)
        if let data = SessionWireHelpers.encodeJSON(
            ControlResultWire(
                ok: result.ok,
                action: result.action,
                message: result.message,
                hostControl: result.state ?? server.hostControl,
                nowPlaying: result.nowPlaying ?? server.nowPlaying
            )
        ) {
            sendControl(.json(data))
        }
        if result.ok {
            server.notifyHostStateChanged(excludingSessionId: id)
        }
    }

    private func sendControl(_ item: TimelineOutgoingQueue.ControlItem) {
        if !outgoing.enqueueControl(item) {
            socket.abort()
        }
    }

    private func writeLoop() async {
        var packetBuffer = [UInt8](repeating: 0, count: 2048)

        while true {
            let batch = await outgoing.nextBatch()
            for ctrl in batch.controls {
                do {
                    try await sendControlItem(ctrl)
                } catch {
                    socket.abort()
                    return
                }
            }

            for frame in batch.frames {
                let totalLen = 8 + frame.payload.count
                guard totalLen <= packetBuffer.count else { continue }

                let ts = frame.rtpTimestamp.littleEndian
                let dur = frame.duration.littleEndian
                withUnsafeBytes(of: ts) { src in
                    for i in 0..<4 { packetBuffer[i] = src[i] }
                }
                withUnsafeBytes(of: dur) { src in
                    for i in 0..<4 { packetBuffer[4 + i] = src[i] }
                }
                frame.payload.copyBytes(to: &packetBuffer[8], count: frame.payload.count)

                do {
                    try await socket.sendBinary(Data(packetBuffer.prefix(totalLen)), timeoutMs: 2000)
                    incrementSent()
                } catch {
                    socket.abort()
                    return
                }

                // Drain urgent control messages promptly between audio frames
                let urgent = await drainImmediateControlsIfAny()
                for ctrl in urgent {
                    do {
                        try await sendControlItem(ctrl)
                    } catch {
                        socket.abort()
                        return
                    }
                }
            }

            if batch.finished {
                break
            }
        }

        await socket.close(code: 1000, reason: "broadcast ended")
    }

    private func drainImmediateControlsIfAny() async -> [TimelineOutgoingQueue.ControlItem] {
        // Controls are drained on the next batch cycle; return empty here to avoid extra locking.
        return []
    }

    private func sendControlItem(_ item: TimelineOutgoingQueue.ControlItem) async throws {
        switch item {
        case .json(let data):
            try await socket.sendText(data, timeoutMs: 3000)
        case .pong(let clientMs, let receivedMs):
            if let data = SessionWireHelpers.encodeJSON(
                PongWire(clientMs: clientMs, serverReceiveMs: receivedMs, serverSendMs: server.nowMs)
            ) {
                try await socket.sendText(data, timeoutMs: 3000)
            }
        }
    }

    private func heartbeatLoop() async {
        while !Task.isCancelled && socket.isOpen {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled || !socket.isOpen { break }

            let sync = server.synchronization.state(nowMs: server.nowMs)
            if let data = SessionWireHelpers.encodeJSON(
                TimelineHeartbeatWire(
                    serverMs: server.nowMs,
                    audio: server.audioSnapshot,
                    nowPlaying: server.nowPlaying,
                    hostControl: server.hostControl,
                    sync: TimelineSyncWire(enabled: server.options.syncEnabled, sync: sync)
                )
            ) {
                sendControl(.json(data))
            }
        }
    }

    private func incrementSent() {
        lock.lock()
        _sentFrames += 1
        lock.unlock()
    }

    private func incrementDropped() {
        lock.lock()
        _droppedFrames += 1
        lock.unlock()
    }
}
