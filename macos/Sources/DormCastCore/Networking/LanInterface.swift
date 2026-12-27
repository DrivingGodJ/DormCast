import Darwin
import Foundation
import SystemConfiguration

/// Discovers active private RFC 1918 IPv4 LAN interfaces on macOS.
public enum LanInterface {
    public static func isPrivate(_ ip: String) -> Bool {
        LanInterfaceInfo.isPrivateIPv4(ip)
    }

    public static func isLocalIPv4(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = trimmed.hasPrefix("::ffff:") ? String(trimmed.dropFirst(7)) : trimmed
        if normalized == "127.0.0.1" { return true }

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return false
        }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let addrPtr = ifa.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  let ip = ipv4String(from: addrPtr) else {
                continue
            }
            if ip == normalized {
                return true
            }
        }
        return false
    }

    public static func discover() -> [LanInterfaceInfo] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        let gatewayInterfaces = discoverInterfacesWithIPv4Gateway()
        var results: [LanInterfaceInfo] = []
        var seenIds = Set<String>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }

            let flags = Int32(ifa.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0
            guard isUp && !isLoopback else { continue }

            guard let addrPtr = ifa.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  let maskPtr = ifa.pointee.ifa_netmask,
                  maskPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: ifa.pointee.ifa_name)
            guard !isVirtualTunnelName(name) else { continue }

            let ipString = ipv4String(from: addrPtr)
            let maskString = ipv4String(from: maskPtr)
            guard let ipString, let maskString,
                  LanInterfaceInfo.isPrivateIPv4(ipString),
                  maskString != "0.0.0.0" else {
                continue
            }

            let id = "\(name)-\(ipString)"
            guard seenIds.insert(id).inserted else { continue }

            let isPhysical = !isPointToPoint && name.hasPrefix("en")
            let hasGateway = gatewayInterfaces.contains(name)

            results.append(
                LanInterfaceInfo(
                    id: name,
                    name: friendlyInterfaceName(bsdName: name),
                    address: ipString,
                    mask: maskString,
                    hasGateway: hasGateway,
                    isPhysical: isPhysical
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.hasGateway != rhs.hasGateway { return lhs.hasGateway && !rhs.hasGateway }
            if lhs.isPhysical != rhs.isPhysical { return lhs.isPhysical && !rhs.isPhysical }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.address < rhs.address
        }
    }

    public static func isAvailable(_ nic: LanInterfaceInfo) -> Bool {
        discover().contains { $0.id == nic.id && $0.address == nic.address }
    }

    /// Returns whether `nic` supports IPv4 multicast and currently owns `nic.address`.
    public static func supportsMulticast(_ nic: LanInterfaceInfo) -> Bool {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return false
        }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let name = String(cString: ifa.pointee.ifa_name)
            guard name == nic.id,
                  let addrPtr = ifa.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let flags = Int32(ifa.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let hasMulticast = (flags & IFF_MULTICAST) != 0
            if isUp && hasMulticast, ipv4String(from: addrPtr) == nic.address {
                return true
            }
        }
        return false
    }

    // macOS calls many unrelated VPNs utun*. Match the Tailscale IPv6 prefix
    // on the same interface before using an otherwise ambiguous CGNAT address.
    public static func discoverTailnet() -> LanInterfaceInfo? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return nil }
        defer { freeifaddrs(head) }

        var candidates: [(name: String, ip: String)] = []
        var tailscaleInterfaces = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let flags = Int32(item.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let addr = item.pointee.ifa_addr else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("utun") || name.hasPrefix("tailscale") else { continue }
            if addr.pointee.sa_family == UInt8(AF_INET),
               let ip = ipv4String(from: addr), isTailnetIPv4(ip) {
                candidates.append((name, ip))
            } else if addr.pointee.sa_family == UInt8(AF_INET6) {
                let address = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                if withUnsafeBytes(of: address, { $0.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) }) {
                    tailscaleInterfaces.insert(name)
                }
            }
        }
        let matches = candidates.filter { isTailscaleDevice(name: $0.name, hasTailnetIPv6: tailscaleInterfaces.contains($0.name)) }
        guard matches.count == 1, let match = matches.first else { return nil }
        return LanInterfaceInfo(id: match.name, name: "Tailscale", address: match.ip, mask: "255.192.0.0",
                                hasGateway: false, isPhysical: false)
    }

    static func isTailscaleDevice(name: String, hasTailnetIPv6: Bool) -> Bool {
        name.hasPrefix("tailscale") || (name.hasPrefix("utun") && hasTailnetIPv6)
    }

    public static func isTailnetIPv4(_ address: String) -> Bool {
        guard let octets = LanInterfaceInfo.parseIPv4Octets(address) else { return false }
        return octets.0 == 100 && (64...127).contains(octets.1)
    }

    // MARK: - Helpers

    private static func ipv4String(from sa: UnsafeMutablePointer<sockaddr>) -> String? {
        var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buf)
    }

    private static func isVirtualTunnelName(_ name: String) -> Bool {
        let prefixes = ["lo", "utun", "awdl", "llw", "gif", "stf", "anpi", "ap", "p2p"]
        return prefixes.contains { name.hasPrefix($0) }
    }

    private static func discoverInterfacesWithIPv4Gateway() -> Set<String> {
        var result = Set<String>()
        guard let store = SCDynamicStoreCreate(nil, "com.dormcast.lan" as CFString, nil, nil) else {
            return result
        }
        if let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
           let primaryIf = global["PrimaryInterface"] as? String,
           let router = global["Router"] as? String,
           !router.isEmpty {
            result.insert(primaryIf)
        }
        if let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Interface/.*/IPv4" as CFString) as? [String] {
            for key in keys {
                if let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                   let router = dict["Router"] as? String,
                   !router.isEmpty {
                    let parts = key.split(separator: "/")
                    if parts.count >= 4 {
                        result.insert(String(parts[3]))
                    }
                }
            }
        }
        return result
    }

    private static func friendlyInterfaceName(bsdName: String) -> String {
        if let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in interfaces {
                if let dev = SCNetworkInterfaceGetBSDName(iface) as String?, dev == bsdName,
                   let localized = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                    return "\(localized) (\(bsdName))"
                }
            }
        }
        return bsdName
    }
}

public extension LanInterfaceInfo {
    func isAvailable() -> Bool {
        LanInterface.isAvailable(self)
    }
}
