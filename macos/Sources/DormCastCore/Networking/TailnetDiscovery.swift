import Darwin
import Foundation

/// Tailscale does not forward Bonjour multicast. Send a keyless notice only
/// to connected peers in the local daemon's view. All I/O runs off the UI.
final class TailnetDiscovery: @unchecked Sendable {
    static let port = 41642
    private let queue = DispatchQueue(label: "com.dormcast.tailnet.discovery", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var fd: Int32 = -1
    private var bound: String?
    private var destinations: Set<String> = []
    private var nextRefresh: TimeInterval = 0
    private var refreshing = false

    struct Notice: Codable {
        let v: String
        let id: String
        let port: Int
        let name: String
    }

    static func parse(_ data: Data, source: String) -> DiscoveredLanHost? {
        guard data.count <= 1200, LanInterface.isTailnetIPv4(source),
              let notice = try? JSONDecoder().decode(Notice.self, from: data),
              notice.v == "dormcast/1", (1024...65535).contains(notice.port),
              notice.id.range(of: #"\Adormcast-[a-f0-9]{8,24}\z"#, options: .regularExpression) != nil,
              notice.name.utf16.count <= 128, notice.name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let name = notice.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return DiscoveredLanHost(serviceName: "\(notice.id)-\(notice.port)", hostName: source,
                                 ipAddress: source, port: notice.port, displayName: name)
    }

    static func peers(_ data: Data, local: String) -> Set<String> {
        guard let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let own = status["Self"] as? [String: Any], (own["TailscaleIPs"] as? [String])?.contains(local) == true,
              let peers = status["Peer"] as? [String: [String: Any]] else { return [] }
        var addresses: Set<String> = []
        for peer in peers.values where peer["Online"] as? Bool == true {
            for ip in peer["TailscaleIPs"] as? [String] ?? [] where ip != local && LanInterface.isTailnetIPv4(ip) {
                addresses.insert(ip)
            }
        }
        return addresses
    }

    private static func online(local: String) -> Set<String> {
        let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                     "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let cli = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["status", "--json"]
        process.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4) {
            if process.isRunning { process.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? peers(data, local: local) : []
    }

    func publish(on nic: LanInterfaceInfo, host: String, port: Int, name: String) {
        guard let prefix = host.split(separator: ".").first,
              let data = try? JSONEncoder().encode(Notice(v: "dormcast/1", id: String(prefix), port: port, name: name)),
              data.count <= 1200 else { return }
        schedule(every: 3) { [weak self] in
            guard let self, LanInterface.discoverTailnet() == nic else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= self.nextRefresh && !self.refreshing {
                self.nextRefresh = now + 15
                self.refreshing = true
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let peers = Self.online(local: nic.address)
                    self?.queue.async { [weak self] in
                        guard let self, self.timer != nil else { return }
                        self.destinations = peers
                        self.refreshing = false
                    }
                }
            }
            guard self.bindSocket(ip: nic.address, port: 0) else { return }
            for peer in self.destinations {
                guard var addr = Self.address(peer, port: Self.port) else { continue }
                _ = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                        data.withUnsafeBytes {
                            Darwin.sendto(self.fd, $0.baseAddress, data.count, 0, dest, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }

    func listen(_ update: @escaping @Sendable ([DiscoveredLanHost]) -> Void) {
        schedule(every: 1) { [weak self] in
            guard let self else { return }
            guard let local = LanInterface.discoverTailnet()?.address,
                  self.bindSocket(ip: local, port: Self.port) else {
                self.closeSocket()
                update([])
                return
            }
            var hosts: [DiscoveredLanHost] = []
            var buffer = [UInt8](repeating: 0, count: 1201)
            for _ in 0..<64 {
                var source = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &source) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(self.fd, &buffer, 1201, MSG_DONTWAIT, $0, &length)
                    }
                }
                if count < 0 { break }
                var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &source.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
                if let room = Self.parse(Data(buffer.prefix(count)), source: String(cString: ip)) { hosts.append(room) }
            }
            update(hosts)
        }
    }

    private static func address(_ ip: String, port: Int) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    private func bindSocket(ip: String, port: Int) -> Bool {
        if bound == ip && fd >= 0 { return true }
        closeSocket()
        guard var addr = Self.address(ip, port: port) else { return false }
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return false }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { Darwin.close(socket); return false }
        fd = socket
        bound = ip
        return true
    }

    private func schedule(every seconds: Int, _ tick: @escaping @Sendable () -> Void) {
        queue.async {
            self.timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            self.timer = timer
            timer.setEventHandler(handler: tick)
            timer.schedule(deadline: .now(), repeating: .seconds(seconds), leeway: .milliseconds(100))
            timer.resume()
        }
    }

    private func closeSocket() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        bound = nil
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.closeSocket()
            self.destinations = []
            self.nextRefresh = 0
            self.refreshing = false
        }
    }

    deinit {
        timer?.cancel()
        closeSocket()
    }
}
