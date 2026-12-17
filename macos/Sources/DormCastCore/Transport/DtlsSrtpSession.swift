import COpenSSL
import CommonCrypto
import Foundation

public enum DtlsSrtpError: LocalizedError, Sendable {
    case openSSLInitializationFailed(String)
    case handshakeFailed(String)
    case fingerprintMismatch(expected: String, actual: String)
    case keyExportFailed

    public var errorDescription: String? {
        switch self {
        case .openSSLInitializationFailed(let detail):
            return "DTLS 初始化失败：\(detail)"
        case .handshakeFailed(let detail):
            return "DTLS 握手失败：\(detail)"
        case .fingerprintMismatch(let expected, let actual):
            return "DTLS 指纹校验失败（预期 \(expected)，实际 \(actual)）"
        case .keyExportFailed:
            return "SRTP 密钥导出失败"
        }
    }
}

/// Self-signed ECDSA P-256 certificate + private key for WebRTC DTLS.
public final class DtlsCertificateIdentity: @unchecked Sendable {
    public static let shared: DtlsCertificateIdentity? = try? DtlsCertificateIdentity()

    let certificate: OpaquePointer // X509 *
    let privateKey: OpaquePointer  // EVP_PKEY *
    public let sha256Fingerprint: String

    public init() throws {
        guard let pctx = EVP_PKEY_CTX_new_id(EVP_PKEY_EC, nil) else {
            throw DtlsSrtpError.openSSLInitializationFailed("EVP_PKEY_CTX_new_id failed")
        }
        defer { EVP_PKEY_CTX_free(pctx) }

        guard EVP_PKEY_keygen_init(pctx) == 1,
              EVP_PKEY_CTX_set_ec_paramgen_curve_nid(pctx, NID_X9_62_prime256v1) == 1 else {
            throw DtlsSrtpError.openSSLInitializationFailed("EC P-256 paramgen failed")
        }

        var pkey: OpaquePointer?
        guard EVP_PKEY_keygen(pctx, &pkey) == 1, let pkey else {
            throw DtlsSrtpError.openSSLInitializationFailed("EVP_PKEY_keygen failed")
        }

        guard let x509 = X509_new() else {
            EVP_PKEY_free(pkey)
            throw DtlsSrtpError.openSSLInitializationFailed("X509_new failed")
        }

        X509_set_version(x509, 2) // v3
        let serial = UInt64.random(in: 1 ... (UInt64.max >> 1))
        ASN1_INTEGER_set_uint64(X509_get_serialNumber(x509), serial)
        X509_gmtime_adj(X509_getm_notBefore(x509), -86400)
        X509_gmtime_adj(X509_getm_notAfter(x509), 30 * 86400)
        X509_set_pubkey(x509, pkey)

        if let name = X509_get_subject_name(x509) {
            "DormCast".withCString { cnPtr in
                cnPtr.withMemoryRebound(to: UInt8.self, capacity: 9) { u8Ptr in
                    _ = X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, u8Ptr, -1, -1, 0)
                }
            }
            X509_set_issuer_name(x509, name)
        }

        guard X509_sign(x509, pkey, EVP_sha256()) > 0 else {
            X509_free(x509)
            EVP_PKEY_free(pkey)
            throw DtlsSrtpError.openSSLInitializationFailed("X509_sign failed")
        }

        var digest = [UInt8](repeating: 0, count: Int(EVP_MAX_MD_SIZE))
        var digestLen: UInt32 = 0
        guard X509_digest(x509, EVP_sha256(), &digest, &digestLen) == 1, digestLen == 32 else {
            X509_free(x509)
            EVP_PKEY_free(pkey)
            throw DtlsSrtpError.openSSLInitializationFailed("X509_digest failed")
        }

        self.certificate = x509
        self.privateKey = pkey
        self.sha256Fingerprint = digest.prefix(32).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    deinit {
        X509_free(certificate)
        EVP_PKEY_free(privateKey)
    }
}

/// Derived RFC 3711 AES-128-CM + HMAC-SHA1-80 session keys for one direction.
private struct SrtpDirectionKeys {
    let rtpKey: Data      // 16 bytes
    let rtpAuthKey: Data  // 20 bytes
    let rtpSalt: Data     // 14 bytes
    let rtcpKey: Data     // 16 bytes
    let rtcpAuthKey: Data // 20 bytes
    let rtcpSalt: Data    // 14 bytes

    init(masterKey: Data, masterSalt: Data) {
        self.rtpKey = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x00, length: 16)
        self.rtpAuthKey = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x01, length: 20)
        self.rtpSalt = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x02, length: 14)
        self.rtcpKey = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x03, length: 16)
        self.rtcpAuthKey = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x04, length: 20)
        self.rtcpSalt = Self.derive(masterKey: masterKey, masterSalt: masterSalt, label: 0x05, length: 14)
    }

    /// RFC 3711 §4.3.1 AES-CM key derivation with key_derivation_rate == 0.
    private static func derive(masterKey: Data, masterSalt: Data, label: UInt8, length: Int) -> Data {
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(14, masterSalt.count) {
            iv[i] = masterSalt[masterSalt.startIndex + i]
        }
        // key_id = (label << 48) | r (r = 0), right-aligned in 14-byte salt => byte index 7.
        iv[7] ^= label

        let zeroInput = [UInt8](repeating: 0, count: ((length + 15) / 16) * 16)
        let cipher = aes128Ctr(key: masterKey, iv: iv, input: zeroInput)
        return Data(cipher.prefix(length))
    }

    static func aes128Ctr(key: Data, iv: [UInt8], input: [UInt8]) -> [UInt8] {
        guard !input.isEmpty else { return [] }
        guard let ctx = EVP_CIPHER_CTX_new() else { return [] }
        defer { EVP_CIPHER_CTX_free(ctx) }

        var out = [UInt8](repeating: 0, count: input.count + 16)
        var outLen1: Int32 = 0
        var outLen2: Int32 = 0

        let ok = key.withUnsafeBytes { keyPtr -> Bool in
            iv.withUnsafeBufferPointer { ivPtr -> Bool in
                guard EVP_EncryptInit_ex(ctx, EVP_aes_128_ctr(), nil, keyPtr.bindMemory(to: UInt8.self).baseAddress, ivPtr.baseAddress) == 1 else {
                    return false
                }
                return input.withUnsafeBufferPointer { inPtr -> Bool in
                    guard EVP_EncryptUpdate(ctx, &out, &outLen1, inPtr.baseAddress, Int32(input.count)) == 1 else {
                        return false
                    }
                    return EVP_EncryptFinal_ex(ctx, &out[Int(outLen1)], &outLen2) == 1
                }
            }
        }
        guard ok else { return [] }
        return Array(out.prefix(Int(outLen1 + outLen2)))
    }
}

/// Manages an OpenSSL DTLS 1.2 server handshake over memory BIOs and provides
/// RFC 3711 SRTP/SRTCP packet protection & authentication (`SRTP_AES128_CM_SHA1_80`).
public final class DtlsSrtpSession: @unchecked Sendable {
    private let lock = NSLock()
    private let identity: DtlsCertificateIdentity
    private let expectedRemoteFingerprint: String
    private var ctx: OpaquePointer?
    private var ssl: OpaquePointer?
    private var rbio: OpaquePointer?
    private var wbio: OpaquePointer?

    private var handshakeComplete = false
    private var serverKeys: SrtpDirectionKeys?
    private var clientKeys: SrtpDirectionKeys?

    // SRTP sender rollover counter & sequence tracking (RFC 3711 §3.3.1)
    private var rtpInitialized = false
    private var lastRtpSeq: UInt16 = 0
    private var rtpRoc: UInt32 = 0

    // SRTCP sender 31-bit index
    private var srtcpSendIndex: UInt32 = 0

    public var isHandshakeComplete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handshakeComplete
    }

    public init(identity: DtlsCertificateIdentity, expectedRemoteFingerprint: String) throws {
        self.identity = identity
        self.expectedRemoteFingerprint = expectedRemoteFingerprint.uppercased()

        guard let ctx = SSL_CTX_new(DTLS_server_method()) else {
            throw DtlsSrtpError.openSSLInitializationFailed("SSL_CTX_new failed")
        }

        SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, Int(DTLS1_2_VERSION), nil)
        SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MAX_PROTO_VERSION, Int(DTLS1_2_VERSION), nil)
        // SSL_OP_NO_QUERY_MTU = SSL_OP_BIT(12) in openssl/ssl.h (macro not imported by Swift)
        _ = SSL_CTX_set_options(ctx, UInt64(1) << 12)

        guard SSL_CTX_use_certificate(ctx, identity.certificate) == 1,
              SSL_CTX_use_PrivateKey(ctx, identity.privateKey) == 1,
              SSL_CTX_check_private_key(ctx) == 1 else {
            SSL_CTX_free(ctx)
            throw DtlsSrtpError.openSSLInitializationFailed("Certificate / private key setup failed")
        }

        guard SSL_CTX_set_tlsext_use_srtp(ctx, "SRTP_AES128_CM_SHA1_80") == 0 else {
            SSL_CTX_free(ctx)
            throw DtlsSrtpError.openSSLInitializationFailed("SSL_CTX_set_tlsext_use_srtp failed")
        }

        // WebRTC authenticates self-signed peer certs via SDP a=fingerprint after handshake.
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT) { _, _ in
            return 1
        }

        guard let ssl = SSL_new(ctx),
              let rbio = BIO_new(BIO_s_mem()),
              let wbio = BIO_new(BIO_s_mem()) else {
            if let ctxPtr = Optional(ctx) { SSL_CTX_free(ctxPtr) }
            throw DtlsSrtpError.openSSLInitializationFailed("SSL_new / BIO_new failed")
        }

        BIO_ctrl(rbio, BIO_C_SET_BUF_MEM_EOF_RETURN, -1, nil)
        BIO_ctrl(wbio, BIO_C_SET_BUF_MEM_EOF_RETURN, -1, nil)
        SSL_set_bio(ssl, rbio, wbio)
        SSL_ctrl(ssl, SSL_CTRL_SET_MTU, 1200, nil)
        SSL_set_accept_state(ssl)

        self.ctx = ctx
        self.ssl = ssl
        self.rbio = rbio
        self.wbio = wbio
    }

    deinit {
        if let ssl {
            SSL_free(ssl) // Also frees rbio & wbio
        }
        if let ctx {
            SSL_CTX_free(ctx)
        }
    }

    /// Feeds an incoming DTLS datagram and returns outgoing DTLS datagrams to send back.
    public func processIncoming(_ datagram: Data) throws -> [Data] {
        lock.lock()
        defer { lock.unlock() }

        guard let ssl, let rbio, let wbio else { return [] }

        let written = datagram.withUnsafeBytes { ptr -> Int32 in
            BIO_write(rbio, ptr.baseAddress, Int32(datagram.count))
        }
        if written <= 0 {
            throw DtlsSrtpError.handshakeFailed("BIO_write failed")
        }

        if !handshakeComplete {
            let ret = SSL_do_handshake(ssl)
            if ret == 1 {
                try verifyPeerAndExportKeys(ssl: ssl)
                handshakeComplete = true
            } else {
                let err = SSL_get_error(ssl, ret)
                if err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE {
                    throw DtlsSrtpError.handshakeFailed(lastOpenSSLErrorString(code: err))
                }
            }
        }

        return drainWriteBio(wbio)
    }

    /// Returns milliseconds until the next DTLS retransmission timeout, or `nil` if no timer is active.
    public func nextTimeoutMs() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let ssl, !handshakeComplete else { return nil }
        var tv = timeval()
        guard SSL_ctrl(ssl, DTLS_CTRL_GET_TIMEOUT, 0, &tv) == 1 else { return nil }
        return max(0, Int(tv.tv_sec) * 1000 + Int(tv.tv_usec) / 1000)
    }

    /// Handles a DTLS retransmission timer expiration and returns any retransmitted datagrams.
    public func handleTimeout() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        guard let ssl, let wbio, !handshakeComplete else { return [] }
        if SSL_ctrl(ssl, DTLS_CTRL_HANDLE_TIMEOUT, 0, nil) > 0 {
            return drainWriteBio(wbio)
        }
        return []
    }

    /// Encrypts and authenticates an RTP packet into an SRTP packet (`SRTP_AES128_CM_SHA1_80`).
    public func protectRtp(_ rtpPacket: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }

        guard handshakeComplete, let keys = serverKeys else { return nil }
        guard let headerLen = Self.rtpHeaderLength(rtpPacket) else { return nil }

        let seq = Self.readUInt16(rtpPacket, at: 2)
        let ssrc = Self.readUInt32(rtpPacket, at: 8)

        if !rtpInitialized {
            rtpInitialized = true
            lastRtpSeq = seq
            rtpRoc = 0
        } else {
            // RFC 3711 §3.3.1 monotonic sender rollover estimation
            if seq < lastRtpSeq && (lastRtpSeq - seq) > 0x8000 {
                rtpRoc &+= 1
            }
            lastRtpSeq = seq
        }
        let roc = rtpRoc
        let packetIndex = (UInt64(roc) << 16) | UInt64(seq)

        let iv = Self.buildSrtpIV(salt: keys.rtpSalt, ssrc: ssrc, index48: packetIndex)
        let header = [UInt8](rtpPacket[rtpPacket.startIndex ..< rtpPacket.startIndex + headerLen])
        let payload = [UInt8](rtpPacket[rtpPacket.startIndex + headerLen ..< rtpPacket.endIndex])
        let encryptedPayload = SrtpDirectionKeys.aes128Ctr(key: keys.rtpKey, iv: iv, input: payload)
        guard encryptedPayload.count == payload.count else { return nil }

        var protected = Data(capacity: headerLen + encryptedPayload.count + 10)
        protected.append(contentsOf: header)
        protected.append(contentsOf: encryptedPayload)

        var authInput = Data(capacity: protected.count + 4)
        authInput.append(protected)
        Self.appendUInt32(roc, to: &authInput)
        let tag = Self.hmacSHA1Prefix10(key: keys.rtpAuthKey, message: authInput)
        protected.append(tag)
        return protected
    }

    /// Encrypts and authenticates an RTCP compound packet into an SRTCP packet (`SRTP_AES128_CM_SHA1_80`).
    public func protectRtcp(_ rtcpPacket: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }

        guard handshakeComplete, let keys = serverKeys, rtcpPacket.count >= 8 else { return nil }
        let ssrc = Self.readUInt32(rtcpPacket, at: 4)
        let index = srtcpSendIndex
        srtcpSendIndex = (srtcpSendIndex + 1) & 0x7FFF_FFFF

        let iv = Self.buildSrtpIV(salt: keys.rtcpSalt, ssrc: ssrc, index48: UInt64(index))
        let header8 = [UInt8](rtcpPacket[rtcpPacket.startIndex ..< rtcpPacket.startIndex + 8])
        let body = [UInt8](rtcpPacket[rtcpPacket.startIndex + 8 ..< rtcpPacket.endIndex])
        let encryptedBody = SrtpDirectionKeys.aes128Ctr(key: keys.rtcpKey, iv: iv, input: body)
        guard encryptedBody.count == body.count else { return nil }

        var out = Data(capacity: rtcpPacket.count + 4 + 10)
        out.append(contentsOf: header8)
        out.append(contentsOf: encryptedBody)
        Self.appendUInt32(0x8000_0000 | index, to: &out)

        let tag = Self.hmacSHA1Prefix10(key: keys.rtcpAuthKey, message: out)
        out.append(tag)
        return out
    }

    /// Verifies and decrypts an incoming SRTCP packet from the remote browser.
    public func unprotectRtcp(_ srtcpPacket: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }

        guard handshakeComplete, let keys = clientKeys, srtcpPacket.count >= 22 else { return nil }
        let authEnd = srtcpPacket.count - 10
        let trailerOffset = authEnd - 4
        let authenticatedSlice = Data(srtcpPacket[srtcpPacket.startIndex ..< srtcpPacket.startIndex + authEnd])
        let expectedTag = Self.hmacSHA1Prefix10(key: keys.rtcpAuthKey, message: authenticatedSlice)
        let actualTag = Data(srtcpPacket[srtcpPacket.startIndex + authEnd ..< srtcpPacket.endIndex])
        guard Self.constantTimeEqual(expectedTag, actualTag) else { return nil }

        let indexWord = Self.readUInt32(srtcpPacket, at: trailerOffset)
        let encrypted = (indexWord & 0x8000_0000) != 0
        let index = indexWord & 0x7FFF_FFFF

        let header8 = Data(srtcpPacket[srtcpPacket.startIndex ..< srtcpPacket.startIndex + 8])
        let body = [UInt8](srtcpPacket[srtcpPacket.startIndex + 8 ..< srtcpPacket.startIndex + trailerOffset])
        if !encrypted {
            var plain = header8
            plain.append(contentsOf: body)
            return plain
        }

        let ssrc = Self.readUInt32(srtcpPacket, at: 4)
        let iv = Self.buildSrtpIV(salt: keys.rtcpSalt, ssrc: ssrc, index48: UInt64(index))
        let decryptedBody = SrtpDirectionKeys.aes128Ctr(key: keys.rtcpKey, iv: iv, input: body)
        guard decryptedBody.count == body.count else { return nil }

        var plain = header8
        plain.append(contentsOf: decryptedBody)
        return plain
    }

    // MARK: - Internal OpenSSL & SRTP Helpers

    private func verifyPeerAndExportKeys(ssl: OpaquePointer) throws {
        guard let peerCert = SSL_get1_peer_certificate(ssl) else {
            throw DtlsSrtpError.handshakeFailed("Peer did not present DTLS certificate")
        }
        defer { X509_free(peerCert) }

        var digest = [UInt8](repeating: 0, count: Int(EVP_MAX_MD_SIZE))
        var digestLen: UInt32 = 0
        guard X509_digest(peerCert, EVP_sha256(), &digest, &digestLen) == 1, digestLen == 32 else {
            throw DtlsSrtpError.handshakeFailed("Unable to compute peer certificate SHA-256")
        }
        let actualFp = digest.prefix(32).map { String(format: "%02X", $0) }.joined(separator: ":")
        guard actualFp == expectedRemoteFingerprint else {
            throw DtlsSrtpError.fingerprintMismatch(expected: expectedRemoteFingerprint, actual: actualFp)
        }

        // RFC 5764 §4.2: 2 * (16-byte master key + 14-byte master salt) = 60 bytes
        var material = [UInt8](repeating: 0, count: 60)
        let label = "EXTRACTOR-dtls_srtp"
        let exported = label.withCString { labelPtr in
            SSL_export_keying_material(ssl, &material, material.count, labelPtr, strlen(labelPtr), nil, 0, 0)
        }
        guard exported == 1 else {
            throw DtlsSrtpError.keyExportFailed
        }

        let clientMasterKey = Data(material[0..<16])
        let serverMasterKey = Data(material[16..<32])
        let clientMasterSalt = Data(material[32..<46])
        let serverMasterSalt = Data(material[46..<60])

        self.clientKeys = SrtpDirectionKeys(masterKey: clientMasterKey, masterSalt: clientMasterSalt)
        self.serverKeys = SrtpDirectionKeys(masterKey: serverMasterKey, masterSalt: serverMasterSalt)
    }

    private func drainWriteBio(_ wbio: OpaquePointer) -> [Data] {
        let pending = Int(BIO_ctrl_pending(wbio))
        guard pending > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: pending)
        let readCount = Int(BIO_read(wbio, &buf, Int32(pending)))
        guard readCount > 0 else { return [] }
        let raw = Data(buf.prefix(readCount))
        return Self.chunkDtlsRecords(raw, maxDatagramBytes: 1200)
    }

    /// Splits a contiguous DTLS record stream from OpenSSL's memory BIO into <= `maxDatagramBytes`
    /// UDP datagrams on DTLS record boundaries (RFC 6347 §4.1: 13-byte DTLS record header).
    private static func chunkDtlsRecords(_ data: Data, maxDatagramBytes: Int) -> [Data] {
        guard data.count > maxDatagramBytes else { return [data] }
        var records: [Data] = []
        var offset = 0
        while offset + 13 <= data.count {
            let recordLen = Int(readUInt16(data, at: offset + 11))
            let totalLen = 13 + recordLen
            guard offset + totalLen <= data.count else { break }
            records.append(Data(data[data.startIndex + offset ..< data.startIndex + offset + totalLen]))
            offset += totalLen
        }
        if offset != data.count || records.isEmpty {
            return [data]
        }

        var packets: [Data] = []
        var current = Data()
        for rec in records {
            if !current.isEmpty && current.count + rec.count > maxDatagramBytes {
                packets.append(current)
                current = Data()
            }
            current.append(rec)
        }
        if !current.isEmpty {
            packets.append(current)
        }
        return packets
    }

    private func lastOpenSSLErrorString(code: Int32) -> String {
        let err = ERR_get_error()
        if err != 0 {
            var buf = [CChar](repeating: 0, count: 256)
            ERR_error_string_n(err, &buf, buf.count)
            return String(cString: buf)
        }
        return "SSL error \(code)"
    }

    private static func rtpHeaderLength(_ packet: Data) -> Int? {
        guard packet.count >= 12 else { return nil }
        let b0 = packet[packet.startIndex]
        let cc = Int(b0 & 0x0F)
        let hasExtension = (b0 & 0x10) != 0
        var len = 12 + cc * 4
        guard packet.count >= len else { return nil }
        if hasExtension {
            guard packet.count >= len + 4 else { return nil }
            let extWords = Int(readUInt16(packet, at: len + 2))
            len += 4 + extWords * 4
            guard packet.count >= len else { return nil }
        }
        return len
    }

    /// RFC 3711 §4.1.1: IV = (k_s << 16) XOR (SSRC << 64) XOR (i << 16)
    private static func buildSrtpIV(salt: Data, ssrc: UInt32, index48: UInt64) -> [UInt8] {
        var iv = [UInt8](repeating: 0, count: 16)
        for idx in 0..<min(14, salt.count) {
            iv[idx] = salt[salt.startIndex + idx]
        }
        iv[4] ^= UInt8((ssrc >> 24) & 0xFF)
        iv[5] ^= UInt8((ssrc >> 16) & 0xFF)
        iv[6] ^= UInt8((ssrc >> 8) & 0xFF)
        iv[7] ^= UInt8(ssrc & 0xFF)

        iv[8] ^= UInt8((index48 >> 40) & 0xFF)
        iv[9] ^= UInt8((index48 >> 32) & 0xFF)
        iv[10] ^= UInt8((index48 >> 24) & 0xFF)
        iv[11] ^= UInt8((index48 >> 16) & 0xFF)
        iv[12] ^= UInt8((index48 >> 8) & 0xFF)
        iv[13] ^= UInt8(index48 & 0xFF)
        return iv
    }

    private static func hmacSHA1Prefix10(key: Data, message: Data) -> Data {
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
        return Data(digest.prefix(10))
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

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
