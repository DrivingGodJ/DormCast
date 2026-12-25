import Foundation

public struct SyncState: Codable, Equatable, Sendable {
    public var targetMs: Double
    public var referenceDevice: String
    public var measuredDevices: Int
    public var marginMs: Double
    public var maximumMs: Double
    public var desiredMs: Double
    public var direction: String
    public var playoutTargetMs: Double

    public static let initial = SyncState(
        targetMs: 250,
        referenceDevice: "等待设备测量",
        measuredDevices: 0,
        marginMs: 60,
        maximumMs: 2000,
        desiredMs: 250,
        direction: "stable",
        playoutTargetMs: 250
    )

    public init(
        targetMs: Double,
        referenceDevice: String,
        measuredDevices: Int,
        marginMs: Double,
        maximumMs: Double,
        desiredMs: Double,
        direction: String,
        playoutTargetMs: Double
    ) {
        self.targetMs = targetMs
        self.referenceDevice = referenceDevice
        self.measuredDevices = measuredDevices
        self.marginMs = marginMs
        self.maximumMs = maximumMs
        self.desiredMs = desiredMs
        self.direction = direction
        self.playoutTargetMs = playoutTargetMs
    }
}

public struct PeerMetrics: Codable, Equatable, Sendable {
    public var rttMs: Double?
    public var jitterMs: Double?
    public var bufferMs: Double?
    public var lossPercent: Double?
    public var packetsReceived: Int64?
    public var packetsLost: Int64?
    public var concealedSamples: Int64?
    public var totalSamplesReceived: Int64?
    public var audioEnergy: Double?
    public var targetMs: Double?
    public var bufferHintSupported: Bool?
    public var outputLatencyMs: Double?
    public var browserBaseLatencyMs: Double?
    public var clockRttMs: Double?
    public var clockUncertaintyMs: Double?
    public var visibility: String?
    public var backgroundMode: Bool?
    public var mediaPlaying: Bool?
    public var naturalMs: Double?
    public var extraDelayMs: Double?
    public var commonTargetMs: Double?
    public var hardwareCorrectionMs: Double?
    public var sourceTimingAvailable: Bool?
    public var measurementAgeMs: Double?
    public var compensationOwner: String?
    public var estimatedAlignmentErrorMs: Double?
    public var playing: Bool?
    public var uncertaintyMs: Double?
    public var alignmentErrorMs: Double?

    public init(
        rttMs: Double? = nil,
        jitterMs: Double? = nil,
        bufferMs: Double? = nil,
        lossPercent: Double? = nil,
        packetsReceived: Int64? = nil,
        packetsLost: Int64? = nil,
        concealedSamples: Int64? = nil,
        totalSamplesReceived: Int64? = nil,
        audioEnergy: Double? = nil,
        targetMs: Double? = nil,
        bufferHintSupported: Bool? = nil,
        outputLatencyMs: Double? = nil,
        browserBaseLatencyMs: Double? = nil,
        clockRttMs: Double? = nil,
        clockUncertaintyMs: Double? = nil,
        visibility: String? = nil,
        backgroundMode: Bool? = nil,
        mediaPlaying: Bool? = nil,
        naturalMs: Double? = nil,
        extraDelayMs: Double? = nil,
        commonTargetMs: Double? = nil,
        hardwareCorrectionMs: Double? = nil,
        sourceTimingAvailable: Bool? = nil,
        measurementAgeMs: Double? = nil,
        compensationOwner: String? = nil,
        estimatedAlignmentErrorMs: Double? = nil,
        playing: Bool? = nil,
        uncertaintyMs: Double? = nil,
        alignmentErrorMs: Double? = nil
    ) {
        self.rttMs = rttMs
        self.jitterMs = jitterMs
        self.bufferMs = bufferMs
        self.lossPercent = lossPercent
        self.packetsReceived = packetsReceived
        self.packetsLost = packetsLost
        self.concealedSamples = concealedSamples
        self.totalSamplesReceived = totalSamplesReceived
        self.audioEnergy = audioEnergy
        self.targetMs = targetMs
        self.bufferHintSupported = bufferHintSupported
        self.outputLatencyMs = outputLatencyMs
        self.browserBaseLatencyMs = browserBaseLatencyMs
        self.clockRttMs = clockRttMs
        self.clockUncertaintyMs = clockUncertaintyMs
        self.visibility = visibility
        self.backgroundMode = backgroundMode
        self.mediaPlaying = mediaPlaying
        self.naturalMs = naturalMs
        self.extraDelayMs = extraDelayMs
        self.commonTargetMs = commonTargetMs
        self.hardwareCorrectionMs = hardwareCorrectionMs
        self.sourceTimingAvailable = sourceTimingAvailable
        self.measurementAgeMs = measurementAgeMs
        self.compensationOwner = compensationOwner
        self.estimatedAlignmentErrorMs = estimatedAlignmentErrorMs
        self.playing = playing
        self.uncertaintyMs = uncertaintyMs
        self.alignmentErrorMs = alignmentErrorMs
    }
}

public struct ClientSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var state: String
    public var localPreview: Bool
    public var background: Bool
    public var sendDelayMs: Double
    public var plannedSendDelayMs: Double
    public var baselineMs: Double?
    public var metricsAgeMs: Double?
    public var measurementAgeMs: Double?
    public var metrics: PeerMetrics?
    public var sentFrames: Int64
    public var droppedFrames: Int64

    public init(
        id: String,
        name: String,
        state: String,
        localPreview: Bool = false,
        background: Bool = false,
        sendDelayMs: Double = 0,
        plannedSendDelayMs: Double = 0,
        baselineMs: Double? = nil,
        metricsAgeMs: Double? = nil,
        measurementAgeMs: Double? = nil,
        metrics: PeerMetrics? = nil,
        sentFrames: Int64 = 0,
        droppedFrames: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.localPreview = localPreview
        self.background = background
        self.sendDelayMs = sendDelayMs
        self.plannedSendDelayMs = plannedSendDelayMs
        self.baselineMs = baselineMs
        self.metricsAgeMs = metricsAgeMs
        self.measurementAgeMs = measurementAgeMs
        self.metrics = metrics
        self.sentFrames = sentFrames
        self.droppedFrames = droppedFrames
    }
}

public struct ClientDetailRow: Equatable, Identifiable, Sendable {
    public static let labels: [String] = [
        "基础路径",
        "主机补偿",
        "计划补偿",
        "延迟目标",
        "播放偏差",
        "播放时间线",
        "网络 RTT",
        "网络抖动",
        "接收缓冲",
        "丢包率",
        "基础缓冲",
        "输出延迟",
        "硬件校准",
        "校时 RTT / 误差",
        "发送 / 丢弃帧"
    ]

    public var id: String
    public var title: String
    public var freshness: String
    public var values: [String]

    public init(id: String, title: String, freshness: String, values: [String]) {
        self.id = id
        self.title = title
        self.freshness = freshness
        self.values = values
    }

    public static func from(_ client: ClientSnapshot, targetMs: Double) -> ClientDetailRow {
        func ms(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "—" }
            return String(format: "%.1f ms", value)
        }

        let stale = client.measurementAgeMs == nil || (client.measurementAgeMs ?? 0) > 5000
        let measText: String
        if let age = client.measurementAgeMs {
            measText = stale
                ? String(format: "测量 %.0fs 前（旧）", age / 1000.0)
                : String(format: "测量 %.1fs 前", age / 1000.0)
        } else {
            measText = "等待测量"
        }
        let netText: String
        if let mAge = client.metricsAgeMs {
            netText = String(format: " · 网络 %.1fs 前", mAge / 1000.0)
        } else {
            netText = " · 等待网络"
        }

        let errorString: String
        if let baseline = client.baselineMs {
            let err = baseline + client.sendDelayMs - targetMs
            let suffix = stale ? "（旧）" : ""
            errorString = String(format: "%+.1f ms%@", err, suffix)
        } else {
            errorString = "—"
        }

        let m = client.metrics
        let lossString = m?.lossPercent.map { String(format: "%.2f%%", $0) } ?? "—"
        let clockRtt = ms(m?.clockRttMs)
        let clockUnc = ms(m?.clockUncertaintyMs)

        return ClientDetailRow(
            id: client.id,
            title: "\(client.name) · \(client.state) · \(client.background ? "后台" : "前台")",
            freshness: measText + netText,
            values: [
                ms(client.baselineMs),
                ms(client.sendDelayMs),
                ms(client.plannedSendDelayMs),
                ms(targetMs),
                errorString,
                ms(m?.naturalMs),
                ms(m?.rttMs),
                ms(m?.jitterMs),
                ms(m?.bufferMs),
                lossString,
                ms(m?.browserBaseLatencyMs),
                ms(m?.outputLatencyMs),
                ms(m?.hardwareCorrectionMs),
                "\(clockRtt) / ±\(clockUnc)",
                "\(client.sentFrames) / \(client.droppedFrames)"
            ]
        )
    }
}

public struct AudioEngineSnapshot: Codable, Equatable, Sendable {
    public var device: String?
    public var capture: String?
    public var frameMs: Int
    public var sampleRate: Int
    public var channels: Int
    public var bitrate: Int
    public var masterGain: Float
    public var capturedSamples: Int64
    public var peak: Double
    public var actualCaptureBufferMs: Double
    public var captureDiscontinuities: Int64
    public var frames: Int64
    public var sourceSamples: Int64
    public var bufferMs: Double
    public var droppedPcmMs: Double
    public var underrunFrames: Int64
    public var skippedFrames: Int64
    public var maxEncodeMs: Double
    public var error: String?

    public static let idle = AudioEngineSnapshot(
        device: nil,
        capture: "未启动",
        frameMs: BroadcastOptions.defaultFrameMs,
        sampleRate: BroadcastOptions.defaultSampleRate,
        channels: BroadcastOptions.defaultChannels,
        bitrate: BroadcastOptions.defaultBitrateBps,
        masterGain: 1,
        capturedSamples: 0,
        peak: 0,
        actualCaptureBufferMs: 0,
        captureDiscontinuities: 0,
        frames: 0,
        sourceSamples: 0,
        bufferMs: 0,
        droppedPcmMs: 0,
        underrunFrames: 0,
        skippedFrames: 0,
        maxEncodeMs: 0,
        error: nil
    )

    public init(
        device: String?,
        capture: String?,
        frameMs: Int,
        sampleRate: Int,
        channels: Int,
        bitrate: Int,
        masterGain: Float,
        capturedSamples: Int64,
        peak: Double,
        actualCaptureBufferMs: Double,
        captureDiscontinuities: Int64,
        frames: Int64,
        sourceSamples: Int64,
        bufferMs: Double,
        droppedPcmMs: Double,
        underrunFrames: Int64,
        skippedFrames: Int64,
        maxEncodeMs: Double,
        error: String?
    ) {
        self.device = device
        self.capture = capture
        self.frameMs = frameMs
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitrate = bitrate
        self.masterGain = masterGain
        self.capturedSamples = capturedSamples
        self.peak = peak
        self.actualCaptureBufferMs = actualCaptureBufferMs
        self.captureDiscontinuities = captureDiscontinuities
        self.frames = frames
        self.sourceSamples = sourceSamples
        self.bufferMs = bufferMs
        self.droppedPcmMs = droppedPcmMs
        self.underrunFrames = underrunFrames
        self.skippedFrames = skippedFrames
        self.maxEncodeMs = maxEncodeMs
        self.error = error
    }
}

public struct HostMonitorSnapshot: Codable, Equatable, Sendable {
    public var status: String
    public var estimatedOutputMs: Double
    public var hardwareCorrectionMs: Int
    public var alignmentErrorMs: Double
    public var decodedSamples: Int64
    public var bypassDelay: Bool

    public init(
        status: String,
        estimatedOutputMs: Double,
        hardwareCorrectionMs: Int,
        alignmentErrorMs: Double,
        decodedSamples: Int64,
        bypassDelay: Bool = false
    ) {
        self.status = status
        self.estimatedOutputMs = estimatedOutputMs
        self.hardwareCorrectionMs = hardwareCorrectionMs
        self.alignmentErrorMs = alignmentErrorMs
        self.decodedSamples = decodedSamples
        self.bypassDelay = bypassDelay
    }
}

public struct ReceiverSnapshot: Equatable, Sendable {
    public var state: String
    public var detail: String
    public var roomName: String
    public var connected: Bool
    public var locked: Bool
    public var paused: Bool
    public var syncEnabled: Bool
    public var targetMs: Double
    public var playoutTargetMs: Double
    public var alignmentErrorMs: Double?
    public var clockRttMs: Double?
    public var outputLatencyMs: Double
    public var hardwareCorrectionMs: Int
    public var referenceDevice: String
    public var nowPlaying: NowPlayingInfo
    public var hostControl: HostControlState
    public var lastControlFeedback: String?

    public static let idle = ReceiverSnapshot(
        state: "未连接",
        detail: "未连接",
        roomName: "宿舍之音",
        connected: false,
        locked: false,
        paused: false,
        syncEnabled: true,
        targetMs: 250,
        playoutTargetMs: 250,
        alignmentErrorMs: nil,
        clockRttMs: nil,
        outputLatencyMs: 0,
        hardwareCorrectionMs: 0,
        referenceDevice: "等待测量",
        nowPlaying: .empty,
        hostControl: .disabled,
        lastControlFeedback: nil
    )

    public init(
        state: String,
        detail: String,
        roomName: String,
        connected: Bool,
        locked: Bool,
        paused: Bool,
        syncEnabled: Bool,
        targetMs: Double,
        playoutTargetMs: Double,
        alignmentErrorMs: Double?,
        clockRttMs: Double?,
        outputLatencyMs: Double,
        hardwareCorrectionMs: Int,
        referenceDevice: String,
        nowPlaying: NowPlayingInfo,
        hostControl: HostControlState,
        lastControlFeedback: String?
    ) {
        self.state = state
        self.detail = detail
        self.roomName = roomName
        self.connected = connected
        self.locked = locked
        self.paused = paused
        self.syncEnabled = syncEnabled
        self.targetMs = targetMs
        self.playoutTargetMs = playoutTargetMs
        self.alignmentErrorMs = alignmentErrorMs
        self.clockRttMs = clockRttMs
        self.outputLatencyMs = outputLatencyMs
        self.hardwareCorrectionMs = hardwareCorrectionMs
        self.referenceDevice = referenceDevice
        self.nowPlaying = nowPlaying
        self.hostControl = hostControl
        self.lastControlFeedback = lastControlFeedback
    }
}
