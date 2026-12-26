import AppKit
import DormCastCore
import SwiftUI

public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel
    let palette: DormCastThemePalette
    let accent: Color

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                audioAndBroadcastSettingsCard
                networkSettingsCard
                updatesAndAboutCard
            }
            .frame(maxWidth: .infinity)
            .padding(6)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - Audio & Host Broadcast Settings

    private var audioAndBroadcastSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("广播与音频设置", systemImage: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if !vm.canEditBroadcastConfig {
                    Text("停止广播或接收后可修改")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("广播名称")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, alignment: .leading)
                    TextField(
                        "宿舍之音",
                        text: Binding(
                            get: { vm.options.name },
                            set: { vm.updateBroadcastName($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(!vm.canEditBroadcastConfig)
                }

                GridRow {
                    Text("采集模式 / 设备")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, alignment: .leading)
                    Picker(
                        "采集设备",
                        selection: Binding(
                            get: { vm.options.captureDeviceId ?? vm.captureDevices.first?.id ?? "" },
                            set: { vm.selectCaptureDevice($0) }
                        )
                    ) {
                        if vm.captureDevices.isEmpty {
                            Text("未检测到采集设备").tag("")
                        } else {
                            ForEach(vm.captureDevices) { dev in
                                Text(dev.displayTitle).tag(dev.id)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(!vm.canEditBroadcastConfig || vm.captureDevices.isEmpty)
                }

                GridRow {
                    Text("本机输出设备")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, alignment: .leading)
                    Picker(
                        "输出设备",
                        selection: Binding(
                            get: { vm.options.outputDeviceId ?? vm.outputDevices.first?.id ?? "" },
                            set: { vm.selectOutputDevice($0) }
                        )
                    ) {
                        if vm.outputDevices.isEmpty {
                            Text("未检测到输出设备").tag("")
                        } else {
                            ForEach(vm.outputDevices) { dev in
                                Text(dev.displayTitle).tag(dev.id)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(!vm.canEditBroadcastConfig || !vm.options.hostPlayback || vm.outputDevices.isEmpty)
                }
            }

            Divider().opacity(0.3)

            VStack(alignment: .leading, spacing: 3) {
                Toggle(
                    "电脑本机同步发声 (hostPlayback)",
                    isOn: Binding(
                        get: { vm.options.hostPlayback },
                        set: { vm.updateHostPlayback($0) }
                    )
                )
                .disabled(!vm.canEditBroadcastConfig)
                Text("关闭后 Mac 本机不出声，仅向局域网接收端广播。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("主机硬件延迟校正 (-500 至 +1000 ms)")
                        .font(.system(size: 13))
                    Spacer()
                    Stepper(
                        "\(vm.options.hostHardwareCorrectionMs) ms",
                        value: Binding(
                            get: { vm.options.hostHardwareCorrectionMs },
                            set: { vm.updateHostHardwareCorrection($0) }
                        ),
                        in: -500...1000,
                        step: 10
                    )
                    .font(.system(size: 12, design: .monospaced))
                }
                Text("觉得 Mac 比手机快可调负值（延后 Mac）；使用蓝牙等高延迟设备可调正值（广播中实时生效）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!vm.options.hostPlayback)

            Toggle(
                "允许网页与接收端远程控制播放与音量",
                isOn: Binding(
                    get: { vm.options.remoteControlEnabled },
                    set: { vm.updateRemoteControlEnabled($0) }
                )
            )
            .disabled(!vm.canEditBroadcastConfig)

            HStack {
                Text("权限状态与系统音频指引")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("打开系统权限指引") {
                    vm.showPermissionGuide = true
                }
                .dormCastGlassButton()
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    // MARK: - Network Settings

    private var networkSettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("局域网与端口", systemImage: "network")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button {
                    Task { await vm.refreshEnvironment() }
                } label: {
                    Label("刷新网卡与设备", systemImage: "arrow.clockwise")
                }
                .disabled(!vm.canEditBroadcastConfig)
                .dormCastGlassButton()
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("局域网卡")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, alignment: .leading)
                    Picker(
                        "局域网卡",
                        selection: Binding(
                            get: { vm.selectedInterfaceId ?? vm.lanInterfaces.first?.id ?? "" },
                            set: { vm.selectInterface($0) }
                        )
                    ) {
                        if vm.lanInterfaces.isEmpty {
                            Text("未检测到私有 IPv4 局域网接口").tag("")
                        } else {
                            ForEach(vm.lanInterfaces) { nic in
                                Text(nic.displayTitle).tag(nic.id)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(!vm.canEditBroadcastConfig || vm.lanInterfaces.isEmpty)
                }

                GridRow {
                    Text("服务端口")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 112, alignment: .leading)
                    HStack(spacing: 10) {
                        TextField(
                            "8080",
                            value: Binding(
                                get: { vm.options.port },
                                set: { vm.updateBroadcastPort($0) }
                            ),
                            format: .number.grouping(.never)
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .disabled(!vm.canEditBroadcastConfig)

                        Text("范围 1024–65535（默认 8080）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Toggle("启用 Tailnet 跨网接收", isOn: Binding(
                get: { vm.options.tailnetEnabled == true },
                set: { vm.updateTailnet($0) }
            ))
            .disabled(!vm.canEditBroadcastConfig || (vm.tailnetAddress == nil && vm.options.tailnetEnabled != true))
            Text(vm.tailnetAddress.map { "Tailscale · \($0)  仅限客户端，请只向可信设备分享完整链接。" }
                 ?? "连接 Tailscale 后刷新网卡。关闭此项可仅使用局域网。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }

    // MARK: - Updates & About

    private var updatesAndAboutCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("宿舍之音 · DormCast")
                        .font(.system(size: 16, weight: .semibold))
                    Text("版本 v\(vm.appVersion) · 原生 SwiftUI Liquid Glass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 12) {
                    Link("GitHub 仓库", destination: URL(string: "https://github.com/DrivingGodJ/DormCast")!)
                    Link("全部发行版", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases/latest")!)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(accent)
            }

            Divider().opacity(0.3)

            Toggle("启动时静默检查 GitHub 更新", isOn: $vm.silentUpdateCheckEnabled)

            HStack(spacing: 12) {
                Text(vm.updateStatus.summaryText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await vm.checkForUpdates(userInitiated: true) }
                } label: {
                    if case .checking = vm.updateStatus {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("检查更新")
                    }
                }
                .dormCastGlassButton()

                if case .available(let release) = vm.updateStatus {
                    Button(release.isImportant ? "查看重要更新" : "查看更新详情") {
                        vm.showUpdateSheet = true
                    }
                    .dormCastGlassProminentButton(tint: accent)
                }
            }

            if case .available(let release) = vm.updateStatus {
                VStack(alignment: .leading, spacing: 8) {
                    if !release.notes.isEmpty {
                        Text(release.notes)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                    }
                    if !release.sha256.isEmpty {
                        Text("SHA-256: \(release.sha256)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button("前往下载") {
                            NSWorkspace.shared.open(release.downloadURL)
                        }
                        .dormCastGlassButton(tint: accent)
                        Spacer()
                    }
                }
                .padding(12)
                .dormCastGlassCard(cornerRadius: 14, tone: .clear)
            }

            Divider().opacity(0.3)

            HStack {
                Text("关闭窗口将保留在菜单栏后台运行；如需完全退出请点击右侧按钮。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("退出程序") {
                    Task {
                        await vm.shutdown()
                        NSApp.terminate(nil)
                    }
                }
                .dormCastGlassButton(tint: .red)
            }
        }
        .padding(18)
        .dormCastGlassCard(cornerRadius: 22)
    }
}

public struct UpdateReleaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: AppViewModel

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .available(let release) = vm.updateStatus {
                HStack {
                    Image(systemName: release.isImportant ? "exclamationmark.circle.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(release.isImportant ? Color.orange : Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(release.isImportant ? "发现重要更新 v\(release.version)" : "发现新版本 v\(release.version)")
                            .font(.system(size: 17, weight: .semibold))
                        Text("当前版本 v\(vm.appVersion)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                ScrollView {
                    Text(release.notes.isEmpty ? "暂无更新说明。" : release.notes)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .padding(12)
                .dormCastGlassCard(cornerRadius: 14, tone: .clear)

                if !release.sha256.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256 校验值")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(release.sha256)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                HStack {
                    Button("稍后") {
                        dismiss()
                    }
                    .dormCastGlassButton()

                    Spacer()

                    Button("打开下载链接") {
                        NSWorkspace.shared.open(release.downloadURL)
                        dismiss()
                    }
                    .dormCastGlassProminentButton()
                }
            } else {
                Text("暂无待处理的更新。")
                    .font(.system(size: 14))
                Button("关闭") { dismiss() }
                    .dormCastGlassButton()
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
