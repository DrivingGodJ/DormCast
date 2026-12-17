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

    public func execute(action: String, level: Float?, delta: Float?, muted: Bool?) async -> HostControlResult {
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

            let result = await music.control(action: normalized)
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
            guard let vol = currentVolumeController(), let current = vol.current else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "主机当前没有可用的扬声器设备",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }

            let clamped = min(max(raw, 0), 1)
            let nextMuted = clamped > 0 ? false : current.muted
            let nowNs = DispatchTime.now().uptimeNanoseconds

            volumeGate.withLock {
                desiredLevel = clamped
                desiredLevelAtNs = nowNs
                if clamped > 0 {
                    desiredMuted = false
                    desiredMutedAtNs = nowNs
                }
            }

            vol.requestLevel(clamped)
            if clamped > 0 && current.muted {
                vol.requestMute(false)
            }

            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: clamped, muted: nextMuted, deviceName: current.name)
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
            guard let vol = currentVolumeController(), let current = vol.current else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "主机当前没有可用的扬声器设备",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            let (nextLevel, nextMuted): (Float, Bool) = volumeGate.withLock {
                let baseLevel = (desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200)
                    ? desiredLevel
                    : current.level
                let computedLevel = min(max(((baseLevel + step) * 100).rounded() / 100, 0), 1)
                let computedMuted = computedLevel > 0 ? false : current.muted
                desiredLevel = computedLevel
                desiredLevelAtNs = nowNs
                if computedLevel > 0 {
                    desiredMuted = false
                    desiredMutedAtNs = nowNs
                }
                return (computedLevel, computedMuted)
            }

            vol.requestLevel(nextLevel)
            if nextLevel > 0 && current.muted {
                vol.requestMute(false)
            }

            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: nextLevel, muted: nextMuted, deviceName: current.name)
            )
            return HostControlResult(ok: true, action: normalized, message: nil, state: nextState, nowPlaying: nowPlaying)

        case "mute", "mute-toggle":
            guard let vol = currentVolumeController(), let current = vol.current else {
                return HostControlResult(
                    ok: false,
                    action: normalized,
                    message: "主机当前没有可用的扬声器设备",
                    state: controlState,
                    nowPlaying: nowPlaying
                )
            }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            let (nextMuted, effectiveLevel): (Bool, Float) = volumeGate.withLock {
                let currentMuted = (desiredMutedAtNs != 0 && elapsedMs(since: desiredMutedAtNs, now: nowNs) < 200)
                    ? desiredMuted
                    : current.muted
                let resolvedMuted = normalized == "mute-toggle" ? !currentMuted : (muted ?? !currentMuted)
                let resolvedLevel = (desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200)
                    ? desiredLevel
                    : current.level
                desiredMuted = resolvedMuted
                desiredMutedAtNs = nowNs
                return (resolvedMuted, resolvedLevel)
            }

            vol.requestMute(nextMuted)
            let nextState = HostControlState(
                enabled: true,
                volume: HostVolumeState(available: true, level: effectiveLevel, muted: nextMuted, deviceName: current.name)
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
        guard options.remoteControlEnabled,
              let vol = currentVolumeController(),
              let current = vol.current else {
            return .unavailable
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let (level, muted): (Float, Bool) = volumeGate.withLock {
            let l = (desiredLevelAtNs != 0 && elapsedMs(since: desiredLevelAtNs, now: nowNs) < 200)
                ? desiredLevel
                : current.level
            let m = (desiredMutedAtNs != 0 && elapsedMs(since: desiredMutedAtNs, now: nowNs) < 200)
                ? desiredMuted
                : current.muted
            return (l, m)
        }

        return HostVolumeState(
            available: true,
            level: min(max(level, 0), 1),
            muted: muted,
            deviceName: current.name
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
