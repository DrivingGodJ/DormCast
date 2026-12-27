import SwiftUI

public struct MainShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var vm: AppViewModel
    private let startServices: Bool

    public init(vm: AppViewModel, startServices: Bool = true) {
        self.startServices = startServices
        self.vm = vm
    }

    private var selection: Binding<DormCastTab?> {
        Binding(get: { vm.selectedTab }, set: { if let tab = $0 { vm.selectTab(tab) } })
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                Section("宿舍之音") {
                    ForEach([DormCastTab.broadcast, .receive]) { tab in
                        Label(tab.title, systemImage: tab.symbol).tag(tab)
                    }
                }
                Section {
                    Label("关于", systemImage: "info.circle").tag(DormCastTab.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 145, ideal: 180, max: 250)
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 6) {
                    Circle().fill(vm.isBroadcasting || vm.isReceiving ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(vm.isBroadcasting ? "正在广播" : vm.isReceiving ? "正在收听" : "就绪")
                    Spacer()
                    if vm.isBroadcasting { Text(vm.elapsedText).monospacedDigit() }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(14)
            }
        } detail: {
            let palette = vm.activeThemePalette
            ZStack {
                AmbientArtworkBackdrop(palette: palette, hasArtwork: vm.activeBackdropCover != nil)
                switch vm.selectedTab {
                case .broadcast: BroadcastView(vm: vm)
                case .receive: ReceiveView(vm: vm)
                case .settings: SettingsView(vm: vm)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollContentBackground(.hidden)
            .navigationTitle(vm.selectedTab.title)
            .navigationSubtitle(vm.statusDetail)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    switch vm.selectedTab {
                    case .broadcast:
                        Button { vm.showPermissionGuide = true } label: {
                            Label("权限指引", systemImage: "questionmark.circle")
                        }.help("系统音频权限指引")
                        Button { Task { await vm.refreshEnvironment() } } label: {
                            Label("刷新网卡与设备", systemImage: "arrow.clockwise")
                        }
                        .disabled(!vm.canEditBroadcastConfig)
                        .help("刷新网卡与设备")
                    case .receive:
                        Button { vm.refreshDiscovery() } label: {
                            Label("刷新广播", systemImage: "arrow.clockwise")
                        }
                        .keyboardShortcut("r")
                        .disabled(vm.receiveModeLocked)
                        .help("刷新广播")
                    case .settings:
                        Link(destination: URL(string: "https://github.com/DrivingGodJ/DormCast")!) {
                            Label("项目主页", systemImage: "safari")
                        }
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 780, minHeight: 580)
        .onAppear {
            vm.updateColorScheme(colorScheme)
            if startServices { vm.startIfNeeded() }
        }
        .onChange(of: colorScheme) { _, scheme in vm.updateColorScheme(scheme) }
        .sheet(isPresented: $vm.showPermissionGuide) { PermissionGuideSheet(vm: vm) }
        .sheet(isPresented: $vm.showUpdateSheet) { UpdateReleaseSheet(vm: vm) }
    }
}
