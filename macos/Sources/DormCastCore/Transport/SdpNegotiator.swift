import Foundation

public enum SdpNegotiationError: LocalizedError, Sendable {
    case invalidOffer(String)
    case missingOpusCodec

    public var errorDescription: String? {
        switch self {
        case .invalidOffer(let reason):
            return reason
        case .missingOpusCodec:
            return "音频协商失败：未找到 Opus 编解码器"
        }
    }
}

public struct ParsedIceCandidate: Sendable {
    public let rawLine: String
    public let foundation: String
    public let component: Int
    public let transport: String
    public let priority: UInt64
    public let address: String
    public let port: UInt16
    public let type: String

    /// Parses a candidate string such as `"candidate:1 1 udp 2122260223 192.168.1.5 54321 typ host ..."`.
    public static func parse(_ raw: String) -> ParsedIceCandidate? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("a=") {
            trimmed = String(trimmed.dropFirst(2))
        }
        if trimmed.hasPrefix("candidate:") {
            trimmed = String(trimmed.dropFirst("candidate:".count))
        }
        let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 8,
              let component = Int(parts[1]),
              let priority = UInt64(parts[3]),
              let port = UInt16(parts[5]),
              parts[6].caseInsensitiveCompare("typ") == .orderedSame else {
            return nil
        }
        return ParsedIceCandidate(
            rawLine: raw,
            foundation: String(parts[0]),
            component: component,
            transport: String(parts[2]).lowercased(),
            priority: priority,
            address: String(parts[4]),
            port: port,
            type: String(parts[7]).lowercased()
        )
    }
}

public struct ParsedSdpOffer: Sendable {
    public let remoteIceUfrag: String
    public let remoteIcePwd: String
    public let remoteFingerprintAlgorithm: String
    public let remoteFingerprint: String
    public let mid: String
    public let opusPayloadType: Int
    public let opusFmtp: String?
    public let inlineCandidates: [String]
}

/// Parses browser WebRTC SDP offers and constructs compliant `a=ice-lite` / `a=setup:passive` /
/// `a=sendonly` / `a=rtcp-mux` Opus 48000/2 SDP answers.
public enum SdpNegotiator {
    public static func parseOffer(_ rawSdp: String) throws -> ParsedSdpOffer {
        let lines = rawSdp
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        let mediaLines = lines.filter { $0.hasPrefix("m=") }
        guard mediaLines.count == 1,
              mediaLines[0].hasPrefix("m=audio "),
              lines.contains(where: { $0 == "a=recvonly" }) else {
            throw SdpNegotiationError.invalidOffer("仅支持单路音频接收会话。")
        }

        var remoteUfrag: String?
        var remotePwd: String?
        var remoteFpAlg: String?
        var remoteFp: String?
        var mid = "0"
        var opusPT: Int?
        var fmtpByPT: [Int: String] = [:]
        var inlineCandidates: [String] = []

        // Collect payload types offered on m=audio line to prefer matching order.
        let mParts = mediaLines[0].split(separator: " ")
        let offeredPTs = mParts.dropFirst(3).compactMap { Int($0) }

        for line in lines {
            if line.hasPrefix("a=ice-ufrag:") {
                remoteUfrag = String(line.dropFirst("a=ice-ufrag:".count))
            } else if line.hasPrefix("a=ice-pwd:") {
                remotePwd = String(line.dropFirst("a=ice-pwd:".count))
            } else if line.hasPrefix("a=fingerprint:") {
                let fpValue = String(line.dropFirst("a=fingerprint:".count))
                let parts = fpValue.split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    remoteFpAlg = String(parts[0]).lowercased()
                    remoteFp = String(parts[1]).uppercased()
                }
            } else if line.hasPrefix("a=mid:") {
                mid = String(line.dropFirst("a=mid:".count))
            } else if line.hasPrefix("a=rtpmap:") {
                let body = String(line.dropFirst("a=rtpmap:".count))
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2,
                   let pt = Int(parts[0]),
                   parts[1].lowercased().hasPrefix("opus/48000") {
                    if opusPT == nil || offeredPTs.firstIndex(of: pt).map({ $0 < (offeredPTs.firstIndex(of: opusPT!) ?? Int.max) }) == true {
                        opusPT = pt
                    }
                }
            } else if line.hasPrefix("a=fmtp:") {
                let body = String(line.dropFirst("a=fmtp:".count))
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, let pt = Int(parts[0]) {
                    fmtpByPT[pt] = String(parts[1])
                }
            } else if line.hasPrefix("a=candidate:") {
                inlineCandidates.append(String(line.dropFirst(2)))
            }
        }

        guard let ufrag = remoteUfrag, !ufrag.isEmpty,
              let pwd = remotePwd, !pwd.isEmpty else {
            throw SdpNegotiationError.invalidOffer("音频协商失败：缺少 ICE 凭据")
        }
        guard let fpAlg = remoteFpAlg, let fp = remoteFp, !fp.isEmpty else {
            throw SdpNegotiationError.invalidOffer("音频协商失败：缺少 DTLS 指纹")
        }
        guard let pt = opusPT else {
            throw SdpNegotiationError.missingOpusCodec
        }

        return ParsedSdpOffer(
            remoteIceUfrag: ufrag,
            remoteIcePwd: pwd,
            remoteFingerprintAlgorithm: fpAlg,
            remoteFingerprint: fp,
            mid: mid,
            opusPayloadType: pt,
            opusFmtp: fmtpByPT[pt],
            inlineCandidates: inlineCandidates
        )
    }

    public static func buildAnswer(
        offer: ParsedSdpOffer,
        localAddress: String,
        localPort: UInt16,
        localIceUfrag: String,
        localIcePwd: String,
        localFingerprintSha256: String,
        ssrc: UInt32,
        frameMs: Int,
        bitrateBps: Int = BroadcastOptions.defaultBitrateBps
    ) -> String {
        let sessionId = UInt64.random(in: 1_000_000...9_999_999_999)
        let pt = offer.opusPayloadType
        let fmtp = "minptime=\(frameMs);stereo=1;sprop-stereo=1;useinbandfec=1;maxaveragebitrate=\(bitrateBps)"

        let lines = [
            "v=0",
            "o=- \(sessionId) 2 IN IP4 \(localAddress)",
            "s=-",
            "t=0 0",
            "a=ice-lite",
            "a=group:BUNDLE \(offer.mid)",
            "a=msid-semantic: WMS dormcast",
            "m=audio \(localPort) UDP/TLS/RTP/SAVPF \(pt)",
            "c=IN IP4 \(localAddress)",
            "a=rtcp:\(localPort) IN IP4 \(localAddress)",
            "a=ice-ufrag:\(localIceUfrag)",
            "a=ice-pwd:\(localIcePwd)",
            "a=fingerprint:sha-256 \(localFingerprintSha256)",
            "a=setup:passive",
            "a=mid:\(offer.mid)",
            "a=sendonly",
            "a=rtcp-mux",
            "a=rtpmap:\(pt) opus/48000/2",
            "a=fmtp:\(pt) \(fmtp)",
            "a=ssrc:\(ssrc) cname:dormcast",
            "a=ssrc:\(ssrc) msid:dormcast dormcast-audio",
            "a=msid:dormcast dormcast-audio",
            "a=candidate:1 1 udp 2122260223 \(localAddress) \(localPort) typ host",
            "a=end-of-candidates"
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
