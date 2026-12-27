import SwiftUI

public struct MainShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var vm: AppViewModel
    @State private var sidebarCollapsed = false

    private let startServices: Bool

    public init(vm: AppViewModel, startServices: Bool = true) {
        self.startServices = startServices
        self.vm = vm
    }

    public var body: some View {
        let palette = vm.activeThemePalette
        let accent = palette.accentColor(for: colorScheme)

        GeometryReader { geo in
            let compactRail = sidebarCollapsed || geo.size.width < 960
            HStack(spacing: 14) {
                sidebarRail(accent: accent, compact: compactRail, canExpand: geo.size.width >= 960)

                VStack(spacing: 12) {
                    tabContent(palette: palette, accent: accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    bottomStatusBar(accent: accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 40)
            .overlay(alignment: .topLeading) {
                Text("宿舍之音 · DormCast")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 86)
                    .padding(.top, 9)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            AmbientArtworkBackdrop(
                palette: palette,
                coverImage: vm.activeBackdropCover,
                isLive: vm.isBroadcasting || vm.isReceiving
            )
        }
        .frame(minWidth: 780, minHeight: 580)
        .onAppear {
            vm.updateColorScheme(colorScheme)
            if startServices { vm.startIfNeeded() }
        }
        .onChange(of: colorScheme) { _, newScheme in
            vm.updateColorScheme(newScheme)
        }
        .sheet(isPresented: $vm.showPermissionGuide) {
            PermissionGuideSheet(vm: vm)
        }
        .sheet(isPresented: $vm.showUpdateSheet) {
            UpdateReleaseSheet(vm: vm)
        }
    }

    private func sidebarRail(accent: Color, compact: Bool, canExpand: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { sidebarCollapsed.toggle() }
            } label: {
                Image(systemName: "line.3.horizontal")
                    .frame(width: 40, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canExpand)
            .help(compact ? "展开导航" : "收起导航")

            ForEach(DormCastTab.allCases) { tab in
                if tab == .settings { Spacer() }
                let selected = vm.selectedTab == tab
                Button { vm.selectTab(tab) } label: {
                    HStack(spacing: 0) {
                        Image(systemName: tab.symbol)
                            .frame(width: 40, height: 38)
                        if !compact {
                            Text(tab.title).font(.system(size: 14))
                            Spacer()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.075))
                        }
                    }
                    .overlay(alignment: .leading) {
                        if selected { Capsule().fill(accent).frame(width: 3, height: 18) }
                    }
                }
                .help(tab.title)
                .accessibilityLabel(tab.title)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .frame(width: compact ? 48 : 216)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func tabContent(palette: DormCastThemePalette, accent: Color) -> some View {
        switch vm.selectedTab {
        case .broadcast:
            BroadcastView(vm: vm, palette: palette, accent: accent)
        case .receive:
            ReceiveView(vm: vm, palette: palette, accent: accent)
        case .settings:
            SettingsView(vm: vm, palette: palette, accent: accent)
        }
    }

    private func bottomStatusBar(accent: Color) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(vm.isBroadcasting || vm.isReceiving ? accent : Color.secondary.opacity(0.45))
                .frame(width: 7, height: 7)
            Text(vm.statusDetail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if vm.isBroadcasting {
                Text(vm.addressStatus)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .dormCastGlassCard(cornerRadius: 14, tone: .clear)
    }
}
