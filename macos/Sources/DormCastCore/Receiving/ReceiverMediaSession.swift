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
    }

    private let lock = NSLock()
    private weak var boundReceiver: TimelineReceiverProtocol?
    private var commandHandler: (@Sendable (RemoteCommand) -> Void)?

    private var lastTitle: String?
    private var lastArtist: String?
    private var lastAlbum: String?
    private var lastPlaying: Bool?
    private var lastRemoteActive: Bool?
    private var lastCoverRevision: String?
    private var lastHasCover: Bool = false
    private var cachedArtwork: MPMediaItemArtwork?

    private var playTarget: Any?
    private var pauseTarget: Any?
    private var toggleTarget: Any?
    private var nextTarget: Any?
    private var previousTarget: Any?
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

        let displayTitle = snapshot.nowPlaying.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? snapshot.roomName
            : snapshot.nowPlaying.title
        let remoteActive = snapshot.connected && snapshot.hostControl.enabled
        let isPlaying = snapshot.connected && !snapshot.paused && (!snapshot.nowPlaying.hasSession || snapshot.nowPlaying.playing)

        update(
            title: displayTitle,
            artist: snapshot.nowPlaying.artist,
            album: snapshot.nowPlaying.album,
            playing: isPlaying,
            remoteActive: remoteActive,
            positionSeconds: snapshot.nowPlaying.positionSeconds,
            durationSeconds: snapshot.nowPlaying.durationSeconds
        )

        if coverData != nil || snapshot.nowPlaying.coverRevision == nil {
            updateArtwork(coverRevision: snapshot.nowPlaying.coverRevision, data: coverData)
        }
    }

    public func update(
        title: String,
        artist: String,
        album: String,
        playing: Bool,
        remoteActive: Bool,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0
    ) {
        lock.lock()
        ensureCommandsRegisteredLocked()

        let metadataChanged = lastTitle != title || lastArtist != artist || lastAlbum != album
        let stateChanged = lastPlaying != playing
        let remoteChanged = lastRemoteActive != remoteActive

        lastTitle = title
        lastArtist = artist
        lastAlbum = album
        lastPlaying = playing
        lastRemoteActive = remoteActive
        let artwork = cachedArtwork
        lock.unlock()

        guard metadataChanged || stateChanged || remoteChanged else { return }

        DispatchQueue.main.async {
            let center = MPNowPlayingInfoCenter.default()
            var info = center.nowPlayingInfo ?? [:]
            info[MPMediaItemPropertyTitle] = title
            info[MPMediaItemPropertyArtist] = artist
            info[MPMediaItemPropertyAlbumTitle] = album
            info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
            if durationSeconds > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
            } else {
                info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
            }
            if positionSeconds >= 0 && durationSeconds > 0 {
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = positionSeconds
            } else {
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
            commandCenter.nextTrackCommand.isEnabled = remoteActive
            commandCenter.previousTrackCommand.isEnabled = remoteActive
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
        lastCoverRevision = nil
        lastHasCover = false
        cachedArtwork = nil

        let tokens = (playTarget, pauseTarget, toggleTarget, nextTarget, previousTarget)
        let wasRegistered = commandsRegistered
        playTarget = nil
        pauseTarget = nil
        toggleTarget = nil
        nextTarget = nil
        previousTarget = nil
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
                commandCenter.playCommand.isEnabled = false
                commandCenter.pauseCommand.isEnabled = false
                commandCenter.togglePlayPauseCommand.isEnabled = false
                commandCenter.nextTrackCommand.isEnabled = false
                commandCenter.previousTrackCommand.isEnabled = false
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
            let remoteActive = snap.connected && snap.hostControl.enabled
            switch command {
            case .play:
                if snap.paused {
                    receiver.setPaused(false)
                }
                if remoteActive && !snap.nowPlaying.playing {
                    await receiver.sendControl(action: "play", level: nil, delta: nil, muted: nil)
                }
            case .pause:
                if remoteActive && snap.nowPlaying.playing {
                    await receiver.sendControl(action: "pause", level: nil, delta: nil, muted: nil)
                } else {
                    receiver.setPaused(true)
                }
            case .togglePlayPause:
                if snap.paused {
                    receiver.setPaused(false)
                    if remoteActive && !snap.nowPlaying.playing {
                        await receiver.sendControl(action: "play", level: nil, delta: nil, muted: nil)
                    }
                } else if remoteActive && snap.nowPlaying.playing {
                    await receiver.sendControl(action: "pause", level: nil, delta: nil, muted: nil)
                } else {
                    receiver.setPaused(true)
                }
            case .nextTrack:
                if remoteActive {
                    await receiver.sendControl(action: "next", level: nil, delta: nil, muted: nil)
                }
            case .previousTrack:
                if remoteActive {
                    await receiver.sendControl(action: "previous", level: nil, delta: nil, muted: nil)
                }
            }
        }
        return .success
    }
}
