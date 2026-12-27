import DormCastCore
import SwiftUI

public struct ReceiveView: View {
    @ObservedObject var vm: AppViewModel
    private let accent = Color.accentColor

    public var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if vm.receiveModeLocked {
                        modeLockedBanner
                    } else {
                        discoverySection
                        Divider()
                        if vm.isReceiving {
                            activeReceiverSection(
                                useSingleColumn: geo.size.width < 750,
                                rightColumnWidth: min(360, geo.size.width * 0.44)
                            )
                        } else {
                            ContentUnavailableView("未收听", systemImage: "hifispeaker.2",
                                                   description: Text("加入广播后可查看同步指标并控制播放。"))
                        }
                    }
                }
                .frame(maxWidth: 960, alignment: .leading)
                .padding(26)
                .frame(maxWidth: .infinity)
                .onChange(of: vm.receiveModeLocked) { _, locked in
                    if !locked { vm.startDiscoveryIfNeeded() }
                }
            }
        }
    }

    private var modeLockedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("广播中，接收已禁用")
                .font(.system(size: 13, weight: .medium))
            Spacer()
            Button("返回广播") {
                vm.selectTab(.broadcast)
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Live discovery and manual join

    private var discoverySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("发现广播", systemImage: "bonjour")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if vm.isScanningHosts {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if vm.discoveredHosts.isEmpty {
                Text("正在自动搜索局域网和 Tailnet 广播…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Text("发现 \(vm.discoveredHosts.count) 台广播主机").font(.system(size: 12)).foregroundStyle(.secondary)
                VStack(spacing: 8) {
                    ForEach(vm.discoveredHosts) { host in
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundStyle(accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.friendlyName)
                                    .font(.system(size: 14, weight: .semibold))
                                Text(verbatim: "\(LanInterface.isTailnetIPv4(host.ipAddress) ? "Tailnet" : "局域网") · \(host.ipAuthority)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("加入") {
                                Task { await vm.connectToDiscoveredHost(host) }
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 5)
                    }
                }
            }

            HStack(spacing: 10) {
                TextField("输入主机地址或链接", text: $vm.manualJoinInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await vm.connectFromManualInput() }
                    }

                Button("连接") {
                    Task { await vm.connectFromManualInput() }
                }
                .disabled(vm.manualJoinInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Active Receiver Player, Remote Control & Sync Diagnostics

    private func activeReceiverSection(useSingleColumn: Bool, rightColumnWidth: CGFloat) -> some View {
        let snap = vm.receiverSnapshot
        let remoteActive = vm.isReceiving && snap.connected && snap.hostControl.enabled
        let coverSize: CGFloat = useSingleColumn ? 104 : 140

        return Group {
            if useSingleColumn {
                VStack(spacing: 16) {
                    receiverPlayer(snap: snap, coverSize: coverSize)
                    receiverDiagnosticsAndControlColumn(snap: snap, remoteActive: remoteActive)
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    receiverPlayer(snap: snap, coverSize: coverSize)
                        .frame(maxWidth: .infinity)

                    receiverDiagnosticsAndControlColumn(snap: snap, remoteActive: remoteActive)
                        .frame(width: rightColumnWidth)
                }
            }
        }
    }

    private func receiverPlayer(snap: ReceiverSnapshot, coverSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                PlaybackArtwork(cover: vm.rxCoverImage, side: coverSize)
                VStack(alignment: .leading, spacing: 6) {
                    Text(snap.state)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(snap.connected ? accent : .secondary)

                    Text(snap.nowPlaying.title.isEmpty ? (vm.isReceiving ? snap.roomName : "未收听") : snap.nowPlaying.title)
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(2)

                    if !snap.nowPlaying.artist.isEmpty {
                        Text(snap.nowPlaying.artist)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !snap.nowPlaying.album.isEmpty {
                        Text(snap.nowPlaying.album)
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    vm.toggleReceiverPause()
                } label: {
                    Label(snap.paused ? "继续" : "暂停", systemImage: snap.paused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!vm.isReceiving)
                .buttonStyle(.bordered)

                Button {
                    Task { await vm.disconnectReceiver() }
                } label: {
                    Label("断开", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!vm.isReceiving)
                .buttonStyle(.bordered)
            }

            HStack {
                Text("输出设备")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(
                    "输出设备",
                    selection: Binding(
                        get: { vm.rxOutputDeviceId ?? vm.outputDevices.first?.id ?? "" },
                        set: { vm.selectReceiverOutputDevice($0) }
                    )
                ) {
                    if vm.outputDevices.isEmpty {
                        Text("系统默认输出").tag("")
                    } else {
                        ForEach(vm.outputDevices) { dev in
                            Text(dev.displayTitle).tag(dev.id)
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 230)
                .disabled(vm.receiveModeLocked)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("硬件校准 (ms)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Stepper(
                        "\(vm.rxHardwareCorrectionMs) ms",
                        value: Binding(
                            get: { vm.rxHardwareCorrectionMs },
                            set: { vm.updateReceiverHardwareCorrection($0) }
                        ),
                        in: 0...1000,
                        step: 5
                    )
                    .font(.system(size: 12, design: .monospaced))
                }
                Slider(
                    value: Binding(
                        get: { Double(vm.rxHardwareCorrectionMs) },
                        set: { vm.updateReceiverHardwareCorrection(Int(($0 / 5).rounded()) * 5) }
                    ),
                    in: 0...1000
                )
                .tint(accent)
            }
            .disabled(!vm.isReceiving)
        }
        .frame(maxWidth: .infinity)
    }

    private func receiverDiagnosticsAndControlColumn(snap: ReceiverSnapshot, remoteActive: Bool) -> some View {
        let np = snap.nowPlaying
        let hasPosition = vm.isReceiving && snap.connected && np.positionAvailable && np.durationSeconds > 0
        let canSeek = remoteActive && np.positionAvailable && np.canSeek && np.durationSeconds > 0
        let canPrevious = remoteActive && (!np.hasSession || np.canPrevious)
        let canNext = remoteActive && (!np.hasSession || np.canNext)
        let canPlayPause = remoteActive && (!np.hasSession || np.canPlay || np.canPause)
        let sliderMax = hasPosition ? max(1.0, np.durationSeconds) : 1.0
        let sliderValue = hasPosition ? min(max(0, vm.rxPositionSeconds), sliderMax) : 0

        return VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Label("同步指标", systemImage: "waveform.path.ecg")
                    .font(.system(size: 15, weight: .semibold))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    rxMetric(title: "延迟目标", value: vm.isReceiving && snap.syncEnabled ? "\(Int(snap.targetMs.rounded())) ms" : "—")
                    rxMetric(title: "校时 RTT", value: snap.clockRttMs.map { String(format: "%.1f ms", $0) } ?? "—")
                    rxMetric(title: "输出缓冲", value: snap.outputLatencyMs > 0 ? String(format: "%.1f ms", snap.outputLatencyMs) : "—")
                    rxMetric(title: "对齐偏差", value: snap.alignmentErrorMs.map { String(format: "%+.1f ms", $0) } ?? "—")
                }

                Text("状态：\(snap.detail) · 参考源：\(snap.referenceDevice)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            VStack(alignment: .leading, spacing: 12) {
                Divider()
                Label("主机控制", systemImage: "music.note.house")
                    .font(.system(size: 15, weight: .semibold))

                VStack(spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { sliderValue },
                            set: { vm.updateReceiverSeekPreview($0, dragging: true) }
                        ),
                        in: 0...sliderMax,
                        onEditingChanged: { editing in
                            if !editing {
                                vm.updateReceiverSeekPreview(vm.rxPositionSeconds, dragging: false)
                            }
                        }
                    )
                    .tint(accent)
                    .disabled(!canSeek)

                    HStack {
                        Text(hasPosition ? AppViewModel.formatTrackTime(sliderValue) : "--:--")
                        Spacer()
                        Text(hasPosition ? AppViewModel.formatTrackTime(np.durationSeconds) : "--:--")
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                }
                .opacity(canSeek ? 1.0 : 0.45)

                HStack(spacing: 8) {
                    Button {
                        Task { await vm.sendReceiverRemoteControl(.previous) }
                    } label: {
                        Label("上一首", systemImage: "backward.fill")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!canPrevious)
                    .buttonStyle(.bordered)

                    Button {
                        Task {
                            let action: HostControlAction = np.hasSession
                                ? (np.playing ? .pause : .play)
                                : .toggle
                            await vm.sendReceiverRemoteControl(action)
                        }
                    } label: {
                        Label(
                            np.hasSession ? (np.playing ? "暂停主机" : "播放主机") : "播放 / 暂停",
                            systemImage: np.hasSession ? (np.playing ? "pause.fill" : "play.fill") : "playpause.fill"
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(!canPlayPause)
                    .buttonStyle(.bordered)

                    Button {
                        Task { await vm.sendReceiverRemoteControl(.next) }
                    } label: {
                        Label("下一首", systemImage: "forward.fill")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!canNext)
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await vm.toggleReceiverRemoteMute() }
                    } label: {
                        Image(systemName: snap.hostControl.volume.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .disabled(!remoteActive)
                    .buttonStyle(.bordered)

                    Slider(
                        value: Binding(
                            get: { vm.rxRemoteVolumePercent },
                            set: { vm.setReceiverRemoteVolumePercent($0, dragging: true) }
                        ),
                        in: 0...100,
                        onEditingChanged: { editing in
                            if !editing {
                                vm.setReceiverRemoteVolumePercent(vm.rxRemoteVolumePercent, dragging: false)
                            }
                        }
                    )
                    .tint(accent)
                    .disabled(!remoteActive)

                    Text(remoteActive ? (snap.hostControl.volume.muted ? "静音" : "\(Int(vm.rxRemoteVolumePercent.rounded()))%") : "—")
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                }

                if !vm.rxRemoteFeedback.isEmpty {
                    Text(vm.rxRemoteFeedback)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func rxMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
