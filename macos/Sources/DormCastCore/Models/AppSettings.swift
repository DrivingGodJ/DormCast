import CryptoKit
import Foundation
import Security

public struct SavedReceiverRoom: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var joinUrl: String
    public var host: String
    public var port: Int
    public var token: String
    public var lastUsedAt: Int64

    public init(
        id: String,
        name: String,
        joinUrl: String,
        host: String,
        port: Int,
        token: String,
        lastUsedAt: Int64
    ) {
        self.id = id
        self.name = name
        self.joinUrl = joinUrl
        self.host = host
        self.port = port
        self.token = token
        self.lastUsedAt = lastUsedAt
    }

    public static func direct(name: String, host: String, port: Int) -> SavedReceiverRoom {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return SavedReceiverRoom(
            id: "\(host):\(port)".lowercased(),
            name: trimmed.isEmpty ? host : trimmed,
            joinUrl: "http://\(host):\(port)",
            host: host,
            port: port,
            token: "",
            lastUsedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    public static func parseJoinUrl(_ raw: String?) -> SavedReceiverRoom? {
        guard let raw else { return nil }
        var input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }

        if !input.contains("://") {
            let barePattern = #"^[a-zA-Z0-9._-]+:[0-9]{1,5}(?:/.*)?$"#
            guard input.range(of: barePattern, options: .regularExpression) != nil else {
                return nil
            }
            input = "http://" + input
        }

        guard let components = URLComponents(string: input),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host, !host.isEmpty else {
            return nil
        }

        let port = components.port ?? (scheme == "https" ? 443 : 80)
        guard (1024...65535).contains(port) || port == 80 else {
            return nil
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            return direct(name: host, host: host, port: port)
        }

        var foundToken: String?
        for part in fragment.split(separator: "&", omittingEmptySubsequences: true) {
            if let eq = part.firstIndex(of: "="), part[..<eq] == "join" {
                foundToken = String(part[part.index(after: eq)...])
                break
            }
        }
        guard let token = foundToken,
              token.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil else {
            return nil
        }

        let normalizedToken = token.lowercased()
        let cleanUrl = "\(scheme)://\(host):\(port)/#join=\(normalizedToken)"
        return SavedReceiverRoom(
            id: "\(host):\(port)".lowercased(),
            name: host,
            joinUrl: cleanUrl,
            host: host,
            port: port,
            token: normalizedToken,
            lastUsedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }
}

public struct DiscoveredLanHost: Equatable, Identifiable, Sendable {
    public var id: String { serviceName }
    public var serviceName: String
    public var hostName: String
    public var ipAddress: String
    public var port: Int
    public var displayName: String?

    public var authority: String { "\(hostName):\(port)" }
    public var ipAuthority: String { "\(ipAddress):\(port)" }
    public var friendlyName: String {
        guard let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return serviceName
        }
        return displayName
    }

    public init(
        serviceName: String,
        hostName: String,
        ipAddress: String,
        port: Int,
        displayName: String? = nil
    ) {
        self.serviceName = serviceName
        self.hostName = hostName
        self.ipAddress = ipAddress
        self.port = port
        self.displayName = displayName
    }
}

public enum CaptureEndpointFlow: String, Codable, Sendable {
    case renderLoopback
    case captureInput
    case processTap
}

public struct AudioDeviceChoice: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var flow: CaptureEndpointFlow

    public init(id: String, name: String, flow: CaptureEndpointFlow = .renderLoopback) {
        self.id = id
        self.name = name
        self.flow = flow
    }

    public var isProcessTap: Bool {
        flow == .processTap
    }

    public var isCaptureInput: Bool {
        flow == .captureInput
    }

    public var isVirtual: Bool {
        let lower = name.lowercased()
        return flow == .renderLoopback && (lower.contains("cable") || lower.contains("voicemeeter") || lower.contains("blackhole"))
    }

    public var displayTitle: String {
        switch flow {
        case .processTap:
            return "[系统音频] \(name)"
        case .captureInput:
            return "[输入] \(name)"
        case .renderLoopback:
            return isVirtual ? "[虚拟声卡] \(name)" : name
        }
    }
}

public struct SpeakerVolumeState: Codable, Equatable, Sendable {
    public var deviceId: String
    public var name: String
    public var level: Float
    public var muted: Bool
    public var isSoftwareControlled: Bool

    public init(
        deviceId: String,
        name: String,
        level: Float,
        muted: Bool,
        isSoftwareControlled: Bool = false
    ) {
        self.deviceId = deviceId
        self.name = name
        self.level = level
        self.muted = muted
        self.isSoftwareControlled = isSoftwareControlled
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId
        case name
        case level
        case muted
        case isSoftwareControlled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try container.decode(String.self, forKey: .deviceId)
        name = try container.decode(String.self, forKey: .name)
        level = try container.decode(Float.self, forKey: .level)
        muted = try container.decode(Bool.self, forKey: .muted)
        isSoftwareControlled = (try? container.decodeIfPresent(Bool.self, forKey: .isSoftwareControlled)) ?? false
    }
}

public struct LanInterfaceInfo: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var mask: String
    public var hasGateway: Bool
    public var isPhysical: Bool

    public var displayTitle: String { "\(name)  ·  \(address)" }

    public init(
        id: String,
        name: String,
        address: String,
        mask: String,
        hasGateway: Bool,
        isPhysical: Bool
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.mask = mask
        self.hasGateway = hasGateway
        self.isPhysical = isPhysical
    }

    public static func parseIPv4Octets(_ ip: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var cleaned = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("::ffff:") {
            cleaned = String(cleaned.dropFirst(7))
        }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let b0 = UInt8(parts[0]),
              let b1 = UInt8(parts[1]),
              let b2 = UInt8(parts[2]),
              let b3 = UInt8(parts[3]) else {
            return nil
        }
        return (b0, b1, b2, b3)
    }

    public static func isPrivateIPv4(_ ip: String) -> Bool {
        guard let (b0, b1, _, _) = parseIPv4Octets(ip) else { return false }
        return b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
    }

    public func contains(remoteAddress: String?) -> Bool {
        guard let remoteAddress,
              let remote = Self.parseIPv4Octets(remoteAddress),
              Self.isPrivateIPv4(remoteAddress),
              let local = Self.parseIPv4Octets(address),
              let netmask = Self.parseIPv4Octets(mask) else {
            return false
        }
        return (local.0 & netmask.0) == (remote.0 & netmask.0)
            && (local.1 & netmask.1) == (remote.1 & netmask.1)
            && (local.2 & netmask.2) == (remote.2 & netmask.2)
            && (local.3 & netmask.3) == (remote.3 & netmask.3)
    }
}

public enum UpdateImportance: String, Codable, Equatable, Sendable {
    case normal
    case important
}

public struct ReleaseUpdateInfo: Codable, Equatable, Sendable {
    public var version: String
    public var notes: String
    public var downloadURL: URL
    public var size: Int64
    public var sha256: String
    public var importance: UpdateImportance

    public var isImportant: Bool { importance == .important }

    public init(
        version: String,
        notes: String,
        downloadURL: URL,
        size: Int64,
        sha256: String,
        importance: UpdateImportance = .normal
    ) {
        self.version = version
        self.notes = notes
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
        self.importance = importance
    }
}

public struct ReleaseAssetInfo: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var downloadURL: URL
    public var size: Int64
    public var sha256: String

    public init(name: String, version: String, downloadURL: URL, size: Int64, sha256: String) {
        self.name = name
        self.version = version
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
    }
}

public struct JoinIdentity: Codable, Equatable, Sendable {
    public var hostName: String
    public var token: String
    public var machineFingerprint: String?
    public var tailnetToken: String?

    public init(hostName: String, token: String, machineFingerprint: String? = nil) {
        self.hostName = hostName
        self.token = token
        self.machineFingerprint = machineFingerprint
    }

    public static func isValid(_ value: JoinIdentity?) -> Bool {
        guard let value else { return false }
        let hostMatch = value.hostName.range(of: #"^dormcast-[a-f0-9]{8,24}\.local$"#, options: .regularExpression) != nil
        let tokenMatch = value.token.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil
        return hostMatch && tokenMatch
    }

    public static func resolve(file: JoinIdentity?, backup: JoinIdentity?, machineKey: String) -> JoinIdentity {
        let fingerprintData = SHA256.hash(data: Data(("DormCast machine identity v1:" + machineKey).utf8))
        let fingerprint = fingerprintData.map { String(format: "%02x", $0) }.joined()

        func isOwn(_ candidate: JoinIdentity?) -> Bool {
            guard isValid(candidate), let candidate else { return false }
            return candidate.machineFingerprint == nil || candidate.machineFingerprint == fingerprint
        }

        if var recovered = isOwn(backup) ? backup : (isOwn(file) ? file : nil) {
            recovered.machineFingerprint = fingerprint
            if recovered.tailnetToken == recovered.token ||
                recovered.tailnetToken?.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) == nil {
                recovered.tailnetToken = randomToken()
            }
            return recovered
        }
        var identity = JoinIdentity(hostName: "dormcast-\(fingerprint.prefix(16)).local",
                                    token: randomToken(), machineFingerprint: fingerprint)
        identity.tailnetToken = randomToken()
        return identity
    }

    private static func randomToken() -> String {

        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()
    }
}
