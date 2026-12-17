import COpenSSL
import CommonCrypto
import Foundation
import Testing
@testable import DormCastCore

@Suite("STUN, SDP, DTLS 1.2 & SRTP/SRTCP Tests")
struct StunDtlsSrtpSdpTests {
    @Test("STUN Binding Request and Response with MESSAGE-INTEGRITY & FINGERPRINT")
    func stunBindingRequestAndResponse() throws {
        let localUfrag = "srvUfrag"
        let localPwd = "serverIcePassword12345678"
        let remoteUfrag = "cliUfrag"
        let txID = Data((0..<12).map { UInt8($0 + 1) })

        let reqPacket = buildTestStunBindingRequest(
            transactionID: txID,
            username: "\(localUfrag):\(remoteUfrag)",
            priority: 1_845_493_759,
            useCandidate: true,
            icePwd: localPwd
        )

        #expect(StunServer.isStunPacket(reqPacket))
        let parsed = try #require(StunServer.parseBindingRequest(reqPacket, localIcePwd: localPwd))
        #expect(parsed.transactionID == txID)
        #expect(parsed.username == "\(localUfrag):\(remoteUfrag)")
        #expect(parsed.priority == 1_845_493_759)
        #expect(parsed.useCandidate)
        #expect(parsed.hasMessageIntegrity)
        #expect(parsed.messageIntegrityValid)
        #expect(parsed.fingerprintValid)

        let badPwdParsed = StunServer.parseBindingRequest(reqPacket, localIcePwd: "wrongPassword")
        #expect(badPwdParsed?.messageIntegrityValid == false)

        var tampered = reqPacket
        tampered[tampered.count - 1] ^= 0xFF
        let badFpParsed = StunServer.parseBindingRequest(tampered, localIcePwd: localPwd)
        #expect(badFpParsed?.fingerprintValid == false)

        let clientIPHostOrder: UInt32 = (192 << 24) | (168 << 16) | (3 << 8) | 42
        let clientPort: UInt16 = 51_234
        let resp = StunServer.buildBindingSuccessResponse(
            transactionID: txID,
            remoteIPv4HostOrder: clientIPHostOrder,
            remotePort: clientPort,
            localIcePwd: localPwd
        )

        #expect(StunServer.isStunPacket(resp))
        #expect(readUInt16(resp, at: 0) == 0x0101)
        #expect(Data(resp[8..<20]) == txID)
        verifyStunResponseAttributes(resp, expectedIPHostOrder: clientIPHostOrder, expectedPort: clientPort, icePwd: localPwd)
    }

    @Test("SDP offer to answer negotiation produces compliant ice-lite passive sendonly rtcp-mux answer")
    func sdpOfferToAnswerNegotiation() throws {
        let offer = [
            "v=0",
            "o=- 123456789 2 IN IP4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=group:BUNDLE audio0",
            "m=audio 9 UDP/TLS/RTP/SAVPF 111 103",
            "c=IN IP4 0.0.0.0",
            "a=ice-ufrag:browserUfrag",
            "a=ice-pwd:browserSecretPassword12345",
            "a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99",
            "a=setup:actpass",
            "a=mid:audio0",
            "a=recvonly",
            "a=rtcp-mux",
            "a=rtpmap:111 opus/48000/2",
            "a=fmtp:111 minptime=10;useinbandfec=1",
            "a=candidate:1 1 udp 2122260223 192.168.3.99 54321 typ host"
        ].joined(separator: "\r\n") + "\r\n"

        let parsed = try SdpNegotiator.parseOffer(offer)
        #expect(parsed.remoteIceUfrag == "browserUfrag")
        #expect(parsed.remoteIcePwd == "browserSecretPassword12345")
        #expect(parsed.remoteFingerprintAlgorithm == "sha-256")
        #expect(parsed.mid == "audio0")
        #expect(parsed.opusPayloadType == 111)
        #expect(parsed.inlineCandidates.count == 1)

        let answer = SdpNegotiator.buildAnswer(
            offer: parsed,
            localAddress: "192.168.3.35",
            localPort: 45_678,
            localIceUfrag: "localUfrag",
            localIcePwd: "localIcePwd12345678901234",
            localFingerprintSha256: "11:22:33:44:55:66:77:88:99:00:11:22:33:44:55:66:77:88:99:00:11:22:33:44:55:66:77:88:99:00:11:22",
            ssrc: 0x1234_5678,
            frameMs: 20
        )

        #expect(answer.contains("a=ice-lite\r\n"))
        #expect(answer.contains("a=setup:passive\r\n"))
        #expect(answer.contains("a=sendonly\r\n"))
        #expect(answer.contains("a=rtcp-mux\r\n"))
        #expect(answer.contains("m=audio 45678 UDP/TLS/RTP/SAVPF 111\r\n"))
        #expect(answer.contains("a=rtpmap:111 opus/48000/2\r\n"))
        #expect(answer.contains("a=candidate:1 1 udp 2122260223 192.168.3.35 45678 typ host\r\n"))

        #expect(throws: (any Error).self) {
            try SdpNegotiator.parseOffer(offer.replacingOccurrences(of: "a=recvonly", with: "a=sendrecv"))
        }
        #expect(throws: (any Error).self) {
            try SdpNegotiator.parseOffer(offer.replacingOccurrences(of: "opus/48000/2", with: "PCMU/8000"))
        }
    }

    @Test("OpenSSL DTLS 1.2 in-memory handshake, RFC 5764 key export, and SRTP/SRTCP round-trip")
    func openSslDtls12HandshakeAndSrtpSrtcpRoundTrip() throws {
        let serverIdentity = try DtlsCertificateIdentity()
        let clientIdentity = try DtlsCertificateIdentity()

        let serverSession = try DtlsSrtpSession(
            identity: serverIdentity,
            expectedRemoteFingerprint: clientIdentity.sha256Fingerprint
        )

        let client = try InMemoryDtlsClient(
            identity: clientIdentity,
            expectedServerFingerprint: serverIdentity.sha256Fingerprint
        )

        var clientToServer = try client.startHandshake()
        var rounds = 0
        while (!serverSession.isHandshakeComplete || !client.isHandshakeComplete) && rounds < 20 {
            rounds += 1
            var serverToClient: [Data] = []
            for dgram in clientToServer {
                serverToClient.append(contentsOf: try serverSession.processIncoming(dgram))
            }
            var nextClientOut: [Data] = []
            for dgram in serverToClient {
                nextClientOut.append(contentsOf: try client.processIncoming(dgram))
            }
            clientToServer = nextClientOut
            if clientToServer.isEmpty && (!serverSession.isHandshakeComplete || !client.isHandshakeComplete) {
                break
            }
        }

        #expect(serverSession.isHandshakeComplete)
        #expect(client.isHandshakeComplete)

        let clientKeys = try client.exportSrtpKeys()

        let rtpHeader: [UInt8] = [
            0x80, 111, 0x00, 0x64,
            0x00, 0x00, 0xBB, 0x80,
            0xCA, 0xFE, 0xBA, 0xBE
        ]
        let opusPayload = Data([0xFC, 0x01, 0x02, 0x03, 0x04, 0x05, 0xAA, 0xBB, 0xCC, 0xDD])
        var rtpPacket = Data(rtpHeader)
        rtpPacket.append(opusPayload)

        let srtp = try #require(serverSession.protectRtp(rtpPacket))
        #expect(srtp.count == rtpPacket.count + 10)
        #expect(Data(srtp.prefix(12)) == Data(rtpHeader))
        #expect(clientKeys.unprotectServerRtp(srtp, roc: 0) == rtpPacket)

        // ROC rollover check (seq 0xFFFE -> 0x0002 bumps ROC to 1)
        var rtpWrap1 = Data([0x80, 111, 0xFF, 0xFE, 0x00, 0x00, 0xBF, 0x40, 0xCA, 0xFE, 0xBA, 0xBE])
        rtpWrap1.append(opusPayload)
        let srtpWrap1 = try #require(serverSession.protectRtp(rtpWrap1))
        #expect(clientKeys.unprotectServerRtp(srtpWrap1, roc: 0) == rtpWrap1)

        var rtpWrap2 = Data([0x80, 111, 0x00, 0x02, 0x00, 0x00, 0xC3, 0x00, 0xCA, 0xFE, 0xBA, 0xBE])
        rtpWrap2.append(opusPayload)
        let srtpWrap2 = try #require(serverSession.protectRtp(rtpWrap2))
        #expect(clientKeys.unprotectServerRtp(srtpWrap2, roc: 0) == nil)
        #expect(clientKeys.unprotectServerRtp(srtpWrap2, roc: 1) == rtpWrap2)

        // SRTCP server -> client
        let srPacket = Data([
            0x80, 200, 0x00, 0x06,
            0xCA, 0xFE, 0xBA, 0xBE,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10,
            0x11, 0x12, 0x13, 0x14
        ])
        let srtcpServer = try #require(serverSession.protectRtcp(srPacket))
        #expect(srtcpServer.count == srPacket.count + 14)
        #expect(clientKeys.unprotectServerRtcp(srtcpServer) == srPacket)

        // SRTCP client -> server
        let rrPacket = Data([
            0x81, 201, 0x00, 0x07,
            0x11, 0x22, 0x33, 0x44,
            0xCA, 0xFE, 0xBA, 0xBE,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x64,
            0x00, 0x00, 0x00, 0x30,
            0x12, 0x34, 0x56, 0x78,
            0x00, 0x00, 0x01, 0x00
        ])
        let srtcpClient = try #require(clientKeys.protectClientRtcp(rrPacket, index: 7))
        #expect(serverSession.unprotectRtcp(srtcpClient) == rrPacket)
    }

    private func buildTestStunBindingRequest(
        transactionID: Data,
        username: String,
        priority: UInt32,
        useCandidate: Bool,
        icePwd: String
    ) -> Data {
        var packet = Data()
        appendUInt16(0x0001, to: &packet)
        appendUInt16(0, to: &packet)
        appendUInt32(StunServer.magicCookie, to: &packet)
        packet.append(transactionID)

        let userData = Data(username.utf8)
        appendUInt16(0x0006, to: &packet)
        appendUInt16(UInt16(userData.count), to: &packet)
        packet.append(userData)
        let userPad = (4 - (userData.count % 4)) % 4
        if userPad > 0 { packet.append(Data(repeating: 0, count: userPad)) }

        appendUInt16(0x0024, to: &packet)
        appendUInt16(4, to: &packet)
        appendUInt32(priority, to: &packet)

        if useCandidate {
            appendUInt16(0x0025, to: &packet)
            appendUInt16(0, to: &packet)
        }

        let miLen = UInt16((packet.count - 20) + 24)
        writeUInt16(miLen, into: &packet, at: 2)
        let hmac = hmacSHA1(key: Data(icePwd.utf8), message: packet)
        appendUInt16(0x0008, to: &packet)
        appendUInt16(20, to: &packet)
        packet.append(hmac)

        let fpLen = UInt16((packet.count - 20) + 8)
        writeUInt16(fpLen, into: &packet, at: 2)
        let fp = crc32(packet) ^ 0x5354_554E
        appendUInt16(0x8028, to: &packet)
        appendUInt16(4, to: &packet)
        appendUInt32(fp, to: &packet)

        return packet
    }

    private func verifyStunResponseAttributes(
        _ resp: Data,
        expectedIPHostOrder: UInt32,
        expectedPort: UInt16,
        icePwd: String
    ) {
        let declaredLen = Int(readUInt16(resp, at: 2))
        #expect(20 + declaredLen == resp.count)
        var offset = 20
        var sawXorMapped = false
        var sawIntegrity = false
        var sawFingerprint = false

        while offset + 4 <= resp.count {
            let attrType = readUInt16(resp, at: offset)
            let attrLen = Int(readUInt16(resp, at: offset + 2))
            let valStart = offset + 4
            switch attrType {
            case 0x0020:
                #expect(attrLen == 8)
                #expect(resp[valStart + 1] == 0x01)
                let port = readUInt16(resp, at: valStart + 2) ^ UInt16((StunServer.magicCookie >> 16) & 0xFFFF)
                let ip = readUInt32(resp, at: valStart + 4) ^ StunServer.magicCookie
                #expect(port == expectedPort)
                #expect(ip == expectedIPHostOrder)
                sawXorMapped = true
            case 0x0008:
                #expect(attrLen == 20)
                var prefix = Data(resp[0..<offset])
                writeUInt16(UInt16((offset + 24) - 20), into: &prefix, at: 2)
                let expected = hmacSHA1(key: Data(icePwd.utf8), message: prefix)
                #expect(Data(resp[valStart ..< valStart + 20]) == expected)
                sawIntegrity = true
            case 0x8028:
                #expect(attrLen == 4)
                var prefix = Data(resp[0..<offset])
                writeUInt16(UInt16((offset + 8) - 20), into: &prefix, at: 2)
                let expectedFp = crc32(prefix) ^ 0x5354_554E
                #expect(readUInt32(resp, at: valStart) == expectedFp)
                sawFingerprint = true
            default:
                break
            }
            offset = valStart + ((attrLen + 3) & ~3)
        }

        #expect(sawXorMapped && sawIntegrity && sawFingerprint)
    }
}

private final class InMemoryDtlsClient {
    private let expectedServerFingerprint: String
    private let ctx: OpaquePointer
    private let ssl: OpaquePointer
    private let rbio: OpaquePointer
    private let wbio: OpaquePointer
    private(set) var isHandshakeComplete = false

    init(identity: DtlsCertificateIdentity, expectedServerFingerprint: String) throws {
        self.expectedServerFingerprint = expectedServerFingerprint.uppercased()
        guard let ctx = SSL_CTX_new(DTLS_client_method()) else {
            throw NSError(domain: "DtlsTest", code: 1)
        }
        SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, Int(DTLS1_2_VERSION), nil)
        SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MAX_PROTO_VERSION, Int(DTLS1_2_VERSION), nil)
        _ = SSL_CTX_set_options(ctx, UInt64(1) << 12)

        guard SSL_CTX_use_certificate(ctx, identity.certificate) == 1,
              SSL_CTX_use_PrivateKey(ctx, identity.privateKey) == 1,
              SSL_CTX_set_tlsext_use_srtp(ctx, "SRTP_AES128_CM_SHA1_80") == 0 else {
            SSL_CTX_free(ctx)
            throw NSError(domain: "DtlsTest", code: 2)
        }
        SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER) { _, _ in 1 }

        guard let ssl = SSL_new(ctx),
              let rbio = BIO_new(BIO_s_mem()),
              let wbio = BIO_new(BIO_s_mem()) else {
            SSL_CTX_free(ctx)
            throw NSError(domain: "DtlsTest", code: 3)
        }
        BIO_ctrl(rbio, BIO_C_SET_BUF_MEM_EOF_RETURN, -1, nil)
        BIO_ctrl(wbio, BIO_C_SET_BUF_MEM_EOF_RETURN, -1, nil)
        SSL_set_bio(ssl, rbio, wbio)
        SSL_ctrl(ssl, SSL_CTRL_SET_MTU, 1200, nil)
        SSL_set_connect_state(ssl)

        self.ctx = ctx
        self.ssl = ssl
        self.rbio = rbio
        self.wbio = wbio
    }

    deinit {
        SSL_free(ssl)
        SSL_CTX_free(ctx)
    }

    func startHandshake() throws -> [Data] {
        let ret = SSL_do_handshake(ssl)
        if ret == 1 {
            try verifyServerCert()
            isHandshakeComplete = true
        }
        return drainWrite()
    }

    func processIncoming(_ datagram: Data) throws -> [Data] {
        _ = datagram.withUnsafeBytes { ptr in
            BIO_write(rbio, ptr.baseAddress, Int32(datagram.count))
        }
        if !isHandshakeComplete {
            let ret = SSL_do_handshake(ssl)
            if ret == 1 {
                try verifyServerCert()
                isHandshakeComplete = true
            } else {
                let err = SSL_get_error(ssl, ret)
                if err != SSL_ERROR_WANT_READ && err != SSL_ERROR_WANT_WRITE {
                    throw NSError(domain: "DtlsTest", code: Int(err))
                }
            }
        }
        return drainWrite()
    }

    func exportSrtpKeys() throws -> ExportedClientSrtpKeys {
        var material = [UInt8](repeating: 0, count: 60)
        let ok = "EXTRACTOR-dtls_srtp".withCString { label in
            SSL_export_keying_material(ssl, &material, material.count, label, strlen(label), nil, 0, 0)
        }
        guard ok == 1 else { throw NSError(domain: "DtlsTest", code: 4) }
        return ExportedClientSrtpKeys(
            clientMasterKey: Data(material[0..<16]),
            serverMasterKey: Data(material[16..<32]),
            clientMasterSalt: Data(material[32..<46]),
            serverMasterSalt: Data(material[46..<60])
        )
    }

    private func verifyServerCert() throws {
        guard let cert = SSL_get1_peer_certificate(ssl) else {
            throw NSError(domain: "DtlsTest", code: 5)
        }
        defer { X509_free(cert) }
        var digest = [UInt8](repeating: 0, count: Int(EVP_MAX_MD_SIZE))
        var len: UInt32 = 0
        X509_digest(cert, EVP_sha256(), &digest, &len)
        let fp = digest.prefix(32).map { String(format: "%02X", $0) }.joined(separator: ":")
        if fp != expectedServerFingerprint {
            throw NSError(domain: "DtlsTest", code: 6)
        }
    }

    private func drainWrite() -> [Data] {
        let pending = Int(BIO_ctrl_pending(wbio))
        guard pending > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: pending)
        let n = Int(BIO_read(wbio, &buf, Int32(pending)))
        return n > 0 ? [Data(buf.prefix(n))] : []
    }
}

private struct ExportedClientSrtpKeys {
    let clientMasterKey: Data
    let serverMasterKey: Data
    let clientMasterSalt: Data
    let serverMasterSalt: Data

    func unprotectServerRtp(_ srtp: Data, roc: UInt32) -> Data? {
        guard srtp.count >= 22 else { return nil }
        let authEnd = srtp.count - 10
        let authKey = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x01, len: 20)
        var authIn = Data(srtp.prefix(authEnd))
        appendUInt32(roc, to: &authIn)
        let expectedTag = hmacSHA1(key: authKey, message: authIn).prefix(10)
        guard Data(srtp.suffix(10)) == expectedTag else { return nil }

        let rtpKey = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x00, len: 16)
        let rtpSalt = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x02, len: 14)
        let seq = readUInt16(srtp, at: 2)
        let ssrc = readUInt32(srtp, at: 8)
        let iv = buildIV(salt: rtpSalt, ssrc: ssrc, index48: (UInt64(roc) << 16) | UInt64(seq))
        let plainPayload = aes128Ctr(key: rtpKey, iv: iv, input: Array(srtp[12..<authEnd]))
        var out = Data(srtp.prefix(12))
        out.append(contentsOf: plainPayload)
        return out
    }

    func unprotectServerRtcp(_ srtcp: Data) -> Data? {
        guard srtcp.count >= 22 else { return nil }
        let authEnd = srtcp.count - 10
        let trailerOffset = authEnd - 4
        let authKey = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x04, len: 20)
        let expectedTag = hmacSHA1(key: authKey, message: Data(srtcp.prefix(authEnd))).prefix(10)
        guard Data(srtcp.suffix(10)) == expectedTag else { return nil }

        let indexWord = readUInt32(srtcp, at: trailerOffset)
        let index = indexWord & 0x7FFF_FFFF
        let ssrc = readUInt32(srtcp, at: 4)
        let rtcpKey = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x03, len: 16)
        let rtcpSalt = derive(key: serverMasterKey, salt: serverMasterSalt, label: 0x05, len: 14)
        let iv = buildIV(salt: rtcpSalt, ssrc: ssrc, index48: UInt64(index))
        let plainBody = aes128Ctr(key: rtcpKey, iv: iv, input: Array(srtcp[8..<trailerOffset]))
        var out = Data(srtcp.prefix(8))
        out.append(contentsOf: plainBody)
        return out
    }

    func protectClientRtcp(_ rtcp: Data, index: UInt32) -> Data? {
        guard rtcp.count >= 8 else { return nil }
        let ssrc = readUInt32(rtcp, at: 4)
        let rtcpKey = derive(key: clientMasterKey, salt: clientMasterSalt, label: 0x03, len: 16)
        let rtcpAuth = derive(key: clientMasterKey, salt: clientMasterSalt, label: 0x04, len: 20)
        let rtcpSalt = derive(key: clientMasterKey, salt: clientMasterSalt, label: 0x05, len: 14)
        let iv = buildIV(salt: rtcpSalt, ssrc: ssrc, index48: UInt64(index))
        let encBody = aes128Ctr(key: rtcpKey, iv: iv, input: Array(rtcp[8...]))
        var out = Data(rtcp.prefix(8))
        out.append(contentsOf: encBody)
        appendUInt32(0x8000_0000 | (index & 0x7FFF_FFFF), to: &out)
        let tag = hmacSHA1(key: rtcpAuth, message: out).prefix(10)
        out.append(tag)
        return out
    }

    private func derive(key: Data, salt: Data, label: UInt8, len: Int) -> Data {
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(14, salt.count) { iv[i] = salt[i] }
        iv[7] ^= label
        let zeros = [UInt8](repeating: 0, count: ((len + 15) / 16) * 16)
        return Data(aes128Ctr(key: key, iv: iv, input: zeros).prefix(len))
    }

    private func buildIV(salt: Data, ssrc: UInt32, index48: UInt64) -> [UInt8] {
        var iv = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(14, salt.count) { iv[i] = salt[i] }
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

    private func aes128Ctr(key: Data, iv: [UInt8], input: [UInt8]) -> [UInt8] {
        guard !input.isEmpty, let ctx = EVP_CIPHER_CTX_new() else { return [] }
        defer { EVP_CIPHER_CTX_free(ctx) }
        var out = [UInt8](repeating: 0, count: input.count + 16)
        var l1: Int32 = 0
        var l2: Int32 = 0
        key.withUnsafeBytes { kp in
            iv.withUnsafeBufferPointer { ip in
                _ = EVP_EncryptInit_ex(ctx, EVP_aes_128_ctr(), nil, kp.bindMemory(to: UInt8.self).baseAddress, ip.baseAddress)
                input.withUnsafeBufferPointer { inPtr in
                    _ = EVP_EncryptUpdate(ctx, &out, &l1, inPtr.baseAddress, Int32(input.count))
                    _ = EVP_EncryptFinal_ex(ctx, &out[Int(l1)], &l2)
                }
            }
        }
        return Array(out.prefix(Int(l1 + l2)))
    }
}

private func hmacSHA1(key: Data, message: Data) -> Data {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    key.withUnsafeBytes { kp in
        message.withUnsafeBytes { mp in
            CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), kp.baseAddress, key.count, mp.baseAddress, message.count, &digest)
        }
    }
    return Data(digest)
}

private let testCrc32Table: [UInt32] = (0..<256).map { idx in
    var c = UInt32(idx)
    for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
    return c
}

private func crc32(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in data { c = testCrc32Table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}

private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
    (UInt16(data[data.startIndex + offset]) << 8) | UInt16(data[data.startIndex + offset + 1])
}

private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
    (UInt32(data[data.startIndex + offset]) << 24)
        | (UInt32(data[data.startIndex + offset + 1]) << 16)
        | (UInt32(data[data.startIndex + offset + 2]) << 8)
        | UInt32(data[data.startIndex + offset + 3])
}

private func writeUInt16(_ val: UInt16, into data: inout Data, at offset: Int) {
    data[data.startIndex + offset] = UInt8((val >> 8) & 0xFF)
    data[data.startIndex + offset + 1] = UInt8(val & 0xFF)
}

private func appendUInt16(_ val: UInt16, to data: inout Data) {
    data.append(UInt8((val >> 8) & 0xFF))
    data.append(UInt8(val & 0xFF))
}

private func appendUInt32(_ val: UInt32, to data: inout Data) {
    data.append(UInt8((val >> 24) & 0xFF))
    data.append(UInt8((val >> 16) & 0xFF))
    data.append(UInt8((val >> 8) & 0xFF))
    data.append(UInt8(val & 0xFF))
}
