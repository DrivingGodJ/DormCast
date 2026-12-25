import CryptoKit
import Foundation

public struct NowPlayingInfo: Codable, Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String
    public var source: String
    public var playing: Bool
    public var coverRevision: String?
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var hasSession: Bool
    public var canPlay: Bool
    public var canPause: Bool
    public var canPrevious: Bool
    public var canNext: Bool
    public var canSeek: Bool
    public var positionAvailable: Bool
    public var positionUpdatedAtUnixMs: Int64

    public static let empty = NowPlayingInfo()

    public init(
        title: String = "",
        artist: String = "",
        album: String = "",
        source: String = "",
        playing: Bool = false,
        coverRevision: String? = nil,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        hasSession: Bool = false,
        canPlay: Bool = false,
        canPause: Bool = false,
        canPrevious: Bool = false,
        canNext: Bool = false,
        canSeek: Bool = false,
        positionAvailable: Bool = false,
        positionUpdatedAtUnixMs: Int64 = 0
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.source = source
        self.playing = playing
        self.coverRevision = coverRevision
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.hasSession = hasSession
        self.canPlay = canPlay
        self.canPause = canPause
        self.canPrevious = canPrevious
        self.canNext = canNext
        self.canSeek = canSeek
        self.positionAvailable = positionAvailable
        self.positionUpdatedAtUnixMs = positionUpdatedAtUnixMs
    }

    public func interpolatedPositionSeconds(nowUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Double {
        guard positionAvailable, durationSeconds.isFinite, durationSeconds > 0 else {
            return 0
        }
        var pos = positionSeconds.isFinite ? max(0, positionSeconds) : 0
        if playing && positionUpdatedAtUnixMs > 0 && nowUnixMs > positionUpdatedAtUnixMs {
            let deltaSec = Double(nowUnixMs - positionUpdatedAtUnixMs) / 1000.0
            if deltaSec > 0 && deltaSec < 43_200 {
                pos += deltaSec
            }
        }
        return min(max(0, pos), durationSeconds)
    }

    // Encode in PascalCase to match upstream C# System.Text.Json and wwwroot/media.js expectations.
    private enum CodingKeys: String, CodingKey {
        case title = "Title"
        case artist = "Artist"
        case album = "Album"
        case source = "Source"
        case playing = "Playing"
        case coverRevision = "CoverRevision"
        case positionSeconds = "PositionSeconds"
        case durationSeconds = "DurationSeconds"
        case hasSession = "HasSession"
        case canPlay = "CanPlay"
        case canPause = "CanPause"
        case canPrevious = "CanPrevious"
        case canNext = "CanNext"
        case canSeek = "CanSeek"
        case positionAvailable = "PositionAvailable"
        case positionUpdatedAtUnixMs = "PositionUpdatedAtUnixMs"
    }

    private enum LowerCodingKeys: String, CodingKey {
        case title, artist, album, source, playing, coverRevision, positionSeconds, durationSeconds, hasSession, canPlay, canPause, canPrevious, canNext, canSeek, positionAvailable, positionUpdatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let pascal = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: LowerCodingKeys.self)

        title = (try? pascal.decode(String.self, forKey: .title)) ?? (try? camel.decode(String.self, forKey: .title)) ?? ""
        artist = (try? pascal.decode(String.self, forKey: .artist)) ?? (try? camel.decode(String.self, forKey: .artist)) ?? ""
        album = (try? pascal.decode(String.self, forKey: .album)) ?? (try? camel.decode(String.self, forKey: .album)) ?? ""
        source = (try? pascal.decode(String.self, forKey: .source)) ?? (try? camel.decode(String.self, forKey: .source)) ?? ""
        playing = (try? pascal.decode(Bool.self, forKey: .playing)) ?? (try? camel.decode(Bool.self, forKey: .playing)) ?? false
        coverRevision = (try? pascal.decodeIfPresent(String.self, forKey: .coverRevision)) ?? (try? camel.decodeIfPresent(String.self, forKey: .coverRevision))
        positionSeconds = (try? pascal.decode(Double.self, forKey: .positionSeconds)) ?? (try? camel.decode(Double.self, forKey: .positionSeconds)) ?? 0
        durationSeconds = (try? pascal.decode(Double.self, forKey: .durationSeconds)) ?? (try? camel.decode(Double.self, forKey: .durationSeconds)) ?? 0
        hasSession = (try? pascal.decode(Bool.self, forKey: .hasSession)) ?? (try? camel.decode(Bool.self, forKey: .hasSession)) ?? false
        canPlay = (try? pascal.decode(Bool.self, forKey: .canPlay)) ?? (try? camel.decode(Bool.self, forKey: .canPlay)) ?? false
        canPause = (try? pascal.decode(Bool.self, forKey: .canPause)) ?? (try? camel.decode(Bool.self, forKey: .canPause)) ?? false
        canPrevious = (try? pascal.decode(Bool.self, forKey: .canPrevious)) ?? (try? camel.decode(Bool.self, forKey: .canPrevious)) ?? false
        canNext = (try? pascal.decode(Bool.self, forKey: .canNext)) ?? (try? camel.decode(Bool.self, forKey: .canNext)) ?? false
        canSeek = (try? pascal.decode(Bool.self, forKey: .canSeek)) ?? (try? camel.decode(Bool.self, forKey: .canSeek)) ?? false
        positionAvailable = (try? pascal.decode(Bool.self, forKey: .positionAvailable)) ?? (try? camel.decode(Bool.self, forKey: .positionAvailable)) ?? false
        if let v = try? pascal.decode(Int64.self, forKey: .positionUpdatedAtUnixMs) {
            positionUpdatedAtUnixMs = v
        } else if let v = try? camel.decode(Int64.self, forKey: .positionUpdatedAtUnixMs) {
            positionUpdatedAtUnixMs = v
        } else if let d = (try? pascal.decode(Double.self, forKey: .positionUpdatedAtUnixMs)) ?? (try? camel.decode(Double.self, forKey: .positionUpdatedAtUnixMs)), d.isFinite {
            positionUpdatedAtUnixMs = Int64(d)
        } else {
            positionUpdatedAtUnixMs = 0
        }
    }
}

public struct CoverImage: Equatable, Sendable {
    public static let maxByteCount = 2 * 1024 * 1024

    public let revision: String
    public let contentType: String
    public let data: Data

    public init(revision: String, contentType: String, data: Data) {
        self.revision = revision
        self.contentType = contentType
        self.data = data
    }

    public init?(data: Data) {
        guard !data.isEmpty, data.count <= Self.maxByteCount, let mime = Self.detectMimeType(data) else {
            return nil
        }
        self.revision = Self.makeRevision(for: data)
        self.contentType = mime
        self.data = data
    }

    public static func makeRevision(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func detectMimeType(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            return "image/png"
        }
        if bytes.count >= 12,
           Array(bytes[0..<4]) == Array("RIFF".utf8),
           Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return "image/webp"
        }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) {
            return "image/gif"
        }
        return nil
    }
}

public struct HostVolumeState: Codable, Equatable, Sendable {
    public var available: Bool
    public var level: Float
    public var muted: Bool
    public var deviceName: String?

    public static let unavailable = HostVolumeState(available: false, level: 0.5, muted: false, deviceName: nil)

    public init(available: Bool = false, level: Float = 0.5, muted: Bool = false, deviceName: String? = nil) {
        self.available = available
        self.level = level
        self.muted = muted
        self.deviceName = deviceName
    }

    private enum CodingKeys: String, CodingKey {
        case available = "Available"
        case level = "Level"
        case muted = "Muted"
        case deviceName = "DeviceName"
    }

    private enum LowerCodingKeys: String, CodingKey {
        case available, level, muted, deviceName
    }

    public init(from decoder: Decoder) throws {
        let pascal = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: LowerCodingKeys.self)

        available = (try? pascal.decode(Bool.self, forKey: .available)) ?? (try? camel.decode(Bool.self, forKey: .available)) ?? false
        level = (try? pascal.decode(Float.self, forKey: .level)) ?? (try? camel.decode(Float.self, forKey: .level)) ?? 0.5
        muted = (try? pascal.decode(Bool.self, forKey: .muted)) ?? (try? camel.decode(Bool.self, forKey: .muted)) ?? false
        deviceName = (try? pascal.decodeIfPresent(String.self, forKey: .deviceName)) ?? (try? camel.decodeIfPresent(String.self, forKey: .deviceName))
    }
}

public struct HostControlState: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var volume: HostVolumeState

    public static let disabled = HostControlState(enabled: false, volume: HostVolumeState(available: false, level: 0.5, muted: false, deviceName: nil))

    public init(enabled: Bool = false, volume: HostVolumeState = .unavailable) {
        self.enabled = enabled
        self.volume = volume
    }

    private enum CodingKeys: String, CodingKey {
        case enabled = "Enabled"
        case volume = "Volume"
    }

    private enum LowerCodingKeys: String, CodingKey {
        case enabled, volume
    }

    public init(from decoder: Decoder) throws {
        let pascal = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: LowerCodingKeys.self)

        enabled = (try? pascal.decode(Bool.self, forKey: .enabled)) ?? (try? camel.decode(Bool.self, forKey: .enabled)) ?? false
        volume = (try? pascal.decode(HostVolumeState.self, forKey: .volume)) ?? (try? camel.decode(HostVolumeState.self, forKey: .volume)) ?? .unavailable
    }
}

public enum HostControlAction: String, Codable, Sendable {
    case play
    case pause
    case toggle
    case previous
    case next
    case seek
    case volume
    case volumeStep = "volume-step"
    case mute
    case muteToggle = "mute-toggle"
}

public struct HostControlResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var action: String
    public var message: String?
    public var state: HostControlState?
    public var nowPlaying: NowPlayingInfo?

    public init(
        ok: Bool,
        action: String,
        message: String? = nil,
        state: HostControlState? = nil,
        nowPlaying: NowPlayingInfo? = nil
    ) {
        self.ok = ok
        self.action = action
        self.message = message
        self.state = state
        self.nowPlaying = nowPlaying
    }
}
