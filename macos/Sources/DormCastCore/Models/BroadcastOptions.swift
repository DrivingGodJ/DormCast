import Foundation

public enum BroadcastValidationError: LocalizedError, Equatable, Sendable {
    case invalidName
    case invalidPort
    case invalidFrameMs
    case invalidBufferMs
    case invalidHostHardwareCorrectionMs
    case hostPlaybackRequiresSync
    case hostPlaybackRequiresDistinctDevices

    public var errorDescription: String? {
        switch self {
        case .invalidName:
            return "广播名称须为 1–60 个字符。"
        case .invalidPort:
            return "端口须在 1024–65535 之间。"
        case .invalidFrameMs:
            return "Opus 帧长须为 10 或 20ms。"
        case .invalidBufferMs:
            return "接收缓冲目标须在 20–200ms 之间。"
        case .invalidHostHardwareCorrectionMs:
            return "主机硬件补偿须在 -500–1000ms 之间。"
        case .hostPlaybackRequiresSync:
            return "电脑发声时必须启用统一同步。"
        case .hostPlaybackRequiresDistinctDevices:
            return "电脑发声时需要分别选择采集设备与本机真实输出设备，且两者不能相同。"
        }
    }
}

public struct BroadcastOptions: Codable, Equatable, Sendable {
    public static let defaultFrameMs = 20
    public static let defaultBitrateBps = 256_000
    public static let defaultSampleRate = 48_000
    public static let defaultChannels = 2
    public static let timelineStartMs = 40

    public var name: String
    public var port: Int
    public var frameMs: Int
    public var bufferMs: Int
    public var syncEnabled: Bool
    public var hostPlayback: Bool
    public var captureDeviceId: String?
    public var outputDeviceId: String?
    public var hostHardwareCorrectionMs: Int
    public var remoteControlEnabled: Bool
    // Older settings have no key. Missing and false both leave the second listener off.
    public var tailnetEnabled: Bool?

    public init(
        name: String = "宿舍之音",
        port: Int = 8080,
        frameMs: Int = BroadcastOptions.defaultFrameMs,
        bufferMs: Int = 60,
        syncEnabled: Bool = true,
        hostPlayback: Bool = false,
        captureDeviceId: String? = nil,
        outputDeviceId: String? = nil,
        hostHardwareCorrectionMs: Int = 0,
        remoteControlEnabled: Bool = true,
        tailnetEnabled: Bool = false
    ) {
        self.name = name
        self.port = port
        self.frameMs = frameMs
        self.bufferMs = bufferMs
        self.syncEnabled = syncEnabled
        self.hostPlayback = hostPlayback
        self.captureDeviceId = captureDeviceId
        self.outputDeviceId = outputDeviceId
        self.hostHardwareCorrectionMs = hostHardwareCorrectionMs
        self.remoteControlEnabled = remoteControlEnabled
        self.tailnetEnabled = tailnetEnabled
    }

    public func validate() throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || name.count > 60 {
            throw BroadcastValidationError.invalidName
        }
        if !(1024...65535).contains(port) {
            throw BroadcastValidationError.invalidPort
        }
        if frameMs != 10 && frameMs != 20 {
            throw BroadcastValidationError.invalidFrameMs
        }
        if !(20...200).contains(bufferMs) {
            throw BroadcastValidationError.invalidBufferMs
        }
        if !(-500...1000).contains(hostHardwareCorrectionMs) {
            throw BroadcastValidationError.invalidHostHardwareCorrectionMs
        }
        if hostPlayback && !syncEnabled {
            throw BroadcastValidationError.hostPlaybackRequiresSync
        }
        if hostPlayback {
            let capture = captureDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let output = outputDeviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if capture.isEmpty || output.isEmpty || capture == output {
                throw BroadcastValidationError.hostPlaybackRequiresDistinctDevices
            }
        }
    }

    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("DormCast", isDirectory: true)
    }

    public static var settingsURL: URL {
        appSupportDirectory.appendingPathComponent("settings.json")
    }

    public static var hasSavedSettings: Bool {
        FileManager.default.fileExists(atPath: settingsURL.path)
    }

    public static func load() -> BroadcastOptions {
        let fallback = BroadcastOptions(hostPlayback: true)
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            return fallback
        }
        do {
            let data = try Data(contentsOf: settingsURL)
            var loaded = try JSONDecoder().decode(BroadcastOptions.self, from: data)
            try loaded.validate()
            loaded.frameMs = defaultFrameMs
            loaded.syncEnabled = true
            return loaded
        } catch {
            return fallback
        }
    }

    public func save() throws {
        try validate()
        let dir = Self.settingsURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        let tempURL = Self.settingsURL.appendingPathExtension("tmp")
        try data.write(to: tempURL, options: .atomic)
        if FileManager.default.fileExists(atPath: Self.settingsURL.path) {
            _ = try FileManager.default.replaceItemAt(Self.settingsURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: Self.settingsURL)
        }
    }
}
