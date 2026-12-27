import Foundation

/// Helper utilities shared by `/signal` and `/stream` WebSocket sessions.
enum SessionWireHelpers {
    private static let encoder = JSONEncoder()

    static func encodeJSON<T: Encodable>(_ value: T) -> Data? {
        try? encoder.encode(value)
    }

    static func parseJSONObject(_ data: Data, maxDepth: Int = 12) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        guard checkDepth(obj, current: 1, maxDepth: maxDepth),
              let dict = obj as? [String: Any] else {
            throw NSError(domain: "DormCast.Session", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON"])
        }
        return dict
    }

    static func sanitizeName(_ raw: Any?, fallback: String) -> String {
        guard let str = raw as? String else { return fallback }
        let scalars = str.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
        if cleaned.isEmpty { return fallback }
        return String(cleaned.prefix(80))
    }

    private static func checkDepth(_ value: Any, current: Int, maxDepth: Int) -> Bool {
        if current > maxDepth { return false }
        if let dict = value as? [String: Any] {
            for (_, v) in dict {
                if !checkDepth(v, current: current + 1, maxDepth: maxDepth) { return false }
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                if !checkDepth(item, current: current + 1, maxDepth: maxDepth) { return false }
            }
        }
        return true
    }
}

// MARK: - Shared Outgoing Wire Payloads

struct PongWire: Encodable {
    let type = "pong"
    let clientMs: Double
    let serverReceiveMs: Double
    let serverSendMs: Double
}

struct HostStateWire: Encodable {
    let type = "host-state"
    let nowPlaying: NowPlayingInfo
    let hostControl: HostControlState
}

struct ControlResultWire: Encodable {
    let type = "control-result"
    let ok: Bool
    let action: String
    let message: String?
    let hostControl: HostControlState
    let nowPlaying: NowPlayingInfo
}

struct EndedWire: Encodable {
    let type = "ended"
    let message: String
}

struct TimelineSyncWire: Encodable {
    let enabled: Bool
    let targetMs: Double
    let playoutTargetMs: Double
    let desiredMs: Double
    let direction: String
    let referenceDevice: String
    let measuredDevices: Int
    let maximumMs: Double

    init(enabled: Bool, sync: SyncState) {
        self.enabled = enabled
        self.targetMs = sync.targetMs
        self.playoutTargetMs = sync.playoutTargetMs
        self.desiredMs = sync.desiredMs
        self.direction = sync.direction
        self.referenceDevice = sync.referenceDevice
        self.measuredDevices = sync.measuredDevices
        self.maximumMs = sync.maximumMs
    }
}

struct TimelineCompensationWire: Encodable {
    let senderMs: Double
    let plannedMs: Double
    let baselineMs: Double?
    let background: Bool
    let ready: Bool
}

struct SignalWelcomeWire: Encodable {
    let coverToken: String
    let type = "welcome"
    let id: String
    let name: String
    let bufferMs: Int
    let frameMs: Int
    let bitrate: Int
    let sampleRate: Int
    let serverMs: Double
    let syncEnabled: Bool
    let serverCompensation: Bool
    let syncTargetMs: Double
    let timelineStartMs: Int
    let localMonitorOnly: Bool
    let nowPlaying: NowPlayingInfo
    let hostControl: HostControlState
}

struct SignalTimelineWire: Encodable {
    let type = "timeline"
    let serverMs: Double
    let audio: AudioEngineSnapshot
    let nowPlaying: NowPlayingInfo
    let hostControl: HostControlState
    let compensation: TimelineCompensationWire
    let sync: TimelineSyncWire
}

struct SignalAnswerWire: Encodable {
    let type = "answer"
    let sdp: String
}

struct SignalPeerStateWire: Encodable {
    let type = "peer-state"
    let state: String
}

struct SignalCandidateWire: Encodable {
    struct CandidateBody: Encodable {
        let candidate: String
        let sdpMid: String?
        let sdpMLineIndex: UInt16
    }

    let type = "candidate"
    let candidate: CandidateBody
}

/// Bounded FIFO queue for outgoing control/signaling messages on `/signal`.
private final class OutgoingSignalQueue: @unchecked Sendable {
    enum Item {
        case json(Data)
        case pong(clientMs: Double, receivedMs: Double)
    }

    private let lock = NSLock()
    private let capacity: Int
    private var buffer: [Item] = []
    private var completed = false
    private var waiter: CheckedContinuation<Item?, Never>?

    init(capacity: Int = 32) {
        self.capacity = capacity
    }

    @discardableResult
    func enqueue(_ item: Item) -> Bool {
        lock.lock()
        if completed || buffer.count >= capacity {
            lock.unlock()
            return false
        }
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: item)
            return true
        }
        buffer.append(item)
        lock.unlock()
        return true
    }

    func complete() {
        lock.lock()
        completed = true
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(returning: nil)
    }

    func dequeue() async -> Item? {
        await withCheckedContinuation { (cont: CheckedContinuation<Item?, Never>) in
            lock.withLock {
                if !buffer.isEmpty {
                    let first = buffer.removeFirst()
                    cont.resume(returning: first)
                    return
                }
                if completed {
                    cont.resume(returning: nil)
                    return
                }
                waiter = cont
            }
        }
    }
}

/// Browser WebRTC signaling + telemetry session on `/signal`.
public final class ClientSession: ClientSessionProtocol, @unchecked Sendable {
    public let id: String = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()

    private let socket: WebSocketConnection
    private unowned let server: BroadcastServer
    private let lock = NSLock()
    private let outgoing = OutgoingSignalQueue(capacity: 32)
    private let jsonDecoder = JSONDecoder()

    private var _name: String = "浏览器"
    private var _authenticated = false
    private var _background = false
    private var _compensationReady = false
    private var _stopped = false
    private var _peer: ListenerPeer?
    private var _metrics: PeerMetrics?
    private var _baseLatency: Double?
    private var _metricsAt: Double?
    private var _measuredAt: Double?

    private let nic: LanInterfaceInfo
    private let tailnet: Bool

    public init(socket: WebSocketConnection, server: BroadcastServer, nic: LanInterfaceInfo? = nil, tailnet: Bool = false) {
        self.nic = nic ?? server.interface
        self.tailnet = tailnet
        self.socket = socket
        self.server = server
    }

    private var localPreview: Bool {
        let isSameMachine = socket.remoteAddress == nic.address
            || LanInterface.isLocalIPv4(socket.remoteAddress)
        guard isSameMachine else { return false }
        let isProcessTap = (server.options.captureDeviceId ?? "").isEmpty
            || server.options.captureDeviceId == CoreAudioDevices.processTapDeviceId
        return server.options.hostPlayback || isProcessTap
    }

    public var connected: Bool {
        lock.lock()
        let peer = _peer
        lock.unlock()
        return (peer?.connected == true) && !localPreview
    }

    public func snapshot() -> ClientSnapshot {
        lock.lock()
        let name = _name
        let bg = _background
        let peer = _peer
        let metrics = _metrics
        let baseLatency = _baseLatency
        let metricsAt = _metricsAt
        let measuredAt = _measuredAt
        lock.unlock()

        let nowMs = server.nowMs
        return ClientSnapshot(
            id: id,
            name: name,
            state: localPreview ? "主机网页预览" : (tailnet ? "Tailnet · " : "") + (peer?.state ?? "authenticating"),
            localPreview: localPreview,
            background: bg,
            sendDelayMs: peer?.sendDelayMs ?? 0,
            plannedSendDelayMs: peer?.plannedSendDelayMs ?? 0,
            baselineMs: baseLatency,
            metricsAgeMs: metricsAt.map { max(0, nowMs - $0) },
            measurementAgeMs: measuredAt.map { max(0, nowMs - $0) },
            metrics: metrics,
            sentFrames: peer?.sentFrames ?? 0,
            droppedFrames: peer?.droppedFrames ?? 0
        )
    }

    public func pushHostState() {
        lock.lock()
        let auth = _authenticated
        lock.unlock()
        guard auth else { return }
        sendEncodable(HostStateWire(nowPlaying: server.nowPlaying, hostControl: server.hostControl))
    }

    public func enqueue(_ frame: EncodedFrame) {
        lock.lock()
        let peer = _peer
        lock.unlock()
        peer?.enqueue(frame)
    }

    public func end() async {
        sendEncodable(EndedWire(message: "主机已停止广播"))
        outgoing.complete()
    }

    public func run() async {
        var writerTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        defer {
            let peer: ListenerPeer? = lock.withLock {
                _stopped = true
                let p = _peer
                _peer = nil
                return p
            }

            outgoing.complete()
            heartbeatTask?.cancel()
            writerTask?.cancel()
            socket.abort()
            if let peer {
                Task { await peer.dispose() }
            }
        }

        do {
            let helloData = try await socket.receiveText(timeoutSeconds: 5)
            let hello = try SessionWireHelpers.parseJSONObject(helloData)
            let helloType = hello["type"] as? String
            let token = hello["token"] as? String
            guard helloType == "hello", (tailnet && token == "") || server.authenticate(token, tailnet: tailnet) else {
                await socket.close(code: 1008, reason: "加入链接无效，请重新扫码")
                return
            }

            let sanitizedName = SessionWireHelpers.sanitizeName(hello["name"], fallback: "浏览器")
            lock.withLock {
                _name = sanitizedName
                _authenticated = true
            }

            writerTask = Task { [weak self] in
                await self?.writeLoop()
            }

            let initialSync = server.synchronization.state(nowMs: server.nowMs)
            let initialHoldMs = server.options.syncEnabled
                ? min(max(initialSync.playoutTargetMs - 110, 0), 1800)
                : 0

            sendEncodable(
                SignalWelcomeWire(
                    coverToken: server.coverToken(tailnet: tailnet),
                    id: id,
                    name: server.options.name,
                    bufferMs: server.options.bufferMs,
                    frameMs: server.options.frameMs,
                    bitrate: BroadcastOptions.defaultBitrateBps,
                    sampleRate: BroadcastOptions.defaultSampleRate,
                    serverMs: server.nowMs,
                    syncEnabled: server.options.syncEnabled,
                    serverCompensation: true,
                    syncTargetMs: initialSync.targetMs,
                    timelineStartMs: BroadcastOptions.timelineStartMs,
                    localMonitorOnly: localPreview,
                    nowPlaying: server.nowPlaying,
                    hostControl: server.hostControl
                )
            )

            let peer = ListenerPeer(
                nic: nic,
                signalAddress: socket.remoteAddress,
                frameMs: server.options.frameMs,
                initialDelayMs: initialHoldMs
            )
            peer.onSignal = { [weak self] event in
                self?.handlePeerSignal(event)
            }
            lock.withLock {
                _peer = peer
            }

            heartbeatTask = Task { [weak self] in
                await self?.heartbeatLoop()
            }

            // Receive offer within 12s, buffering up to 32 early ICE candidates.
            var earlyCandidates: [[String: Any]] = []
            let negotiateDeadline = DispatchTime.now().uptimeNanoseconds &+ 12_000_000_000
            var offerMsg: [String: Any]
            while true {
                let remaining = Double(negotiateDeadline > DispatchTime.now().uptimeNanoseconds
                    ? negotiateDeadline - DispatchTime.now().uptimeNanoseconds : 0) / 1_000_000_000.0
                if remaining <= 0 { throw WebSocketError.timeout }

                let msgData = try await socket.receiveText(timeoutSeconds: remaining)
                let msg = try SessionWireHelpers.parseJSONObject(msgData)
                let msgType = msg["type"] as? String ?? ""
                if msgType == "candidate" {
                    if earlyCandidates.count < 32 {
                        earlyCandidates.append(msg)
                    }
                } else if msgType == "control" {
                    await handleControl(msg)
                } else if msgType == "ping" {
                    try handlePing(msg)
                } else if msgType == "visibility" {
                    handleVisibility(msg)
                } else {
                    offerMsg = msg
                    break
                }
            }

            guard (offerMsg["type"] as? String) == "offer",
                  let sdp = offerMsg["sdp"] as? String else {
                return
            }

            try await peer.answer(offerSDP: sdp)
            for early in earlyCandidates {
                handleCandidate(early, peer: peer)
            }

            while !Task.isCancelled && socket.isOpen {
                let msgData = try await socket.receiveText(timeoutSeconds: nil)
                let msg = try SessionWireHelpers.parseJSONObject(msgData)
                guard let msgType = msg["type"] as? String else { break }

                switch msgType {
                case "candidate":
                    handleCandidate(msg, peer: peer)
                case "ping":
                    try handlePing(msg)
                case "metrics":
                    if let rawData = msg["data"],
                       let dataBytes = try? JSONSerialization.data(withJSONObject: rawData),
                       let decoded = try? jsonDecoder.decode(PeerMetrics.self, from: dataBytes) {
                        lock.withLock {
                            _metrics = decoded
                            _metricsAt = server.nowMs
                        }
                    }
                case "visibility":
                    handleVisibility(msg)
                case "control":
                    await handleControl(msg)
                case "sync-report":
                    handleSyncReport(msg, peer: peer)
                default:
                    return
                }
            }
        } catch {
            // Connection closed or rejected; cleanup handled in defer.
        }
    }

    // MARK: - Message Handlers

    private func handlePeerSignal(_ event: PeerSignalEvent) {
        switch event {
        case .answer(let sdp):
            sendEncodable(SignalAnswerWire(sdp: sdp))
        case .peerState(let state):
            sendEncodable(SignalPeerStateWire(state: state))
        case .candidate(let candidate, let sdpMid, let sdpMLineIndex):
            sendEncodable(SignalCandidateWire(candidate: .init(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)))
        }
    }

    private func handlePing(_ msg: [String: Any]) throws {
        guard let clientMs = (msg["clientMs"] as? NSNumber)?.doubleValue, clientMs.isFinite else {
            throw WebSocketError.protocolViolation("Invalid clock probe")
        }
        if !outgoing.enqueue(.pong(clientMs: clientMs, receivedMs: server.nowMs)) {
            socket.abort()
        }
    }

    private func handleVisibility(_ msg: [String: Any]) {
        let hidden = (msg["hidden"] as? Bool) ?? false
        lock.lock()
        _background = hidden
        lock.unlock()
        server.synchronization.setBackground(id: id, hidden: hidden)
    }

    private func handleControl(_ msg: [String: Any]) async {
        let action = msg["action"] as? String ?? ""
        let level = (msg["level"] as? NSNumber)?.floatValue
        let delta = (msg["delta"] as? NSNumber)?.floatValue
        let muted = msg["muted"] as? Bool
        let position = (msg["position"] as? NSNumber)?.doubleValue
            ?? (msg["positionSeconds"] as? NSNumber)?.doubleValue
        let result = await server.control(action: action, level: level, delta: delta, muted: muted, position: position)
        sendEncodable(
            ControlResultWire(
                ok: result.ok,
                action: result.action,
                message: result.message,
                hostControl: result.state ?? server.hostControl,
                nowPlaying: result.nowPlaying ?? server.nowPlaying
            )
        )
        if result.ok {
            server.notifyHostStateChanged(excludingSessionId: id)
        }
    }

    private func handleCandidate(_ msg: [String: Any], peer: ListenerPeer) {
        guard let c = msg["candidate"] as? [String: Any],
              let cand = c["candidate"] as? String else { return }
        let mid = c["sdpMid"] as? String
        let index = UInt16(clamping: (c["sdpMLineIndex"] as? NSNumber)?.intValue ?? 0)
        try? peer.addCandidate(cand, sdpMid: mid, sdpMLineIndex: index)
    }

    private func handleSyncReport(_ msg: [String: Any], peer: ListenerPeer) {
        guard server.options.syncEnabled,
              let data = msg["data"] as? [String: Any] else { return }
        let playing = (data["playing"] as? Bool) ?? false
        let natural = (data["naturalMs"] as? NSNumber)?.doubleValue ?? .nan
        let uncertainty = (data["uncertaintyMs"] as? NSNumber)?.doubleValue ?? .nan
        let baseline = natural - peer.sendDelayMs

        lock.lock()
        let name = _name
        let bg = _background
        let wasReady = _compensationReady
        lock.unlock()

        var sync: SyncState?
        if server.synchronization.report(
            id: id,
            name: "\(name) · \(id.prefix(4))",
            naturalMs: max(0, baseline),
            uncertaintyMs: uncertainty,
            playing: playing && !localPreview,
            nowMs: server.nowMs
        ) {
            let stableBase = server.synchronization.baseline(id: id)
            lock.lock()
            _baseLatency = stableBase
            _measuredAt = server.nowMs
            lock.unlock()

            if server.synchronization.samples(id: id) >= 3, let stableBase {
                let s = server.synchronization.state(nowMs: server.nowMs)
                sync = s
                peer.setCompensation(s.playoutTargetMs - stableBase)
            }
        } else if !playing {
            lock.lock()
            _compensationReady = false
            lock.unlock()
        }

        server.synchronization.setBackground(id: id, hidden: bg)
        if playing && !wasReady {
            let ready = sendTimeline(precomputed: sync)
            lock.withLock {
                _compensationReady = ready
            }
        }
    }

    private func sendEncodable<T: Encodable>(_ value: T) {
        guard let data = SessionWireHelpers.encodeJSON(value) else { return }
        if !outgoing.enqueue(.json(data)) {
            socket.abort()
        }
    }

    @discardableResult
    private func sendTimeline(precomputed: SyncState? = nil) -> Bool {
        let sync = precomputed ?? server.synchronization.state(nowMs: server.nowMs)
        lock.lock()
        let peer = _peer
        let baseLatency = _baseLatency
        let bg = _background
        lock.unlock()

        let senderMs = peer?.sendDelayMs ?? 0
        let plannedMs = peer?.plannedSendDelayMs ?? 0
        let converged = server.synchronization.samples(id: id) >= 3
            && (peer == nil || abs(senderMs - plannedMs) <= 12)

        sendEncodable(
            SignalTimelineWire(
                serverMs: server.nowMs,
                audio: server.audioSnapshot,
                nowPlaying: server.nowPlaying,
                hostControl: server.hostControl,
                compensation: TimelineCompensationWire(
                    senderMs: senderMs,
                    plannedMs: plannedMs,
                    baselineMs: baseLatency,
                    background: bg,
                    ready: converged
                ),
                sync: TimelineSyncWire(enabled: server.options.syncEnabled, sync: sync)
            )
        )
        return converged
    }

    private func writeLoop() async {
        while let item = await outgoing.dequeue() {
            do {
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
            } catch {
                socket.abort()
                return
            }
        }
        await socket.close(code: 1000, reason: "broadcast ended")
    }

    private func heartbeatLoop() async {
        while !Task.isCancelled && socket.isOpen {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled || !socket.isOpen { break }

            let sync = server.synchronization.state(nowMs: server.nowMs)
            let (baseLatency, peer) = lock.withLock { (_baseLatency, _peer) }

            if server.options.syncEnabled,
               server.synchronization.samples(id: id) >= 3,
               let baseLatency {
                peer?.setCompensation(sync.playoutTargetMs - baseLatency)
            }
            let ready = sendTimeline(precomputed: sync)
            lock.withLock {
                _compensationReady = ready
            }
        }
    }
}
