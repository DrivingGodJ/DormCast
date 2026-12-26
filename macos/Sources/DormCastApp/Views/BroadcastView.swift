import DormCastCore
import SwiftUI

public struct BroadcastView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var vm: AppViewModel
    let palette: DormCastThemePalette
    let accent: Color

    @Namespace private var joinModeNamespace

    public var body: some View {
        GeometryReader { geo in
            let useSingleColumn = geo.size.width < 740
            let compactCards = geo.size.width < 880
            let coverSize: CGFloat = compactCards ? 96 : 124

            ScrollView {
                VStack(spacing: 16) {
                    if vm.broadcastModeLocked {
                        modeLockedBanner
                    }

                    if !vm.conflictingAudioMixers.isEmpty && (vm.selectedCaptureDevice?.isProcessTap ?? true) {
                        conflictingMixerBanner
                    }

                    DormCastGlassContainer(spacing: 16) {
                        if useSingleColumn {
                            VStack(spacing: 16) {
                                heroBroadcastCard
                                nowPlayingCard(coverSize: coverSize)
                                volumeAndRouteCard
                                joinAndQRCard
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(spacing: 16) {
                                    heroBroadcastCard
                                    nowPlayingCard(coverSize: coverSize)
                                    volumeAndRouteCard
                                }
                                .frame(maxWidth: .infinity)

                                joinAndQRCard
                                    .frame(width: min(340, max(280, geo.size.width * 0.34)))
                            }
                        }
                    }

                    listenersAndDiagnosticsCard
                }
                .frame(maxWidth: .infinity)
                .padding(6)
                .opacity(vm.broadcastModeLocked ? 0.52 : 1.0)
                .disabled(vm.broadcastModeLocked)
            }
            .scrollIndicators(.automatic)
        }
    }

    // MARK: - Banners

    private var modeLockedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("接收中，广播已禁用")
                .font(.system(size: 13, weight: .medium))
            Spacer()
            Button("前往收听") {
                vm.selectTab(.receive)
            }
            .dormCastGlassButton()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .dormCastGlassCard(cornerRadius: 14, tint: .orange)
    }

    private var conflictingMixerBanner: some View {
        let names = vm.conflictingAudioMixers.joined(separator: "、")
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "speaker.wave.2.bubble.left.fill")
                .foregroundStyle(.orange)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("检测到冲突混音软件（\(names)），已禁止开始广播")
                    .font(.system(size: 13, weight: .semibold))
                Text("免驱动系统音频采集无法与 \(names) 同时运行，请先完全退出 \(names) 后点击「刷新检测」即可开始广播。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("刷新检测") {
                Task { await vm.refreshEnvironment() }
            }
            .dormCastGlassButton()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .dormCastGlassCard(cornerRadius: 14, tint: .orange)
    }

    // MARK: - 1. Hero Broadcast Card

    private var heroBroadcastCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(vm.isBroadcasting ? accent : Color.secondary.opacity(0.5))
                        .frame(width: 9, height: 9)
                    Text(vm.isBroadcasting ? "● 正在广播" : "未广播")
                        .font(.system(size: 14, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .dormCastGlassCard(cornerRadius: 999, tone: .clear, tint: vm.isBroadcasting ? accent : nil)

                if vm.isBroadcasting {
                    Label(vm.elapsedText, systemImage: "clock")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .dormCastGlassCard(cornerRadius: 999, tone: .clear)
                }

                Spacer()

                Text(vm.selectedInterface?.address ?? "检测网络…")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                metricPill(title: "收听设备", value: "\(vm.connectedCount) 台", icon: "headphones")
                metricPill(
                    title: "延迟目标",
                    value: vm.isBroadcasting ? (vm.connectedCount == 0 ? "无延迟（0 设备）" : "\(Int(vm.syncState.targetMs.rounded())) ms") : "—",
                    icon: "metronome"
                )
                metricPill(
                    title: "本机发声",
                    value: vm.options.hostPlayback ? "同步发声" : "仅广播 (静音)",
                    icon: vm.options.hostPlayback ? "speaker.wave.2" : "speaker.slash"
                )
            }

            HStack(spacing: 10) {
                Image(systemName: vm.hasAudioCaptureReady ? "waveform" : "exclamationmark.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(vm.hasAudioCaptureReady ? accent : .orange)
                Text(vm.captureStatusSummary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("权限指引") {
                    vm.showPermissionGuide = true
                }
                .font(.system(size: 11, weight: .medium))
                .dormCastGlassButton()
            }

            Button {
                Task { await vm.toggleBroadcast() }
            } label: {
                HStack(spacing: 8) {
                    if vm.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: vm.isBroadcasting ? "stop.fill" : "dot.radiowaves.left.and.right")
                    }
                    Text(vm.startButtonTitle)
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .disabled(!vm.canPressStartStop)
            .dormCastGlassProminentButton(tint: vm.isBroadcasting ? .red : accent)
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22, tint: vm.isBroadcasting ? accent : nil)
    }

    private func metricPill(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .dormCastGlassCard(cornerRadius: 14, tone: .clear)
    }

    // MARK: - 2. Now Playing & Cover Card

    private func nowPlayingCard(coverSize: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.accentSoft)
                    .frame(width: coverSize, height: coverSize)
                    .shadow(color: palette.coverGlow, radius: 18, x: 0, y: 8)

                if let cover = vm.coverImage {
                    Image(nsImage: cover)
                        .resizable()
                        .scaledToFill()
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    Text("◉")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(accent.opacity(0.85))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(!vm.nowPlaying.title.isEmpty ? vm.nowPlaying.title : (!vm.nowPlaying.source.isEmpty ? prettySourceName(vm.nowPlaying.source) : "等待播放"))
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(2)

                    Spacer(minLength: 0)

                    if !vm.nowPlaying.source.isEmpty {
                        Text(prettySourceName(vm.nowPlaying.source))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .dormCastGlassCard(cornerRadius: 999, tone: .clear)
                    }
                }

                if !vm.nowPlaying.artist.isEmpty {
                    Text(vm.nowPlaying.artist)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !vm.nowPlaying.hasSession && !vm.nowPlaying.source.isEmpty {
                    Text("无法读取曲目与播放状态 · 点击直接切换播放/暂停")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !vm.nowPlaying.album.isEmpty {
                    Text(vm.nowPlaying.album)
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if vm.nowPlaying.positionAvailable && vm.nowPlaying.durationSeconds > 0 {
                    hostTrackProgressRow
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        mediaControlButtons
                        Spacer(minLength: 8)
                        peakMeterBar
                            .frame(width: 110)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        mediaControlButtons
                        peakMeterBar
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    private var hostTrackProgressRow: some View {
        let duration = max(1.0, vm.nowPlaying.durationSeconds)
        let position = min(max(0, vm.hostPositionSeconds), duration)
        let fraction = min(1.0, max(0.0, position / duration))
        return HStack(spacing: 8) {
            Text(AppViewModel.formatTrackTime(position))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(accent)
                        .frame(width: max(4, proxy.size.width * fraction))
                }
            }
            .frame(height: 5)

            Text(AppViewModel.formatTrackTime(duration))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.top, 2)
    }

    private var mediaControlButtons: some View {
        DormCastGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Task { await vm.sendHostMediaAction(.previous) }
                } label: {
                    Image(systemName: "backward.fill")
                        .frame(width: 28, height: 24)
                }
                .dormCastGlassButton()

                Button {
                    Task {
                        let action: HostControlAction = vm.nowPlaying.hasSession
                            ? (vm.nowPlaying.playing ? .pause : .play)
                            : .toggle
                        await vm.sendHostMediaAction(action)
                    }
                } label: {
                    Image(systemName: vm.nowPlaying.hasSession ? (vm.nowPlaying.playing ? "pause.fill" : "play.fill") : "playpause.fill")
                        .frame(width: 34, height: 24)
                }
                .help(vm.nowPlaying.hasSession ? (vm.nowPlaying.playing ? "暂停" : "播放") : "播放 / 暂停切换")
                .dormCastGlassButton(tint: accent)

                Button {
                    Task { await vm.sendHostMediaAction(.next) }
                } label: {
                    Image(systemName: "forward.fill")
                        .frame(width: 28, height: 24)
                }
                .dormCastGlassButton()
            }
        }
    }

    private var peakMeterBar: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(vm.isBroadcasting ? "电平 \(Int((min(1, max(0, vm.peakLevel)) * 100).rounded()))%" : "实时电平")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            GeometryReader { proxy in
                let clamped = min(1.0, max(0.0, vm.peakLevel))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(accent)
                        .frame(width: max(4, proxy.size.width * clamped))
                        .animation(.linear(duration: 0.12), value: clamped)
                }
            }
            .frame(height: 6)
        }
    }

    // MARK: - 3. Volume & Route Card

    private var volumeAndRouteCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("音量与音频路由", systemImage: "speaker.wave.3.fill")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if let speaker = vm.speakerVolume {
                    Text(speaker.isSoftwareControlled ? "软件音量" : "系统音量")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .dormCastGlassCard(cornerRadius: 999, tone: .clear)
                }
                Text(vm.speakerVolume == nil ? "—" : (vm.isMuted ? "静音" : "\(Int(vm.volumePercent.rounded()))%"))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(vm.isMuted ? Color.orange : accent)
            }

            HStack(spacing: 12) {
                Button {
                    vm.toggleLocalMute()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: vm.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        Text(vm.isMuted ? "已静音" : "静音")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .dormCastInteractiveGlass(in: Capsule(), tint: vm.isMuted ? .orange : nil)
                .disabled(vm.speakerVolume == nil)

                Slider(
                    value: Binding(
                        get: { vm.volumePercent },
                        set: { vm.setLocalVolumePercent($0) }
                    ),
                    in: 0...100,
                    step: 1
                )
                .tint(accent)
                .disabled(vm.speakerVolume == nil)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    outputDevicePickerRow
                    Spacer(minLength: 8)
                    playbackModeLabel
                }

                VStack(alignment: .leading, spacing: 8) {
                    outputDevicePickerRow
                    playbackModeLabel
                }
            }

            if vm.options.hostPlayback {
                Divider().opacity(0.25)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("本机同步微调")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)

                        Spacer()

                        HStack(spacing: 6) {
                            Button("-10 ms") {
                                vm.updateHostHardwareCorrection(vm.options.hostHardwareCorrectionMs - 10)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .dormCastGlassButton()

                            Button("归零") {
                                vm.updateHostHardwareCorrection(0)
                            }
                            .font(.system(size: 11))
                            .dormCastGlassButton()
                            .disabled(vm.options.hostHardwareCorrectionMs == 0)

                            Button("+10 ms") {
                                vm.updateHostHardwareCorrection(vm.options.hostHardwareCorrectionMs + 10)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .dormCastGlassButton()
                        }

                        Text("\(vm.options.hostHardwareCorrectionMs > 0 ? "+" : "")\(vm.options.hostHardwareCorrectionMs) ms")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(accent)
                            .frame(minWidth: 56, alignment: .trailing)
                    }

                    Slider(
                        value: Binding(
                            get: { Double(min(200, max(-200, vm.options.hostHardwareCorrectionMs))) },
                            set: { vm.updateHostHardwareCorrection(Int($0.rounded())) }
                        ),
                        in: -200...200,
                        step: 5
                    )
                    .tint(accent)

                    Text("Mac 偏快调负值，偏慢调正值（广播中实时生效）")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    private var outputDevicePickerRow: some View {
        HStack(spacing: 6) {
            Text("输出设备")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Picker(
                "输出设备",
                selection: Binding(
                    get: { vm.options.outputDeviceId ?? vm.outputDevices.first?.id ?? "" },
                    set: { vm.selectOutputDevice($0) }
                )
            ) {
                if vm.outputDevices.isEmpty {
                    Text("输出设备未连接").tag("")
                } else {
                    ForEach(vm.outputDevices) { dev in
                        Text(dev.displayTitle).tag(dev.id)
                    }
                }
            }
            .labelsHidden()
            .frame(maxWidth: 220, alignment: .leading)
            .disabled(!vm.canEditBroadcastConfig || vm.outputDevices.isEmpty)
        }
    }

    private var playbackModeLabel: some View {
        Label(
            vm.options.hostPlayback ? "主机同步播放已开启" : "仅向接收端广播（本机不出声）",
            systemImage: vm.options.hostPlayback ? "checkmark.circle.fill" : "arrow.up.right.circle"
        )
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(vm.options.hostPlayback ? accent : .secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    // MARK: - 4. Dual Join Entry & QR Card

    private var joinAndQRCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("扫码加入")
                .font(.system(size: 16, weight: .semibold))
            joinModeSegmentedPicker

            HStack {
                Spacer()
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.white)
                        .frame(width: 178, height: 178)
                        .shadow(color: .black.opacity(0.14), radius: 12, x: 0, y: 6)

                    if let qr = vm.qrImage {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 158, height: 158)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "qrcode")
                                .font(.system(size: 40, weight: .light))
                                .foregroundStyle(Color.gray.opacity(0.45))
                            Text("开始广播后生成")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.gray)
                        }
                    }
                }
                Spacer()
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                Text(vm.displayedJoinURL.isEmpty ? "开始广播后显示加入链接" : vm.displayedJoinURL)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(vm.displayedJoinURL.isEmpty ? .tertiary : .primary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .padding(10)
                    .dormCastGlassCard(cornerRadius: 12, tone: .clear)

                HStack(spacing: 6) {
                    Image(systemName: vm.fixedAddressAvailable ? "bonjour" : "network")
                        .font(.system(size: 11))
                        .foregroundStyle(vm.fixedAddressAvailable ? accent : .secondary)
                    Text(vm.showingTailnet ? "请用客户端扫码或粘贴完整链接" : (vm.isBroadcasting ? vm.addressStatus : "支持 .local 固定地址与 IPv4 双模式"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 10) {
                Button {
                    vm.copyJoinURL()
                } label: {
                    Label(vm.didCopyLink ? "已复制" : "复制链接", systemImage: vm.didCopyLink ? "checkmark" : "doc.on.doc")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                }
                .disabled(!vm.isBroadcasting || vm.displayedJoinURL.isEmpty)
                .dormCastGlassButton(tint: vm.didCopyLink ? accent : nil)

                Button {
                    vm.openJoinURLInBrowser()
                } label: {
                    Label("浏览器打开", systemImage: "safari")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                }
                .disabled(!vm.isBroadcasting || vm.showingTailnet || vm.displayedJoinURL.isEmpty)
                .dormCastGlassButton()
            }

            Divider().opacity(0.35)

            HStack(spacing: 12) {
                Link("安卓 APK", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/latest")!)
                Spacer()
                Link("Windows EXE", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/latest")!)
                Spacer()
                Link("全部版本", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/latest")!)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(accent)
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    private var joinModeSegmentedPicker: some View {
        DormCastGlassContainer(spacing: 4) {
            HStack(spacing: 4) {
                joinModePill(title: "固定地址", selected: !vm.showingTailnet && !vm.useIPv4Join && vm.fixedAddressAvailable,
                             enabled: vm.isBroadcasting && vm.fixedAddressAvailable) { vm.setJoinMode(useIPv4: false) }
                joinModePill(title: "IPv4", selected: !vm.showingTailnet && vm.useIPv4Join,
                             enabled: vm.isBroadcasting) { vm.setJoinMode(useIPv4: true) }
                if vm.tailnetJoinURL != nil {
                    joinModePill(title: "Tailnet", selected: vm.showingTailnet,
                                 enabled: vm.isBroadcasting) { vm.showTailnetLink() }
                }
            }
            .padding(4)
            .dormCastGlassCard(cornerRadius: 999, tone: .clear)
        }
    }

    private func joinModePill(title: String, selected active: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        let selected = enabled && active
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                action()
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .foregroundStyle(selected ? palette.inkColor(for: colorScheme) : (enabled ? .primary : .secondary))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .background {
            if selected {
                Capsule()
                    .fill(accent)
                    .dormCastGlassID("joinModeActive", in: joinModeNamespace)
                    .dormCastGlassTransitionMatched()
            }
        }
    }

    // MARK: - 5. Expandable Listeners & Sync Diagnostics Card

    private var listenersAndDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        vm.isDiagnosticsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: vm.isDiagnosticsExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("收听设备与同步诊断")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .buttonStyle(.plain)

                Text("目标 \(Int(vm.syncState.playoutTargetMs.rounded())) ms · 主机补偿 \(vm.options.hostHardwareCorrectionMs) ms · 参考：\(vm.syncState.referenceDevice)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                Button {
                    Task { await vm.exportDiagnostics() }
                } label: {
                    Label("导出诊断", systemImage: "square.and.arrow.up")
                }
                .dormCastGlassButton()
            }

            if vm.isDiagnosticsExpanded {
                if vm.clientDetailRows.isEmpty {
                    Text(vm.isBroadcasting ? "当前暂无已连接的接收设备。" : "开始广播后将在此展示每台设备的延迟、抖动与漂移补偿详情。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    VStack(spacing: 12) {
                        ForEach(Array(zip(vm.clients, vm.clientDetailRows)), id: \.1.id) { client, row in
                            clientDiagnosticCard(client: client, row: row)
                        }
                    }
                }
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    private func clientDiagnosticCard(client: ClientSnapshot, row: ClientDetailRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(row.title)
                    .font(.system(size: 14, weight: .semibold))
                if client.localPreview {
                    badge("本机预览", color: accent)
                }
                if client.background {
                    badge("后台", color: .orange)
                }
                Spacer()
                Text(row.freshness)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], alignment: .leading, spacing: 10) {
                ForEach(Array(zip(ClientDetailRow.labels, row.values)), id: \.0) { label, value in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(value)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(14)
        .dormCastGlassCard(cornerRadius: 14, tone: .clear)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
    }

    private func prettySourceName(_ raw: String) -> String {
        switch raw {
        case "com.apple.Music": return "Apple Music"
        case "com.spotify.client": return "Spotify"
        case "com.netease.163music": return "网易云音乐"
        case "com.tencent.QQMusic": return "QQ 音乐"
        default: return raw
        }
    }
}
