import CommonCrypto
import Darwin
import Foundation

public enum WebSocketMessage: Sendable {
    case text(Data)
    case binary(Data)
    case closed(code: UInt16, reason: String)
}

public enum WebSocketError: LocalizedError, Sendable {
    case closed
    case timeout
    case frameTooLarge
    case protocolViolation(String)
    case writeFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .closed: return "WebSocket closed"
        case .timeout: return "WebSocket timeout"
        case .frameTooLarge: return "WebSocket frame exceeds 32 KiB"
        case .protocolViolation(let msg): return "WebSocket protocol error: \(msg)"
        case .writeFailed(let err): return "WebSocket write failed (\(err))"
        }
    }
}

/// Async-friendly RFC 6455 WebSocket connection over a non-blocking BSD TCP socket.
public final class WebSocketConnection: @unchecked Sendable {
    public static let maxMessageBytes = 32_768
    private static let keepAlivePingIntervalNs: UInt64 = 15_000_000_000
    private static let keepAliveTimeoutNs: UInt64 = 45_000_000_000

    private let fd: Int32
    public let remoteAddress: String
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.dormcast.ws.io", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "com.dormcast.ws.write", qos: .userInitiated)

    private var readSource: DispatchSourceRead?
    private var pingTimer: DispatchSourceTimer?
    private var readBuffer: Data
    private var eof = false
    private var closed = false
    private var readWaiter: CheckedContinuation<Void, Error>?
    private var lastPongOrDataNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    // Fragmentation assembly state
    private var fragmentedOpcode: UInt8?
    private var fragmentedPayload = Data()

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && !eof
    }

    init(fd: Int32, remoteAddress: String, initialData: Data = Data()) {
        self.fd = fd
        self.remoteAddress = remoteAddress
        self.readBuffer = initialData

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
        timer.schedule(deadline: .now() + .seconds(15), repeating: .seconds(15))
        timer.setEventHandler { [weak self] in
            self?.onKeepAliveTick()
        }
        self.pingTimer = timer
        timer.resume()
    }

    deinit {
        abort()
    }

    public func receiveText(timeoutSeconds: Double? = nil) async throws -> Data {
        while true {
            let msg = try await receiveMessage(timeoutSeconds: timeoutSeconds)
            switch msg {
            case .text(let data):
                return data
            case .binary:
                throw WebSocketError.protocolViolation("Text messages only")
            case .closed:
                throw WebSocketError.closed
            }
        }
    }

    public func receiveMessage(timeoutSeconds: Double? = nil) async throws -> WebSocketMessage {
        let deadlineNs: UInt64? = timeoutSeconds.map {
            DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0.05, $0) * 1_000_000_000)
        }

        while true {
            let (frame, bufferedCount) = try parseNextFrame()
            if let frame {
                switch frame.opcode {
                case 0x8: // Close
                    var code: UInt16 = 1000
                    var reason = ""
                    if frame.payload.count >= 2 {
                        code = (UInt16(frame.payload[frame.payload.startIndex]) << 8)
                            | UInt16(frame.payload[frame.payload.startIndex + 1])
                        if frame.payload.count > 2 {
                            reason = String(data: frame.payload.dropFirst(2), encoding: .utf8) ?? ""
                        }
                    }
                    sendControlFrameSync(opcode: 0x8, payload: frame.payload.prefix(2), timeoutMs: 300)
                    abort()
                    return .closed(code: code, reason: reason)
                case 0x9: // Ping -> reply Pong
                    sendControlFrameSync(opcode: 0xA, payload: frame.payload, timeoutMs: 500)
                    continue
                case 0xA: // Pong
                    lock.withLock {
                        lastPongOrDataNs = DispatchTime.now().uptimeNanoseconds
                    }
                    continue
                case 0x1, 0x2: // Text or Binary
                    if frame.fin {
                        if fragmentedOpcode != nil {
                            throw WebSocketError.protocolViolation("Unexpected non-continuation frame")
                        }
                        return frame.opcode == 0x1 ? .text(frame.payload) : .binary(frame.payload)
                    } else {
                        if fragmentedOpcode != nil {
                            throw WebSocketError.protocolViolation("Nested fragmented frame")
                        }
                        fragmentedOpcode = frame.opcode
                        fragmentedPayload = frame.payload
                        if fragmentedPayload.count > Self.maxMessageBytes {
                            throw WebSocketError.frameTooLarge
                        }
                    }
                case 0x0: // Continuation
                    guard let op = fragmentedOpcode else {
                        throw WebSocketError.protocolViolation("Unexpected continuation frame")
                    }
                    if fragmentedPayload.count + frame.payload.count > Self.maxMessageBytes {
                        throw WebSocketError.frameTooLarge
                    }
                    fragmentedPayload.append(frame.payload)
                    if frame.fin {
                        let complete = fragmentedPayload
                        fragmentedOpcode = nil
                        fragmentedPayload = Data()
                        return op == 0x1 ? .text(complete) : .binary(complete)
                    }
                default:
                    throw WebSocketError.protocolViolation("Unsupported opcode \(frame.opcode)")
                }
            }

            try await waitForMoreBytes(previousCount: bufferedCount, deadlineNs: deadlineNs)
        }
    }

    public func sendText(_ data: Data, timeoutMs: Int = 3000) async throws {
        try await sendFrame(opcode: 0x1, payload: data, timeoutMs: timeoutMs)
    }

    public func sendText(_ string: String, timeoutMs: Int = 3000) async throws {
        try await sendFrame(opcode: 0x1, payload: Data(string.utf8), timeoutMs: timeoutMs)
    }

    public func sendBinary(_ data: Data, timeoutMs: Int = 2000) async throws {
        try await sendFrame(opcode: 0x2, payload: data, timeoutMs: timeoutMs)
    }

    public func close(code: UInt16 = 1000, reason: String = "") async {
        var payload = Data(capacity: 2 + reason.utf8.count)
        payload.append(UInt8((code >> 8) & 0xFF))
        payload.append(UInt8(code & 0xFF))
        payload.append(contentsOf: reason.utf8.prefix(123))
        try? await sendFrame(opcode: 0x8, payload: payload, timeoutMs: 500)
        abort()
    }

    public func abort() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let waiter = readWaiter
        readWaiter = nil
        let rs = readSource
        readSource = nil
        let pt = pingTimer
        pingTimer = nil
        lock.unlock()

        waiter?.resume(throwing: WebSocketError.closed)
        pt?.cancel()
        if let rs {
            rs.cancel()
        } else {
            Darwin.close(fd)
        }
    }

    // MARK: - Internal Framing & I/O

    private struct RawFrame {
        let fin: Bool
        let opcode: UInt8
        let payload: Data
    }

    private func parseNextFrame() throws -> (RawFrame?, Int) {
        lock.lock()
        defer { lock.unlock() }

        guard readBuffer.count >= 2 else {
            if closed || eof { throw WebSocketError.closed }
            return (nil, readBuffer.count)
        }

        let b0 = readBuffer[readBuffer.startIndex]
        let b1 = readBuffer[readBuffer.startIndex + 1]
        let fin = (b0 & 0x80) != 0
        let rsv = b0 & 0x70
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var payloadLen = UInt64(b1 & 0x7F)
        var offset = 2

        if rsv != 0 {
            throw WebSocketError.protocolViolation("Non-zero RSV bits")
        }
        if !masked {
            throw WebSocketError.protocolViolation("Client frames must be masked")
        }

        if payloadLen == 126 {
            guard readBuffer.count >= offset + 2 else { return (nil, readBuffer.count) }
            payloadLen = (UInt64(readBuffer[readBuffer.startIndex + offset]) << 8)
                | UInt64(readBuffer[readBuffer.startIndex + offset + 1])
            offset += 2
        } else if payloadLen == 127 {
            guard readBuffer.count >= offset + 8 else { return (nil, readBuffer.count) }
            var len64: UInt64 = 0
            for i in 0..<8 {
                len64 = (len64 << 8) | UInt64(readBuffer[readBuffer.startIndex + offset + i])
            }
            payloadLen = len64
            offset += 8
        }

        if payloadLen > UInt64(Self.maxMessageBytes) {
            throw WebSocketError.frameTooLarge
        }

        let intLen = Int(payloadLen)
        let totalNeeded = offset + 4 + intLen
        guard readBuffer.count >= totalNeeded else {
            if closed || eof { throw WebSocketError.closed }
            return (nil, readBuffer.count)
        }

        let maskStart = readBuffer.startIndex + offset
        let m0 = readBuffer[maskStart]
        let m1 = readBuffer[maskStart + 1]
        let m2 = readBuffer[maskStart + 2]
        let m3 = readBuffer[maskStart + 3]
        let mask = (m0, m1, m2, m3)

        let payloadStart = maskStart + 4
        var payload = Data(count: intLen)
        if intLen > 0 {
            payload.withUnsafeMutableBytes { outPtr in
                let outBytes = outPtr.bindMemory(to: UInt8.self)
                for i in 0..<intLen {
                    let maskByte: UInt8
                    switch i & 3 {
                    case 0: maskByte = mask.0
                    case 1: maskByte = mask.1
                    case 2: maskByte = mask.2
                    default: maskByte = mask.3
                    }
                    outBytes[i] = readBuffer[payloadStart + i] ^ maskByte
                }
            }
        }

        readBuffer.removeFirst(totalNeeded)
        return (RawFrame(fin: fin, opcode: opcode, payload: payload), readBuffer.count)
    }

    private func waitForMoreBytes(previousCount: Int, deadlineNs: UInt64?) async throws {
        var timeoutItem: DispatchWorkItem?
        if let deadlineNs {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNs {
                throw WebSocketError.timeout
            }
            let remainingNs = deadlineNs - now
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let waiter = self.readWaiter
                self.readWaiter = nil
                self.lock.unlock()
                waiter?.resume(throwing: WebSocketError.timeout)
            }
            timeoutItem = item
            ioQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(min(remainingNs, UInt64(Int.max)))), execute: item)
        }
        defer { timeoutItem?.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if closed || eof || Task.isCancelled {
                        cont.resume(throwing: WebSocketError.closed)
                        return
                    }
                    if readBuffer.count > previousCount {
                        cont.resume()
                        return
                    }
                    readWaiter = cont
                }
            }
        } onCancel: {
            let waiter = lock.withLock {
                let w = readWaiter
                readWaiter = nil
                return w
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    private func drainSocket() {
        var buf = [UInt8](repeating: 0, count: 16384)
        var receivedAny = false
        var hitEof = false

        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 {
                receivedAny = true
                lock.lock()
                if readBuffer.count + n > 262_144 {
                    eof = true
                    let waiter = readWaiter
                    readWaiter = nil
                    lock.unlock()
                    waiter?.resume(throwing: WebSocketError.frameTooLarge)
                    abort()
                    return
                }
                readBuffer.append(contentsOf: buf.prefix(n))
                lastPongOrDataNs = DispatchTime.now().uptimeNanoseconds
                lock.unlock()
            } else if n == 0 {
                hitEof = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                hitEof = true
                break
            }
        }

        if hitEof {
            lock.lock()
            eof = true
            let waiter = readWaiter
            readWaiter = nil
            lock.unlock()
            waiter?.resume(throwing: WebSocketError.closed)
        } else if receivedAny {
            lock.lock()
            let waiter = readWaiter
            readWaiter = nil
            lock.unlock()
            waiter?.resume()
        }
    }

    private func onKeepAliveTick() {
        lock.lock()
        let isClosed = closed || eof
        let lastActivity = lastPongOrDataNs
        lock.unlock()
        if isClosed { return }

        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastActivity > Self.keepAliveTimeoutNs {
            abort()
            return
        }
        sendControlFrameSync(opcode: 0x9, payload: Data(), timeoutMs: 1000)
    }

    private func sendFrame(opcode: UInt8, payload: Data, timeoutMs: Int) async throws {
        let frame = Self.encodeServerFrame(opcode: opcode, payload: payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: WebSocketError.closed)
                    return
                }
                do {
                    try self.writeAllBlockingWithTimeout(frame, timeoutMs: timeoutMs)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func sendControlFrameSync(opcode: UInt8, payload: Data, timeoutMs: Int) {
        let frame = Self.encodeServerFrame(opcode: opcode, payload: payload)
        writeQueue.async { [weak self] in
            try? self?.writeAllBlockingWithTimeout(frame, timeoutMs: timeoutMs)
        }
    }

    private func writeAllBlockingWithTimeout(_ data: Data, timeoutMs: Int) throws {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed { throw WebSocketError.closed }

        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(100, timeoutMs)) * 1_000_000
        var offset = 0
        try data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            while offset < data.count {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadlineNs {
                    throw WebSocketError.timeout
                }
                let sent = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    let remMs = max(1, Int32((deadlineNs - nowNs) / 1_000_000))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, remMs)
                    if ready <= 0 {
                        throw WebSocketError.timeout
                    }
                } else {
                    throw WebSocketError.writeFailed(errno)
                }
            }
        }
    }

    private static func encodeServerFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data(capacity: 10 + payload.count)
        out.append(0x80 | (opcode & 0x0F))
        let count = payload.count
        if count < 126 {
            out.append(UInt8(count))
        } else if count <= Int(UInt16.max) {
            out.append(126)
            out.append(UInt8((count >> 8) & 0xFF))
            out.append(UInt8(count & 0xFF))
        } else {
            out.append(127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }
}

/// Pure Darwin/Dispatch HTTP/1.1 + RFC 6455 WebSocket server bound exclusively to `nic.address:port`.
public final class HttpWebSocketServer: @unchecked Sendable {
    public static let maxRequestBytes = 32_768
    public static let maxConcurrentHttpConnections = 48
    public static let headerTimeoutSeconds: TimeInterval = 8
    public static let maxWebSocketSlots = 16

    public struct RequestHandlerContext: Sendable {
        public let authenticate: @Sendable (String?) -> Bool
        public let coverProvider: @Sendable (String) -> CoverImage?
        public let onSignalWebSocket: @Sendable (WebSocketConnection) async -> Void
        public let onStreamWebSocket: @Sendable (WebSocketConnection) async -> Void
    }

    private let nic: LanInterfaceInfo
    private let isTailnet: Bool
    private let port: Int
    private let identityHostName: String
    private let handlers: RequestHandlerContext

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.dormcast.http.accept", qos: .userInitiated)
    private let connQueue = DispatchQueue(label: "com.dormcast.http.conn", qos: .userInitiated, attributes: .concurrent)

    private var listenFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var stopping = false
    private var activeHttpConnections = 0
    private var activeWebSocketSlots = 0

    public init(
        nic: LanInterfaceInfo,
        port: Int,
        identityHostName: String,
        handlers: RequestHandlerContext,
        isTailnet: Bool = false
    ) {
        self.nic = nic
        self.port = port
        self.identityHostName = identityHostName
        self.handlers = handlers
        self.isTailnet = isTailnet
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard isTailnet ? LanInterface.isTailnetIPv4(nic.address) : LanInterface.isPrivate(nic.address) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EADDRNOTAVAIL))
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = UInt16(port).bigEndian
        guard nic.address.withCString({ inet_pton(AF_INET, $0, &bindAddr.sin_addr) }) == 1 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        lock.lock()
        listenFd = fd
        stopping = false
        let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        rs.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        rs.setCancelHandler {
            Darwin.close(fd)
        }
        acceptSource = rs
        lock.unlock()

        rs.resume()
    }

    public func stop() {
        lock.lock()
        stopping = true
        let rs = acceptSource
        acceptSource = nil
        let fd = listenFd
        listenFd = -1
        lock.unlock()

        if let rs {
            rs.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func acceptPendingConnections() {
        lock.lock()
        let fd = listenFd
        let isStopping = stopping
        lock.unlock()
        guard fd >= 0, !isStopping else { return }

        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(fd, saPtr, &clientLen)
                }
            }
            if clientFd < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }

            var yes: Int32 = 1
            _ = setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(clientFd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))

            guard let remoteIP = Self.ipv4String(from: clientAddr) else {
                Darwin.close(clientFd)
                continue
            }

            lock.lock()
            if stopping || activeHttpConnections >= Self.maxConcurrentHttpConnections {
                lock.unlock()
                Darwin.close(clientFd)
                continue
            }
            activeHttpConnections += 1
            lock.unlock()

            connQueue.async { [self] in
                handleRawHttpClient(fd: clientFd, remoteIP: remoteIP)
            }
        }
    }

    private func releaseHttpConnectionCount() {
        lock.lock()
        activeHttpConnections = max(0, activeHttpConnections - 1)
        lock.unlock()
    }

    private func tryAcquireWebSocketSlot() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopping || activeWebSocketSlots >= Self.maxWebSocketSlots {
            return false
        }
        activeWebSocketSlots += 1
        return true
    }

    private func releaseWebSocketSlot() {
        lock.lock()
        activeWebSocketSlots = max(0, activeWebSocketSlots - 1)
        lock.unlock()
    }

    private func handleRawHttpClient(fd: Int32, remoteIP: String) {
        var handedOffToWebSocket = false
        defer {
            if !handedOffToWebSocket {
                Darwin.close(fd)
            }
            releaseHttpConnectionCount()
        }

        // Enforce 8-second header read timeout using poll() on non-blocking socket.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        guard let (headerBytes, remainder) = readHttpRequestHeaders(fd: fd) else {
            return
        }
        guard let request = parseHttpRequest(headerBytes) else {
            sendSimpleResponse(fd: fd, status: 400, reason: "Bad Request", hostHeader: nil)
            return
        }

        let hostHeader = request.headers["host"]
        let pathOnly = String(request.target.prefix { $0 != "?" })
        guard !lock.withLock({ stopping }),
              permits(remote: remoteIP, host: hostHeader, path: pathOnly) else {
            sendSimpleResponse(fd: fd, status: 403, reason: "Forbidden")
            return
        }
        let securityHeaders = buildSecurityHeaders(hostHeader: hostHeader ?? "\(nic.address):\(port)")

        // 2. WebSocket upgrades
        if isWebSocketUpgrade(request) {
            if pathOnly == "/signal" || pathOnly == "/stream" {
                lock.lock()
                let isStopping = stopping
                lock.unlock()
                if isStopping {
                    sendSimpleResponse(fd: fd, status: 503, reason: "Service Unavailable", extraHeaders: securityHeaders)
                    return
                }

                let origin = request.headers["origin"] ?? ""
                let expectedOrigin = "http://\(hostHeader ?? "")"
                if pathOnly == "/signal" {
                    guard !origin.isEmpty && origin == expectedOrigin else {
                        sendSimpleResponse(fd: fd, status: 403, reason: "Forbidden", extraHeaders: securityHeaders)
                        return
                    }
                } else {
                    guard origin.isEmpty || origin == expectedOrigin else {
                        sendSimpleResponse(fd: fd, status: 403, reason: "Forbidden", extraHeaders: securityHeaders)
                        return
                    }
                }

                guard let wsKey = request.headers["sec-websocket-key"], !wsKey.isEmpty else {
                    sendSimpleResponse(fd: fd, status: 400, reason: "Bad Request", extraHeaders: securityHeaders)
                    return
                }

                guard tryAcquireWebSocketSlot() else {
                    sendSimpleResponse(fd: fd, status: 429, reason: "Too Many Requests", extraHeaders: securityHeaders)
                    return
                }

                let acceptKey = Self.computeWebSocketAccept(wsKey)
                var handshake = "HTTP/1.1 101 Switching Protocols\r\n"
                handshake += "Upgrade: websocket\r\n"
                handshake += "Connection: Upgrade\r\n"
                handshake += "Sec-WebSocket-Accept: \(acceptKey)\r\n"
                for (k, v) in securityHeaders {
                    handshake += "\(k): \(v)\r\n"
                }
                handshake += "\r\n"

                guard writeAll(fd: fd, data: Data(handshake.utf8)) else {
                    releaseWebSocketSlot()
                    return
                }

                handedOffToWebSocket = true
                let wsConn = WebSocketConnection(fd: fd, remoteAddress: remoteIP, initialData: remainder)
                let handler = pathOnly == "/signal" ? handlers.onSignalWebSocket : handlers.onStreamWebSocket
                Task {
                    defer { self.releaseWebSocketSlot() }
                    await handler(wsConn)
                }
                return
            }
        }

        // 3. HTTP GET Routes
        if request.method != "GET" {
            sendSimpleResponse(fd: fd, status: 405, reason: "Method Not Allowed", extraHeaders: securityHeaders)
            return
        }

        if pathOnly.hasPrefix("/cover/") {
            let revision = String(pathOnly.dropFirst("/cover/".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let auth = request.headers["authorization"] ?? ""
            guard auth.hasPrefix("Bearer "),
                  handlers.authenticate(String(auth.dropFirst("Bearer ".count))) else {
                sendSimpleResponse(fd: fd, status: 401, reason: "Unauthorized", extraHeaders: securityHeaders)
                return
            }
            guard let cover = handlers.coverProvider(revision) else {
                sendSimpleResponse(fd: fd, status: 404, reason: "Not Found", extraHeaders: securityHeaders)
                return
            }
            sendBodyResponse(
                fd: fd,
                status: 200,
                reason: "OK",
                contentType: cover.contentType,
                body: cover.data,
                extraHeaders: securityHeaders
            )
            return
        }

        if isTailnet {
            // No browser signaller on this listener. Do not run the LAN player's
            // auto-reconnect loop or store the fragment in browser storage.
            let notice = "请用宿舍之音客户端扫码或粘贴完整链接。浏览器收听请使用局域网地址。"
            sendBodyResponse(fd: fd, status: 200, reason: "OK", contentType: "text/plain; charset=utf-8",
                             body: Data(notice.utf8), extraHeaders: securityHeaders)
            return
        }

        if let asset = DormCastResources.loadStaticAsset(path: pathOnly) {
            sendBodyResponse(
                fd: fd,
                status: 200,
                reason: "OK",
                contentType: asset.contentType,
                body: asset.data,
                extraHeaders: securityHeaders
            )
            return
        }

        sendSimpleResponse(fd: fd, status: 404, reason: "Not Found", extraHeaders: securityHeaders)
    }

    // MARK: - HTTP Parsing & Security Helpers

    private struct HttpRequest {
        let method: String
        let target: String
        let headers: [String: String]
    }

    private func readHttpRequestHeaders(fd: Int32) -> (Data, Data)? {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(Self.headerTimeoutSeconds * 1_000_000_000)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

        while true {
            if let range = buffer.range(of: separator) {
                let headerPart = Data(buffer[..<range.lowerBound])
                let remainder = Data(buffer[range.upperBound...])
                return (headerPart, remainder)
            }
            if buffer.count >= Self.maxRequestBytes {
                return nil
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                return nil
            }

            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                buffer.append(contentsOf: chunk.prefix(n))
            } else if n == 0 {
                return nil
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                let remMs = max(1, Int32((deadlineNs - nowNs) / 1_000_000))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, remMs) <= 0 {
                    return nil
                }
            } else {
                return nil
            }
        }
    }

    private func parseHttpRequest(_ headerData: Data) -> HttpRequest? {
        guard let text = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "host" && headers[name] != nil { return nil }
            headers[name] = value
        }
        return HttpRequest(method: String(parts[0]).uppercased(), target: String(parts[1]), headers: headers)
    }

    // Each instance owns one explicitly bound socket. Host cannot select the policy.
    func permits(remote: String, host: String?, path: String) -> Bool {
        if !isTailnet { return nic.contains(remoteAddress: remote) && isValidHostHeader(host) }
        guard LanInterface.isTailnetIPv4(remote), host == "\(nic.address):\(port)" else { return false }
        return path == "/" || path == "/index.html" || path == "/stream" || path.hasPrefix("/cover/")
    }

    private func isValidHostHeader(_ hostHeader: String?) -> Bool {
        guard let hostHeader, !hostHeader.isEmpty else { return false }
        let parts = hostHeader.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let parsedPort = Int(parts[1]),
              parsedPort == port else {
            return false
        }
        let hostName = String(parts[0])
        return hostName == nic.address
            || hostName.caseInsensitiveCompare(identityHostName) == .orderedSame
    }

    private func isWebSocketUpgrade(_ request: HttpRequest) -> Bool {
        guard request.method == "GET" else { return false }
        let upgrade = request.headers["upgrade"]?.lowercased() ?? ""
        let connection = request.headers["connection"]?.lowercased() ?? ""
        return upgrade == "websocket" && connection.contains("upgrade")
    }

    private func buildSecurityHeaders(hostHeader: String) -> [(String, String)] {
        [
            ("Cache-Control", "no-store"),
            ("X-Content-Type-Options", "nosniff"),
            ("Referrer-Policy", "no-referrer"),
            ("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self' ws://\(hostHeader); media-src 'self' blob:; img-src 'self' data: blob:; frame-ancestors 'none'; base-uri 'none'")
        ]
    }

    private func sendSimpleResponse(
        fd: Int32,
        status: Int,
        reason: String,
        hostHeader: String? = nil,
        extraHeaders: [(String, String)] = []
    ) {
        var headerText = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nContent-Length: 0\r\n"
        if !extraHeaders.isEmpty {
            for (k, v) in extraHeaders {
                headerText += "\(k): \(v)\r\n"
            }
        } else if let hostHeader {
            for (k, v) in buildSecurityHeaders(hostHeader: hostHeader) {
                headerText += "\(k): \(v)\r\n"
            }
        }
        headerText += "\r\n"
        _ = writeAll(fd: fd, data: Data(headerText.utf8))
    }

    private func sendBodyResponse(
        fd: Int32,
        status: Int,
        reason: String,
        contentType: String,
        body: Data,
        extraHeaders: [(String, String)]
    ) {
        var headerText = "HTTP/1.1 \(status) \(reason)\r\n"
        headerText += "Connection: close\r\n"
        headerText += "Content-Type: \(contentType)\r\n"
        headerText += "Content-Length: \(body.count)\r\n"
        for (k, v) in extraHeaders {
            headerText += "\(k): \(v)\r\n"
        }
        headerText += "\r\n"
        var payload = Data(headerText.utf8)
        payload.append(body)
        _ = writeAll(fd: fd, data: payload)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ 5_000_000_000
        var offset = 0
        return data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return true }
            while offset < data.count {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadlineNs { return false }
                let sent = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    let remMs = max(1, Int32((deadlineNs - nowNs) / 1_000_000))
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, remMs) <= 0 { return false }
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func computeWebSocketAccept(_ key: String) -> String {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let bytes = Array(magic.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1(bytes, CC_LONG(bytes.count), &digest)
        return Data(digest).base64EncodedString()
    }

    private static func ipv4String(from addr: sockaddr_in) -> String? {
        var inAddr = addr.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buf)
    }
}
