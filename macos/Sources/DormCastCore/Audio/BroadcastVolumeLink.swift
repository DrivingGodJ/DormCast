import Foundation
import os

/// Bidirectional link between the macOS physical output speaker's volume/mute state and
/// `AudioEngine.setMasterGain(...)`, with feedback-loop suppression for programmatic updates.
public final class BroadcastVolumeLink: @unchecked Sendable {
    private struct State {
        var lastLevel: Float = -1
        var lastMuted: Bool = false
        var lastSoftwareControlled: Bool? = nil
        var suppressedUntilNs: UInt64 = 0
        var stopped: Bool = false
        var observerToken: UUID? = nil
    }

    private let audio: AudioEngineProtocol
    private let volumeController: SpeakerVolumeControllerProtocol
    private let ownsController: Bool
    private let onSoftwareMonitorGainChanged: (@Sendable (Float) -> Void)?
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    public init(
        audio: AudioEngineProtocol,
        preferredOutputDeviceId: String? = nil,
        volumeController: SpeakerVolumeControllerProtocol? = nil,
        onSoftwareMonitorGainChanged: (@Sendable (Float) -> Void)? = nil
    ) {
        self.audio = audio
        self.onSoftwareMonitorGainChanged = onSoftwareMonitorGainChanged
        if let volumeController {
            self.volumeController = volumeController
            self.ownsController = false
        } else {
            self.volumeController = SpeakerVolumeController(preferredDeviceId: preferredOutputDeviceId)
            self.ownsController = true
        }
    }

    deinit {
        stop()
    }

    public static func networkGain(level: Float, muted: Bool) -> Float {
        (muted || !level.isFinite) ? 0 : min(max(level, 0), 1)
    }

    public static func monitorGain(for state: SpeakerVolumeState) -> Float {
        state.isSoftwareControlled ? networkGain(level: state.level, muted: state.muted) : 1.0
    }

    public func start() {
        stateLock.withLock { $0.stopped = false }

        if let initial = volumeController.current {
            applySpeakerStateToEngine(initial, force: true)
        }

        if let concrete = volumeController as? SpeakerVolumeController {
            let token = concrete.addObserver { [weak self] state in
                self?.handleSpeakerChanged(state)
            }
            stateLock.withLock { $0.observerToken = token }
        } else {
            let previousHandler = volumeController.onChanged
            volumeController.onChanged = { [weak self] state in
                previousHandler?(state)
                self?.handleSpeakerChanged(state)
            }
        }
    }

    public func configure(preferredOutputDeviceId: String?) {
        volumeController.configure(preferredDeviceId: preferredOutputDeviceId)
    }

    /// Programmatically updates the physical speaker level and engine gain while suppressing
    /// redundant observer bounce-back for a short window.
    public func setVolumeLevel(_ level: Float) {
        let clamped = level.isFinite ? min(max(level, 0), 1) : 1
        let unmuted = clamped > 0
            ? false
            : (stateLock.withLock { $0.lastMuted })
        let isSoftware = volumeController.current?.isSoftwareControlled ?? false

        stateLock.withLock { state in
            state.lastLevel = clamped
            state.lastMuted = unmuted
            state.lastSoftwareControlled = isSoftware
            state.suppressedUntilNs = DispatchTime.now().uptimeNanoseconds + 120_000_000
        }

        let gain = Self.networkGain(level: clamped, muted: unmuted)
        audio.setMasterGain(gain)
        onSoftwareMonitorGainChanged?(isSoftware ? gain : 1.0)
        volumeController.requestLevel(clamped)
    }

    public func setMuted(_ muted: Bool) {
        let isSoftware = volumeController.current?.isSoftwareControlled ?? false
        let level = stateLock.withLock { state -> Float in
            let current = state.lastLevel >= 0 ? state.lastLevel : (volumeController.current?.level ?? 1)
            state.lastLevel = current
            state.lastMuted = muted
            state.lastSoftwareControlled = isSoftware
            state.suppressedUntilNs = DispatchTime.now().uptimeNanoseconds + 120_000_000
            return current
        }

        let gain = Self.networkGain(level: level, muted: muted)
        audio.setMasterGain(gain)
        onSoftwareMonitorGainChanged?(isSoftware ? gain : 1.0)
        volumeController.requestMute(muted)
    }

    public func stop() {
        let (alreadyStopped, token) = stateLock.withLock { state -> (Bool, UUID?) in
            if state.stopped { return (true, nil) }
            state.stopped = true
            let tok = state.observerToken
            state.observerToken = nil
            return (false, tok)
        }
        guard !alreadyStopped else { return }

        if let token, let concrete = volumeController as? SpeakerVolumeController {
            concrete.removeObserver(token)
        }
        onSoftwareMonitorGainChanged?(1.0)
        if ownsController {
            volumeController.stop()
        }
    }

    private func handleSpeakerChanged(_ next: SpeakerVolumeState) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let shouldApply = stateLock.withLock { state -> Bool in
            guard !state.stopped else { return false }
            if nowNs < state.suppressedUntilNs,
               abs(state.lastLevel - next.level) < 0.005,
               state.lastMuted == next.muted,
               state.lastSoftwareControlled == next.isSoftwareControlled {
                return false
            }
            return true
        }
        if shouldApply {
            applySpeakerStateToEngine(next, force: false)
        }
    }

    private func applySpeakerStateToEngine(_ next: SpeakerVolumeState, force: Bool) {
        let shouldUpdate = stateLock.withLock { state -> Bool in
            guard !state.stopped else { return false }
            let changed = force
                || state.lastMuted != next.muted
                || state.lastSoftwareControlled != next.isSoftwareControlled
                || abs(state.lastLevel - next.level) >= 0.001
            if changed {
                state.lastLevel = next.level
                state.lastMuted = next.muted
                state.lastSoftwareControlled = next.isSoftwareControlled
            }
            return changed
        }
        if shouldUpdate {
            audio.setMasterGain(Self.networkGain(level: next.level, muted: next.muted))
            onSoftwareMonitorGainChanged?(Self.monitorGain(for: next))
        }
    }
}
