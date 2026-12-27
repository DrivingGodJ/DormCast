import Darwin
import dnssd
import Foundation

/// Discovers DormCast hosts on the local subnet via Bonjour / mDNS (`_http._tcp.local.`).
public final class LanHostDiscovery: LanHostDiscoveryProtocol, @unchecked Sendable {
    private let stateLock = NSLock()
    private let dnssdQueue = DispatchQueue(label: "com.dormcast.mdns.discovery", qos: .utility)

    private let tunnel = TailnetDiscovery()
    private var vpn: [String: (host: DiscoveredLanHost, seen: TimeInterval)] = [:]
    private var lastLan: [String: TimeInterval] = [:]
    private var nextBrowse: TimeInterval = 0
    private var watching = false
    private var _hosts: [String: DiscoveredLanHost] = [:]
    private var _onChanged: (@Sendable ([DiscoveredLanHost]) -> Void)?
    private var _started = false

    private var sharedConnection: DNSServiceRef?
    private var browseRef: DNSServiceRef?
    private var activeResolves: [String: DNSServiceRef] = [:]
    private var activeAddrQueries: [String: DNSServiceRef] = [:]

    private struct ResolvedService {
        var serviceName: String
        var hostName: String
        var port: Int
        var displayName: String?
        var interfaceIndex: UInt32
    }

    private var resolvedServices: [String: ResolvedService] = [:]
    private var resolvedAddresses: [String: String] = [:]

    public var hosts: [DiscoveredLanHost] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return Self.merge(lan: Array(_hosts.values), vpn: vpn.values.map(\.host))
    }

    static func merge(lan: [DiscoveredLanHost], vpn: [DiscoveredLanHost]) -> [DiscoveredLanHost] {
        var seen = Set<String>()
        return (lan + vpn).filter { seen.insert($0.serviceName.lowercased()).inserted }
            .sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }
    }

    public var onChanged: (@Sendable ([DiscoveredLanHost]) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onChanged
        }
        set {
            stateLock.lock()
            _onChanged = newValue
            stateLock.unlock()
        }
    }

    public init() {}

    deinit {
        // Explicit stop normally removes these references first.
        stopOnQueue()
    }

    public func start() {
        dnssdQueue.async {
            guard !self.watching else { return }
            self.watching = true
            self.tunnel.listen { [weak self] rooms in
                self?.dnssdQueue.async { [weak self] in self?.tick(rooms) }
            }
            self.tick([])
        }
    }

    // Bonjour provides continuous change events. Periodic re-browse also
    // recovers a dropped browse or interface change without blanking the list.
    private func tick(_ rooms: [DiscoveredLanHost]) {
        guard watching else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let before = hosts
        stateLock.lock()
        for host in rooms { vpn[host.serviceName] = (host, now) }
        vpn = vpn.filter { now - $0.value.seen <= 11 }
        lastLan = lastLan.filter { now - $0.value <= 32 }
        _hosts = _hosts.filter { lastLan[$0.key] != nil }
        stateLock.unlock()
        if before != hosts { notifyChanged() }
        if now >= nextBrowse {
            nextBrowse = now + 14
            stopOnQueue()
            resolvedServices.removeAll()
            resolvedAddresses.removeAll()
            startOnQueue()
        }
    }

    public func refresh() {
        dnssdQueue.async {
            self.nextBrowse = 0
            self.tick([])
        }
    }

    public func stop() {
        // Retain the owner until the unretained Bonjour callbacks are removed.
        dnssdQueue.async {
            self.watching = false
            self.tunnel.stop()
            self.stopOnQueue()
            self.stateLock.lock()
            self._hosts.removeAll()
            self.vpn.removeAll()
            self.stateLock.unlock()
            self.lastLan.removeAll()
            self.nextBrowse = 0
        }
    }

    // MARK: - Queue-confined Bonjour Operations

    private func startOnQueue() {
        stateLock.lock()
        let shouldStart = !_started
        if shouldStart { _started = true }
        stateLock.unlock()
        guard shouldStart else { return }

        var conn: DNSServiceRef?
        guard DNSServiceCreateConnection(&conn) == kDNSServiceErr_NoError, let conn else {
            stateLock.lock()
            _started = false
            stateLock.unlock()
            return
        }
        guard DNSServiceSetDispatchQueue(conn, dnssdQueue) == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(conn)
            stateLock.lock()
            _started = false
            stateLock.unlock()
            return
        }

        sharedConnection = conn
        var bRef: DNSServiceRef? = conn
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceBrowse(
            &bRef,
            DNSServiceFlags(kDNSServiceFlagsShareConnection),
            0,
            "_http._tcp",
            "local.",
            { _, flags, interfaceIndex, errorCode, serviceName, regtype, replyDomain, ctx in
                guard let ctx, errorCode == kDNSServiceErr_NoError,
                      let serviceName, let regtype, let replyDomain else { return }
                let owner = Unmanaged<LanHostDiscovery>.fromOpaque(ctx).takeUnretainedValue()
                let name = String(cString: serviceName)
                let type = String(cString: regtype)
                let domain = String(cString: replyDomain)
                let isAdd = (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0
                owner.handleBrowseEvent(
                    isAdd: isAdd,
                    interfaceIndex: interfaceIndex,
                    serviceName: name,
                    regtype: type,
                    domain: domain
                )
            },
            ctx
        )

        if err == kDNSServiceErr_NoError, let bRef {
            browseRef = bRef
        } else {
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        for (_, ref) in activeAddrQueries {
            DNSServiceRefDeallocate(ref)
        }
        activeAddrQueries.removeAll()

        for (_, ref) in activeResolves {
            DNSServiceRefDeallocate(ref)
        }
        activeResolves.removeAll()

        if let bRef = browseRef {
            browseRef = nil
            DNSServiceRefDeallocate(bRef)
        }
        if let conn = sharedConnection {
            sharedConnection = nil
            DNSServiceRefDeallocate(conn)
        }
        stateLock.lock()
        _started = false
        stateLock.unlock()
    }

    private func handleBrowseEvent(
        isAdd: Bool,
        interfaceIndex: UInt32,
        serviceName: String,
        regtype: String,
        domain: String
    ) {
        let instance = serviceName.split(separator: ".").first.map(String.init) ?? serviceName
        guard instance.lowercased().hasPrefix("dormcast-") else { return }

        let key = instance.lowercased()
        if !isAdd {
            if let ref = activeResolves.removeValue(forKey: key) {
                DNSServiceRefDeallocate(ref)
            }
            resolvedServices.removeValue(forKey: key)
            stateLock.lock()
            let removed = _hosts.removeValue(forKey: key) != nil
            stateLock.unlock()
            if removed {
                notifyChanged()
            }
            return
        }

        guard let conn = sharedConnection else { return }
        if let existing = activeResolves.removeValue(forKey: key) {
            DNSServiceRefDeallocate(existing)
        }

        var rRef: DNSServiceRef? = conn
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceResolve(
            &rRef,
            DNSServiceFlags(kDNSServiceFlagsShareConnection),
            interfaceIndex,
            serviceName,
            regtype,
            domain,
            { _, _, interfaceIndex, errorCode, fullname, hosttarget, portBigEndian, txtLen, txtRecord, ctx in
                guard let ctx, errorCode == kDNSServiceErr_NoError, let fullname, let hosttarget else { return }
                let owner = Unmanaged<LanHostDiscovery>.fromOpaque(ctx).takeUnretainedValue()
                let fullStr = String(cString: fullname)
                let instanceName = fullStr.split(separator: ".").first.map(String.init) ?? fullStr
                let targetHost = String(cString: hosttarget).trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let port = Int(UInt16(bigEndian: portBigEndian))
                let txtData = txtRecord.map { Data(bytes: $0, count: Int(txtLen)) } ?? Data()
                let displayName = LanHostDiscovery.parseDisplayName(fromTxtData: txtData)
                owner.handleResolveResult(
                    instanceName: instanceName,
                    interfaceIndex: interfaceIndex,
                    targetHost: targetHost,
                    port: port,
                    displayName: displayName
                )
            },
            ctx
        )

        if err == kDNSServiceErr_NoError, let rRef {
            activeResolves[key] = rRef
        }
    }

    private func handleResolveResult(
        instanceName: String,
        interfaceIndex: UInt32,
        targetHost: String,
        port: Int,
        displayName: String?
    ) {
        let key = instanceName.lowercased()
        if let ref = activeResolves.removeValue(forKey: key) {
            DNSServiceRefDeallocate(ref)
        }
        resolvedServices[key] = ResolvedService(
            serviceName: instanceName,
            hostName: targetHost,
            port: port,
            displayName: displayName,
            interfaceIndex: interfaceIndex
        )
        _ = tryMaterialize(instanceKey: key)

        resolveIPv4Address(for: targetHost, interfaceIndex: interfaceIndex)
    }

    private func resolveIPv4Address(for targetHost: String, interfaceIndex: UInt32) {
        guard let conn = sharedConnection else { return }
        let hostKey = targetHost.lowercased()
        if let existing = activeAddrQueries.removeValue(forKey: hostKey) {
            DNSServiceRefDeallocate(existing)
        }

        var gRef: DNSServiceRef? = conn
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceGetAddrInfo(
            &gRef,
            DNSServiceFlags(kDNSServiceFlagsShareConnection),
            interfaceIndex,
            DNSServiceProtocol(kDNSServiceProtocol_IPv4),
            targetHost + ".",
            { _, flags, _, errorCode, hostname, address, _, ctx in
                guard let ctx, errorCode == kDNSServiceErr_NoError,
                      let hostname, let address else { return }
                let owner = Unmanaged<LanHostDiscovery>.fromOpaque(ctx).takeUnretainedValue()
                let host = String(cString: hostname).trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let isAdd = (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0
                guard address.pointee.sa_family == UInt8(AF_INET) else { return }
                var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return }
                let ip = String(cString: buf)
                owner.handleAddressResult(host: host, ip: ip, isAdd: isAdd)
            },
            ctx
        )

        if err == kDNSServiceErr_NoError, let gRef {
            activeAddrQueries[hostKey] = gRef
        }
    }

    private func handleAddressResult(host: String, ip: String, isAdd: Bool) {
        let hostKey = host.lowercased()
        if !isAdd {
            resolvedAddresses.removeValue(forKey: hostKey)
            return
        }
        guard LanInterfaceInfo.isPrivateIPv4(ip) else { return }
        resolvedAddresses[hostKey] = ip

        if let qRef = activeAddrQueries.removeValue(forKey: hostKey) {
            DNSServiceRefDeallocate(qRef)
        }

        var changed = false
        for (key, svc) in resolvedServices where svc.hostName.lowercased() == hostKey {
            if tryMaterialize(instanceKey: key) {
                changed = true
            }
        }
        if changed {
            notifyChanged()
        }
    }

    @discardableResult
    private func tryMaterialize(instanceKey: String) -> Bool {
        guard let svc = resolvedServices[instanceKey],
              let ip = resolvedAddresses[svc.hostName.lowercased()] else {
            return false
        }
        let host = DiscoveredLanHost(
            serviceName: svc.serviceName,
            hostName: svc.hostName,
            ipAddress: ip,
            port: svc.port,
            displayName: svc.displayName
        )
        lastLan[instanceKey] = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let unchanged = (_hosts[instanceKey] == host)
        if !unchanged {
            _hosts[instanceKey] = host
        }
        stateLock.unlock()
        if !unchanged {
            notifyChanged()
        }
        return !unchanged
    }

    private func notifyChanged() {
        let current = hosts
        onChanged?(current)
    }

    static func parseDisplayName(fromTxtData data: Data) -> String? {
        var offset = 0
        var fallbackName: String?
        while offset < data.count {
            let len = Int(data[data.startIndex + offset])
            offset += 1
            guard len > 0, offset + len <= data.count else { break }
            let slice = data[data.startIndex + offset ..< data.startIndex + offset + len]
            offset += len
            guard let entry = String(data: slice, encoding: .utf8) else { continue }
            if entry.lowercased().hasPrefix("name_b64=") {
                let b64 = String(entry.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let decoded = Data(base64Encoded: b64),
                   let utf8 = String(data: decoded, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !utf8.isEmpty {
                    return utf8
                }
            } else if entry.lowercased().hasPrefix("name=") {
                let val = String(entry.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    fallbackName = val
                }
            }
        }
        return fallbackName
    }
}
