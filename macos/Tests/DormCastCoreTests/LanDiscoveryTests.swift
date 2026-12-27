import Foundation
import Testing
@testable import DormCastCore

@Suite("LanDiscovery Tests")
struct LanDiscoveryTests {
    @Test("CIDR subnet containment and RFC 1918 private bounds")
    func cidrSubnetContainmentAndPrivateBounds() {
        let nic24 = LanInterfaceInfo(id: "en0", name: "Wi-Fi", address: "192.168.3.100", mask: "255.255.255.0", hasGateway: true, isPhysical: true)
        #expect(nic24.contains(remoteAddress: "192.168.3.5"))
        #expect(nic24.contains(remoteAddress: "::ffff:192.168.3.5"))
        #expect(!nic24.contains(remoteAddress: "192.168.4.5"))
        #expect(!nic24.contains(remoteAddress: "8.8.8.8"))
        #expect(!nic24.contains(remoteAddress: "127.0.0.1"))
        #expect(!nic24.contains(remoteAddress: nil))

        let nic20 = LanInterfaceInfo(id: "en1", name: "Campus", address: "172.16.18.10", mask: "255.255.240.0", hasGateway: true, isPhysical: true)
        #expect(nic20.contains(remoteAddress: "172.16.25.250"))
        #expect(!nic20.contains(remoteAddress: "172.16.32.1"))

        #expect(LanInterface.isPrivate("10.0.0.1"))
        #expect(LanInterface.isPrivate("172.16.0.1"))
        #expect(LanInterface.isPrivate("172.31.255.254"))
        #expect(!LanInterface.isPrivate("172.15.255.255"))
        #expect(!LanInterface.isPrivate("172.32.0.1"))
        #expect(LanInterface.isPrivate("192.168.0.1"))
        #expect(!LanInterface.isPrivate("192.169.0.1"))
        #expect(!LanInterface.isPrivate("127.0.0.1"))

        #expect(LanInterface.isLocalIPv4("127.0.0.1"))
        #expect(LanInterface.isLocalIPv4("::ffff:127.0.0.1"))
        #expect(!LanInterface.isLocalIPv4("8.8.8.8"))
        if let firstNic = LanInterface.discover().first {
            #expect(LanInterface.isLocalIPv4(firstNic.address))
        }
    }

    @Test("mDNS TXT name and name_b64 encoding/decoding with UTF-8 boundary truncation")
    func mdnsTxtNameAndNameB64EncodingDecoding() {
        let asciiTxt = StableAddressPublisher.buildTxtRecordData(roomName: "DormRoom 402")
        #expect(LanHostDiscovery.parseDisplayName(fromTxtData: asciiTxt) == "DormRoom 402")

        let cnTxt = StableAddressPublisher.buildTxtRecordData(roomName: "宿舍之音 · 402")
        let cnString = String(data: cnTxt.dropFirst(1), encoding: .utf8) ?? ""
        #expect(cnString.hasPrefix("name_b64="))
        #expect(LanHostDiscovery.parseDisplayName(fromTxtData: cnTxt) == "宿舍之音 · 402")

        let longCn = String(repeating: "宿", count: 80)
        let longTxt = StableAddressPublisher.buildTxtRecordData(roomName: longCn)
        let decodedLong = LanHostDiscovery.parseDisplayName(fromTxtData: longTxt)
        #expect(decodedLong != nil)
        #expect((decodedLong?.utf8.count ?? 999) <= 180)
        #expect(decodedLong == String(repeating: "宿", count: 60))

        var combined = Data()
        let entry1 = Array("name=FallbackAscii".utf8)
        let entry2 = Array("name_b64=\(Data("中文优先".utf8).base64EncodedString())".utf8)
        combined.append(UInt8(entry1.count))
        combined.append(contentsOf: entry1)
        combined.append(UInt8(entry2.count))
        combined.append(contentsOf: entry2)
        #expect(LanHostDiscovery.parseDisplayName(fromTxtData: combined) == "中文优先")
    }

    @Test("Unreachable NIC marks fixed address unavailable cleanly")
    func unreachableNicMarksFixedAddressUnavailable() async {
        let bogusNic = LanInterfaceInfo(id: "nonexistent0", name: "Bogus", address: "192.0.2.1", mask: "255.255.255.0", hasGateway: false, isPhysical: false)
        let bogusIdentity = JoinIdentity(hostName: "dormcast-deadbeef12345678.local", token: String(repeating: "c", count: 64))
        let publisher = StableAddressPublisher()
        let ok = await publisher.startAndVerify(nic: bogusNic, identity: bogusIdentity, port: 18098, roomName: "宿舍之音")
        #expect(!ok)
        #expect(!publisher.isAvailable)
        #expect(publisher.status.contains("IPv4"))
        publisher.dispose()
    }
}

@Suite("JoinIdentity Tests")
struct JoinIdentityTests {
    @Test("Identity migration, dual-backup recovery, and machine isolation")
    func resolveMigrationBackupRecoveryAndMachineIsolation() {
        let legacy = JoinIdentity(hostName: "dormcast-0123456789abcdef.local", token: String(repeating: "a", count: 64))
        let migrated = JoinIdentity.resolve(file: legacy, backup: nil, machineKey: "machineA")
        #expect(migrated.hostName == legacy.hostName)
        #expect(migrated.token == legacy.token)
        #expect(migrated.machineFingerprint != nil)

        let recovered = JoinIdentity.resolve(file: nil, backup: migrated, machineKey: "machineA")
        #expect(recovered == migrated)

        let other = JoinIdentity.resolve(file: migrated, backup: migrated, machineKey: "machineB")
        #expect(other.hostName != migrated.hostName)
        #expect(other.token != migrated.token)
        #expect(JoinIdentity.isValid(other))

        #expect(!JoinIdentity.isValid(nil))
        #expect(!JoinIdentity.isValid(JoinIdentity(hostName: "evil.com", token: legacy.token)))
        #expect(!JoinIdentity.isValid(JoinIdentity(hostName: legacy.hostName, token: "short")))

        let persistent = JoinIdentityStore.persistent
        #expect(JoinIdentity.isValid(persistent))
    }

    @Test("ReceiverRoomStore join URL parsing and direct rooms")
    func receiverRoomStoreJoinUrlParsingAndDirectRooms() {
        let tok = String(repeating: "b", count: 64)
        let parsed = ReceiverRoomStore.parseJoinUrl("http://192.168.1.50:8080/#join=\(tok)")
        #expect(parsed?.host == "192.168.1.50")
        #expect(parsed?.port == 8080)
        #expect(parsed?.token == tok)

        let bareHttp = ReceiverRoomStore.parseJoinUrl("http://192.168.1.50:8080")
        #expect(bareHttp?.host == "192.168.1.50")
        #expect(bareHttp?.port == 8080)
        #expect(bareHttp?.token == "")

        let bareHostPort = ReceiverRoomStore.parseJoinUrl("192.168.1.50:8080")
        #expect(bareHostPort?.host == "192.168.1.50")
        #expect(bareHostPort?.port == 8080)
        #expect(bareHostPort?.token == "")

        let direct = SavedReceiverRoom.direct(name: "宿舍 402", host: "192.168.1.50", port: 8080)
        #expect(direct.name == "宿舍 402")
        #expect(direct.joinUrl == "http://192.168.1.50:8080")

        #expect(ReceiverRoomStore.parseJoinUrl("http://192.168.1.50:8080/#join=short") == nil)
        #expect(ReceiverRoomStore.parseJoinUrl("ftp://192.168.1.50/#join=\(tok)") == nil)
    }
}

@Test("Unicast discovery trusts the tunnel source, filters peers and prefers LAN")
func tailnetRooms() throws {
    let notice = Data(#"{"v":"dormcast/1","id":"dormcast-12345678","port":8080,"name":"一起听","ip":"8.8.8.8"}"#.utf8)
    let host = try #require(TailnetDiscovery.parse(notice, source: "100.70.0.2"))
    #expect(host.ipAddress == "100.70.0.2" && host.friendlyName == "一起听")
    #expect(TailnetDiscovery.parse(notice, source: "192.168.1.4") == nil)
    #expect(TailnetDiscovery.parse(Data(repeating: 1, count: 1201), source: host.ipAddress) == nil)
    var lan = host
    lan.ipAddress = "192.168.1.10"
    #expect(LanHostDiscovery.merge(lan: [lan], vpn: [host]) == [lan])
    #expect(LanHostDiscovery.merge(lan: [], vpn: [host]) == [host])
    let status = Data(#"{"Self":{"TailscaleIPs":["100.70.0.1"]},"Peer":{"a":{"Online":true,"TailscaleIPs":["100.70.0.2","8.8.8.8"]},"b":{"Online":false,"TailscaleIPs":["100.70.0.3"]}}}"#.utf8)
    #expect(TailnetDiscovery.peers(status, local: "100.70.0.1") == ["100.70.0.2"])
    #expect(TailnetDiscovery.peers(status, local: "100.70.0.9").isEmpty)
}
