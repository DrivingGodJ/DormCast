import AudioToolbox
import CoreAudio
import Foundation
import os

public enum ProcessTapError: LocalizedError, Sendable {
    case unsupportedOS
    case selfProcessUnavailable
    case permissionDeniedOrTapFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)
    case converterFailed(OSStatus)
    case inputDeviceUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "系统音频采集 (Process Tap) 需要 macOS 14.2 或更高版本，请在设置中选择虚拟声卡或输入设备。"
        case .selfProcessUnavailable:
            return "无法定位当前应用的 CoreAudio 进程对象。"
        case .permissionDeniedOrTapFailed(let status):
            return "无法创建系统音频采集 Tap (OSStatus=\(status))。请前往“系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制”允许 DormCast 访问“仅系统音频录制”。"
        case .aggregateDeviceFailed(let status):
            return "创建系统音频聚合采集设备失败 (OSStatus=\(status))。"
        case .ioProcFailed(let status):
            return "启动音频采集 IO 回调失败 (OSStatus=\(status))。"
        case .converterFailed(let status):
            return "初始化 48kHz 立体声重采样器失败 (OSStatus=\(status))。"
        case .inputDeviceUnavailable(let id):
            return "采集设备不可用：\(id)"
        }
    }
}

/// Controls how CoreAudio Process Tap handles local hardware output while DormCast is capturing.
public enum ProcessTapMuteMode: Sendable {
    /// Mutes the tapped processes on hardware output while the tap is active.
    /// Used when `hostPlayback == true` (synchronized playback via `HostMonitor` avoids double-echo)
    /// or when silent broadcast-only capture is explicitly desired.
    case mutedWhenTapped
    /// Leaves macOS hardware audio playback unmuted while tapping.
    /// Used when `hostPlayback == false` and local Mac playback should continue directly without HostMonitor.
    case unmuted
    /// Always mutes tapped processes on hardware output.
    case muted

    @available(macOS 14.2, *)
    var caBehavior: CATapMuteBehavior {
        switch self {
        case .mutedWhenTapped: return .mutedWhenTapped
        case .unmuted: return .unmuted
        case .muted: return .muted
        }
    }

    public static func defaultMode(hostPlayback: Bool, muteLocalWhenBroadcastOnly: Bool = true) -> ProcessTapMuteMode {
        if hostPlayback {
            return .mutedWhenTapped
        }
        return muteLocalWhenBroadcastOnly ? .mutedWhenTapped : .unmuted
    }
}

/// Captures 48kHz stereo Float32 PCM into a bounded `PcmRing` using either:
/// - macOS 14.2+ CoreAudio Process Tap (`AudioHardwareCreateProcessTap` + private aggregate device), or
/// - A specific CoreAudio input / virtual loopback device (e.g., BlackHole, MixLine, microphone).
public final class ProcessTapSource: @unchecked Sendable {
    public typealias CombinedOutputRenderCallback = @Sendable (
        _ ioData: UnsafeMutablePointer<AudioBufferList>,
        _ format: AudioStreamBasicDescription
    ) -> Void

    private struct MetricsState {
        var deviceName: String = "等待音频设备"
        var status: String = "未启动"
        var capturedSamples: Int64 = 0
        var lastPacketNs: UInt64 = 0
        var peak: Double = 0
        var actualBufferMs: Double = 0
        var discontinuities: Int64 = 0
        var lastError: Error?
    }

    private struct OutputRouteState {
        var active: Bool = false
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var deviceName: String?
        var asbd: AudioStreamBasicDescription?
        var callback: CombinedOutputRenderCallback?
    }

    private let ring: PcmRing
    private let deviceId: String?
    private let outputDeviceId: String?
    private let hostPlayback: Bool
    private let muteMode: ProcessTapMuteMode

    private let metricsLock = OSAllocatedUnfairLock(initialState: MetricsState())
    private let outputStateLock = OSAllocatedUnfairLock(initialState: OutputRouteState())
    private let lifecycleQueue = DispatchQueue(label: "com.dormcast.capture-source", qos: .userInitiated)
    private var stopFlag = false
    private var retryTimer: DispatchSourceTimer?

    // Active CoreAudio handles (owned on lifecycleQueue)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var captureDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ownsAggregateDevice = false
    private var ioProcID: AudioDeviceIOProcID?
    private var ioProcStarted = false
    private var excludedProcessIDs: [AudioObjectID] = []
    private var activeTapUUID: UUID?
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?

    // Real-time IO state (allocated before AudioDeviceStart, freed after AudioDeviceStop + DestroyIOProcID)
    private var activeConverter: AudioConverterRef?
    private var inputASBD = AudioStreamBasicDescription()
    private var scratchInterleaved: [Float] = []
    private var scratchConverted: [Float] = []
    private var converterSourceBufferList: UnsafeMutablePointer<AudioBufferList>?

    public init(
        ring: PcmRing,
        deviceId: String? = nil,
        outputDeviceId: String? = nil,
        hostPlayback: Bool = true,
        muteMode: ProcessTapMuteMode? = nil
    ) {
        self.ring = ring
        self.deviceId = deviceId
        self.outputDeviceId = outputDeviceId
        self.hostPlayback = hostPlayback
        self.muteMode = muteMode ?? ProcessTapMuteMode.defaultMode(hostPlayback: hostPlayback)
    }

    deinit {
        stop()
    }

    public var deviceName: String {
        metricsLock.withLock { $0.deviceName }
    }

    public var status: String {
        metricsLock.withLock { $0.status }
    }

    public var capturedSamples: Int64 {
        metricsLock.withLock { $0.capturedSamples }
    }

    public var lastPacketNs: UInt64 {
        metricsLock.withLock { $0.lastPacketNs }
    }

    public var lastError: Error? {
        metricsLock.withLock { $0.lastError }
    }

    public var peak: Double {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        return metricsLock.withLock { state in
            guard state.lastPacketNs > 0, nowNs >= state.lastPacketNs,
                  (nowNs - state.lastPacketNs) <= 100_000_000 else {
                return 0
            }
            return state.peak
        }
    }

    public var actualBufferMs: Double {
        metricsLock.withLock { $0.actualBufferMs }
    }

    public var discontinuities: Int64 {
        metricsLock.withLock { $0.discontinuities }
    }

    public var combinedOutputActive: Bool {
        outputStateLock.withLock { $0.active }
    }

    public var combinedOutputDeviceID: AudioObjectID {
        outputStateLock.withLock { $0.deviceID }
    }

    public var combinedOutputDeviceName: String? {
        outputStateLock.withLock { $0.deviceName }
    }

    public var combinedOutputASBD: AudioStreamBasicDescription? {
        outputStateLock.withLock { $0.asbd }
    }

    public func setOutputRenderCallback(_ callback: CombinedOutputRenderCallback?) {
        outputStateLock.withLock { $0.callback = callback }
    }

    public func start() throws {
        var startError: Error?
        lifecycleQueue.sync {
            stopFlag = false
            do {
                try startCapturePipeline()
                scheduleWatchdog()
            } catch {
                metricsLock.withLock {
                    $0.status = error.localizedDescription
                    $0.lastError = error
                }
                teardownCapturePipeline()
                startError = error
            }
        }
        if let startError {
            throw startError
        }
    }

    public func stop() {
        lifecycleQueue.sync {
            stopFlag = true
            retryTimer?.cancel()
            retryTimer = nil
            teardownCapturePipeline()
            ring.clear()
            metricsLock.withLock {
                $0.peak = 0
                $0.status = "已释放"
            }
        }
    }

    // MARK: - Capture Setup & Teardown

    private var wantsProcessTap: Bool {
        let trimmed = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty || trimmed == CoreAudioDevices.processTapDeviceId
    }

    private func startCapturePipeline() throws {
        teardownCapturePipeline()
        ring.clear()

        if wantsProcessTap {
            guard #available(macOS 14.2, *) else {
                throw ProcessTapError.unsupportedOS
            }
            try startProcessTapCapture()
        } else {
            try startDeviceInputCapture(deviceUID: deviceId!)
        }
    }

    @available(macOS 14.2, *)
    private func startProcessTapCapture() throws {
        guard let selfProcess = CoreAudioDevices.selfProcessObjectID() else {
            throw ProcessTapError.selfProcessUnavailable
        }

        let conflictingMixers = CoreAudioDevices.detectConflictingAudioMixers()
        if !conflictingMixers.isEmpty {
            var seen = Set<String>()
            let names = conflictingMixers.compactMap { seen.insert($0.name).inserted ? $0.name : nil }
            let detail = conflictingMixers.map { "\($0.name)(pid=\($0.pid),obj=\($0.processObjectID))" }.joined(separator: ", ")
            AppLog.write(
                "Blocked ProcessTap start due to conflicting CoreAudio mixer(s): \(detail)",
                level: .error,
                category: "ProcessTapSource"
            )
            throw CoreAudioDeviceError.conflictingAudioMixersRunning(names)
        }

        var excluded = CoreAudioDevices.excludedTapProcessObjectIDs()
        if excluded.isEmpty {
            excluded = [selfProcess]
        }
        excludedProcessIDs = excluded

        let tapUUID = UUID()
        activeTapUUID = tapUUID
        let tapDesc = makeTapDescription(excludingProcessIDs: excluded, uuid: tapUUID)

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            AppLog.write("AudioHardwareCreateProcessTap failed (OSStatus=\(tapStatus))", level: .error, category: "ProcessTapSource")
            throw ProcessTapError.permissionDeniedOrTapFailed(tapStatus)
        }
        tapID = createdTapID

        let tapUID = readTapUID(tapID: createdTapID) ?? tapUUID.uuidString
        let tapFormat = readTapFormat(tapID: createdTapID)

        let aggUID = "\(CoreAudioDevices.internalTapUIDPrefix)\(UUID().uuidString)"
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: 1
        ]

        var createdAggID = AudioObjectID(kAudioObjectUnknown)
        var usedCombinedOutput = false

        if hostPlayback,
           let selectedOut = CoreAudioDevices.resolvePhysicalOutput(preferredId: outputDeviceId),
           let outObjID = CoreAudioDevices.deviceObjectID(forUID: selectedOut.id) {
            let combinedAggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "DormCast Process Tap + Output",
                kAudioAggregateDeviceUIDKey: aggUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceMainSubDeviceKey: selectedOut.id,
                kAudioAggregateDeviceClockDeviceKey: selectedOut.id,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: selectedOut.id]
                ],
                kAudioAggregateDeviceTapListKey: [tapEntry]
            ]
            var candidateAggID = AudioObjectID(kAudioObjectUnknown)
            let combinedStatus = AudioHardwareCreateAggregateDevice(combinedAggDesc as CFDictionary, &candidateAggID)
            if combinedStatus == noErr, candidateAggID != kAudioObjectUnknown,
               let outFormat = readDeviceOutputFormat(deviceID: candidateAggID) {
                createdAggID = candidateAggID
                usedCombinedOutput = true
                outputStateLock.withLock {
                    $0.active = true
                    $0.deviceID = outObjID
                    $0.deviceName = selectedOut.name
                    $0.asbd = outFormat
                }
                AppLog.write(
                    "Created combined ProcessTap aggregate device (aggID=\(candidateAggID), output=\(selectedOut.name), sr=\(outFormat.mSampleRate), ch=\(outFormat.mChannelsPerFrame), flags=\(outFormat.mFormatFlags))",
                    category: "ProcessTapSource"
                )
            } else {
                if candidateAggID != kAudioObjectUnknown {
                    AudioHardwareDestroyAggregateDevice(candidateAggID)
                }
                AppLog.write(
                    "Combined ProcessTap aggregate failed (status=\(combinedStatus)); falling back to tap-only aggregate",
                    level: .warning,
                    category: "ProcessTapSource"
                )
            }
        }

        if !usedCombinedOutput {
            outputStateLock.withLock {
                $0.active = false
                $0.deviceID = kAudioObjectUnknown
                $0.deviceName = nil
                $0.asbd = nil
            }
            let aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "DormCast Process Tap",
                kAudioAggregateDeviceUIDKey: aggUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [tapEntry]
            ]
            let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
            guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
                teardownCapturePipeline()
                throw ProcessTapError.aggregateDeviceFailed(aggStatus)
            }
        }

        captureDeviceID = createdAggID
        ownsAggregateDevice = true

        let format = tapFormat ?? readDeviceInputFormat(deviceID: createdAggID) ?? defaultTargetASBD()
        try startIOProc(deviceID: createdAggID, format: format)

        installProcessListListener()
        refreshTapExclusionListIfNeeded()

        let modeDesc = muteMode == .unmuted ? "透传" : (hostPlayback ? "同步发声" : "仅广播 · 本机静音")
        AppLog.write(
            "ProcessTap started (tapID=\(createdTapID), aggID=\(createdAggID), excluded=\(excludedProcessIDs), muteMode=\(muteMode), combinedOutput=\(usedCombinedOutput), inSr=\(format.mSampleRate), inCh=\(format.mChannelsPerFrame))",
            category: "ProcessTapSource"
        )
        metricsLock.withLock {
            $0.deviceName = "系统音频 (Process Tap)"
            $0.status = "系统音频采集 (\(modeDesc)) · 48kHz · 立体声"
            $0.lastError = nil
        }
    }

    @available(macOS 14.2, *)
    private func makeTapDescription(excludingProcessIDs: [AudioObjectID], uuid: UUID) -> CATapDescription {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludingProcessIDs)
        tapDesc.name = "DormCast System Tap"
        tapDesc.uuid = uuid
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = muteMode.caBehavior
        return tapDesc
    }

    @available(macOS 14.2, *)
    private func installProcessListListener() {
        removeProcessListListener()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshTapExclusionListIfNeeded()
        }
        processListListenerBlock = block
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, lifecycleQueue, block)
    }

    private func removeProcessListListener() {
        guard let block = processListListenerBlock else { return }
        processListListenerBlock = nil
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, lifecycleQueue, block)
    }

    @available(macOS 14.2, *)
    private func refreshTapExclusionListIfNeeded() {
        guard !stopFlag, tapID != kAudioObjectUnknown, let tapUUID = activeTapUUID else { return }
        let updated = CoreAudioDevices.excludedTapProcessObjectIDs()
        guard !updated.isEmpty, updated != excludedProcessIDs else { return }
        excludedProcessIDs = updated
        let updatedDesc = makeTapDescription(excludingProcessIDs: updated, uuid: tapUUID)
        updateTapDescription(tapID: tapID, description: updatedDesc)
        AppLog.write("Updated ProcessTap exclusion list to \(updated)", category: "ProcessTapSource")
    }

    @available(macOS 14.2, *)
    private func updateTapDescription(tapID: AudioObjectID, description: CATapDescription) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(tapID, &address) else { return }
        var unmanaged: Unmanaged<CATapDescription>? = Unmanaged.passUnretained(description)
        let size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        _ = AudioObjectSetPropertyData(tapID, &address, 0, nil, size, &unmanaged)
    }

    private func startDeviceInputCapture(deviceUID: String) throws {
        guard let devID = CoreAudioDevices.deviceObjectID(forUID: deviceUID) else {
            throw ProcessTapError.inputDeviceUnavailable(deviceUID)
        }
        let devName = CoreAudioDevices.deviceName(forObjectID: devID) ?? deviceUID
        captureDeviceID = devID
        ownsAggregateDevice = false

        let format = readDeviceInputFormat(deviceID: devID) ?? defaultTargetASBD()
        try startIOProc(deviceID: devID, format: format)

        metricsLock.withLock {
            $0.deviceName = devName
            $0.status = "输入设备采集 · 48kHz · 立体声"
            $0.lastError = nil
        }
    }

    private func startIOProc(deviceID: AudioObjectID, format: AudioStreamBasicDescription) throws {
        inputASBD = format
        try configureConverterIfNeeded(from: format)

        let bufferFrames = CoreAudioDevices.uint32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 512
        let maxFrames = max(Int(bufferFrames), 4096)
        scratchInterleaved = [Float](repeating: 0, count: maxFrames * 2)
        scratchConverted = [Float](repeating: 0, count: maxFrames * 2)

        let sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        let actualMs = (Double(bufferFrames) / sampleRate) * 1000.0
        metricsLock.withLock {
            $0.actualBufferMs = actualMs
        }

        var procID: AudioDeviceIOProcID?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let createStatus = AudioDeviceCreateIOProcID(
            deviceID,
            { _, _, inInputData, _, outOutputData, _, inClientData in
                guard let inClientData else { return noErr }
                let source = Unmanaged<ProcessTapSource>.fromOpaque(inClientData).takeUnretainedValue()
                source.handleAudioInput(inInputData)
                source.handleAudioOutput(outOutputData)
                return noErr
            },
            selfPtr,
            &procID
        )
        guard createStatus == noErr, let procID else {
            throw ProcessTapError.ioProcFailed(createStatus)
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            // Destroy IOProc on failure
            AudioDeviceDestroyIOProcID(deviceID, procID)
            ioProcID = nil
            if wantsProcessTap {
                throw ProcessTapError.permissionDeniedOrTapFailed(startStatus)
            }
            throw ProcessTapError.ioProcFailed(startStatus)
        }
        ioProcStarted = true
    }

    private func teardownCapturePipeline() {
        removeProcessListListener()

        if captureDeviceID != kAudioObjectUnknown, let procID = ioProcID {
            if ioProcStarted {
                AudioDeviceStop(captureDeviceID, procID)
                ioProcStarted = false
            }
            AudioDeviceDestroyIOProcID(captureDeviceID, procID)
            ioProcID = nil
        }

        if ownsAggregateDevice, captureDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(captureDeviceID)
        }
        captureDeviceID = kAudioObjectUnknown
        ownsAggregateDevice = false

        if #available(macOS 14.2, *), tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        excludedProcessIDs = []
        activeTapUUID = nil

        outputStateLock.withLock {
            $0.active = false
            $0.deviceID = kAudioObjectUnknown
            $0.deviceName = nil
            $0.asbd = nil
        }

        if let converter = activeConverter {
            AudioConverterDispose(converter)
            activeConverter = nil
        }
    }

    private func scheduleWatchdog() {
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: lifecycleQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.checkHealthAndRecover()
        }
        timer.resume()
        retryTimer = timer
    }

    private func checkHealthAndRecover() {
        guard !stopFlag else { return }

        let healthy: Bool
        if captureDeviceID == kAudioObjectUnknown || !ioProcStarted {
            healthy = false
        } else if !ownsAggregateDevice {
            healthy = CoreAudioDevices.isDeviceAlive(captureDeviceID)
        } else {
            healthy = true
        }

        guard !healthy else { return }

        metricsLock.withLock {
            $0.status = "设备暂不可用，正在重试"
            $0.peak = 0
        }
        do {
            try startCapturePipeline()
        } catch {
            metricsLock.withLock {
                $0.lastError = error
            }
        }
    }

    // MARK: - Format Conversion & IO Callback

    private func defaultTargetASBD() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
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
    }

    private func configureConverterIfNeeded(from input: AudioStreamBasicDescription) throws {
        if let converter = activeConverter {
            AudioConverterDispose(converter)
            activeConverter = nil
        }

        let isExactTarget = abs(input.mSampleRate - 48_000) < 0.5
            && input.mFormatID == kAudioFormatLinearPCM
            && (input.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && (input.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
            && input.mChannelsPerFrame == 2

        if isExactTarget {
            return
        }

        var inDesc = input
        var outDesc = defaultTargetASBD()
        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &converter)
        guard status == noErr, let converter else {
            throw ProcessTapError.converterFailed(status)
        }
        activeConverter = converter
    }

    private func handleAudioOutput(_ bufferListPtr: UnsafeMutablePointer<AudioBufferList>) {
        let (active, format, callback) = outputStateLock.withLock {
            ($0.active, $0.asbd, $0.callback)
        }
        if active, let format, let callback {
            callback(bufferListPtr, format)
            return
        }
        let abl = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        for idx in 0..<abl.count {
            if let mData = abl[idx].mData, abl[idx].mDataByteSize > 0 {
                memset(mData, 0, Int(abl[idx].mDataByteSize))
            }
        }
    }

    private func handleAudioInput(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard abl.count > 0 else { return }

        let bytesPerFrame = max(Int(inputASBD.mBytesPerFrame), 4)
        let firstBuf = abl[0]
        let inputFrames = Int(firstBuf.mDataByteSize) / bytesPerFrame
        guard inputFrames > 0 else { return }

        if activeConverter == nil {
            guard let data = firstBuf.mData else { return }
            let sampleCount = inputFrames * 2
            if sampleCount > scratchInterleaved.count {
                return
            }
            let floatPtr = data.assumingMemoryBound(to: Float.self)
            var peak: Double = 0
            scratchInterleaved.withUnsafeMutableBufferPointer { dst in
                for i in 0..<sampleCount {
                    let s = floatPtr[i]
                    let clamped: Float = s.isFinite ? min(max(s, -1), 1) : 0
                    dst[i] = clamped
                    peak = max(peak, Double(abs(clamped)))
                }
                ring.write(baseAddress: dst.baseAddress!, sampleCount: sampleCount)
            }
            recordCaptured(frames: inputFrames, peak: peak)
            return
        }

        guard let converter = activeConverter else { return }
        let ratio = 48_000.0 / max(inputASBD.mSampleRate, 1.0)
        let maxOutFrames = min(Int(ceil(Double(inputFrames) * ratio)) + 16, scratchConverted.count / 2)
        guard maxOutFrames > 0 else { return }

        var context = ConverterInputContext(
            bufferList: bufferListPtr,
            inputFrames: UInt32(inputFrames),
            consumed: false
        )
        var outPacketCount = UInt32(maxOutFrames)

        let status: OSStatus = scratchConverted.withUnsafeMutableBufferPointer { outBuf in
            var outABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(maxOutFrames * 8),
                    mData: outBuf.baseAddress
                )
            )
            return withUnsafeMutablePointer(to: &context) { ctxPtr in
                AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, _, inUserData in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return -1
                        }
                        let ctx = inUserData.assumingMemoryBound(to: ConverterInputContext.self)
                        if ctx.pointee.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        ctx.pointee.consumed = true
                        ioNumberDataPackets.pointee = ctx.pointee.inputFrames
                        let srcABL = UnsafeMutableAudioBufferListPointer(
                            UnsafeMutablePointer(mutating: ctx.pointee.bufferList)
                        )
                        let dstABL = UnsafeMutableAudioBufferListPointer(ioData)
                        let copyCount = min(srcABL.count, dstABL.count)
                        for idx in 0..<copyCount {
                            dstABL[idx] = srcABL[idx]
                        }
                        return noErr
                    },
                    ctxPtr,
                    &outPacketCount,
                    &outABL,
                    nil
                )
            }
        }

        guard status == noErr || status == 1, outPacketCount > 0 else { return }
        let outSampleCount = Int(outPacketCount) * 2
        var peak: Double = 0
        scratchConverted.withUnsafeMutableBufferPointer { outBuf in
            for i in 0..<outSampleCount {
                let s = outBuf[i]
                let clamped: Float = s.isFinite ? min(max(s, -1), 1) : 0
                outBuf[i] = clamped
                peak = max(peak, Double(abs(clamped)))
            }
            ring.write(baseAddress: outBuf.baseAddress!, sampleCount: outSampleCount)
        }
        recordCaptured(frames: Int(outPacketCount), peak: peak)
    }

    private func recordCaptured(frames: Int, peak: Double) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        metricsLock.withLock { state in
            state.capturedSamples += Int64(frames)
            state.lastPacketNs = nowNs
            state.peak = peak
        }
    }

    private struct ConverterInputContext {
        let bufferList: UnsafePointer<AudioBufferList>
        let inputFrames: UInt32
        var consumed: Bool
    }

    // MARK: - CoreAudio Tap / Format Property Helpers

    private func readTapUID(tapID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(tapID, &address) else { return nil }
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &unmanaged) == noErr,
              let cf = unmanaged else {
            return nil
        }
        return cf.takeRetainedValue() as String
    }

    private func readTapFormat(tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(tapID, &address) else { return nil }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        return status == noErr ? asbd : nil
    }

    private func readDeviceInputFormat(deviceID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd)
        return status == noErr ? asbd : nil
    }

    private func readDeviceOutputFormat(deviceID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd)
        return status == noErr ? asbd : nil
    }
}
