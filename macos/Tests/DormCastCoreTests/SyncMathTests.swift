import Foundation
import Testing
@testable import DormCastCore

@Suite("PathLatency Tests")
struct PathLatencyTests {
    @Test("Sliding 5-sample median and initial warmup")
    func slidingFiveSampleMedianAndInitialWarmup() {
        let path = PathLatency()
        path.observe(100, nowMs: 0)
        #expect(path.samples == 1)
        #expect(abs(path.stableMs - 100) <= 0.001)

        path.observe(200, nowMs: 1000)
        #expect(path.samples == 2)
        #expect(abs(path.stableMs - 100) <= 0.001)

        path.observe(150, nowMs: 2000)
        #expect(path.samples == 3)
        #expect(abs(path.stableMs - 150) <= 0.001)
    }

    @Test("5-sample window rejects spike and applies 1500ms EMA, 5ms deadband, 2ms quantize")
    func fiveSampleWindowEmaDeadbandQuantize() {
        let path = PathLatency()
        path.observe(100, nowMs: 0)
        path.observe(100, nowMs: 1000)
        path.observe(100, nowMs: 2000)
        #expect(abs(path.stableMs - 100) <= 0.001)

        // Single huge spike at sample 4 is rejected by median
        path.observe(900, nowMs: 3000)
        #expect(path.samples == 4)
        #expect(abs(path.stableMs - 100) <= 0.001)

        // Small shift < 5ms deadband stays fixed at 100
        path.observe(103, nowMs: 4000)
        #expect(path.samples == 5)
        #expect(abs(path.stableMs - 100) <= 0.001)

        // Sustained 120ms advances 1500ms EMA past 5ms deadband and quantizes to 2ms
        path.observe(120, nowMs: 5500)
        path.observe(120, nowMs: 7000)
        path.observe(120, nowMs: 8500)
        #expect(path.samples == 5)
        #expect(path.stableMs >= 106)
        #expect(path.stableMs <= 120)
        #expect(abs(path.stableMs.truncatingRemainder(dividingBy: 2.0)) <= 0.0001)
    }
}

@Suite("SyncMath Tests")
struct SyncMathTests {
    @Test("Initial 250ms minimum, bounds, and invalid report rejection")
    func initialMinimumBoundsAndNoiseRejection() {
        let room = SyncCoordinator()
        let initial = room.state(nowMs: 0)
        #expect(abs(initial.targetMs - 250) <= 0.001)
        #expect(abs(initial.playoutTargetMs - 250) <= 0.001)
        #expect(abs(initial.marginMs - 60) <= 0.001)
        #expect(abs(initial.maximumMs - 2000) <= 0.001)
        #expect(initial.direction == "stable")

        for t in stride(from: 0, through: 30_000, by: 1000) {
            let ok = room.report(
                id: "a",
                name: "fast",
                naturalMs: 100.0 + Double((t % 3000) - 1000) / 50.0,
                uncertaintyMs: 2,
                playing: true,
                nowMs: Double(t)
            )
            #expect(ok)
            #expect(abs(room.state(nowMs: Double(t)).targetMs - 250) <= 0.001)
        }

        #expect(!room.report(id: "bad", name: "bad", naturalMs: .nan, uncertaintyMs: 1, playing: true, nowMs: 30_000))
        #expect(!room.report(id: "bad", name: "bad", naturalMs: -1, uncertaintyMs: 1, playing: true, nowMs: 30_000))
        #expect(!room.report(id: "bad", name: "bad", naturalMs: 1941, uncertaintyMs: 1, playing: true, nowMs: 30_000))
        #expect(!room.report(id: "bad", name: "bad", naturalMs: 900, uncertaintyMs: 80, playing: true, nowMs: 30_000))
        #expect(!room.report(id: "bad", name: "bad", naturalMs: 900, uncertaintyMs: -0.1, playing: true, nowMs: 30_000))
    }

    @Test("Hysteresis 8s up / 60s down, 50ms bucket, and 20ms/s slew")
    func hysteresis8sUpAnd60sDownAndSlew() {
        let room = SyncCoordinator()
        for t in stride(from: 0, through: 30_000, by: 1000) {
            room.report(id: "a", name: "fast", naturalMs: 100, uncertaintyMs: 2, playing: true, nowMs: Double(t))
            _ = room.state(nowMs: Double(t))
        }

        var trace: [SyncState] = []
        for t in stride(from: 31_000, through: 70_000, by: 1000) {
            let natural = (t == 32_000) ? 1000.0 : 320.0
            room.report(id: "b", name: "slow", naturalMs: natural, uncertaintyMs: 2, playing: true, nowMs: Double(t))
            let state = room.state(nowMs: Double(t))
            trace.append(state)
            if t < 39_000 {
                #expect(abs(state.targetMs - 250) <= 0.001)
            }
        }

        let at70s = room.state(nowMs: 70_000)
        #expect(abs(at70s.targetMs - 400) <= 0.001)
        #expect(trace.contains(where: { $0.direction == "observing" }))
        #expect(trace.contains(where: { $0.direction == "increasing" }))

        for pair in zip(trace, trace.dropFirst()) {
            #expect(abs(pair.0.playoutTargetMs - pair.1.playoutTargetMs) <= 20.1)
        }

        room.remove(id: "b")
        _ = room.state(nowMs: 71_000)
        #expect(abs(room.state(nowMs: 90_000).targetMs - 400) <= 0.001)
        #expect(abs(room.state(nowMs: 130_000).targetMs - 400) <= 0.001)
        #expect(room.state(nowMs: 130_000).direction == "settling")

        for t in stride(from: 91_000, through: 150_000, by: 1000) {
            _ = room.state(nowMs: Double(t))
            for i in 1..<10 {
                _ = room.state(nowMs: Double(t + i))
            }
        }
        let settled = room.state(nowMs: 150_010)
        #expect(abs(settled.targetMs - 250) <= 0.001)
    }

    @Test("15s foreground expiry, background preservation, 2000ms ceiling, and host latency")
    func foregroundExpiryBackgroundAndBounds() {
        let room = SyncCoordinator()
        for t in stride(from: 0, through: 5_000, by: 1000) {
            room.report(id: "fg", name: "Phone", naturalMs: 400, uncertaintyMs: 2, playing: true, nowMs: Double(t))
            _ = room.state(nowMs: Double(t))
        }
        #expect(room.state(nowMs: 15_000).measuredDevices == 1)
        #expect(room.state(nowMs: 20_001).measuredDevices == 0)

        let bg = SyncCoordinator()
        for t in stride(from: 0, through: 12_000, by: 1000) {
            bg.report(id: "p", name: "phone", naturalMs: 400, uncertaintyMs: 1, playing: true, nowMs: Double(t))
            bg.setBackground(id: "p", hidden: true)
            _ = bg.state(nowMs: Double(t))
        }
        let bgState = bg.state(nowMs: 60_000)
        #expect(bgState.measuredDevices == 1)
        #expect(abs(bgState.targetMs - 500) <= 0.001)

        let hi = SyncCoordinator()
        hi.setHostLatency(1940)
        let hiState = hi.state(nowMs: 10_000)
        #expect(abs(hiState.desiredMs - 2000) <= 0.001)
        #expect(hiState.referenceDevice == "主机扬声器")
        #expect(abs(hi.state(nowMs: 20_000).targetMs - 2000) <= 0.001)

        hi.report(id: "x", name: "X", naturalMs: 100, uncertaintyMs: 1, playing: true, nowMs: 21_000)
        #expect(hi.samples(id: "x") == 1)
        #expect(!hi.report(id: "x", name: "X", naturalMs: 100, uncertaintyMs: 1, playing: false, nowMs: 22_000))
        #expect(hi.samples(id: "x") == 0)
    }

    @Test("HostCompensation seeds initial hold and slews at 40ms/s")
    func hostCompensationSeedingAndRate() {
        let hold = HostCompensation()
        hold.setDesired(160)
        #expect(abs(hold.appliedMs - 160) <= 0.001)
        hold.setDesired(20)
        for t in stride(from: 0, through: 1000, by: 50) {
            _ = hold.advance(nowMs: Double(t))
        }
        #expect(hold.appliedMs >= 115 && hold.appliedMs <= 125)

        for t in stride(from: 1050, through: 4000, by: 50) {
            _ = hold.advance(nowMs: Double(t))
        }
        #expect(abs(hold.appliedMs - 20) <= 0.1)

        hold.setDesired(5000)
        #expect(abs(hold.desiredMs - 1960) <= 0.001)
    }
}

@Suite("TimelineClock Tests")
struct TimelineClockTests {
    @Test("NTP 4-timestamp offset, min-RTT selection, and RTT spike coasting")
    func ntpFourTimestampOffsetAndCoasting() {
        let clock = TimelineClock()
        for i in 0..<3 {
            let t0 = 1000.0 + Double(i) * 100.0
            let t1 = 1510.0 + Double(i) * 100.0
            let t2 = 1520.0 + Double(i) * 100.0
            let t3 = 1030.0 + Double(i) * 100.0
            #expect(clock.observe(t0: t0, t1: t1, t2: t2, t3: t3))
        }
        #expect(clock.ready)
        #expect(abs((clock.best?.offsetMs ?? -1) - 500) <= 0.001)
        #expect(abs((clock.best?.rttMs ?? -1) - 20) <= 0.001)

        #expect(clock.observe(t0: 1400, t1: 1950, t2: 1960, t3: 1490))
        #expect(abs((clock.best?.offsetMs ?? -1) - 500) <= 0.001)

        #expect(!clock.observe(t0: 2000, t1: 2100, t2: 2200, t3: 1900))
        #expect(!clock.observe(t0: 2000, t1: 2300, t2: 2200, t3: 2100))
        #expect(!clock.observe(t0: .nan, t1: 100, t2: 100, t3: 110))
        #expect(!clock.observe(t0: 1000, t1: 1500, t2: 1500, t3: 2500))

        for i in 0..<3 {
            let base = 40_000.0 + Double(i) * 200.0
            #expect(clock.observe(t0: base, t1: base + 575, t2: base + 575, t3: base + 150))
        }
        #expect(clock.ready)
        let coasted = clock.serverNowMs(localNowMs: 45_000)
        #expect(coasted != nil)
        #expect(abs((coasted ?? 0) - 45_500) <= 0.001)

        clock.clear()
        #expect(!clock.ready)
        #expect(clock.serverNowMs(localNowMs: 45_000) == nil)
    }

    @Test("Playback rate pull bounded to ±1.5% and >150ms snap")
    func computePlaybackStepPullAndSnap() {
        let slowPull = TimelineClock.computePlaybackStep(cursorFrames: 10_000, desiredFrames: 10_240)
        #expect(!slowPull.snap)
        #expect(slowPull.step > 1.005 && slowPull.step <= 1.015)

        let boundedMax = TimelineClock.computePlaybackStep(cursorFrames: 10_000, desiredFrames: 14_800)
        #expect(!boundedMax.snap)
        #expect(abs(boundedMax.step - 1.015) <= 0.0001)

        let boundedMin = TimelineClock.computePlaybackStep(cursorFrames: 14_800, desiredFrames: 10_000)
        #expect(!boundedMin.snap)
        #expect(abs(boundedMin.step - 0.985) <= 0.0001)

        let snapResult = TimelineClock.computePlaybackStep(cursorFrames: 10_000, desiredFrames: 18_000)
        #expect(snapResult.snap)
        #expect(abs(snapResult.step - 1.0) <= 0.0001)
    }

    @Test("TimelinePcmBuffer interpolation, RTP unwrap, and PcmRing bounds")
    func timelinePcmBufferAndPcmRing() {
        let pcm = TimelinePcmBuffer(capacityFrames: 256)
        pcm.write(startSample: 500, stereo: [0.25, -0.25, 0.75, -0.75])
        #expect(pcm.hasSample(at: 500))
        #expect(pcm.hasSample(at: 501))
        #expect(!pcm.hasSample(at: 499))
        #expect(!pcm.hasSample(at: 502))

        var outSamples = [Float](repeating: 0, count: 2)
        _ = pcm.read(position: 500.5, step: 1.0, into: &outSamples)
        #expect(abs(outSamples[0] - 0.5) <= 0.001)
        #expect(abs(outSamples[1] + 0.5) <= 0.001)

        _ = pcm.read(position: 0, step: 1.0, into: &outSamples)
        #expect(outSamples == [0, 0])

        #expect(TimelinePcmBuffer.unwrap(timestamp: 48, referenceSample: 4_294_967_296 + 48) == 4_294_967_296 + 48)

        let ring = PcmRing(capacity: 8)
        ring.write([1, 2, 3, 4, 5, 6])
        ring.write([7, 8, 9, 10])
        var target = [Float](repeating: -1, count: 8)
        #expect(ring.read(into: &target) == 8)
        #expect(target == [3, 4, 5, 6, 7, 8, 9, 10])
        #expect(ring.droppedSamples == 2)
        #expect(ring.read(into: &target) == 0)
        #expect(target == [Float](repeating: 0, count: 8))

        ring.write((0..<20).map { Float($0) })
        _ = ring.read(into: &target)
        #expect(target == (12..<20).map { Float($0) })
    }
}
