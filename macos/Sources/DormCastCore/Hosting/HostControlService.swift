import Dispatch
import Foundation

public final class HostControlService: HostControllerProtocol, @unchecked Sendable {
    private let options: BroadcastOptions
    private let music: NowPlayingProviderProtocol
    private let volumeFactory: @Sendable (String?) -> SpeakerVolumeControllerProtocol?
    private let ownsVolumeController: Bool

    private let stateLock = NSLock()
    private let volumeGate = NSLock()
    private let transportGate = NSLock()

    private var volumeController: SpeakerVolumeControllerProtocol?
    private var volumeObserverToken: UUID?
    private var _onStateChanged: (@Sendable () -> Void)?

    private var lastTransportTimeNs: UInt64 = 0
    private var lastTransportAction: String?

    private var desiredLevel: Float = 0.5
    private var desiredLevelAtNs: UInt64 = 0
    private var desiredMuted: Bool = false
    private var desiredMutedAtNs: UInt64 = 0

    public init(
        options: BroadcastOptions,
        nowPlayingProvider: NowPlayingProviderProtocol = NowPlayingService(),
        volumeControllerFactory: @escaping @Sendable (String?) -> SpeakerVolumeControllerProtocol? = { _ in nil },
        ownsVolumeController: Bool = true
    ) {
        self.options = options
        self.music = nowPlayingProvider
        self.volumeFactory = volumeControllerFactory
        self.ownsVolumeController = ownsVolumeController
    }

    public var accessibilityPermissionGranted: Bool {
        MediaKeySender.isAccessibilityGranted
    }

    public var nowPlaying: NowPlayingInfo {
        music.current
    }

    public var controlState: HostControlState {
        HostControlState(enabled: options.remoteControlEnabled, volume: readVolume())
    }

    public var onStateChanged: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onStateChanged
        }
        set {
            stateLock.lock()
            _onStateChanged = newValue
            stateLock.unlock()
        }
    }

    public func cover(revision: String) -> CoverImage? {
        music.cover(revision: revision)
    }

    public func start() {
        music.onChanged = { [weak self] _ in
            self?.notifyStateChanged()
        }
        music.start()

        if options.remoteControlEnabled, let vol = volumeFactory(options.outputDeviceId) {
            stateLock.lock()
            self.volumeController = vol
            stateLock.unlock()

            if let concrete = vol as? SpeakerVolumeController {
                let token = concrete.addObserver { [weak self] _ in
                    self?.notifyStateChanged()
                }
                stateLock.lock()
                self.volumeObserverToken = token
                stateLock.unlock()
            } else {
                vol.onChanged = { [weak self] _ in
                    self?.notifyStateChanged()
                }
            }
            vol.configure(preferredDeviceId: options.outputDeviceId)
        }
    }

    public func stop() async {
        music.onChanged = nil

        let (vol, token): (SpeakerVolumeControllerProtocol?, UUID?) = stateLock.withLock {
            let existing = volumeController
            let existingToken = volumeObserverToken
            volumeController = nil
            volumeObserverToken = nil
            return (existing, existingToken)
        }

        if let vol {
            if let token, let concrete = vol as? SpeakerVolumeController {
                concrete.removeObserver(token)
            } else if ownsVolumeController {
                vol.onChanged = nil
            }
            if ownsVolumeController {
                vol.stop()
            }
        }
        await music.stop()
    }

    public func execute(
        action: String,
        level: Float?,
        delta: Float?,
        muted: Bool?,
        position: Double? = nil
    ) async -> HostControlResult {
        let normalizedRaw = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized: String
        switch normalizedRaw {
        case "volume-set":
            normalized = "volume"
        case "toggle-mute":
            normalized = "mute-toggle"
        default:
            normalized = normalizedRaw
        }

        guard options.remoteControlEnabled else {
            return HostControlResult(
                ok: false,
                action: normalized,
                message: "主机未开启浏览器远程控制",
                state: controlState,
                nowPlaying: nowPlaying
            )
        }

        switch normalized {
        case "play", "pause", "toggle", "previous", "next":
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let debounced: Bool = transportGate.withLock {
                if lastTransportTimeNs != 0,
                   lastTransportAction == normalized,
                   elapsedMs(since: lastTransportTimeNs, now: nowNs) < 120 {
                    return true
                }
                lastTransportTimeNs = nowNs
                lastTransportAction = normalized
                return false
            }

            if debounced {
                return HostControlResult(ok: true, action: normalized, message: nil, state: controlState, nowPlaying: nowPlaying)
            }

            let result = await music.control(action: normalized, positionSeconds: nil)
            let fallbackMessage: String?
            if let explicit = result.message {
                fallbackMessage = explicit
            } else if result.ok {
                switch normalized {
                case "play": fallbackMessage = "主机已开始播放"
                case "pause": fallbackMessage = "主机已暂停"
                case "toggle": fallbackMessage = "已切换主机播放状态"
                case "previous": fallbackMessage = "已切到上一首"
                case "next": fallbackMessage = "已切到下一首"
                default: fallbackMessage = nil
                }
            } else {
                fallbackMessage = nil
            }
            return HostControlResult(
                ok: result.ok,
                action: normalized,
                message: fallbackMessage,
                state: controlState,
                nowPlaying: nowPlaying
            )

        case "seek":
            guard let targetPos = position, targetPos.isFinite, targetPos >= 0 else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "进度数值无效",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }
            let result = await music.control(action: "seek", positionSeconds: targetPos)
            return HostControlResult(
                ok: result.ok,
                action: normalized,
                message: result.message,
                state: controlState,
                nowPlaying: result.nowPlaying ?? nowPlaying
            )

        case "volume":
            guard let raw = level, raw.isFinite, raw >= -0.001, raw <= 1.001 else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "音量数值须在 0%–100% 之间",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }
            let vol = currentVolumeController()
            let current = vol?.current
            let clamped = min(max(raw, 0), 1)
            let nowNs = DispatchTime.now().uptimeNanoseconds

            let nextMuted: Bool = volumeGate.withLock {
                let currentMuted = current?.muted ?? desiredMuted
                let computedMuted = clamped > 0 ? false : currentMuted
                desiredLevel = clamped
                desiredLevelAtNs = nowNs
                if clamped > 0 {
                    desiredMuted = false
                    desiredMutedAtNs = nowNs
                }
                return computedMuted
            }

            vol?.requestLevel(clamped)
            if clamped > 0 && (current?.muted ?? false) {
                vol?.requestMute(false)
            }

            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: clamped, muted: nextMuted, deviceName: current?.name)
            )
            return HostControlResult(ok: true, action: normalized, message: nil, state: nextState, nowPlaying: nowPlaying)

        case "volume-step":
            guard let step = delta, step.isFinite, step >= -1, step <= 1 else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "音量步进数值无效",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }
            let vol = currentVolumeController()
            let current = vol?.current
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let (nextLevel, nextMuted): (Float, Bool) = volumeGate.withLock {
                let baseLevel: Float
                if desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200 {
                    baseLevel = desiredLevel
                } else {
                    baseLevel = current?.level ?? desiredLevel
                }
                let baseMuted = current?.muted ?? desiredMuted
                let computedLevel = min(max(((baseLevel + step) * 100).rounded() / 100, 0), 1)
                let computedMuted = computedLevel > 0 ? false : baseMuted
                desiredLevel = computedLevel
                desiredLevelAtNs = nowNs
                if computedLevel > 0 {
                    desiredMuted = false
                    desiredMutedAtNs = nowNs
                }
                return (computedLevel, computedMuted)
            }

            vol?.requestLevel(nextLevel)
            if nextLevel > 0 && (current?.muted ?? false) {
                vol?.requestMute(false)
            }

            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: nextLevel, muted: nextMuted, deviceName: current?.name)
            )
            return HostControlResult(ok: true, action: normalized, message: nil, state: nextState, nowPlaying: nowPlaying)

        case "mute", "mute-toggle":
            let vol = currentVolumeController()
            let current = vol?.current
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let (nextMuted, effectiveLevel): (Bool, Float) = volumeGate.withLock {
                let currentMuted: Bool
                if desiredMutedAtNs != 0 && elapsedMs(since: desiredMutedAtNs, now: nowNs) < 200 {
                    currentMuted = desiredMuted
                } else {
                    currentMuted = current?.muted ?? desiredMuted
                }
                let resolvedMuted = normalized == "mute-toggle" ? !currentMuted : (muted ?? !currentMuted)
                let resolvedLevel: Float
                if desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200 {
                    resolvedLevel = desiredLevel
                } else {
                    resolvedLevel = current?.level ?? desiredLevel
                }
                desiredMuted = resolvedMuted
                desiredMutedAtNs = nowNs
                return (resolvedMuted, resolvedLevel)
            }

            vol?.requestMute(nextMuted)
            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: effectiveLevel, muted: nextMuted, deviceName: current?.name)
            )
            return HostControlResult(
                ok: true,
                action: normalized,
                message: nextMuted ? "主机已静音" : "主机已取消静音",
                state: nextState,
                nowPlaying: nowPlaying
            )

        default:
            return HostControlResult(
                ok: false,
                action: normalized,
                message: "不支持的控制指令",
                state: controlState,
                nowPlaying: nowPlaying
            )
        }
    }

    private func currentVolumeController() -> SpeakerVolumeControllerProtocol? {
        stateLock.withLock { volumeController }
    }

    private func readVolume() -> HostVolumeState {
        guard options.remoteControlEnabled else {
            return .unavailable
        }

        let current = currentVolumeController()?.current
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let (level, muted): (Float, Bool) = volumeGate.withLock {
            let l: Float
            if desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200 {
                l = desiredLevel
            } else {
                l = current?.level ?? desiredLevel
            }
            let m: Bool
            if desiredMutedAtNs != 0 && elapsedMs(since: desiredMutedAtNs, now: nowNs) < 200 {
                m = desiredMuted
            } else {
                m = current?.muted ?? desiredMuted
            }
            return (l, m)
        }

        return HostVolumeState(
            available: true,
            level: min(max(level, 0), 1),
            muted: muted,
            deviceName: current?.name
        )
    }

    private func notifyStateChanged() {
        stateLock.lock()
        let callback = _onStateChanged
        stateLock.unlock()
        callback?()
    }

    private func elapsedMs(since startNs: UInt64, now: UInt64) -> Double {
        guard now >= startNs else { return 0 }
        return Double(now - startNs) / 1_000_000.0
    }
}
