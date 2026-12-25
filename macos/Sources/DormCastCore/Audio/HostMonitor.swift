import AudioToolbox
import CoreAudio
import Foundation
import os

/// Plays back the host's own Opus stream (`monitorPayload ?? payload`) through the selected
/// physical output device, aligned with the shared `SyncCoordinator` timeline target.
public final class HostMonitor: HostMonitorProtocol, @unchecked Sendable {
    private struct MetricsState {
        var status: String = "准备主机同步播放"
        var baseOutputMs: Double = 0
        var estimatedOutputMs: Double = 0
        var alignmentErrorMs: Double = 0
        var decodedSamples: Int64 = 0
    }

    private let engine: AudioEngineProtocol
    private let outputDeviceId: String?
    private let sync: SyncCoordinatorProtocol

    private let history = TimelinePcmBuffer()
    private let metricsLock = OSAllocatedUnfairLock(initialState: MetricsState())
    private let correctionLock: OSAllocatedUnfairLock<Int>
    private let listenersProviderLock: OSAllocatedUnfairLock<(@Sendable () -> Bool)?>
    private let gainLock = OSAllocatedUnfairLock(initialState: Float(1.0))
    private let decodeLock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "com.dormcast.host-monitor", qos: .userInitiated)

    private var decoder: OpusDecoder?
    private var decodeScratch = [Float](repeating: 0, count: 960 * 2)
    private var renderScratch = [Float](repeating: 0, count: 4096 * 2)

    private var disposed = false
    private var stopped = false
    private var audioUnit: AudioComponentInstance?
    private var activeDeviceObjectID: AudioObjectID = kAudioObjectUnknown
    private var activeDeviceName: String = ""
    private var usingCombinedAggregateOutput = false
    private var cachedBaseOutputMs: Double = 0
    private var cursorFrames: Double = .nan
    private var wasSyncActive: Bool? = nil
    private var watchdogTimer: DispatchSourceTimer?
    private var standaloneOutputASBD = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    public init(
        engine: AudioEngineProtocol,
        outputDeviceId: String?,
        sync: SyncCoordinatorProtocol,
        hardwareCorrectionMs: Int = 0,
        hasRemoteListeners: (@Sendable () -> Bool)? = nil
    ) {
        self.engine = engine
        self.outputDeviceId = outputDeviceId
        self.sync = sync
        let clamped = min(1000, max(-500, hardwareCorrectionMs))
        self.correctionLock = OSAllocatedUnfairLock(initialState: clamped)
        self.listenersProviderLock = OSAllocatedUnfairLock(initialState: hasRemoteListeners)
        self.decoder = try? OpusDecoder(sampleRate: 48_000, channels: 2)
    }

    deinit {
        stop()
    }

    public static func effectivePlayoutTargetMs(
        syncTargetMs: Double,
        hasRemoteListeners: Bool,
        baseOutputMs: Double,
        bufferFrames: Int,
        hardwareCorrectionMs: Int
    ) -> Double {
        if hasRemoteListeners {
            return syncTargetMs
        }
        return baseOutputMs + Double(bufferFrames) / 48.0 + Double(hardwareCorrectionMs) + 8.0
    }

    public var status: String {
        metricsLock.withLock { $0.status }
    }

    public func setHasRemoteListenersProvider(_ provider: (@Sendable () -> Bool)?) {
        listenersProviderLock.withLock { $0 = provider }
    }

    public func snapshot() -> HostMonitorSnapshot {
        let correctionMs = correctionLock.withLock { $0 }
        let provider = listenersProviderLock.withLock { $0 }
        let bypass = provider.map { !$0() } ?? false
        return metricsLock.withLock { state in
            HostMonitorSnapshot(
                status: state.status,
                estimatedOutputMs: state.estimatedOutputMs,
                hardwareCorrectionMs: correctionMs,
                alignmentErrorMs: state.alignmentErrorMs,
                decodedSamples: state.decodedSamples,
                bypassDelay: bypass
            )
        }
    }

    public func setSoftwareGain(_ gain: Float) {
        let clamped = gain.isFinite ? min(max(gain, 0), 1) : 0
        gainLock.withLock { $0 = clamped }
    }

    public func setHardwareCorrectionMs(_ ms: Int) {
        let clamped = min(1000, max(-500, ms))
        correctionLock.withLock { $0 = clamped }
        let totalOutputMs = metricsLock.withLock { state -> Double in
            let total = state.baseOutputMs + Double(clamped)
            state.estimatedOutputMs = total
            return total
        }
        sync.setHostLatency(max(0, totalOutputMs))
    }

    public func receive(_ frame: EncodedFrame) {
        decodeLock.lock()
        defer { decodeLock.unlock() }
        guard !disposed, let decoder else { return }

        let packet = frame.monitorPayload ?? frame.payload
        let frameSize = Int(frame.duration > 0 ? frame.duration : 960)
        do {
            let decodedFrames = try decoder.decode(
                packet: packet,
                frameSize: frameSize,
                into: &decodeScratch,
                decodeFEC: false
            )
            let refSample = Int64((engine.nowMs - Double(BroadcastOptions.timelineStartMs)) * 48.0)
            let sample = TimelinePcmBuffer.unwrap(timestamp: frame.rtpTimestamp, referenceSample: refSample)
            decodeScratch.withUnsafeBufferPointer { buf in
                history.write(
                    startSample: sample,
                    stereoBase: buf.baseAddress!,
                    frameCount: decodedFrames
                )
            }
            metricsLock.withLock { $0.decodedSamples += Int64(decodedFrames) }
        } catch {
            // Skip malformed packet without breaking render continuity.
        }
    }

    public func start() {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.stopped = false
            self.decodeLock.lock()
            self.disposed = false
            if self.decoder == nil {
                self.decoder = try? OpusDecoder(sampleRate: 48_000, channels: 2)
            }
            self.decodeLock.unlock()

            self.setupOutputUnit()
            self.startWatchdog()
        }
    }

    public func stop() {
        lifecycleQueue.sync {
            stopped = true
            watchdogTimer?.cancel()
            watchdogTimer = nil
            if usingCombinedAggregateOutput, let concreteEngine = engine as? AudioEngine {
                _ = concreteEngine.setCombinedOutputRenderCallback(nil)
                usingCombinedAggregateOutput = false
            }
            teardownOutputUnit()
            wasSyncActive = nil
            metricsLock.withLock { $0.status = "主机同步播放已停止" }
        }
        decodeLock.lock()
        disposed = true
        decoder = nil
        decodeLock.unlock()
        history.clear()
    }

    // MARK: - CoreAudio HAL Output Unit / Combined ProcessTap Output

    private func setupOutputUnit() {
        teardownOutputUnit()
        guard !stopped else { return }

        if let concreteEngine = engine as? AudioEngine,
           let info = concreteEngine.combinedOutputInfo,
           concreteEngine.setCombinedOutputRenderCallback({ [weak self] ioData, format in
               self?.render(into: ioData, format: format)
           }) {
            let baseLatency = CoreAudioDevices.outputLatencyMs(for: info.deviceID)
            cachedBaseOutputMs = baseLatency
            let correctionMs = correctionLock.withLock { $0 }
            let totalOutputMs = baseLatency + Double(correctionMs)
            sync.setHostLatency(max(0, totalOutputMs))

            cursorFrames = .nan
            wasSyncActive = nil
            activeDeviceObjectID = info.deviceID
            activeDeviceName = info.deviceName
            usingCombinedAggregateOutput = true

            metricsLock.withLock {
                $0.baseOutputMs = baseLatency
                $0.estimatedOutputMs = totalOutputMs
                $0.status = "主机同步播放 · \(info.deviceName)"
            }
            AppLog.write(
                "HostMonitor attached to combined ProcessTap output: \(info.deviceName) (sr=\(info.format.mSampleRate), ch=\(info.format.mChannelsPerFrame), flags=\(info.format.mFormatFlags), baseLatencyMs=\(String(format: "%.1f", baseLatency)))",
                category: "HostMonitor"
            )
            return
        }

        usingCombinedAggregateOutput = false

        guard let selected = CoreAudioDevices.resolvePhysicalOutput(preferredId: outputDeviceId),
              let deviceID = CoreAudioDevices.deviceObjectID(forUID: selected.id) else {
            metricsLock.withLock { $0.status = "主机扬声器暂不可用，正在重连" }
            AppLog.write("HostMonitor could not resolve physical output device (preferred=\(outputDeviceId ?? "nil"))", level: .warning, category: "HostMonitor")
            return
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            metricsLock.withLock { $0.status = "主机扬声器初始化失败" }
            return
        }

        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let unit else {
            metricsLock.withLock { $0.status = "主机扬声器初始化失败" }
            return
        }

        var targetDeviceID = deviceID
        let setDevStatus = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &targetDeviceID,
            UInt32(MemoryLayout<AudioObjectID>.size)
        )
        guard setDevStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            metricsLock.withLock { $0.status = "主机扬声器暂不可用，正在重连" }
            return
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let setFormatStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard setFormatStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            metricsLock.withLock { $0.status = "主机扬声器格式配置失败" }
            return
        }

        var callbackStruct = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData in
                guard let ioData else { return noErr }
                let monitor = Unmanaged<HostMonitor>.fromOpaque(inRefCon).takeUnretainedValue()
                monitor.render(frames: Int(inNumberFrames), ioData: ioData)
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        standaloneOutputASBD = asbd
        let setCbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard setCbStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            metricsLock.withLock { $0.status = "主机扬声器回调配置失败" }
            return
        }

        guard AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            metricsLock.withLock { $0.status = "主机扬声器暂不可用，正在重连" }
            return
        }

        let baseLatency = CoreAudioDevices.outputLatencyMs(for: deviceID)
        cachedBaseOutputMs = baseLatency
        let correctionMs = correctionLock.withLock { $0 }
        let totalOutputMs = baseLatency + Double(correctionMs)
        sync.setHostLatency(max(0, totalOutputMs))

        cursorFrames = .nan
        wasSyncActive = nil
        audioUnit = unit
        activeDeviceObjectID = deviceID
        activeDeviceName = selected.name

        guard AudioOutputUnitStart(unit) == noErr else {
            teardownOutputUnit()
            metricsLock.withLock { $0.status = "主机扬声器暂不可用，正在重连" }
            AppLog.write("HostMonitor AudioOutputUnitStart failed for \(selected.name)", level: .warning, category: "HostMonitor")
            return
        }

        AppLog.write(
            "HostMonitor started standalone HALOutput on \(selected.name) (baseLatencyMs=\(String(format: "%.1f", baseLatency)))",
            category: "HostMonitor"
        )
        metricsLock.withLock {
            $0.baseOutputMs = baseLatency
            $0.estimatedOutputMs = totalOutputMs
            $0.status = "主机同步播放 · \(selected.name)"
        }
    }

    private func teardownOutputUnit() {
        if let unit = audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            audioUnit = nil
        }
        activeDeviceObjectID = kAudioObjectUnknown
    }

    private func startWatchdog() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.checkDeviceHealth()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func checkDeviceHealth() {
        guard !stopped else { return }

        if usingCombinedAggregateOutput {
            if let concreteEngine = engine as? AudioEngine,
               let info = concreteEngine.combinedOutputInfo,
               CoreAudioDevices.isDeviceAlive(info.deviceID) {
                return
            }
            usingCombinedAggregateOutput = false
            setupOutputUnit()
            return
        }

        if audioUnit == nil || activeDeviceObjectID == kAudioObjectUnknown || !CoreAudioDevices.isDeviceAlive(activeDeviceObjectID) {
            setupOutputUnit()
            return
        }

        if outputDeviceId == nil,
           let defaultOut = CoreAudioDevices.defaultOutputObjectID(),
           defaultOut != activeDeviceObjectID,
           let physical = CoreAudioDevices.resolvePhysicalOutput(preferredId: nil),
           let physicalID = CoreAudioDevices.deviceObjectID(forUID: physical.id),
           physicalID != activeDeviceObjectID {
            setupOutputUnit()
        }
    }

    private func render(frames: Int, ioData: UnsafeMutablePointer<AudioBufferList>) {
        render(into: ioData, format: standaloneOutputASBD, explicitFrameCount: frames)
    }

    func render(
        into ioData: UnsafeMutablePointer<AudioBufferList>,
        format: AudioStreamBasicDescription,
        explicitFrameCount: Int? = nil
    ) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard abl.count > 0 else { return }

        let isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            || (abl.count >= 2 && abl[0].mNumberChannels == 1)

        let bytesPerSample = max(Int(format.mBitsPerChannel) / 8, 4)
        let bufferChannels = max(Int(abl[0].mNumberChannels), 1)
        let inferredBytesPerFrame = format.mBytesPerFrame > 0
            ? Int(format.mBytesPerFrame)
            : (isNonInterleaved ? bytesPerSample : bytesPerSample * bufferChannels)

        let frames: Int
        if let explicitFrameCount {
            frames = explicitFrameCount
        } else if inferredBytesPerFrame > 0 {
            frames = Int(abl[0].mDataByteSize) / inferredBytesPerFrame
        } else {
            frames = 0
        }

        guard frames > 0, frames * 2 <= renderScratch.count else {
            for idx in 0..<abl.count {
                if let ptr = abl[idx].mData, abl[idx].mDataByteSize > 0 {
                    memset(ptr, 0, Int(abl[idx].mDataByteSize))
                }
            }
            return
        }

        let nowMs = engine.nowMs
        let correctionMs = correctionLock.withLock { $0 }
        let syncActive = listenersProviderLock.withLock { $0 }?() ?? true
        let modeChanged = (wasSyncActive != nil && wasSyncActive != syncActive)
        if wasSyncActive != syncActive {
            wasSyncActive = syncActive
            if !activeDeviceName.isEmpty {
                let name = activeDeviceName
                metricsLock.withLock {
                    $0.status = syncActive ? "主机同步播放 · \(name)" : "主机低延迟直出 · \(name)"
                }
            }
        }
        let common = Self.effectivePlayoutTargetMs(
            syncTargetMs: sync.state(nowMs: nowMs).playoutTargetMs,
            hasRemoteListeners: syncActive,
            baseOutputMs: cachedBaseOutputMs,
            bufferFrames: frames,
            hardwareCorrectionMs: correctionMs
        )
        let desired = (nowMs + cachedBaseOutputMs + Double(correctionMs) - Double(BroadcastOptions.timelineStartMs) - common) * 48.0

        let discontinuity = cursorFrames.isNaN || modeChanged || abs(desired - cursorFrames) > 48_000.0 / 4.0
        if discontinuity {
            cursorFrames = desired
        }

        let alignmentErrMs = (cursorFrames - desired) / 48.0
        let outSampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000.0
        let rateRatio = 48_000.0 / outSampleRate
        let errFrames = desired - cursorFrames
        let tracking: Double
        if abs(errFrames) < 96.0 {
            tracking = 1.0
        } else {
            tracking = 1.0 + min(max(errFrames / 48_000.0, -0.008), 0.008)
        }
        let step = rateRatio * tracking

        cursorFrames = renderScratch.withUnsafeMutableBufferPointer { scratch in
            let nextPos = history.read(
                position: cursorFrames,
                step: step,
                into: scratch.baseAddress!,
                frameCount: frames
            )
            if discontinuity {
                let fadeCount = min(frames, 240)
                for i in 0..<fadeCount {
                    let gain = Float(i) / 240.0
                    scratch[i * 2] *= gain
                    scratch[i * 2 + 1] *= gain
                }
            }

            let monitorGain = gainLock.withLock { $0 }
            if monitorGain <= 0.0001 {
                scratch.baseAddress?.update(repeating: 0, count: frames * 2)
            } else if monitorGain < 0.9999 {
                let count = frames * 2
                for i in 0..<count {
                    scratch[i] *= monitorGain
                }
            }

            if isNonInterleaved {
                if let ch0 = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        ch0[i] = scratch[i * 2]
                    }
                }
                if abl.count > 1, let ch1 = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        ch1[i] = scratch[i * 2 + 1]
                    }
                }
                if abl.count > 2 {
                    for bufIdx in 2..<abl.count {
                        if let extra = abl[bufIdx].mData, abl[bufIdx].mDataByteSize > 0 {
                            memset(extra, 0, Int(abl[bufIdx].mDataByteSize))
                        }
                    }
                }
            } else if let outData = abl[0].mData {
                let outPtr = outData.assumingMemoryBound(to: Float.self)
                let outChannels = max(bufferChannels, Int(format.mChannelsPerFrame), 2)
                if outChannels == 2 {
                    outPtr.update(from: scratch.baseAddress!, count: frames * 2)
                } else {
                    for i in 0..<frames {
                        let base = i * outChannels
                        outPtr[base] = scratch[i * 2]
                        outPtr[base + 1] = scratch[i * 2 + 1]
                        for c in 2..<outChannels {
                            outPtr[base + c] = 0
                        }
                    }
                }
            }
            return nextPos
        }

        metricsLock.withLock {
            $0.alignmentErrorMs = alignmentErrMs
        }
    }
}
