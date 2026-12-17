import Foundation
import os

/// Coordinates the shared playout target across all connected listeners and optional host monitor.
public final class SyncCoordinator: SyncCoordinatorProtocol, @unchecked Sendable {
    public static let minimumMs: Double = 250
    public static let maximumMs: Double = 2000
    public static let marginMs: Double = 60

    private final class Measurement {
        var name: String
        let path = PathLatency()
        var updatedAt: Double = 0
        var background: Bool = false

        init(name: String) {
            self.name = name
        }
    }

    private struct State {
        var devices: [String: Measurement] = [:]
        var goal: Double = SyncCoordinator.minimumMs
        var effective: Double = SyncCoordinator.minimumMs
        var hostMs: Double = 0
        var lastUpdate: Double = 0
        var pendingSince: Double?
        var pendingDirection: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    @discardableResult
    public func report(
        id: String,
        name: String,
        naturalMs: Double,
        uncertaintyMs: Double,
        playing: Bool,
        nowMs: Double
    ) -> Bool {
        lock.withLock { state in
            if !playing {
                state.devices.removeValue(forKey: id)
                return false
            }
            guard naturalMs.isFinite,
                  uncertaintyMs.isFinite,
                  naturalMs >= 0,
                  naturalMs <= Self.maximumMs - Self.marginMs,
                  uncertaintyMs >= 0,
                  uncertaintyMs <= 50 else {
                return false
            }

            let device: Measurement
            if let existing = state.devices[id] {
                device = existing
            } else {
                device = Measurement(name: name)
                state.devices[id] = device
            }
            device.updatedAt = nowMs
            device.path.observe(naturalMs, nowMs: nowMs)
            return true
        }
    }

    public func baseline(id: String) -> Double? {
        lock.withLock { state in
            state.devices[id]?.path.stableMs
        }
    }

    public func samples(id: String) -> Int {
        lock.withLock { state in
            state.devices[id]?.path.samples ?? 0
        }
    }

    public func remove(id: String) {
        lock.withLock { state in
            _ = state.devices.removeValue(forKey: id)
        }
    }

    public func setBackground(id: String, hidden: Bool) {
        lock.withLock { state in
            state.devices[id]?.background = hidden
        }
    }

    public func setHostLatency(_ valueMs: Double) {
        lock.withLock { state in
            state.hostMs = valueMs.isFinite
                ? min(max(valueMs, 0), Self.maximumMs - Self.marginMs)
                : 0
        }
    }

    public func state(nowMs: Double) -> SyncState {
        lock.withLock { state in
            let staleIds = state.devices.compactMap { key, device -> String? in
                (!device.background && nowMs - device.updatedAt > 15_000) ? key : nil
            }
            for id in staleIds {
                state.devices.removeValue(forKey: id)
            }

            var slowest = state.hostMs
            var reference = state.hostMs > 0 ? "主机扬声器" : "等待设备测量"

            for device in state.devices.values {
                if device.path.samples >= 3 && device.path.stableMs > slowest {
                    slowest = device.path.stableMs
                    reference = device.name
                }
            }

            let needed = min(max(slowest + Self.marginMs, Self.minimumMs), Self.maximumMs)
            let requested = min(max(ceil(needed / 50.0) * 50.0, Self.minimumMs), Self.maximumMs)

            let pending: Int
            if requested > state.goal && needed > state.goal + 20 {
                pending = 1
            } else if requested <= state.goal - 50 && needed < state.goal - 40 {
                pending = -1
            } else {
                pending = 0
            }

            if pending != state.pendingDirection {
                state.pendingDirection = pending
                state.pendingSince = pending == 0 ? nil : nowMs
            }

            if pending != 0, let since = state.pendingSince {
                let threshold: Double = pending > 0 ? 8_000 : 60_000
                if nowMs - since >= threshold {
                    state.goal = requested
                    state.pendingSince = nil
                    state.pendingDirection = 0
                }
            }

            let allowance = min(max(nowMs - state.lastUpdate, 0), 2000) * 0.02
            state.lastUpdate = nowMs
            state.effective += min(max(state.goal - state.effective, -allowance), allowance)

            let direction: String
            if abs(state.effective - state.goal) > 0.1 {
                direction = state.effective < state.goal ? "increasing" : "decreasing"
            } else if state.pendingDirection == 1 {
                direction = "observing"
            } else if state.pendingDirection == -1 {
                direction = "settling"
            } else {
                direction = "stable"
            }

            let playoutTargetMs = (state.effective * 10.0).rounded(.toNearestOrEven) / 10.0

            return SyncState(
                targetMs: state.goal,
                referenceDevice: reference,
                measuredDevices: state.devices.count,
                marginMs: Self.marginMs,
                maximumMs: Self.maximumMs,
                desiredMs: requested,
                direction: direction,
                playoutTargetMs: playoutTargetMs
            )
        }
    }
}
