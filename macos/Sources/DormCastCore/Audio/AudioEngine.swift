import COpus
import CoreAudio
import Foundation
import os

public final class AudioEngine: AudioEngineProtocol, @unchecked Sendable {
    public static let timelineStartMs = BroadcastOptions.timelineStartMs
    public static let defaultFrameMs = BroadcastOptions.defaultFrameMs
    public static let bitrateBps = BroadcastOptions.defaultBitrateBps
    public static let sampleRate = BroadcastOptions.defaultSampleRate
    public static let channels = BroadcastOptions.defaultChannels

    private struct ConfigState {
        var encodeLocalMonitor: Bool
        var masterGain: Float = 1.0
        var onFrameReady: (@Sendable (EncodedFrame) -> Void)?
    }

    private struct StatsState {
        var frames: Int64 = 0
        var underruns: Int64 = 0
        var skipped: Int64 = 0
        var sequence: Int64 = 0
        var maxEncodeMs: Double = 0
        var failure: Error?
    }

    public let frameMs: Int
    public let captureDeviceId: String?
    public let outputDeviceId: String?
    public let hostPlayback: Bool
    public let muteMode: ProcessTapMuteMode?

    private let ring = PcmRing(capacity: PcmRing.defaultCapacity)
    private let configLock: OSAllocatedUnfairLock<ConfigState>
    private let statsLock = OSAllocatedUnfairLock(initialState: StatsState())
    private let lifecycleLock = NSLock()

    private var source: ProcessTapSource?
    private var encoderThread: Thread?
    private var stopSemaphore = DispatchSemaphore(value: 0)
    private let stopFlag = OSAllocatedUnfairLock(initialState: false)
    private var epochNs: UInt64 = 0

    public init(
        frameMs: Int = AudioEngine.defaultFrameMs,
        captureDeviceId: String? = nil,
        outputDeviceId: String? = nil,
        hostPlayback: Bool = true,
        encodeLocalMonitor: Bool = false,
        muteMode: ProcessTapMuteMode? = nil
    ) {
        self.frameMs = (frameMs == 10 || frameMs == 20) ? frameMs : Self.defaultFrameMs
        self.captureDeviceId = captureDeviceId
        self.outputDeviceId = outputDeviceId
        self.hostPlayback = hostPlayback
        self.muteMode = muteMode
        self.configLock = OSAllocatedUnfairLock(
            initialState: ConfigState(encodeLocalMonitor: encodeLocalMonitor)
        )
    }

    deinit {
        stop()
    }

    public var encodeLocalMonitor: Bool {
        get { configLock.withLock { $0.encodeLocalMonitor } }
        set { configLock.withLock { $0.encodeLocalMonitor = newValue } }
    }

    public var onFrameReady: (@Sendable (EncodedFrame) -> Void)? {
        get { configLock.withLock { $0.onFrameReady } }
        set { configLock.withLock { $0.onFrameReady = newValue } }
    }

    public var nowMs: Double {
        let base = epochNs
        guard base > 0 else { return 0 }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= base else { return 0 }
        return Double(now - base) / 1_000_000.0
    }

    public var deviceName: String {
        source?.deviceName ?? "未启动"
    }

    public var captureStatus: String {
        source?.status ?? "未启动"
    }

    public var peak: Double {
        source?.peak ?? 0
    }

    public var failure: Error? {
        statsLock.withLock { $0.failure }
    }

    public var combinedOutputInfo: (deviceID: AudioObjectID, deviceName: String, format: AudioStreamBasicDescription)? {
        guard let src = source,
              src.combinedOutputActive,
              src.combinedOutputDeviceID != kAudioObjectUnknown,
              let devName = src.combinedOutputDeviceName,
              let format = src.combinedOutputASBD else {
            return nil
        }
        return (src.combinedOutputDeviceID, devName, format)
    }

    @discardableResult
    public func setCombinedOutputRenderCallback(_ callback: ProcessTapSource.CombinedOutputRenderCallback?) -> Bool {
        guard let src = source else { return false }
        src.setOutputRenderCallback(callback)
        return src.combinedOutputActive
    }

    public func setMasterGain(_ gain: Float) {
        let clamped: Float = gain.isFinite ? min(max(gain, 0), 1) : 1
        configLock.withLock { $0.masterGain = clamped }
    }

    public func snapshot() -> AudioEngineSnapshot {
        let masterGain = configLock.withLock { $0.masterGain }
        let stats = statsLock.withLock { $0 }
        let src = source
        return AudioEngineSnapshot(
            device: src?.deviceName,
            capture: src?.status ?? "未启动",
            frameMs: frameMs,
            sampleRate: Self.sampleRate,
            channels: Self.channels,
            bitrate: Self.bitrateBps,
            masterGain: masterGain,
            capturedSamples: src?.capturedSamples ?? 0,
            peak: src?.peak ?? 0,
            actualCaptureBufferMs: src?.actualBufferMs ?? 0,
            captureDiscontinuities: src?.discontinuities ?? 0,
            frames: stats.frames,
            sourceSamples: stats.sequence,
            bufferMs: Double(ring.count) / 96.0,
            droppedPcmMs: Double(ring.droppedSamples) / 96.0,
            underrunFrames: stats.underruns,
            skippedFrames: stats.skipped,
            maxEncodeMs: stats.maxEncodeMs,
            error: stats.failure?.localizedDescription
        )
    }

    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        if encoderThread != nil {
            return
        }

        stopFlag.withLock { $0 = false }
        stopSemaphore = DispatchSemaphore(value: 0)
        statsLock.withLock { $0 = StatsState() }
        ring.clear()

        epochNs = DispatchTime.now().uptimeNanoseconds

        let captureSource = ProcessTapSource(
            ring: ring,
            deviceId: captureDeviceId,
            outputDeviceId: outputDeviceId,
            hostPlayback: hostPlayback,
            muteMode: muteMode
        )
        do {
            try captureSource.start()
        } catch {
            statsLock.withLock { $0.failure = error }
            throw error
        }
        self.source = captureSource

        let thread = Thread { [weak self] in
            self?.runEncodeLoop()
        }
        thread.name = "DormCast Opus timeline"
        thread.qualityOfService = .userInteractive
        self.encoderThread = thread
        thread.start()
    }

    public func stop() {
        lifecycleLock.lock()
        let thread = encoderThread
        let src = source
        encoderThread = nil
        source = nil
        lifecycleLock.unlock()

        stopFlag.withLock { $0 = true }
        stopSemaphore.signal()

        if let thread {
            while !thread.isFinished {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        src?.stop()
    }

    // MARK: - Encode Loop

    private func runEncodeLoop() {
        do {
            let encoder = try OpusEncoder(
                sampleRate: Int32(Self.sampleRate),
                channels: Int32(Self.channels),
                application: OPUS_APPLICATION_AUDIO,
                bitrate: Int32(Self.bitrateBps),
                complexity: 8,
                signal: OPUS_SIGNAL_MUSIC,
                vbr: true,
                constrainedVBR: true,
                dtx: false,
                inbandFEC: true,
                packetLossPercent: 5
            )

            let wantsLocal = configLock.withLock { $0.encodeLocalMonitor }
            var localEncoder: OpusEncoder? = wantsLocal
                ? try OpusEncoder(
                    sampleRate: Int32(Self.sampleRate),
                    channels: Int32(Self.channels),
                    application: OPUS_APPLICATION_AUDIO,
                    bitrate: Int32(Self.bitrateBps),
                    complexity: 8,
                    signal: OPUS_SIGNAL_MUSIC,
                    vbr: true,
                    constrainedVBR: true,
                    dtx: false,
                    inbandFEC: false,
                    packetLossPercent: 0
                )
                : nil

            let frameSize = 48 * frameMs
            let sampleCount = frameSize * Self.channels
            var pcm = [Float](repeating: 0, count: sampleCount)
            var encodedBuffer = [UInt8](repeating: 0, count: 1200)

            var sampleIndex: Int64 = 0
            let periodNs = UInt64(frameMs) * 1_000_000
            var nextNs = epochNs + UInt64(Self.timelineStartMs) * 1_000_000

            while !stopFlag.withLock({ $0 }) {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs < nextNs {
                    _ = stopSemaphore.wait(timeout: DispatchTime(uptimeNanoseconds: nextNs))
                    continue
                }

                let missed = Int64((nowNs - nextNs) / periodNs)
                if missed > 0 {
                    sampleIndex += missed * Int64(frameSize)
                    nextNs += UInt64(missed) * periodNs
                    statsLock.withLock { $0.skipped += missed }
                    ring.clear(countDropped: true)
                }

                if let src = source {
                    let lastPkt = src.lastPacketNs
                    if lastPkt != 0, nowNs > lastPkt, (nowNs - lastPkt) > 80_000_000 {
                        ring.clear(countDropped: true)
                    }
                }

                if ring.read(into: &pcm) < sampleCount {
                    statsLock.withLock { $0.underruns += 1 }
                }

                let encodeBeginNs = DispatchTime.now().uptimeNanoseconds

                // Lazy-allocate local monitor encoder if toggled on after start.
                let cfg = configLock.withLock { $0 }
                if cfg.encodeLocalMonitor, localEncoder == nil {
                    localEncoder = try OpusEncoder(
                        sampleRate: Int32(Self.sampleRate),
                        channels: Int32(Self.channels),
                        application: OPUS_APPLICATION_AUDIO,
                        bitrate: Int32(Self.bitrateBps),
                        complexity: 8,
                        signal: OPUS_SIGNAL_MUSIC,
                        vbr: true,
                        constrainedVBR: true,
                        dtx: false,
                        inbandFEC: false,
                        packetLossPercent: 0
                    )
                }

                // Keep a separate unscaled monitor payload so host physical output volume
                // doesn't double-attenuate or lose precision at low gain.
                var monitorPayload: Data?
                if cfg.encodeLocalMonitor, let localEnc = localEncoder {
                    let localBytes = try pcm.withUnsafeBufferPointer { pcmPtr in
                        try encodedBuffer.withUnsafeMutableBufferPointer { outPtr in
                            try localEnc.encode(
                                pcm: pcmPtr.baseAddress!,
                                frameSize: frameSize,
                                output: outPtr.baseAddress!,
                                maxDataBytes: outPtr.count
                            )
                        }
                    }
                    monitorPayload = Data(encodedBuffer[..<localBytes])
                }

                let gain = cfg.masterGain
                if gain != 1.0 {
                    for i in 0..<sampleCount {
                        pcm[i] *= gain
                    }
                }

                let netBytes = try pcm.withUnsafeBufferPointer { pcmPtr in
                    try encodedBuffer.withUnsafeMutableBufferPointer { outPtr in
                        try encoder.encode(
                            pcm: pcmPtr.baseAddress!,
                            frameSize: frameSize,
                            output: outPtr.baseAddress!,
                            maxDataBytes: outPtr.count
                        )
                    }
                }
                let netPayload = Data(encodedBuffer[..<netBytes])

                let encodeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - encodeBeginNs) / 1_000_000.0
                let currentSample = sampleIndex
                sampleIndex += Int64(frameSize)
                let updatedSequence = sampleIndex
                nextNs += periodNs

                statsLock.withLock { stats in
                    if encodeElapsedMs > stats.maxEncodeMs {
                        stats.maxEncodeMs = encodeElapsedMs
                    }
                    stats.sequence = updatedSequence
                    stats.frames += 1
                }

                let frame = EncodedFrame(
                    payload: netPayload,
                    rtpTimestamp: UInt32(truncatingIfNeeded: currentSample),
                    duration: UInt32(frameSize),
                    capturedAtNs: nowNs,
                    monitorPayload: monitorPayload
                )
                cfg.onFrameReady?(frame)
            }
        } catch {
            statsLock.withLock { $0.failure = error }
        }
    }
}
