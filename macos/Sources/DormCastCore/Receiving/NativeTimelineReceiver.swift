import AudioToolbox
import COpus
import CoreAudio
import Foundation
import os.lock

public final class NativeTimelineReceiver: NSObject, TimelineReceiverProtocol, @unchecked Sendable {
    public let room: SavedReceiverRoom

    public var onSnapshotChanged: (@Sendable (ReceiverSnapshot) -> Void)?

    private let clientName: String
    private let clock = ReceiverTimelineClock()
    private let pcmBuffer = ReceiverPcmBuffer(capacityFrames: 48_000 * 4)
    private let decoder: ReceiverOpusDecoder?
    private let decodeLock = NSLock()
    private var decodedPcm = [Float](repeating: 0, count: 1920 * 2)

    private let stateLock = UnfairLockBox()
    private let sendLock = AsyncMutex()
    private let httpSession: URLSession

    private var wsSession: URLSession?
    private var activeTask: URLSessionWebSocketTask?
    private var networkTask: Task<Void, Never>?
    private var renderMonitorTask: Task<Void, Never>?

    private var outputDeviceId: String?
    private var coverToken: String?
    private var hardwareCorrectionMs: Int
    private var paused: Bool = false
    private var connected: Bool = false
    private var locked: Bool = false
    private var ended: Bool = false
    private var syncEnabled: Bool = true
    private var timelineStartMs: Int = BroadcastOptions.timelineStartMs
    private var receivedFrames: Int64 = 0
    private var renderTicksCount: Int64 = 0
    private var snapCounter: Int64 = 0
    private var targetMs: Double = 250
    private var playoutTargetMs: Double = 250
    private var outputLatencyMs: Double = 0
    private var alignmentErrorMs: Double?
    private var stateText: String = "正在连接"
    private var detailText: String = "正在连接广播主机…"
    private var roomName: String
    private var referenceDevice: String = "等待测量"
    private var nowPlayingInfo: NowPlayingInfo = .empty
    private var hostControlState: HostControlState = .disabled
    private var lastControlFeedback: String?
    private var lastControlFeedbackAtNs: UInt64 = 0

    // Real-time render state protected by renderStateLock (unfair lock)
    private let renderStateLock = UnfairLockBox()
    private var renderCursor: Double = .nan
    private var renderWaitStartNs: UInt64 = 0
    private var activeDeviceName: String = "默认输出设备"
    private var lastDetailUpdateNs: UInt64 = 0
    private var cachedDeviceLatencyMs: Double = 0

    public init(
        room: SavedReceiverRoom,
        outputDeviceId: String? = nil,
        hardwareCorrectionMs: Int = 0,
        clientName: String? = nil
    ) {
        self.room = room
        let trimmedRoomName = room.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.roomName = trimmedRoomName.isEmpty ? room.host : trimmedRoomName
        self.outputDeviceId = outputDeviceId
        self.hardwareCorrectionMs = min(max(hardwareCorrectionMs, 0), 1000)

        let hostDisplay = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let defaultName = "macOS 接收端 (\(hostDisplay))"
        let trimmedClient = clientName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.clientName = trimmedClient.isEmpty ? defaultName : trimmedClient

        self.decoder = ReceiverOpusDecoder(sampleRate: 48_000, channels: 2)

        let httpConfig = URLSessionConfiguration.ephemeral
        httpConfig.timeoutIntervalForRequest = 6
        httpConfig.timeoutIntervalForResource = 10
        httpConfig.connectionProxyDictionary = [:]
        self.httpSession = URLSession(configuration: httpConfig)

        super.init()
    }

    deinit {
        httpSession.invalidateAndCancel()
        wsSession?.invalidateAndCancel()
    }

    public var renderTicks: Int64 {
        stateLock.withLock { renderTicksCount }
    }

    public var snapCount: Int64 {
        stateLock.withLock { snapCounter }
    }

    public func start() {
        let shouldStart: Bool = stateLock.withLock {
            if networkTask != nil { return false }
            ended = false
            return true
        }
        guard shouldStart else { return }

        let net = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.networkLoop()
        }
        let render = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.renderMonitorLoop()
        }

        stateLock.withLock {
            self.networkTask = net
            self.renderMonitorTask = render
        }
    }

    public func stop() async {
        let tasks: (Task<Void, Never>?, Task<Void, Never>?, URLSessionWebSocketTask?, URLSession?) = stateLock.withLock {
            ended = true
            let net = networkTask
            let ren = renderMonitorTask
            let ws = activeTask
            let sess = wsSession
            networkTask = nil
            renderMonitorTask = nil
            activeTask = nil
            wsSession = nil
            return (net, ren, ws, sess)
        }

        tasks.0?.cancel()
        tasks.1?.cancel()
        tasks.2?.cancel(with: .normalClosure, reason: nil)
        tasks.3?.invalidateAndCancel()

        _ = await tasks.0?.result
        _ = await tasks.1?.result
    }

    public func setPaused(_ paused: Bool) {
        let wasConnected: Bool = stateLock.withLock {
            self.paused = paused
            if paused {
                self.locked = false
                if self.connected {
                    self.stateText = "已暂停"
                }
                self.detailText = "已暂停收听"
            } else if self.connected {
                self.stateText = "正在同步"
                self.detailText = "重新对齐时间线…"
            }
            return self.connected
        }

        if paused && wasConnected {
            Task { [weak self] in
                await self?.sendSyncReport(playing: false)
            }
        }
        emitSnapshot()
    }

    public func setOutputDevice(_ deviceId: String?) {
        let normalized = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalId = (normalized?.isEmpty == true) ? nil : normalized
        stateLock.withLock {
            guard self.outputDeviceId != finalId else { return }
            self.outputDeviceId = finalId
            self.locked = false
        }
    }

    public func setHardwareCorrectionMs(_ ms: Int) {
        let clamped = min(max(ms, 0), 1000)
        stateLock.withLock {
            self.hardwareCorrectionMs = clamped
        }
    }

    public func snapshot() -> ReceiverSnapshot {
        let best = clock.best
        let nowNs = Self.monotonicNowNs()
        return stateLock.withLock {
            let feedback: String?
            if let fb = lastControlFeedback,
               lastControlFeedbackAtNs != 0,
               Double(nowNs - lastControlFeedbackAtNs) / 1_000_000_000.0 < 3.0 {
                feedback = fb
            } else {
                feedback = nil
            }

            return ReceiverSnapshot(
                state: stateText,
                detail: detailText,
                roomName: roomName,
                connected: connected,
                locked: locked,
                paused: paused,
                syncEnabled: syncEnabled,
                targetMs: targetMs,
                playoutTargetMs: playoutTargetMs,
                alignmentErrorMs: alignmentErrorMs,
                clockRttMs: best?.rttMs,
                outputLatencyMs: outputLatencyMs,
                hardwareCorrectionMs: hardwareCorrectionMs,
                referenceDevice: referenceDevice,
                nowPlaying: nowPlayingInfo,
                hostControl: hostControlState,
                lastControlFeedback: feedback
            )
        }
    }

    public func sendControl(
        action: String,
        level: Float? = nil,
        delta: Float? = nil,
        muted: Bool? = nil,
        position: Double? = nil
    ) async {
        struct ControlPayload: Encodable {
            let type = "control"
            let action: String
            let level: Float?
            let delta: Float?
            let muted: Bool?
            let position: Double?
        }
        await sendJSON(ControlPayload(action: action, level: level, delta: delta, muted: muted, position: position))
    }

    public func fetchCover(revision: String) async -> Data? {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let escaped = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://\(room.host):\(room.port)/cover/\(escaped)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 6

        let authToken: String? = stateLock.withLock {
            if !room.token.isEmpty { return room.token }
            return coverToken
        }
        if let authToken, !authToken.isEmpty {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await httpSession.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty,
                  data.count <= CoverImage.maxByteCount else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    // MARK: - Networking

    private func networkLoop() async {
        var retries = 0

        while !Task.isCancelled {
            let isEnded = stateLock.withLock { ended }
            if isEnded { break }

            let wsConfig = URLSessionConfiguration.ephemeral
            wsConfig.timeoutIntervalForRequest = 6
            wsConfig.connectionProxyDictionary = [:]
            let delegate = WebSocketCloseDelegate()
            let session = URLSession(configuration: wsConfig, delegate: delegate, delegateQueue: nil)

            var pingTask: Task<Void, Never>?
            var reportTask: Task<Void, Never>?
            var task: URLSessionWebSocketTask?

            do {
                guard let url = URL(string: "ws://\(room.host):\(room.port)/stream") else {
                    throw URLError(.badURL)
                }
                var request = URLRequest(url: url)
                request.timeoutInterval = 6
                request.setValue("http://\(room.host):\(room.port)", forHTTPHeaderField: "Origin")

                let wsTask = session.webSocketTask(with: request)
                wsTask.maximumMessageSize = 65_536
                task = wsTask

                stateLock.withLock {
                    self.wsSession = session
                    self.activeTask = wsTask
                    self.locked = false
                    self.receivedFrames = 0
                }
                clock.clear()
                pcmBuffer.clear()

                wsTask.resume()
                try await delegate.waitUntilOpen(timeoutSeconds: 6)

                struct HelloPayload: Encodable {
                    let type = "hello"
                    let token: String
                    let name: String
                }
                try await sendJSONThrowing(HelloPayload(token: room.token, name: clientName), on: wsTask)

                pingTask = Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    await self.pingLoop()
                }
                reportTask = Task.detached(priority: .utility) { [weak self] in
                    guard let self else { return }
                    await self.reportLoop()
                }

                while !Task.isCancelled {
                    let message = try await wsTask.receive()
                    switch message {
                    case .data(let data):
                        handleBinaryAudioFrame(data)
                    case .string(let text):
                        handleControlMessage(text)
                    @unknown default:
                        break
                    }
                    let shouldBreak = stateLock.withLock { ended }
                    if shouldBreak { break }
                }

                retries = 0
            } catch {
                if !Task.isCancelled {
                    let closeCode = delegate.closeCode
                    if closeCode == .policyViolation {
                        stateLock.withLock {
                            ended = true
                            connected = false
                            locked = false
                            stateText = "连接被拒绝"
                            detailText = "请重新连接广播主机"
                        }
                        emitSnapshot()
                    } else {
                        AppLog.write("Timeline receiver network retry", error: error, level: .warning, category: "NativeTimelineReceiver")
                        stateLock.withLock {
                            connected = false
                            locked = false
                            if !ended {
                                stateText = "正在重连"
                                detailText = "连接中断，正在重连"
                            }
                        }
                        emitSnapshot()
                    }
                }
            }

            pingTask?.cancel()
            reportTask?.cancel()
            task?.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()

            stateLock.withLock {
                if self.activeTask === task {
                    self.activeTask = nil
                }
                if self.wsSession === session {
                    self.wsSession = nil
                }
                self.connected = false
                self.locked = false
            }

            let stopNow = stateLock.withLock { ended }
            if stopNow || Task.isCancelled { break }

            let delayMs = min(1000 * (1 << min(retries, 3)), 8000)
            retries += 1
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
    }

    private func pingLoop() async {
        struct PingPayload: Encodable {
            let type = "ping"
            let clientMs: Double
        }

        await sendJSON(PingPayload(clientMs: Self.localMs()))
        while !Task.isCancelled {
            let intervalMs: UInt64 = clock.sampleCount < 6 ? 100 : 1500
            do {
                try await Task.sleep(nanoseconds: intervalMs * 1_000_000)
            } catch {
                break
            }
            if Task.isCancelled { break }
            await sendJSON(PingPayload(clientMs: Self.localMs()))
        }
    }

    private func reportLoop() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                break
            }
            if Task.isCancelled { break }
            let (isConnected, isPaused) = stateLock.withLock { (connected, paused) }
            if isConnected {
                await sendSyncReport(playing: !isPaused)
            }
        }
    }

    private func sendSyncReport(playing: Bool) async {
        struct SyncReportData: Encodable {
            let playing: Bool
            let naturalMs: Double
            let uncertaintyMs: Double
            let outputLatencyMs: Double
            let hardwareCorrectionMs: Int
            let clockRttMs: Double?
            let clockUncertaintyMs: Double?
            let alignmentErrorMs: Double?
            let compensationOwner: String
        }
        struct SyncReportPayload: Encodable {
            let type = "sync-report"
            let data: SyncReportData
        }

        let best = clock.best
        let (outLat, err, hw, tStart) = stateLock.withLock {
            (outputLatencyMs, alignmentErrorMs, hardwareCorrectionMs, timelineStartMs)
        }

        var naturalMs: Double?
        if playing, let best, outLat > 0 {
            naturalMs = outLat + Double(hw) + best.rttMs / 2.0 + Double(tStart)
        }

        let payload = SyncReportPayload(
            data: SyncReportData(
                playing: playing && naturalMs != nil,
                naturalMs: naturalMs ?? 0,
                uncertaintyMs: (best?.rttMs).map { $0 / 2.0 } ?? 5.0,
                outputLatencyMs: outLat,
                hardwareCorrectionMs: hw,
                clockRttMs: best?.rttMs,
                clockUncertaintyMs: (best?.rttMs).map { $0 / 2.0 },
                alignmentErrorMs: err,
                compensationOwner: "native-timeline-macos"
            )
        )
        await sendJSON(payload)
    }

    private func sendJSON<T: Encodable>(_ payload: T) async {
        let task: URLSessionWebSocketTask? = stateLock.withLock { activeTask }
        guard let task else { return }
        try? await sendJSONThrowing(payload, on: task)
    }

    private func sendJSONThrowing<T: Encodable>(_ payload: T, on task: URLSessionWebSocketTask) async throws {
        let data = try JSONEncoder().encode(payload)
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await sendLock.withLock {
            try await task.send(.string(text))
        }
    }

    // MARK: - Message Handling

    private func handleBinaryAudioFrame(_ payload: Data) {
        guard payload.count > 8, let decoder else { return }
        let rtpTimestamp: UInt32 = payload.withUnsafeBytes { raw in
            let b0 = UInt32(raw[0])
            let b1 = UInt32(raw[1]) << 8
            let b2 = UInt32(raw[2]) << 16
            let b3 = UInt32(raw[3]) << 24
            return b0 | b1 | b2 | b3
        }
        let opusSlice = payload.subdata(in: 8..<payload.count)

        let decodedSamples: Int = decodeLock.withLock {
            let isEnded = stateLock.withLock { ended }
            guard !isEnded else { return 0 }
            return decoder.decode(packet: opusSlice, into: &decodedPcm, maxFrames: 1920)
        }
        guard decodedSamples > 0 else { return }

        let referenceNowMs = clock.serverNowMs(localNowMs: Self.localMs())
        let refSample: Int64 = if let sNow = referenceNowMs {
            Int64((sNow - Double(stateLock.withLock { timelineStartMs })) * 48.0)
        } else {
            Int64(rtpTimestamp)
        }
        let unwrapped = ReceiverPcmBuffer.unwrap(timestamp: rtpTimestamp, referenceSample: refSample)
        decodedPcm.withUnsafeBufferPointer { buf in
            let count = min(decodedSamples * 2, buf.count)
            let slice = UnsafeBufferPointer(start: buf.baseAddress, count: count)
            pcmBuffer.write(startSample: unwrapped, interleavedStereo: slice)
        }
        stateLock.withLock {
            receivedFrames += 1
        }
    }

    private func handleControlMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            return
        }

        let decoder = JSONDecoder()

        switch type {
        case "welcome":
            let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cToken = object["coverToken"] as? String
            let np = Self.decodeNested(NowPlayingInfo.self, from: object["nowPlaying"], decoder: decoder)
            let hc = Self.decodeNested(HostControlState.self, from: object["hostControl"], decoder: decoder)

            stateLock.withLock {
                connected = true
                if let name, !name.isEmpty {
                    roomName = name
                }
                if let cToken, !cToken.isEmpty {
                    coverToken = cToken
                }
                if let se = object["syncEnabled"] as? Bool {
                    syncEnabled = se
                } else {
                    syncEnabled = true
                }
                if let st = (object["syncTargetMs"] as? NSNumber)?.doubleValue {
                    targetMs = st
                }
                if let pt = (object["playoutTargetMs"] as? NSNumber)?.doubleValue {
                    playoutTargetMs = pt
                }
                if let ts = (object["timelineStartMs"] as? NSNumber)?.intValue {
                    timelineStartMs = ts
                }
                if let np { nowPlayingInfo = np }
                if let hc { hostControlState = hc }
                stateText = paused ? "已暂停" : "已连接"
                detailText = paused ? "已暂停收听" : "正在校时同步…"
            }
            emitSnapshot()

        case "pong":
            if let clientMs = (object["clientMs"] as? NSNumber)?.doubleValue,
               let srvRecv = (object["serverReceiveMs"] as? NSNumber)?.doubleValue,
               let srvSend = (object["serverSendMs"] as? NSNumber)?.doubleValue {
                _ = clock.observe(t0: clientMs, t1: srvRecv, t2: srvSend, t3: Self.localMs())
            }

        case "timeline":
            let np = Self.decodeNested(NowPlayingInfo.self, from: object["nowPlaying"], decoder: decoder)
            let hc = Self.decodeNested(HostControlState.self, from: object["hostControl"], decoder: decoder)
            let sync = object["sync"] as? [String: Any]

            stateLock.withLock {
                if let sync {
                    if let en = sync["enabled"] as? Bool { syncEnabled = en }
                    if let tg = (sync["targetMs"] as? NSNumber)?.doubleValue { targetMs = tg }
                    if let pt = (sync["playoutTargetMs"] as? NSNumber)?.doubleValue { playoutTargetMs = pt }
                    if let rd = sync["referenceDevice"] as? String { referenceDevice = rd }
                }
                if let np { nowPlayingInfo = np }
                if let hc { hostControlState = hc }
            }
            emitSnapshot()

        case "host-state":
            let np = Self.decodeNested(NowPlayingInfo.self, from: object["nowPlaying"], decoder: decoder)
            let hc = Self.decodeNested(HostControlState.self, from: object["hostControl"], decoder: decoder)

            stateLock.withLock {
                if let np { nowPlayingInfo = np }
                if let hc { hostControlState = hc }
            }
            emitSnapshot()

        case "control-result":
            let np = Self.decodeNested(NowPlayingInfo.self, from: object["nowPlaying"], decoder: decoder)
            let hc = Self.decodeNested(HostControlState.self, from: object["hostControl"], decoder: decoder)
            let msg = object["message"] as? String

            stateLock.withLock {
                if let np { nowPlayingInfo = np }
                if let hc { hostControlState = hc }
                if let msg {
                    lastControlFeedback = msg
                    lastControlFeedbackAtNs = Self.monotonicNowNs()
                }
            }
            emitSnapshot()

        case "ended":
            let msg = (object["message"] as? String) ?? "主机已停止广播"
            stateLock.withLock {
                ended = true
                connected = false
                locked = false
                stateText = "广播已结束"
                detailText = msg
            }
            emitSnapshot()

        default:
            break
        }
    }

    private static func decodeNested<T: Decodable>(_ type: T.Type, from raw: Any?, decoder: JSONDecoder) -> T? {
        guard let raw, !(raw is NSNull),
              JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw) else {
            return nil
        }
        return try? decoder.decode(T.self, from: data)
    }

    // MARK: - CoreAudio Render Loop

    private func renderMonitorLoop() async {
        while !Task.isCancelled {
            let shouldStop = stateLock.withLock { ended }
            if shouldStop { break }

            let requestedDeviceUID = stateLock.withLock { outputDeviceId }

            do {
                let outputSession = try CoreAudioOutputSession(
                    preferredUID: requestedDeviceUID,
                    renderContext: Unmanaged.passUnretained(self).toOpaque(),
                    renderCallback: nativeReceiverRenderCallback
                )

                renderStateLock.withLock {
                    renderCursor = .nan
                    renderWaitStartNs = 0
                    activeDeviceName = outputSession.deviceName
                    lastDetailUpdateNs = 0
                    cachedDeviceLatencyMs = outputSession.baseLatencyMs
                }

                stateLock.withLock {
                    outputLatencyMs = outputSession.reportedOutputMs
                }

                try outputSession.start()
                defer { outputSession.stopAndDispose() }

                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 250_000_000)

                    let (isEnded, currentPreferred) = stateLock.withLock { (ended, outputDeviceId) }
                    if isEnded { break }

                    if currentPreferred != requestedDeviceUID {
                        break
                    }
                    if !outputSession.isDeviceAlive() {
                        break
                    }
                    if currentPreferred == nil,
                       let currentDefault = CoreAudioOutputHelper.defaultOutputDeviceID(),
                       currentDefault != outputSession.deviceID {
                        break
                    }

                    let updatedLatencies = outputSession.measureLatencies()
                    renderStateLock.withLock {
                        cachedDeviceLatencyMs = updatedLatencies.baseLatencyMs
                    }
                    stateLock.withLock {
                        outputLatencyMs = updatedLatencies.reportedOutputMs
                    }
                }
            } catch {
                if !Task.isCancelled {
                    AppLog.write("Receiver audio output retry", error: error, level: .warning, category: "NativeTimelineReceiver")
                    stateLock.withLock {
                        if !ended {
                            stateText = "输出设备不可用"
                            detailText = "正在重试音频输出…"
                        }
                    }
                    emitSnapshot()
                }
            }

            let isEnded = stateLock.withLock { ended }
            if isEnded || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    fileprivate func fillAudioBuffer(frameCount: Int, interleavedOut: UnsafeMutablePointer<Float>) {
        let nowNs = Self.monotonicNowNs()
        let localNowMs = Self.localMs()
        let serverNow = clock.serverNowMs(localNowMs: localNowMs)

        let (isConnected, isPaused, framesRx, hwMs, tStart, playTarget, syncOn) = stateLock.withLock {
            (connected, paused, receivedFrames, hardwareCorrectionMs, timelineStartMs, playoutTargetMs, syncEnabled)
        }

        if !isConnected || isPaused || serverNow == nil || framesRx < 3 {
            interleavedOut.initialize(repeating: 0, count: frameCount * 2)
            renderStateLock.withLock {
                renderCursor = .nan
                renderWaitStartNs = 0
            }
            stateLock.withLock {
                locked = false
                if connected && !paused {
                    stateText = "正在同步"
                    detailText = serverNow == nil ? "正在校准时钟…" : "正在缓冲音频…"
                    alignmentErrorMs = nil
                }
            }
            return
        }

        let (baseLatencyMs, devName, prevCursor, prevWaitStart, prevDetailNs) = renderStateLock.withLock {
            (cachedDeviceLatencyMs, activeDeviceName, renderCursor, renderWaitStartNs, lastDetailUpdateNs)
        }

        let effectiveTarget = syncOn ? playTarget : 120.0
        let renderLatencyMs = baseLatencyMs + Double(frameCount) / 48.0
        let desired = (serverNow! + renderLatencyMs + Double(hwMs) - Double(tStart) - effectiveTarget) * 48.0

        let isLocked = stateLock.withLock { locked }
        if !isLocked {
            let waitStart = prevWaitStart == 0 ? nowNs : prevWaitStart
            let hasTarget = pcmBuffer.hasSample(at: Int64(floor(desired)))
            let timedOut = Double(nowNs - waitStart) / 1_000_000_000.0 >= 5.0

            if !hasTarget && !timedOut {
                interleavedOut.initialize(repeating: 0, count: frameCount * 2)
                renderStateLock.withLock {
                    renderWaitStartNs = waitStart
                }
                stateLock.withLock {
                    stateText = "正在同步"
                    detailText = "正在缓冲（目标 \(Int(effectiveTarget.rounded())) ms）"
                }
                return
            }

            let nextCursor = pcmBuffer.read(position: desired, step: 1.0, into: interleavedOut, frameCount: frameCount)
            Self.applyFadeIn(interleavedOut, frameCount: frameCount, fadeFrames: 240)

            renderStateLock.withLock {
                renderCursor = nextCursor
                renderWaitStartNs = 0
                lastDetailUpdateNs = nowNs
            }
            stateLock.withLock {
                locked = true
                stateText = "正在收听"
                detailText = "已同步 · \(devName)"
                alignmentErrorMs = 0
            }
            return
        }

        let (step, snap) = ReceiverTimelineClock.computePlaybackStep(cursorFrames: prevCursor, desiredFrames: desired)
        let activeCursor = snap ? desired : prevCursor
        let errMs = (activeCursor - desired) / 48.0
        let nextCursor = pcmBuffer.read(position: activeCursor, step: step, into: interleavedOut, frameCount: frameCount)

        if snap {
            Self.applyFadeIn(interleavedOut, frameCount: frameCount, fadeFrames: 240)
        }

        let updateDetail = snap || (nowNs >= prevDetailNs && Double(nowNs - prevDetailNs) / 1_000_000.0 >= 150.0)
        renderStateLock.withLock {
            renderCursor = nextCursor
            if updateDetail {
                lastDetailUpdateNs = nowNs
            }
        }

        stateLock.withLock {
            renderTicksCount += 1
            if snap {
                snapCounter += 1
            }
            alignmentErrorMs = errMs
            stateText = "正在收听"
            if updateDetail {
                detailText = String(format: "偏差 %+.1f ms · %@", errMs, devName)
            }
        }
    }

    private static func applyFadeIn(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int, fadeFrames: Int) {
        let fade = min(frameCount, fadeFrames)
        guard fade > 0 else { return }
        for i in 0..<fade {
            let g = Float(i) / Float(fade)
            buffer[i * 2] *= g
            buffer[i * 2 + 1] *= g
        }
    }

    private func emitSnapshot() {
        let cb = onSnapshotChanged
        guard let cb else { return }
        cb(snapshot())
    }

    private static func monotonicNowNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func localMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }
}

// MARK: - CoreAudio Render Callback

private func nativeReceiverRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ioData, ioData.pointee.mNumberBuffers > 0 else {
        return noErr
    }
    let receiver = Unmanaged<NativeTimelineReceiver>.fromOpaque(inRefCon).takeUnretainedValue()
    let audioBuffer = ioData.pointee.mBuffers
    guard let ptr = audioBuffer.mData?.assumingMemoryBound(to: Float.self) else {
        return noErr
    }
    receiver.fillAudioBuffer(frameCount: Int(inNumberFrames), interleavedOut: ptr)
    return noErr
}

// MARK: - CoreAudio HAL Output Session

private enum CoreAudioOutputError: LocalizedError {
    case deviceNotFound
    case componentNotFound
    case osStatus(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .deviceNotFound:
            return "未找到可用的音频输出设备"
        case .componentNotFound:
            return "无法创建 CoreAudio HAL 输出单元"
        case .osStatus(let op, let status):
            return "\(op) 失败 (OSStatus: \(status))"
        }
    }
}

private enum CoreAudioOutputHelper {
    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    static func resolveDeviceID(preferredUID: String?) -> AudioDeviceID? {
        guard let preferredUID, !preferredUID.isEmpty else {
            return defaultOutputDeviceID()
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else {
            return defaultOutputDeviceID()
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else {
            return defaultOutputDeviceID()
        }

        for dev in devices {
            if deviceUID(for: dev) == preferredUID {
                return dev
            }
        }
        return nil
    }

    static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        return uid as String
    }

    static func deviceName(for deviceID: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else { return "输出设备" }
        return name as String
    }
}

private final class CoreAudioOutputSession {
    let deviceID: AudioDeviceID
    let deviceName: String
    private(set) var audioUnit: AudioComponentInstance?
    private(set) var baseLatencyMs: Double = 0
    private(set) var reportedOutputMs: Double = 0

    init(
        preferredUID: String?,
        renderContext: UnsafeMutableRawPointer,
        renderCallback: AURenderCallback
    ) throws {
        guard let devID = CoreAudioOutputHelper.resolveDeviceID(preferredUID: preferredUID) else {
            throw CoreAudioOutputError.deviceNotFound
        }
        self.deviceID = devID
        self.deviceName = CoreAudioOutputHelper.deviceName(for: devID)

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw CoreAudioOutputError.componentNotFound
        }

        var unit: AudioComponentInstance?
        var status = AudioComponentInstanceNew(comp, &unit)
        guard status == noErr, let createdUnit = unit else {
            throw CoreAudioOutputError.osStatus("AudioComponentInstanceNew", status)
        }

        do {
            var targetID = devID
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &targetID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else {
                throw CoreAudioOutputError.osStatus("SetCurrentDevice", status)
            }

            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8,
                mFramesPerPacket: 1,
                mBytesPerFrame: 8,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &asbd,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            )
            guard status == noErr else {
                throw CoreAudioOutputError.osStatus("SetStreamFormat", status)
            }

            var cbStruct = AURenderCallbackStruct(
                inputProc: renderCallback,
                inputProcRefCon: renderContext
            )
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &cbStruct,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard status == noErr else {
                throw CoreAudioOutputError.osStatus("SetRenderCallback", status)
            }

            status = AudioUnitInitialize(createdUnit)
            guard status == noErr else {
                throw CoreAudioOutputError.osStatus("AudioUnitInitialize", status)
            }

            self.audioUnit = createdUnit
            let latencies = measureLatencies()
            self.baseLatencyMs = latencies.baseLatencyMs
            self.reportedOutputMs = latencies.reportedOutputMs
        } catch {
            AudioComponentInstanceDispose(createdUnit)
            throw error
        }
    }

    func start() throws {
        guard let audioUnit else { return }
        let status = AudioOutputUnitStart(audioUnit)
        guard status == noErr else {
            throw CoreAudioOutputError.osStatus("AudioOutputUnitStart", status)
        }
    }

    func stopAndDispose() {
        guard let audioUnit else { return }
        self.audioUnit = nil
        AudioOutputUnitStop(audioUnit)
        AudioUnitUninitialize(audioUnit)
        AudioComponentInstanceDispose(audioUnit)
    }

    func isDeviceAlive() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
        return status == noErr && alive != 0
    }

    func measureLatencies() -> (baseLatencyMs: Double, reportedOutputMs: Double) {
        let sampleRate = queryFloat64Property(kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal) ?? 48_000
        let safeRate = sampleRate > 0 ? sampleRate : 48_000
        let devLatencyFrames = queryUInt32Property(kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let safetyOffsetFrames = queryUInt32Property(kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput) ?? 0
        let bufferFrames = queryUInt32Property(kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeOutput) ?? 512

        var unitLatencySec: Float64 = 0
        if let audioUnit {
            var size = UInt32(MemoryLayout<Float64>.size)
            _ = AudioUnitGetProperty(
                audioUnit,
                kAudioUnitProperty_Latency,
                kAudioUnitScope_Global,
                0,
                &unitLatencySec,
                &size
            )
        }

        let deviceMs = Double(devLatencyFrames + safetyOffsetFrames) * 1000.0 / safeRate
        let unitMs = max(0, unitLatencySec * 1000.0)
        let bufferMs = Double(bufferFrames) * 1000.0 / safeRate
        let base = max(1.0, deviceMs + unitMs)
        let reported = max(1.0, base + bufferMs * 0.5)
        return (base, reported)
    }

    private func queryUInt32Property(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private func queryFloat64Property(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> Float64? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }
}

// MARK: - Opus Decoder, Timeline Clock & PCM Buffer

private final class ReceiverOpusDecoder: @unchecked Sendable {
    private var decoder: OpaquePointer?
    private let channels: Int32

    init?(sampleRate: Int32, channels: Int32) {
        self.channels = channels
        var err: Int32 = 0
        guard let handle = opus_decoder_create(sampleRate, channels, &err), err == OPUS_OK else {
            return nil
        }
        self.decoder = handle
    }

    deinit {
        if let decoder {
            opus_decoder_destroy(decoder)
        }
    }

    func decode(packet: Data, into pcm: inout [Float], maxFrames: Int) -> Int {
        guard let decoder, pcm.count >= maxFrames * Int(channels) else { return 0 }
        return packet.withUnsafeBytes { raw in
            guard let bytesPtr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            let decoded = pcm.withUnsafeMutableBufferPointer { outBuf -> Int32 in
                guard let outPtr = outBuf.baseAddress else { return 0 }
                return opus_decode_float(
                    decoder,
                    bytesPtr,
                    Int32(packet.count),
                    outPtr,
                    Int32(maxFrames),
                    0
                )
            }
            return decoded > 0 ? Int(decoded) : 0
        }
    }
}

private final class ReceiverTimelineClock: @unchecked Sendable {
    struct Sample {
        let atMs: Double
        let rttMs: Double
        let offsetMs: Double
    }

    private let lock = UnfairLockBox()
    private var samples: [Sample] = []
    private var lastGoodOffset: Double?

    var best: Sample? {
        lock.withLock {
            samples.min { $0.rttMs < $1.rttMs }
        }
    }

    var sampleCount: Int {
        lock.withLock { samples.count }
    }

    func observe(t0: Double, t1: Double, t2: Double, t3: Double) -> Bool {
        guard t0.isFinite, t1.isFinite, t2.isFinite, t3.isFinite,
              t3 >= t0, t2 >= t1 else {
            return false
        }
        let rtt = (t3 - t0) - (t2 - t1)
        guard rtt >= -1, rtt <= 1000 else {
            return false
        }
        let offset = ((t1 - t0) + (t2 - t3)) / 2.0

        lock.withLock {
            samples.append(Sample(atMs: t3, rttMs: max(0, rtt), offsetMs: offset))
            samples.removeAll { t3 - $0.atMs > 30_000 }
            if samples.count > 24 {
                samples.removeFirst(samples.count - 24)
            }
            if samples.count >= 3, let best = samples.min(by: { $0.rttMs < $1.rttMs }), best.rttMs <= 100 {
                lastGoodOffset = best.offsetMs
            }
        }
        return true
    }

    func clear() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            lastGoodOffset = nil
        }
    }

    func serverNowMs(localNowMs: Double) -> Double? {
        lock.withLock {
            if samples.count >= 3,
               let best = samples.min(by: { $0.rttMs < $1.rttMs }),
               best.rttMs <= 100 {
                lastGoodOffset = best.offsetMs
                return localNowMs + best.offsetMs
            }
            if let lastGoodOffset {
                return localNowMs + lastGoodOffset
            }
            return nil
        }
    }

    static func computePlaybackStep(cursorFrames: Double, desiredFrames: Double) -> (step: Double, snap: Bool) {
        guard cursorFrames.isFinite, desiredFrames.isFinite else {
            return (1.0, true)
        }
        if abs(desiredFrames - cursorFrames) > 48_000.0 * 0.15 {
            return (1.0, true)
        }
        let pull = min(max((desiredFrames - cursorFrames) / 24_000.0, -0.015), 0.015)
        return (1.0 + pull, false)
    }
}

private final class ReceiverPcmBuffer: @unchecked Sendable {
    private let capacityFrames: Int
    private var samples: [Float]
    private var tags: [Int64]
    private let lock = UnfairLockBox()

    init(capacityFrames: Int = 48_000 * 4) {
        self.capacityFrames = capacityFrames
        self.samples = [Float](repeating: 0, count: capacityFrames * 2)
        self.tags = [Int64](repeating: Int64.min, count: capacityFrames)
    }

    func write(startSample: Int64, interleavedStereo: UnsafeBufferPointer<Float>) {
        let frameCount = interleavedStereo.count / 2
        guard frameCount > 0 else { return }

        lock.withLock {
            for i in 0..<frameCount {
                let at = startSample + Int64(i)
                if at < 0 { continue }
                let slot = Int(at % Int64(capacityFrames))
                samples[slot * 2] = interleavedStereo[i * 2]
                samples[slot * 2 + 1] = interleavedStereo[i * 2 + 1]
                tags[slot] = at
            }
        }
    }

    func clear() {
        lock.withLock {
            samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            tags.withUnsafeMutableBufferPointer { $0.initialize(repeating: Int64.min) }
        }
    }

    func hasSample(at index: Int64) -> Bool {
        guard index >= 0 else { return false }
        return lock.withLock {
            let slot = Int(index % Int64(capacityFrames))
            return tags[slot] == index
        }
    }

    func read(position startPos: Double, step: Double, into target: UnsafeMutablePointer<Float>, frameCount: Int) -> Double {
        lock.withLock {
            var pos = startPos
            for i in 0..<frameCount {
                let at = Int64(floor(pos))
                let fraction = Float(pos - Double(at))
                let oneMinus = 1.0 - fraction
                let s0L = sampleUnlocked(at: at, channel: 0)
                let s1L = sampleUnlocked(at: at + 1, channel: 0)
                let s0R = sampleUnlocked(at: at, channel: 1)
                let s1R = sampleUnlocked(at: at + 1, channel: 1)
                target[i * 2] = s0L * oneMinus + s1L * fraction
                target[i * 2 + 1] = s0R * oneMinus + s1R * fraction
                pos += step
            }
            return pos
        }
    }

    private func sampleUnlocked(at index: Int64, channel: Int) -> Float {
        guard index >= 0 else { return 0 }
        let slot = Int(index % Int64(capacityFrames))
        return tags[slot] == index ? samples[slot * 2 + channel] : 0
    }

    static func unwrap(timestamp: UInt32, referenceSample: Int64) -> Int64 {
        let ts = Int64(timestamp)
        let wrapCycles = Int64(((Double(referenceSample) - Double(ts)) / 4_294_967_296.0).rounded())
        return ts + wrapCycles * 4_294_967_296
    }
}

// MARK: - Synchronization Helpers

private final class UnfairLockBox: @unchecked Sendable {
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>

    init() {
        lockPtr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lockPtr.initialize(to: os_unfair_lock())
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(lockPtr)
        defer { os_unfair_lock_unlock(lockPtr) }
        return try body()
    }
}

private actor AsyncMutex {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        await lock()
        defer { unlock() }
        return try await operation()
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

private final class WebSocketCloseDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var openContinuation: CheckedContinuation<Void, Error>?
    private var opened = false
    private var closedError: Error?
    private(set) var closeCode: URLSessionWebSocketTask.CloseCode = .invalid

    func waitUntilOpen(timeoutSeconds: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
                return
            }
            if let closedError {
                lock.unlock()
                continuation.resume(throwing: closedError)
                return
            }
            openContinuation = continuation
            lock.unlock()

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if let cont = self.openContinuation {
                    self.openContinuation = nil
                    self.lock.unlock()
                    cont.resume(throwing: URLError(.timedOut))
                } else {
                    self.lock.unlock()
                }
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        lock.lock()
        opened = true
        let cont = openContinuation
        openContinuation = nil
        lock.unlock()
        cont?.resume()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        lock.lock()
        self.closeCode = closeCode
        let err = NSError(domain: "DormCast.WebSocket", code: closeCode.rawValue, userInfo: nil)
        self.closedError = err
        let cont = openContinuation
        openContinuation = nil
        lock.unlock()
        cont?.resume(throwing: err)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        lock.lock()
        closedError = error
        let cont = openContinuation
        openContinuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}
