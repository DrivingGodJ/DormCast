import DormCastCore
import SwiftUI

public struct ReceiveView: View {
    @ObservedObject var vm: AppViewModel
    let palette: DormCastThemePalette
    let accent: Color

    public var body: some View {
        GeometryReader { geo in
            let useSingleColumn = geo.size.width < 720
            ScrollView {
                VStack(spacing: 16) {
                    if vm.receiveModeLocked {
                        modeLockedBanner
                    }

                    discoveryAndRoomsCard
                        .opacity(vm.receiveModeLocked ? 0.52 : 1.0)
                        .disabled(vm.receiveModeLocked)

                    activeReceiverSection(
                        useSingleColumn: useSingleColumn,
                        rightColumnWidth: min(340, max(280, geo.size.width * 0.38))
                    )
                    .opacity((vm.isReceiving && !vm.receiveModeLocked) ? 1.0 : 0.55)
                }
                .frame(maxWidth: .infinity)
                .padding(6)
            }
            .scrollIndicators(.automatic)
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
            .dormCastGlassButton()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .dormCastGlassCard(cornerRadius: 14, tint: .orange)
    }

    // MARK: - Discovery, Saved Rooms & Manual Join

    private var discoveryAndRoomsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("局域网广播", systemImage: "bonjour")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if vm.isScanningHosts {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    vm.refreshDiscovery()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .dormCastGlassButton()
            }

            if vm.discoveredHosts.isEmpty {
                Text(vm.isScanningHosts ? "正在扫描局域网广播主机…" : "未发现局域网广播，可刷新或在下方粘贴加入链接")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(vm.discoveredHosts) { host in
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundStyle(accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.friendlyName)
                                    .font(.system(size: 14, weight: .semibold))
                                Text("\(host.ipAddress):\(host.port) · \(host.hostName)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("加入") {
                                Task { await vm.connectToDiscoveredHost(host) }
                            }
                            .dormCastGlassProminentButton(tint: accent)
                        }
                        .padding(10)
                        .dormCastGlassCard(cornerRadius: 14, tone: .clear)
                    }
                }
            }

            if !vm.savedRooms.isEmpty {
                Divider().opacity(0.3)
                VStack(alignment: .leading, spacing: 8) {
                    Text("最近房间")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(vm.savedRooms) { room in
                                HStack(spacing: 8) {
                                    Button {
                                        Task { await vm.connectToRoom(room) }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(room.name)
                                                .font(.system(size: 12, weight: .semibold))
                                            Text("\(room.host):\(room.port)")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        vm.removeSavedRoom(room)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .dormCastInteractiveGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                TextField("输入主机地址或完整加入链接 (http://ip:8080/#join=...)", text: $vm.manualJoinInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await vm.connectFromManualInput() }
                    }

                Button("连接") {
                    Task { await vm.connectFromManualInput() }
                }
                .disabled(vm.manualJoinInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .dormCastGlassProminentButton(tint: accent)
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    // MARK: - Active Receiver Player, Remote Control & Sync Diagnostics

    private func activeReceiverSection(useSingleColumn: Bool, rightColumnWidth: CGFloat) -> some View {
        let snap = vm.receiverSnapshot
        let remoteActive = vm.isReceiving && snap.connected && snap.hostControl.enabled
        let coverSize: CGFloat = useSingleColumn ? 104 : 124

        return DormCastGlassContainer(spacing: 16) {
            Group {
                if useSingleColumn {
                    VStack(spacing: 16) {
                        receiverPlayerCard(snap: snap, coverSize: coverSize)
                        receiverDiagnosticsAndControlColumn(snap: snap, remoteActive: remoteActive)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        receiverPlayerCard(snap: snap, coverSize: coverSize)
                            .frame(maxWidth: .infinity)

                        receiverDiagnosticsAndControlColumn(snap: snap, remoteActive: remoteActive)
                            .frame(width: rightColumnWidth)
                    }
                }
            }
        }
    }

    private func receiverPlayerCard(snap: ReceiverSnapshot, coverSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(palette.accentSoft)
                        .frame(width: coverSize, height: coverSize)
                        .shadow(color: palette.coverGlow, radius: 16, x: 0, y: 6)

                    if let cover = vm.rxCoverImage {
                        Image(nsImage: cover)
                            .resizable()
                            .scaledToFill()
                            .frame(width: coverSize, height: coverSize)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        Text("◉")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(accent.opacity(0.85))
                    }
                }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(snap.state)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(snap.connected ? accent : .secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .dormCastGlassCard(cornerRadius: 999, tone: .clear, tint: snap.connected ? accent : nil)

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
                        .dormCastGlassProminentButton(tint: accent)

                        Button {
                            Task { await vm.disconnectReceiver() }
                        } label: {
                            Label("断开", systemImage: "xmark")
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(!vm.isReceiving)
                        .dormCastGlassButton(tint: .red)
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
                            Text("硬件延迟校准")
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
                                set: { vm.updateReceiverHardwareCorrection(Int($0.rounded())) }
                            ),
                            in: 0...1000,
                            step: 5
                        )
                        .tint(accent)
                    }
                    .disabled(!vm.isReceiving)
                }
                .padding(18)
                .frame(maxWidth: .infinity)
                .dormCastGlassCard(cornerRadius: 22)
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
                Label("同步诊断", systemImage: "waveform.path.ecg")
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
            .padding(18)
            .dormCastGlassCard(cornerRadius: 22)

            VStack(alignment: .leading, spacing: 12) {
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
                    .dormCastGlassButton()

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
                    .dormCastGlassButton(tint: accent)

                    Button {
                        Task { await vm.sendReceiverRemoteControl(.next) }
                    } label: {
                        Label("下一首", systemImage: "forward.fill")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!canNext)
                    .dormCastGlassButton()
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await vm.toggleReceiverRemoteMute() }
                    } label: {
                        Image(systemName: snap.hostControl.volume.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .disabled(!remoteActive)
                    .dormCastGlassButton()

                    Slider(
                        value: Binding(
                            get: { vm.rxRemoteVolumePercent },
                            set: { vm.setReceiverRemoteVolumePercent($0, dragging: true) }
                        ),
                        in: 0...100,
                        step: 1,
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
            .padding(18)
            .dormCastGlassCard(cornerRadius: 22)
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
        .padding(10)
        .dormCastGlassCard(cornerRadius: 12, tone: .clear)
    }
}
