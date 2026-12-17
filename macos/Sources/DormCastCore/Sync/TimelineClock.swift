import Foundation
import os

/// Four-timestamp NTP-style monotonic clock tracker for `/stream` native timeline playback.
public final class TimelineClock: @unchecked Sendable {
    public struct Sample: Equatable, Sendable {
        public let atMs: Double
        public let rttMs: Double
        public let offsetMs: Double

        public init(atMs: Double, rttMs: Double, offsetMs: Double) {
            self.atMs = atMs
            self.rttMs = rttMs
            self.offsetMs = offsetMs
        }
    }

    private struct State {
        var samples: [Sample] = []
        var lastGoodOffset: Double?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var best: Sample? {
        lock.withLock { state in
            state.samples.min(by: { $0.rttMs < $1.rttMs })
        }
    }

    public var sampleCount: Int {
        lock.withLock { $0.samples.count }
    }

    public var ready: Bool {
        lock.withLock { state in
            if state.lastGoodOffset != nil {
                return true
            }
            guard state.samples.count >= 3,
                  let best = state.samples.min(by: { $0.rttMs < $1.rttMs }) else {
                return false
            }
            return best.rttMs <= 100
        }
    }

    @discardableResult
    public func observe(t0: Double, t1: Double, t2: Double, t3: Double) -> Bool {
        guard t0.isFinite, t1.isFinite, t2.isFinite, t3.isFinite else {
            return false
        }
        guard t3 >= t0, t2 >= t1 else {
            return false
        }
        let rtt = (t3 - t0) - (t2 - t1)
        guard rtt >= -1, rtt <= 1000 else {
            return false
        }
        let offset = ((t1 - t0) + (t2 - t3)) / 2.0

        lock.withLock { state in
            state.samples.append(Sample(atMs: t3, rttMs: max(0, rtt), offsetMs: offset))
            state.samples.removeAll { t3 - $0.atMs > 30_000 }
            if state.samples.count > 24 {
                state.samples.removeFirst(state.samples.count - 24)
            }
            if state.samples.count >= 3,
               let best = state.samples.min(by: { $0.rttMs < $1.rttMs }),
               best.rttMs <= 100 {
                state.lastGoodOffset = best.offsetMs
            }
        }
        return true
    }

    public func clear() {
        lock.withLock { state in
            state.samples.removeAll()
            state.lastGoodOffset = nil
        }
    }

    public func serverNowMs(localNowMs: Double) -> Double? {
        lock.withLock { state in
            if state.samples.count >= 3,
               let best = state.samples.min(by: { $0.rttMs < $1.rttMs }),
               best.rttMs <= 100 {
                state.lastGoodOffset = best.offsetMs
                return localNowMs + best.offsetMs
            }
            if let last = state.lastGoodOffset {
                return localNowMs + last
            }
            return nil
        }
    }

    /// Proportional rate pull tracks the timeline smoothly (+/- 1.5% max) without triggering
    /// audible pitch warble, snapping cleanly when discontinuities exceed 150ms.
    public static func computePlaybackStep(cursorFrames: Double, desiredFrames: Double) -> (step: Double, snap: Bool) {
        guard cursorFrames.isFinite, desiredFrames.isFinite else {
            return (1.0, true)
        }
        if abs(desiredFrames - cursorFrames) > 48_000.0 * 0.15 {
            return (1.0, true)
        }
        let adjustment = min(max((desiredFrames - cursorFrames) / 24_000.0, -0.015), 0.015)
        return (1.0 + adjustment, false)
    }
}
