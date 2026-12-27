import Darwin
import Foundation

/// Deliberate host-side sender hold independent of browser timers (rate-limited at 40 ms/s).
private final class PeerHostCompensation: @unchecked Sendable {
    static let maxRatePerMs: Double = 0.04
    private let lock = NSLock()
    private var desired: Double = 0
    private var applied: Double = 0
    private var lastMs: Double = 0
    private var initialized = false

    var appliedMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return applied
    }

    var desiredMs: Double {
        lock.lock()
        defer { lock.unlock() }
        return desired
    }

    func setDesired(_ milliseconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        desired = milliseconds.isFinite ? min(max(milliseconds, 0), 1960) : 0
        if !initialized {
            applied = desired
            initialized = true
        }
    }

    func advance(nowMs: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let dt = min(max(nowMs - lastMs, 0), 250)
        let allowance = dt * Self.maxRatePerMs
        let delta = min(max(desired - applied, -allowance), allowance)
        applied += delta
        lastMs = nowMs
        return applied
    }
}

/// Bounded drop-oldest thread-safe frame queue matching `BoundedChannelFullMode.DropOldest`.
private final class BoundedFrameQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private let capacity: Int
    private var buffer: [EncodedFrame] = []
    private var closed = false
    private let onDrop: @Sendable () -> Void

    init(capacity: Int, onDrop: @escaping @Sendable () -> Void) {
        self.capacity = max(1, capacity)
        self.onDrop = onDrop
        self.buffer.reserveCapacity(self.capacity)
    }

    func push(_ frame: EncodedFrame) {
        var dropped = false
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        if buffer.count >= capacity {
            buffer.removeFirst()
            dropped = true
        } else {
            semaphore.signal()
        }
        buffer.append(frame)
        lock.unlock()
        if dropped {
            onDrop()
        }
    }

    func popWait() -> EncodedFrame? {
        semaphore.wait()
        lock.lock()
        defer { lock.unlock() }
        if closed || buffer.isEmpty {
            return nil
        }
        return buffer.removeFirst()
    }

    func close() {
        lock.lock()
        closed = true
        buffer.removeAll()
        lock.unlock()
        semaphore.signal()
    }
}

public enum ListenerPeerError: LocalizedError, Sendable {
    case socketCreationFailed(Int32)
    case socketBindFailed(String, Int32)
    case missingCertificateIdentity
    case invalidCandidate(String)

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let err):
            return "创建 UDP 套接字失败（errno \(err)）"
        case .socketBindFailed(let addr, let err):
            return "绑定 UDP 地址 \(addr) 失败（errno \(err)）"
        case .missingCertificateIdentity:
            return "无法生成 DTLS 证书"
        case .invalidCandidate(let reason):
            return reason
        }
    }
}

/// WebRTC ICE-lite + DTLS-SRTP + Opus RTP sender peer for browser `/signal` listeners.
public final class ListenerPeer: ListenerPeerProtocol, @unchecked Sendable {
    private let nic: LanInterfaceInfo
    private let signalAddress: String
    private let frameMs: Int
    private let compensation = PeerHostCompensation()
    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.dormcast.webrtc.io", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "com.dormcast.webrtc.sender", qos: .userInteractive)

    private var _state: String = "connecting"
    private var _connected: Bool = false
    private var _disposed: Bool = false
    private var _payloadType: Int = 111
    private var _sentFrames: Int64 = 0
    private var _droppedFrames: Int64 = 0
    private var _sentOctets: UInt32 = 0
    private var _rtpSequence: UInt16 = UInt16.random(in: 0...UInt16.max)
    private var _lastRtpTimestamp: UInt32 = 0
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)
    private let localIceUfrag: String = ListenerPeer.randomAlphaNum(length: 8)
    private let localIcePwd: String = ListenerPeer.randomAlphaNum(length: 24)
    private var certificateIdentity: DtlsCertificateIdentity?

    private var socketFd: Int32 = -1
    private var localPort: UInt16 = 0
    private var readSource: DispatchSourceRead?
    private var timerSource: DispatchSourceTimer?
    private var remotePeerAddr: sockaddr_in?
    private var dtlsSession: DtlsSrtpSession?
    private var lastSrNtpMiddle32: UInt32 = 0
    private var lastSrSentNs: UInt64 = 0
    private var lastRtcpSrNs: UInt64 = 0

    // Latest parsed RTCP Receiver Report telemetry
    public private(set) var rtcpRttMs: Double?
    public private(set) var rtcpJitterMs: Double?
    public private(set) var rtcpFractionLost: UInt8?
    public private(set) var rtcpPacketsLost: Int32?

    private var frameQueue: BoundedFrameQueue!
    private var _onSignal: (@Sendable (PeerSignalEvent) -> Void)?

    public var state: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    public var connected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _connected
    }

    public var sentFrames: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _sentFrames
    }

    public var droppedFrames: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _droppedFrames
    }

    public var sendDelayMs: Double {
        compensation.appliedMs
    }

    public var plannedSendDelayMs: Double {
        compensation.desiredMs
    }

    public var onSignal: (@Sendable (PeerSignalEvent) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onSignal
        }
        set {
            stateLock.lock()
            _onSignal = newValue
            stateLock.unlock()
        }
    }

    public init(nic: LanInterfaceInfo, signalAddress: String, frameMs: Int, initialDelayMs: Double = 0) {
        self.nic = nic
        self.signalAddress = signalAddress
        self.frameMs = max(10, frameMs)
        self.certificateIdentity = DtlsCertificateIdentity.shared
        if initialDelayMs > 0 {
            self.compensation.setDesired(initialDelayMs)
        }
        self.frameQueue = BoundedFrameQueue(capacity: 2100 / self.frameMs + 2) { [weak self] in
            self?.incrementDropped()
        }
        startSendLoop()
    }

    deinit {
        frameQueue?.close()
        if socketFd >= 0 && readSource == nil {
            Darwin.close(socketFd)
            socketFd = -1
        }
    }

    public func setCompensation(_ milliseconds: Double) {
        compensation.setDesired(milliseconds)
    }

    public func answer(offerSDP: String) async throws {
        let parsed = try SdpNegotiator.parseOffer(offerSDP)
        guard let identity = certificateIdentity ?? (try? DtlsCertificateIdentity()) else {
            throw ListenerPeerError.missingCertificateIdentity
        }
        self.certificateIdentity = identity

        let dtls = try DtlsSrtpSession(
            identity: identity,
            expectedRemoteFingerprint: parsed.remoteFingerprint
        )

        let isDisposed = stateLock.withLock {
            if _disposed { return true }
            _payloadType = parsed.opusPayloadType
            dtlsSession = dtls
            return false
        }
        if isDisposed { return }

        try bindUdpSocketIfNeeded()

        for inlineCandidate in parsed.inlineCandidates {
            try? addCandidate(inlineCandidate, sdpMid: parsed.mid, sdpMLineIndex: 0)
        }

        let answerSdp = SdpNegotiator.buildAnswer(
            offer: parsed,
            localAddress: nic.address,
            localPort: localPort,
            localIceUfrag: localIceUfrag,
            localIcePwd: localIcePwd,
            localFingerprintSha256: identity.sha256Fingerprint,
            ssrc: ssrc,
            frameMs: frameMs
        )
        emitSignal(.answer(sdp: answerSdp))
    }

    public func addCandidate(_ candidate: String, sdpMid: String?, sdpMLineIndex: UInt16) throws {
        if candidate.count > 2048 {
            throw ListenerPeerError.invalidCandidate("ICE candidate too large")
        }
        guard let parsed = ParsedIceCandidate.parse(candidate) else { return }
        guard parsed.transport == "udp", parsed.port > 0 else { return }

        let targetIP: String
        if LanInterfaceInfo.parseIPv4Octets(parsed.address) != nil {
            guard nic.contains(remoteAddress: parsed.address) || parsed.address == signalAddress else {
                return
            }
            targetIP = parsed.address
        } else if parsed.address.lowercased().hasSuffix(".local") {
            // Map mDNS obfuscated browser candidates to the authenticated WebSocket source IP.
            targetIP = signalAddress
        } else {
            return
        }

        guard let addr = Self.makeSockAddr(ip: targetIP, port: parsed.port) else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            if self.remotePeerAddr == nil {
                self.remotePeerAddr = addr
            }
        }
    }

    public func enqueue(_ frame: EncodedFrame) {
        guard connected else { return }
        frameQueue.push(frame)
    }

    public func dispose() async {
        let alreadyDisposed = stateLock.withLock {
            if _disposed { return true }
            _disposed = true
            _connected = false
            _state = "closed"
            _onSignal = nil
            return false
        }
        if alreadyDisposed { return }

        frameQueue.close()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.timerSource?.cancel()
                self.timerSource = nil
                if let rs = self.readSource {
                    self.readSource = nil
                    rs.cancel() // Cancel handler closes socketFd
                } else if self.socketFd >= 0 {
                    Darwin.close(self.socketFd)
                    self.socketFd = -1
                }
                continuation.resume()
            }
        }
    }

    // MARK: - UDP Socket & Demux

    private func bindUdpSocketIfNeeded() throws {
        try ioQueue.sync {
            if socketFd >= 0 { return }

            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else {
                throw ListenerPeerError.socketCreationFailed(errno)
            }

            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            guard var bindAddr = Self.makeSockAddr(ip: nic.address, port: 0) else {
                Darwin.close(fd)
                throw ListenerPeerError.socketBindFailed(nic.address, EINVAL)
            }

            let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                let err = errno
                Darwin.close(fd)
                throw ListenerPeerError.socketBindFailed(nic.address, err)
            }

            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    getsockname(fd, saPtr, &addrLen)
                }
            }
            guard nameRes == 0 else {
                let err = errno
                Darwin.close(fd)
                throw ListenerPeerError.socketBindFailed(nic.address, err)
            }

            self.socketFd = fd
            self.localPort = UInt16(bigEndian: boundAddr.sin_port)

            let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
            rs.setEventHandler { [weak self] in
                self?.drainSocket()
            }
            rs.setCancelHandler {
                Darwin.close(fd)
            }
            self.readSource = rs
            rs.resume()

            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
            timer.setEventHandler { [weak self] in
                self?.onPeriodicTick()
            }
            self.timerSource = timer
            timer.resume()
        }
    }

    private func drainSocket() {
        let fd = socketFd
        guard fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var srcAddr = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, saPtr, &srcLen)
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }
            guard n > 0 else { continue }
            let packet = Data(buffer.prefix(n))
            handleIncomingDatagram(packet, from: srcAddr)
        }
    }

    private func handleIncomingDatagram(_ packet: Data, from srcAddr: sockaddr_in) {
        guard let firstByte = packet.first else { return }
        guard let remoteIP = Self.ipString(from: srcAddr),
              nic.contains(remoteAddress: remoteIP) || remoteIP == signalAddress || (remoteIP == "127.0.0.1" && !LanInterface.isTailnetIPv4(nic.address)) else {
            return
        }

        // RFC 7983 demultiplexing:
        // 0..3 => STUN, 20..63 => DTLS, 128..191 => RTP/RTCP
        if firstByte <= 3 {
            handleStunPacket(packet, from: srcAddr)
        } else if firstByte >= 20 && firstByte <= 63 {
            handleDtlsPacket(packet, from: srcAddr)
        } else if firstByte >= 128 && firstByte <= 191 {
            handleRtcpPacket(packet)
        }
    }

    private func handleStunPacket(_ packet: Data, from srcAddr: sockaddr_in) {
        guard let req = StunServer.parseBindingRequest(packet, localIcePwd: localIcePwd),
              req.fingerprintValid else {
            return
        }
        if let username = req.username, !username.hasPrefix(localIceUfrag + ":") {
            return
        }
        if req.hasMessageIntegrity && !req.messageIntegrityValid {
            return
        }

        if remotePeerAddr == nil || req.useCandidate {
            remotePeerAddr = srcAddr
        }

        let ipHostOrder = UInt32(bigEndian: srcAddr.sin_addr.s_addr)
        let port = UInt16(bigEndian: srcAddr.sin_port)
        let response = StunServer.buildBindingSuccessResponse(
            transactionID: req.transactionID,
            remoteIPv4HostOrder: ipHostOrder,
            remotePort: port,
            localIcePwd: localIcePwd
        )
        sendDatagram(response, to: srcAddr)
    }

    private func handleDtlsPacket(_ packet: Data, from srcAddr: sockaddr_in) {
        stateLock.lock()
        let session = dtlsSession
        stateLock.unlock()
        guard let session else { return }

        if remotePeerAddr == nil {
            remotePeerAddr = srcAddr
        }

        let wasComplete = session.isHandshakeComplete
        do {
            let outgoing = try session.processIncoming(packet)
            for out in outgoing {
                sendDatagram(out, to: srcAddr)
            }
            if !wasComplete && session.isHandshakeComplete {
                stateLock.lock()
                if !_disposed {
                    _state = "connected"
                    _connected = true
                }
                stateLock.unlock()
                emitSignal(.peerState(state: "connected"))
            }
        } catch {
            transitionToFailed()
        }
    }

    private func handleRtcpPacket(_ packet: Data) {
        guard packet.count >= 8 else { return }
        let payloadType = packet[packet.startIndex + 1]
        // With rtcp-mux, RTCP payload types are 200..204 (SR, RR, SDES, BYE, APP).
        guard (200...204).contains(payloadType) else { return }

        stateLock.lock()
        let session = dtlsSession
        stateLock.unlock()
        guard let plain = session?.unprotectRtcp(packet) else { return }

        parseRtcpCompound(plain)
    }

    private func parseRtcpCompound(_ data: Data) {
        var offset = 0
        while offset + 4 <= data.count {
            let b0 = data[data.startIndex + offset]
            let rc = Int(b0 & 0x1F)
            let pt = data[data.startIndex + offset + 1]
            let lengthWords = Int(Self.readUInt16(data, at: offset + 2))
            let packetBytes = (lengthWords + 1) * 4
            guard offset + packetBytes <= data.count else { break }

            // RTCP Receiver Report (PT = 201)
            if pt == 201 && rc > 0 && offset + 8 + 24 <= data.count {
                // Parse first report block (24 bytes starting at offset + 8)
                let rb = offset + 8
                let reportedSsrc = Self.readUInt32(data, at: rb)
                if reportedSsrc == ssrc {
                    let word = Self.readUInt32(data, at: rb + 4)
                    let fractionLost = UInt8((word >> 24) & 0xFF)
                    let lostRaw = Int32(word & 0x00FF_FFFF)
                    let packetsLost = (lostRaw & 0x0080_0000) != 0 ? (lostRaw | Int32(bitPattern: 0xFF00_0000)) : lostRaw
                    let jitterSamples = Self.readUInt32(data, at: rb + 12)
                    let lsr = Self.readUInt32(data, at: rb + 16)
                    let dlsr = Self.readUInt32(data, at: rb + 20)

                    var computedRtt: Double?
                    if lsr != 0 && lsr == lastSrNtpMiddle32 && lastSrSentNs > 0 {
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        let elapsedMs = Double(nowNs &- lastSrSentNs) / 1_000_000.0
                        let dlsrMs = (Double(dlsr) / 65536.0) * 1000.0
                        let rtt = elapsedMs - dlsrMs
                        if rtt >= 0 && rtt < 10_000 {
                            computedRtt = rtt
                        }
                    }

                    stateLock.lock()
                    self.rtcpFractionLost = fractionLost
                    self.rtcpPacketsLost = packetsLost
                    self.rtcpJitterMs = Double(jitterSamples) / 48.0
                    if let computedRtt {
                        self.rtcpRttMs = computedRtt
                    }
                    stateLock.unlock()
                }
            }
            offset += packetBytes
        }
    }

    private func onPeriodicTick() {
        stateLock.lock()
        let isDisposed = _disposed
        let isConnected = _connected
        let session = dtlsSession
        stateLock.unlock()

        if isDisposed { return }

        if let session, !session.isHandshakeComplete, let remote = remotePeerAddr {
            if let timeoutMs = session.nextTimeoutMs(), timeoutMs == 0 {
                let retransmit = session.handleTimeout()
                for pkt in retransmit {
                    sendDatagram(pkt, to: remote)
                }
            }
        }

        if isConnected, let remote = remotePeerAddr {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastRtcpSrNs == 0 || (nowNs &- lastRtcpSrNs) >= 1_000_000_000 {
                lastRtcpSrNs = nowNs
                sendRtcpSenderReport(to: remote, nowNs: nowNs)
            }
        }
    }

    private func sendRtcpSenderReport(to remote: sockaddr_in, nowNs: UInt64) {
        stateLock.lock()
        let session = dtlsSession
        let frames = UInt32(truncatingIfNeeded: _sentFrames)
        let octets = _sentOctets
        let rtpTs = _lastRtpTimestamp
        stateLock.unlock()

        guard let session, session.isHandshakeComplete else { return }

        // NTP timestamp (epoch 1900-01-01 = Unix + 2,208,988,800 seconds)
        let unixSeconds = Date().timeIntervalSince1970
        let ntpSeconds = unixSeconds + 2_208_988_800.0
        let ntpMsw = UInt32(ntpSeconds)
        let ntpLsw = UInt32((ntpSeconds - floor(ntpSeconds)) * 4_294_967_296.0)
        lastSrNtpMiddle32 = ((ntpMsw & 0xFFFF) << 16) | ((ntpLsw >> 16) & 0xFFFF)
        lastSrSentNs = nowNs

        var sr = Data(capacity: 28)
        sr.append(0x80) // V=2, P=0, RC=0
        sr.append(200)  // PT=200 (SR)
        Self.appendUInt16(6, to: &sr) // length in 32-bit words minus one (7 - 1 = 6)
        Self.appendUInt32(ssrc, to: &sr)
        Self.appendUInt32(ntpMsw, to: &sr)
        Self.appendUInt32(ntpLsw, to: &sr)
        Self.appendUInt32(rtpTs, to: &sr)
        Self.appendUInt32(frames, to: &sr)
        Self.appendUInt32(octets, to: &sr)

        if let protected = session.protectRtcp(sr) {
            sendDatagram(protected, to: remote)
        }
    }

    private func sendDatagram(_ data: Data, to addr: sockaddr_in) {
        let fd = socketFd
        guard fd >= 0, !data.isEmpty else { return }
        var target = addr
        data.withUnsafeBytes { rawPtr in
            withUnsafePointer(to: &target) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = sendto(fd, rawPtr.baseAddress, data.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    // MARK: - RTP Pacing & Send Loop

    private func startSendLoop() {
        sendQueue.async { [weak self] in
            while let self {
                guard let frame = self.frameQueue.popWait() else {
                    break
                }
                if self.isDisposed { break }

                var nowMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
                var delay = self.compensation.advance(nowMs: nowMs)

                while self.connected && !self.isDisposed {
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let elapsedMs = nowNs >= frame.capturedAtNs
                        ? Double(nowNs - frame.capturedAtNs) / 1_000_000.0
                        : 0
                    if elapsedMs >= delay { break }
                    usleep(2000) // 2 ms pacing granularity matching ListenerPeer.cs
                    nowMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
                    delay = self.compensation.advance(nowMs: nowMs)
                }

                if !self.connected || self.isDisposed {
                    self.incrementDropped()
                    continue
                }

                let finalNowNs = DispatchTime.now().uptimeNanoseconds
                let totalElapsedMs = finalNowNs >= frame.capturedAtNs
                    ? Double(finalNowNs - frame.capturedAtNs) / 1_000_000.0
                    : 0
                if totalElapsedMs - delay > 60.0 {
                    self.incrementDropped()
                    continue
                }

                self.sendRtpFrame(frame)
            }
        }
    }

    private func sendRtpFrame(_ frame: EncodedFrame) {
        stateLock.lock()
        let isConnected = _connected && !_disposed
        let session = dtlsSession
        let pt = UInt8(_payloadType & 0x7F)
        let seq = _rtpSequence
        _rtpSequence &+= 1
        _lastRtpTimestamp = frame.rtpTimestamp
        stateLock.unlock()

        guard isConnected, let session else {
            incrementDropped()
            return
        }

        var rtp = Data(capacity: 12 + frame.payload.count)
        rtp.append(0x80) // V=2, P=0, X=0, CC=0
        rtp.append(pt)
        Self.appendUInt16(seq, to: &rtp)
        Self.appendUInt32(frame.rtpTimestamp, to: &rtp)
        Self.appendUInt32(ssrc, to: &rtp)
        rtp.append(frame.payload)

        guard let srtp = session.protectRtp(rtp) else {
            incrementDropped()
            return
        }

        ioQueue.async { [weak self] in
            guard let self, let remote = self.remotePeerAddr else { return }
            self.sendDatagram(srtp, to: remote)
        }

        stateLock.lock()
        _sentFrames += 1
        _sentOctets &+= UInt32(truncatingIfNeeded: frame.payload.count)
        stateLock.unlock()
    }

    private var isDisposed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _disposed
    }

    private func incrementDropped() {
        stateLock.lock()
        _droppedFrames += 1
        stateLock.unlock()
    }

    private func transitionToFailed() {
        stateLock.lock()
        if _disposed {
            stateLock.unlock()
            return
        }
        _connected = false
        _state = "failed"
        stateLock.unlock()
        emitSignal(.peerState(state: "failed"))
    }

    private func emitSignal(_ event: PeerSignalEvent) {
        stateLock.lock()
        let cb = _onSignal
        stateLock.unlock()
        cb?(event)
    }

    // MARK: - Helpers

    private static func makeSockAddr(ip: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return nil
        }
        return addr
    }

    private static func ipString(from addr: sockaddr_in) -> String? {
        var inAddr = addr.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buf)
    }

    private static func randomAlphaNum(length: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
