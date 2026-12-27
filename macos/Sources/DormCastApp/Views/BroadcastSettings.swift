import DormCastCore
import SwiftUI

struct BroadcastSettings: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.system(size: 16, weight: .semibold))
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("广播名称")
                    TextField("宿舍之音", text: Binding(get: { vm.options.name }, set: vm.updateBroadcastName))
                        .textFieldStyle(.roundedBorder)
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 6) {
                    Text("输出设备")
                    Picker("输出设备", selection: Binding(
                        get: { vm.selectedOutputDevice?.id ?? "" }, set: vm.selectOutputDevice
                    )) {
                        if vm.outputDevices.isEmpty { Text("输出设备未连接").tag("") }
                        ForEach(vm.outputDevices) { Text($0.displayTitle).tag($0.id) }
                    }
                    .labelsHidden()
                    .disabled(vm.outputDevices.isEmpty || !vm.options.hostPlayback)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    Text("允许接收端控制")
                    Toggle(vm.options.remoteControlEnabled ? "开启" : "关闭", isOn: Binding(
                        get: { vm.options.remoteControlEnabled }, set: vm.updateRemoteControlEnabled
                    )).toggleStyle(.switch)
                }
                .frame(minWidth: 128, alignment: .leading)
            }
            .font(.system(size: 13))
            .disabled(!vm.canEditBroadcastConfig)
        }
        .padding(20)
        .dormCastGlassCard(cornerRadius: 14)
    }
}

struct AdvancedBroadcastSettings: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("采集设备")
                    Picker("采集设备", selection: Binding(
                        get: { vm.selectedCaptureDevice?.id ?? "" }, set: vm.selectCaptureDevice
                    )) {
                        if vm.captureDevices.isEmpty { Text("未检测到采集设备").tag("") }
                        ForEach(vm.captureDevices) { Text($0.displayTitle).tag($0.id) }
                    }
                    .labelsHidden()
                    .disabled(!vm.canEditBroadcastConfig || vm.captureDevices.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("电脑本机发声", isOn: Binding(get: { vm.options.hostPlayback }, set: vm.updateHostPlayback))
                    .disabled(!vm.canEditBroadcastConfig)
                VStack(alignment: .leading, spacing: 6) {
                    Text("主机硬件延迟校正 (ms)")
                    Stepper("\(vm.options.hostHardwareCorrectionMs) ms", value: Binding(
                        get: { vm.options.hostHardwareCorrectionMs }, set: vm.updateHostHardwareCorrection
                    ), in: -500...1000, step: 10)
                    .disabled(!vm.options.hostPlayback)
                    .help("Mac 偏快调负值，偏慢调正值。广播中实时生效。")
                }
            }
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("局域网卡")
                    Picker("局域网卡", selection: Binding(
                        get: { vm.selectedInterfaceId ?? vm.lanInterfaces.first?.id ?? "" }, set: vm.selectInterface
                    )) {
                        if vm.lanInterfaces.isEmpty { Text("未检测到局域网卡").tag("") }
                        ForEach(vm.lanInterfaces) { Text($0.displayTitle).tag($0.id) }
                    }
                    .labelsHidden()
                    .disabled(vm.lanInterfaces.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    Text("端口")
                    TextField("8080", value: Binding(get: { vm.options.port }, set: vm.updateBroadcastPort),
                              format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 108)
                }
                Button("刷新网卡与设备") { Task { await vm.refreshEnvironment() } }
            }
            .disabled(!vm.canEditBroadcastConfig)

            HStack {
                Toggle("启用 Tailnet · 可访问的设备可直接加入", isOn: Binding(
                    get: { vm.options.tailnetEnabled == true }, set: vm.updateTailnet
                ))
                .disabled(!vm.canEditBroadcastConfig || (vm.tailnetAddress == nil && vm.options.tailnetEnabled != true))
                Spacer()
                Text(vm.tailnetAddress.map { "Tailscale · \($0)" } ?? "连接 Tailscale 后刷新网卡")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text(vm.captureStatusSummary).foregroundStyle(.secondary)
                Spacer()
                Button("权限指引") { vm.showPermissionGuide = true }
            }
        }
        .font(.system(size: 13))
    }
}
