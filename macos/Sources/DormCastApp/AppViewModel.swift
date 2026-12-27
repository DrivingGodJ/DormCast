import AppKit
import Combine
import DormCastCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

public enum DormCastTab: String, CaseIterable, Identifiable, Sendable {
    case broadcast = "broadcast"
    case receive = "receive"
    case settings = "settings"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .broadcast: return "广播"
        case .receive: return "接收"
        case .settings: return "关于"
        }
    }

    public var symbol: String {
        switch self {
        case .broadcast: return "dot.radiowaves.left.and.right"
        case .receive: return "hifispeaker.2"
        case .settings: return "info.circle"
        }
    }
}

public enum UpdateCheckStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(version: String)
    case available(ReleaseUpdateInfo)
    case failed(String)

    public var summaryText: String {
        switch self {
        case .idle:
            return "点击检查新版本"
        case .checking:
            return "正在检查更新…"
        case .upToDate(let version):
            return "已是最新版本 (v\(version))"
        case .available(let info):
            return info.isImportant
                ? "发现重要更新 v\(info.version)"
                : "发现普通更新 v\(info.version)"
        case .failed(let msg):
            return "检查失败：\(msg)"
        }
    }
}

@MainActor
public final class AppViewModel: ObservableObject {
    // MARK: - Navigation & Sheets
    @Published public var selectedTab: DormCastTab = .broadcast
    @Published public var showPermissionGuide: Bool = false
    @Published public var showUpdateSheet: Bool = false
    @Published public var statusDetail: String = "就绪"

    // MARK: - Broadcast Options & Hardware Environment
    @Published public var options: BroadcastOptions
    @Published public var lanInterfaces: [LanInterfaceInfo] = []
    @Published public var selectedInterfaceId: String?
    @Published public var captureDevices: [AudioDeviceChoice] = []
    @Published public var outputDevices: [AudioDeviceChoice] = []
    @Published public var conflictingAudioMixers: [String] = []

    // MARK: - Broadcast Runtime State
    @Published public var isBroadcasting: Bool = false
    @Published public var isBusy: Bool = false
    @Published public var broadcastStartedAt: Date?
    @Published public var elapsedText: String = "00:00"
    @Published public var connectedCount: Int = 0
    @Published public var syncState: SyncState = .initial
    @Published public var audioSnapshot: AudioEngineSnapshot = .idle
    @Published public var clients: [ClientSnapshot] = []
    @Published public var nowPlaying: NowPlayingInfo = .empty
    @Published public var hostPositionSeconds: Double = 0
    @Published public var coverImage: NSImage?
    @Published public var broadcastPalette: DormCastThemePalette = .classic
    @Published public var peakLevel: Double = 0
    @Published public var addressStatus: String = "检测网络…"
    @Published public var fixedAddressAvailable: Bool = false
    @Published public var joinURL: String = ""
    @Published public var ipJoinURL: String = ""
    @Published public var useIPv4Join: Bool = false
    @Published public var tailnetAddress: String?
    @Published public var tailnetJoinURL: String?
    @Published public private(set) var showingTailnet = false
    @Published public var qrImage: NSImage?
    @Published public var didCopyLink: Bool = false

    // MARK: - Volume State
    @Published public var speakerVolume: SpeakerVolumeState?
    @Published public var volumePercent: Double = 50
    @Published public var isMuted: Bool = false

    // MARK: - Receive State
    @Published public var discoveredHosts: [DiscoveredLanHost] = []
    @Published public var isScanningHosts: Bool = false
    private var discoveryVisible = true
    @Published public var manualJoinInput: String = ""
    @Published public var isReceiving: Bool = false
    @Published public var receiverSnapshot: ReceiverSnapshot = .idle
    @Published public var rxCoverImage: NSImage?
    @Published public var rxPalette: DormCastThemePalette = .classic
    @Published public var rxOutputDeviceId: String?
    @Published public var rxHardwareCorrectionMs: Int = 0
    @Published public var rxRemoteVolumePercent: Double = 50
    @Published public var rxPositionSeconds: Double = 0
    @Published public var rxRemoteFeedback: String = ""

    // MARK: - Settings & Updates
    @Published public var silentUpdateCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(silentUpdateCheckEnabled, forKey: DefaultsKey.silentUpdateCheck) }
    }
    @Published public var updateStatus: UpdateCheckStatus = .idle

    // MARK: - Diagnostics & Appearance
    public var currentColorScheme: ColorScheme = .dark

    public var onMenuBarStateChanged: (() -> Void)?

    private enum DefaultsKey {
        static let useIPv4Join = "dormcast.useIPv4Join"
        static let selectedInterfaceId = "dormcast.selectedInterfaceId"
        static let rxOutputDeviceId = "dormcast.rxOutputDeviceId"
        static let rxHardwareCorrectionMs = "dormcast.rxHardwareCorrectionMs"
        static let silentUpdateCheck = "dormcast.silentUpdateCheck"
    }

    private let backend: DormCastBackend
    private var pollTask: Task<Void, Never>?
    private var didStart = false
    private var lastVolumeInputAt: Date = .distantPast
    private var lastRxVolumeInputAt: Date = .distantPast
    private var rxVolumeDragging = false
    private var rxProgressDragging = false
    private var lastRxSeekAt: Date = .distantPast
    private var loadedCoverRevision: String?
    private var loadedRxCoverRevision: String?
    private var lastQRSource: String?
    private var isShuttingDown = false

    public var appVersion: String { backend.currentVersion }

    public var selectedInterface: LanInterfaceInfo? {
        lanInterfaces.first { $0.id == selectedInterfaceId } ?? lanInterfaces.first
    }

    public var selectedCaptureDevice: AudioDeviceChoice? {
        captureDevices.first { $0.id == options.captureDeviceId } ?? captureDevices.first
    }

    public var selectedOutputDevice: AudioDeviceChoice? {
        outputDevices.first { $0.id == options.outputDeviceId } ?? outputDevices.first
    }

    public var broadcastModeLocked: Bool { isReceiving }
    public var receiveModeLocked: Bool { isBroadcasting || isBusy }
    public var canEditBroadcastConfig: Bool { !broadcastModeLocked && !receiveModeLocked }

    public var hasAudioCaptureReady: Bool { selectedCaptureDevice != nil }

    public var hasConflictingAudioMixers: Bool {
        !conflictingAudioMixers.isEmpty && (selectedCaptureDevice?.isProcessTap ?? true)
    }

    public var startButtonTitle: String {
        if isBusy { return "处理中…" }
        if isBroadcasting { return "停止广播" }
        if !hasAudioCaptureReady { return "请配置采集设备" }
        if hasConflictingAudioMixers { return "请先退出 \(conflictingAudioMixers.joined(separator: "、"))" }
        if options.hostPlayback && selectedOutputDevice == nil { return "请选择输出设备" }
        return "开始广播"
    }

    public var canPressStartStop: Bool {
        if broadcastModeLocked || isBusy { return false }
        if isBroadcasting { return true }
        if hasConflictingAudioMixers { return false }
        guard selectedInterface != nil, hasAudioCaptureReady else { return false }
        if options.hostPlayback && selectedOutputDevice == nil { return false }
        return true
    }

    public var displayedJoinURL: String {
        guard isBroadcasting else { return "" }
        if showingTailnet, let url = tailnetJoinURL { return url }
        if useIPv4Join || !fixedAddressAvailable {
            return ipJoinURL.isEmpty ? joinURL : ipJoinURL
        }
        return joinURL.isEmpty ? ipJoinURL : joinURL
    }

    public var clientDetailRows: [ClientDetailRow] {
        clients.map { ClientDetailRow.from($0, targetMs: syncState.playoutTargetMs) }
    }

    public var activeThemePalette: DormCastThemePalette {
        if selectedTab == .receive && isReceiving {
            return rxPalette
        }
        return broadcastPalette
    }

    public var activeBackdropCover: NSImage? {
        if selectedTab == .receive && isReceiving {
            return rxCoverImage
        }
        return coverImage
    }

    public var captureStatusSummary: String {
        if isBroadcasting, let capture = audioSnapshot.capture, !capture.isEmpty {
            return capture
        }
        guard let dev = selectedCaptureDevice else {
            return "未检测到可用采集设备，请授权系统录音或安装虚拟声卡"
        }
        if dev.isProcessTap {
            return "系统音频采集 (macOS Process Tap · 48kHz 立体声)"
        }
        return "采集输入：\(dev.name)"
    }

    public init(backend: DormCastBackend? = nil) {
        self.backend = backend ?? SystemDormCastBackend()
        self.options = BroadcastOptions.load()
        self.useIPv4Join = UserDefaults.standard.bool(forKey: DefaultsKey.useIPv4Join)
        self.selectedInterfaceId = UserDefaults.standard.string(forKey: DefaultsKey.selectedInterfaceId)
        self.rxOutputDeviceId = UserDefaults.standard.string(forKey: DefaultsKey.rxOutputDeviceId)
        self.rxHardwareCorrectionMs = UserDefaults.standard.object(forKey: DefaultsKey.rxHardwareCorrectionMs) as? Int ?? 0
        if UserDefaults.standard.object(forKey: DefaultsKey.silentUpdateCheck) == nil {
            self.silentUpdateCheckEnabled = true
        } else {
            self.silentUpdateCheckEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.silentUpdateCheck)
        }
    }

    // MARK: - Lifecycle

    public func startIfNeeded() {
        guard !didStart else { return }
        didStart = true

        Task {
            await refreshEnvironment()
            startPollingLoop()
            if silentUpdateCheckEnabled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !isShuttingDown {
                    await checkForUpdates(userInitiated: false)
                }
            }
        }
    }

    public func updateColorScheme(_ scheme: ColorScheme) {
        guard currentColorScheme != scheme else { return }
        currentColorScheme = scheme
        broadcastPalette = DormCastCoverThemeExtractor.palette(from: coverImage, colorScheme: scheme)
        rxPalette = DormCastCoverThemeExtractor.palette(from: rxCoverImage, colorScheme: scheme)
    }

    public func selectTab(_ tab: DormCastTab) {
        selectedTab = tab
        if tab == .receive {
            startDiscoveryIfNeeded()
        } else {
            backend.stopDiscovery()
            discoveredHosts = []
            isScanningHosts = false
        }
    }

    public func shutdown() async {
        isShuttingDown = true
        pollTask?.cancel()
        pollTask = nil
        await backend.shutdown()
        isBroadcasting = false
        isReceiving = false
        onMenuBarStateChanged?()
    }

    // MARK: - Environment & Options Persistence

    public func refreshEnvironment() async {
        guard canEditBroadcastConfig else { return }
        let env = await backend.discoverEnvironment()
        lanInterfaces = env.interfaces
        tailnetAddress = env.tailnetAddress
        captureDevices = env.captureDevices
        outputDevices = env.outputDevices
        conflictingAudioMixers = env.conflictingAudioMixers

        if let savedNic = selectedInterfaceId, env.interfaces.contains(where: { $0.id == savedNic }) {
            selectedInterfaceId = savedNic
        } else {
            selectedInterfaceId = env.interfaces.first?.id
        }

        if let capId = options.captureDeviceId, env.captureDevices.contains(where: { $0.id == capId }) {
            // Keep existing selection
        } else {
            options.captureDeviceId = env.captureDevices.first?.id
        }

        if let outId = options.outputDeviceId, env.outputDevices.contains(where: { $0.id == outId }) {
            // Keep existing selection
        } else {
            options.outputDeviceId = env.defaultOutputDeviceId ?? env.outputDevices.first?.id
        }

        if rxOutputDeviceId == nil {
            rxOutputDeviceId = env.defaultOutputDeviceId ?? env.outputDevices.first?.id
        }

        backend.configureVolumeDevice(options.outputDeviceId)
        syncSpeakerVolume(from: backend.currentVolume())

        if !isBroadcasting {
            addressStatus = selectedInterface?.address ?? "无可用局域网"
        }

        persistOptionsSilently()
    }

    public func persistOptionsSilently() {
        UserDefaults.standard.set(selectedInterfaceId, forKey: DefaultsKey.selectedInterfaceId)
        UserDefaults.standard.set(useIPv4Join, forKey: DefaultsKey.useIPv4Join)
        var sanitized = options
        sanitized.name = sanitized.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.name.isEmpty { sanitized.name = "宿舍之音" }
        sanitized.port = min(65535, max(1024, sanitized.port))
        sanitized.hostHardwareCorrectionMs = min(1000, max(-500, sanitized.hostHardwareCorrectionMs))
        sanitized.syncEnabled = true
        try? sanitized.save()
    }

    public func updateBroadcastName(_ name: String) {
        options.name = String(name.prefix(60))
        persistOptionsSilently()
    }

    public func updateBroadcastPort(_ port: Int) {
        options.port = min(65535, max(1024, port))
        persistOptionsSilently()
    }

    public func updateHostPlayback(_ enabled: Bool) {
        options.hostPlayback = enabled
        persistOptionsSilently()
    }

    public func updateHostHardwareCorrection(_ ms: Int) {
        let clamped = min(1000, max(-500, ms))
        options.hostHardwareCorrectionMs = clamped
        backend.setHostHardwareCorrectionMs(clamped)
        persistOptionsSilently()
    }

    public func updateTailnet(_ enabled: Bool) {
        guard canEditBroadcastConfig else { return }
        options.tailnetEnabled = enabled
        persistOptionsSilently()
    }

    public func updateRemoteControlEnabled(_ enabled: Bool) {
        options.remoteControlEnabled = enabled
        persistOptionsSilently()
    }

    public func selectCaptureDevice(_ id: String) {
        options.captureDeviceId = id
        persistOptionsSilently()
    }

    public func selectOutputDevice(_ id: String) {
        options.outputDeviceId = id
        backend.configureVolumeDevice(id)
        syncSpeakerVolume(from: backend.currentVolume())
        persistOptionsSilently()
    }

    public func selectInterface(_ id: String) {
        selectedInterfaceId = id
        UserDefaults.standard.set(id, forKey: DefaultsKey.selectedInterfaceId)
        if !isBroadcasting {
            addressStatus = selectedInterface?.address ?? "无可用局域网"
        }
    }

    // MARK: - Broadcast Control

    public func toggleBroadcast() async {
        if isBroadcasting {
            await stopBroadcast()
        } else {
            await startBroadcast()
        }
    }

    public func startBroadcast() async {
        if !isBroadcasting && hasConflictingAudioMixers {
            statusDetail = "检测到混音软件（\(conflictingAudioMixers.joined(separator: "、"))）正在运行，请先退出后再开始广播"
            return
        }
        guard canPressStartStop, let nic = selectedInterface else { return }
        isBusy = true
        statusDetail = "正在启动广播…"
        defer {
            isBusy = false
            onMenuBarStateChanged?()
        }

        do {
            var launchOptions = options
            launchOptions.name = launchOptions.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if launchOptions.name.isEmpty { launchOptions.name = "宿舍之音" }
            launchOptions.captureDeviceId = selectedCaptureDevice?.id
            launchOptions.outputDeviceId = launchOptions.hostPlayback ? selectedOutputDevice?.id : launchOptions.outputDeviceId
            launchOptions.syncEnabled = true
            try launchOptions.validate()
            try launchOptions.save()
            options = launchOptions

            try await backend.startBroadcast(options: launchOptions, interface: nic)
            isBroadcasting = true
            broadcastStartedAt = Date()
            await pollRuntimeOnce()
            if !fixedAddressAvailable {
                useIPv4Join = true
                statusDetail = "固定地址不可用，已自动切换 IPv4"
            } else {
                statusDetail = "广播已开始"
            }
            refreshQRCodeIfNeeded()
        } catch {
            isBroadcasting = false
            broadcastStartedAt = nil
            statusDetail = "无法开始广播：\(error.localizedDescription)"
            if isAudioPermissionError(error) {
                showPermissionGuide = true
            }
        }
    }

    public func stopBroadcast() async {
        guard !isBusy || isShuttingDown else { return }
        isBusy = true
        defer {
            isBusy = false
            onMenuBarStateChanged?()
        }
        await backend.stopBroadcast()
        isBroadcasting = false
        broadcastStartedAt = nil
        elapsedText = "00:00"
        connectedCount = 0
        clients = []
        syncState = .initial
        audioSnapshot = .idle
        peakLevel = 0
        joinURL = ""
        ipJoinURL = ""
        showingTailnet = false
        tailnetJoinURL = nil
        qrImage = nil
        lastQRSource = nil
        addressStatus = selectedInterface?.address ?? "未广播"
        statusDetail = "广播已停止"
    }

    public func showTailnetLink() {
        guard isBroadcasting, tailnetJoinURL != nil else { return }
        showingTailnet = true
        didCopyLink = false
        refreshQRCodeIfNeeded()
    }

    public func setJoinMode(useIPv4: Bool) {
        showingTailnet = false
        didCopyLink = false
        if !useIPv4 && !fixedAddressAvailable {
            useIPv4Join = true
            UserDefaults.standard.set(true, forKey: DefaultsKey.useIPv4Join)
            refreshQRCodeIfNeeded()
            return
        }
        useIPv4Join = useIPv4
        UserDefaults.standard.set(useIPv4, forKey: DefaultsKey.useIPv4Join)
        refreshQRCodeIfNeeded()
    }

    public func copyJoinURL() {
        let url = displayedJoinURL
        guard !url.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        didCopyLink = true
        statusDetail = "链接已复制"
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            didCopyLink = false
        }
    }

    public func openJoinURLInBrowser() {
        guard let url = URL(string: displayedJoinURL), !displayedJoinURL.isEmpty else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Host Media & Volume Controls

    public func sendHostMediaAction(_ action: HostControlAction) async {
        let result = await backend.executeHostControl(action: action.rawValue, level: nil, delta: nil, muted: nil, position: nil)
        if let message = result.message, !message.isEmpty {
            statusDetail = message
        }
    }

    public func setLocalVolumePercent(_ percent: Double) {
        let clamped = min(100, max(0, percent))
        volumePercent = clamped
        lastVolumeInputAt = Date()
        if clamped > 0 && isMuted {
            isMuted = false
            backend.requestVolumeMute(false)
        }
        backend.requestVolumeLevel(Float(clamped / 100.0))
        onMenuBarStateChanged?()
    }

    public func toggleLocalMute() {
        isMuted.toggle()
        lastVolumeInputAt = Date()
        backend.requestVolumeToggleMute()
        onMenuBarStateChanged?()
    }

    // MARK: - Receive Controls

    public func setDiscoveryVisible(_ visible: Bool) {
        discoveryVisible = visible
        if visible {
            startDiscoveryIfNeeded()
        } else {
            backend.stopDiscovery()
            discoveredHosts = []
            isScanningHosts = false
        }
    }

    public func startDiscoveryIfNeeded() {
        guard selectedTab == .receive, discoveryVisible, !receiveModeLocked else { return }
        isScanningHosts = true
        backend.startDiscovery { [weak self] hosts in
            guard let self, self.discoveryVisible, self.selectedTab == .receive else { return }
            self.discoveredHosts = hosts
            self.isScanningHosts = false
        }
    }

    public func refreshDiscovery() {
        guard !receiveModeLocked else { return }
        isScanningHosts = true
        backend.refreshDiscovery()
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            isScanningHosts = false
        }
    }

    public func connectFromManualInput() async {
        guard !receiveModeLocked else { return }
        guard let room = SavedReceiverRoom.parseJoinUrl(manualJoinInput) else {
            statusDetail = "地址或链接格式无效"
            return
        }
        manualJoinInput = ""
        await connectToRoom(room)
    }

    public func connectToDiscoveredHost(_ host: DiscoveredLanHost) async {
        let room = SavedReceiverRoom.direct(name: host.friendlyName, host: host.ipAddress, port: host.port)
        await connectToRoom(room)
    }

    public func connectToRoom(_ room: SavedReceiverRoom) async {
        guard !receiveModeLocked else { return }
        statusDetail = "正在连接 \(room.name)…"
        do {
            try await backend.startReceiving(
                room: room,
                outputDeviceId: rxOutputDeviceId,
                hardwareCorrectionMs: rxHardwareCorrectionMs
            )
            isReceiving = true
            loadedRxCoverRevision = nil
            rxCoverImage = nil
            rxPalette = .classicAdapted(for: currentColorScheme)
            receiverSnapshot = backend.receiverSnapshot()
            statusDetail = "已连接 \(room.name)"
            onMenuBarStateChanged?()
        } catch {
            isReceiving = false
            statusDetail = "连接失败：\(error.localizedDescription)"
        }
    }

    public func disconnectReceiver() async {
        await backend.stopReceiving()
        isReceiving = false
        receiverSnapshot = .idle
        loadedRxCoverRevision = nil
        rxCoverImage = nil
        rxPalette = .classicAdapted(for: currentColorScheme)
        rxPositionSeconds = 0
        rxProgressDragging = false
        lastRxSeekAt = .distantPast
        rxRemoteFeedback = ""
        statusDetail = "已断开接收"
        onMenuBarStateChanged?()
    }

    public func toggleReceiverPause() {
        guard isReceiving else { return }
        backend.setReceiverPaused(!receiverSnapshot.paused)
        receiverSnapshot = backend.receiverSnapshot()
    }

    public func selectReceiverOutputDevice(_ deviceId: String) {
        rxOutputDeviceId = deviceId
        UserDefaults.standard.set(deviceId, forKey: DefaultsKey.rxOutputDeviceId)
        backend.setReceiverOutputDevice(deviceId)
    }

    public func updateReceiverHardwareCorrection(_ ms: Int) {
        let clamped = min(1000, max(0, ms))
        rxHardwareCorrectionMs = clamped
        UserDefaults.standard.set(clamped, forKey: DefaultsKey.rxHardwareCorrectionMs)
        backend.setReceiverHardwareCorrectionMs(clamped)
    }

    public func sendReceiverRemoteControl(_ action: HostControlAction) async {
        guard isReceiving else { return }
        await backend.sendReceiverControl(action: action.rawValue, level: nil, delta: nil, muted: nil, position: nil)
    }

    public func toggleReceiverRemoteMute() async {
        guard isReceiving else { return }
        let targetMute = !receiverSnapshot.hostControl.volume.muted
        await backend.sendReceiverControl(action: HostControlAction.mute.rawValue, level: nil, delta: nil, muted: targetMute, position: nil)
    }

    public func setReceiverRemoteVolumePercent(_ percent: Double, dragging: Bool) {
        rxVolumeDragging = dragging
        let clamped = min(100, max(0, percent))
        rxRemoteVolumePercent = clamped
        lastRxVolumeInputAt = Date()
        Task {
            await backend.sendReceiverControl(action: HostControlAction.volume.rawValue, level: Float(clamped / 100.0), delta: nil, muted: nil, position: nil)
        }
    }

    public func updateReceiverSeekPreview(_ seconds: Double, dragging: Bool) {
        rxProgressDragging = dragging
        let duration = max(0, receiverSnapshot.nowPlaying.durationSeconds)
        let clamped = min(duration, max(0, seconds.isFinite ? seconds : 0))
        rxPositionSeconds = clamped
        if !dragging {
            lastRxSeekAt = Date()
            Task {
                await sendReceiverSeek(clamped)
            }
        }
    }

    public func sendReceiverSeek(_ seconds: Double) async {
        guard isReceiving else { return }
        let np = receiverSnapshot.nowPlaying
        guard receiverSnapshot.connected,
              receiverSnapshot.hostControl.enabled,
              np.positionAvailable,
              np.canSeek,
              np.durationSeconds > 0,
              seconds.isFinite else {
            return
        }
        let clamped = min(max(0, seconds), np.durationSeconds)
        lastRxSeekAt = Date()
        rxPositionSeconds = clamped
        await backend.sendReceiverControl(
            action: HostControlAction.seek.rawValue,
            level: nil,
            delta: nil,
            muted: nil,
            position: clamped
        )
    }

    // MARK: - Updates & Diagnostics

    public func checkForUpdates(userInitiated: Bool) async {
        if userInitiated {
            updateStatus = .checking
        }
        do {
            if let release = try await backend.checkForUpdates(currentVersion: appVersion) {
                updateStatus = .available(release)
                if userInitiated || release.isImportant {
                    showUpdateSheet = true
                }
            } else {
                updateStatus = .upToDate(version: appVersion)
                if userInitiated {
                    statusDetail = "已是最新版本 (v\(appVersion))"
                }
            }
        } catch {
            if userInitiated {
                updateStatus = .failed(error.localizedDescription)
                statusDetail = "检查更新失败：\(error.localizedDescription)"
            }
        }
    }

    public func exportDiagnostics() async {
        let status = await backend.broadcastStatus()
        guard let data = try? backend.exportDiagnosticsData(status: status, options: options) else {
            statusDetail = "生成诊断数据失败"
            return
        }

        let panel = NSSavePanel()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "DormCast-诊断-\(formatter.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            statusDetail = "已导出诊断：\(url.lastPathComponent)"
        } catch {
            statusDetail = "导出诊断失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Polling Loop

    private func startPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isShuttingDown {
                await self.pollRuntimeOnce()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func pollRuntimeOnce() async {
        let status = await backend.broadcastStatus()

        let previousCount = connectedCount
        let previousRunning = isBroadcasting
        isBroadcasting = status.isRunning
        connectedCount = status.connectedCount
        syncState = status.syncState
        audioSnapshot = status.audioSnapshot
        clients = status.clients
        nowPlaying = status.nowPlaying
        if status.nowPlaying.positionAvailable && status.nowPlaying.durationSeconds > 0 {
            hostPositionSeconds = status.nowPlaying.interpolatedPositionSeconds()
        } else {
            hostPositionSeconds = 0
        }
        peakLevel = status.audioSnapshot.peak
        conflictingAudioMixers = status.conflictingAudioMixers

        if status.isRunning {
            addressStatus = status.addressStatus
            fixedAddressAvailable = status.fixedAddressAvailable
            joinURL = status.joinURL
            ipJoinURL = status.ipJoinURL
            tailnetJoinURL = status.tailnetJoinURL
            if tailnetJoinURL == nil { showingTailnet = false }
            if !fixedAddressAvailable && !useIPv4Join {
                useIPv4Join = true
            }
            if let started = broadcastStartedAt {
                elapsedText = Self.formatElapsed(Date().timeIntervalSince(started))
            } else {
                broadcastStartedAt = Date()
            }
            if !status.networkAvailable || !status.tailnetAvailable || status.audioFailureMessage != nil {
                let failureMsg = status.audioFailureMessage ?? (status.tailnetAvailable ? "网络已断开" : "Tailscale 网卡已断开，请刷新或关闭跨网接收")
                await stopBroadcast()
                statusDetail = failureMsg
            }
        } else {
            broadcastStartedAt = nil
            elapsedText = "00:00"
        }

        refreshQRCodeIfNeeded()

        if let vol = backend.currentVolume() {
            syncSpeakerVolume(from: vol)
        }

        if loadedCoverRevision != status.nowPlaying.coverRevision {
            loadedCoverRevision = status.nowPlaying.coverRevision
            if let rev = status.nowPlaying.coverRevision,
               let cover = await backend.broadcastCover(revision: rev),
               let img = NSImage(data: cover.data) {
                coverImage = img
                broadcastPalette = DormCastCoverThemeExtractor.palette(from: img, colorScheme: currentColorScheme)
            } else {
                coverImage = nil
                broadcastPalette = .classicAdapted(for: currentColorScheme)
            }
        }

        if isReceiving {
            let snap = backend.receiverSnapshot()
            receiverSnapshot = snap
            if snap.connected && snap.hostControl.enabled {
                if !rxVolumeDragging && Date().timeIntervalSince(lastRxVolumeInputAt) > 0.6 {
                    rxRemoteVolumePercent = Double(round(snap.hostControl.volume.level * 100))
                }
            }
            if snap.connected && snap.nowPlaying.positionAvailable && snap.nowPlaying.durationSeconds > 0 {
                if !rxProgressDragging && Date().timeIntervalSince(lastRxSeekAt) > 0.65 {
                    rxPositionSeconds = snap.nowPlaying.interpolatedPositionSeconds()
                }
            } else if !rxProgressDragging {
                rxPositionSeconds = 0
            }
            if let feedback = snap.lastControlFeedback, !feedback.isEmpty {
                rxRemoteFeedback = feedback
            } else if snap.connected && !snap.hostControl.enabled {
                rxRemoteFeedback = "主机未开启远程控制"
            } else {
                rxRemoteFeedback = ""
            }

            if loadedRxCoverRevision != snap.nowPlaying.coverRevision {
                loadedRxCoverRevision = snap.nowPlaying.coverRevision
                if let rev = snap.nowPlaying.coverRevision,
                   let bytes = await backend.fetchReceiverCover(revision: rev),
                   let img = NSImage(data: bytes) {
                    rxCoverImage = img
                    rxPalette = DormCastCoverThemeExtractor.palette(from: img, colorScheme: currentColorScheme)
                } else {
                    rxCoverImage = nil
                    rxPalette = .classicAdapted(for: currentColorScheme)
                }
            }
        }

        if previousCount != connectedCount || previousRunning != isBroadcasting {
            onMenuBarStateChanged?()
        }
    }

    private func syncSpeakerVolume(from vol: SpeakerVolumeState?) {
        speakerVolume = vol
        guard let vol else { return }
        if Date().timeIntervalSince(lastVolumeInputAt) > 0.55 {
            volumePercent = Double(round(vol.level * 100))
            isMuted = vol.muted
        }
    }

    private func refreshQRCodeIfNeeded() {
        let target = displayedJoinURL
        guard !target.isEmpty else {
            if qrImage != nil {
                qrImage = nil
                lastQRSource = nil
            }
            return
        }
        guard target != lastQRSource else { return }
        lastQRSource = target
        qrImage = QrCodeGenerator.generateImage(from: target, size: 340)
    }

    private func isAudioPermissionError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("权限")
            || text.contains("permission")
            || text.contains("tcc")
            || text.contains("tap")
            || text.contains("capture")
    }

    private static func formatElapsed(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func formatTrackTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        return formatElapsed(seconds)
    }
}
