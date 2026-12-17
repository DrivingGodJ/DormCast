import CommonCrypto
import Foundation

/// Parsed RFC 5389 STUN Binding Request attributes used for ICE-lite connectivity checks.
public struct StunBindingRequest: Sendable {
    public let transactionID: Data
    public let username: String?
    public let priority: UInt32?
    public let useCandidate: Bool
    public let hasMessageIntegrity: Bool
    public let messageIntegrityValid: Bool
    public let fingerprintValid: Bool
}

/// Minimal RFC 5389 / RFC 8445 ICE-lite STUN handler supporting Binding Request validation
/// and Binding Success Response generation with XOR-MAPPED-ADDRESS, MESSAGE-INTEGRITY, and FINGERPRINT.
public enum StunServer {
    public static let magicCookie: UInt32 = 0x2112_A442
    private static let bindingRequestType: UInt16 = 0x0001
    private static let bindingSuccessResponseType: UInt16 = 0x0101

    private static let attrXorMappedAddress: UInt16 = 0x0020
    private static let attrUsername: UInt16 = 0x0006
    private static let attrMessageIntegrity: UInt16 = 0x0008
    private static let attrPriority: UInt16 = 0x0024
    private static let attrUseCandidate: UInt16 = 0x0025
    private static let attrFingerprint: UInt16 = 0x8028
    private static let fingerprintXor: UInt32 = 0x5354_554E

    /// Returns `true` if the datagram has a valid RFC 5389 STUN header with the magic cookie.
    public static func isStunPacket(_ data: Data) -> Bool {
        guard data.count >= 20 else { return false }
        let b0 = data[data.startIndex]
        guard (b0 & 0xC0) == 0 else { return false }
        let cookie = readUInt32(data, at: 4)
        return cookie == magicCookie
    }

    /// Parses and validates an incoming STUN Binding Request.
    /// Returns `nil` if the packet is malformed or not a Binding Request.
    public static func parseBindingRequest(_ data: Data, localIcePwd: String?) -> StunBindingRequest? {
        guard isStunPacket(data) else { return nil }
        let msgType = readUInt16(data, at: 0)
        guard msgType == bindingRequestType else { return nil }
        let declaredLength = Int(readUInt16(data, at: 2))
        guard declaredLength >= 0, declaredLength % 4 == 0, 20 + declaredLength <= data.count else {
            return nil
        }

        let txID = Data(data[data.startIndex + 8 ..< data.startIndex + 20])
        var username: String?
        var priority: UInt32?
        var useCandidate = false
        var hasMessageIntegrity = false
        var messageIntegrityValid = false
        var fingerprintValid = true

        var offset = 20
        let end = 20 + declaredLength
        while offset + 4 <= end {
            let attrType = readUInt16(data, at: offset)
            let attrLen = Int(readUInt16(data, at: offset + 2))
            let valueStart = offset + 4
            let valueEnd = valueStart + attrLen
            guard valueEnd <= end else { return nil }

            switch attrType {
            case attrUsername:
                username = String(data: data[data.startIndex + valueStart ..< data.startIndex + valueEnd], encoding: .utf8)
            case attrPriority:
                if attrLen == 4 {
                    priority = readUInt32(data, at: valueStart)
                }
            case attrUseCandidate:
                useCandidate = true
            case attrMessageIntegrity:
                guard attrLen == 20 else { return nil }
                hasMessageIntegrity = true
                if let pwd = localIcePwd {
                    // RFC 5389 §15.4: length in header covers up to the end of MESSAGE-INTEGRITY.
                    let adjustedLength = UInt16((offset + 24) - 20)
                    var prefix = Data(data[data.startIndex ..< data.startIndex + offset])
                    writeUInt16(adjustedLength, into: &prefix, at: 2)
                    let computed = hmacSHA1(key: Data(pwd.utf8), message: prefix)
                    let received = Data(data[data.startIndex + valueStart ..< data.startIndex + valueEnd])
                    messageIntegrityValid = constantTimeEqual(computed, received)
                }
            case attrFingerprint:
                guard attrLen == 4 else { return nil }
                // RFC 5389 §15.5: length in header covers up to the end of FINGERPRINT.
                let adjustedLength = UInt16((offset + 8) - 20)
                var prefix = Data(data[data.startIndex ..< data.startIndex + offset])
                writeUInt16(adjustedLength, into: &prefix, at: 2)
                let computed = crc32(prefix) ^ fingerprintXor
                let received = readUInt32(data, at: valueStart)
                fingerprintValid = (computed == received)
            default:
                break
            }

            let paddedLen = (attrLen + 3) & ~3
            offset = valueStart + paddedLen
        }

        return StunBindingRequest(
            transactionID: txID,
            username: username,
            priority: priority,
            useCandidate: useCandidate,
            hasMessageIntegrity: hasMessageIntegrity,
            messageIntegrityValid: messageIntegrityValid,
            fingerprintValid: fingerprintValid
        )
    }

    /// Builds an RFC 5389 STUN Binding Success Response for an IPv4 mapped client endpoint.
    public static func buildBindingSuccessResponse(
        transactionID: Data,
        remoteIPv4HostOrder: UInt32,
        remotePort: UInt16,
        localIcePwd: String
    ) -> Data {
        var packet = Data(capacity: 64)
        // Header (20 bytes): type, length (patched below), magic cookie, 12-byte txID
        appendUInt16(bindingSuccessResponseType, to: &packet)
        appendUInt16(0, to: &packet)
        appendUInt32(magicCookie, to: &packet)
        packet.append(transactionID.prefix(12))
        if transactionID.count < 12 {
            packet.append(Data(repeating: 0, count: 12 - transactionID.count))
        }

        // XOR-MAPPED-ADDRESS (12 bytes total: 4 hdr + 8 value)
        appendUInt16(attrXorMappedAddress, to: &packet)
        appendUInt16(8, to: &packet)
        packet.append(0x00)
        packet.append(0x01) // IPv4
        let xPort = remotePort ^ UInt16((magicCookie >> 16) & 0xFFFF)
        let xAddr = remoteIPv4HostOrder ^ magicCookie
        appendUInt16(xPort, to: &packet)
        appendUInt32(xAddr, to: &packet)

        // MESSAGE-INTEGRITY (24 bytes total: 4 hdr + 20 HMAC-SHA1)
        let miLength = UInt16((packet.count - 20) + 24)
        writeUInt16(miLength, into: &packet, at: 2)
        let hmac = hmacSHA1(key: Data(localIcePwd.utf8), message: packet)
        appendUInt16(attrMessageIntegrity, to: &packet)
        appendUInt16(20, to: &packet)
        packet.append(hmac)

        // FINGERPRINT (8 bytes total: 4 hdr + 4 CRC-32 ^ 0x5354554e)
        let fpLength = UInt16((packet.count - 20) + 8)
        writeUInt16(fpLength, into: &packet, at: 2)
        let fp = crc32(packet) ^ fingerprintXor
        appendUInt16(attrFingerprint, to: &packet)
        appendUInt16(4, to: &packet)
        appendUInt32(fp, to: &packet)

        return packet
    }

    // MARK: - Helpers

    private static func hmacSHA1(key: Data, message: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        key.withUnsafeBytes { keyPtr in
            message.withUnsafeBytes { msgPtr in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA1),
                    keyPtr.baseAddress,
                    key.count,
                    msgPtr.baseAddress,
                    message.count,
                    &digest
                )
            }
        }
        return Data(digest)
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var c = UInt32(index)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= (x ^ y)
        }
        return diff == 0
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

    private static func writeUInt16(_ value: UInt16, into data: inout Data, at offset: Int) {
        let base = data.startIndex + offset
        data[base] = UInt8((value >> 8) & 0xFF)
        data[base + 1] = UInt8(value & 0xFF)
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
