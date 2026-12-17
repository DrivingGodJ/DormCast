import Foundation

public enum ReceiverRoomStore {
    private static let maxStoredRooms = 16
    private static let lock = NSLock()

    public static var storeURL: URL {
        BroadcastOptions.appSupportDirectory.appendingPathComponent("receiver-rooms.json", isDirectory: false)
    }

    public static var hardwareCorrectionURL: URL {
        BroadcastOptions.appSupportDirectory.appendingPathComponent("receiver-hardware-correction.json", isDirectory: false)
    }

    public static func direct(name: String, host: String, port: Int) -> SavedReceiverRoom {
        SavedReceiverRoom.direct(name: name, host: host, port: port)
    }

    public static func parseJoinUrl(_ raw: String?) -> SavedReceiverRoom? {
        SavedReceiverRoom.parseJoinUrl(raw)
    }

    public static func load() -> [SavedReceiverRoom] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    public static func upsert(_ room: SavedReceiverRoom) {
        lock.lock()
        defer { lock.unlock() }

        var current = loadUnlocked()
        var merged = room
        if let idx = current.firstIndex(where: { $0.id.caseInsensitiveCompare(room.id) == .orderedSame }) {
            let existing = current.remove(at: idx)
            if room.name == room.host && existing.name != existing.host {
                merged.name = existing.name
            }
        }
        current.insert(merged, at: 0)
        if current.count > maxStoredRooms {
            current = Array(current.prefix(maxStoredRooms))
        }
        saveUnlocked(current)
    }

    public static func updateName(roomId: String, title: String?) {
        guard let title else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }

        var current = loadUnlocked()
        var changed = false
        for i in current.indices where current[i].id.caseInsensitiveCompare(roomId) == .orderedSame {
            if current[i].name != trimmed {
                current[i].name = trimmed
                changed = true
            }
        }
        if changed {
            saveUnlocked(current)
        }
    }

    public static func remove(roomId: String) {
        lock.lock()
        defer { lock.unlock() }

        let current = loadUnlocked().filter {
            $0.id.caseInsensitiveCompare(roomId) != .orderedSame
        }
        saveUnlocked(current)
    }

    public static func hardwareCorrectionMs(for roomId: String? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }

        let map = loadHardwareCorrectionsUnlocked()
        let key = normalizeCorrectionKey(roomId)
        return clampCorrection(map[key] ?? map["default"] ?? 0)
    }

    public static func setHardwareCorrectionMs(_ ms: Int, for roomId: String? = nil) {
        lock.lock()
        defer { lock.unlock() }

        var map = loadHardwareCorrectionsUnlocked()
        let key = normalizeCorrectionKey(roomId)
        map[key] = clampCorrection(ms)
        saveCodableUnlocked(map, to: hardwareCorrectionURL)
    }

    private static func normalizeCorrectionKey(_ roomId: String?) -> String {
        let trimmed = roomId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return trimmed.isEmpty ? "default" : trimmed
    }

    private static func clampCorrection(_ ms: Int) -> Int {
        min(max(ms, 0), 1000)
    }

    private static func isValidRoom(_ room: SavedReceiverRoom) -> Bool {
        guard !room.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !room.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if room.token.isEmpty {
            return true
        }
        return room.token.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }

    private static func loadUnlocked() -> [SavedReceiverRoom] {
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: storeURL)
            let decoded = try JSONDecoder().decode([SavedReceiverRoom].self, from: data)
            return decoded
                .filter(isValidRoom)
                .sorted { $0.lastUsedAt > $1.lastUsedAt }
        } catch {
            AppLog.write("Load saved receiver rooms failed", error: error, level: .warning, category: "ReceiverRoomStore")
            return []
        }
    }

    private static func saveUnlocked(_ rooms: [SavedReceiverRoom]) {
        saveCodableUnlocked(rooms, to: storeURL)
    }

    private static func loadHardwareCorrectionsUnlocked() -> [String: Int] {
        guard FileManager.default.fileExists(atPath: hardwareCorrectionURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: hardwareCorrectionURL)
            return try JSONDecoder().decode([String: Int].self, from: data)
        } catch {
            return [:]
        }
    }

    private static func saveCodableUnlocked<T: Encodable>(_ value: T, to destination: URL) {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(value)
            let temp = destination.appendingPathExtension("tmp")
            try data.write(to: temp, options: .atomic)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: destination)
            }
        } catch {
            AppLog.write("Save receiver store failed (\(destination.lastPathComponent))", error: error, level: .warning, category: "ReceiverRoomStore")
        }
    }
}
