import Foundation
import os

/// Bounded interleaved Float32 stereo PCM ring buffer.
/// Old samples are discarded instead of building latency.
public final class PcmRing: @unchecked Sendable {
    public static let defaultCapacity = 48_000 * 2 * 60 / 1000 // 60ms stereo = 5,760 floats

    private struct State {
        var buffer: [Float]
        var readIndex: Int = 0
        var count: Int = 0
        var droppedSamples: Int64 = 0

        init(capacity: Int) {
            self.buffer = [Float](repeating: 0, count: max(1, capacity))
        }
    }

    private let lock: OSAllocatedUnfairLock<State>
    public let capacity: Int

    public init(capacity: Int = PcmRing.defaultCapacity) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.lock = OSAllocatedUnfairLock(initialState: State(capacity: cap))
    }

    public var droppedSamples: Int64 {
        lock.withLock { $0.droppedSamples }
    }

    public var count: Int {
        lock.withLock { $0.count }
    }

    public func write(_ samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress, samples.count > 0 else { return }
        write(baseAddress: base, sampleCount: samples.count)
    }

    public func write(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { write($0) }
    }

    public func write(baseAddress: UnsafePointer<Float>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        lock.withLockUnchecked { state in
            let cap = state.buffer.count
            var src = baseAddress
            var remaining = sampleCount

            if remaining >= cap {
                state.droppedSamples += Int64(state.count + remaining - cap)
                src = src.advanced(by: remaining - cap)
                remaining = cap
                state.readIndex = 0
                state.count = 0
            }

            let remove = max(0, state.count + remaining - cap)
            if remove > 0 {
                state.readIndex = (state.readIndex + remove) % cap
                state.count -= remove
                state.droppedSamples += Int64(remove)
            }

            let writeIndex = (state.readIndex + state.count) % cap
            let first = min(remaining, cap - writeIndex)
            state.buffer.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: writeIndex).update(from: src, count: first)
                let second = remaining - first
                if second > 0 {
                    dst.baseAddress!.update(from: src.advanced(by: first), count: second)
                }
            }
            state.count += remaining
        }
    }

    @discardableResult
    public func read(into target: UnsafeMutableBufferPointer<Float>) -> Int {
        guard let base = target.baseAddress, target.count > 0 else { return 0 }
        return read(into: base, sampleCount: target.count)
    }

    @discardableResult
    public func read(into target: inout [Float]) -> Int {
        target.withUnsafeMutableBufferPointer { read(into: $0) }
    }

    @discardableResult
    public func read(into targetBase: UnsafeMutablePointer<Float>, sampleCount: Int) -> Int {
        guard sampleCount > 0 else { return 0 }
        return lock.withLockUnchecked { state in
            let cap = state.buffer.count
            let n = min(sampleCount, state.count)
            let first = min(n, cap - state.readIndex)
            state.buffer.withUnsafeBufferPointer { src in
                if first > 0 {
                    targetBase.update(from: src.baseAddress!.advanced(by: state.readIndex), count: first)
                }
                let second = n - first
                if second > 0 {
                    targetBase.advanced(by: first).update(from: src.baseAddress!, count: second)
                }
            }
            if n < sampleCount {
                targetBase.advanced(by: n).initialize(repeating: 0, count: sampleCount - n)
            }
            state.readIndex = (state.readIndex + n) % cap
            state.count -= n
            return n
        }
    }

    public func clear(countDropped: Bool = false) {
        lock.withLock { state in
            if countDropped {
                state.droppedSamples += Int64(state.count)
            }
            state.readIndex = 0
            state.count = 0
        }
    }
}
