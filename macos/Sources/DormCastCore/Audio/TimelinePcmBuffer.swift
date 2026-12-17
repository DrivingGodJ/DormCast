import Foundation
import os

/// Sample-addressed stereo PCM history buffer: a missed frame yields silence, never an old unbounded queue.
public final class TimelinePcmBuffer: @unchecked Sendable {
    public static let defaultCapacityFrames = 48_000 * 4 // 4 seconds at 48kHz

    private struct State {
        let capacityFrames: Int
        var samples: [Float]
        var tags: [Int64]

        init(capacityFrames: Int) {
            self.capacityFrames = capacityFrames
            self.samples = [Float](repeating: 0, count: capacityFrames * 2)
            self.tags = [Int64](repeating: Int64.min, count: capacityFrames)
        }
    }

    private let lock: OSAllocatedUnfairLock<State>
    public let capacityFrames: Int

    public init(capacityFrames: Int = TimelinePcmBuffer.defaultCapacityFrames) {
        let cap = max(1, capacityFrames)
        self.capacityFrames = cap
        self.lock = OSAllocatedUnfairLock(initialState: State(capacityFrames: cap))
    }

    public func write(startSample: Int64, stereo: UnsafeBufferPointer<Float>) {
        guard let base = stereo.baseAddress, stereo.count >= 2 else { return }
        write(startSample: startSample, stereoBase: base, frameCount: stereo.count / 2)
    }

    public func write(startSample: Int64, stereo: [Float]) {
        stereo.withUnsafeBufferPointer { write(startSample: startSample, stereo: $0) }
    }

    public func write(startSample: Int64, stereoBase: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        lock.withLockUnchecked { state in
            let cap = state.capacityFrames
            for i in 0..<frameCount {
                let at = startSample + Int64(i)
                if at < 0 { continue }
                let slot = Int(at % Int64(cap))
                state.samples[slot * 2] = stereoBase[i * 2]
                state.samples[slot * 2 + 1] = stereoBase[i * 2 + 1]
                state.tags[slot] = at
            }
        }
    }

    public func clear() {
        lock.withLock { state in
            state.samples.withUnsafeMutableBufferPointer { buf in
                buf.initialize(repeating: 0)
            }
            state.tags.withUnsafeMutableBufferPointer { buf in
                buf.initialize(repeating: Int64.min)
            }
        }
    }

    @discardableResult
    public func read(position: Double, step: Double, into target: UnsafeMutableBufferPointer<Float>) -> Double {
        guard let base = target.baseAddress, target.count >= 2 else { return position }
        return read(position: position, step: step, into: base, frameCount: target.count / 2)
    }

    @discardableResult
    public func read(position: Double, step: Double, into target: inout [Float]) -> Double {
        target.withUnsafeMutableBufferPointer { read(position: position, step: step, into: $0) }
    }

    @discardableResult
    public func read(
        position initialPosition: Double,
        step: Double,
        into targetBase: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Double {
        guard frameCount > 0 else { return initialPosition }
        return lock.withLockUnchecked { state in
            let cap = state.capacityFrames
            var position = initialPosition
            for i in 0..<frameCount {
                let at = Int64(floor(position))
                let fraction = Float(position - Double(at))
                let oneMinus = 1.0 - fraction

                let s0L: Float
                let s0R: Float
                if at >= 0 {
                    let slot0 = Int(at % Int64(cap))
                    if state.tags[slot0] == at {
                        s0L = state.samples[slot0 * 2]
                        s0R = state.samples[slot0 * 2 + 1]
                    } else {
                        s0L = 0
                        s0R = 0
                    }
                } else {
                    s0L = 0
                    s0R = 0
                }

                let at1 = at + 1
                let s1L: Float
                let s1R: Float
                if at1 >= 0 {
                    let slot1 = Int(at1 % Int64(cap))
                    if state.tags[slot1] == at1 {
                        s1L = state.samples[slot1 * 2]
                        s1R = state.samples[slot1 * 2 + 1]
                    } else {
                        s1L = 0
                        s1R = 0
                    }
                } else {
                    s1L = 0
                    s1R = 0
                }

                targetBase[i * 2] = s0L * oneMinus + s1L * fraction
                targetBase[i * 2 + 1] = s0R * oneMinus + s1R * fraction
                position += step
            }
            return position
        }
    }

    public func hasSample(at sampleIndex: Int64) -> Bool {
        guard sampleIndex >= 0 else { return false }
        return lock.withLock { state in
            let slot = Int(sampleIndex % Int64(state.capacityFrames))
            return state.tags[slot] == sampleIndex
        }
    }

    public static func unwrap(timestamp: UInt32, referenceSample: Int64) -> Int64 {
        let wrap = 4_294_967_296.0
        let cycles = ((Double(referenceSample) - Double(timestamp)) / wrap).rounded(.toNearestOrEven)
        return Int64(timestamp) + Int64(cycles) * 4_294_967_296
    }
}
