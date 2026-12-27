import DormCastCore
import SwiftUI

public struct BroadcastView: View {
    @ObservedObject var vm: AppViewModel
    private let accent = Color.accentColor
    @State private var advanced = false

    public var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if vm.broadcastModeLocked {
                        ContentUnavailableView {
                            Label("正在接收广播", systemImage: "hifispeaker.2")
                        } description: {
                            Text("断开接收后即可开始广播。")
                        } actions: {
                            Button("返回接收") { vm.selectTab(.receive) }
                        }
                    } else {
                        if vm.hasConflictingAudioMixers {
                            Label("请先退出 \(vm.conflictingAudioMixers.joined(separator: "、"))，再刷新设备。",
                                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        if geo.size.width >= 735 {
                            HStack(alignment: .top, spacing: 24) {
                                player
                                Divider()
                                sharing.frame(width: min(320, geo.size.width * 0.35))
                            }
                        } else {
                            player
                            Divider()
                            sharing
                        }
                        Divider()
                        BroadcastSettings(vm: vm)
                        Divider()
                        DisclosureGroup("高级选项", isExpanded: $advanced) {
                            VStack(alignment: .leading, spacing: 18) {
                                AdvancedBroadcastSettings(vm: vm)
                                Divider()
                                listenersAndDiagnosticsCard
                            }
                            .padding(.top, 12)
                        }
                    }
                }
                .frame(maxWidth: 960, alignment: .leading)
                .padding(.horizontal, 26)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var player: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 18) {
                PlaybackArtwork(cover: vm.coverImage, side: 124)
                VStack(alignment: .leading, spacing: 5) {
                    Text(vm.nowPlaying.title.isEmpty
                         ? (vm.nowPlaying.source.isEmpty ? "等待播放" : prettySourceName(vm.nowPlaying.source))
                         : vm.nowPlaying.title)
                        .font(.title2.bold()).lineLimit(2)
                    if !vm.nowPlaying.artist.isEmpty { Text(vm.nowPlaying.artist).lineLimit(1) }
                    if !vm.nowPlaying.album.isEmpty { Text(vm.nowPlaying.album).foregroundStyle(.secondary).lineLimit(1) }
                    if !vm.nowPlaying.hasSession {
                        Text("播放音乐后显示曲目信息").font(.callout).foregroundStyle(.secondary)
                    }
                    transport.padding(.top, 8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if vm.nowPlaying.positionAvailable && vm.nowPlaying.durationSeconds > 0 {
                HStack {
                    Text(AppViewModel.formatTrackTime(vm.hostPositionSeconds))
                    ProgressView(value: min(1, max(0, vm.hostPositionSeconds / vm.nowPlaying.durationSeconds)))
                    Text(AppViewModel.formatTrackTime(vm.nowPlaying.durationSeconds))
                }
                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button { vm.toggleLocalMute() } label: {
                        Label(vm.isMuted ? "取消静音" : "静音", systemImage: vm.isMuted ? "speaker.slash.fill" : "speaker.wave.1.fill")
                    }.buttonStyle(.borderless).labelStyle(.iconOnly)
                    Slider(value: Binding(get: { vm.volumePercent }, set: vm.setLocalVolumePercent), in: 0...100)
                        .accessibilityLabel("音量")
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    Text(vm.speakerVolume == nil ? "—" : vm.isMuted ? "静音" : "\(Int(vm.volumePercent.rounded()))%")
                        .monospacedDigit().frame(width: 42, alignment: .trailing)
                }
                .disabled(vm.speakerVolume == nil)
                Text(vm.options.hostPlayback ? (vm.selectedOutputDevice?.displayTitle ?? "输出设备未连接") : "本机发声已关闭")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Divider()
            HStack {
                Label(vm.isBroadcasting ? "正在广播" : "未广播", systemImage: "dot.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                Text(vm.selectedInterface?.address ?? "检测网络…")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("收听设备").foregroundStyle(.secondary)
                    Text("\(vm.connectedCount) 台").font(.title2).monospacedDigit()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("延迟目标").foregroundStyle(.secondary)
                    Text(vm.isBroadcasting && vm.connectedCount > 0 ? "\(Int(vm.syncState.targetMs.rounded())) ms" : "—")
                        .font(.title2).monospacedDigit()
                }
                if vm.isBroadcasting {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("电平").foregroundStyle(.secondary)
                        ProgressView(value: min(1, max(0, vm.peakLevel)))
                    }
                }
            }
            if !vm.hasAudioCaptureReady {
                Button("配置系统音频权限…") { vm.showPermissionGuide = true }
            }
            Button {
                Task { await vm.toggleBroadcast() }
            } label: {
                Label(vm.startButtonTitle, systemImage: vm.isBroadcasting ? "stop.fill" : "dot.radiowaves.left.and.right")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!vm.canPressStartStop)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var transport: some View {
        HStack(spacing: 20) {
            Button { Task { await vm.sendHostMediaAction(.previous) } } label: {
                Label("上一首", systemImage: "backward.fill")
            }
            Button {
                Task {
                    let action: HostControlAction = vm.nowPlaying.hasSession ? (vm.nowPlaying.playing ? .pause : .play) : .toggle
                    await vm.sendHostMediaAction(action)
                }
            } label: {
                Label("播放或暂停", systemImage: vm.nowPlaying.hasSession && vm.nowPlaying.playing ? "pause.fill" : "play.fill")
                    .font(.title2)
            }
            Button { Task { await vm.sendHostMediaAction(.next) } } label: {
                Label("下一首", systemImage: "forward.fill")
            }
        }
        .font(.title3)
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
    }

    private enum JoinMode { case fixed, ipv4, tailnet }
    private var joinMode: Binding<JoinMode> {
        Binding(get: {
            vm.showingTailnet ? .tailnet : (vm.useIPv4Join || (vm.isBroadcasting && !vm.fixedAddressAvailable) ? .ipv4 : .fixed)
        }, set: { mode in
            switch mode {
            case .fixed: vm.setJoinMode(useIPv4: false)
            case .ipv4: vm.setJoinMode(useIPv4: true)
            case .tailnet: vm.showTailnetLink()
            }
        })
    }

    private var sharing: some View {
        VStack(spacing: 14) {
            Text("扫码加入").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            Picker("接入方式", selection: joinMode) {
                Text("固定地址").tag(JoinMode.fixed).disabled(!vm.fixedAddressAvailable)
                Text("IPv4").tag(JoinMode.ipv4)
                Text("Tailnet").tag(JoinMode.tailnet).disabled(vm.tailnetJoinURL == nil)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!vm.isBroadcasting)

            if let qr = vm.qrImage {
                Image(nsImage: qr).interpolation(.none).resizable().scaledToFit()
                    .frame(width: 164, height: 164)
                    .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("加入广播二维码")
                Text(vm.displayedJoinURL).font(.caption.monospaced()).lineLimit(4).textSelection(.enabled)
                Text(vm.showingTailnet ? "通过 Tailscale 连接" : vm.addressStatus)
                    .foregroundStyle(.secondary).font(.caption)
            } else {
                ContentUnavailableView {
                    Label("等待广播", systemImage: "qrcode")
                } description: {
                    Text("开始广播后，手机可扫码收听。")
                }
                .frame(minHeight: 185)
            }
            HStack {
                Button { vm.copyJoinURL() } label: {
                    Label(vm.didCopyLink ? "已复制" : "复制链接", systemImage: vm.didCopyLink ? "checkmark" : "doc.on.doc")
                }
                Button { vm.openJoinURLInBrowser() } label: {
                    Label("浏览器打开", systemImage: "safari")
                }
            }
            .disabled(vm.displayedJoinURL.isEmpty)
            Menu("下载客户端") {
                Link("安卓 APK", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-Receiver-0.9.5.apk")!)
                Link("Windows 安装包", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/download/v0.9.5/DormCast-0.9.5-Setup-x64.exe")!)
                Link("全部版本", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/latest")!)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var listenersAndDiagnosticsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("设备与同步详情").font(.system(size: 15, weight: .semibold))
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
            }

            Group {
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
        .padding(.vertical, 10)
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
