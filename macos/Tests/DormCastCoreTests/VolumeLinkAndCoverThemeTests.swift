import CoreAudio
import Foundation
import JavaScriptCore
import Testing
@testable import DormCastCore

@Suite("VolumeLink Tests")
struct VolumeLinkTests {
    @Test("Network gain scaling, mute, and NaN/bounds clamping")
    func networkGainScalingAndBounds() {
        #expect(abs(BroadcastVolumeLink.networkGain(level: 0.14, muted: false) - 0.14) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: 0.50, muted: false) - 0.50) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: 1.00, muted: false) - 1.00) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: 0.70, muted: true) - 0.0) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: 0.0, muted: false) - 0.0) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: .nan, muted: false) - 0.0) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: 2.0, muted: false) - 1.0) <= 0.0001)
        #expect(abs(BroadcastVolumeLink.networkGain(level: -0.5, muted: false) - 0.0) <= 0.0001)
    }

    @Test("Bidirectional sync and stop cleanup")
    func bidirectionalSyncAndFeedbackSuppression() {
        let engine = MockGainAudioEngine()
        let speaker = MockSpeakerVolumeController(
            initial: SpeakerVolumeState(deviceId: "spk1", name: "Built-in", level: 0.6, muted: false)
        )
        let link = BroadcastVolumeLink(audio: engine, volumeController: speaker)
        link.start()

        #expect(abs((engine.gainHistory.last ?? -1) - 0.6) <= 0.001)

        link.setVolumeLevel(0.25)
        #expect(abs((engine.gainHistory.last ?? -1) - 0.25) <= 0.001)
        #expect(abs((speaker.current?.level ?? -1) - 0.25) <= 0.001)
        let countAfterSet = engine.gainHistory.count

        link.setMuted(true)
        #expect(abs((engine.gainHistory.last ?? -1) - 0.0) <= 0.001)
        #expect(speaker.current?.muted == true)

        speaker.simulateExternalChange(SpeakerVolumeState(deviceId: "spk1", name: "Built-in", level: 0.85, muted: false))
        #expect(abs((engine.gainHistory.last ?? -1) - 0.85) <= 0.001)
        #expect(engine.gainHistory.count > countAfterSet)

        link.stop()
        speaker.simulateExternalChange(SpeakerVolumeState(deviceId: "spk1", name: "Built-in", level: 0.1, muted: false))
        #expect(abs((engine.gainHistory.last ?? -1) - 0.85) <= 0.001)
    }

    @Test("Software volume mode drives both masterGain and HostMonitor softwareGain; hardware mode avoids double attenuation")
    func softwareVsHardwareMonitorGain() {
        let engine = MockGainAudioEngine()
        let speaker = MockSpeakerVolumeController(
            initial: SpeakerVolumeState(deviceId: "dp1", name: "VX1622-4K", level: 0.5, muted: false, isSoftwareControlled: true)
        )
        let monitorGainBox = LockedGainHistory()
        let link = BroadcastVolumeLink(
            audio: engine,
            volumeController: speaker,
            onSoftwareMonitorGainChanged: { gain in
                monitorGainBox.append(gain)
            }
        )
        link.start()

        #expect(abs((engine.gainHistory.last ?? -1) - 0.5) <= 0.001)
        #expect(abs((monitorGainBox.last ?? -1) - 0.5) <= 0.001)

        link.setVolumeLevel(0.25)
        #expect(abs((engine.gainHistory.last ?? -1) - 0.25) <= 0.001)
        #expect(abs((monitorGainBox.last ?? -1) - 0.25) <= 0.001)

        link.setMuted(true)
        #expect(abs((engine.gainHistory.last ?? -1) - 0.0) <= 0.001)
        #expect(abs((monitorGainBox.last ?? -1) - 0.0) <= 0.001)

        // Switching to a hardware-volume device keeps monitor software gain at 1.0 (single attenuation in hardware)
        speaker.simulateExternalChange(
            SpeakerVolumeState(deviceId: "spk1", name: "Mac mini扬声器", level: 0.4, muted: false, isSoftwareControlled: false)
        )
        #expect(abs((engine.gainHistory.last ?? -1) - 0.4) <= 0.001)
        #expect(abs((monitorGainBox.last ?? -1) - 1.0) <= 0.001)

        link.stop()
    }

    @Test("HostMonitor.setSoftwareGain scales rendered PCM output accurately including mute")
    func hostMonitorSoftwareGainScalesRenderedPCM() throws {
        let engine = MockGainAudioEngine()
        engine.nowMs = Double(BroadcastOptions.timelineStartMs) + 40.0
        let sync = MockZeroTargetSync()
        let monitor = HostMonitor(engine: engine, outputDeviceId: nil, sync: sync)

        let encoder = try OpusEncoder(sampleRate: 48_000, channels: 2, bitrate: 128_000)
        var pcm = [Float](repeating: 0, count: 960 * 2)
        var encoded = [UInt8](repeating: 0, count: 4000)
        for frameIdx in 0..<8 {
            for i in 0..<960 {
                let sampleIndex = frameIdx * 960 + i
                let v = Float(0.6 * sin(2.0 * Double.pi * 1000.0 * Double(sampleIndex) / 48_000.0))
                pcm[i * 2] = v
                pcm[i * 2 + 1] = v
            }
            let bytes = try pcm.withUnsafeBufferPointer { pcmPtr in
                try encoded.withUnsafeMutableBufferPointer { outPtr in
                    try encoder.encode(
                        pcm: pcmPtr.baseAddress!,
                        frameSize: 960,
                        output: outPtr.baseAddress!,
                        maxDataBytes: outPtr.count
                    )
                }
            }
            let frame = EncodedFrame(
                payload: Data(encoded[..<bytes]),
                rtpTimestamp: UInt32(frameIdx * 960),
                duration: 960,
                capturedAtNs: 0
            )
            monitor.receive(frame)
        }

        let asbd = AudioStreamBasicDescription(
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

        func renderBlock(advanceMs: Double) -> [Float] {
            engine.nowMs += advanceMs
            var out = [Float](repeating: 0, count: 960 * 2)
            out.withUnsafeMutableBytes { raw in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                withUnsafeMutablePointer(to: &abl) { ptr in
                    monitor.render(into: ptr, format: asbd, explicitFrameCount: 960)
                }
            }
            return out
        }

        func rms(_ samples: ArraySlice<Float>) -> Double {
            guard !samples.isEmpty else { return 0 }
            let sumSq = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            return sqrt(sumSq / Double(samples.count))
        }

        monitor.setSoftwareGain(1.0)
        let fullOut = renderBlock(advanceMs: 0)
        let fullRms = rms(fullOut[480..<fullOut.count])
        #expect(fullRms > 0.2)

        monitor.setSoftwareGain(0.25)
        let quarterOut = renderBlock(advanceMs: 20.0)
        let quarterRms = rms(quarterOut[480..<quarterOut.count])
        let ratio = quarterRms / fullRms
        #expect(ratio > 0.18 && ratio < 0.32)

        monitor.setSoftwareGain(0.0)
        let mutedOut = renderBlock(advanceMs: 20.0)
        let mutedPeak = mutedOut.map { abs($0) }.max() ?? 1.0
        #expect(mutedPeak == 0.0)
    }
}

@Suite("CoverTheme Tests")
struct CoverThemeTests {
    @Test("CoverImage MIME sniffer rejects SVG and computes 16-hex SHA-256 revision")
    func coverImageSnifferAndRevision() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13])
        let webp = Data("RIFF\u{00}\u{00}\u{00}\u{00}WEBP".utf8)
        let gif = Data("GIF89a...".utf8)
        let svg = Data("<svg onload='bad'>".utf8)

        #expect(CoverImage.detectMimeType(jpeg) == "image/jpeg")
        #expect(CoverImage.detectMimeType(png) == "image/png")
        #expect(CoverImage.detectMimeType(webp) == "image/webp")
        #expect(CoverImage.detectMimeType(gif) == "image/gif")
        #expect(CoverImage.detectMimeType(svg) == nil)

        let cover = CoverImage(data: png)
        #expect(cover != nil)
        #expect(cover?.revision.count == 16)
        #expect(CoverImage(data: Data()) == nil)
        #expect(CoverImage(data: Data(repeating: 0xAA, count: CoverImage.maxByteCount + 1)) == nil)
    }

    @Test("Bundled wwwroot/theme.js dominant color extraction and WCAG contrast invariants")
    func bundledWwwrootThemeJsDominantColorAndContrast() throws {
        let htmlData = try #require(DormCastResources.loadStaticAsset(path: "/")?.data)
        let themeJsData = try #require(DormCastResources.loadStaticAsset(path: "/theme.js")?.data)
        let mediaJsData = try #require(DormCastResources.loadStaticAsset(path: "/media.js")?.data)
        let cssData = try #require(DormCastResources.loadStaticAsset(path: "/style.css")?.data)

        let html = String(decoding: htmlData, as: UTF8.self)
        let themeJs = String(decoding: themeJsData, as: UTF8.self)
        let mediaJs = String(decoding: mediaJsData, as: UTF8.self)
        let css = String(decoding: cssData, as: UTF8.self)

        let themeIdx = try #require(html.range(of: "/theme.js")?.lowerBound)
        let mediaIdx = try #require(html.range(of: "/media.js")?.lowerBound)
        #expect(themeIdx < mediaIdx)
        #expect(mediaJs.contains("DormCastTheme"))
        #expect(css.contains("--bg:#101612"))
        #expect(css.contains("--accent:#c9f37f"))
        #expect(css.contains("--accent-hover:#dcffac"))

        let ctx = try #require(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in
            jsException = exc?.toString()
        }
        ctx.evaluateScript("var globalThis = this;")
        ctx.evaluateScript(themeJs)
        #expect(jsException == nil)

        let script = """
        (function() {
          var T = globalThis.DormCastTheme;
          if (!T || T.DEFAULT_THEME_COLOR !== '#101612') return 'bad default';
          function makeBuf(w, h, fn) {
            var out = new Uint8ClampedArray(w * h * 4);
            for (var y = 0; y < h; y++) {
              for (var x = 0; x < w; x++) {
                var c = fn(x, y, w, h);
                var i = (y * w + x) * 4;
                out[i] = c[0]; out[i+1] = c[1]; out[i+2] = c[2]; out[i+3] = c.length > 3 ? c[3] : 255;
              }
            }
            return out;
          }
          if (T.extractDominantColor(new Uint8ClampedArray(16), 2, 2) !== null) return 'transparent not null';
          var red = T.extractDominantColor(makeBuf(32, 32, function(x,y,w,h){ return (x<4||x>=w-4||y<4||y>=h-4)?[15,15,15]:[215,48,62]; }), 32, 32);
          if (!red || red.monochrome || red.r <= 180) return 'red failed';
          var mono = T.extractDominantColor(makeBuf(32, 32, function(x,y){ return (((x>>2)+(y>>2))%2===0)?[230,230,230]:[25,25,25]; }), 32, 32);
          if (!mono || !mono.monochrome) return 'mono failed';
          var monoPal = T.buildPalette(mono);
          if (T.contrastRatio(monoPal.accentRgb, monoPal.surfaceRgb) < 5.5) return 'mono contrast failed';
          for (var h = 0; h < 360; h += 30) {
            var rgb = T.hslToRgb(h, 0.85, 0.50);
            var pal = T.buildPalette(rgb);
            if (T.contrastRatio(pal.accentRgb, pal.surfaceRgb) < 5.0) return 'surface contrast failed at ' + h;
            if (T.contrastRatio(pal.accentRgb, pal.inkRgb) < 5.5) return 'ink contrast failed at ' + h;
          }
          return 'OK';
        })();
        """
        let result = ctx.evaluateScript(script)?.toString()
        #expect(jsException == nil)
        #expect(result == "OK")
    }
}

private final class MockGainAudioEngine: AudioEngineProtocol, @unchecked Sendable {
    var encodeLocalMonitor: Bool = false
    var nowMs: Double = 0
    var deviceName: String = "Mock"
    var captureStatus: String = "Mock"
    var peak: Double = 0
    var failure: Error? = nil
    var onFrameReady: (@Sendable (EncodedFrame) -> Void)?
    private let lock = NSLock()
    var gainHistory: [Float] = []

    func setMasterGain(_ gain: Float) {
        lock.withLock { gainHistory.append(gain) }
    }

    func snapshot() -> AudioEngineSnapshot { .idle }
    func start() throws {}
    func stop() {}
}

private final class LockedGainHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Float] = []

    func append(_ v: Float) {
        lock.withLock { values.append(v) }
    }

    var last: Float? {
        lock.withLock { values.last }
    }
}

private final class MockZeroTargetSync: SyncCoordinatorProtocol, @unchecked Sendable {
    func report(id: String, name: String, naturalMs: Double, uncertaintyMs: Double, playing: Bool, nowMs: Double) -> Bool { false }
    func baseline(id: String) -> Double? { nil }
    func samples(id: String) -> Int { 0 }
    func remove(id: String) {}
    func setBackground(id: String, hidden: Bool) {}
    func setHostLatency(_ valueMs: Double) {}
    func state(nowMs: Double) -> SyncState {
        SyncState(
            targetMs: 0,
            referenceDevice: "host",
            measuredDevices: 1,
            marginMs: 0,
            maximumMs: 2000,
            desiredMs: 0,
            direction: "stable",
            playoutTargetMs: 0
        )
    }
}
