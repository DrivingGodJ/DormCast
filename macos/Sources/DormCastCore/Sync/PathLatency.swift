import Foundation

/// Smooth per-listener path latency tracker using a sliding median filter,
/// exponential moving average, deadband, and quantized output.
public final class PathLatency {
    private var samplesBuffer: [Double] = []
    private var filtered: Double = 0
    private var lastMs: Double = 0

    public var samples: Int { samplesBuffer.count }
    public private(set) var stableMs: Double = 0

    public init() {}

    public func observe(_ value: Double, nowMs: Double) {
        samplesBuffer.append(value)
        if samplesBuffer.count > 5 {
            samplesBuffer.removeFirst()
        }

        let sorted = samplesBuffer.sorted()
        let median = sorted[(sorted.count - 1) / 2]

        if samplesBuffer.count <= 3 {
            stableMs = median
            filtered = median
            lastMs = nowMs
            return
        }

        let dt = min(max(nowMs - lastMs, 0), 3000)
        let alpha = 1.0 - exp(-dt / 1500.0)
        lastMs = nowMs
        filtered += (median - filtered) * alpha

        if samplesBuffer.count >= 3, abs(filtered - stableMs) >= 5.0 {
            stableMs = (filtered / 2.0).rounded(.toNearestOrEven) * 2.0
        }
    }
}
