import Darwin
import dnssd
import Foundation

/// Publishes `_http._tcp` service and the host's canonical `dormcast-<hex>.local` IPv4 `A` record
/// via macOS Bonjour (`dnssd`) and verifies local mDNS resolution within a 1500 ms budget.
public final class StableAddressPublisher: @unchecked Sendable {
    private static let recordTTLSeconds: UInt32 = 120
    private static let probeBudgetMs: Int = 1500

    private let stateLock = NSLock()
    private let dnssdQueue = DispatchQueue(label: "com.dormcast.mdns.publisher", qos: .utility)

    private var _isAvailable = false
    private var _status = "尚未发布固定地址"
    private var _disposed = false

    private var sharedConnection: DNSServiceRef?
    private var serviceRef: DNSServiceRef?
    private var addressRecordRef: DNSRecordRef?
    private var queryRef: DNSServiceRef?
    private var activeAttemptToken = UUID()
    private var probeContinuation: CheckedContinuation<Bool, Never>?

    public var isAvailable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isAvailable
    }

    public var status: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _status
    }

    public init() {}

    deinit {
        stop()
    }

    public func startAndVerify(
        nic: LanInterfaceInfo,
        identity: JoinIdentity,
        port: Int,
        roomName: String? = nil
    ) async -> Bool {
        await stopAsync()

        let shouldAbort = stateLock.withLock {
            if _disposed { return true }
            _isAvailable = false
            return false
        }
        if shouldAbort { return false }

        guard LanInterface.supportsMulticast(nic) else {
            setStatus(available: false, status: "固定地址不可用，已切换 IPv4")
            return false
        }

        let ifIndex = if_nametoindex(nic.id)
        guard ifIndex != 0 else {
            setStatus(available: false, status: "固定地址不可用，已切换 IPv4")
            return false
        }

        var ipv4Addr = in_addr()
        guard nic.address.withCString({ inet_pton(AF_INET, $0, &ipv4Addr) }) == 1 else {
            setStatus(available: false, status: "固定地址不可用，已切换 IPv4")
            return false
        }

        let canonicalHost = identity.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let fqdnHost = canonicalHost + "."
        let prefix = canonicalHost.split(separator: ".").first.map(String.init) ?? "dormcast"
        let instanceLabel = "\(prefix)-\(port)"
        let txtData = Self.buildTxtRecordData(roomName: roomName)
        let attemptToken = UUID()

        let registered = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            dnssdQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: false)
                    return
                }
                self.stateLock.lock()
                if self._disposed {
                    self.stateLock.unlock()
                    cont.resume(returning: false)
                    return
                }
                self.activeAttemptToken = attemptToken
                self.stateLock.unlock()

                var conn: DNSServiceRef?
                guard DNSServiceCreateConnection(&conn) == kDNSServiceErr_NoError, let conn else {
                    cont.resume(returning: false)
                    return
                }

                guard DNSServiceSetDispatchQueue(conn, self.dnssdQueue) == kDNSServiceErr_NoError else {
                    DNSServiceRefDeallocate(conn)
                    cont.resume(returning: false)
                    return
                }

                self.sharedConnection = conn

                let contextPtr = Unmanaged.passUnretained(self).toOpaque()

                // 1. Register the A record for `dormcast-<fp16>.local.` -> `nic.address`
                var aRec: DNSRecordRef?
                var rawAddr = ipv4Addr.s_addr
                let aErr = withUnsafeBytes(of: &rawAddr) { addrBytes in
                    DNSServiceRegisterRecord(
                        conn,
                        &aRec,
                        DNSServiceFlags(kDNSServiceFlagsUnique),
                        ifIndex,
                        fqdnHost,
                        UInt16(kDNSServiceType_A),
                        UInt16(kDNSServiceClass_IN),
                        4,
                        addrBytes.baseAddress,
                        Self.recordTTLSeconds,
                        { _, _, _, errorCode, _ in
                            _ = errorCode
                        },
                        contextPtr
                    )
                }
                if aErr == kDNSServiceErr_NoError {
                    self.addressRecordRef = aRec
                }

                // 2. Register `_http._tcp` service pointing SRV target to `dormcast-<fp16>.local.`
                var svcRef: DNSServiceRef? = conn
                let regErr = txtData.withUnsafeBytes { txtBytes in
                    DNSServiceRegister(
                        &svcRef,
                        DNSServiceFlags(kDNSServiceFlagsShareConnection | kDNSServiceFlagsNoAutoRename),
                        ifIndex,
                        instanceLabel,
                        "_http._tcp",
                        "local.",
                        fqdnHost,
                        UInt16(port).bigEndian,
                        UInt16(txtData.count),
                        txtBytes.baseAddress,
                        { _, _, errorCode, _, _, _, ctx in
                            guard let ctx else { return }
                            let owner = Unmanaged<StableAddressPublisher>.fromOpaque(ctx).takeUnretainedValue()
                            if errorCode != kDNSServiceErr_NoError {
                                owner.finishProbe(result: false)
                            }
                        },
                        contextPtr
                    )
                }
                guard regErr == kDNSServiceErr_NoError, let svcRef else {
                    self.teardownLockedOnQueue()
                    cont.resume(returning: false)
                    return
                }
                self.serviceRef = svcRef
                cont.resume(returning: true)
            }
        }

        guard registered else {
            setStatus(available: false, status: "固定地址不可用，已切换 IPv4")
            return false
        }

        let verified = await verifyResolution(
            fqdnHost: fqdnHost,
            expectedIP: ipv4Addr.s_addr,
            ifIndex: ifIndex,
            attemptToken: attemptToken
        )

        if verified {
            setStatus(available: true, status: "固定地址已就绪")
            return true
        } else {
            setStatus(available: false, status: "固定地址不可用，已切换 IPv4")
            return false
        }
    }

    public func stop() {
        dnssdQueue.async { [weak self] in
            self?.teardownLockedOnQueue()
        }
    }

    public func dispose() {
        stateLock.lock()
        if _disposed {
            stateLock.unlock()
            return
        }
        _disposed = true
        stateLock.unlock()
        stop()
    }

    private func stopAsync() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            dnssdQueue.async { [weak self] in
                self?.teardownLockedOnQueue()
                cont.resume()
            }
        }
    }

    private func verifyResolution(
        fqdnHost: String,
        expectedIP: in_addr_t,
        ifIndex: UInt32,
        attemptToken: UUID
    ) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            dnssdQueue.async { [weak self] in
                guard let self, let conn = self.sharedConnection else {
                    cont.resume(returning: false)
                    return
                }
                self.stateLock.lock()
                let validAttempt = (self.activeAttemptToken == attemptToken && !self._disposed)
                self.stateLock.unlock()
                guard validAttempt else {
                    cont.resume(returning: false)
                    return
                }

                self.probeContinuation = cont

                let ctx = Unmanaged.passUnretained(self).toOpaque()
                var qRef: DNSServiceRef? = conn
                let err = DNSServiceQueryRecord(
                    &qRef,
                    DNSServiceFlags(kDNSServiceFlagsShareConnection),
                    ifIndex,
                    fqdnHost,
                    UInt16(kDNSServiceType_A),
                    UInt16(kDNSServiceClass_IN),
                    { _, flags, _, errorCode, _, rrtype, _, rdlen, rdata, _, ctx in
                        guard let ctx else { return }
                        let owner = Unmanaged<StableAddressPublisher>.fromOpaque(ctx).takeUnretainedValue()
                        guard errorCode == kDNSServiceErr_NoError,
                              (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0,
                              rrtype == UInt16(kDNSServiceType_A),
                              rdlen == 4,
                              let rdata else {
                            return
                        }
                        var resolved = in_addr_t(0)
                        memcpy(&resolved, rdata, 4)
                        if resolved == owner.expectedProbeIP {
                            owner.finishProbe(result: true)
                        }
                    },
                    ctx
                )

                self.expectedProbeIP = expectedIP
                if err == kDNSServiceErr_NoError {
                    self.queryRef = qRef
                } else {
                    self.finishProbe(result: false)
                    return
                }

                self.dnssdQueue.asyncAfter(deadline: .now() + .milliseconds(Self.probeBudgetMs)) { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    let sameAttempt = (self.activeAttemptToken == attemptToken)
                    self.stateLock.unlock()
                    if sameAttempt {
                        self.finishProbe(result: false)
                    }
                }
            }
        }
    }

    private var expectedProbeIP: in_addr_t = 0

    private func finishProbe(result: Bool) {
        if let qRef = queryRef {
            queryRef = nil
            DNSServiceRefDeallocate(qRef)
        }
        if let cont = probeContinuation {
            probeContinuation = nil
            cont.resume(returning: result)
        }
    }

    private func teardownLockedOnQueue() {
        finishProbe(result: false)
        if let svc = serviceRef {
            serviceRef = nil
            DNSServiceRefDeallocate(svc)
        }
        if let conn = sharedConnection {
            addressRecordRef = nil
            sharedConnection = nil
            DNSServiceRefDeallocate(conn)
        }
    }

    private func setStatus(available: Bool, status: String) {
        stateLock.lock()
        _isAvailable = available
        _status = status
        stateLock.unlock()
    }

    // MARK: - TXT Record Encoding

    static func buildTxtRecordData(roomName: String?) -> Data {
        guard let roomName else { return Data([0]) }
        let trimmed = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data([0]) }

        let entry: String
        if isPrintableAscii(trimmed) {
            let truncated = trimmed.count <= 240 ? trimmed : String(trimmed.prefix(240))
            entry = "name=\(truncated)"
        } else {
            let b64 = encodeUtf8Base64(trimmed, maxUtf8Bytes: 180)
            guard !b64.isEmpty else { return Data([0]) }
            entry = "name_b64=\(b64)"
        }

        let utf8 = Array(entry.utf8)
        guard utf8.count <= 255 else { return Data([0]) }
        var data = Data(capacity: 1 + utf8.count)
        data.append(UInt8(utf8.count))
        data.append(contentsOf: utf8)
        return data
    }

    private static func isPrintableAscii(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    private static func encodeUtf8Base64(_ value: String, maxUtf8Bytes: Int) -> String {
        let utf8 = Array(value.utf8)
        if utf8.count <= maxUtf8Bytes {
            return Data(utf8).base64EncodedString()
        }
        var cut = maxUtf8Bytes
        while cut > 0 && (utf8[cut] & 0xC0) == 0x80 {
            cut -= 1
        }
        return cut > 0 ? Data(utf8.prefix(cut)).base64EncodedString() : ""
    }
}
