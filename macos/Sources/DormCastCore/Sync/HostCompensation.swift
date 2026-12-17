import Foundation
import os

/// Deliberate sender hold is independent of browser timers; transport backlog is still bounded.
public final class HostCompensation: @unchecked Sendable {
    public static let maxRatePerMs: Double = 0.04

    private struct State {
        var desired: Double = 0
        var applied: Double = 0
        var lastMs: Double = 0
        var initialized: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public var appliedMs: Double {
        lock.withLock { $0.applied }
    }

    public var desiredMs: Double {
        lock.withLock { $0.desired }
    }

    public init() {}

    public func setDesired(_ milliseconds: Double) {
        lock.withLock { state in
            state.desired = milliseconds.isFinite ? min(max(milliseconds, 0), 1960) : 0
            if !state.initialized {
                state.applied = state.desired
                state.initialized = true
            }
        }
    }

    public func advance(nowMs: Double) -> Double {
        lock.withLock { state in
            let allowance = min(max(nowMs - state.lastMs, 0), 250) * Self.maxRatePerMs
            state.applied += min(max(state.desired - state.applied, -allowance), allowance)
            state.lastMs = nowMs
            return state.applied
        }
    }
}
