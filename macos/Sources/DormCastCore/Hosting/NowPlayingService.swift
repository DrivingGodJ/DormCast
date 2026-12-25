import AppKit
import ApplicationServices
import CryptoKit
import Foundation

public enum MediaKeySender {
    public static let nxKeyTypePlay: Int = 16
    public static let nxKeyTypeNext: Int = 17
    public static let nxKeyTypePrevious: Int = 18

    public static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    public static func send(action: String) -> (sent: Bool, accessibilityMissing: Bool) {
        let keyCode: Int?
        switch action {
        case "play", "pause", "toggle":
            keyCode = nxKeyTypePlay
        case "next":
            keyCode = nxKeyTypeNext
        case "previous":
            keyCode = nxKeyTypePrevious
        default:
            keyCode = nil
        }
        guard let keyCode else { return (false, false) }

        let trusted = isAccessibilityGranted
        let keyDownOk = postSystemKey(keyCode: keyCode, isDown: true)
        let keyUpOk = postSystemKey(keyCode: keyCode, isDown: false)
        return (keyDownOk && keyUpOk, !trusted)
    }

    private static func postSystemKey(keyCode: Int, isDown: Bool) -> Bool {
        let flagsValue: UInt = isDown ? 0x0a00 : 0x0b00
        let stateByte = isDown ? 0x0a : 0x0b
        let data1 = (keyCode << 16) | (stateByte << 8)
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: flagsValue),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        ), let cgEvent = event.cgEvent else {
            return false
        }
        cgEvent.post(tap: .cghidEventTap)
        return true
    }
}

public final class NowPlayingService: NowPlayingProviderProtocol, @unchecked Sendable {
    private enum KnownPlayer: String, CaseIterable {
        case appleMusic = "com.apple.Music"
        case spotify = "com.spotify.client"
        case neteaseMusic = "com.netease.163music"
        case qqMusic = "com.tencent.QQMusic"
        case vox = "com.coppertino.Vox"
        case iina = "com.colliderli.iina"
        case vlc = "org.videolan.vlc"

        var supportsAppleScriptQuery: Bool {
            switch self {
            case .appleMusic, .spotify, .vox, .vlc:
                return true
            case .neteaseMusic, .qqMusic, .iina:
                return false
            }
        }

        var supportsAppleScriptControl: Bool {
            switch self {
            case .appleMusic, .spotify, .vox, .vlc:
                return true
            case .neteaseMusic, .qqMusic, .iina:
                return false
            }
        }

        var supportsAppleScriptSeek: Bool {
            supportsAppleScriptControl
        }
    }

    private struct PolledSession {
        var info: NowPlayingInfo
        var coverData: Data?
        var coverURL: URL?
        var player: KnownPlayer?
        var isMediaRemote: Bool
    }

    private let stateLock = NSLock()
    private let controlActorLock = AsyncSemaphore(value: 1)
    private let refreshSignal = AsyncSignal()
    private let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()

    private var _current: NowPlayingInfo = .empty
    private var _cover: CoverImage?
    private var _lastCoverURL: URL?
    private var _lastSourceId: String?
    private var _lastWasMediaRemote: Bool = false
    private var _onChanged: (@Sendable (NowPlayingInfo) -> Void)?
    private var _pollTask: Task<Void, Never>?
    private var _followUpTask: Task<Void, Never>?
    private var _stopped = false

    public init() {}

    deinit {
        _pollTask?.cancel()
        _followUpTask?.cancel()
        urlSession.invalidateAndCancel()
    }

    public var current: NowPlayingInfo {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _current
    }

    public var onChanged: (@Sendable (NowPlayingInfo) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onChanged
        }
        set {
            stateLock.lock()
            _onChanged = newValue
            stateLock.unlock()
        }
    }

    public func cover(revision: String) -> CoverImage? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let cover = _cover, cover.revision == revision else { return nil }
        return cover
    }

    public func start() {
        stateLock.lock()
        if _pollTask != nil {
            stateLock.unlock()
            return
        }
        _stopped = false
        _pollTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.pollLoop()
        }
        stateLock.unlock()
    }

    public func stop() async {
        let (pollTask, followUpTask): (Task<Void, Never>?, Task<Void, Never>?) = stateLock.withLock {
            _stopped = true
            let p = _pollTask
            let f = _followUpTask
            _pollTask = nil
            _followUpTask = nil
            return (p, f)
        }

        followUpTask?.cancel()
        pollTask?.cancel()
        await refreshSignal.signal()
        _ = await pollTask?.result
    }

    public func triggerRefresh() {
        Task {
            await refreshSignal.signal()
        }
    }

    public func control(action: String, positionSeconds: Double? = nil) async -> HostControlResult {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["play", "pause", "toggle", "previous", "next", "seek"].contains(normalized) else {
            return HostControlResult(ok: false, action: normalized, message: "不支持的播放控制指令")
        }

        let acquired = await controlActorLock.wait(timeoutSeconds: 2.0)
        guard acquired else {
            return HostControlResult(ok: false, action: normalized, message: "主机正在处理上一条控制指令")
        }
        return await withControlLockReleased {
            await executeControlLocked(normalized: normalized, positionSeconds: positionSeconds)
        }
    }

    private func withControlLockReleased(_ body: () async -> HostControlResult) async -> HostControlResult {
        let result = await body()
        await controlActorLock.signal()
        return result
    }

    private func executeControlLocked(normalized: String, positionSeconds: Double?) async -> HostControlResult {
        if normalized == "seek" {
            return await executeSeekLocked(positionSeconds: positionSeconds)
        }

        let target = resolveControlTarget()
        if let player = target.player, player.supportsAppleScriptControl {
            let currentlyPlaying = current.source == player.rawValue ? current.playing : nil
            if normalized == "play", currentlyPlaying == true {
                scheduleFollowUpRefresh()
                return HostControlResult(ok: true, action: normalized, message: "主机已在播放")
            }
            if normalized == "pause", currentlyPlaying == false {
                scheduleFollowUpRefresh()
                return HostControlResult(ok: true, action: normalized, message: "主机已暂停")
            }

            if await executeAppleScriptControl(player: player, action: normalized) {
                scheduleFollowUpRefresh()
                return HostControlResult(ok: true, action: normalized)
            }
        }

        let effectiveCommand = (!current.hasSession && (normalized == "play" || normalized == "pause"))
            ? "toggle"
            : normalized

        if target.useMediaRemote, MediaRemoteBridge.shared.sendCommand(action: effectiveCommand) {
            scheduleFollowUpRefresh()
            return HostControlResult(ok: true, action: normalized)
        }

        let playingNow = current.playing
        let canFallbackKey: Bool
        switch effectiveCommand {
        case "play":
            canFallbackKey = !current.hasSession || !playingNow
        case "pause":
            canFallbackKey = !current.hasSession || playingNow
        default:
            canFallbackKey = true
        }

        if canFallbackKey {
            let keyResult = MediaKeySender.send(action: effectiveCommand)
            if keyResult.sent {
                if keyResult.accessibilityMissing {
                    return HostControlResult(
                        ok: true,
                        action: normalized,
                        message: "已尝试发送系统媒体键（若无响应，请在系统设置 -> 隐私与安全性 -> 辅助功能中授权 DormCast）"
                    )
                }
                scheduleFollowUpRefresh()
                return HostControlResult(ok: true, action: normalized, message: "已发送系统媒体键")
            }
            if keyResult.accessibilityMissing {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "缺少辅助功能权限，无法向系统发送媒体键"
                )
            }
        }

        return HostControlResult(ok: false, action: normalized, message: "当前播放器不支持此操作或未检测到活动播放器")
    }

    private func executeSeekLocked(positionSeconds: Double?) async -> HostControlResult {
        guard let rawPosition = positionSeconds, rawPosition.isFinite, rawPosition >= 0 else {
            return HostControlResult(ok: false, action: "seek", message: "进度数值无效")
        }

        let snapshot = current
        guard snapshot.hasSession, snapshot.positionAvailable, snapshot.canSeek, snapshot.durationSeconds > 0.5 else {
            return HostControlResult(ok: false, action: "seek", message: "当前播放器不支持拖动进度")
        }

        let clampedPosition = min(max(0, rawPosition), snapshot.durationSeconds)
        let target = resolveControlTarget()
        var succeeded = false

        if let player = target.player, player.supportsAppleScriptSeek {
            succeeded = await executeAppleScriptSeek(player: player, positionSeconds: clampedPosition)
        } else if target.useMediaRemote {
            succeeded = MediaRemoteBridge.shared.setElapsedTime(clampedPosition)
        }

        guard succeeded else {
            return HostControlResult(ok: false, action: "seek", message: "当前播放器不支持拖动进度")
        }

        let updatedInfo: NowPlayingInfo = stateLock.withLock {
            _current.positionSeconds = clampedPosition
            _current.positionUpdatedAtUnixMs = Self.currentUnixMs()
            return _current
        }
        scheduleFollowUpRefresh()
        return HostControlResult(ok: true, action: "seek", nowPlaying: updatedInfo)
    }

    // MARK: - Polling

    private func pollLoop() async {
        var lastCoverCheck = Date.distantPast
        while !Task.isCancelled {
            let isStopped = stateLock.withLock { _stopped }
            if isStopped { break }

            let previous = current
            if let polled = await queryActiveSession(previous: previous, lastCoverCheck: &lastCoverCheck) {
                let changed = hasVisibleChange(previous, polled.info)
                let callback: (@Sendable (NowPlayingInfo) -> Void)? = stateLock.withLock {
                    _current = polled.info
                    if !polled.info.source.isEmpty {
                        _lastSourceId = polled.info.source
                    }
                    _lastWasMediaRemote = polled.isMediaRemote
                    return _onChanged
                }

                if changed {
                    callback?(polled.info)
                }
            } else {
                let callback: (@Sendable (NowPlayingInfo) -> Void)? = stateLock.withLock {
                    _cover = nil
                    _lastCoverURL = nil
                    _current = .empty
                    return _onChanged
                }

                if hasVisibleChange(previous, .empty) {
                    callback?(.empty)
                }
            }

            await refreshSignal.wait(timeoutSeconds: 2.0)
        }
    }

    private func scheduleFollowUpRefresh() {
        let task = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            self?.triggerRefresh()
            try? await Task.sleep(nanoseconds: 550_000_000)
            self?.triggerRefresh()
        }
        stateLock.lock()
        _followUpTask?.cancel()
        _followUpTask = task
        stateLock.unlock()
    }

    private func queryActiveSession(previous: NowPlayingInfo, lastCoverCheck: inout Date) async -> PolledSession? {
        let runningBundleIds = Set(
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier }
        )

        let queryablePlayers = KnownPlayer.allCases.filter {
            $0.supportsAppleScriptQuery && runningBundleIds.contains($0.rawValue)
        }

        var candidates: [PolledSession] = []
        for player in queryablePlayers {
            if let session = await queryAppleScriptPlayer(player) {
                candidates.append(session)
            }
        }

        // Also probe MediaRemote when available (covers NetEase, QQMusic, IINA, browsers, etc.)
        if let mrSession = await queryMediaRemoteSession(runningBundleIds: runningBundleIds) {
            candidates.append(mrSession)
        } else if let nonScriptable = queryNonScriptablePlayerSession(runningBundleIds: runningBundleIds) {
            candidates.append(nonScriptable)
        }

        guard let selected = selectBestCandidate(from: candidates) else {
            return nil
        }

        var info = selected.info
        let metadataChanged =
            info.title != previous.title ||
            info.artist != previous.artist ||
            info.album != previous.album ||
            info.source != previous.source

        let (cachedCover, cachedURL): (CoverImage?, URL?) = stateLock.withLock {
            (_cover, _lastCoverURL)
        }

        var resolvedCover = metadataChanged ? nil : cachedCover
        let shouldRefreshCover = metadataChanged ||
            resolvedCover == nil ||
            (selected.coverURL != nil && selected.coverURL != cachedURL) ||
            Date().timeIntervalSince(lastCoverCheck) > 30

        if shouldRefreshCover {
            lastCoverCheck = Date()
            if let raw = selected.coverData, let normalized = normalizeCoverImage(raw) {
                resolvedCover = normalized
            } else if let url = selected.coverURL, let fetched = await fetchRemoteArtwork(url: url) {
                resolvedCover = fetched
            } else if selected.player == .appleMusic, metadataChanged || resolvedCover == nil {
                if let artData = await fetchAppleMusicArtworkData(), let normalized = normalizeCoverImage(artData) {
                    resolvedCover = normalized
                }
            }
        }

        stateLock.withLock {
            _cover = resolvedCover
            _lastCoverURL = selected.coverURL
        }

        info.coverRevision = resolvedCover?.revision
        return PolledSession(
            info: info,
            coverData: resolvedCover?.data,
            coverURL: selected.coverURL,
            player: selected.player,
            isMediaRemote: selected.isMediaRemote
        )
    }

    private func selectBestCandidate(from candidates: [PolledSession]) -> PolledSession? {
        if let playing = candidates.first(where: { $0.info.playing && !$0.isMediaRemote }) {
            return playing
        }
        if let playing = candidates.first(where: { $0.info.playing }) {
            return playing
        }

        let lastSource: String? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _lastSourceId
        }()
        if let lastSource,
           let matched = candidates.first(where: { $0.info.source.caseInsensitiveCompare(lastSource) == .orderedSame }) {
            return matched
        }

        return candidates.first(where: { !$0.info.title.isEmpty }) ?? candidates.first
    }

    private func resolveControlTarget() -> (player: KnownPlayer?, useMediaRemote: Bool) {
        let runningBundleIds = Set(
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier }
        )

        let currentSource = current.source
        if !currentSource.isEmpty,
           let player = KnownPlayer(rawValue: currentSource),
           runningBundleIds.contains(player.rawValue) {
            return (player, _lastWasMediaRemote)
        }

        let lastSource: String? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _lastSourceId
        }()
        if let lastSource,
           let player = KnownPlayer(rawValue: lastSource),
           runningBundleIds.contains(player.rawValue) {
            return (player, _lastWasMediaRemote)
        }

        for player in KnownPlayer.allCases where runningBundleIds.contains(player.rawValue) {
            return (player, !player.supportsAppleScriptControl)
        }

        return (nil, _lastWasMediaRemote)
    }

    // MARK: - AppleScript Queries & Control

    private func queryAppleScriptPlayer(_ player: KnownPlayer) async -> PolledSession? {
        let script: String
        switch player {
        case .appleMusic:
            script = """
            tell application id "com.apple.Music"
                if not running then return ""
                set st to player state as string
                if st is "stopped" then return "STOPPED"
                set tName to ""
                set tArtist to ""
                set tAlbum to ""
                set tPos to 0
                set tDur to 0
                try
                    set tName to name of current track
                    set tArtist to artist of current track
                    set tAlbum to album of current track
                    set tPos to player position
                    set tDur to duration of current track
                end try
                return st & "\n" & tName & "\n" & tArtist & "\n" & tAlbum & "\n" & (tPos as string) & "\n" & (tDur as string)
            end tell
            """
        case .spotify:
            script = """
            tell application id "com.spotify.client"
                if not running then return ""
                set st to player state as string
                if st is "stopped" then return "STOPPED"
                set tName to ""
                set tArtist to ""
                set tAlbum to ""
                set tPos to 0
                set tDur to 0
                set tArtUrl to ""
                try
                    set tName to name of current track
                    set tArtist to artist of current track
                    set tAlbum to album of current track
                    set tPos to player position
                    set tDur to duration of current track
                    set tArtUrl to artwork url of current track
                end try
                return st & "\n" & tName & "\n" & tArtist & "\n" & tAlbum & "\n" & (tPos as string) & "\n" & (tDur as string) & "\n" & tArtUrl
            end tell
            """
        case .vox:
            script = """
            tell application id "com.coppertino.Vox"
                if not running then return ""
                set st to player state
                set stStr to "paused"
                if st is 1 then set stStr to "playing"
                set tName to ""
                set tArtist to ""
                set tAlbum to ""
                set tPos to 0
                set tDur to 0
                try
                    set tName to track
                    set tArtist to artist
                    set tAlbum to album
                    set tPos to currentTime
                    set tDur to totalTime
                end try
                if tName is "" then return "STOPPED"
                return stStr & "\n" & tName & "\n" & tArtist & "\n" & tAlbum & "\n" & (tPos as string) & "\n" & (tDur as string)
            end tell
            """
        case .vlc:
            script = """
            tell application id "org.videolan.vlc"
                if not running then return ""
                set isPlaying to playing
                set stStr to "paused"
                if isPlaying then set stStr to "playing"
                set tName to ""
                set tPos to 0
                set tDur to 0
                try
                    set tName to name of current item
                    set tPos to current time
                    set tDur to duration of current item
                end try
                if tName is "" then return "STOPPED"
                return stStr & "\n" & tName & "\n\n\n" & (tPos as string) & "\n" & (tDur as string)
            end tell
            """
        case .neteaseMusic, .qqMusic, .iina:
            return nil
        }

        guard let rawOutput = await runOsascript(script, timeoutSeconds: 2.0) else {
            return nil
        }
        let trimmed = rawOutput.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, trimmed != "STOPPED" else {
            return nil
        }

        let lines = rawOutput.components(separatedBy: "\n")
        guard !lines.isEmpty else { return nil }
        let stateStr = lines[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isPlaying = stateStr == "playing"
        let title = sanitizeText(lines.count > 1 ? lines[1] : "")
        let artist = sanitizeText(lines.count > 2 ? lines[2] : "")
        let album = sanitizeText(lines.count > 3 ? lines[3] : "")
        var pos = max(0, Double(lines.count > 4 ? lines[4].replacingOccurrences(of: ",", with: ".") : "") ?? 0)
        var dur = max(0, Double(lines.count > 5 ? lines[5].replacingOccurrences(of: ",", with: ".") : "") ?? 0)
        if player == .spotify, dur > 1000 {
            dur /= 1000.0
        }
        if dur > 0 {
            pos = min(pos, dur)
        }
        let positionAvailable = dur > 0.5 && pos.isFinite && dur.isFinite
        let canSeek = positionAvailable && player.supportsAppleScriptSeek
        let updatedAtUnixMs: Int64 = positionAvailable ? Self.currentUnixMs() : 0
        let coverURLString = lines.count > 6 ? lines[6].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let coverURL = URL(string: coverURLString)

        let hasContent = !title.isEmpty || isPlaying
        guard hasContent else { return nil }

        let info = NowPlayingInfo(
            title: title,
            artist: artist,
            album: album,
            source: player.rawValue,
            playing: isPlaying,
            coverRevision: nil,
            positionSeconds: positionAvailable ? pos : 0,
            durationSeconds: positionAvailable ? dur : 0,
            hasSession: true,
            canPlay: true,
            canPause: true,
            canPrevious: true,
            canNext: true,
            canSeek: canSeek,
            positionAvailable: positionAvailable,
            positionUpdatedAtUnixMs: updatedAtUnixMs
        )
        return PolledSession(info: info, coverData: nil, coverURL: coverURL, player: player, isMediaRemote: false)
    }

    private func fetchAppleMusicArtworkData() async -> Data? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dormcast-art-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let escapedPath = tempURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application id "com.apple.Music"
            if not running then return "0"
            try
                if (count of artworks of current track) is 0 then return "0"
                set artBytes to raw data of artwork 1 of current track
                set outFile to open for access POSIX file "\(escapedPath)" with write permission
                set eof outFile to 0
                write artBytes to outFile
                close access outFile
                return "1"
            on error
                try
                    close access POSIX file "\(escapedPath)"
                end try
                return "0"
            end try
        end tell
        """
        guard let output = await runOsascript(script, timeoutSeconds: 2.5),
              output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" else {
            return nil
        }
        return try? Data(contentsOf: tempURL)
    }

    private func executeAppleScriptControl(player: KnownPlayer, action: String) async -> Bool {
        let command: String
        switch (player, action) {
        case (.appleMusic, "play"), (.spotify, "play"), (.vox, "play"):
            command = "play"
        case (.appleMusic, "pause"), (.spotify, "pause"), (.vox, "pause"):
            command = "pause"
        case (.appleMusic, "toggle"), (.spotify, "toggle"), (.vox, "toggle"):
            command = "playpause"
        case (.appleMusic, "previous"), (.spotify, "previous"), (.vox, "previous"):
            command = "previous track"
        case (.appleMusic, "next"), (.spotify, "next"), (.vox, "next"):
            command = "next track"
        case (.vlc, "play"), (.vlc, "pause"), (.vlc, "toggle"):
            command = "play"
        case (.vlc, "previous"):
            command = "previous"
        case (.vlc, "next"):
            command = "next"
        default:
            return false
        }

        let script = """
        tell application id "\(player.rawValue)"
            if not running then return "0"
            \(command)
            return "1"
        end tell
        """
        let output = await runOsascript(script, timeoutSeconds: 2.5)
        return output?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    private func executeAppleScriptSeek(player: KnownPlayer, positionSeconds: Double) async -> Bool {
        let posix = Locale(identifier: "en_US_POSIX")
        let formatted = String(format: "%.3f", locale: posix, positionSeconds)
        let command: String
        switch player {
        case .appleMusic, .spotify:
            command = "set player position to \(formatted)"
        case .vox:
            command = "set currentTime to \(formatted)"
        case .vlc:
            command = "set current time to \(Int(positionSeconds.rounded()))"
        case .neteaseMusic, .qqMusic, .iina:
            return false
        }

        let script = """
        tell application id "\(player.rawValue)"
            if not running then return "0"
            try
                \(command)
                return "1"
            on error
                return "0"
            end try
        end tell
        """
        let output = await runOsascript(script, timeoutSeconds: 2.5)
        return output?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    private func runOsascript(_ script: String, timeoutSeconds: TimeInterval) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            let resumeGate = NSLock()
            var resumed = false
            let finish: (String?) -> Void = { value in
                resumeGate.lock()
                let shouldResume = !resumed
                resumed = true
                resumeGate.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if process.isRunning {
                    process.terminate()
                }
                finish(nil)
            }
            timer.resume()

            process.terminationHandler = { proc in
                timer.cancel()
                guard proc.terminationStatus == 0 else {
                    finish(nil)
                    return
                }
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                finish(String(data: data, encoding: .utf8))
            }

            do {
                try process.run()
            } catch {
                timer.cancel()
                finish(nil)
            }
        }
    }

    private func queryNonScriptablePlayerSession(runningBundleIds: Set<String>) -> PolledSession? {
        let nonScriptable = KnownPlayer.allCases.filter {
            !$0.supportsAppleScriptQuery && runningBundleIds.contains($0.rawValue)
        }
        guard !nonScriptable.isEmpty else { return nil }

        // Do not infer playing state via CoreAudio output polling when metadata/MediaRemote
        // is unavailable; report hasSession=false so play/pause stays an instant toggle.
        var best: PolledSession?
        for player in nonScriptable {
            let metadata = extractTrackMetadataFromUI(for: player)
            let parsedTitle = (metadata.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let info = NowPlayingInfo(
                title: parsedTitle,
                artist: metadata.artist ?? "",
                album: "",
                source: player.rawValue,
                playing: false,
                coverRevision: nil,
                positionSeconds: 0,
                durationSeconds: 0,
                hasSession: false,
                canPlay: true,
                canPause: true,
                canPrevious: true,
                canNext: true,
                canSeek: false,
                positionAvailable: false,
                positionUpdatedAtUnixMs: 0
            )
            let candidate = PolledSession(
                info: info,
                coverData: nil,
                coverURL: nil,
                player: player,
                isMediaRemote: true
            )
            if !parsedTitle.isEmpty {
                return candidate
            }
            if best == nil {
                best = candidate
            }
        }
        return best
    }

    private func displayName(for player: KnownPlayer) -> String {
        switch player {
        case .appleMusic: return "Apple Music"
        case .spotify: return "Spotify"
        case .neteaseMusic: return "网易云音乐"
        case .qqMusic: return "QQ 音乐"
        case .vox: return "VOX"
        case .iina: return "IINA"
        case .vlc: return "VLC"
        }
    }

    private func extractTrackMetadataFromUI(for player: KnownPlayer) -> (title: String?, artist: String?) {
        let genericNames: Set<String> = [
            "网易云音乐", "neteasemusic", "netease cloud music",
            "qq音乐", "qqmusic", "iina", "desktoplyrics", "桌面歌词", ""
        ]

        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: player.rawValue)
        guard let app = apps.first else { return (nil, nil) }
        let pid = app.processIdentifier

        if AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(pid)

            // 1. Check menu bar status item (e.g. NetEase menu bar lyric/track display)
            var extrasRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, "AXExtrasMenuBar" as CFString, &extrasRef) == .success,
               let extrasBar = extrasRef {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(extrasBar as! AXUIElement, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children {
                        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                            var strRef: CFTypeRef?
                            if AXUIElementCopyAttributeValue(child, attr as CFString, &strRef) == .success,
                               let raw = strRef as? String {
                                let cleaned = sanitizeText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !cleaned.isEmpty, !genericNames.contains(cleaned.lowercased()) {
                                    return splitTrackAndArtist(cleaned)
                                }
                            }
                        }
                    }
                }
            }

            // 2. Check AXWindows titles
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement] {
                for window in windows {
                    var titleRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
                       let raw = titleRef as? String {
                        let cleaned = sanitizeText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty, !genericNames.contains(cleaned.lowercased()) {
                            return splitTrackAndArtist(cleaned)
                        }
                    }
                }
                // 3. Scan bounded depth for "Title - Artist" static text in main window
                if let mainWindow = windows.first,
                   let found = findTrackTextInAXTree(element: mainWindow, depth: 0, maxDepth: 6, genericNames: genericNames) {
                    return splitTrackAndArtist(found)
                }
            }
        }

        // 4. Fallback: CGWindowList window name for the player's PID
        if let wins = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for w in wins {
                guard let ownerPid = w[kCGWindowOwnerPID as String] as? Int32, ownerPid == pid,
                      let rawName = w[kCGWindowName as String] as? String else {
                    continue
                }
                let cleaned = sanitizeText(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty, !genericNames.contains(cleaned.lowercased()) {
                    return splitTrackAndArtist(cleaned)
                }
            }
        }

        return (nil, nil)
    }

    private func findTrackTextInAXTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        genericNames: Set<String>
    ) -> String? {
        guard depth <= maxDepth else { return nil }

        var roleRef: CFTypeRef?
        let role = (AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? (roleRef as? String ?? "")
            : ""

        if role == kAXStaticTextRole as String {
            for attr in [kAXValueAttribute, kAXTitleAttribute] {
                var textRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, attr as CFString, &textRef) == .success,
                   let raw = textRef as? String {
                    let cleaned = sanitizeText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.contains(" - "),
                       cleaned.count >= 5,
                       cleaned.count <= 140,
                       !genericNames.contains(cleaned.lowercased()) {
                        return cleaned
                    }
                }
            }
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children.prefix(40) {
            if let hit = findTrackTextInAXTree(element: child, depth: depth + 1, maxDepth: maxDepth, genericNames: genericNames) {
                return hit
            }
        }
        return nil
    }

    private func splitTrackAndArtist(_ raw: String) -> (title: String?, artist: String?) {
        let separators = [" - ", " — ", " / "]
        for sep in separators {
            if let range = raw.range(of: sep) {
                let left = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    return (left, right)
                }
            }
        }
        return (raw, nil)
    }

    // MARK: - MediaRemote Fallback

    private func queryMediaRemoteSession(runningBundleIds: Set<String>) async -> PolledSession? {
        guard let snapshot = await MediaRemoteBridge.shared.fetchNowPlaying(timeoutSeconds: 1.0) else {
            return nil
        }
        let title = sanitizeText(snapshot.title)
        let artist = sanitizeText(snapshot.artist)
        let album = sanitizeText(snapshot.album)
        guard !title.isEmpty || snapshot.isPlaying else {
            return nil
        }

        let sourceId: String
        if let bundleId = snapshot.bundleIdentifier, !bundleId.isEmpty {
            sourceId = sanitizeText(bundleId)
        } else if let known = KnownPlayer.allCases.first(where: { !$0.supportsAppleScriptQuery && runningBundleIds.contains($0.rawValue) }) {
            sourceId = known.rawValue
        } else {
            sourceId = "com.apple.MediaRemote"
        }

        let dur = max(0, snapshot.duration)
        var pos = max(0, snapshot.elapsedTime)
        if snapshot.isPlaying, let ts = snapshot.timestamp {
            let rate = snapshot.playbackRate > 0 ? snapshot.playbackRate : 1.0
            let delta = Date().timeIntervalSince(ts) * rate
            if delta > 0 && delta < 43_200 {
                pos += delta
            }
        }
        if dur > 0 {
            pos = min(pos, dur)
        }
        let positionAvailable = dur > 0.5 && pos.isFinite && dur.isFinite
        let canSeek = positionAvailable && MediaRemoteBridge.shared.supportsSeek
        let updatedAtUnixMs: Int64 = positionAvailable ? Self.currentUnixMs() : 0

        let info = NowPlayingInfo(
            title: title,
            artist: artist,
            album: album,
            source: sourceId,
            playing: snapshot.isPlaying,
            coverRevision: nil,
            positionSeconds: positionAvailable ? pos : 0,
            durationSeconds: positionAvailable ? dur : 0,
            hasSession: true,
            canPlay: true,
            canPause: true,
            canPrevious: true,
            canNext: true,
            canSeek: canSeek,
            positionAvailable: positionAvailable,
            positionUpdatedAtUnixMs: updatedAtUnixMs
        )
        return PolledSession(
            info: info,
            coverData: snapshot.artworkData,
            coverURL: nil,
            player: KnownPlayer(rawValue: sourceId),
            isMediaRemote: true
        )
    }

    // MARK: - Artwork & Helpers

    private func fetchRemoteArtwork(url: URL) async -> CoverImage? {
        guard url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" else {
            return nil
        }
        do {
            let (data, response) = try await urlSession.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  data.count <= CoverImage.maxByteCount else {
                return nil
            }
            return normalizeCoverImage(data)
        } catch {
            return nil
        }
    }

    private func normalizeCoverImage(_ raw: Data) -> CoverImage? {
        guard !raw.isEmpty else { return nil }
        if raw.count <= CoverImage.maxByteCount, let direct = CoverImage(data: raw) {
            return direct
        }
        guard let rep = NSBitmapImageRep(data: raw) else {
            return nil
        }
        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]),
           let image = CoverImage(data: jpeg) {
            return image
        }
        if let png = rep.representation(using: .png, properties: [:]),
           let image = CoverImage(data: png) {
            return image
        }
        return nil
    }

    private func sanitizeText(_ value: String?) -> String {
        guard let value else { return "" }
        let scalars = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(scalars)).prefix(240))
    }

    private static func currentUnixMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private func hasVisibleChange(_ a: NowPlayingInfo, _ b: NowPlayingInfo) -> Bool {
        if a.title != b.title ||
            a.artist != b.artist ||
            a.album != b.album ||
            a.source != b.source ||
            a.playing != b.playing ||
            a.coverRevision != b.coverRevision ||
            a.hasSession != b.hasSession ||
            a.canPlay != b.canPlay ||
            a.canPause != b.canPause ||
            a.canPrevious != b.canPrevious ||
            a.canNext != b.canNext ||
            a.canSeek != b.canSeek ||
            a.positionAvailable != b.positionAvailable ||
            abs(a.durationSeconds - b.durationSeconds) >= 0.5 {
            return true
        }
        if a.positionAvailable && b.positionAvailable {
            let nowMs = b.positionUpdatedAtUnixMs > 0 ? b.positionUpdatedAtUnixMs : Self.currentUnixMs()
            let expectedA = a.interpolatedPositionSeconds(nowUnixMs: nowMs)
            let actualB = b.interpolatedPositionSeconds(nowUnixMs: nowMs)
            if abs(expectedA - actualB) >= 1.5 {
                return true
            }
        }
        return false
    }
}

// MARK: - Dynamic MediaRemote Bridge (Zero Private Symbol Linking)

private final class MediaRemoteBridge: @unchecked Sendable {
    static let shared = MediaRemoteBridge()

    struct Snapshot {
        var title: String = ""
        var artist: String = ""
        var album: String = ""
        var elapsedTime: Double = 0
        var duration: Double = 0
        var playbackRate: Double = 0
        var timestamp: Date?
        var isPlaying: Bool = false
        var artworkData: Data?
        var bundleIdentifier: String?
    }

    private typealias GetNowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping @convention(block) (CFDictionary?) -> Void) -> Void
    private typealias GetIsPlayingFn = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
    private typealias GetPIDFn = @convention(c) (DispatchQueue, @escaping @convention(block) (Int32) -> Void) -> Void
    private typealias SendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool
    private typealias SetElapsedTimeFn = @convention(c) (Double) -> Void

    private let handle: UnsafeMutableRawPointer?
    private let getNowPlayingInfo: GetNowPlayingInfoFn?
    private let getIsPlaying: GetIsPlayingFn?
    private let getPID: GetPIDFn?
    private let sendCommandFn: SendCommandFn?
    private let setElapsedTimeFn: SetElapsedTimeFn?
    private let queue = DispatchQueue(label: "com.dormcast.mediaremote", qos: .utility)

    var supportsSeek: Bool {
        setElapsedTimeFn != nil
    }

    private init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        let opened = dlopen(path, RTLD_LAZY)
        self.handle = opened
        if let opened {
            self.getNowPlayingInfo = unsafeBitCast(dlsym(opened, "MRMediaRemoteGetNowPlayingInfo"), to: GetNowPlayingInfoFn?.self)
            self.getIsPlaying = unsafeBitCast(dlsym(opened, "MRMediaRemoteGetNowPlayingApplicationIsPlaying"), to: GetIsPlayingFn?.self)
            self.getPID = unsafeBitCast(dlsym(opened, "MRMediaRemoteGetNowPlayingApplicationPID"), to: GetPIDFn?.self)
            self.sendCommandFn = unsafeBitCast(dlsym(opened, "MRMediaRemoteSendCommand"), to: SendCommandFn?.self)
            self.setElapsedTimeFn = unsafeBitCast(dlsym(opened, "MRMediaRemoteSetElapsedTime"), to: SetElapsedTimeFn?.self)
        } else {
            self.getNowPlayingInfo = nil
            self.getIsPlaying = nil
            self.getPID = nil
            self.sendCommandFn = nil
            self.setElapsedTimeFn = nil
        }
    }

    func sendCommand(action: String) -> Bool {
        guard let sendCommandFn else { return false }
        let code: UInt32
        switch action {
        case "play": code = 0
        case "pause": code = 1
        case "toggle": code = 2
        case "next": code = 4
        case "previous": code = 5
        default: return false
        }
        return sendCommandFn(code, nil)
    }

    func setElapsedTime(_ seconds: Double) -> Bool {
        guard let setElapsedTimeFn, seconds.isFinite, seconds >= 0 else { return false }
        setElapsedTimeFn(seconds)
        return true
    }

    func fetchNowPlaying(timeoutSeconds: TimeInterval) async -> Snapshot? {
        guard let getNowPlayingInfo else { return nil }

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var result = Snapshot()
            var gotInfo = false
            var gotPlaying = (getIsPlaying == nil)
            var gotPID = (getPID == nil)
            var completed = false

            let tryComplete: () -> Void = {
                if !completed && gotInfo && gotPlaying && gotPID {
                    completed = true
                    let empty = result.title.isEmpty && !result.isPlaying
                    continuation.resume(returning: empty ? nil : result)
                }
            }

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                lock.lock()
                if !completed {
                    completed = true
                    lock.unlock()
                    continuation.resume(returning: nil)
                } else {
                    lock.unlock()
                }
            }
            timer.resume()

            getNowPlayingInfo(queue) { cfDict in
                lock.lock()
                defer {
                    gotInfo = true
                    tryComplete()
                    if completed { timer.cancel() }
                    lock.unlock()
                }
                guard let dict = cfDict as? [String: Any] else { return }
                result.title = (dict["kMRMediaRemoteNowPlayingInfoTitle"] as? String) ?? ""
                result.artist = (dict["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
                result.album = (dict["kMRMediaRemoteNowPlayingInfoAlbum"] as? String) ?? ""
                result.elapsedTime = (dict["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? NSNumber)?.doubleValue ?? 0
                result.duration = (dict["kMRMediaRemoteNowPlayingInfoDuration"] as? NSNumber)?.doubleValue ?? 0
                result.timestamp = dict["kMRMediaRemoteNowPlayingInfoTimestamp"] as? Date
                result.artworkData = dict["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data
                if let rate = (dict["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue {
                    result.playbackRate = rate
                    if rate > 0 {
                        result.isPlaying = true
                    }
                }
            }

            getIsPlaying?(queue) { playing in
                lock.lock()
                if playing { result.isPlaying = true }
                gotPlaying = true
                tryComplete()
                if completed { timer.cancel() }
                lock.unlock()
            }

            getPID?(queue) { pid in
                lock.lock()
                if pid > 0, let app = NSRunningApplication(processIdentifier: pid) {
                    result.bundleIdentifier = app.bundleIdentifier
                }
                gotPID = true
                tryComplete()
                if completed { timer.cancel() }
                lock.unlock()
            }
        }
    }
}

// MARK: - Async Primitives

private actor AsyncSemaphore {
    private var value: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(value: Int) {
        self.value = value
    }

    func wait(timeoutSeconds: TimeInterval) async -> Bool {
        if value > 0 {
            value -= 1
            return true
        }
        let token = UUID()
        return await withCheckedContinuation { continuation in
            waiters.append((token, continuation))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.timeoutWaiter(id: token)
            }
        }
    }

    private func timeoutWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let entry = waiters.remove(at: index)
        entry.continuation.resume(returning: false)
    }

    func signal() {
        if !waiters.isEmpty {
            let entry = waiters.removeFirst()
            entry.continuation.resume(returning: true)
        } else {
            value += 1
        }
    }
}

private actor AsyncSignal {
    private var signaled = false
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?

    func signal() {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume()
        } else {
            signaled = true
        }
    }

    func wait(timeoutSeconds: TimeInterval) async {
        if signaled {
            signaled = false
            return
        }
        let token = UUID()
        await withCheckedContinuation { continuation in
            self.waiter = (token, continuation)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.wake(id: token)
            }
        }
    }

    private func wake(id: UUID) {
        if let waiter, waiter.id == id {
            self.waiter = nil
            waiter.continuation.resume()
        }
    }
}
