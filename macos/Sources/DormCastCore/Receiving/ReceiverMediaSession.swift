import AppKit
import Foundation
import MediaPlayer

public final class ReceiverMediaSession: @unchecked Sendable {
    public enum RemoteCommand: Sendable {
        case play
        case pause
        case togglePlayPause
        case nextTrack
        case previousTrack
        case seek(positionSeconds: Double)
    }

    private let lock = NSLock()
    private weak var boundReceiver: TimelineReceiverProtocol?
    private var commandHandler: (@Sendable (RemoteCommand) -> Void)?

    private var lastTitle: String?
    private var lastArtist: String?
    private var lastAlbum: String?
    private var lastPlaying: Bool?
    private var lastRemoteActive: Bool?
    private var lastHasSession: Bool?
    private var lastCanPlay: Bool?
    private var lastCanPause: Bool?
    private var lastCanPrevious: Bool?
    private var lastCanNext: Bool?
    private var lastCanSeek: Bool?
    private var lastPositionAvailable: Bool?
    private var lastDurationSeconds: Double = 0
    private var lastReportedPositionSeconds: Double = 0
    private var lastReportedPositionAt: Date?
    private var lastCoverRevision: String?
    private var lastHasCover: Bool = false
    private var cachedArtwork: MPMediaItemArtwork?

    private var playTarget: Any?
    private var pauseTarget: Any?
    private var toggleTarget: Any?
    private var nextTarget: Any?
    private var previousTarget: Any?
    private var changePositionTarget: Any?
    private var commandsRegistered = false

    public init(onCommand: (@Sendable (RemoteCommand) -> Void)? = nil) {
        self.commandHandler = onCommand
    }

    deinit {
        clear()
    }

    public func bind(receiver: TimelineReceiverProtocol?) {
        lock.lock()
        boundReceiver = receiver
        lock.unlock()
    }

    public func setCommandHandler(_ handler: (@Sendable (RemoteCommand) -> Void)?) {
        lock.lock()
        commandHandler = handler
        lock.unlock()
    }

    public func update(
        snapshot: ReceiverSnapshot,
        receiver: TimelineReceiverProtocol? = nil,
        coverData: Data? = nil
    ) {
        if let receiver {
            bind(receiver: receiver)
        }

        let np = snapshot.nowPlaying
        let displayTitle = np.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? snapshot.roomName
            : np.title
        let remoteActive = snapshot.connected && snapshot.hostControl.enabled
        let isPlaying = snapshot.connected && !snapshot.paused && (!np.hasSession || np.playing)
        let positionAvailable = snapshot.connected && np.positionAvailable && np.durationSeconds > 0
        let livePosition = positionAvailable ? np.interpolatedPositionSeconds() : 0

        update(
            title: displayTitle,
            artist: np.artist,
            album: np.album,
            playing: isPlaying,
            remoteActive: remoteActive,
            positionSeconds: livePosition,
            durationSeconds: positionAvailable ? np.durationSeconds : 0,
            hasSession: np.hasSession,
            canPlay: np.canPlay,
            canPause: np.canPause,
            canPrevious: np.canPrevious,
            canNext: np.canNext,
            canSeek: np.canSeek,
            positionAvailable: positionAvailable
        )

        if coverData != nil || np.coverRevision == nil {
            updateArtwork(coverRevision: np.coverRevision, data: coverData)
        }
    }

    public func update(
        title: String,
        artist: String,
        album: String,
        playing: Bool,
        remoteActive: Bool,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        hasSession: Bool = false,
        canPlay: Bool = true,
        canPause: Bool = true,
        canPrevious: Bool = true,
        canNext: Bool = true,
        canSeek: Bool = false,
        positionAvailable: Bool = false
    ) {
        let now = Date()
        let hasValidTimeline = positionAvailable && durationSeconds.isFinite && durationSeconds > 0
        let clampedPosition = hasValidTimeline
            ? min(max(0, positionSeconds.isFinite ? positionSeconds : 0), durationSeconds)
            : 0

        lock.lock()
        ensureCommandsRegisteredLocked()

        let metadataChanged = lastTitle != title || lastArtist != artist || lastAlbum != album
        let stateChanged = lastPlaying != playing
        let remoteChanged = lastRemoteActive != remoteActive
        let capabilityChanged =
            lastHasSession != hasSession ||
            lastCanPlay != canPlay ||
            lastCanPause != canPause ||
            lastCanPrevious != canPrevious ||
            lastCanNext != canNext ||
            lastCanSeek != canSeek
        let timelineChanged: Bool
        if lastPositionAvailable != hasValidTimeline || abs(lastDurationSeconds - (hasValidTimeline ? durationSeconds : 0)) >= 0.5 {
            timelineChanged = true
        } else if hasValidTimeline {
            if let reportedAt = lastReportedPositionAt {
                let expected = (lastPlaying == true)
                    ? min(durationSeconds, lastReportedPositionSeconds + max(0, now.timeIntervalSince(reportedAt)))
                    : lastReportedPositionSeconds
                timelineChanged = abs(expected - clampedPosition) >= 1.5
            } else {
                timelineChanged = true
            }
        } else {
            timelineChanged = false
        }

        guard metadataChanged || stateChanged || remoteChanged || capabilityChanged || timelineChanged else {
            lock.unlock()
            return
        }

        lastTitle = title
        lastArtist = artist
        lastAlbum = album
        lastPlaying = playing
        lastRemoteActive = remoteActive
        lastHasSession = hasSession
        lastCanPlay = canPlay
        lastCanPause = canPause
        lastCanPrevious = canPrevious
        lastCanNext = canNext
        lastCanSeek = canSeek
        lastPositionAvailable = hasValidTimeline
        lastDurationSeconds = hasValidTimeline ? durationSeconds : 0
        lastReportedPositionSeconds = clampedPosition
        lastReportedPositionAt = hasValidTimeline ? now : nil
        let artwork = cachedArtwork
        lock.unlock()

        let prevEnabled = remoteActive && (!hasSession || canPrevious)
        let nextEnabled = remoteActive && (!hasSession || canNext)
        let seekEnabled = remoteActive && hasValidTimeline && canSeek

        DispatchQueue.main.async {
            let center = MPNowPlayingInfoCenter.default()
            var info = center.nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyTitle] = title
            info[MPMediaItemPropertyArtist] = artist
            info[MPMediaItemPropertyAlbumTitle] = album
            info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
            info[MPNowPlayingInfoPropertyIsLiveStream] = NSNumber(value: !hasValidTimeline)
            if hasValidTimeline {
                info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = clampedPosition
            } else {
                info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
                info.removeValue(forKey: MPNowPlayingInfoPropertyElapsedPlaybackTime)
            }
            if let artwork {
                info[MPMediaItemPropertyArtwork] = artwork
            } else {
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
            }
            center.nowPlayingInfo = info
            center.playbackState = playing ? .playing : .paused

            let commandCenter = MPRemoteCommandCenter.shared()
            commandCenter.playCommand.isEnabled = true
            commandCenter.pauseCommand.isEnabled = true
            commandCenter.togglePlayPauseCommand.isEnabled = true
            commandCenter.previousTrackCommand.isEnabled = prevEnabled
            commandCenter.nextTrackCommand.isEnabled = nextEnabled
            commandCenter.changePlaybackPositionCommand.isEnabled = seekEnabled
        }
    }

    public func updateArtwork(coverRevision: String?, data: Data?) {
        let hasCover = data.map { !$0.isEmpty } ?? false

        lock.lock()
        if lastCoverRevision == coverRevision && lastHasCover == hasCover {
            lock.unlock()
            return
        }

        if !hasCover || data == nil {
            lastCoverRevision = coverRevision
            lastHasCover = false
            cachedArtwork = nil
            lock.unlock()

            DispatchQueue.main.async {
                let center = MPNowPlayingInfoCenter.default()
                var info = center.nowPlayingInfo ?? [:]
                info.removeValue(forKey: MPMediaItemPropertyArtwork)
                center.nowPlayingInfo = info
            }
            return
        }
        lock.unlock()

        guard let data, let image = NSImage(data: data) else {
            return
        }
        let imageSize = image.size.width > 0 && image.size.height > 0
            ? image.size
            : NSSize(width: 300, height: 300)
        let artwork = MPMediaItemArtwork(boundsSize: imageSize) { _ in image }

        lock.lock()
        lastCoverRevision = coverRevision
        lastHasCover = true
        cachedArtwork = artwork
        lock.unlock()

        DispatchQueue.main.async {
            let center = MPNowPlayingInfoCenter.default()
            var info = center.nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyArtwork] = artwork
            center.nowPlayingInfo = info
        }
    }

    public func clear() {
        lock.lock()
        boundReceiver = nil
        lastTitle = nil
        lastArtist = nil
        lastAlbum = nil
        lastPlaying = nil
        lastRemoteActive = nil
        lastHasSession = nil
        lastCanPlay = nil
        lastCanPause = nil
        lastCanPrevious = nil
        lastCanNext = nil
        lastCanSeek = nil
        lastPositionAvailable = nil
        lastDurationSeconds = 0
        lastReportedPositionSeconds = 0
        lastReportedPositionAt = nil
        lastCoverRevision = nil
        lastHasCover = false
        cachedArtwork = nil

        let tokens = (playTarget, pauseTarget, toggleTarget, nextTarget, previousTarget, changePositionTarget)
        let wasRegistered = commandsRegistered
        playTarget = nil
        pauseTarget = nil
        toggleTarget = nil
        nextTarget = nil
        previousTarget = nil
        changePositionTarget = nil
        commandsRegistered = false
        lock.unlock()

        DispatchQueue.main.async {
            if wasRegistered {
                let commandCenter = MPRemoteCommandCenter.shared()
                if let t = tokens.0 { commandCenter.playCommand.removeTarget(t) }
                if let t = tokens.1 { commandCenter.pauseCommand.removeTarget(t) }
                if let t = tokens.2 { commandCenter.togglePlayPauseCommand.removeTarget(t) }
                if let t = tokens.3 { commandCenter.nextTrackCommand.removeTarget(t) }
                if let t = tokens.4 { commandCenter.previousTrackCommand.removeTarget(t) }
                if let t = tokens.5 { commandCenter.changePlaybackPositionCommand.removeTarget(t) }
                commandCenter.playCommand.isEnabled = false
                commandCenter.pauseCommand.isEnabled = false
                commandCenter.togglePlayPauseCommand.isEnabled = false
                commandCenter.nextTrackCommand.isEnabled = false
                commandCenter.previousTrackCommand.isEnabled = false
                commandCenter.changePlaybackPositionCommand.isEnabled = false
            }

            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
        }
    }

    private func ensureCommandsRegisteredLocked() {
        guard !commandsRegistered else { return }
        commandsRegistered = true

        let commandCenter = MPRemoteCommandCenter.shared()
        playTarget = commandCenter.playCommand.addTarget { [weak self] _ in
            self?.handleCommand(.play) ?? .commandFailed
        }
        pauseTarget = commandCenter.pauseCommand.addTarget { [weak self] _ in
            self?.handleCommand(.pause) ?? .commandFailed
        }
        toggleTarget = commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.handleCommand(.togglePlayPause) ?? .commandFailed
        }
        nextTarget = commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.handleCommand(.nextTrack) ?? .commandFailed
        }
        previousTarget = commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.handleCommand(.previousTrack) ?? .commandFailed
        }
        changePositionTarget = commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            return self?.handleCommand(.seek(positionSeconds: posEvent.positionTime)) ?? .commandFailed
        }
    }

    private func handleCommand(_ command: RemoteCommand) -> MPRemoteCommandHandlerStatus {
        lock.lock()
        let handler = commandHandler
        let receiver = boundReceiver
        lock.unlock()

        if let handler {
            handler(command)
            return .success
        }

        guard let receiver else {
            return .noSuchContent
        }

        Task {
            let snap = receiver.snapshot()
            let np = snap.nowPlaying
            let remoteActive = snap.connected && snap.hostControl.enabled
            switch command {
            case .play:
                let wasPaused = snap.paused
                if wasPaused {
                    receiver.setPaused(false)
                }
                if remoteActive {
                    if np.hasSession {
                        if !np.playing && np.canPlay {
                            await receiver.sendControl(action: "play", level: nil, delta: nil, muted: nil, position: nil)
                        }
                    } else if !wasPaused {
                        await receiver.sendControl(action: "toggle", level: nil, delta: nil, muted: nil, position: nil)
                    }
                }
            case .pause:
                if remoteActive {
                    if np.hasSession {
                        if np.playing && np.canPause {
                            await receiver.sendControl(action: "pause", level: nil, delta: nil, muted: nil, position: nil)
                        } else {
                            receiver.setPaused(true)
                        }
                    } else {
                        await receiver.sendControl(action: "toggle", level: nil, delta: nil, muted: nil, position: nil)
                    }
                } else {
                    receiver.setPaused(true)
                }
            case .togglePlayPause:
                if snap.paused {
                    receiver.setPaused(false)
                    if remoteActive && np.hasSession && !np.playing && np.canPlay {
                        await receiver.sendControl(action: "play", level: nil, delta: nil, muted: nil, position: nil)
                    }
                } else if remoteActive {
                    if np.hasSession {
                        if np.playing && np.canPause {
                            await receiver.sendControl(action: "pause", level: nil, delta: nil, muted: nil, position: nil)
                        } else if !np.playing && np.canPlay {
                            await receiver.sendControl(action: "play", level: nil, delta: nil, muted: nil, position: nil)
                        } else {
                            receiver.setPaused(true)
                        }
                    } else {
                        await receiver.sendControl(action: "toggle", level: nil, delta: nil, muted: nil, position: nil)
                    }
                } else {
                    receiver.setPaused(true)
                }
            case .nextTrack:
                if remoteActive && (!np.hasSession || np.canNext) {
                    await receiver.sendControl(action: "next", level: nil, delta: nil, muted: nil, position: nil)
                }
            case .previousTrack:
                if remoteActive && (!np.hasSession || np.canPrevious) {
                    await receiver.sendControl(action: "previous", level: nil, delta: nil, muted: nil, position: nil)
                }
            case .seek(let positionSeconds):
                if remoteActive && np.positionAvailable && np.canSeek && np.durationSeconds > 0 && positionSeconds.isFinite {
                    let clamped = min(max(0, positionSeconds), np.durationSeconds)
                    await receiver.sendControl(action: "seek", level: nil, delta: nil, muted: nil, position: clamped)
                }
            }
        }
        return .success
    }
}
