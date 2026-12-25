import Foundation
import Testing
@testable import DormCastCore

@Suite("RemoteControl Tests")
struct RemoteControlTests {
    @Test("BroadcastOptions validation rules")
    func broadcastOptionsValidation() throws {
        let valid = BroadcastOptions(name: "宿舍之音", port: 8080, frameMs: 20, bufferMs: 60, syncEnabled: true, hostPlayback: false)
        try valid.validate()

        #expect(throws: BroadcastValidationError.invalidName) {
            try BroadcastOptions(name: "", port: 8080).validate()
        }
        #expect(throws: BroadcastValidationError.invalidPort) {
            try BroadcastOptions(port: 80).validate()
        }
        #expect(throws: BroadcastValidationError.invalidFrameMs) {
            try BroadcastOptions(frameMs: 15).validate()
        }
        #expect(throws: BroadcastValidationError.invalidBufferMs) {
            try BroadcastOptions(bufferMs: 5).validate()
        }
        #expect(throws: BroadcastValidationError.hostPlaybackRequiresSync) {
            try BroadcastOptions(syncEnabled: false, hostPlayback: true, captureDeviceId: "i1", outputDeviceId: "p1").validate()
        }
        #expect(throws: BroadcastValidationError.hostPlaybackRequiresDistinctDevices) {
            try BroadcastOptions(hostPlayback: true, captureDeviceId: "same", outputDeviceId: "same").validate()
        }
    }

    @Test("NowPlayingInfo and HostControlState PascalCase wire schema and camelCase decode fallback")
    func nowPlayingAndHostControlPascalCaseWireSchema() throws {
        let info = NowPlayingInfo(
            title: "Test Song",
            artist: "Test Artist",
            album: "Test Album",
            source: "com.apple.Music",
            playing: true,
            coverRevision: "0123456789abcdef",
            positionSeconds: 42.5,
            durationSeconds: 210.0,
            hasSession: true,
            canPlay: true,
            canPause: true,
            canPrevious: true,
            canNext: true,
            canSeek: true,
            positionAvailable: true,
            positionUpdatedAtUnixMs: 1_700_000_000_000
        )
        let npData = try JSONEncoder().encode(info)
        let npObj = try #require(JSONSerialization.jsonObject(with: npData) as? [String: Any])
        #expect(npObj["Title"] as? String == "Test Song")
        #expect(npObj["Artist"] as? String == "Test Artist")
        #expect(npObj["Album"] as? String == "Test Album")
        #expect(npObj["Source"] as? String == "com.apple.Music")
        #expect(npObj["Playing"] as? Bool == true)
        #expect(npObj["CoverRevision"] as? String == "0123456789abcdef")
        #expect(npObj["HasSession"] as? Bool == true)
        #expect(npObj["CanNext"] as? Bool == true)
        #expect(npObj["CanSeek"] as? Bool == true)
        #expect(npObj["PositionAvailable"] as? Bool == true)
        #expect((npObj["PositionUpdatedAtUnixMs"] as? NSNumber)?.int64Value == 1_700_000_000_000)

        #expect(try JSONDecoder().decode(NowPlayingInfo.self, from: npData) == info)
        #expect(abs(info.interpolatedPositionSeconds(nowUnixMs: 1_700_000_005_000) - 47.5) <= 0.001)

        let camelJson = #"{"title":"Camel","artist":"A","playing":true,"hasSession":true,"positionSeconds":10.5,"durationSeconds":120.0,"canSeek":true,"positionAvailable":true,"positionUpdatedAtUnixMs":1700000001000}"#.data(using: .utf8)!
        let fromCamel = try JSONDecoder().decode(NowPlayingInfo.self, from: camelJson)
        #expect(fromCamel.title == "Camel")
        #expect(fromCamel.artist == "A")
        #expect(fromCamel.playing)
        #expect(fromCamel.canSeek)
        #expect(fromCamel.positionAvailable)
        #expect(fromCamel.positionUpdatedAtUnixMs == 1_700_000_001_000)

        let ctrl = HostControlState(
            enabled: true,
            volume: HostVolumeState(available: true, level: 0.65, muted: false, deviceName: "Built-in Output")
        )
        let ctrlData = try JSONEncoder().encode(ctrl)
        let ctrlObj = try #require(JSONSerialization.jsonObject(with: ctrlData) as? [String: Any])
        #expect(ctrlObj["Enabled"] as? Bool == true)
        let volObj = try #require(ctrlObj["Volume"] as? [String: Any])
        #expect(volObj["Available"] as? Bool == true)
        #expect(abs((volObj["Level"] as? Double ?? -1) - 0.65) <= 0.001)
        #expect(volObj["Muted"] as? Bool == false)
        #expect(volObj["DeviceName"] as? String == "Built-in Output")
        #expect(try JSONDecoder().decode(HostControlState.self, from: ctrlData) == ctrl)
    }

    @Test("HostControlService execution, validation, bounds, and 120ms debounce")
    func hostControlServiceExecutionValidationAndDebounce() async {
        let mockNP = MockNowPlayingProvider()
        let mockVol = MockSpeakerVolumeController(initial: SpeakerVolumeState(deviceId: "spk1", name: "Mock Speaker", level: 0.5, muted: false))

        let disabled = HostControlService(
            options: BroadcastOptions(remoteControlEnabled: false),
            nowPlayingProvider: mockNP,
            volumeControllerFactory: { _ in mockVol }
        )
        let disabledRes = await disabled.execute(action: "play", level: nil, delta: nil, muted: nil)
        #expect(!disabledRes.ok)
        #expect(disabledRes.state?.enabled == false)
        #expect(disabledRes.state?.volume.available == false)

        let disabledSeek = await disabled.execute(action: "seek", level: nil, delta: nil, muted: nil, position: 30)
        #expect(!disabledSeek.ok)
        #expect(disabledSeek.state?.enabled == false)

        let service = HostControlService(
            options: BroadcastOptions(remoteControlEnabled: true),
            nowPlayingProvider: mockNP,
            volumeControllerFactory: { _ in mockVol }
        )
        service.start()

        let badAction = await service.execute(action: "explode", level: nil, delta: nil, muted: nil)
        let badVolHigh = await service.execute(action: "volume", level: 1.5, delta: nil, muted: nil)
        let badVolNan = await service.execute(action: "volume", level: .nan, delta: nil, muted: nil)
        let badStep = await service.execute(action: "volume-step", level: nil, delta: 2.0, muted: nil)
        let badSeekNeg = await service.execute(action: "seek", level: nil, delta: nil, muted: nil, position: -5)
        let badSeekNil = await service.execute(action: "seek", level: nil, delta: nil, muted: nil, position: nil)
        #expect(!badAction.ok)
        #expect(!badVolHigh.ok)
        #expect(!badVolNan.ok)
        #expect(!badStep.ok)
        #expect(!badSeekNeg.ok)
        #expect(!badSeekNil.ok)

        let seekRes = await service.execute(action: "seek", level: nil, delta: nil, muted: nil, position: 88.5)
        #expect(seekRes.ok)
        #expect(abs((seekRes.nowPlaying?.positionSeconds ?? -1) - 88.5) <= 0.001)
        #expect(abs((mockNP.lastSeekPosition ?? -1) - 88.5) <= 0.001)

        let playRes = await service.execute(action: "play", level: nil, delta: nil, muted: nil)
        #expect(playRes.ok)
        #expect(mockNP.actions == ["seek", "play"])

        let dupPlayRes = await service.execute(action: "play", level: nil, delta: nil, muted: nil)
        #expect(dupPlayRes.ok)
        #expect(mockNP.actions == ["seek", "play"])

        let nextRes = await service.execute(action: "next", level: nil, delta: nil, muted: nil)
        #expect(nextRes.ok)
        #expect(nextRes.nowPlaying?.title == "Track 2")

        let volRes = await service.execute(action: "volume", level: 0.72, delta: nil, muted: nil)
        #expect(volRes.ok)
        #expect(abs((volRes.state?.volume.level ?? -1) - 0.72) <= 0.001)
        #expect(abs((mockVol.current?.level ?? -1) - 0.72) <= 0.001)

        let stepRes = await service.execute(action: "volume-step", level: nil, delta: -0.10, muted: nil)
        #expect(stepRes.ok)
        #expect(abs((stepRes.state?.volume.level ?? -1) - 0.62) <= 0.005)

        let muteRes = await service.execute(action: "mute", level: nil, delta: nil, muted: true)
        #expect(muteRes.ok)
        #expect(muteRes.state?.volume.muted == true)

        let toggleMuteRes = await service.execute(action: "mute-toggle", level: nil, delta: nil, muted: nil)
        #expect(toggleMuteRes.ok)
        #expect(toggleMuteRes.state?.volume.muted == false)

        await service.stop()
        #expect(mockVol.stopCalls == 1)
    }

    @Test("HostControlService with ownsVolumeController=false preserves shared volume controller across stop and works in software volume mode")
    func sharedVolumeControllerPreservedAndSoftwareVolumeSupported() async {
        let mockNP = MockNowPlayingProvider()
        let sharedVol = MockSpeakerVolumeController(
            initial: SpeakerVolumeState(deviceId: "dp1", name: "VX1622-4K", level: 0.6, muted: false, isSoftwareControlled: true)
        )

        let service1 = HostControlService(
            options: BroadcastOptions(remoteControlEnabled: true),
            nowPlayingProvider: mockNP,
            volumeControllerFactory: { _ in sharedVol },
            ownsVolumeController: false
        )
        service1.start()
        let volRes1 = await service1.execute(action: "volume", level: 0.35, delta: nil, muted: nil)
        #expect(volRes1.ok)
        #expect(abs((volRes1.state?.volume.level ?? -1) - 0.35) <= 0.001)
        await service1.stop()

        // Shared controller must NOT be stopped when HostControlService stops.
        #expect(sharedVol.stopCalls == 0)
        #expect(sharedVol.current != nil)

        let service2 = HostControlService(
            options: BroadcastOptions(remoteControlEnabled: true),
            nowPlayingProvider: mockNP,
            volumeControllerFactory: { _ in sharedVol },
            ownsVolumeController: false
        )
        service2.start()
        let stepRes = await service2.execute(action: "volume-step", level: nil, delta: 0.15, muted: nil)
        #expect(stepRes.ok)
        #expect(abs((stepRes.state?.volume.level ?? -1) - 0.50) <= 0.005)
        let muteRes = await service2.execute(action: "mute-toggle", level: nil, delta: nil, muted: nil)
        #expect(muteRes.ok)
        #expect(muteRes.state?.volume.muted == true)
        await service2.stop()
        #expect(sharedVol.stopCalls == 0)
    }

    @Test("HostControlService keeps volume available whenever remoteControlEnabled=true even before volume controller populates")
    func volumeAlwaysAvailableWhenRemoteControlEnabled() async {
        let mockNP = MockNowPlayingProvider()
        let emptyVol = MockSpeakerVolumeController(initial: nil)
        let service = HostControlService(
            options: BroadcastOptions(remoteControlEnabled: true),
            nowPlayingProvider: mockNP,
            volumeControllerFactory: { _ in emptyVol }
        )
        service.start()
        #expect(service.controlState.enabled)
        #expect(service.controlState.volume.available)

        let volRes = await service.execute(action: "volume", level: 0.42, delta: nil, muted: nil)
        #expect(volRes.ok)
        #expect(volRes.state?.volume.available == true)
        #expect(abs((volRes.state?.volume.level ?? -1) - 0.42) <= 0.001)

        let muteRes = await service.execute(action: "mute-toggle", level: nil, delta: nil, muted: nil)
        #expect(muteRes.ok)
        #expect(muteRes.state?.volume.available == true)
        #expect(muteRes.state?.volume.muted == true)
        await service.stop()
    }

    @Test("ClientDetailRow 15 labels match spec order")
    func clientDetailRow15Labels() {
        #expect(
            ClientDetailRow.labels ==
            ["基础路径", "主机补偿", "计划补偿", "延迟目标", "播放偏差", "播放时间线", "网络 RTT", "网络抖动", "接收缓冲", "丢包率", "基础缓冲", "输出延迟", "硬件校准", "校时 RTT / 误差", "发送 / 丢弃帧"]
        )
        let snap = ClientSnapshot(
            id: "abcd1234",
            name: "MacBook",
            state: "原生时间轴",
            localPreview: false,
            background: false,
            sendDelayMs: 140,
            plannedSendDelayMs: 140,
            baselineMs: 50,
            metricsAgeMs: 500,
            measurementAgeMs: 400,
            metrics: PeerMetrics(rttMs: 4.5, jitterMs: 1.2, bufferMs: 20, lossPercent: 0.1, outputLatencyMs: 24, browserBaseLatencyMs: 10, clockRttMs: 3.0, clockUncertaintyMs: 1.5, naturalMs: 50, hardwareCorrectionMs: 0),
            sentFrames: 100,
            droppedFrames: 1
        )
        let row = ClientDetailRow.from(snap, targetMs: 250)
        #expect(row.values.count == 15)
        #expect(row.values[0] == "50.0 ms")
        #expect(row.values[4] == "-60.0 ms")
        #expect(row.values[14] == "100 / 1")
    }
}

private final class MockNowPlayingProvider: NowPlayingProviderProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let tracks = ["Track 1", "Track 2", "Track 3"]
    private var idx = 0
    private var playing = false
    private var position: Double = 15
    private var updatedAtMs: Int64 = 1_700_000_000_000
    var actions: [String] = []
    var lastSeekPosition: Double?
    var onChanged: (@Sendable (NowPlayingInfo) -> Void)?

    var current: NowPlayingInfo {
        lock.lock()
        defer { lock.unlock() }
        return NowPlayingInfo(
            title: tracks[idx],
            artist: "Artist",
            album: "Album",
            source: "mock.app",
            playing: playing,
            positionSeconds: position,
            durationSeconds: 200,
            hasSession: true,
            canPlay: true,
            canPause: true,
            canPrevious: true,
            canNext: true,
            canSeek: true,
            positionAvailable: true,
            positionUpdatedAtUnixMs: updatedAtMs
        )
    }

    func cover(revision: String) -> CoverImage? { nil }
    func start() {}
    func stop() async {}
    func triggerRefresh() {}

    func control(action: String, positionSeconds: Double? = nil) async -> HostControlResult {
        lock.withLock {
            actions.append(action)
            switch action {
            case "play": playing = true
            case "pause": playing = false
            case "toggle": playing.toggle()
            case "next": idx = (idx + 1) % tracks.count
            case "previous": idx = (idx - 1 + tracks.count) % tracks.count
            case "seek":
                if let pos = positionSeconds {
                    let clamped = min(max(0, pos), 200)
                    position = clamped
                    lastSeekPosition = clamped
                    updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                }
            default: break
            }
        }
        let info = current
        onChanged?(info)
        return HostControlResult(ok: true, action: action, nowPlaying: info)
    }
}

final class MockSpeakerVolumeController: SpeakerVolumeControllerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SpeakerVolumeState?
    var stopCalls = 0
    var onChanged: (@Sendable (SpeakerVolumeState) -> Void)?

    init(initial: SpeakerVolumeState?) {
        self.state = initial
    }

    var current: SpeakerVolumeState? {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func configure(preferredDeviceId: String?) {}

    func requestLevel(_ level: Float) {
        let updated: SpeakerVolumeState? = lock.withLock {
            guard var s = state else { return nil }
            s.level = min(max(level, 0), 1)
            if s.level > 0 { s.muted = false }
            state = s
            return s
        }
        if let updated { onChanged?(updated) }
    }

    func requestMute(_ muted: Bool) {
        let updated: SpeakerVolumeState? = lock.withLock {
            guard var s = state else { return nil }
            s.muted = muted
            state = s
            return s
        }
        if let updated { onChanged?(updated) }
    }

    func requestToggleMute() {
        let updated: SpeakerVolumeState? = lock.withLock {
            guard var s = state else { return nil }
            s.muted.toggle()
            state = s
            return s
        }
        if let updated { onChanged?(updated) }
    }

    func stop() {
        lock.withLock { stopCalls += 1 }
    }

    func simulateExternalChange(_ next: SpeakerVolumeState) {
        lock.withLock { state = next }
        onChanged?(next)
    }
}
