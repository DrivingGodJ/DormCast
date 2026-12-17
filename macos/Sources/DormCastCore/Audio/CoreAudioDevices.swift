import AudioToolbox
import CoreAudio
import Foundation
import os

public enum CoreAudioDeviceError: LocalizedError, Sendable {
    case noCaptureDevice
    case captureDeviceUnavailable(String)
    case noOutputDevice
    case outputDeviceUnavailable(String)
    case virtualOutputNotAllowed
    case sameCaptureAndOutputDevice
    case invalidVolume(Float)
    case volumeControlUnavailable(String)
    case conflictingAudioMixersRunning([String])
    case osStatus(OSStatus, String)

    public var errorDescription: String? {
        switch self {
        case .noCaptureDevice:
            return "未找到可用的音频采集设备，请开启系统音频权限或安装虚拟声卡。"
        case .captureDeviceUnavailable(let name):
            return "所选采集设备不可用：\(name)"
        case .noOutputDevice:
            return "未找到本机物理输出设备（扬声器或耳机）。"
        case .outputDeviceUnavailable(let name):
            return "所选输出设备不可用：\(name)"
        case .virtualOutputNotAllowed:
            return "真实输出设备必须选择实际扬声器或耳机，不能选择虚拟声卡。"
        case .sameCaptureAndOutputDevice:
            return "采集设备与真实输出设备必须不同，避免声音被重复采集形成回授。"
        case .invalidVolume(let level):
            return "无效音量值：\(level)"
        case .volumeControlUnavailable(let name):
            return "设备 \(name) 不支持硬件音量调节。"
        case .conflictingAudioMixersRunning(let names):
            return "检测到冲突的系统混音软件（\(names.joined(separator: "、"))）正在运行，请先退出后再开始广播。"
        case .osStatus(let status, let context):
            return "\(context)失败 (OSStatus=\(status))"
        }
    }
}

public struct ConflictingAudioMixer: Equatable, Sendable {
    public let name: String
    public let bundleId: String
    public let pid: pid_t
    public let processObjectID: AudioObjectID

    public init(name: String, bundleId: String, pid: pid_t, processObjectID: AudioObjectID) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
        self.processObjectID = processObjectID
    }
}

public struct CoreAudioDeviceDescriptor: Equatable, Sendable {
    public let objectID: AudioObjectID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public let inputChannels: Int
    public let outputChannels: Int
    public let sampleRate: Double
    public let isVirtual: Bool
    public let isAggregate: Bool

    public var isInput: Bool { inputChannels > 0 }
    public var isOutput: Bool { outputChannels > 0 }
}

public enum CoreAudioDevices {
    public static let processTapDeviceId = "process-tap"
    public static let internalTapUIDPrefix = "com.dormcast.tap."

    public static let knownProcessTapMixers: [(bundleId: String, displayName: String)] = [
        ("com.finetuneapp.FineTune", "FineTune"),
        ("com.rogueamoeba.SoundSource", "SoundSource"),
        ("com.rogueamoeba.Loopback", "Loopback"),
        ("com.bitgapp.eqmac", "eqMac"),
        ("com.bearisdriving.BGM.App", "BackgroundMusic"),
        ("com.staticz.SoundControl", "SoundControl"),
        ("com.gingeraudio.GroundControl", "GroundControl")
    ]

    public static var isProcessTapSupported: Bool {
        if #available(macOS 14.2, *) {
            return true
        }
        return false
    }

    public static func allDescriptors() -> [CoreAudioDeviceDescriptor] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var deviceIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [CoreAudioDeviceDescriptor] = []
        result.reserveCapacity(deviceIDs.count)

        for id in deviceIDs where id != kAudioObjectUnknown {
            guard let uid = stringProperty(objectID: id, selector: kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(internalTapUIDPrefix) else {
                continue
            }
            let name = stringProperty(objectID: id, selector: kAudioObjectPropertyName) ?? uid
            let transport = uint32Property(objectID: id, selector: kAudioDevicePropertyTransportType) ?? 0
            let inputCh = channelCount(objectID: id, scope: kAudioDevicePropertyScopeInput)
            let outputCh = channelCount(objectID: id, scope: kAudioDevicePropertyScopeOutput)
            let sampleRate = float64Property(objectID: id, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000

            let lower = name.lowercased()
            let isVirtual = transport == kAudioDeviceTransportTypeVirtual
                || lower.contains("blackhole")
                || lower.contains("soundflower")
                || lower.contains("loopback")
                || lower.contains("mixline")
                || lower.contains("vb-cable")
                || lower.contains("cable")
                || lower.contains("voicemeeter")
            let isAggregate = transport == kAudioDeviceTransportTypeAggregate

            result.append(
                CoreAudioDeviceDescriptor(
                    objectID: id,
                    uid: uid,
                    name: name,
                    transportType: transport,
                    inputChannels: inputCh,
                    outputChannels: outputCh,
                    sampleRate: sampleRate,
                    isVirtual: isVirtual,
                    isAggregate: isAggregate
                )
            )
        }

        return result
    }

    public static func renderDevices() -> [AudioDeviceChoice] {
        allDescriptors()
            .filter { $0.isOutput }
            .map { AudioDeviceChoice(id: $0.uid, name: $0.name, flow: .renderLoopback) }
    }

    public static func inputDevices() -> [AudioDeviceChoice] {
        allDescriptors()
            .filter { $0.isInput }
            .map { AudioDeviceChoice(id: $0.uid, name: $0.name, flow: .captureInput) }
    }

    public static func captureDevices() -> [AudioDeviceChoice] {
        var result: [AudioDeviceChoice] = []
        var seen = Set<String>()

        if isProcessTapSupported {
            result.append(AudioDeviceChoice(id: processTapDeviceId, name: "系统音频 (Process Tap)", flow: .processTap))
            seen.insert(processTapDeviceId)
        }

        let descriptors = allDescriptors()
        let virtualInputs = descriptors
            .filter { $0.isInput && $0.isVirtual }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for d in virtualInputs where seen.insert(d.uid).inserted {
            result.append(AudioDeviceChoice(id: d.uid, name: d.name, flow: .captureInput))
        }

        let virtualRenders = descriptors
            .filter { $0.isOutput && $0.isVirtual }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for d in virtualRenders where seen.insert(d.uid).inserted {
            result.append(AudioDeviceChoice(id: d.uid, name: d.name, flow: .renderLoopback))
        }

        let physicalInputs = descriptors
            .filter { $0.isInput && !$0.isVirtual }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        for d in physicalInputs where seen.insert(d.uid).inserted {
            result.append(AudioDeviceChoice(id: d.uid, name: d.name, flow: .captureInput))
        }

        return result
    }

    public static func physicalOutputDevices() -> [AudioDeviceChoice] {
        allDescriptors()
            .filter { $0.isOutput && !$0.isVirtual }
            .map { AudioDeviceChoice(id: $0.uid, name: $0.name, flow: .renderLoopback) }
    }

    public static func defaultOutputDeviceId() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }
        return stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    public static func defaultOutputObjectID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    public static func defaultInputObjectID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    public static func resolvePhysicalOutput(preferredId: String?) -> AudioDeviceChoice? {
        let physical = physicalOutputDevices()
        if let preferredId, !preferredId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let exact = physical.first(where: { $0.id == preferredId }) {
            return exact
        }
        if let defaultId = defaultOutputDeviceId(),
           let activeDefault = physical.first(where: { $0.id == defaultId }) {
            return activeDefault
        }
        return physical.first
    }

    public static func resolveCaptureDevice(preferredId: String?) -> AudioDeviceChoice? {
        let captures = captureDevices()
        if let preferredId, !preferredId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let exact = captures.first(where: { $0.id == preferredId }) {
            return exact
        }
        if let tap = captures.first(where: { $0.isProcessTap }) {
            return tap
        }
        return captures.first
    }

    @discardableResult
    public static func validateRoute(
        captureId: String?,
        outputId: String?,
        hostPlayback: Bool
    ) throws -> AudioDeviceChoice {
        guard let captureId, !captureId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CoreAudioDeviceError.noCaptureDevice
        }
        let captures = captureDevices()
        guard let capture = captures.first(where: { $0.id == captureId }) else {
            throw CoreAudioDeviceError.captureDeviceUnavailable(captureId)
        }
        if capture.isProcessTap {
            let mixers = detectConflictingAudioMixers()
            if !mixers.isEmpty {
                var seen = Set<String>()
                let names = mixers.compactMap { seen.insert($0.name).inserted ? $0.name : nil }
                throw CoreAudioDeviceError.conflictingAudioMixersRunning(names)
            }
        }
        if hostPlayback {
            guard let outputId, !outputId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CoreAudioDeviceError.noOutputDevice
            }
            if captureId == outputId {
                throw CoreAudioDeviceError.sameCaptureAndOutputDevice
            }
            let descriptors = allDescriptors().filter { $0.isOutput }
            guard let output = descriptors.first(where: { $0.uid == outputId }) else {
                throw CoreAudioDeviceError.outputDeviceUnavailable(outputId)
            }
            if output.isVirtual {
                throw CoreAudioDeviceError.virtualOutputNotAllowed
            }
        }
        return capture
    }

    public static func deviceObjectID(forUID uid: String) -> AudioObjectID? {
        if let match = allDescriptors().first(where: { $0.uid == uid }) {
            return match.objectID
        }
        return nil
    }

    public static func deviceName(forUID uid: String) -> String? {
        if uid == processTapDeviceId {
            return "系统音频 (Process Tap)"
        }
        return allDescriptors().first(where: { $0.uid == uid })?.name
    }

    public static func deviceName(forObjectID id: AudioObjectID) -> String? {
        stringProperty(objectID: id, selector: kAudioObjectPropertyName)
    }

    public static func deviceUID(forObjectID id: AudioObjectID) -> String? {
        stringProperty(objectID: id, selector: kAudioDevicePropertyDeviceUID)
    }

    public static func selfProcessObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObjectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &processObjectID
        )
        guard status == noErr, processObjectID != kAudioObjectUnknown else {
            return nil
        }
        return processObjectID
    }

    public static func allProcessObjects() -> [(objectID: AudioObjectID, pid: pid_t, bundleId: String)] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioObjectID>.stride) else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }

        var result: [(objectID: AudioObjectID, pid: pid_t, bundleId: String)] = []
        result.reserveCapacity(ids.count)
        for objID in ids where objID != kAudioObjectUnknown {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid)

            let bundleId = stringProperty(objectID: objID, selector: kAudioProcessPropertyBundleID) ?? ""
            result.append((objID, pid, bundleId))
        }
        return result
    }

    public static func runningOutputBundleIDs() -> Set<String> {
        var active = Set<String>()
        for proc in allProcessObjects() where proc.objectID != kAudioObjectUnknown {
            let lower = proc.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lower.isEmpty else { continue }
            let isRunning = uint32Property(
                objectID: proc.objectID,
                selector: kAudioProcessPropertyIsRunningOutput
            ) ?? 0
            if isRunning != 0 {
                active.insert(lower)
            }
        }
        return active
    }

    public static func detectConflictingAudioMixers() -> [ConflictingAudioMixer] {
        let mixerMap = Dictionary(
            uniqueKeysWithValues: knownProcessTapMixers.map { ($0.bundleId.lowercased(), $0.displayName) }
        )
        var detected: [ConflictingAudioMixer] = []
        for proc in allProcessObjects() {
            let lower = proc.bundleId.lowercased()
            guard !lower.isEmpty else { continue }
            if let name = mixerMap[lower] {
                detected.append(
                    ConflictingAudioMixer(
                        name: name,
                        bundleId: proc.bundleId,
                        pid: proc.pid,
                        processObjectID: proc.objectID
                    )
                )
            }
        }
        return detected
    }

    public static func excludedTapProcessObjectIDs() -> [AudioObjectID] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfBundle = (Bundle.main.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mixerBundles = Set(knownProcessTapMixers.map { $0.bundleId.lowercased() })

        var ids = Set<AudioObjectID>()
        if let selfObj = selfProcessObjectID(), selfObj != kAudioObjectUnknown {
            ids.insert(selfObj)
        }

        for proc in allProcessObjects() where proc.objectID != kAudioObjectUnknown {
            let lower = proc.bundleId.lowercased()
            let matchesSelfPID = proc.pid == selfPID
            let matchesSelfBundle = !selfBundle.isEmpty && lower == selfBundle
            let matchesMixer = !lower.isEmpty && mixerBundles.contains(lower)
            if matchesSelfPID || matchesSelfBundle || matchesMixer {
                ids.insert(proc.objectID)
            }
        }

        return ids.sorted()
    }

    public static func outputLatencyMs(for deviceID: AudioObjectID) -> Double {
        let sampleRate = float64Property(objectID: deviceID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000
        guard sampleRate > 0 else { return 0 }

        let deviceLatency = uint32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0
        let safetyOffset = uint32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0

        var streamLatency: UInt32 = 0
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr,
           streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.stride
            var streams = [AudioStreamID](repeating: kAudioObjectUnknown, count: count)
            if AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr,
               let firstStream = streams.first, firstStream != kAudioObjectUnknown {
                streamLatency = uint32Property(
                    objectID: firstStream,
                    selector: kAudioStreamPropertyLatency,
                    scope: kAudioObjectPropertyScopeGlobal
                ) ?? 0
            }
        }

        let totalFrames = Double(deviceLatency + safetyOffset + streamLatency)
        return max(0, (totalFrames / sampleRate) * 1000.0)
    }

    public static func isDeviceAlive(_ deviceID: AudioObjectID) -> Bool {
        (uint32Property(objectID: deviceID, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    // MARK: - Property Helpers

    static func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let cf = unmanaged else { return nil }
        return cf.takeRetainedValue() as String
    }

    static func uint32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func float64Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func float32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Float32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func setFloat32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement,
        value: Float32
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(objectID, &address, &settable) == noErr, settable.boolValue else {
            return false
        }
        var mutable = value
        let status = AudioObjectSetPropertyData(
            objectID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &mutable
        )
        return status == noErr
    }

    static func setUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement,
        value: UInt32
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(objectID, &address, &settable) == noErr, settable.boolValue else {
            return false
        }
        var mutable = value
        let status = AudioObjectSetPropertyData(
            objectID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &mutable
        )
        return status == noErr
    }

    static func channelCount(objectID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

// MARK: - SpeakerVolume

public enum SpeakerVolume {
    public static func read(preferredId: String?) -> SpeakerVolumeState? {
        guard let selected = CoreAudioDevices.resolvePhysicalOutput(preferredId: preferredId),
              let objectID = CoreAudioDevices.deviceObjectID(forUID: selected.id) else {
            return nil
        }
        return readState(objectID: objectID, uid: selected.id, name: selected.name)
    }

    public static func set(deviceId: String, level: Float) throws {
        guard level.isFinite, level >= 0, level <= 1 else {
            throw CoreAudioDeviceError.invalidVolume(level)
        }
        guard let selected = CoreAudioDevices.physicalOutputDevices().first(where: { $0.id == deviceId }),
              let objectID = CoreAudioDevices.deviceObjectID(forUID: selected.id) else {
            throw CoreAudioDeviceError.outputDeviceUnavailable(deviceId)
        }
        guard writeLevel(objectID: objectID, level: level) else {
            throw CoreAudioDeviceError.volumeControlUnavailable(selected.name)
        }
        if level > 0 {
            _ = writeMute(objectID: objectID, muted: false)
        }
    }

    static func isPropertySettable(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(objectID, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(objectID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    static func supportsHardwareVolumeControl(objectID: AudioObjectID) -> Bool {
        guard readLevel(objectID: objectID) != nil else { return false }
        return isPropertySettable(
            objectID: objectID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) || isPropertySettable(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) || isPropertySettable(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1
        ) || isPropertySettable(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 2
        )
    }

    static func readState(objectID: AudioObjectID, uid: String, name: String) -> SpeakerVolumeState? {
        guard let level = readLevel(objectID: objectID) else {
            return nil
        }
        let muted = readMute(objectID: objectID) ?? false
        return SpeakerVolumeState(
            deviceId: uid,
            name: name,
            level: min(max(level, 0), 1),
            muted: muted,
            isSoftwareControlled: false
        )
    }

    static func readLevel(objectID: AudioObjectID) -> Float? {
        if let virtualMain = CoreAudioDevices.float32Property(
            objectID: objectID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) {
            return virtualMain
        }
        if let mainScalar = CoreAudioDevices.float32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) {
            return mainScalar
        }
        let ch1 = CoreAudioDevices.float32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1
        )
        let ch2 = CoreAudioDevices.float32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 2
        )
        switch (ch1, ch2) {
        case let (a?, b?):
            return (a + b) * 0.5
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    static func writeLevel(objectID: AudioObjectID, level: Float) -> Bool {
        let clamped = min(max(level, 0), 1)
        if CoreAudioDevices.setFloat32Property(
            objectID: objectID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain,
            value: clamped
        ) {
            return true
        }
        if CoreAudioDevices.setFloat32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain,
            value: clamped
        ) {
            return true
        }
        let left = CoreAudioDevices.setFloat32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1,
            value: clamped
        )
        let right = CoreAudioDevices.setFloat32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 2,
            value: clamped
        )
        return left || right
    }

    static func readMute(objectID: AudioObjectID) -> Bool? {
        if let m = CoreAudioDevices.uint32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) {
            return m != 0
        }
        if let ch1 = CoreAudioDevices.uint32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1
        ) {
            return ch1 != 0
        }
        return nil
    }

    @discardableResult
    static func writeMute(objectID: AudioObjectID, muted: Bool) -> Bool {
        let value: UInt32 = muted ? 1 : 0
        if CoreAudioDevices.setUInt32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain,
            value: value
        ) {
            return true
        }
        let left = CoreAudioDevices.setUInt32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1,
            value: value
        )
        let right = CoreAudioDevices.setUInt32Property(
            objectID: objectID,
            selector: kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: 2,
            value: value
        )
        return left || right
    }
}

// MARK: - SpeakerVolumeController

/// Controls and observes the physical speaker's scalar volume and mute state via CoreAudio
/// property listeners on a dedicated background queue, never blocking the main thread.
public final class SpeakerVolumeController: SpeakerVolumeControllerProtocol, @unchecked Sendable {
    private struct SnapshotState {
        var current: SpeakerVolumeState?
        var onChanged: (@Sendable (SpeakerVolumeState) -> Void)?
        var observers: [UUID: @Sendable (SpeakerVolumeState) -> Void] = [:]
        var preferredDeviceId: String?
        var stopped: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SnapshotState())
    private let queue = DispatchQueue(label: "com.dormcast.speaker-volume", qos: .userInitiated)

    private var activeObjectID: AudioObjectID = kAudioObjectUnknown
    private var activeUID: String?
    private var activeName: String?
    private var isSoftwareFallback: Bool = false
    private var softwareLevel: Float = 1.0
    private var softwareMuted: Bool = false
    private var systemListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var refreshTimer: DispatchSourceTimer?

    public var current: SpeakerVolumeState? {
        stateLock.withLock { $0.current }
    }

    public var onChanged: (@Sendable (SpeakerVolumeState) -> Void)? {
        get { stateLock.withLock { $0.onChanged } }
        set { stateLock.withLock { $0.onChanged = newValue } }
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (SpeakerVolumeState) -> Void) -> UUID {
        let token = UUID()
        stateLock.withLock { $0.observers[token] = handler }
        return token
    }

    public func removeObserver(_ id: UUID) {
        _ = stateLock.withLock { $0.observers.removeValue(forKey: id) }
    }

    public init(preferredDeviceId: String? = nil) {
        stateLock.withLock { $0.preferredDeviceId = preferredDeviceId }
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    deinit {
        stop()
    }

    public func configure(preferredDeviceId: String?) {
        let changed = stateLock.withLock { state -> Bool in
            guard state.preferredDeviceId != preferredDeviceId else { return false }
            state.preferredDeviceId = preferredDeviceId
            return true
        }
        guard changed else { return }
        queue.async { [weak self] in
            self?.rebindDeviceAndRead()
        }
    }

    public func requestLevel(_ level: Float) {
        guard level.isFinite, level >= 0, level <= 1 else { return }
        queue.async { [weak self] in
            self?.applyLevel(level)
        }
    }

    public func requestMute(_ muted: Bool) {
        queue.async { [weak self] in
            self?.applyMute(muted)
        }
    }

    public func requestToggleMute() {
        queue.async { [weak self] in
            self?.applyToggleMute()
        }
    }

    public func stop() {
        let alreadyStopped = stateLock.withLock { state -> Bool in
            if state.stopped { return true }
            state.stopped = true
            return false
        }
        guard !alreadyStopped else { return }

        queue.sync {
            refreshTimer?.cancel()
            refreshTimer = nil
            removeDeviceListeners()
            removeSystemListeners()
            stateLock.withLock { $0.current = nil }
        }
    }

    // MARK: - Queue Internals

    private func startOnQueue() {
        guard !isStopped else { return }
        installSystemListeners()
        rebindDeviceAndRead()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.periodicRefresh()
        }
        timer.resume()
        refreshTimer = timer
    }

    private var isStopped: Bool {
        stateLock.withLock { $0.stopped }
    }

    private func installSystemListeners() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.rebindDeviceAndRead()
        }
        systemListenerBlock = block

        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(systemObj, &defaultOutAddr, queue, block)

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(systemObj, &devicesAddr, queue, block)
    }

    private func removeSystemListeners() {
        guard let block = systemListenerBlock else { return }
        systemListenerBlock = nil
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(systemObj, &defaultOutAddr, queue, block)

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(systemObj, &devicesAddr, queue, block)
    }

    private func installDeviceListeners(objectID: AudioObjectID) {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.readCurrentAndNotify(force: false)
        }
        deviceListenerBlock = block

        for address in observedVolumeAddresses() {
            var addr = address
            if AudioObjectHasProperty(objectID, &addr) {
                AudioObjectAddPropertyListenerBlock(objectID, &addr, queue, block)
            }
        }
    }

    private func removeDeviceListeners() {
        guard activeObjectID != kAudioObjectUnknown, let block = deviceListenerBlock else {
            deviceListenerBlock = nil
            return
        }
        for address in observedVolumeAddresses() {
            var addr = address
            AudioObjectRemovePropertyListenerBlock(activeObjectID, &addr, queue, block)
        }
        deviceListenerBlock = nil
        activeObjectID = kAudioObjectUnknown
        activeUID = nil
        activeName = nil
    }

    private func observedVolumeAddresses() -> [AudioObjectPropertyAddress] {
        [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: 1
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: 2
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: 1
            )
        ]
    }

    private func rebindDeviceAndRead() {
        guard !isStopped else { return }
        let preferred = stateLock.withLock { $0.preferredDeviceId }
        let selected = CoreAudioDevices.resolvePhysicalOutput(preferredId: preferred)
        let objectID = selected.flatMap { CoreAudioDevices.deviceObjectID(forUID: $0.id) }

        if let selected,
           let objectID,
           SpeakerVolume.supportsHardwareVolumeControl(objectID: objectID) {
            isSoftwareFallback = false
            if objectID != activeObjectID {
                removeDeviceListeners()
                activeObjectID = objectID
                activeUID = selected.id
                activeName = selected.name
                installDeviceListeners(objectID: objectID)
            } else {
                activeUID = selected.id
                activeName = selected.name
            }
            readCurrentAndNotify(force: true)
            return
        }

        // Fixed-volume outputs (e.g. DisplayPort/HDMI monitors) or missing hardware volume
        // fall back cleanly to software gain control.
        removeDeviceListeners()
        isSoftwareFallback = true
        activeObjectID = objectID ?? kAudioObjectUnknown
        activeUID = selected?.id ?? "software-volume"
        activeName = selected?.name ?? "软件音量"

        let next = SpeakerVolumeState(
            deviceId: activeUID ?? "software-volume",
            name: activeName ?? "软件音量",
            level: softwareLevel,
            muted: softwareMuted,
            isSoftwareControlled: true
        )
        publishState(next, force: true)
    }

    private func periodicRefresh() {
        guard !isStopped else { return }
        let preferred = stateLock.withLock { $0.preferredDeviceId }
        if activeObjectID == kAudioObjectUnknown || !CoreAudioDevices.isDeviceAlive(activeObjectID) {
            rebindDeviceAndRead()
            return
        }
        if preferred == nil,
           let defaultID = CoreAudioDevices.defaultOutputObjectID(),
           defaultID != activeObjectID {
            rebindDeviceAndRead()
            return
        }
        if isSoftwareFallback {
            if SpeakerVolume.supportsHardwareVolumeControl(objectID: activeObjectID) {
                rebindDeviceAndRead()
            }
        } else {
            readCurrentAndNotify(force: false)
        }
    }

    private func applyLevel(_ level: Float) {
        guard !isStopped else { return }
        let clamped = min(max(level, 0), 1)
        if activeObjectID == kAudioObjectUnknown && !isSoftwareFallback {
            rebindDeviceAndRead()
        }

        if isSoftwareFallback || activeObjectID == kAudioObjectUnknown {
            switchToSoftwareFallbackAndPublish(level: clamped, muted: clamped > 0 ? false : softwareMuted)
            return
        }

        guard SpeakerVolume.writeLevel(objectID: activeObjectID, level: clamped) else {
            switchToSoftwareFallbackAndPublish(level: clamped, muted: clamped > 0 ? false : softwareMuted)
            return
        }
        if clamped > 0 {
            _ = SpeakerVolume.writeMute(objectID: activeObjectID, muted: false)
        }
        readCurrentAndNotify(force: true)
    }

    private func applyMute(_ muted: Bool) {
        guard !isStopped else { return }
        if activeObjectID == kAudioObjectUnknown && !isSoftwareFallback {
            rebindDeviceAndRead()
        }

        if isSoftwareFallback || activeObjectID == kAudioObjectUnknown {
            switchToSoftwareFallbackAndPublish(level: softwareLevel, muted: muted)
            return
        }

        guard SpeakerVolume.writeMute(objectID: activeObjectID, muted: muted) else {
            let currentLevel = SpeakerVolume.readLevel(objectID: activeObjectID) ?? softwareLevel
            switchToSoftwareFallbackAndPublish(level: currentLevel, muted: muted)
            return
        }
        readCurrentAndNotify(force: true)
    }

    private func applyToggleMute() {
        guard !isStopped else { return }
        if activeObjectID == kAudioObjectUnknown && !isSoftwareFallback {
            rebindDeviceAndRead()
        }

        if isSoftwareFallback || activeObjectID == kAudioObjectUnknown {
            switchToSoftwareFallbackAndPublish(level: softwareLevel, muted: !softwareMuted)
            return
        }

        let currentlyMuted = SpeakerVolume.readMute(objectID: activeObjectID) ?? false
        guard SpeakerVolume.writeMute(objectID: activeObjectID, muted: !currentlyMuted) else {
            let currentLevel = SpeakerVolume.readLevel(objectID: activeObjectID) ?? softwareLevel
            switchToSoftwareFallbackAndPublish(level: currentLevel, muted: !currentlyMuted)
            return
        }
        readCurrentAndNotify(force: true)
    }

    private func switchToSoftwareFallbackAndPublish(level: Float, muted: Bool) {
        if !isSoftwareFallback {
            let preservedUID = activeUID
            let preservedName = activeName
            let preservedObjectID = activeObjectID
            removeDeviceListeners()
            activeObjectID = preservedObjectID
            activeUID = preservedUID ?? "software-volume"
            activeName = preservedName ?? "软件音量"
            isSoftwareFallback = true
        }
        softwareLevel = min(max(level, 0), 1)
        softwareMuted = muted
        let next = SpeakerVolumeState(
            deviceId: activeUID ?? "software-volume",
            name: activeName ?? "软件音量",
            level: softwareLevel,
            muted: softwareMuted,
            isSoftwareControlled: true
        )
        publishState(next, force: true)
    }

    private func readCurrentAndNotify(force: Bool) {
        guard !isStopped,
              !isSoftwareFallback,
              activeObjectID != kAudioObjectUnknown,
              let uid = activeUID,
              let name = activeName else {
            return
        }
        guard let next = SpeakerVolume.readState(objectID: activeObjectID, uid: uid, name: name) else {
            rebindDeviceAndRead()
            return
        }
        publishState(next, force: force)
    }

    private func publishState(_ next: SpeakerVolumeState, force: Bool) {
        let handlers: (onChanged: (@Sendable (SpeakerVolumeState) -> Void)?, observers: [@Sendable (SpeakerVolumeState) -> Void])? = stateLock.withLock { state in
            let prev = state.current
            state.current = next
            let changed = prev == nil
                || prev?.deviceId != next.deviceId
                || prev?.muted != next.muted
                || prev?.isSoftwareControlled != next.isSoftwareControlled
                || abs((prev?.level ?? -1) - next.level) >= 0.005
            guard changed || (force && prev == nil) else {
                return nil
            }
            return (state.onChanged, Array(state.observers.values))
        }
        guard let handlers else { return }
        handlers.onChanged?(next)
        for observer in handlers.observers {
            observer(next)
        }
    }
}
