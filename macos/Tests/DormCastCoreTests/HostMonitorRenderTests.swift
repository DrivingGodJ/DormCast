import AudioToolbox
import COpus
import CoreAudio
import Foundation
import Testing
@testable import DormCastCore

private final class StubHostMonitorAudioEngine: AudioEngineProtocol, @unchecked Sendable {
    var encodeLocalMonitor: Bool = true
    var nowMs: Double = 500
    var deviceName: String = "Stub"
    var captureStatus: String = "Stub"
    var peak: Double = 0
    var failure: Error? = nil
    var onFrameReady: (@Sendable (EncodedFrame) -> Void)?

    func setMasterGain(_ gain: Float) {}
    func snapshot() -> AudioEngineSnapshot { .idle }
    func start() throws {}
    func stop() {}
}

@Suite("HostMonitor Render Tests")
struct HostMonitorRenderTests {
    private func makeMonitorWithTone(nowMs: Double = 500) throws -> HostMonitor {
        let engine = StubHostMonitorAudioEngine()
        engine.nowMs = nowMs
        let sync = SyncCoordinator()
        let monitor = HostMonitor(engine: engine, outputDeviceId: nil, sync: sync, hardwareCorrectionMs: 0)

        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2)
        let frameSize = 960
        for idx in 0..<25 {
            var pcm = [Float](repeating: 0, count: frameSize * 2)
            for i in 0..<frameSize {
                let s = idx * frameSize + i
                pcm[i * 2] = Float(0.35 * sin(2.0 * Double.pi * 440.0 * Double(s) / 48_000.0))
                pcm[i * 2 + 1] = Float(0.35 * cos(2.0 * Double.pi * 880.0 * Double(s) / 48_000.0))
            }
            let packet = try encoder.encode(pcm: pcm, frameSize: frameSize)
            let frame = EncodedFrame(
                payload: packet,
                rtpTimestamp: UInt32(idx * frameSize),
                duration: UInt32(frameSize),
                capturedAtNs: 0,
                monitorPayload: packet
            )
            monitor.receive(frame)
        }
        return monitor
    }

    @Test("Renders interleaved 48kHz stereo output buffer")
    func rendersInterleaved48k() throws {
        let monitor = try makeMonitorWithTone(nowMs: 550)
        let frameCount = 512
        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        let format = AudioStreamBasicDescription(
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

        interleaved.withUnsafeMutableBufferPointer { buf in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frameCount * 8),
                    mData: buf.baseAddress
                )
            )
            monitor.render(into: &abl, format: format)
        }

        let energy = interleaved.reduce(0.0) { $0 + Double($1 * $1) }
        #expect(energy > 0.5)
    }

    @Test("Renders interleaved 44.1kHz stereo output buffer with rate ratio")
    func rendersInterleaved44k1() throws {
        let monitor = try makeMonitorWithTone(nowMs: 550)
        let frameCount = 512
        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        let format = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        interleaved.withUnsafeMutableBufferPointer { buf in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(frameCount * 8),
                    mData: buf.baseAddress
                )
            )
            monitor.render(into: &abl, format: format)
        }

        let energy = interleaved.reduce(0.0) { $0 + Double($1 * $1) }
        #expect(energy > 0.5)
    }

    @Test("Renders non-interleaved 2-buffer stereo output")
    func rendersNonInterleavedStereo() throws {
        let monitor = try makeMonitorWithTone(nowMs: 550)
        let frameCount = 512
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let ablPtr = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(ablPtr.unsafeMutablePointer) }
                ablPtr[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frameCount * 4),
                    mData: lBuf.baseAddress
                )
                ablPtr[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(frameCount * 4),
                    mData: rBuf.baseAddress
                )
                monitor.render(into: ablPtr.unsafeMutablePointer, format: format)
            }
        }

        let leftEnergy = left.reduce(0.0) { $0 + Double($1 * $1) }
        let rightEnergy = right.reduce(0.0) { $0 + Double($1 * $1) }
        #expect(leftEnergy > 0.2)
        #expect(rightEnergy > 0.2)
    }

    @Test("Excluded tap process objects include self and have no duplicates or unknowns")
    func excludedTapProcessObjectIdsClean() {
        let excluded = CoreAudioDevices.excludedTapProcessObjectIDs()
        #expect(!excluded.contains(kAudioObjectUnknown))
        #expect(Set(excluded).count == excluded.count)
        if let selfObj = CoreAudioDevices.selfProcessObjectID() {
            #expect(excluded.contains(selfObj))
        }
        let mixers = CoreAudioDevices.detectConflictingAudioMixers()
        for mixer in mixers {
            #expect(excluded.contains(mixer.processObjectID))
        }
    }

    @Test("Signed host hardware correction bounds and running output bundle lookup")
    func signedHostCalibrationBoundsAndRunningOutputBundles() throws {
        let validNegative = BroadcastOptions(hostPlayback: true, captureDeviceId: "tap", outputDeviceId: "spk", hostHardwareCorrectionMs: -150)
        try validNegative.validate()

        let tooLow = BroadcastOptions(hostPlayback: true, captureDeviceId: "tap", outputDeviceId: "spk", hostHardwareCorrectionMs: -600)
        #expect(throws: BroadcastValidationError.invalidHostHardwareCorrectionMs) {
            try tooLow.validate()
        }

        let activeBundles = CoreAudioDevices.runningOutputBundleIDs()
        #expect(activeBundles.allSatisfy { !$0.isEmpty && $0 == $0.lowercased() })

        #expect(ProcessTapMuteMode.defaultMode(hostPlayback: true) == .mutedWhenTapped)
        #expect(ProcessTapMuteMode.defaultMode(hostPlayback: false) == .mutedWhenTapped)
        #expect(CoreAudioDeviceError.conflictingAudioMixersRunning(["FineTune"]).localizedDescription.contains("FineTune"))
    }

    @Test("HostMonitor.setHardwareCorrectionMs updates snapshot, alignment, and clamps -500...1000 live")
    func liveHardwareCorrectionUpdatesSnapshotAndAlignment() throws {
        let engine = StubHostMonitorAudioEngine()
        engine.nowMs = 550
        let sync = SyncCoordinator()
        let monitor = HostMonitor(engine: engine, outputDeviceId: nil, sync: sync, hardwareCorrectionMs: 0)

        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2)
        let frameSize = 960
        for idx in 0..<25 {
            var pcm = [Float](repeating: 0, count: frameSize * 2)
            for i in 0..<frameSize {
                let s = idx * frameSize + i
                pcm[i * 2] = Float(0.35 * sin(2.0 * Double.pi * 440.0 * Double(s) / 48_000.0))
                pcm[i * 2 + 1] = pcm[i * 2]
            }
            let packet = try encoder.encode(pcm: pcm, frameSize: frameSize)
            monitor.receive(EncodedFrame(payload: packet, rtpTimestamp: UInt32(idx * frameSize), duration: UInt32(frameSize), capturedAtNs: 0, monitorPayload: packet))
        }

        let format = AudioStreamBasicDescription(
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
        var interleaved = [Float](repeating: 0, count: 512 * 2)
        func renderOnce() {
            interleaved.withUnsafeMutableBufferPointer { buf in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(512 * 8), mData: buf.baseAddress)
                )
                monitor.render(into: &abl, format: format)
            }
        }

        // Prime cursor at 0 ms correction -> alignmentErrorMs ~ 0
        renderOnce()
        #expect(monitor.snapshot().hardwareCorrectionMs == 0)
        #expect(abs(monitor.snapshot().alignmentErrorMs) < 0.5)

        // Apply -40 ms live correction (delays Mac output by 40 ms):
        // advance clock by 512 samples (10.67 ms) to match the previous rendered block,
        // so cursor - desired reflects purely the -40 ms desired shift (+40 ms).
        monitor.setHardwareCorrectionMs(-40)
        #expect(monitor.snapshot().hardwareCorrectionMs == -40)
        engine.nowMs += 512.0 / 48.0
        renderOnce()
        #expect(abs(monitor.snapshot().alignmentErrorMs - 40.0) < 2.0)

        // Verify bounds clamping [-500, 1000]
        monitor.setHardwareCorrectionMs(-900)
        #expect(monitor.snapshot().hardwareCorrectionMs == -500)
        monitor.setHardwareCorrectionMs(1500)
        #expect(monitor.snapshot().hardwareCorrectionMs == 1000)
    }

    @Test("HostMonitor bypasses 250ms hold with zero remote listeners and restores sync target when listeners connect")
    func zeroListenerBypassSwitchesCleanly() throws {
        let bypassTarget = HostMonitor.effectivePlayoutTargetMs(
            syncTargetMs: 250,
            hasRemoteListeners: false,
            baseOutputMs: 10,
            bufferFrames: 512,
            hardwareCorrectionMs: 0
        )
        let syncedTarget = HostMonitor.effectivePlayoutTargetMs(
            syncTargetMs: 250,
            hasRemoteListeners: true,
            baseOutputMs: 10,
            bufferFrames: 512,
            hardwareCorrectionMs: 0
        )
        #expect(bypassTarget < 50.0)
        #expect(abs(syncedTarget - 250.0) < 0.001)

        final class FlagBox: @unchecked Sendable {
            var hasListeners = false
        }
        let flag = FlagBox()
        let engine = StubHostMonitorAudioEngine()
        engine.nowMs = 550
        let sync = SyncCoordinator()
        let monitor = HostMonitor(
            engine: engine,
            outputDeviceId: nil,
            sync: sync,
            hardwareCorrectionMs: 0,
            hasRemoteListeners: { flag.hasListeners }
        )

        #expect(monitor.snapshot().bypassDelay == true)

        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2)
        let frameSize = 960
        for idx in 0..<30 {
            var pcm = [Float](repeating: 0, count: frameSize * 2)
            for i in 0..<frameSize {
                let s = idx * frameSize + i
                pcm[i * 2] = Float(0.35 * sin(2.0 * Double.pi * 440.0 * Double(s) / 48_000.0))
                pcm[i * 2 + 1] = pcm[i * 2]
            }
            let packet = try encoder.encode(pcm: pcm, frameSize: frameSize)
            monitor.receive(EncodedFrame(payload: packet, rtpTimestamp: UInt32(idx * frameSize), duration: UInt32(frameSize), capturedAtNs: 0, monitorPayload: packet))
        }

        let format = AudioStreamBasicDescription(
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
        var interleaved = [Float](repeating: 0, count: 512 * 2)
        func renderOnce() -> Double {
            interleaved.withUnsafeMutableBufferPointer { buf in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(512 * 8), mData: buf.baseAddress)
                )
                monitor.render(into: &abl, format: format)
            }
            return interleaved.reduce(0.0) { $0 + Double($1 * $1) }
        }

        // 0 listeners: bypass delay renders cleanly with near-zero alignment error
        let energyBypass = renderOnce()
        #expect(energyBypass > 0.2)
        #expect(abs(monitor.snapshot().alignmentErrorMs) < 0.5)

        // 1 listener joins: modeChanged snaps cleanly to synced target (no stale cursor error)
        flag.hasListeners = true
        #expect(monitor.snapshot().bypassDelay == false)
        engine.nowMs += 512.0 / 48.0
        let energySynced = renderOnce()
        #expect(energySynced > 0.2)
        #expect(abs(monitor.snapshot().alignmentErrorMs) < 0.5)

        // Back to 0 listeners: switches back to low-latency bypass cleanly
        flag.hasListeners = false
        #expect(monitor.snapshot().bypassDelay == true)
        engine.nowMs += 512.0 / 48.0
        let energyBypassAgain = renderOnce()
        #expect(energyBypassAgain > 0.2)
        #expect(abs(monitor.snapshot().alignmentErrorMs) < 0.5)
    }
}
