import DormCastCore
import SwiftUI

struct BroadcastSettings: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.headline)
            Form {
                TextField("广播名称", text: Binding(get: { vm.options.name }, set: vm.updateBroadcastName))
                    .textFieldStyle(.roundedBorder)
                Picker("输出设备", selection: Binding(get: { vm.selectedOutputDevice?.id ?? "" }, set: vm.selectOutputDevice)) {
                    if vm.outputDevices.isEmpty { Text("输出设备未连接").tag("") }
                    ForEach(vm.outputDevices) { Text($0.displayTitle).tag($0.id) }
                }.disabled(vm.outputDevices.isEmpty || !vm.options.hostPlayback)
                Toggle("允许接收端控制", isOn: Binding(
                    get: { vm.options.remoteControlEnabled }, set: vm.updateRemoteControlEnabled
                )).toggleStyle(.switch)
            }
            .formStyle(.columns)
            .disabled(!vm.canEditBroadcastConfig)
        }
    }
}

struct AdvancedBroadcastSettings: View {
    @ObservedObject var vm: AppViewModel

    var body: some View {
        Form {
            Picker("采集设备", selection: Binding(get: { vm.selectedCaptureDevice?.id ?? "" }, set: vm.selectCaptureDevice)) {
                if vm.captureDevices.isEmpty { Text("未检测到采集设备").tag("") }
                ForEach(vm.captureDevices) { Text($0.displayTitle).tag($0.id) }
            }.disabled(!vm.canEditBroadcastConfig || vm.captureDevices.isEmpty)
            Toggle("电脑本机发声", isOn: Binding(get: { vm.options.hostPlayback }, set: vm.updateHostPlayback))
                .disabled(!vm.canEditBroadcastConfig)
            LabeledContent("主机硬件延迟校正") {
                Stepper("\(String(vm.options.hostHardwareCorrectionMs)) ms", value: Binding(
                    get: { vm.options.hostHardwareCorrectionMs }, set: vm.updateHostHardwareCorrection
                ), in: -500...1000, step: 10)
                .disabled(!vm.options.hostPlayback)
                .help("Mac 偏快调负值，偏慢调正值。广播中实时生效。")
            }
            Picker("局域网卡", selection: Binding(
                get: { vm.selectedInterfaceId ?? vm.lanInterfaces.first?.id ?? "" }, set: vm.selectInterface
            )) {
                if vm.lanInterfaces.isEmpty { Text("未检测到局域网卡").tag("") }
                ForEach(vm.lanInterfaces) { Text($0.displayTitle).tag($0.id) }
            }.disabled(!vm.canEditBroadcastConfig || vm.lanInterfaces.isEmpty)
            LabeledContent("端口") {
                TextField("8080", value: Binding(get: { vm.options.port }, set: vm.updateBroadcastPort),
                          format: .number.grouping(.never)).frame(width: 90).labelsHidden()
                Button("刷新网卡与设备") { Task { await vm.refreshEnvironment() } }
            }.disabled(!vm.canEditBroadcastConfig)
            Toggle("启用 Tailnet", isOn: Binding(
                get: { vm.options.tailnetEnabled == true }, set: vm.updateTailnet
            ))
            .disabled(!vm.canEditBroadcastConfig || (vm.tailnetAddress == nil && vm.options.tailnetEnabled != true))
            Text(vm.tailnetAddress.map { "Tailscale · \($0)   可访问广播端口的设备可直接加入。" } ?? "连接 Tailscale 后刷新网卡")
                .font(.callout).foregroundStyle(.secondary)
            LabeledContent("采集状态") {
                Text(vm.captureStatusSummary).foregroundStyle(.secondary)
                Button("权限指引…") { vm.showPermissionGuide = true }
            }
        }
        .formStyle(.columns)
    }
}
