import Darwin
import Foundation
import Testing
@testable import DormCastCore

@Suite("TimelineStream Integration Tests")
struct TimelineStreamTests {
    @Test("Tailnet is opt-in, scoped to its tunnel, and never accepts a LAN cover token")
    func tailnetPolicy() async throws {
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            BroadcastOptions(name: "Existing", port: 9012))) as? [String: Any])
        json.removeValue(forKey: "tailnetEnabled")
        let legacy = try JSONDecoder().decode(BroadcastOptions.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.tailnetEnabled != true)
        #expect(legacy.port == 9012 && legacy.name == "Existing")
        #expect(LanInterface.isTailnetIPv4("100.64.0.0"))
        #expect(LanInterface.isTailnetIPv4("100.127.255.255"))
        #expect(!LanInterface.isTailnetIPv4("100.63.255.255"))
        #expect(!LanInterface.isTailnetIPv4("100.128.0.0"))
        #expect(!LanInterface.isPrivate("100.88.0.1"))
        #expect(!LanInterface.isTailscaleDevice(name: "utun1", hasTailnetIPv6: false))
        #expect(!LanInterface.isTailscaleDevice(name: "en0", hasTailnetIPv6: true))
        #expect(LanInterface.isTailscaleDevice(name: "utun3", hasTailnetIPv6: true))
        let lan = LanInterfaceInfo(id: "en0", name: "LAN", address: "192.168.5.1",
                                   mask: "255.255.255.0", hasGateway: true, isPhysical: true)
        let ts = LanInterfaceInfo(id: "utun3", name: "Tailscale", address: "100.101.102.103",
                                  mask: "255.192.0.0", hasGateway: false, isPhysical: false)
        let identity = JoinIdentity.resolve(file: nil, backup: nil, machineKey: "test")
        let token = try #require(identity.tailnetToken)
        #expect(token != identity.token)
        #expect(JoinIdentity.resolve(file: identity, backup: nil, machineKey: "test").tailnetToken == token)
        let server = BroadcastServer(options: BroadcastOptions(tailnetEnabled: true), interface: lan,
                                     audio: MockOpusAudioEngine(), synchronization: SyncCoordinator(),
                                     controller: MockStreamHostController(), identity: identity)
        #expect(!server.authenticate(nil, tailnet: true))
        #expect(!server.authenticate("", tailnet: true))
        #expect(!server.authenticate(identity.token, tailnet: true))
        #expect(!server.authenticate(token))
        #expect(server.authenticate(token, tailnet: true))
        let cover = server.coverToken(tailnet: true)
        #expect(cover.count == 64 && cover != token && cover != identity.token)
        #expect(!server.authenticate(cover, tailnet: true))
        let listener = HttpWebSocketServer(nic: ts, port: 8080, identityHostName: identity.hostName,
            handlers: .init(authenticate: { _ in false }, coverProvider: { _ in nil },
                            onSignalWebSocket: { _ in }, onStreamWebSocket: { _ in }), isTailnet: true)
        let host = "\(ts.address):8080"
        let peer = "100.92.91.90"
        #expect(listener.permits(remote: peer, host: host, path: "/stream"))
        #expect(listener.permits(remote: peer, host: host, path: "/cover/rev"))
        #expect(listener.permits(remote: peer, host: host, path: "/signal"))
        #expect(listener.permits(remote: peer, host: host, path: "/app.js"))
        #expect(!listener.permits(remote: peer, host: host, path: "/signal/bad"))
        #expect(!listener.permits(remote: peer, host: host, path: "/private"))
        #expect(!listener.permits(remote: "192.168.5.2", host: host, path: "/stream"))
        #expect(!listener.permits(remote: peer, host: "\(identity.hostName):8080", path: "/stream"))
        #expect(!listener.permits(remote: peer, host: "\(ts.address):8081", path: "/stream"))
        let room = try #require(SavedReceiverRoom.parseJoinUrl("http://\(host)/#join=\(token)"))
        #expect(room.token == token && room.host == ts.address)
    }

    @Test("Live BroadcastServer + BroadcastHost HTTP/WS security, /stream 8-byte LE Opus, PascalCase host-state, and NativeTimelineReceiver")
    func broadcastServerSecurityHttpWsStreamAndNativeTimelineReceiver() async throws {
        let nic = try #require(LanInterface.discover().first, "Expected active private RFC 1918 LAN interface")
        let port = try allocateEphemeralPort(address: nic.address)
        let mockAudio = MockOpusAudioEngine()
        let mockController = MockStreamHostController()

        let deps = BroadcastHostDependencies(
            makeAudioEngine: { _ in mockAudio },
            makeBroadcastServer: { options, iface, audio, controller in
                BroadcastServer(
                    options: options,
                    interface: iface,
                    audio: audio,
                    synchronization: SyncCoordinator(),
                    controller: controller,
                    ownsController: false,
                    identity: JoinIdentityStore.persistent
                )
            },
            makeHostMonitor: { _, _, _, _ in MockHostMonitor() },
            validateRoute: { $0 },
            isInterfaceAvailable: { _ in true },
            fixedHostName: { JoinIdentityStore.persistent.hostName }
        )

        let host = BroadcastHost(dependencies: deps)
        let options = BroadcastOptions(
            name: "宿舍测试房间",
            port: port,
            frameMs: 20,
            bufferMs: 60,
            syncEnabled: true,
            hostPlayback: false,
            remoteControlEnabled: true
        )

        try await host.start(options: options, interface: nic, controller: mockController)
        defer {
            Task { await host.stop() }
        }

        #expect(host.tailnetJoinURL == nil)
        let ipJoinURL = try #require(host.ipJoinURL)
        let joinURL = try #require(host.joinURL)
        let parsedIp = try #require(URL(string: ipJoinURL))
        let parsedMdns = try #require(URL(string: joinURL))
        let token = String(try #require(parsedIp.fragment).dropFirst("join=".count))
        #expect(token.count == 64)

        // 1. HTTP static routes + security headers + Host header DNS rebinding protection
        let rootResp = try rawHttpGet(ip: nic.address, port: port, path: "/", hostHeader: "\(nic.address):\(port)")
        #expect(rootResp.status == 200)
        #expect(rootResp.headers["cache-control"] == "no-store")
        #expect(rootResp.headers["x-content-type-options"] == "nosniff")
        #expect(rootResp.headers["referrer-policy"] == "no-referrer")
        #expect(rootResp.headers["content-security-policy"]?.contains("ws://\(nic.address):\(port)") == true)

        let mdnsHostResp = try rawHttpGet(ip: nic.address, port: port, path: "/theme.js", hostHeader: "\(parsedMdns.host!):\(port)")
        #expect(mdnsHostResp.status == 200)
        #expect(String(decoding: mdnsHostResp.body, as: UTF8.self).contains("DormCastTheme"))

        let rebindResp = try rawHttpGet(ip: nic.address, port: port, path: "/", hostHeader: "attacker.example:\(port)")
        #expect(rebindResp.status == 403)

        // 2. /cover/{rev} Bearer auth
        let coverRev = try #require(mockController.nowPlaying.coverRevision)
        let unauthCover = try rawHttpGet(ip: nic.address, port: port, path: "/cover/\(coverRev)", hostHeader: "\(nic.address):\(port)")
        #expect(unauthCover.status == 401)

        let badAuthCover = try rawHttpGet(
            ip: nic.address,
            port: port,
            path: "/cover/\(coverRev)",
            hostHeader: "\(nic.address):\(port)",
            extraHeaders: ["Authorization": "Bearer \(String(repeating: "0", count: 64))"]
        )
        #expect(badAuthCover.status == 401)

        let okCover = try rawHttpGet(
            ip: nic.address,
            port: port,
            path: "/cover/\(coverRev)",
            hostHeader: "\(nic.address):\(port)",
            extraHeaders: ["Authorization": "Bearer \(token)"]
        )
        #expect(okCover.status == 200)
        #expect(okCover.headers["content-type"] == "image/png")
        #expect(okCover.body == mockController.coverData)

        // 3. /signal cross-origin Origin rejection
        let wsConfig = URLSessionConfiguration.ephemeral
        wsConfig.connectionProxyDictionary = [:]
        let wsSession = URLSession(configuration: wsConfig)
        defer { wsSession.invalidateAndCancel() }

        var badOriginReq = URLRequest(url: URL(string: "ws://\(nic.address):\(port)/signal")!)
        badOriginReq.setValue("http://other.example", forHTTPHeaderField: "Origin")
        let badOriginTask = wsSession.webSocketTask(with: badOriginReq)
        badOriginTask.resume()
        do {
            _ = try await badOriginTask.receive()
            Issue.record("Cross-origin /signal WebSocket must be rejected")
        } catch {
            // Expected handshake 403 failure
        }
        badOriginTask.cancel()

        // 4. /signal bad token -> 1008 PolicyViolation
        var badTokenReq = URLRequest(url: URL(string: "ws://\(nic.address):\(port)/signal")!)
        badTokenReq.setValue("http://\(nic.address):\(port)", forHTTPHeaderField: "Origin")
        let badTokenTask = wsSession.webSocketTask(with: badTokenReq)
        badTokenTask.resume()
        try await badTokenTask.send(.string(#"{"type":"hello","token":"\#(String(repeating: "0", count: 64))","name":"bad"}"#))
        do {
            _ = try await badTokenTask.receive()
            Issue.record("Invalid /signal token should close with 1008")
        } catch {
            #expect(badTokenTask.closeCode == .policyViolation)
        }
        badTokenTask.cancel()

        // 5. /stream bad token -> 1008 PolicyViolation
        let badStreamTask = wsSession.webSocketTask(with: URL(string: "ws://\(nic.address):\(port)/stream")!)
        badStreamTask.resume()
        try await badStreamTask.send(.string(#"{"type":"hello","token":"\#(String(repeating: "0", count: 64))","name":"bad"}"#))
        do {
            _ = try await badStreamTask.receive()
            Issue.record("Invalid /stream token should close with 1008")
        } catch {
            #expect(badStreamTask.closeCode == .policyViolation)
        }
        badStreamTask.cancel()

        // 6. /signal client + /stream client wire checks
        var signalReq = URLRequest(url: URL(string: "ws://\(nic.address):\(port)/signal")!)
        signalReq.setValue("http://\(nic.address):\(port)", forHTTPHeaderField: "Origin")
        let signalTask = wsSession.webSocketTask(with: signalReq)
        signalTask.resume()
        try await signalTask.send(.string(#"{"type":"hello","token":"\#(token)","name":"SignalCheck"}"#))
        let signalWelcome = try await receiveTextJSON(signalTask, expectedType: "welcome")
        #expect(signalWelcome["type"] as? String == "welcome")
        let signalNP = try #require(signalWelcome["nowPlaying"] as? [String: Any])
        #expect(signalNP["Title"] as? String == "Track 1")
        #expect(signalNP["CanSeek"] as? Bool == true)
        #expect(signalNP["PositionAvailable"] as? Bool == true)
        let signalHC = try #require(signalWelcome["hostControl"] as? [String: Any])
        #expect(signalHC["Enabled"] as? Bool == true)

        let streamTask = wsSession.webSocketTask(with: URL(string: "ws://\(nic.address):\(port)/stream")!)
        streamTask.resume()
        try await streamTask.send(.string(#"{"type":"hello","token":"","name":"StreamCheck"}"#))

        var gotStreamWelcome = false
        var gotStreamPong = false
        var gotHostState = false
        var binaryFrames = 0
        var prevTs: UInt32?
        let opusDecoder = try OpusDecoder(sampleRate: 48_000, channels: 2)
        var pcmScratch = [Float](repeating: 0, count: 960 * 2)
        var sentPing = false
        var sentControlFromSignal = false

        let deadline = Date().addingTimeInterval(10)
        while !(gotStreamWelcome && gotStreamPong && gotHostState && binaryFrames >= 5) {
            if Date() > deadline {
                Issue.record("Timed out waiting for /stream checks (welcome=\(gotStreamWelcome), pong=\(gotStreamPong), hostState=\(gotHostState), bin=\(binaryFrames))")
                break
            }
            let message = try await streamTask.receive()
            switch message {
            case .data(let data):
                #expect(data.count > 8)
                let rtpTs = readLE32(data, offset: 0)
                let duration = readLE32(data, offset: 4)
                #expect(duration == 960)
                if let prev = prevTs {
                    #expect(rtpTs == (prev &+ 960))
                }
                prevTs = rtpTs

                let decoded = try opusDecoder.decode(packet: data.subdata(in: 8..<data.count), frameSize: 960, into: &pcmScratch)
                #expect(decoded == 960)
                binaryFrames += 1

            case .string(let text):
                let obj = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                switch obj["type"] as? String {
                case "welcome":
                    #expect(obj["protocol"] as? String == "timeline-v1")
                    #expect((obj["bitrate"] as? NSNumber)?.intValue == 256_000)
                    #expect((obj["coverToken"] as? String)?.count == 64)
                    gotStreamWelcome = true
                    if !sentPing {
                        sentPing = true
                        try await streamTask.send(.string(#"{"type":"ping","clientMs":1234.5}"#))
                        try await streamTask.send(.string(#"{"type":"sync-report","data":{"playing":true,"naturalMs":140.0,"uncertaintyMs":2.0}}"#))
                    }
                    if !sentControlFromSignal {
                        sentControlFromSignal = true
                        try await signalTask.send(.string(#"{"type":"control","action":"next"}"#))
                    }
                case "pong":
                    #expect(obj["serverReceiveMs"] != nil)
                    #expect(obj["serverSendMs"] != nil)
                    #expect(abs(((obj["clientMs"] as? NSNumber)?.doubleValue ?? -1) - 1234.5) <= 0.001)
                    gotStreamPong = true
                case "host-state":
                    let np = try #require(obj["nowPlaying"] as? [String: Any])
                    if (np["Title"] as? String) == "Track 2" {
                        let hc = try #require(obj["hostControl"] as? [String: Any])
                        #expect(hc["Enabled"] as? Bool == true)
                        gotHostState = true
                    }
                default:
                    break
                }
            @unknown default:
                break
            }
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(host.clients.contains(where: { $0.state == "原生时间轴" && $0.name == "StreamCheck" }))

        signalTask.cancel(with: .normalClosure, reason: nil)
        streamTask.cancel(with: .normalClosure, reason: nil)

        // 7. Real NativeTimelineReceiver end-to-end against live BroadcastServer
        let room = try #require(ReceiverRoomStore.parseJoinUrl(ipJoinURL))
        let receiver = NativeTimelineReceiver(room: room, outputDeviceId: nil, hardwareCorrectionMs: 0, clientName: "SwiftTestingReceiver")
        receiver.start()
        defer {
            Task { await receiver.stop() }
        }

        let rxDeadline = Date().addingTimeInterval(6)
        while Date() < rxDeadline {
            let snap = receiver.snapshot()
            if snap.connected && snap.nowPlaying.title == "Track 2" && snap.clockRttMs != nil {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let rxSnap = receiver.snapshot()
        #expect(rxSnap.connected)
        #expect(rxSnap.nowPlaying.title == "Track 2")
        #expect(rxSnap.nowPlaying.canSeek)
        #expect(rxSnap.nowPlaying.positionAvailable)
        #expect(rxSnap.hostControl.enabled)
        #expect(rxSnap.clockRttMs != nil)

        await receiver.sendControl(action: "seek", position: 65.5)
        let seekDeadline = Date().addingTimeInterval(3)
        while Date() < seekDeadline {
            if abs(receiver.snapshot().nowPlaying.positionSeconds - 65.5) <= 0.1 {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(abs(receiver.snapshot().nowPlaying.positionSeconds - 65.5) <= 0.1)

        let fetchedCover = await receiver.fetchCover(revision: coverRev)
        #expect(fetchedCover == mockController.coverData)

        await receiver.stop()
        await host.stop()

        let reboundPort = try allocateEphemeralPort(address: nic.address, specificPort: port)
        #expect(reboundPort == port)
    }

    private func receiveTextJSON(_ task: URLSessionWebSocketTask, expectedType: String) async throws -> [String: Any] {
        for _ in 0..<20 {
            let msg = try await task.receive()
            if case .string(let text) = msg,
               let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               (obj["type"] as? String) == expectedType {
                return obj
            }
        }
        Issue.record("Did not receive \(expectedType)")
        return [:]
    }

    private func readLE32(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private func allocateEphemeralPort(address: String, specificPort: Int = 0) throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(specificPort).bigEndian
        #expect(address.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) } == 1)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(res == 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func rawHttpGet(
        ip: String,
        port: Int,
        path: String,
        hostHeader: String,
        extraHeaders: [String: String] = [:]
    ) throws -> (status: Int, headers: [String: String], body: Data) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        #expect(ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) } == 1)
        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connRes == 0)

        var req = "GET \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nConnection: close\r\n"
        for (k, v) in extraHeaders {
            req += "\(k): \(v)\r\n"
        }
        req += "\r\n"
        let reqData = Data(req.utf8)
        _ = reqData.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, reqData.count, 0) }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            respData.append(contentsOf: buf.prefix(n))
        }

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let range = try #require(respData.range(of: sep))
        let headerStr = String(decoding: respData[..<range.lowerBound], as: UTF8.self)
        let body = Data(respData[range.upperBound...])
        let lines = headerStr.components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ") ?? []
        let status = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return (status, headers, body)
    }
}

private final class MockOpusAudioEngine: AudioEngineProtocol, @unchecked Sendable {
    var encodeLocalMonitor: Bool = false
    var deviceName: String = "Mock Tap"
    var captureStatus: String = "Mock Capture"
    var peak: Double = 0.25
    var failure: Error? = nil

    private let lock = NSLock()
    private var _onFrameReady: (@Sendable (EncodedFrame) -> Void)?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.dormcast.test.mockaudio")
    private let epochNs = DispatchTime.now().uptimeNanoseconds
    private var sampleIndex: UInt32 = 0

    var nowMs: Double {
        Double(DispatchTime.now().uptimeNanoseconds - epochNs) / 1_000_000.0
    }

    var onFrameReady: (@Sendable (EncodedFrame) -> Void)? {
        get { lock.withLock { _onFrameReady } }
        set { lock.withLock { _onFrameReady = newValue } }
    }

    func setMasterGain(_ gain: Float) {}
    func snapshot() -> AudioEngineSnapshot { .idle }

    func start() throws {
        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2)
        var pcm = [Float](repeating: 0, count: 960 * 2)
        for i in 0..<960 {
            let v = Float(0.1 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            pcm[i * 2] = v
            pcm[i * 2 + 1] = v
        }
        let encoded = try encoder.encode(pcm: pcm, frameSize: 960)

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let ts = self.lock.withLock { () -> UInt32 in
                let cur = self.sampleIndex
                self.sampleIndex &+= 960
                return cur
            }
            let frame = EncodedFrame(
                payload: encoded,
                rtpTimestamp: ts,
                duration: 960,
                capturedAtNs: DispatchTime.now().uptimeNanoseconds,
                monitorPayload: nil
            )
            self.onFrameReady?(frame)
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }
}

private final class MockStreamHostController: HostControllerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let tracks = ["Track 1", "Track 2"]
    private var idx = 0
    private var playing = true
    private var position: Double = 12
    private var updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    let coverData = Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82])
    private let coverRev: String
    var onStateChanged: (@Sendable () -> Void)?

    init() {
        self.coverRev = CoverImage.makeRevision(for: coverData)
    }

    var nowPlaying: NowPlayingInfo {
        lock.lock()
        defer { lock.unlock() }
        return NowPlayingInfo(
            title: tracks[idx],
            artist: "Mock Artist",
            album: "Mock Album",
            source: "mock.player",
            playing: playing,
            coverRevision: coverRev,
            positionSeconds: position,
            durationSeconds: 180,
            hasSession: true,
            canPlay: true,
            canPause: true,
            canPrevious: true,
            canNext: true,
            canSeek: true,
            positionAvailable: true,
            positionUpdatedAtUnixMs: updatedAtMs
        )
    }

    var controlState: HostControlState {
        HostControlState(enabled: true, volume: HostVolumeState(available: true, level: 0.5, muted: false, deviceName: "Mock Speaker"))
    }

    func cover(revision: String) -> CoverImage? {
        revision == coverRev ? CoverImage(revision: coverRev, contentType: "image/png", data: coverData) : nil
    }

    func start() {}
    func stop() async {}

    func execute(action: String, level: Float?, delta: Float?, muted: Bool?, position: Double? = nil) async -> HostControlResult {
        lock.withLock {
            switch action {
            case "play": playing = true
            case "pause": playing = false
            case "next": idx = (idx + 1) % tracks.count
            case "previous": idx = (idx - 1 + tracks.count) % tracks.count
            case "seek":
                if let target = position, target.isFinite {
                    self.position = min(max(0, target), 180)
                    self.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                }
            default: break
            }
        }
        return HostControlResult(ok: true, action: action, message: "ok", state: controlState, nowPlaying: nowPlaying)
    }
}

private final class MockHostMonitor: HostMonitorProtocol, @unchecked Sendable {
    var status: String = "idle"
    func snapshot() -> HostMonitorSnapshot {
        HostMonitorSnapshot(status: "idle", estimatedOutputMs: 0, hardwareCorrectionMs: 0, alignmentErrorMs: 0, decodedSamples: 0)
    }
    func receive(_ frame: EncodedFrame) {}
    func start() {}
    func stop() {}
}
